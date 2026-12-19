// ─────────────────────────────────────────────────────────────
// 文件：lib/features/ebook/ebook_translation_dialog.dart
// 职责：展示取词翻译结果：原文、译文与复制按钮。
// 对外入口：showEbookTranslationResult。
// 取舍：只展示与复制，不写入批注或笔记（用户可自行决定是否保存）；
//       译文为空时显示「无可用译文」，不弹空白框。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

// #region 译文弹窗
/// 弹出取词翻译结果弹窗；返回后调用方继续阅读。
Future<void> showEbookTranslationResult(
  BuildContext context, {
  required String source,
  required String translated,
}) => showDialog<void>(
  context: context,
  builder: (BuildContext dialogContext) => AlertDialog(
    title: const Text('取词翻译'),
    content: SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            '原文',
            style: Theme.of(context).textTheme.labelMedium,
          ),
          const SizedBox(height: 4),
          SelectableText(source),
          const SizedBox(height: 12),
          Text(
            '译文',
            style: Theme.of(context).textTheme.labelMedium,
          ),
          const SizedBox(height: 4),
          // 译文为空时明确说明，不展示空白区域。
          SelectableText(
            translated.trim().isEmpty ? '无可用译文' : translated,
            style: Theme.of(context).textTheme.bodyLarge,
          ),
        ],
      ),
    ),
    actions: <Widget>[
      // 复制译文：写入剪贴板后给出提示，不自动关闭弹窗。
      TextButton.icon(
        onPressed: () async {
          await Clipboard.setData(ClipboardData(text: translated));
          if (dialogContext.mounted) {
            ScaffoldMessenger.of(dialogContext).showSnackBar(
              const SnackBar(content: Text('译文已复制')),
            );
          }
        },
        icon: const Icon(Icons.copy_outlined),
        label: const Text('复制译文'),
      ),
      TextButton(
        onPressed: () => Navigator.of(dialogContext).pop(),
        child: const Text('关闭'),
      ),
    ],
  ),
);
// #endregion
