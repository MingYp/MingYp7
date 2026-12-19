// 职责：列出用户显式保存的离线长文，读取完整文本后打开阅读页，确认后删除副本。
// 对外入口：BrowserOfflinePage；不加载 WebView 或发起网络请求。
// 取舍：摘要懒展示、正文按需读；操作锁覆盖路由和删除确认，避免旧快照重复操作。

import 'dart:async';

import 'package:flutter/material.dart';

import 'browser_reader_mode_page.dart';
import 'browser_reader_store.dart';

/// 离线纯文本库；所有内容来自用户主动保存的网页快照。
class BrowserOfflinePage extends StatefulWidget {
  /// 页面不接收网页控制器，离线打开不会偷偷刷新原网址。
  const BrowserOfflinePage({super.key});

  /// 列表快照和操作锁由本页持有。
  @override
  State<BrowserOfflinePage> createState() => _BrowserOfflinePageState();
}

/// 读取失败保留明确错误；删除只在写入成功后重读列表。
class _BrowserOfflinePageState extends State<BrowserOfflinePage> {
  List<BrowserOfflineArticle> _articles = const <BrowserOfflineArticle>[];
  bool _busy = false;
  String? _error;

  /// 首次进入只读离线摘要，不展开所有正文。
  @override
  void initState() {
    super.initState();
    unawaited(_run(_reload));
  }

  /// 统一互斥与错误处理，避免连点打开两篇持有同一旧快照的文章。
  Future<void> _run(Future<void> Function() action) async {
    // 路由或删除还没完成时拒绝重复操作。
    if (_busy || !mounted) return;
    // 先冻结列表并清旧错误，防止确认删除期间切换文章。
    setState(() {
      _busy = true;
      _error = null;
    });
    // 所有异步失败留在当前页，取消选择不计为失败。
    try {
      await action();
    } // 失败保留原列表，用户可以重试而不必重新抓取网页。
    catch (error) {
      // 页面仍在时提示；旧列表保留以便用户核对。
      if (mounted) setState(() => _error = '离线文章操作未完成：$error');
    } finally {
      // 成功失败都解锁，允许明确重试。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 重读摘要并整体发布，不逐篇加载正文造成列表等待。
  Future<void> _reload() async {
    final articles = await BrowserReaderStore.list();
    // 路由已销毁时不更新旧 State。
    if (mounted) setState(() => _articles = articles);
  }

  /// 按需读取并打开纯文本阅读，不执行文章里的链接或脚本。
  Future<void> _open(BrowserOfflineArticle article) => _run(() async {
    final paragraphs = await BrowserReaderStore.read(article.url);
    // 读取完成后确认宿主仍在，避免跨路由打开迟到页面。
    if (!mounted) return;
    await showBrowserReaderMode(
      context,
      title: article.title,
      url: article.url,
      paragraphs: paragraphs,
    );
    await _reload();
  });

  /// 明确说明只删离线副本，用户取消时不写库。
  Future<void> _delete(BrowserOfflineArticle article) => _run(() async {
    final bool? yes = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('删除离线副本？'),
        content: Text('“${article.title}”的离线正文将删除；原网页和收藏不变。'),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    // 取消确认或离页不执行删除。
    if (yes != true || !mounted) return;
    await BrowserReaderStore.delete(article.url);
    await _reload();
  });

  /// 空态、错误和摘要列表同页展示，列表按需构建以容纳长期积累的文章。
  @override
  Widget build(BuildContext context) => PopScope<void>(
    canPop: !_busy,
    child: Scaffold(
      appBar: AppBar(
        title: const Text('离线长文'),
        actions: <Widget>[
          IconButton(
            onPressed: _busy ? null : () => _run(_reload),
            tooltip: '刷新',
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: Column(
        children: <Widget>[
          const Padding(
            padding: EdgeInsets.all(12),
            child: Text('只保存主动抽取的纯文本，不含图片、脚本或登录状态。'),
          ),
          // 读取/保存异常不伪装成空库，用户可明确重试。
          if (_error != null)
            Padding(padding: const EdgeInsets.all(12), child: Text(_error!)),
          // 异步操作期间保留列表只读滚动能力。
          if (_busy) const LinearProgressIndicator(),
          Expanded(
            child: _articles.isEmpty
                ? const Center(child: Text('暂无离线文章，请在长文阅读页点“保存离线正文”。'))
                : ListView.builder(
                    itemCount: _articles.length,
                    itemBuilder: (context, index) {
                      final article = _articles[index];
                      return ListTile(
                        title: Text(
                          article.title.isEmpty ? article.url : article.title,
                        ),
                        subtitle: Text(
                          article.url,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                        onTap: _busy ? null : () => _open(article),
                        trailing: IconButton(
                          tooltip: '删除离线副本',
                          onPressed: _busy ? null : () => _delete(article),
                          icon: const Icon(Icons.delete_outline),
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    ),
  );
}
