// 职责：展示持久化的最近关闭页并返回用户选中的网址；入口BrowserClosedTabsPage。
// 取舍：只恢复URL和标题，重新加载网页，不保存表单、Cookie、登录状态或WebView历史栈。
import 'dart:async';

import 'package:flutter/material.dart';

import 'browser_closed_tabs.dart';
import 'browser_local_html_uri.dart';

/// 最近关闭页管理路由；恢复成功由调用方创建新的浏览标签。
class BrowserClosedTabsPage extends StatefulWidget {
  /// 列表页不持有浏览器控制器，关闭或清空不会影响当前标签。
  const BrowserClosedTabsPage({super.key});

  /// 读取和操作锁属于本路由，不向网页页面泄露状态。
  @override
  State<BrowserClosedTabsPage> createState() => _BrowserClosedTabsPageState();
}

class _BrowserClosedTabsPageState extends State<BrowserClosedTabsPage> {
  List<BrowserClosedTab> _items = const [];
  bool _loading = true, _busy = false;
  String? _error;

  /// 首帧后读取关闭元数据，失败不显示成空列表。
  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  /// 刷新最近关闭列表，当前路由仍在时才发布结果。
  Future<void> _load() async {
    // 读取过程中保留明确加载态，不能让空列表误导用户认为没有历史。
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final items = await BrowserClosedTabs.list();
      // 读取完成时页面可能已被返回键销毁。
      if (mounted) setState(() => _items = items);
    } catch (error) {
      // 读取失败不冒充没有关闭页，允许原地重试。
      // 数据库失败提供重试，原关闭元数据不被清空。
      if (mounted) setState(() => _error = '最近关闭页读取失败：$error');
    } finally {
      // 成功或失败均结束加载态，按钮状态与真实读取一致。
      if (mounted) setState(() => _loading = false);
    }
  }

  /// 恢复只返回URL，成功创建新标签后调用方再删除对应关闭记录。
  Future<void> _restore(BrowserClosedTab item) async {
    // 一个恢复流程中不允许再点其他关闭页，避免重复导航和重复删除。
    if (_busy || _loading) return;
    // 同步锁住选中动作，不等待下一帧才防止同一条记录重复恢复。
    setState(() => _busy = true);
    // 先返回网址，不在此页直接创建WebView，避免两个路由同时持有恢复状态。
    if (mounted) Navigator.of(context).pop(item);
  }

  /// 清空只影响最近关闭元数据，不删除普通访问历史或收藏。
  Future<void> _clear() async {
    // 空列表或已有操作时不发无意义删除请求。
    if (_busy || _loading || _items.isEmpty) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('清空最近关闭页？'),
        content: const Text('只删除恢复列表，不影响收藏、普通历史或网页登录状态。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('清空'),
          ),
        ],
      ),
    );
    // 未确认不改变当前列表，避免清空入口被误触。
    if (confirmed != true || !mounted) return;
    // 用户确认之后才进入删除态，清空期间不能再恢复旧列表项。
    setState(() => _busy = true);
    try {
      await BrowserClosedTabs.clear();
      // 数据库成功后才显示空列表，失败仍保留真实元数据。
      if (mounted) setState(() => _items = const []);
    } catch (error) {
      // 删除失败保留原列表，不能虚报最近关闭元数据已清空。
      // 清空失败给出可读反馈，不误报恢复记录已删除。
      if (mounted)
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('清空失败：$error')));
    } finally {
      // 任何结果都释放操作锁，允许刷新或返回。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 页面列表：网址和标题可辨认，恢复动作不承诺原页面现场仍存在。
  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('最近关闭页'),
      actions: [
        IconButton(
          tooltip: '清空最近关闭页',
          onPressed: _busy || _loading || _items.isEmpty ? null : _clear,
          icon: const Icon(Icons.delete_sweep_outlined),
        ),
      ],
    ),
    body: _loading
        ? const Center(child: CircularProgressIndicator())
        : _error != null
        ? Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(_error!, textAlign: TextAlign.center),
                TextButton.icon(
                  onPressed: _busy ? null : _load,
                  icon: const Icon(Icons.refresh),
                  label: const Text('重试'),
                ),
              ],
            ),
          )
        : _items.isEmpty
        ? const Center(child: Text('没有最近关闭页'))
        : ListView.separated(
            itemCount: _items.length,
            separatorBuilder: (_, _) => const Divider(height: 1),
            itemBuilder: (_, index) {
              final item = _items[index];
              return ListTile(
                leading: const Icon(Icons.tab_unselected_outlined),
                title: Text(
                  item.title.isEmpty ? item.url : item.title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                subtitle: Text(
                  browserLocalHtmlDisplayLabel(item.url),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                trailing: const Icon(Icons.restore_outlined),
                onTap: _busy ? null : () => _restore(item),
              );
            },
          ),
  );
}
