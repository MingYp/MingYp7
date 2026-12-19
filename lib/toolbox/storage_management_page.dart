// 职责：空间分类采样、最近成功导出与旧回退副本逐份确认清理；入口StorageManagementPage。
// 取舍：统计和文件删除交原生固定边界；界面不解释私有路径，不开放业务正文、缓存或最近回退删除。
import 'dart:async';

import 'package:flutter/material.dart';

import '../platform/local_backup.dart';

/// 由设置显式打开，首页不预扫描书籍或附件目录。
class StorageManagementPage extends StatefulWidget {
  /// 不接收任意目录或删除路径，管理目标由平台固定白名单定义。
  const StorageManagementPage({super.key});

  /// 读取与删除共用互斥状态，避免旧副本选区在等待期间变化。
  @override
  State<StorageManagementPage> createState() => _StorageManagementPageState();
}

class _StorageManagementPageState extends State<StorageManagementPage> {
  Map<String, Object?>? _snapshot;
  bool _busy = false;
  String? _error, _notice;

  /// 进入后才向平台请求只读采样，不初始化任何业务数据库连接。
  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  /// 通道嵌套对象统一转为只读展示映射，不把来自页面的字符串当作文件系统路径。
  Map<String, Object?> _map(Object? value) =>
      (value as Map).cast<String, Object?>();

  /// 二进制单位仅用于展示，删除确认和累计始终保留真实整数字节。
  String _size(Object? value) {
    final bytes = (value as num?)?.toInt() ?? 0;
    // 小文件保留整数，避免被四舍五入显示成零占用。
    if (bytes < 1024) return '$bytes B';
    const labels = ['KiB', 'MiB', 'GiB', 'TiB'];
    double scaled = bytes / 1024;
    int index = 0;
    // 最大单位封顶仅改变显示，不截断实际统计值。
    while (scaled >= 1024 && index < labels.length - 1) {
      scaled /= 1024;
      index++;
    }
    return '${scaled.toStringAsFixed(2)} ${labels[index]}';
  }

  /// 本地完成时间明确包含日期，未知记录不伪造一次成功备份。
  String _time(Object? value) => value is num
      ? DateTime.fromMillisecondsSinceEpoch(value.toInt()).toLocal().toString()
      : '未知';

  /// 读取失败保留旧数据但禁用删除，避免未知维护状态下使用过期资格。
  Future<void> _load() async {
    // 页面互斥覆盖平台队列，不能同时扫描和删除两个副本。
    if (_busy) return;
    // 统计开始清错并冻结清理，防止用旧采样资格删除副本。
    setState(() {
      _busy = true;
      _error = null;
    });
    // 平台扫描与返回结构统一等待，未知结果不能当作全部零占用。
    try {
      final data = await LocalBackup.platform.invokeMapMethod<String, Object?>(
        'storageSnapshot',
      );
      // 平台没有给出有效统计时不把空映射当作全部零占用。
      if (data == null) throw StateError('统计不可用');
      // 页面退出后的采样不再发布给旧路由。
      if (mounted) setState(() => _snapshot = data);
    } catch (_) {
      // 维护繁忙、路径异常或目录暂时不可读时要求重试，原业务资料不受影响。
      if (mounted) setState(() => _error = '空间统计未完成。请先完成文件维护，再刷新重试；当前数据未改动。');
    } finally {
      // 错误状态继续限制删除，释放按钮以便用户主动重读。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 单独确认目标副本与字节数，平台随后仍会重查最新指针及未完成维护日志。
  Future<void> _delete(Map<String, Object?> item) async {
    // 最新副本不开放入口，错误或忙碌状态也不得使用旧采样发起删除。
    if (_busy || _error != null || item['protected'] == true) return;
    // 删除确认起独占维护操作，提示和实际提交保持同一目标身份。
    setState(() {
      _busy = true;
      _notice = null;
    });
    // 先核对单份身份与字节数再调用平台，失败不得声称副本完整清除。
    try {
      final yes = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('删除这一份旧回退副本？'),
          content: Text(
            '生成时间：${_time(item['createdAt'])}\n版本：${item['version']}\n副本身份：${item['id']}\n当前占用：${_size(item['bytes'])}（${item['bytes']}字节）\n\n只删除这份旧副本，无法撤销；当前业务资料和最近一次回退副本保留。',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('保留'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('删除此旧副本'),
            ),
          ],
        ),
      );
      // 系统返回与取消都保留副本，不把关闭弹窗当作删除许可。
      if (yes != true || !mounted) return;
      await LocalBackup.platform.invokeMethod<void>('deleteOldRollback', {
        'id': item['id'],
      });
      // 平台确认完整删除后才报告成功，刷新失败会另行说明统计状态。
      if (mounted) setState(() => _notice = '所选旧副本已删除，当前资料与最近一次回退保留。');
    } catch (_) {
      // 可能只删除了部分旧文件，不能声称副本完整清除或字节数已全部释放。
      if (mounted) setState(() => _notice = '清理未完整完成或资格已变化，请以下方刷新后的实际占用为准。');
    } finally {
      // 无论取消、失败或成功都重新读取，确认期间变化的保护资格不得沿用。
      if (mounted) {
        // 清理后释放页面锁并重新采样，保护资格必须以最新平台结果为准。
        setState(() => _busy = false);
        await _load();
      }
    }
  }

  /// 分类只显示文件体积采样；账目截图存于账本库，界面明确其合并计数口径。
  @override
  Widget build(BuildContext context) {
    final data = _snapshot;
    final groups = ((data?['groups'] as List?) ?? const []).map(_map).toList();
    final rollbacks = ((data?['rollbacks'] as List?) ?? const [])
        .map(_map)
        .toList();
    final export = data?['lastExport'] == null
        ? null
        : _map(data!['lastExport']);
    final total = groups.fold<int>(
      0,
      (sum, group) => sum + (group['bytes'] as num).toInt(),
    );
    return PopScope(
      canPop: !_busy,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('数据与备份管理'),
          actions: [
            IconButton(
              onPressed: _busy ? null : _load,
              tooltip: '刷新空间统计',
              icon: const Icon(Icons.refresh),
            ),
          ],
        ),
        body: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            const Text(
              '按文件字节采样，使用期间可能变化；以下合计只覆盖列出的范围，不等同于系统设置里的应用总大小。账目截图包含在记账数据库中，不重复计算。缓存只展示占用。',
            ),
            // 忙碌时冻结删除，用户可看到后台采样或清理仍在进行。
            if (_busy) const LinearProgressIndicator(),
            // 统计错误保留可见，旧采样仍仅供查看而不能用于删除。
            if (_error != null) Text(_error!),
            // 清理结果独立显示，刷新失败不吞掉已删除或部分完成的事实。
            if (_notice != null) Text(_notice!),
            Text('已统计范围合计：${_size(total)}'),
            Text('采样时间：${_time(data?['sampledAt'])}'),
            const SizedBox(height: 16),
            Text('最近一次成功导出', style: Theme.of(context).textTheme.titleMedium),
            // 历史版本没有独立导出记录，明确从本版开始记录而不推测旧操作是否成功。
            if (export == null)
              const Text('暂无记录；从本版开始，仅在完整备份写出成功后记录。')
            else
              SelectableText(
                '完成：${_time(export['completedAt'])}\n版本：${export['version']}\n备份文件：${_size(export['archiveBytes'])}\n原始文件：${export['fileCount']}个 · ${_size(export['sourceBytes'])}\n本记录不代表外部保存位置中的文件目前仍存在。',
              ),
            const SizedBox(height: 16),
            Text('分类占用', style: Theme.of(context).textTheme.titleMedium),
            // 单个分类显示实际文件数，数据库WAL也属于其所属模块占用。
            for (final group in groups)
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(group['label'] as String),
                subtitle: Text('${group['files']}个文件'),
                trailing: Text(_size(group['bytes'])),
              ),
            const SizedBox(height: 16),
            Text('本地回退副本', style: Theme.of(context).textTheme.titleMedium),
            const Text(
              '只允许逐份清理旧副本；最近一次回退受保护，存在未完成维护时禁止清理。副本保存在应用私有区，卸载应用也会移除。',
            ),
            // 空列表与读取失败分开，上方错误存在时不宣称没有副本。
            if (data != null && _error == null && rollbacks.isEmpty)
              const Text('暂无本地回退副本'),
            // 逐份展示回退身份与保护状态，删除按钮只对明确的旧副本开放。
            for (final item in rollbacks)
              Card(
                child: ListTile(
                  title: Text(
                    '${item['protected'] == true ? '最近一次 · 受保护' : '旧回退副本'} · ${_size(item['bytes'])}',
                  ),
                  subtitle: Text(
                    '${_time(item['createdAt'])}\n${item['version']}\n${item['id']}',
                  ),
                  isThreeLine: true,
                  trailing: item['protected'] == true
                      ? const Icon(Icons.lock_outline)
                      : IconButton(
                          tooltip: '删除这一份旧副本',
                          onPressed: _busy || _error != null
                              ? null
                              : () => _delete(item),
                          icon: const Icon(Icons.delete_outline),
                        ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
