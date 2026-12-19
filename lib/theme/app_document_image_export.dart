// 职责：完整只读文档的PNG长图预览与连续分图保存；入口showDocumentImageExport。
// 取舍：复用Flutter排版，不截当前视口；超长文档逐片编码，取消后保留真实已存进度。
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

/// 调用方预先冻结正文并完成图片读取，导出期间不再依赖业务页异步布局。
class DocumentImageSnapshot {
  /// release负责释放预解码图片，路由准备失败或销毁时都只能释放一次。
  const DocumentImageSnapshot({
    required this.title,
    required this.body,
    this.release,
  });
  final String title;
  final Widget body;
  final VoidCallback? release;
}

/// 生成文件不写业务库，不将导出成功冒充正文或批注保存。
Future<void> showDocumentImageExport(
  BuildContext context, {
  required Future<DocumentImageSnapshot> Function() prepare,
}) => Navigator.of(context).push<void>(
  MaterialPageRoute(builder: (_) => _DocumentImagePage(prepare: prepare)),
);

/// 子类仅公开分片捕获，避免先分配一张可能超出纹理上限的完整长位图。
class _DocumentBoundary extends RenderRepaintBoundary {
  /// 构造沿用Flutter重绘边界，所有业务内容仍使用常规Widget排版。
  _DocumentBoundary();

  /// 每片使用同一连续坐标，不裁掉页外尚未滚动到的文档内容。
  Future<ui.Image> capture(Rect bounds) async {
    // 只允许完成布局并实际绘制后的导出，不能拿空图冒充内容。
    if (debugNeedsPaint || layer is! OffsetLayer)
      throw StateError('文档尚未完成绘制，请重试');
    return (layer! as OffsetLayer).toImage(bounds, pixelRatio: 2);
  }
}

/// 重绘边界在滚动内容内部，祖先视口裁剪不进入自己的完整文档图层。
class _DocumentPaint extends SingleChildRenderObjectWidget {
  /// 一份完整正文对应一个边界，不使用懒构建列表截取可见部分。
  const _DocumentPaint({super.key, required super.child});

  /// 私有渲染对象只增加分片编码入口，不改变Flutter的正文排版。
  @override
  _DocumentBoundary createRenderObject(BuildContext context) =>
      _DocumentBoundary();
}

class _DocumentImagePage extends StatefulWidget {
  /// 准备函数由所属业务模块提供，通用保存器不跨模块读库。
  const _DocumentImagePage({required this.prepare});
  final Future<DocumentImageSnapshot> Function() prepare;

  /// 预览、系统保存和取消进度由独立路由拥有。
  @override
  State<_DocumentImagePage> createState() => _DocumentImagePageState();
}

class _DocumentImagePageState extends State<_DocumentImagePage> {
  final GlobalKey _paint = GlobalKey();
  DocumentImageSnapshot? _document;
  bool _busy = true;
  bool _prepared = false;
  String? _error;
  int _saved = 0, _pages = 0;
  double _height = 0;
  static const double _width = 560, _pageHeight = 2400;

  /// 准备完成后先排版整篇，用户可核对真实正文后再选择保存位置。
  @override
  void initState() {
    super.initState();
    _prepare();
  }

  /// 图片或内容准备失败整份拒绝，不用缺图占位或省略正文假报完整长图。
  Future<void> _prepare() async {
    try {
      final document = await widget.prepare();
      // 路由已被外层卸载时立即释放预解码资源，不能遗留图片句柄。
      if (!mounted) {
        document.release?.call();
        return;
      }
      // 先挂载完整正文再等布局帧，不能按当前屏幕高度估算页数。
      setState(() => _document = document);
      await WidgetsBinding.instance.endOfFrame;
      // 外层可能在准备期间退出整个工具，不能再读取已卸载边界。
      if (!mounted) return;
      final boundary =
          _paint.currentContext?.findRenderObject() as _DocumentBoundary?;
      // 只有真实、有限的完整布局才能交给分片保存。
      if (boundary == null ||
          !boundary.hasSize ||
          !boundary.size.height.isFinite ||
          boundary.size.height <= 0)
        throw StateError('文档排版未完成');
      _height = boundary.size.height;
      _pages = (_height / _pageHeight).ceil();
      // 技术上限拒绝整份导出，不默默只保存前100张。
      if (_pages > 100) throw StateError('内容过长，需拆分后导出；未截断生成图片');
      _prepared = true;
    } catch (error) {
      // 排版或图片准备失败禁止保存，原业务内容不发生修改。
      // 准备失败尚未写任何文件，保留原笔记、摘录或草稿。
      if (mounted) setState(() => _error = '未生成长图：$error');
    } finally {
      // 准备结果明确后才允许关闭或保存，防止准备中的资源被提前释放。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 当前分片编码后立即释放原生位图，始终不缓存整组完整尺寸图片。
  Future<Uint8List> _render(int index) async {
    await WidgetsBinding.instance.endOfFrame;
    final boundary =
        _paint.currentContext?.findRenderObject() as _DocumentBoundary?;
    // 重新核对排版，不能在字体或尺寸变化后仍按旧高度静默漏字。
    if (boundary == null ||
        (boundary.size.height - _height).abs() > 0.01 ||
        boundary.size.width != _width)
      throw StateError('文档排版变化，请重新打开导出');
    final top = index * _pageHeight;
    final image = await boundary.capture(
      Rect.fromLTWH(0, top, _width, math.min(_pageHeight, _height - top)),
    );
    try {
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      // 编码失败不生成空文件，也不推进已保存张数。
      if (data == null) throw StateError('PNG编码失败');
      return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    } finally {
      image.dispose();
    }
  }

  /// 系统每次保存确实返回成功才推进，取消或失败后仍可继续剩余分片。
  Future<void> _save() async {
    // 无完整布局、已经保存完毕或存在准备错误时都不能重复导出。
    if (_busy ||
        !_prepared ||
        _document == null ||
        _pages <= 0 ||
        _pages > 100 ||
        _saved == _pages)
      return;
    // 整组系统保存互斥，期间冻结返回、旋转重排以外的文档交互。
    setState(() {
      _busy = true;
      _error = null;
    });
    // 系统逐张保存统一容错，已完成张数不因后续失败被清零。
    try {
      final stem = String.fromCharCodes(
        _document!.title
            .replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1f\x7f]'), '_')
            .runes
            .take(60),
      ).trim();
      // 连续坐标分图，取消时停在当前张，不重复已成功保存的图片。
      while (_saved < _pages) {
        final bytes = await _render(_saved);
        final uri = await FilePicker.saveFile(
          dialogTitle: '保存长图 ${_saved + 1}/$_pages',
          mimeType: 'image/png',
          bytes: bytes,
          fileName: '${stem.isEmpty ? '长图' : stem}-${_saved + 1}.png',
        );
        // 取消不是成功或失败，保留真实进度供用户关闭或继续。
        if (uri == null) break;
        // 系统保存确认后才计数，不能提前报告整个分图组成功。
        if (mounted) setState(() => _saved++);
      }
    } catch (error) {
      // 后续分片失败保留真实进度，继续时不重存已完成的图片。
      // 保留已经产出的部分，失败分片不跳过，继续保存仍从它开始。
      if (mounted) setState(() => _error = '后续长图未保存：$error');
    } finally {
      // 保存结束或取消均恢复关闭和继续入口。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 正文快照拥有的预解码资源由本路由统一释放，不改变永久附件。
  @override
  void dispose() {
    _document?.release?.call();
    super.dispose();
  }

  /// 固定纸面宽度与浅色主题，不因手机横竖屏改变已保存分片的正文位置。
  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_busy,
    child: Scaffold(
      appBar: AppBar(
        title: const Text('长图预览'),
        actions: [
          IconButton(
            tooltip: _saved == 0 ? '保存PNG长图' : '继续保存剩余图片',
            onPressed:
                _busy ||
                    !_prepared ||
                    _document == null ||
                    _pages == 0 ||
                    _pages > 100 ||
                    _saved == _pages
                ? null
                : _save,
            icon: const Icon(Icons.save_alt_outlined),
          ),
        ],
      ),
      body: Column(
        children: [
          // 准备和写入状态独立于内容，用户始终能看到真实完成张数。
          if (_busy) const LinearProgressIndicator(minHeight: 2),
          Padding(
            padding: const EdgeInsets.all(8),
            child: Text('已保存 $_saved / $_pages 张'),
          ),
          // 错误不遮盖或改写原正文，也不把半组图片宣称为完整导出。
          if (_error != null)
            Padding(
              padding: const EdgeInsets.all(8),
              child: Text(
                _error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ),
          Expanded(
            child: _document == null
                ? const SizedBox.shrink()
                : AbsorbPointer(
                    absorbing: _busy,
                    child: SingleChildScrollView(
                      child: SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: _DocumentPaint(
                          key: _paint,
                          child: SizedBox(
                            width: _width,
                            child: Theme(
                              data: ThemeData.light(useMaterial3: true),
                              child: MediaQuery.withNoTextScaling(
                                child: Material(
                                  color: Colors.white,
                                  child: Padding(
                                    padding: const EdgeInsets.all(28),
                                    child: DefaultTextStyle(
                                      style: const TextStyle(
                                        fontSize: 16,
                                        height: 1.5,
                                        color: Color(0xFF202124),
                                      ),
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.stretch,
                                        children: [
                                          Text(
                                            _document!.title,
                                            style: const TextStyle(
                                              fontSize: 24,
                                              fontWeight: FontWeight.w700,
                                              height: 1.4,
                                            ),
                                          ),
                                          const SizedBox(height: 20),
                                          _document!.body,
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
          ),
        ],
      ),
    ),
  );
}
