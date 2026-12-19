// 职责：统一列表空态和筛选无匹配的图标、文字层级与明确恢复动作。
// 对外入口：AppEmptyState；由页面决定业务文案和可用动作，不读取任何模块数据。
// 取舍：组件只自然增高，滚动由宿主列表负责，避免在 Sliver 或弹层里嵌套第二个滚动区。

import 'package:flutter/material.dart';

/// 只有完成加载后才展示真正的空态，读取错误仍交给各页面的重试状态处理。
class AppEmptyState extends StatelessWidget {
  /// 主动作可禁用但保留说明，让用户知道当前为什么没有可操作内容。
  const AppEmptyState({
    super.key,
    required this.icon,
    required this.title,
    this.message,
    this.actionLabel,
    this.onAction,
  });

  /// 空态图标，用来区分搜索无结果、没有数据或导入入口。
  final IconData icon;

  /// 简明主标题，说明当前为空的具体原因。
  final String title;

  /// 补充解释与下一步提示，可为空。
  final String? message;

  /// 主动作的可读文字，为空时不显示操作按钮。
  final String? actionLabel;

  /// 主动作回调，由业务页面按是否忙碌决定能否点击。
  final VoidCallback? onAction;

  /// 固定内容最大宽度并允许文字换行，宽屏和大字号仍保持清晰的阅读层级。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 440),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(icon, size: 40, color: theme.colorScheme.onSurfaceVariant),
              const SizedBox(height: 12),
              Text(
                title,
                textAlign: TextAlign.center,
                style: theme.textTheme.titleMedium,
              ),
              // 说明可省略，避免短空态重复显示两遍同义文案。
              if (message != null) ...<Widget>[
                const SizedBox(height: 6),
                Text(
                  message!,
                  textAlign: TextAlign.center,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
              // 动作名称存在才展示按钮；是否可点由页面真实的操作状态决定。
              if (actionLabel != null) ...<Widget>[
                const SizedBox(height: 12),
                FilledButton.tonal(
                  onPressed: onAction,
                  child: Text(actionLabel!),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
