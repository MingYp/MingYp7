// 职责：整包备份、校验预览、覆盖确认与本地回退入口；文件操作通过冷态维护进程执行。
// 对外入口：LocalBackupPage；不合并记录、不包含Cookie/登录状态、不加密。
import 'dart:async';

import 'package:flutter/material.dart';

import '../platform/local_backup.dart';

/// 设置页独立入口，保存中主应用会退出，完成后用户明确重新打开。
class LocalBackupPage extends StatefulWidget {
  /// 所有确认都由本路由持有，不需要工具箱初始化各模块正文。
  const LocalBackupPage({super.key});

  /// 预览身份与异步锁留在当前会话，避免确认另一个文件的旧结果。
  @override
  State<LocalBackupPage> createState() => _LocalBackupPageState();
}

class _LocalBackupPageState extends State<LocalBackupPage> {
  bool _busy = true, _rollback = false;
  String? _message;
  Map<String, Object?>? _preview;

  /// 只读取上次结果和回退资格，不扫描或复制业务数据。
  @override
  void initState() {
    super.initState();
    unawaited(_status());
  }

  /// 错误也可重试，不把失败当作“没有备份”或抹掉上次结果。
  Future<void> _status() async {
    // 读取维护状态期间冻结操作，避免回退指针尚未知就启动替换。
    setState(() => _busy = true);
    // 平台状态读取统一兜底，失败不推测为没有回退包。
    try {
      final data = await LocalBackup.platform.invokeMapMethod<String, Object?>(
        'status',
      );
      // 页面仍存在才发布结果，不让异步状态影响其他设置路由。
      if (mounted)
        // 回退资格与上次结果一起更新，按钮和说明保持一致。
        setState(() {
          _rollback = data?['rollback'] == true;
          _message = data?['result'] as String?;
        });
    } // 维护状态失败保持可见提示，用户可刷新而非冒险恢复。
    catch (_) {
      // 状态错误只更新当前页，关闭页面后不访问State。
      if (mounted) setState(() => _message = '本地维护状态读取失败，请重试。');
    } finally {
      // 状态读取结束解锁，平台失败也不能永久阻止重试。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 操作前说明真实进程边界、未保存输入与权限限制，用户确认后才打开系统保存器。
  Future<void> _export() async {
    // 已有维护流程时拒绝重入，避免两个系统选择器同时占用。
    if (_busy) return;
    // 从确认开始持锁，用户阅读警告期间也不能叠加操作。
    setState(() => _busy = true);
    // 确认和系统选位共用异常边界，取消不建立维护任务。
    try {
      final yes = await _confirm(
        '创建完整本地备份？',
        '备份含私人笔记、图片、书籍、账目、模板、脚本与偏好，不加密，不含浏览器Cookie/登录状态。\n\n请先保存所有编辑，停止秒表和听书、关闭计时浮窗并结束响铃。选择位置后应用会退出到维护窗口，待后台引擎全部结束才复制数据库；完成后需重新打开。\n\n备份期间不应依赖本应用的即时提醒。已成功暂存的表格/笔记恢复草稿及最近删除批注随数据库备份，仍留在输入弹窗或未暂存的编辑不在其中；秒表、听书和浮窗会话不会恢复。',
      );
      // 取消确认不打开保存器，也不建立维护门。
      if (yes != true || !mounted) return;
      await LocalBackup.platform.invokeMapMethod<String, Object?>('pickExport');
    } // 导出未启动只提示资格或保存位置问题，不声称备份成功。
    catch (_) {
      // 错误留在当前页供用户处理，业务根尚未进入替换。
      if (mounted) setState(() => _message = '备份未开始，请确认后台会话已停止、文件保存位置可写，再重试。');
    } finally {
      // 选择器结束后解锁，实际开始时由独立进程继续维护。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 选择恢复包只解压到独占暂存，校验成功后展示完整范围，尚不覆盖当前数据。
  Future<void> _pickRestore() async {
    // 选择恢复包期间互斥，避免预览身份被另一包替换。
    if (_busy) return;
    // 先冻结操作再释放旧暂存，确保后续预览属于本次文件。
    setState(() => _busy = true);
    try {
      // 重新选包前明确放弃上一次预览，清理只针对其随机暂存身份。
      await _discardPreview();
      final data = await LocalBackup.platform.invokeMapMethod<String, Object?>(
        'pickRestore',
      );
      // 只有有效校验结果才开放确认，系统取消不生成空预览。
      if (mounted && data != null)
        // 预览与校验说明一并发布，确认按钮不能指向上一份包。
        setState(() {
          _preview = data;
          _message = '备份全部文件、SHA-256与数据库完整性已校验。请检查下方范围，确认后才覆盖。';
        });
    } // 校验失败只提示未改当前数据，不保留可确认的错误包。
    catch (_) {
      // 平台异常反馈限定当前页面，原数据不因提示失败被改动。
      if (mounted)
        // 校验失败只显示原因，不能开放整包覆盖按钮。
        setState(() => _message = '所选备份校验失败或后台会话未结束，当前数据未改动。请重新选择本应用生成的完整备份。');
    } finally {
      // 解压或取消后释放选择锁，允许重新选取有效包。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 清理取消的预览不会删除业务原包、已导出文件或本地回退包。
  Future<void> _discardPreview() async {
    final token = _preview?['token'];
    // 暂存身份由平台颁发才清理，不传任意路径给原生层。
    if (token is String)
      await LocalBackup.platform.invokeMethod<void>(
        'discardStage',
        <String, Object?>{'token': token},
      );
    // 平台清理完成后再撤掉预览，避免页面仍能确认已删除包。
    if (mounted) setState(() => _preview = null);
  }

  /// 覆盖和回退共用预览确认，明确是整包替换而不是合并。
  Future<void> _restore({bool rollback = false}) async {
    // 忙碌或没有恢复预览时拒绝提交，回退另走已保存指针。
    if (_busy || (!rollback && _preview == null)) return;
    // 最终确认和启动维护期间独占入口，防止重复建立替换任务。
    setState(() => _busy = true);
    // 最终预览、警告和提交一起捕获，用户取消仍保留原包。
    try {
      final data = rollback
          ? await LocalBackup.platform.invokeMapMethod<String, Object?>(
              'rollbackPreview',
            )
          : _preview;
      // 无有效预览或页面已关闭就停止，不能在后台盲目覆盖。
      if (!mounted || data == null) return;
      final yes = await _confirm(
        rollback ? '整包回退到恢复前？' : '用此备份整包覆盖？',
        '${_describe(data)}\n\n当前全部业务数据库和附件将被此包替换，不合并。覆盖前会保留当前原包为新的本地回退副本。浏览器Cookie/登录状态保留当前设备状态，不从包恢复。\n\n请确认所有编辑已保存，停止秒表、听书、浮窗和响铃。应用将进入独立维护窗口；覆盖完成后重新打开，已有未来提醒会重排。系统权限和桌面快捷方式不随备份授予，仍须按设备实际状态核对。',
      );
      // 最后一次明确确认才交给原生建立维护门。
      if (yes != true || !mounted) return;
      await LocalBackup.platform.invokeMethod<void>(
        rollback ? 'rollback' : 'restore',
        <String, Object?>{
          // 仅普通恢复提交暂存身份，回退由平台读取本地完整包指针。
          if (!rollback) 'token': data['token'],
        },
      );
    } // 启动失败明确未覆盖，用户需先处理后台会话或重校验。
    catch (_) {
      // 错误仅在仍存活的备份页展示，不触发额外文件操作。
      if (mounted)
        // 这里只更新失败说明，资格问题解决后仍需用户再次明确确认。
        setState(() => _message = '整包维护未开始或回退包不可用，原数据未覆盖。请先结束后台会话并重新校验。');
    } finally {
      // 未进入维护时释放锁供重试，进入维护后由原生进程接管。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 预览只显示日期、数量与固定根名，不展示笔记标题、账目或浏览内容。
  String _describe(Map<String, Object?> data) {
    final time = data['createdAt'];
    return '生成时间：${time is num ? DateTime.fromMillisecondsSinceEpoch(time.toInt()).toLocal() : '未知'}\n版本：${data['appVersion']}\n文件数：${data['fileCount']}\n原始总大小：${data['bytes']} 字节\n数据库：${(data['databases'] as List?)?.join('、') ?? '无'}\n业务根：${(data['presentRoots'] as List?)?.join('、') ?? '无'}';
  }

  /// 滚动确认文案支持长范围，按钮始终可见，取消不会提交任何文件替换。
  Future<bool?> _confirm(String title, String text) => showDialog<bool>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: Text(title),
      content: SingleChildScrollView(child: Text(text)),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.pop(dialogContext, false),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(dialogContext, true),
          child: const Text('已了解并继续'),
        ),
      ],
    ),
  );

  /// 页面离开可清理预览，维护执行时由进程门接管，不在dispose发起覆盖动作。
  @override
  void dispose() {
    final token = _preview?['token'];
    // 只释放临时预览，已开始维护会结束主进程，不依赖这里清理。
    if (!_busy && token is String)
      unawaited(
        LocalBackup.platform
            .invokeMethod<void>('discardStage', <String, Object?>{
              'token': token,
            })
            .catchError((Object _) {}),
      );
    super.dispose();
  }

  /// 所有危险动作有独立确认；回退包保留在应用私有区，不随导出自动发送。
  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_busy,
    child: Scaffold(
      appBar: AppBar(
        title: const Text('完整本地备份与恢复'),
        actions: <Widget>[
          IconButton(
            tooltip: '刷新结果',
            onPressed: _busy ? null : _status,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: <Widget>[
          // 系统选择和校验期间显示进度，禁止同时发起其他维护。
          if (_busy) const LinearProgressIndicator(),
          const Text(
            '整包覆盖，不合并。备份未加密且含私人资料，请妥善保管。不包含浏览器Cookie/登录状态；系统权限、桌面已固定快捷方式、临时缓存和未保存输入不属于可迁移内容。最多32GiB原始文件、20万文件；空间不足或校验失败整份拒绝。',
          ),
          const SizedBox(height: 12),
          // 上次维护结果可选字核对，不把路径或正文放入页面。
          if (_message != null) SelectableText(_message!),
          const SizedBox(height: 12),
          FilledButton.icon(
            onPressed: _busy ? null : _export,
            icon: const Icon(Icons.save_alt),
            label: const Text('保存完整备份ZIP'),
          ),
          OutlinedButton.icon(
            onPressed: _busy ? null : _pickRestore,
            icon: const Icon(Icons.folder_open),
            label: const Text('选择备份并校验预览'),
          ),
          // 校验成功才显示范围与最终覆盖按钮，明确取消会清独占暂存。
          if (_preview != null) ...<Widget>[
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: SelectableText(_describe(_preview!)),
              ),
            ),
            FilledButton(
              onPressed: _busy ? null : () => _restore(),
              child: const Text('确认以预览包整包覆盖'),
            ),
            TextButton(
              onPressed: _busy ? null : _discardPreview,
              child: const Text('取消此次恢复预览'),
            ),
          ],
          const SizedBox(height: 24),
          const Text(
            '本地回退副本保留在应用私有区，卸载应用会一并移除。每次覆盖都保留原包；当前入口可回到最近一次覆盖前。请另外导出重要备份到安全位置。',
          ),
          OutlinedButton(
            onPressed: _busy || !_rollback
                ? null
                : () => _restore(rollback: true),
            child: const Text('预览并回退到上次恢复前'),
          ),
        ],
      ),
    ),
  );
}
