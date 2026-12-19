// ─────────────────────────────────────────────────────────────
// 文件：lib/pages/placeholder_page.dart
// 职责：统一的「功能尚未实现」占位页，是各入口在开工前的临时落点。
// 对外入口：PlaceholderPage（由 home_page.dart 跳转使用）。
// 取舍：各功能共用一个占位页而不是各写一个空页——减少重复文件；
//       页面只显示功能名，等真实页面写好后直接替换跳转目标即可。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

// #region 占位页
/// 占位页：标题显示功能名，正文提示尚未实现。
/// 选 StatelessWidget：内容完全由入参决定，无需状态。
class PlaceholderPage extends StatelessWidget {
  const PlaceholderPage({super.key, required this.title});

  /// 功能名，同时用作 AppBar 标题。
  final String title;

  /// 占位页布局：施工图标 + 「尚未实现」说明。
  ///
  /// 用施工图标配描边色，明确传达「还没做」而不是「坏了」，
  /// 避免用户以为功能出错。
  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(title)),
      body: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            // 施工图标 + 描边色：明确传达"还没做"而不是"坏了"。
            Icon(
              Icons.construction,
              size: 48,
              color: Theme.of(context).colorScheme.outline,
            ),
            const SizedBox(height: 12),
            Text('「$title」尚未实现'),
            const SizedBox(height: 4),
            // 用次要文字样式弱化副文案，主信息是功能名。
            Text('功能开发中，敬请期待', style: Theme.of(context).textTheme.bodySmall),
          ],
        ),
      ),
    );
  }
}
// #endregion
