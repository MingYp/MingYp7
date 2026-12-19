// ─────────────────────────────────────────────────────────────
// 文件：lib/features/notes/notes_html_preview_page.dart
// 职责：笔记内 HTML/CSS/JS 代码块的一键预览页：用隔离的 WebView 加载并执行用户自己写的网页代码。
// 对外入口：NotesHtmlPreviewPage。
// 取舍：只加载笔记代码字符串，不读取或提交笔记正文；允许脚本执行以便预览效果，
//       但拦截顶层导航到外部协议/网页，防止预览页跳走或唤起其他应用。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';
import 'package:webview_flutter/webview_flutter.dart';

// #region 页面
/// 网页代码预览页：接收一段 HTML 代码并在 WebView 中运行。
class NotesHtmlPreviewPage extends StatefulWidget {
  /// 构造：html 为完整的 HTML/CSS/JS 代码字符串，title 用作栏标题。
  const NotesHtmlPreviewPage({super.key, required this.html, this.title = '网页预览'});

  /// 用户写在笔记代码块里的网页代码。
  final String html;

  /// 页面标题。
  final String title;

  /// 创建预览状态，由它持有 WebView 控制器。
  @override
  State<NotesHtmlPreviewPage> createState() => _NotesHtmlPreviewPageState();
}

/// 网页预览页的状态：WebView 控制器、加载标记与加载错误。
class _NotesHtmlPreviewPageState extends State<NotesHtmlPreviewPage> {
  late final WebViewController _controller;
  bool _loading = true;
  String? _error;

  /// 页面创建后配置 WebView：启用 JS、拦截顶层外部导航并加载 HTML 字符串。
  @override
  void initState() {
    super.initState();
    _controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setNavigationDelegate(
        NavigationDelegate(
          onPageFinished: (String url) {
            // 页面加载完成时若仍挂载才结束进度提示。
            if (mounted) setState(() => _loading = false);
          },
          onWebResourceError: (WebResourceError error) {
            // 主文档加载错误才显示错误文案，子资源失败不阻断预览。
            if (mounted && error.isForMainFrame == true) {
              setState(() {
                _loading = false;
                _error = '预览加载失败：${error.description}';
              });
            }
          },
          onNavigationRequest: (NavigationRequest request) {
            final String url = request.url;
            // 仅允许 about: 与 data: 地址，其余顶层跳转一律拦下，预览页不导航到外站。
            if (url.startsWith('about:') || url.startsWith('data:')) {
              return NavigationDecision.navigate;
            }
            // 拦截外部导航后提示，不在预览页中打开其他网页。
            if (mounted) {
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(content: Text('预览页已拦截外部页面跳转')),
              );
            }
            return NavigationDecision.prevent;
          },
        ),
      );
    // 加载用户代码字符串；空内容由页面直接提示，不创建空白 WebView。
    if (widget.html.trim().isNotEmpty) {
      _controller.loadHtmlString(widget.html);
    }
  }

  /// 重新加载当前预览，不修改原笔记内容或保存状态。
  void _reload() {
    setState(() {
      _loading = true;
      _error = null;
    });
    _controller.reload();
  }

  /// 页面布局：标题、错误提示（如有）、WebView 与口径说明。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final bool empty = widget.html.trim().isEmpty;
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.title),
        actions: <Widget>[
          IconButton(
            tooltip: '重新加载预览',
            onPressed: empty ? null : _reload,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          // 空代码直接提示用户先写 HTML，不创建无意义的 WebView。
          if (empty)
            const Expanded(
              child: Center(child: Text('这个 HTML 代码块还是空的，先在笔记里写入内容再预览。')),
            )
          // 有代码时显示 WebView 与加载/错误提示。
          else ...<Widget>[
            if (_loading) const LinearProgressIndicator(minHeight: 2),
            // 加载失败时显示错误说明，不把错误伪装成空白页。
            if (_error != null)
              Padding(
                padding: const EdgeInsets.all(12),
                child: Text(
                  _error!,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.error,
                  ),
                ),
              ),
            Expanded(child: WebViewWidget(controller: _controller)),
          ],
          Padding(
            padding: const EdgeInsets.all(8),
            child: Text(
              '仅运行笔记里的这段 HTML/CSS/JS；预览不会保存笔记，也不会自动打开外部网页。',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
// #endregion
