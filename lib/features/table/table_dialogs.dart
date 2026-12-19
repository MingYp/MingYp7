// ─────────────────────────────────────────────────────────────
// 文件：lib/features/table/table_dialogs.dart
// 职责：表格模块共用的命名、删除和行列缩减确认对话框。
// 对外入口：askSheetName、confirmDeleteSheet、confirmTableResize。
// 取舍：两个编辑器与列表页都要改名字，抽成同一函数避免三处校验规则漂移；
//       取消一律返回 null/false，调用方据返回值决定是否落库。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import 'table_domain.dart';
import 'table_edit_domain.dart';

// #region 行列缩减
/// 只在缩减会丢失已有内容或排版时确认，空白行列仍可直接移除。
Future<bool> confirmTableResize(
  BuildContext context,
  TableDoc doc, {
  required int rows,
  required int cols,
}) async {
  final int affected = removedTableCellCount(doc, rows: rows, cols: cols);
  // 没有用户内容受影响时直接允许，避免每次调整空模板都被弹窗打断。
  if (affected == 0) return true;
  final bool? confirmed = await showDialog<bool>(
    context: context,
    builder: (BuildContext dialogContext) => AlertDialog(
      title: const Text('移除末尾行列？'),
      content: Text(
        '将从末尾缩减到 $rows 行、$cols 列，影响 $affected 个有内容或排版的单元格。保存后会覆盖原表。',
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(false),
          child: const Text('保留'),
        ),
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(true),
          child: const Text('确认移除'),
        ),
      ],
    ),
  );
  return confirmed == true;
}
// #endregion

// #region 命名
/// 弹出改名对话框；返回去掉首尾空白的新名称，取消或留空返回 null。
Future<String?> askSheetName(
  BuildContext context, {
  required String initial,
  String title = '表格名称',
}) async {
  final TextEditingController controller = TextEditingController(text: initial);
  // 控制器必须存活到弹窗退出动画完成，不能await pop结果后立刻提前dispose。
  try {
    final route = DialogRoute<String>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: Text(title),
        content: TextField(
          controller: controller,
          autofocus: true,
          maxLength: 30,
          decoration: const InputDecoration(
            labelText: '名称',
            border: OutlineInputBorder(),
            isDense: true,
          ),
          onSubmitted: (String value) =>
              Navigator.of(dialogContext).pop(value.trim()),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () =>
                Navigator.of(dialogContext).pop(controller.text.trim()),
            child: const Text('确定'),
          ),
        ],
      ),
    );
    final String? result = await Navigator.of(context).push(route);
    await route.completed;
    // 空名称会让列表里出现无法辨认的项，直接当作取消。
    if (result == null || result.isEmpty) return null;
    return result;
  } finally {
    // 关闭动画结束后输入框已经卸载，此时释放不会触达仍绘制的EditableText。
    controller.dispose();
  }
}
// #endregion

// #region 删除确认
/// 删除前确认；默认不删除，用户明确点「删除」才返回 true。
Future<bool> confirmDeleteSheet(BuildContext context, String name) async {
  final bool? result = await showDialog<bool>(
    context: context,
    builder: (BuildContext dialogContext) => AlertDialog(
      title: const Text('删除这张表？'),
      content: Text('「$name」及其全部内容会被删除，且无法恢复。'),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(false),
          child: const Text('取消'),
        ),
        FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: Theme.of(dialogContext).colorScheme.error,
          ),
          onPressed: () => Navigator.of(dialogContext).pop(true),
          child: const Text('删除'),
        ),
      ],
    ),
  );
  return result ?? false;
}
// #endregion
