// 职责：表格编辑的纯快照比较与缩减影响计算，不读写数据库或界面状态。
// 对外入口：tableContentKey、removedTableCellCount。
// 取舍：更新时间和正在浏览的周次不算内容修改，避免只看课表也被要求保存。

import 'dart:convert';

import 'table_domain.dart';

/// 用规范化后的内容比较脏状态，恢复原值时解除未保存提醒。
String tableContentKey(TableDoc doc) =>
    jsonEncode(doc.copyWith(updatedAt: 0, currentWeek: 1).toJson());

/// 统计缩减后会失去文字、课程或排版的格子，供确认文案说明影响范围。
int removedTableCellCount(
  TableDoc doc, {
  required int rows,
  required int cols,
}) {
  final String empty = jsonEncode(const TableCellData().toJson());
  int count = 0;
  // 遍历原矩阵，只检查新尺寸之外的格子，不把保留区算进损失数量。
  for (int row = 0; row < doc.rowCount; row++) {
    // 同一格只计一次，即使同时缩减行和列也不重复提醒。
    for (int col = 0; col < doc.colCount; col++) {
      // 空白且没有排版改动的格子可直接移除；其余内容需要用户确认。
      if ((row >= rows || col >= cols) &&
          jsonEncode(doc.cellAt(row, col).toJson()) != empty) {
        count++;
      }
    }
  }
  return count;
}
