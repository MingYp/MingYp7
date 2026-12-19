// ─────────────────────────────────────────────────────────────
// 文件：lib/features/table/table_chart_domain.dart
// 职责：从自由表格指定范围提取图表数据（标签列 + 数值列）的纯逻辑，不依赖图表库或界面。
// 对外入口：TableChartKind、TableChartPoint、TableChartSeries、buildTableChartSeries。
// 取舍：数值优先取公式求值结果，其次解析普通十进制文本；空值/非数字/公式错误行跳过并计数，
//       不把文字当 0 画进图表；图表范围包含首尾两行，列下标与表格坐标一致。
// ─────────────────────────────────────────────────────────────

import 'table_domain.dart';
import 'table_formula_domain.dart';

// #region 模型
/// 图表类型：柱状图、折线图与饼图。
enum TableChartKind {
  /// 柱状图：逐项对比数值大小。
  bar,

  /// 折线图：按行顺序看趋势。
  line,

  /// 饼图：看各项占正数总和的比例。
  pie,
}

/// 图表类型中文标签，界面分段按钮使用。
extension TableChartKindLabel on TableChartKind {
  /// 返回「柱状图」「折线图」或「饼图」。
  String get label => switch (this) {
    TableChartKind.bar => '柱状图',
    TableChartKind.line => '折线图',
    TableChartKind.pie => '饼图',
  };
}

/// 图表上的一个数据点：标签与数值（表格内解析出的 double，仅用于绘图）。
class TableChartPoint {
  /// 构造：label 为空时会由构建函数补成「第 N 行」。
  const TableChartPoint({required this.label, required this.value});

  /// 横轴/扇区标签。
  final String label;

  /// 数值；饼图只采用正数点。
  final double value;
}

/// 图表数据系列：有效数据点与跳过行计数。
class TableChartSeries {
  /// 构造：points 按表格原始行顺序排列，不重新排序。
  const TableChartSeries({
    required this.points,
    required this.skippedRows,
    required this.labelColumn,
    required this.valueColumn,
  });

  /// 有效数据点（顺序与表格行一致）。
  final List<TableChartPoint> points;

  /// 因空值、非数字或公式错误被跳过的行数。
  final int skippedRows;

  /// 标签列下标。
  final int labelColumn;

  /// 数值列下标。
  final int valueColumn;
}
// #endregion

// #region 数据提取
// 普通十进制数：允许正负号与小数，不接受单位、千分位或科学计数法。
final RegExp _chartNumberPattern = RegExp(
  r'^[+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)$',
);

/// 从表格的 [firstRow]..[lastRow] 行提取 [labelColumn] 标签与 [valueColumn] 数值。
///
/// 自动校验行范围与列；公式结果可直接作为数值，非数字/空值/公式错误行跳过并计数。
TableChartSeries buildTableChartSeries(
  TableDoc doc, {
  required int firstRow,
  required int lastRow,
  required int labelColumn,
  required int valueColumn,
}) {
  // 仅自由表格适合做通用图表，课程表请用课程提醒或导出图片。
  if (doc.kind != TableKind.free) throw ArgumentError('图表仅适用于自由表格');
  // 行列范围必须真实存在且按从小到大排列，反向范围不静默交换。
  if (firstRow < 0 ||
      lastRow < firstRow ||
      lastRow >= doc.rowCount ||
      labelColumn < 0 ||
      labelColumn >= doc.colCount ||
      valueColumn < 0 ||
      valueColumn >= doc.colCount) {
    throw const FormatException('请选择表内有效的起始行、结束行与标签/数值列');
  }
  final TableFormulaEvaluator evaluator = TableFormulaEvaluator(doc);
  final List<TableChartPoint> points = <TableChartPoint>[];
  int skipped = 0;
  // 按表格行顺序提取每个数据点，不重新排序或合并同类项。
  for (int row = firstRow; row <= lastRow; row++) {
    // 公式错误或空白数值行跳过并计数，不把错误当 0 画进图。
    final String? error = evaluator.errorAt(row, valueColumn);
    if (error != null) {
      skipped++;
      continue;
    }
    final String raw = evaluator.textAt(row, valueColumn).trim();
    final double? value = _chartNumberPattern.hasMatch(raw)
        ? double.tryParse(raw)
        : null;
    // 非数字、空值或无法解析的行跳过并计数。
    if (value == null || !value.isFinite) {
      skipped++;
      continue;
    }
    final String rawLabel = evaluator.textAt(row, labelColumn).trim();
    final String label = rawLabel.isEmpty ? '第 ${row + 1} 行' : rawLabel;
    points.add(TableChartPoint(label: label, value: value));
  }
  return TableChartSeries(
    points: List<TableChartPoint>.unmodifiable(points),
    skippedRows: skipped,
    labelColumn: labelColumn,
    valueColumn: valueColumn,
  );
}
// #endregion
