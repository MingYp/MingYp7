// ─────────────────────────────────────────────────────────────
// 文件：lib/features/browser/browser_source_page.dart
// 职责：网页源码查看页：展示从当前页面 DOM 取回的 HTML 文本，支持复制全文。
// 对外入口：BrowserSourcePage。
// 取舍：只读展示，不执行源码里的脚本；把来源尽量作为文本交给用户复制或另存。
//       源码来自渲染后的 DOM（outerHTML），不保证是服务器原始响应字节。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

// #region 页面
/// 网页源码查看页。
class BrowserSourcePage extends StatelessWidget {
  /// 构造：传入页面标题、网址与完整源码文本。
  const BrowserSourcePage({
    super.key,
    required this.title,
    required this.url,
    required this.source,
  });

  /// 页面标题，用于栏标题上显示当前网页名称。
  final String title;

  /// 源码所属网页的网址，便于核对复制的是哪一页。
  final String url;

  /// 完整的 HTML 源码文本（已解码的 outerHTML）。
  final String source;

  /// 把全文写入系统剪贴板并提示，页面已关闭时不再使用失效的 context。
  Future<void> _copy(BuildContext context) async {
    await Clipboard.setData(ClipboardData(text: source));
    // 异步写入期间页面可能已关闭，此时不再提示。
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('已复制网页源码')),
    );
  }

  /// 页面布局：源码来源说明 + 等宽可选择文本，可上下左右滚动查看长行。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(
        title: Text(title.isEmpty ? '网页源码' : '源码 · $title'),
        actions: <Widget>[
          IconButton(
            tooltip: '复制全部源码',
            onPressed: () => _copy(context),
            icon: const Icon(Icons.copy_all_outlined),
          ),
        ],
      ),
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 6),
            child: Text(
              '来源：$url\n这是浏览器渲染后的页面 DOM（outerHTML），不含服务器原始响应头与外部资源内容。',
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
          Expanded(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(12),
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: SelectableText(
                  source.isEmpty ? '（页面没有可显示的源码）' : source,
                  style: theme.textTheme.bodySmall?.copyWith(
                    fontFamily: 'monospace',
                    height: 1.4,
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
// #endregion
