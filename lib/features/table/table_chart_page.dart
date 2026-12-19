// ─────────────────────────────────────────────────────────────
// 文件：lib/features/table/table_chart_page.dart
// 职责：表格图表页：选择行列范围、标签列、数值列与图表类型（柱状图/折线图/饼图），实时预览。
// 对外入口：TableChartPage。
// 取舍：只读当前表格快照，不修改任何单元格、样式或数据库；公式结果可以画图，
//       非数字/空值/公式错误行跳过并提示数量；饼图只使用正数点。
// ─────────────────────────────────────────────────────────────

import 'dart:math' as math;

import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/material.dart';

import 'table_chart_domain.dart';
import 'table_domain.dart';

// #region 页面
/// 表格图表预览页：打开时基于当前文档快照生成所选数据范围的图表。
class TableChartPage extends StatefulWidget {
  /// 构造：doc 为只读表格快照，调用方不期望页面回写。
  const TableChartPage({super.key, required this.doc});

  /// 生成图表数据的自由表格快照。
  final TableDoc doc;

  /// 创建图表页状态，由它持有范围与列选择。
  @override
  State<TableChartPage> createState() => _TableChartPageState();
}

/// 图表页的状态：图表类型、行列范围输入与两列下拉选择。
class _TableChartPageState extends State<TableChartPage> {
  TableChartKind _kind = TableChartKind.bar;
  // 行号以 1 为起点方便用户对照表格，模型计算时再减一。
  late final TextEditingController _firstRow = TextEditingController(text: '1');
  late final TextEditingController _lastRow = TextEditingController(
    text: '${widget.doc.rowCount}',
  );
  late int _labelColumn = 0;
  // 默认数值列取第 2 列（若存在），否则退回第 1 列。
  late int _valueColumn = widget.doc.colCount > 1 ? 1 : 0;

  /// 释放两个行范围输入控制器；它们由本 State 创建，离开页面时必须释放。
  @override
  void dispose() {
    _firstRow.dispose();
    _lastRow.dispose();
    super.dispose();
  }

  /// 读取当前输入并生成图表数据；失败返回原因而不清空原表。
  (TableChartSeries?, String?) _series() {
    final int? first = int.tryParse(_firstRow.text.trim());
    final int? last = int.tryParse(_lastRow.text.trim());
    // 行号必须为正整数，空值或非数字不进行范围计算。
    if (first == null || last == null || first <= 0 || last <= 0) {
      return (null, '起始行与结束行需为从 1 开始的正整数');
    }
    try {
      return (
        buildTableChartSeries(
          widget.doc,
          firstRow: first - 1,
          lastRow: last - 1,
          labelColumn: _labelColumn,
          valueColumn: _valueColumn,
        ),
        null,
      );
    } on FormatException catch (error) {
      // 范围越界或反向时展示具体原因，不强行截断成另一段数据。
      return (null, error.message);
    } catch (error) {
      // 其他异常（如课程表）同样只提示，不影响原表。
      return (null, '$error');
    }
  }

  /// 页面布局：类型分段按钮 + 数据范围/列选择 + 错误提示 + 图表卡片 + 口径说明。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final (TableChartSeries? series, String? error) = _series();
    // 饼图只显示正数点；其他类型使用全部有效点。
    final List<TableChartPoint> points = series == null
        ? const <TableChartPoint>[]
        : _kind == TableChartKind.pie
        ? series.points.where((TableChartPoint point) => point.value > 0).toList()
        : series.points;
    return Scaffold(
      appBar: AppBar(title: const Text('表格图表')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: <Widget>[
          SegmentedButton<TableChartKind>(
            segments: <ButtonSegment<TableChartKind>>[
              // 三种图表类型各一个分段，切换只改本地显示，不改表格。
              for (final TableChartKind kind in TableChartKind.values)
                ButtonSegment<TableChartKind>(
                  value: kind,
                  label: Text(kind.label),
                ),
            ],
            selected: <TableChartKind>{_kind},
            onSelectionChanged: (Set<TableChartKind> selection) =>
                setState(() => _kind = selection.first),
          ),
          const SizedBox(height: 12),
          Card(
            margin: EdgeInsets.zero,
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  const Text('数据范围（行号从 1 开始，包含首尾行）'),
                  const SizedBox(height: 8),
                  Row(
                    children: <Widget>[
                      Expanded(
                        child: TextField(
                          controller: _firstRow,
                          keyboardType: TextInputType.number,
                          onChanged: (_) => setState(() {}),
                          decoration: const InputDecoration(
                            labelText: '起始行',
                            border: OutlineInputBorder(),
                            isDense: true,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: TextField(
                          controller: _lastRow,
                          keyboardType: TextInputType.number,
                          onChanged: (_) => setState(() {}),
                          decoration: const InputDecoration(
                            labelText: '结束行',
                            border: OutlineInputBorder(),
                            isDense: true,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: <Widget>[
                      Expanded(child: _columnDropdown('标签列（横轴/名称）', _labelColumn, (int v) => setState(() => _labelColumn = v))),
                      const SizedBox(width: 8),
                      Expanded(child: _columnDropdown('数值列（画图数据）', _valueColumn, (int v) => setState(() => _valueColumn = v))),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Text(
                    '空值、非数字与公式错误行会自动跳过；公式结果可以作为数值。当前表 ${widget.doc.rowCount} 行 × ${widget.doc.colCount} 列。',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
          // 范围无效或数据不足时显示原因，不画空图。
          if (error != null)
            Card(
              margin: EdgeInsets.zero,
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Text(
                  error,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.error,
                  ),
                ),
              ),
            )
          // 有效范围但无可用数值点（或饼图无正数）时给出空态。
          else if (points.isEmpty)
            const Card(
              margin: EdgeInsets.zero,
              child: Padding(
                padding: EdgeInsets.all(16),
                child: Text('所选范围内没有可画图的数值数据；请检查列选择或填写数字/公式。'),
              ),
            )
          else ...<Widget>[
            Card(
              margin: EdgeInsets.zero,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(8, 16, 16, 16),
                child: SizedBox(
                  height: 280,
                  child: switch (_kind) {
                    // 柱状图逐项对比；折线图按行序看趋势；饼图看正数占比例。
                    TableChartKind.bar => _barChart(theme, points),
                    TableChartKind.line => _lineChart(theme, points),
                    TableChartKind.pie => _pieChart(theme, points),
                  },
                ),
              ),
            ),
            const SizedBox(height: 8),
            Text(
              '有效数据点：${points.length} 个'
              '${series != null && series.skippedRows > 0 ? ' · 跳过 ${series.skippedRows} 行（空值/非数字/公式错误）' : ''}'
              '${_kind == TableChartKind.pie && series != null ? ' · 饼图只取正数点' : ''}',
              style: theme.textTheme.bodySmall,
            ),
            // 饼图在下方列图例，柱状/折线图靠底部标签与触摸提示识别。
            if (_kind == TableChartKind.pie) ...<Widget>[
              const SizedBox(height: 8),
              Wrap(
                spacing: 12,
                runSpacing: 6,
                children: <Widget>[
                  for (int i = 0; i < points.length; i++)
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Container(
                          width: 10,
                          height: 10,
                          decoration: BoxDecoration(
                            color: _sliceColor(theme, i),
                            shape: BoxShape.circle,
                          ),
                        ),
                        const SizedBox(width: 4),
                        Text('${points[i].label}（${_valueText(points[i].value)}）'),
                      ],
                    ),
                ],
              ),
            ],
          ],
          const SizedBox(height: 12),
          Text(
            '图表仅预览当前草稿中的数据，不会修改单元格或保存到数据库；关闭页面后不保留图表设置。修改数据请返回编辑页。',
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }

  /// 把列下标显示为 A、B、C… 的列字母（与表格编辑器一致）。
  String _columnLetter(int index) => String.fromCharCode(65 + index);

  /// 构建列选择下拉框：列出全部列，显示列字母与首行文字提示。
  Widget _columnDropdown(String label, int value, ValueChanged<int> onChanged) =>
      DropdownButtonFormField<int>(
        initialValue: value,
        isExpanded: true,
        decoration: InputDecoration(labelText: label, isDense: true),
        items: <DropdownMenuItem<int>>[
          // 每一列一项；首行有文字时作为列名提示。
          for (int col = 0; col < widget.doc.colCount; col++)
            DropdownMenuItem<int>(
              value: col,
              child: Text(
                '${_columnLetter(col)} 列'
                '${widget.doc.cellAt(0, col).text.trim().isEmpty ? '' : '（${widget.doc.cellAt(0, col).text.trim()}）'}',
                overflow: TextOverflow.ellipsis,
              ),
            ),
        ],
        onChanged: (int? next) {
          // 下拉框清空回调传入 null 时保持原列选择。
          if (next != null) onChanged(next);
        },
      );

  /// 图表提示文本：保留最多两位小数，去掉多余的 .00，超大/超小值用科学计数法。
  String _valueText(double value) {
    // 整数显示不带小数，其他值最多保留两位，避免提示冗长。
    if (value == value.roundToDouble()) return value.toStringAsFixed(0);
    return value.toStringAsFixed(2);
  }

  /// 饼图扇区颜色：从主题色生成一组可区分颜色，超出时循环使用。
  Color _sliceColor(ThemeData theme, int index) {
    final List<Color> palette = <Color>[
      theme.colorScheme.primary,
      Colors.teal.shade400,
      Colors.orange.shade400,
      Colors.purple.shade300,
      Colors.blue.shade300,
      Colors.red.shade300,
      Colors.green.shade500,
      Colors.brown.shade300,
    ];
    return palette[index % palette.length];
  }

  /// 构建柱状图：每行一根柱，底部每隔若干项显示标签，触摸看精确值。
  Widget _barChart(ThemeData theme, List<TableChartPoint> points) {
    final double minValue = points.map((TableChartPoint p) => p.value).reduce(math.min);
    final double maxValue = points.map((TableChartPoint p) => p.value).reduce(math.max);
    // 柱状图以 0 为基线，上下留少量空白；全为 0 时给 1 的显示范围。
    final double minY = math.min(0, minValue);
    final double maxY = math.max(0, maxValue) == minY ? minY + 1 : math.max(0, maxValue);
    final int labelStep = math.max(1, (points.length / 6).ceil());
    return BarChart(
      BarChartData(
        minY: minY,
        maxY: maxY,
        gridData: FlGridData(
          drawVerticalLine: false,
          getDrawingHorizontalLine: (_) => FlLine(
            color: theme.colorScheme.outlineVariant,
            strokeWidth: 0.5,
          ),
        ),
        borderData: FlBorderData(show: false),
        barTouchData: BarTouchData(
          touchTooltipData: BarTouchTooltipData(
            fitInsideHorizontally: true,
            fitInsideVertically: true,
            getTooltipColor: (_) => theme.colorScheme.inverseSurface,
            getTooltipItem: (BarChartGroupData group, int groupIndex, BarChartRodData rod, int rodIndex) {
              // 下标越界时不给提示，避免图表回调异常。
              if (groupIndex < 0 || groupIndex >= points.length) return null;
              return BarTooltipItem(
                '${points[groupIndex].label}\n${_valueText(points[groupIndex].value)}',
                TextStyle(color: theme.colorScheme.onInverseSurface),
              );
            },
          ),
        ),
        titlesData: FlTitlesData(
          topTitles: const AxisTitles(sideTitles: SideTitles(showTitles: false)),
          rightTitles: const AxisTitles(sideTitles: SideTitles(showTitles: false)),
          leftTitles: const AxisTitles(sideTitles: SideTitles(showTitles: false)),
          bottomTitles: AxisTitles(
            sideTitles: SideTitles(
              showTitles: true,
              reservedSize: 32,
              interval: 1,
              getTitlesWidget: (double value, TitleMeta meta) =>
                  _axisLabel(meta, value, points, labelStep),
            ),
          ),
        ),
        barGroups: <BarChartGroupData>[
          // 每个数据点一组，一根柱；颜色统一用主题主色。
          for (int i = 0; i < points.length; i++)
            BarChartGroupData(
              x: i,
              barRods: <BarChartRodData>[
                BarChartRodData(
                  toY: points[i].value,
                  color: theme.colorScheme.primary,
                  width: points.length > 20 ? 6 : 12,
                  borderRadius: BorderRadius.circular(2),
                ),
              ],
            ),
        ],
      ),
    );
  }

  /// 构建折线图：按表格行顺序连接各数值点，底部标签稀疏显示。
  Widget _lineChart(ThemeData theme, List<TableChartPoint> points) {
    final double minValue = points.map((TableChartPoint p) => p.value).reduce(math.min);
    final double maxValue = points.map((TableChartPoint p) => p.value).reduce(math.max);
    final double span = math.max(1, (maxValue - minValue).abs());
    final int labelStep = math.max(1, (points.length / 6).ceil());
    return LineChart(
      LineChartData(
        minY: minValue - span * 0.1,
        maxY: maxValue + span * 0.1,
        gridData: FlGridData(
          drawVerticalLine: false,
          getDrawingHorizontalLine: (_) => FlLine(
            color: theme.colorScheme.outlineVariant,
            strokeWidth: 0.5,
          ),
        ),
        borderData: FlBorderData(show: false),
        lineTouchData: LineTouchData(
          touchTooltipData: LineTouchTooltipData(
            fitInsideHorizontally: true,
            fitInsideVertically: true,
            getTooltipColor: (_) => theme.colorScheme.inverseSurface,
            getTooltipItems: (List<LineBarSpot> spots) => <LineTooltipItem?>[
              // 每个命中点按原始数据标签与数值显示提示。
              for (final LineBarSpot spot in spots) _lineTooltip(theme, spot, points),
            ],
          ),
        ),
        titlesData: FlTitlesData(
          topTitles: const AxisTitles(sideTitles: SideTitles(showTitles: false)),
          rightTitles: const AxisTitles(sideTitles: SideTitles(showTitles: false)),
          leftTitles: const AxisTitles(sideTitles: SideTitles(showTitles: false)),
          bottomTitles: AxisTitles(
            sideTitles: SideTitles(
              showTitles: true,
              reservedSize: 32,
              interval: 1,
              getTitlesWidget: (double value, TitleMeta meta) =>
                  _axisLabel(meta, value, points, labelStep),
            ),
          ),
        ),
        lineBarsData: <LineChartBarData>[
          LineChartBarData(
            spots: <FlSpot>[
              // 横轴为行序下标，纵轴为数值。
              for (int i = 0; i < points.length; i++) FlSpot(i.toDouble(), points[i].value),
            ],
            isCurved: false,
            color: theme.colorScheme.primary,
            barWidth: 3,
            dotData: FlDotData(show: points.length <= 20),
          ),
        ],
      ),
    );
  }

  /// 柱状/折线图共用底部标签：只在下标为整数且间隔为 labelStep 时显示，过越长标签截断。
  Widget _axisLabel(TitleMeta meta, double value, List<TableChartPoint> points, int labelStep) {
    final int index = value.round();
    // 非整数位置或越界下标不画标签。
    if ((value - index).abs() > 0.01 || index < 0 || index >= points.length) {
      return const SizedBox.shrink();
    }
    // 根据数据量间隔显示标签，避免柱子很多时文字互相挤压。
    if (index % labelStep != 0) return const SizedBox.shrink();
    final String label = points[index].label;
    final String short = label.runes.length > 5
        ? '${String.fromCharCodes(label.runes.take(5))}…'
        : label;
    return SideTitleWidget(meta: meta, child: Text(short, style: const TextStyle(fontSize: 10)));
  }

  /// 折线图单点提示文本；下标越界时返回 null 不在回调里抛错。
  LineTooltipItem? _lineTooltip(ThemeData theme, LineBarSpot spot, List<TableChartPoint> points) {
    final int index = spot.x.round();
    // 异常索引不绘制提示。
    if (index < 0 || index >= points.length) return null;
    return LineTooltipItem(
      '${points[index].label}\n${_valueText(points[index].value)}',
      TextStyle(color: theme.colorScheme.onInverseSurface),
    );
  }

  /// 构建饼图：每个正数点一个扇区，标题显示百分比，扇区颜色由调色板循环给出。
  Widget _pieChart(ThemeData theme, List<TableChartPoint> points) {
    final double total = points.fold(0, (double sum, TableChartPoint p) => sum + p.value);
    // 正数总和为 0 时无法计算比例，显示空态而不是除零或 NaN。
    if (total <= 0) return const Center(child: Text('饼图只显示正数点，当前没有正数数据。'));
    return PieChart(
      PieChartData(
        sectionsSpace: 2,
        centerSpaceRadius: 30,
        sections: <PieChartSectionData>[
          // 每个正数数据点一个扇区，标题为百分比（保留一位小数）。
          for (int i = 0; i < points.length; i++)
            PieChartSectionData(
              value: points[i].value,
              color: _sliceColor(theme, i),
              radius: 70,
              title: '${(points[i].value / total * 100).toStringAsFixed(1)}%',
              titleStyle: const TextStyle(
                fontSize: 10,
                color: Colors.white,
                fontWeight: FontWeight.w600,
              ),
            ),
        ],
      ),
    );
  }
}
// #endregion
