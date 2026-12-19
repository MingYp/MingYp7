// ─────────────────────────────────────────────────────────────
// 文件：lib/features/calc/calc_tool_scaffold.dart
// 职责：计算模块新增子工具页共用的页面骨架、分组卡片与复制按钮。
// 对外入口：CalcToolScaffold、CalcSectionCard、CalcCopyButton。
// 取舍：只统一外观与剪贴板提示，不藏业务状态；每个工具页仍自己持有输入控制器，
//       这样关闭页面后输入自然释放，也不会在工具之间串数据。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

// #region 页面骨架
/// 计算工具子页面的统一外壳：标题栏、返回按钮与可滚动正文。
class CalcToolScaffold extends StatelessWidget {
  /// 构造：传入页面标题与从上到下排列的正文组件。
  const CalcToolScaffold({
    super.key,
    required this.title,
    required this.children,
  });

  /// 页面标题，同时作为 AppBar 标题，便于用户确认当前在哪个工具里。
  final String title;

  /// 正文内容；统一放进带内边距的 ListView，长内容可滚动且不被键盘顶出边界。
  final List<Widget> children;

  /// 构建页面骨架；本组件不持有任何业务状态。
  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(title)),
      body: ListView(padding: const EdgeInsets.all(16), children: children),
    );
  }
}
// #endregion

// #region 分组卡片
/// 一张带标题的分组卡片：把同一工具的输入区或结果区聚在一起。
class CalcSectionCard extends StatelessWidget {
  /// 构造：标题必填，子组件按顺序竖排，可在标题右侧放一个小按钮。
  const CalcSectionCard({
    super.key,
    required this.title,
    required this.children,
    this.trailing,
  });

  /// 分组标题，例如「输入」或「结果」。
  final String title;

  /// 分组内部的子组件，统一占满卡片宽度。
  final List<Widget> children;

  /// 标题右侧的附加操作，例如复制按钮；为空时不占位。
  final Widget? trailing;

  /// 构建卡片；用标题行把可选操作固定在右上角，正文从标题下方开始。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            // 标题行：标题占满剩余宽度，只有显式传入操作时才追加在右侧。
            Row(
              children: <Widget>[
                Expanded(
                  child: Text(title, style: theme.textTheme.titleMedium),
                ),
                ?trailing,
              ],
            ),
            const SizedBox(height: 8),
            ...children,
          ],
        ),
      ),
    );
  }
}
// #endregion

// #region 复制按钮
/// 复制按钮：把一段结果文本写进系统剪贴板并给出明确反馈。
class CalcCopyButton extends StatelessWidget {
  /// 构造：要复制的文本必填；空文本时按钮自动禁用，避免复制空串。
  const CalcCopyButton({super.key, required this.text, this.label = '复制'});

  /// 需要写入剪贴板的完整文本。
  final String text;

  /// 按钮文字，默认「复制」；结果区可改成「复制结果」等更具体的说法。
  final String label;

  /// 构建按钮；点击后异步写剪贴板，成功才提示「已复制」。
  @override
  Widget build(BuildContext context) {
    return TextButton.icon(
      // 空文本没有复制价值，直接禁用可以避免用户误以为复制成功。
      onPressed: text.isEmpty
          ? null
          : () async {
              await Clipboard.setData(ClipboardData(text: text));
              // 异步写入期间页面可能已关闭，此时不再使用失效的 context。
              if (!context.mounted) return;
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(content: Text('已复制到剪贴板')),
              );
            },
      icon: const Icon(Icons.copy, size: 16),
      label: Text(label),
    );
  }
}
// #endregion
