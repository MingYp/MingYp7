// 职责：下载清单查找、状态核对、明确重新下载及仅删除记录；入口BrowserDownloadHistoryPage。
// 取舍：重新下载仍经过原确认页，并使用当前站点登录信息，不承诺旧链接有效或断点续传。
import 'package:flutter/material.dart';

import 'browser_download_history.dart';
import 'browser_download_page.dart';

/// 清单保存元数据，不提供无法保证权限持久有效的“打开原文件”。
class BrowserDownloadHistoryPage extends StatefulWidget {
  /// 不依赖正在浏览的标签，打开后只查所属浏览器库。
  const BrowserDownloadHistoryPage({super.key});

  /// 列表、分页及导航锁仅属于当前页。
  @override
  State<BrowserDownloadHistoryPage> createState() =>
      _BrowserDownloadHistoryPageState();
}

class _BrowserDownloadHistoryPageState
    extends State<BrowserDownloadHistoryPage> {
  final _search = TextEditingController();
  List<Map<String, Object?>> _items = const [];
  bool _busy = false, _more = true;
  String? _error;
  String _submittedQuery = '';

  /// 用户进入清单才查库，不给普通网页首帧增加列表查询。
  @override
  void initState() {
    super.initState();
    _load();
  }

  /// 分页查询失败保留可辨认结果，新关键词须先重读第一页。
  Future<void> _load({bool append = false}) async {
    // 本页已有读写或导航时不并发分页，避免旧条件追加进新列表。
    if (_busy) return;
    // 读取开始同时清错和锁定分页，原结果暂留以便异常时核对。
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      // 追加沿用已提交关键词，输入框尚未提交的新词不混入旧结果。
      if (!append) _submittedQuery = _search.text;
      final rows = await BrowserDownloadHistory.list(
        query: _submittedQuery,
        offset: append ? _items.length : 0,
      );
      // 异步返回后仍有本页才发布，离页结果不能复活旧列表。
      if (mounted)
        // 一批记录与是否还有后页同时更新，避免新旧分页资格混用。
        setState(() {
          _items = append ? [..._items, ...rows] : rows;
          _more = rows.length == 100;
        });
    } // 清单读取异常单独呈现，不能解释成没有下载记录。
    catch (_) {
      // 页面仍挂载才报告读取失败，销毁后不访问旧状态。
      if (mounted) // 保留原记录并标错，用户可刷新而不必重新下载文件。
        setState(() => _error = '清单读取失败，请刷新重试');
    } finally // 任何读取出口都解除界面锁，失败仍允许明确刷新。
    {
      // 读取结束后只恢复当前页面操作，离页不再触发重绘。
      if (mounted) // 释放本次读取互斥，避免一次异常永久禁用刷新。
        setState(() => _busy = false);
    }
  }

  /// 删除只在确认后发生，重查第一页防止offset跳过记录。
  Future<void> _remove(Map<String, Object?> row) async {
    // 删除确认与其他操作互斥，不能连点同时处理不同旧记录。
    if (_busy) return;
    // 确认期间冻结列表，使对话框目标保持为同一真实主键。
    setState(() => _busy = true);
    // 确认、删除和错误反馈放在同一边界内，失败不扩大删除范围。
    try {
      final yes = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('仅移除下载记录？'),
          content: Text('${row['name']}\n已另存的文件不会删除，原网页不受影响。'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('保留'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('移除清单记录'),
            ),
          ],
        ),
      );
      // 只有用户明确确认才移除清单行，不删除已另存的外部文件。
      if (yes == true) {
        await BrowserDownloadHistory.remove(row['id'] as int);
      }
    } // 删除失败保留原行并提示刷新，不能伪装为已经移除。
    catch (_) {
      // 仅当前仍挂载的列表承接删除错误，关闭页面后不弹旧反馈。
      if (mounted) // 错误持续保留在清单页，用户可核对实际记录状态。
        setState(() => _error = '记录未移除，请刷新重试');
    } finally // 确认取消或提交完成都释放删除锁，不影响其他文件。
    {
      // 结束删除时复核挂载状态，避免操作结束后访问旧State。
      if (mounted) // 释放删除互斥，用户可重试或改查其他记录。
        setState(() => _busy = false);
    }
    // 无错误才重查第一页，避免用刷新掩盖刚发生的删除失败。
    if (mounted && _error == null) await _load();
  }

  /// 新页仍需用户再次点开始，不能因回看清单自动发送网络请求。
  Future<void> _redownload(String url) async {
    // 重下导航互斥，防止同时打开多个传输确认页。
    if (_busy) return;
    // 打开原下载确认页期间冻结清单，重新下载仍需用户明确开始。
    setState(() => _busy = true);
    // 等待下载路由完全结束，期间不修改旧清单或自动重发网址。
    try {
      await Navigator.of(context).push<void>(
        MaterialPageRoute(builder: (_) => BrowserDownloadPage(url: url)),
      );
    } finally // 返回清单统一刷新真实记录，不猜测传输页一定保存成功。
    {
      // 仍有本页才重读新下载记录，退出后不继续刷新界面。
      if (mounted) {
        // 先释放导航锁再重查，避免刷新被本次操作自己的忙碌标记拦住。
        setState(() => _busy = false);
        await _load();
      }
    }
  }

  /// 状态仅反映已经写入的证据，进程中断不猜测完成或自动重试。
  String _status(Object? status) => switch (status) {
    // 仅系统另存已返回成功才显示文件保存完成，不代表外部文件永久存在。
    'saved' => '系统另存已成功',
    // 传输完整仍不等于系统另存，离开原页后临时缓存不能继续作为文件。
    'downloaded' => '传输完整，未确认另存；离开原页缓存会清理',
    // 网络或磁盘失败保留未完成状态，不把部分字节当完整文件。
    'failed' => '传输未完成',
    // 明确取消与普通失败分别展示，便于用户决定是否重新下载。
    'cancelled' => '已取消传输',
    // 未取得收尾证据只说明状态未知，应用强停后不推测完成或自动重试。
    _ => '上次已开始，结束状态未确认',
  };

  /// 离页释放搜索文本，不启动后台传输。
  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  /// 懒构建记录卡片，网址可核对，重新下载和删除记录各需明确操作。
  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_busy,
    child: Scaffold(
      appBar: AppBar(title: const Text('下载清单')),
      body: ListView.builder(
        itemCount: _items.length + 2,
        itemBuilder: (context, index) {
          // 首行承载查询说明和控制，不把它当作一次下载记录。
          if (index == 0)
            return Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                children: [
                  const Text(
                    '只保留网址、名称、时间、大小和状态，不保存Cookie。重新下载从头开始；清单不代表外部文件仍存在。',
                  ),
                  TextField(
                    controller: _search,
                    enabled: !_busy,
                    onSubmitted: (_) => _load(),
                    decoration: const InputDecoration(labelText: '搜索文件名或网址'),
                  ),
                  TextButton(
                    onPressed: _busy ? null : () => _load(),
                    child: const Text('搜索/刷新'),
                  ),
                  // 正在读取时展示等待，旧记录不冒充已经刷新完成。
                  if (_busy) const LinearProgressIndicator(),
                  // 错误持续显示，用户能区分读取失败和空结果。
                  if (_error != null) Text(_error!),
                  // 当前读取成功且确实无匹配才显示空态，避免吞掉数据库异常。
                  if (!_busy && _error == null && _items.isEmpty)
                    const Text('当前没有匹配的下载记录'),
                ],
              ),
            );
          // 尾行只负责明确分页，不截断长期保存的下载记录。
          if (index == _items.length + 1)
            return _more && _items.isNotEmpty
                ? TextButton(
                    onPressed: _busy ? null : () => _load(append: true),
                    child: const Text('加载更多'),
                  )
                : const SizedBox(height: 24);
          final row = _items[index - 1];
          return Card(
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(row['name'] as String),
                  SelectableText(row['url'] as String),
                  Text(
                    '${_status(row['status'])}\n${row['received']}字节 / ${(row['total'] as int) < 0 ? '总大小未知' : '${row['total']}字节'}\n开始：${DateTime.fromMillisecondsSinceEpoch(row['started_at'] as int).toLocal()}\n更新：${DateTime.fromMillisecondsSinceEpoch(row['updated_at'] as int).toLocal()}',
                  ),
                  Wrap(
                    children: [
                      TextButton(
                        onPressed: _busy
                            ? null
                            : () => _redownload(row['url'] as String),
                        child: const Text('重新下载…'),
                      ),
                      TextButton(
                        onPressed: _busy ? null : () => _remove(row),
                        child: const Text('仅移除记录'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          );
        },
      ),
    ),
  );
}
