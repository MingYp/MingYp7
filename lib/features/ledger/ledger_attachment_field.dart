// 职责：记账附件草稿选择、查看/另存与保存前移除；入口LedgerAttachmentController/Field。
// 取舍：选择原图只留当前表单内存，显式保存账目才写库；不拍照、不OCR、不访问外部相册目录。
import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import 'ledger_attachment_domain.dart';
import 'ledger_attachment_repository.dart';

/// 控制器只拥有当前表单的元数据和未提交原图，错误不清掉已填写的账目信息。
class LedgerAttachmentController extends ChangeNotifier {
  /// 新建无归属身份，编辑只允许一种稳定流水身份。
  LedgerAttachmentController({this.entryId, this.transferId});
  final int? entryId, transferId;
  List<LedgerAttachment> _items = [];
  Set<int> _initialIds = {};
  bool loading = true, busy = false, loadFailed = false;
  bool _disposed = false;
  String? error;

  /// 只读列表防止外部绕过当前草稿的显式新增与移除动作。
  List<LedgerAttachment> get items => List.unmodifiable(_items);

  /// 原列表读成功且文件选择器空闲才允许写账目，避免误删读不到的旧图。
  bool get ready => !loading && !busy && !loadFailed;

  /// 只比较真正新增和移除，不把读图进度或错误算作账目内容变更。
  bool get dirty =>
      _items.any((item) => item.id == 0) ||
      _items
          .map((item) => item.id)
          .toSet()
          .difference(_initialIds)
          .isNotEmpty ||
      _initialIds.difference(_items.map((item) => item.id).toSet()).isNotEmpty;

  /// 新增/移除集合被防御性冻结，仓库据原身份集合阻止旧编辑器覆盖新附件。
  LedgerAttachmentChanges get changes =>
      LedgerAttachmentChanges(items: _items, expectedIds: _initialIds);

  /// 通知前复核生命周期，文件选择器晚返回不能触达已销毁的表单。
  void _publish() {
    // 异步选择器晚返回时不能通知已经销毁的表单。
    if (!_disposed) notifyListeners();
  }

  /// 初次只读已存元数据，失败阻止账目保存，不能把读不到的截图当成全部被移除。
  Future<void> load() async {
    // 草稿已修改或已有选择器时不重载，避免用户未提交图片被后台读库覆盖。
    if (_disposed || busy || dirty) return;
    loading = true;
    error = null;
    _publish();
    // 原附件读取独立捕获错误，失败不能提交空集合覆盖旧图。
    try {
      final items = await LedgerAttachmentRepository.list(
        entryId: entryId,
        transferId: transferId,
      );
      // 宿主已离页即丢弃结果，永久附件没有发生更改。
      if (_disposed) return;
      _items = items.toList();
      _initialIds = items.map((item) => item.id).toSet();
      loadFailed = false;
    } catch (failure) {
      // 读取失败保留原存储，必须明确重试后才允许提交。
      // 元数据失败不能开放带空列表的保存，否则会误删原附件。
      if (!_disposed) {
        loadFailed = true;
        error = '截图列表读取失败：$failure';
      }
    } finally {
      loading = false;
      _publish();
    }
  }

  /// 显式选择一张已有截图，原格式和字节不压缩，失败保留当前全部草稿。
  Future<void> add() async {
    // 读取失败、选择器进行中或已离页时不再启动第二次选择。
    if (!ready || _disposed) return;
    busy = true;
    error = null;
    _publish();
    // 文件选择、流读取及解码整体容错，失败不改变已选择的附件草稿。
    try {
      final file = await FilePicker.pickFile(
        dialogTitle: '选择票据 / 支付截图',
        type: FileType.custom,
        allowedExtensions: ['jpg', 'jpeg', 'png', 'webp', 'gif'],
      );
      // 用户取消不添加占位附件，离页也不留下持久副本。
      if (file == null || _disposed) return;
      // 先核对已知长度，避免先分配明显超预算的大文件。
      final knownLength = file.lengthSync();
      // 系统没有报告长度时仍可选择，真正读流时继续执行相同预算。
      if (knownLength != null && knownLength > ledgerAttachmentMaxBytes)
        throw StateError('每张截图最多16MiB');
      final bufferBytes = BytesBuilder(copy: false);
      // SAF来源按公开字节流读取，不把content URI当普通磁盘文件。
      await for (final chunk in file.readAsByteStream()) {
        // 读取途中立即限流，避免未知长度文件先占满内存再被拒绝。
        if (bufferBytes.length + chunk.length > ledgerAttachmentMaxBytes)
          throw StateError('每张截图最多16MiB');
        bufferBytes.add(chunk);
      }
      final bytes = bufferBytes.takeBytes();
      final extension = ledgerImageExtension(bytes);
      // 签名和实际长度双重校验，文件名扩展不作为内容可信依据。
      if (extension == null ||
          bytes.isEmpty ||
          bytes.length > ledgerAttachmentMaxBytes)
        throw StateError('请选择16MiB以内的JPEG、PNG、WebP或GIF图片');
      // 单笔总预算包括既存原图，不能通过分多次选择绕过同事务上限。
      if (_items.fold<int>(bytes.length, (sum, item) => sum + item.byteLength) >
          ledgerAttachmentTotalBytes)
        throw StateError('每笔附件合计最多32MiB');
      final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
      // 缓冲句柄即使解码失败也释放，原字节仍保留在当前草稿的局部变量。
      try {
        final descriptor = await ui.ImageDescriptor.encoded(buffer);
        // 元数据检查只解码小首帧，避免选择大图就占用完整原图像素。
        try {
          final codec = await descriptor.instantiateCodec(
            targetWidth: 32,
            targetHeight: 32,
          );
          // 编解码器与帧图像分别释放，失败不登记附件身份。
          try {
            (await codec.getNextFrame()).image.dispose();
          } finally {
            codec.dispose();
          }
        } finally {
          descriptor.dispose();
        }
      } finally {
        buffer.dispose();
      }
      // 确认可解码且表单仍在才接入内存草稿，未保存退出自然丢弃。
      if (!_disposed)
        _items = [
          ..._items,
          LedgerAttachment(
            name: file.name,
            byteLength: bytes.length,
            extension: extension,
            bytes: bytes.asUnmodifiableView(),
          ),
        ];
    } catch (failure) {
      // 所有选图失败只影响当前动作，账目和既有附件不提交。
      // 选择或解码失败不影响已选图片，原账目与余额从未提交。
      if (!_disposed) error = '未添加截图：$failure';
    } finally {
      busy = false;
      _publish();
    }
  }

  /// 移除只改表单草稿，数据库删除随用户明确保存账目一起提交。
  void remove(int index) {
    // 旧按钮事件或选择器期间不改变草稿集合。
    if (!ready || _disposed || index < 0 || index >= _items.length) return;
    _items = [..._items]..removeAt(index);
    _publish();
  }

  /// 查看与选择共用入口锁，不在覆盖路由下面继续发起第二个文件选择器。
  Future<void> view(BuildContext context, LedgerAttachment item) async {
    // 列表读取未完成或正在操作时不重复打开大图。
    if (!ready || _disposed) return;
    busy = true;
    _publish();
    // 图片查看是独立只读路由，导航异常不能泄漏为未捕获的异步错误。
    try {
      await Navigator.of(context).push<void>(
        MaterialPageRoute(
          builder: (_) => _AttachmentViewer(
            item: item,
            entryId: entryId,
            transferId: transferId,
          ),
        ),
      );
    } catch (failure) {
      // 查看入口失败保留当前表单所有内容，可再次打开。
      // 路由打开失败保留原附件和草稿，给当前表单可见错误而不泄漏异步异常。
      if (!_disposed) error = '截图查看页未打开：$failure';
    } finally {
      busy = false;
      _publish();
    }
  }

  /// 表单结束就释放未提交原字节，不生成待清理的磁盘草稿文件。
  @override
  void dispose() {
    _disposed = true;
    _items = [];
    super.dispose();
  }
}

/// 收支与转账复用同一附件编辑控件，模板不挂载此区域。
class LedgerAttachmentField extends StatelessWidget {
  /// enabled由账目提交锁控制，附件自身加载/选择锁由控制器负责。
  const LedgerAttachmentField({
    super.key,
    required this.controller,
    required this.enabled,
  });
  final LedgerAttachmentController controller;
  final bool enabled;

  /// 文件原名只作文本，预览和删除是不同图标动作，移除不会自动保存账目。
  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: controller,
    builder: (context, _) => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                '票据 / 支付截图 · ${controller.items.length}张',
                style: Theme.of(context).textTheme.titleSmall,
              ),
            ),
            IconButton(
              tooltip: '添加截图附件',
              onPressed: enabled && controller.ready ? controller.add : null,
              icon: const Icon(Icons.add_photo_alternate_outlined),
            ),
          ],
        ),
        // 读取或系统选择过程中显示实际等待，不用空列表冒充加载完成。
        if (controller.loading || controller.busy)
          const LinearProgressIndicator(minHeight: 2),
        // 读取失败可重试，普通选图失败只报告而保留原有草稿。
        if (controller.error != null)
          Text(
            controller.error!,
            style: TextStyle(color: Theme.of(context).colorScheme.error),
          ),
        // 原列表读取失败必须提供重试，不能默许以空附件集合保存。
        if (controller.loadFailed)
          TextButton.icon(
            onPressed: enabled && !controller.loading ? controller.load : null,
            icon: const Icon(Icons.refresh),
            label: const Text('重读原截图列表'),
          ),
        // 仅元数据列在表单，原图只在用户显式查看时读取。
        for (int index = 0; index < controller.items.length; index++)
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.receipt_long_outlined),
            title: Text(
              controller.items[index].name,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
            subtitle: Text(
              '${(controller.items[index].byteLength / 1024).ceil()} KiB',
            ),
            onTap: enabled && controller.ready
                ? () => controller.view(context, controller.items[index])
                : null,
            trailing: IconButton(
              tooltip: '从本笔账目移除截图',
              onPressed: enabled && controller.ready
                  ? () => controller.remove(index)
                  : null,
              icon: const Icon(Icons.close),
            ),
          ),
      ],
    ),
  );
}

/// 单图读取和另存不影响表单已选集合，原图保留原格式。
class _AttachmentViewer extends StatefulWidget {
  /// 稳定归属随图片身份一起传入，读取时仓库再次核对。
  const _AttachmentViewer({required this.item, this.entryId, this.transferId});
  final LedgerAttachment item;
  final int? entryId, transferId;

  /// 每次打开只读一次图，不随保存按钮重绘重复读取BLOB。
  @override
  State<_AttachmentViewer> createState() => _AttachmentViewerState();
}

class _AttachmentViewerState extends State<_AttachmentViewer> {
  late final Future<Uint8List> _read = _load();
  Uint8List? _bytes;
  ImageProvider? _provider;
  bool _saving = false;

  /// 原图只在当前查看路由持有，显示按像素预算缩放但另存仍用完整原字节。
  Future<Uint8List> _load() async {
    final bytes = await LedgerAttachmentRepository.read(
      widget.item,
      entryId: widget.entryId,
      transferId: widget.transferId,
    );
    // 已离页不保留图片缓存，损坏格式不以空白大图冒充读取成功。
    if (!mounted || ledgerImageExtension(bytes) == null)
      throw StateError('截图不可用');
    // 原图就绪同时刷新顶栏另存资格，不能只重建FutureBuilder正文而一直禁用按钮。
    setState(() {
      _bytes = bytes;
      _provider = ResizeImage(
        MemoryImage(bytes),
        width: 1536,
        height: 4096,
        policy: ResizeImagePolicy.fit,
      );
    });
    return bytes;
  }

  /// 原图另存走系统位置选择，不写外部相册或改变账目保存状态。
  Future<void> _save() async {
    // 没有完整原图或已经保存中就忽略重复点击。
    if (_saving || _bytes == null) return;
    // 文件选择器期间锁住返回，不丢失本次保存结果提示。
    setState(() => _saving = true);
    // 另存文件不属于账目提交，取消或失败只影响此次导出。
    try {
      final name = widget.item.name.replaceAll(
        RegExp(r'[<>:"/\\|?*\x00-\x1f\x7f]'),
        '_',
      );
      final uri = await FilePicker.saveFile(
        dialogTitle: '另存截图原图',
        fileName: name.isEmpty ? '截图.${widget.item.extension}' : name,
        bytes: _bytes!,
      );
      // 系统取消没有产出，不报告保存成功。
      if (mounted && uri != null)
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('截图原图已另存')));
    } catch (error) {
      // 原图另存失败不修改账目或附件草稿，保持可重试。
      // 失败只报告另存问题，原图和账目草稿保持原样。
      if (mounted)
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('原图未另存：$error')));
    } finally {
      // 返回查看页仍可重试保存或关闭。
      if (mounted) setState(() => _saving = false);
    }
  }

  /// 主动驱逐当前私有图缓存，避免MemoryImage键长期持有原字节。
  @override
  void dispose() {
    final provider = _provider;
    // 只有本路由创建过图片缓存才逐图驱逐，不能清空其他功能的缓存。
    if (provider != null) unawaited(provider.evict());
    _bytes = null;
    super.dispose();
  }

  /// 只展示真实图片或明确读取错误；缩放查看不改变原图质量。
  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_saving,
    child: Scaffold(
      appBar: AppBar(
        title: Text(widget.item.name),
        actions: [
          IconButton(
            tooltip: '另存截图原图',
            onPressed: _saving || _bytes == null ? null : _save,
            icon: const Icon(Icons.save_alt_outlined),
          ),
        ],
      ),
      body: FutureBuilder<Uint8List>(
        future: _read,
        builder: (context, snapshot) {
          // 损坏、缺块或归属变化必须可见，不能只给空白画布。
          if (snapshot.hasError)
            return Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Text('截图读取失败：${snapshot.error}'),
              ),
            );
          // 图片仍在读取，保存按钮不会绕过完整性校验。
          if (!snapshot.hasData)
            return const Center(child: CircularProgressIndicator());
          return Center(
            child: InteractiveViewer(
              maxScale: 5,
              child: Image(
                image: _provider!,
                errorBuilder: (_, error, stack) => const Text('截图格式损坏或不支持'),
              ),
            ),
          );
        },
      ),
    ),
  );
}
