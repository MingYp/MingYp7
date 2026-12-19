// ─────────────────────────────────────────────────────────────
// 文件：lib/features/ledger/ledger_reports_view.dart
// 职责：月报/年报、月支出对上月整月的环比、连续月份趋势及分类占比/排行。
// 对外入口：LedgerReportsView；使用记账快照、切月与导出回调，具体保存由父页面处理。
// 取舍：报表统计全部所选自然月/年，不受流水搜索干扰；转账不进入
//       收支。聚合交给纯 domain，只有图表渲染才把整数分转换成 double。
// ─────────────────────────────────────────────────────────────

import 'dart:math' as math;

import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/material.dart';

import '../../theme/app_widgets.dart';
import 'ledger_domain.dart';
import 'ledger_insights_domain.dart';

// #region 报表页面
/// 独立报表视图；父页面负责数据刷新及保存，本视图只持有月/年与分类图切换状态。
class LedgerReportsView extends StatefulWidget {
  /// 复用父页面的完整快照和所选月份，不为导出另建一套浏览范围。
  const LedgerReportsView({
    super.key,
    required this.snapshot,
    required this.month,
    required this.onMonthChanged,
    required this.onExportMonth,
    required this.exportingMonth,
  });

  /// 全部本地记账数据；账户转账不会加入收支统计。
  final LedgerSnapshot snapshot;

  /// 父页面共享的月份，切到年报时取其自然年。
  final String month;

  /// 只切换显示范围，不修改任何账目日期。
  final ValueChanged<String> onMonthChanged;

  /// 仅月报提供导出；快照不可用或已有导出操作时禁用按钮。
  final VoidCallback? onExportMonth;

  /// 父页面持有保存状态，切换月/年报不会重置正在进行的导出。
  final bool exportingMonth;

  /// 创建报表视图状态；月/年切换与分类类型选择都活在下面那个 State 里。
  @override
  State<LedgerReportsView> createState() => _LedgerReportsViewState();
}

/// 记账报表视图的状态：月报/年报切换与支出分类类型切换。
///
/// 这两个选择都是**本视图私有**的：切到别的页签再回来保持原样，
/// 但不会影响流水页的筛选或预算页的月份。
class _LedgerReportsViewState extends State<LedgerReportsView> {
  // 报表范围与分类类型独立，切收入图不能影响预算或流水筛选。
  bool _annual = false;
  int _categoryType = 0;
  // 对工资的「应发」输入只在本视图会话保留，不写账本也不自动扣款。
  final TextEditingController _expectedSalary = TextEditingController();

  /// 释放应发工资输入控制器；它由本 State 创建，离开报表视图时必须自己释放。
  @override
  void dispose() {
    _expectedSalary.dispose();
    super.dispose();
  }

  /// 报表布局：范围切换 + 月份/年份导航 + 汇总卡 + 环比 + 趋势 + 分类构成。
  ///
  /// 月份下界不足六个月时只画真实存在的月份，
  /// 否则会构造出 0000 年这种不存在的趋势点。
  @override
  Widget build(BuildContext context) {
    final String year = widget.month.substring(0, 4);
    final String prefix = _annual ? '$year-' : '${widget.month}-';
    final List<EntryRecord> entries = widget.snapshot.reportEntries
        .where((EntryRecord record) => record.date.startsWith(prefix))
        .toList();
    final LedgerSummary summary = summarizeEntries(entries);
    // 年份下界不足六个月时只画合法月份，不能构造不存在的 0000 年。
    final int availableMonths =
        (int.parse(year) - 1) * 12 + int.parse(widget.month.substring(5, 7));
    final List<MonthPoint> points = monthlyTrend(
      widget.snapshot.reportEntries,
      currentMonth: _annual ? '$year-12' : widget.month,
      months: _annual ? 12 : (availableMonths < 6 ? availableMonths : 6),
    );
    // 存款可支撑月数：净资产 ÷ 最近 3 个完整自然月的平均支出。
    final SavingsRunway runway = ledgerSavingsRunway(
      widget.snapshot,
      currentMonth: widget.month,
    );
    // 资产曲线：截至所选月份的近 12 个月（年报为 24 个月）月末净资产。
    final List<NetWorthPoint> netWorth = ledgerNetWorthSeries(
      widget.snapshot,
      endMonth: widget.month,
      months: _annual ? 24 : 12,
    );
    // 对工资：本月「工资」类收入合计作为实际到账，与用户输入的应发比较。
    final int actualSalaryCents = summarizeEntries(
      entries.where(
        (EntryRecord entry) => entry.isIncome && entry.category.contains('工资'),
      ),
    ).incomeCents;
    final int? expectedSalaryCents = parseAmountToCents(_expectedSalary.text);
    return ListView(
      key: const PageStorageKey<String>('ledger-reports'),
      // 左右留白与「流水」页一致：切换标签时卡片的位置不跳动。
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 100),
      children: <Widget>[
        // 月报 / 年报切换：切换后范围与图表点数都跟着变。
        SegmentedButton<bool>(
          segments: const <ButtonSegment<bool>>[
            ButtonSegment<bool>(
              value: false,
              label: Text('月报'),
              icon: Icon(Icons.calendar_month),
            ),
            ButtonSegment<bool>(
              value: true,
              label: Text('年报'),
              icon: Icon(Icons.date_range),
            ),
          ],
          selected: <bool>{_annual},
          onSelectionChanged: (Set<bool> selection) =>
              // 切换年报只改变显示聚合维度，不修改明细日期窗口。
              setState(() => _annual = selection.first),
        ),
        const SizedBox(height: 12),
        // 期间导航：左右箭头按当前粒度移动一个月或一年，边界时禁用。
        // 「本月」跳回当前月份，不管当前在看哪个月。
        Row(
          children: <Widget>[
            IconButton(
              tooltip: _annual ? '上一年' : '上个月',
              onPressed: _canShift(-1) ? () => _shift(-1) : null,
              icon: const Icon(Icons.chevron_left),
            ),
            Expanded(
              child: Text(
                _annual ? '$year 年' : widget.month,
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.titleLarge,
              ),
            ),
            IconButton(
              tooltip: _annual ? '下一年' : '下个月',
              onPressed: _canShift(1) ? () => _shift(1) : null,
              icon: const Icon(Icons.chevron_right),
            ),
            TextButton(
              onPressed: () => widget.onMonthChanged(monthKey(DateTime.now())),
              child: const Text('本月'),
            ),
          ],
        ),
        // CSV明确导出所选月，年报下不暗中选择某个月份。
        if (!_annual) ...<Widget>[
          // 说明在左、导出按钮在右同排一行，不再上下挤在一起；大字模式下说明自己换行。
          // 导出取报表选中的整个月，单独标明转账，不把这份文件当成收支汇总。
          Row(
            children: <Widget>[
              const Expanded(
                child: AppCaption(
                  'CSV 含所选月的收入、支出、退款和转账；退款单列，关联恢复请用完整备份。',
                  padding: EdgeInsets.zero,
                ),
              ),
              const SizedBox(width: 8),
              OutlinedButton.icon(
                // 压到与单行说明差不多高，标题区不会被按钮撑得太高。
                style: OutlinedButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                ),
                onPressed: widget.onExportMonth,
                icon: const Icon(Icons.file_download_outlined, size: 18),
                label: Text(widget.exportingMonth ? '正在导出…' : '导出所选月 CSV'),
              ),
            ],
          ),
          const SizedBox(height: 12),
        ],
        // 概览卡片：结余 + 收入 / 支出。
        _SummaryCard(summary: summary, annual: _annual),
        const SizedBox(height: 12),
        // 存款能撑几个月：待业或收入中断时按近 3 个完整月支出估算可支撑时间。
        _RunwayCard(runway: runway),
        // 对工资只在月报显示，避免用某个月工资与全年收入混比。
        if (!_annual) ...<Widget>[
          const SizedBox(height: 12),
          _SalaryCheckCard(
            month: widget.month,
            expectedController: _expectedSalary,
            actualCents: actualSalaryCents,
            expectedCents: expectedSalaryCents,
            // 应发输入变化时刷新报表视图，重新计算差额行。
            onChanged: () => setState(() {}),
          ),
        ],
        // 与上月支出对比只在月报出现：年报没有「上一个年」的同粒度对比需求。
        if (!_annual) ...<Widget>[
          const SizedBox(height: 12),
          _ExpenseComparisonCard(
            comparison: compareLedgerMonthExpenses(
              widget.snapshot.reportEntries,
              month: widget.month,
            ),
          ),
        ],
        const SizedBox(height: 12),
        // 趋势柱状图：点柱可看当月精确金额。
        _TrendCard(points: points, annual: _annual),
        const SizedBox(height: 12),
        // 资产曲线：净资产随月份的变化，内部转账不影响曲线。
        _AssetCurveCard(points: netWorth),
        const SizedBox(height: 12),
        // 分类分析卡片：支出/收入分类切换 + 环形占比图。
        Card(
          // 不带外边距：与页面标题、说明文字的左缘对齐。
          margin: EdgeInsets.zero,
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text('分类分析', style: Theme.of(context).textTheme.titleMedium),
                const SizedBox(height: 12),
                SegmentedButton<int>(
                  segments: const <ButtonSegment<int>>[
                    ButtonSegment<int>(value: 0, label: Text('支出分类')),
                    ButtonSegment<int>(value: 1, label: Text('收入分类')),
                  ],
                  selected: <int>{_categoryType},
                  onSelectionChanged: (Set<int> selection) =>
                      // 分类图切换收支仅使用本次快照汇总，不重复查询全部备注。
                      setState(() => _categoryType = selection.first),
                ),
                const SizedBox(height: 16),
                // key 带上范围与类型：范围或类型一变就重建，
                // 避免上一个范围的选中扇区被复用。
                _CategoryBreakdown(
                  // 范围变化后重置选中扇区，避免高亮被复用到另一个分类。
                  key: ValueKey<String>('$prefix-$_categoryType'),
                  entries: entries,
                  categories: widget.snapshot.categories,
                  type: _categoryType,
                ),
              ],
            ),
          ),
        ),
        // 年度明细表只在年报出现，月报已经由图表说清。
        if (_annual) ...<Widget>[
          const SizedBox(height: 12),
          _MonthlyTable(points: points),
        ],
        const SizedBox(height: 12),
        // 口径说明：按记账日期归属；转账不计收支；停用分类仍保留历史金额。
        Text(
          '按记账日期统计全部${_annual ? '当年' : '当月'}收支；转账不计收支。分类改名会同步历史报表，停用分类仍保留历史金额。',
          style: Theme.of(context).textTheme.bodySmall
              ?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
        ),
      ],
    );
  }

  // 四位日期键不能越过 0001～9999，边界按钮禁用而不是产生非法月份。
  bool _canShift(int direction) {
    final int year = int.parse(widget.month.substring(0, 4));
    final int month = int.parse(widget.month.substring(5, 7));
    final int total = (year - 1) * 12 + month - 1;
    final int next = total + direction * (_annual ? 12 : 1);
    return next >= 0 && next < 9999 * 12;
  }

  /// 切换到上/下一个月或年。
  ///
  /// 年报时步长是 12 个月，月报时是 1 个月；
  /// 最终仍由父页面统一持有月份，本视图不自己存。
  void _shift(int direction) => widget.onMonthChanged(
    shiftMonthKey(widget.month, direction * (_annual ? 12 : 1)),
  );
}
// #endregion

// #region 存款可支撑月数与对工资
/// 存款可支撑月数卡片：净资产 ÷ 近 3 个完整自然月平均支出。
class _RunwayCard extends StatelessWidget {
  /// 构造：runway 已由纯函数算好，卡片只负责展示。
  const _RunwayCard({required this.runway});

  /// 存款可支撑月数摘要。
  final SavingsRunway runway;

  /// 卡片布局：标题、结果或空态说明、口径说明。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final bool hasSpending = runway.averageMonthlyExpenseCents > 0;
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text('存款能撑几个月', style: theme.textTheme.titleMedium),
            const SizedBox(height: 8),
            // 近几个月没有支出记录时无法估算，不显示无穷大或 0 个月。
            if (!hasSpending)
              const Text('近几个完整月没有支出记录，暂时无法估算可支撑月数。')
            else ...<Widget>[
              FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerLeft,
                child: Text(
                  '约 ${runway.months.toStringAsFixed(1)} 个月',
                  style: theme.textTheme.headlineSmall?.copyWith(
                    color: theme.colorScheme.primary,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              const SizedBox(height: 6),
              Text(
                '当前净资产 ¥${centsToDisplay(runway.netWorthCents)} ÷ 近 ${runway.lookbackMonths} 个完整月平均支出 ¥${centsToDisplay(runway.averageMonthlyExpenseCents)}/月',
              ),
            ],
            const SizedBox(height: 8),
            Text(
              '净资产 = 全部账户期初余额 + 累计收入 − 累计支出；平均支出取所选月之前 ${runway.lookbackMonths} 个完整自然月，当月未过完不计入。结果只是估算，不构成财务建议。',
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 对工资卡片：输入应发工资并与本月「工资」类实际到账比较差额。
class _SalaryCheckCard extends StatelessWidget {
  /// 构造：传入月份、输入控制器、实际到账与应发解析结果。
  const _SalaryCheckCard({
    required this.month,
    required this.expectedController,
    required this.actualCents,
    required this.expectedCents,
    required this.onChanged,
  });

  /// 所选月份 yyyy-MM。
  final String month;

  /// 应发工资输入框控制器，由报表视图持有并在离页时释放。
  final TextEditingController expectedController;

  /// 本月工资类收入合计（分），作为实际到账。
  final int actualCents;

  /// 应发工资解析结果（分）；输入为空或非法时为 null。
  final int? expectedCents;

  /// 输入变化回调，用于触发报表视图重建以刷新差额。
  final VoidCallback onChanged;

  /// 卡片布局：应发输入 + 实际到账 + 差额或提示。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final int? expected = expectedCents;
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Text('对工资（$month）', style: theme.textTheme.titleMedium),
            const SizedBox(height: 8),
            TextField(
              controller: expectedController,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              onChanged: (_) => onChanged(),
              decoration: const InputDecoration(
                labelText: '应发工资（元，仅本次比较）',
                helperText: '最多两位小数；不保存，不写入账本',
                border: OutlineInputBorder(),
                isDense: true,
              ),
            ),
            const SizedBox(height: 10),
            Text('实际到账（本月工资类收入合计）：¥${centsToDisplay(actualCents)}'),
            const SizedBox(height: 6),
            // 没有填写或应发格式非法时不比较，避免把空输入当成 0 元。
            if (expected == null)
              Text(
                '填写有效应发金额后显示差额。',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              )
            else ...<Widget>[
              Text(
                '差额（应发 − 实际到账）：¥${centsToDisplay(expected - actualCents)}',
                style: theme.textTheme.bodyMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                  color: theme.colorScheme.primary,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                '正数表示到手少于应发（五险一金、个税等）；只统计本月收入分类名含「工资」的流水，未扣除项明细请以工资条为准。',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
// #endregion

// #region 资产曲线
/// 净资产随时间变化的折线图卡片：数据点来自月末净资产纯函数。
class _AssetCurveCard extends StatelessWidget {
  /// 构造：points 为按月份升序的净资产点（分），至少有一个点。
  const _AssetCurveCard({required this.points});

  /// 月末净资产序列。
  final List<NetWorthPoint> points;

  /// 卡片布局：标题 + 折线图 + 最新值与口径说明。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final NetWorthPoint latest = points.isEmpty
        ? const NetWorthPoint(month: '', netWorthCents: 0)
        : points.last;
    // 图表使用元为单位的 double，tooltip 仍回查原始整数分保证精度。
    final List<double> values = <double>[
      // 每个月末净资产分转元，仅用于折线纵坐标。
      for (final NetWorthPoint point in points) point.netWorthCents / 100,
    ];
    final double minValue = values.isEmpty ? 0 : values.reduce(math.min);
    final double maxValue = values.isEmpty ? 0 : values.reduce(math.max);
    // 上下各留一点余量，曲线贴边时不至于被网格线遮住。
    final double padding = math.max(1, (maxValue - minValue).abs() * 0.08);
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text('资产曲线（月末净资产）', style: theme.textTheme.titleMedium),
            const SizedBox(height: 6),
            Text(
              '最新 ${latest.month}：¥${centsToDisplay(latest.netWorthCents)}',
              style: theme.textTheme.bodyMedium?.copyWith(
                fontWeight: FontWeight.w600,
                color: theme.colorScheme.primary,
              ),
            ),
            const SizedBox(height: 16),
            // 空序列不会出现（至少一个点），仍按高度约束绘制避免布局异常。
            SizedBox(
              height: 200,
              child: LineChart(
                LineChartData(
                  minY: points.isEmpty ? 0 : minValue - padding,
                  maxY: points.isEmpty ? 1 : maxValue + padding,
                  gridData: FlGridData(
                    drawVerticalLine: false,
                    getDrawingHorizontalLine: (_) => FlLine(
                      color: theme.colorScheme.outlineVariant,
                      strokeWidth: 0.5,
                    ),
                  ),
                  borderData: FlBorderData(show: false),
                  titlesData: FlTitlesData(
                    topTitles: const AxisTitles(
                      sideTitles: SideTitles(showTitles: false),
                    ),
                    rightTitles: const AxisTitles(
                      sideTitles: SideTitles(showTitles: false),
                    ),
                    leftTitles: const AxisTitles(
                      sideTitles: SideTitles(showTitles: false),
                    ),
                    bottomTitles: AxisTitles(
                      sideTitles: SideTitles(
                        showTitles: true,
                        reservedSize: 28,
                        interval: 1,
                        getTitlesWidget: (double value, TitleMeta meta) {
                          final int index = value.round();
                          // 只在整数下标处画「月」标签，越界或小数位置不画。
                          if ((value - index).abs() > 0.01 ||
                              index < 0 ||
                              index >= points.length) {
                            return const SizedBox.shrink();
                          }
                          return SideTitleWidget(
                            meta: meta,
                            child: Text(points[index].month.substring(5)),
                          );
                        },
                      ),
                    ),
                  ),
                  lineTouchData: LineTouchData(
                    touchTooltipData: LineTouchTooltipData(
                      fitInsideHorizontally: true,
                      fitInsideVertically: true,
                      getTooltipColor: (_) => theme.colorScheme.inverseSurface,
                      getTooltipItems: (List<LineBarSpot> touched) => <LineTooltipItem?>[
                        // 每个命中点都按原始整数分显示月份与净资产。
                        for (final LineBarSpot spot in touched)
                          _assetTooltip(theme, spot),
                      ],
                    ),
                  ),
                  lineBarsData: <LineChartBarData>[
                    LineChartBarData(
                      spots: <FlSpot>[
                        // 横轴为月份下标，纵轴为净资产（元）。
                        for (int index = 0; index < values.length; index++)
                          FlSpot(index.toDouble(), values[index]),
                      ],
                      isCurved: false,
                      color: theme.colorScheme.primary,
                      barWidth: 3,
                      dotData: FlDotData(show: points.length <= 12),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 8),
            Text(
              '净资产 = 全部账户期初余额 + 累计收入 − 累计支出；账户间转账只是内部搬移，不影响曲线；按记账日期归属月份，停用账户也计入。',
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 构造一个数据点的提示文本；下标越界时返回 null 而不在图表回调里抛错。
  LineTooltipItem? _assetTooltip(ThemeData theme, LineBarSpot spot) {
    final int index = spot.x.round();
    // 异常索引不绘制提示，避免图表回调崩溃。
    if (index < 0 || index >= points.length) return null;
    final NetWorthPoint point = points[index];
    return LineTooltipItem(
      '${point.month}\n净资产 ¥${centsToDisplay(point.netWorthCents)}',
      TextStyle(
        color: theme.colorScheme.onInverseSurface,
        fontWeight: FontWeight.w600,
      ),
    );
  }
}
// #endregion

// #region 收支概览
// 结余是期间收入减支出，不冒充账户总资产；金额自适应缩放避免窄屏溢出。
class _SummaryCard extends StatelessWidget {
  /// 构造：summary 是区间汇总，annual 决定是「年度」还是「月度」措辞。
  const _SummaryCard({required this.summary, required this.annual});

  /// 该区间的收支汇总。
  final LedgerSummary summary;

  /// 是否为年报口径，只影响标题文案。
  final bool annual;

  /// 结余卡片：标题 + 大号结余 + 收入/支出两栏。
  ///
  /// 结余只是「期间收入减支出」，不是账户总资产——
  /// 这点靠文案区分，不能让用户误以为是余额。
  @override
  Widget build(BuildContext context) => Card(
    // 不带外边距：与页面标题、说明文字的左缘对齐。
    margin: EdgeInsets.zero,
    child: Padding(
      padding: const EdgeInsets.all(20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          // 标题用「月度/年度」区分，避免用户把结余当账户余额。
          Text(annual ? '年度结余' : '月度结余'),
          const SizedBox(height: 6),
          // 大号结余：自适应缩放，窄屏或大字号下也不会溢出。
          FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: Text(
              '¥ ${centsToDisplay(summary.balanceCents)}',
              style: Theme.of(context).textTheme.headlineMedium?.copyWith(
                color: Theme.of(context).colorScheme.primary,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          const SizedBox(height: 20),
          // 收入（绿）与支出（红）两栏并排：颜色固定为语义色，不跟随主题。
          Row(
            children: <Widget>[
              Expanded(
                child: _ReportAmount(
                  label: '收入',
                  cents: summary.incomeCents,
                  color: Colors.green.shade700,
                ),
              ),
              const SizedBox(width: 16),
              Expanded(
                child: _ReportAmount(
                  label: '支出',
                  cents: summary.expenseCents,
                  color: Colors.red.shade700,
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          // 笔数说明并明确「不含转账」，与上面的结余口径一致。
          Text('${summary.count} 笔收支 · 不含转账'),
        ],
      ),
    ),
  );
}

// 共用金额块允许长金额缩放，完整数值始终展示而非截断成省略号。
class _ReportAmount extends StatelessWidget {
  /// 构造：label 是小标题，cents 是金额（分），color 决定文字颜色。
  const _ReportAmount({
    required this.label,
    required this.cents,
    required this.color,
  });

  /// 小标题，如「收入」「支出」。
  final String label;

  /// 金额，单位为分。
  final int cents;

  /// 金额文字颜色，用于区分收入与支出。
  final Color color;

  /// 金额块布局：小标题 + 大号金额，长金额等比缩小而不截断。
  ///
  /// 用缩放而不是省略号：金额被截成省略号毫无意义，
  /// 宁可字小一点也要把完整数值显示出来。
  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: <Widget>[
      Text(label, style: Theme.of(context).textTheme.bodySmall),
      const SizedBox(height: 4),
      FittedBox(
        fit: BoxFit.scaleDown,
        alignment: Alignment.centerLeft,
        child: Text(
          '¥${centsToDisplay(cents)}',
          style: Theme.of(context).textTheme.titleLarge?.copyWith(color: color),
        ),
      ),
    ],
  );
}
// #endregion

// #region 月支出环比卡片：明确说明两边整月口径，不推断消费趋势
// 只展示纯比较结果，转账、期初余额与流水筛选都不能改变这里的支出口径。
class _ExpenseComparisonCard extends StatelessWidget {
  /// 构造：comparison 是已经算好的月度支出对比结果。
  const _ExpenseComparisonCard({required this.comparison});

  /// 对比数据：本月支出、上月支出、差额与百分比。
  final LedgerMonthExpenseComparison comparison;

  /// 环比卡片：本月支出、上月整月支出、差额与百分比 + 口径说明。
  ///
  /// 口径很关键：比较的是「整月对整月」，不按同日截断。
  /// 所以月初看这个数字会显得很低，底部必须写清这一点，
  /// 否则用户会误以为本月花得比上月少很多。
  @override
  Widget build(BuildContext context) {
    final previousMonth = comparison.previousMonth;
    final difference = comparison.differenceCents;
    final percentage = comparison.percentageChangeText;
    // 正负判断不取绝对值，沿用精确格式化避免最小整数取反绕回。
    final differenceText = difference == null
        ? null
        : '${difference > 0 ? '+' : ''}${centsToDisplay(difference)}';
    return Card(
      // 不带外边距：与页面标题、说明文字的左缘对齐。
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text('月支出环比', style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 12),
            Text(
              '${comparison.month} 已记支出：¥${centsToDisplay(comparison.expenseCents)}',
            ),
            if (previousMonth == null)
              const Padding(
                padding: EdgeInsets.only(top: 8),
                child: Text('该月份没有合法的上一自然月，无法比较。'),
              )
            else ...<Widget>[
              const SizedBox(height: 8),
              Text(
                '$previousMonth 整月支出：¥${centsToDisplay(comparison.previousExpenseCents!)}',
              ),
              const SizedBox(height: 8),
              Text('差额（所选月减上月）：¥$differenceText'),
              const SizedBox(height: 8),
              Text(percentage == null ? '无可比基数（上月支出为 0）' : '环比：$percentage'),
            ],
            const SizedBox(height: 12),
            const Text('所选月全部已记支出对比上月整月；未按同日截断，也不推算漏记。转账和期初余额不计支出。'),
          ],
        ),
      ),
    );
  }
}
// #endregion

// #region 连续月份趋势
// 图表补零保证月份连续；年报在窄屏可横滑，不压缩十二组柱成不可点的小线。
class _TrendCard extends StatelessWidget {
  /// 构造：points 是连续月份的收支点，annual 决定标题与横滑行为。
  const _TrendCard({required this.points, required this.annual});

  /// 连续月份数据点；没有记录的月份也会补零，保证时间轴连续。
  final List<MonthPoint> points;

  /// 是否为年报：年报在窄屏允许横向滑动，月报直接铺满。
  final bool annual;

  /// 趋势卡片：标题 + 说明 + 柱状图（或空态）。
  ///
  /// 年报十二组柱子在窄屏会被压成点不准的小条，
  /// 所以允许横向滑动，而不是把它们硬挤进一屏。
  @override
  Widget build(BuildContext context) {
    // 全部月份都是 0 时显示空态，避免画一排看不见的柱子。
    final bool hasData = points.any(
      (MonthPoint point) => point.income != 0 || point.expense != 0,
    );
    return Card(
      // 不带外边距：与页面标题、说明文字的左缘对齐。
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            // 标题按粒度写「全年」或「近 N 个月」，与上面的范围切换一致。
            Text(
              annual ? '全年月份收支' : '近 ${points.length} 个月收支',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 6),
            // 告诉用户单位是元、点柱子能看精确金额。
            const Text('单位：元 · 点柱查看精确金额'),
            const SizedBox(height: 20),
            // 没有数据时给空态文案，不画一排看不见的柱子。
            if (!hasData)
              const SizedBox(
                height: 120,
                child: Center(child: Text('该范围暂无收支数据')),
              )
            else
              // 月份多时横向滚动：每根柱至少 44 宽，不硬挤进一屏。
              LayoutBuilder(
                builder: (BuildContext context, BoxConstraints constraints) {
                  final double minimumWidth = points.length * 44.0;
                  final double width = constraints.maxWidth < minimumWidth
                      ? minimumWidth
                      : constraints.maxWidth;
                  return SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: SizedBox(
                      width: width,
                      height: 220,
                      child: BarChart(_chartData(context)),
                    ),
                  );
                },
              ),
            const SizedBox(height: 12),
            // 图例：绿=收入、红=支出，与柱子颜色对应。
            Wrap(
              spacing: 20,
              runSpacing: 8,
              alignment: WrapAlignment.center,
              children: <Widget>[
                _Legend(color: Colors.green.shade600, text: '收入'),
                _Legend(color: Colors.red.shade600, text: '支出'),
              ],
            ),
          ],
        ),
      ),
    );
  }

  // tooltip 直接取原始整数分，不从柱高反推金额，避免二次浮点舍入。
  BarChartData _chartData(BuildContext context) => BarChartData(
    // 到账月退款可能大于本月消费，保留负净支出柱而非在零轴下方裁掉。
    minY: points.fold<double>(
      0,
      (minimum, point) =>
          point.expense / 100 < minimum ? point.expense / 100 : minimum,
    ),
    gridData: FlGridData(
      // 只留横向网格线：竖线会和柱子叠在一起显得杂乱。
      drawVerticalLine: false,
      getDrawingHorizontalLine: (_) => FlLine(
        color: Theme.of(context).colorScheme.outlineVariant,
        strokeWidth: 0.5,
      ),
    ),
    borderData: FlBorderData(show: false),
    barTouchData: BarTouchData(
      touchTooltipData: BarTouchTooltipData(
        fitInsideHorizontally: true,
        fitInsideVertically: true,
        getTooltipColor: (_) => Theme.of(context).colorScheme.inverseSurface,
        getTooltipItem:
            (
              BarChartGroupData group,
              int groupIndex,
              BarChartRodData rod,
              int rodIndex,
            ) {
              // 越界保护：索引异常时不给 tooltip，避免崩在图表回调里。
              if (groupIndex < 0 || groupIndex >= points.length) return null;
              final MonthPoint point = points[groupIndex];
              // 用原始分值格式化为两位小数，而不是从柱高反推金额。
              return BarTooltipItem(
                '${point.month}\n${rodIndex == 0 ? '收入' : '支出'} ¥${centsToDisplay(rodIndex == 0 ? point.income : point.expense)}',
                TextStyle(
                  color: Theme.of(context).colorScheme.onInverseSurface,
                  fontWeight: FontWeight.w600,
                ),
              );
            },
      ),
    ),
    titlesData: FlTitlesData(
      // 只显示底部月份标签，其余三边隐藏让图表更干净。
      topTitles: const AxisTitles(sideTitles: SideTitles(showTitles: false)),
      rightTitles: const AxisTitles(sideTitles: SideTitles(showTitles: false)),
      leftTitles: const AxisTitles(sideTitles: SideTitles(showTitles: false)),
      bottomTitles: AxisTitles(
        sideTitles: SideTitles(
          showTitles: true,
          reservedSize: 32,
          getTitlesWidget: (double value, TitleMeta meta) {
            final int index = value.toInt();
            // 只在整数索引上画标签，并跳过越界项。
            if (index < 0 || index >= points.length || index != value) {
              return const SizedBox.shrink();
            }
            return SideTitleWidget(
              meta: meta,
              // 横轴只显示「月」部分（如 -03），年份已在标题里。
              child: Text(points[index].month.substring(5)),
            );
          },
        ),
      ),
    ),
    barGroups: <BarChartGroupData>[
      // 每个月一组，两根柱：左收入、右支出。
      for (int index = 0; index < points.length; index++)
        BarChartGroupData(
          x: index,
          barsSpace: 4,
          barRods: <BarChartRodData>[
            BarChartRodData(
              toY: points[index].income / 100,
              color: Colors.green.shade600,
              width: 10,
              borderRadius: BorderRadius.circular(3),
            ),
            BarChartRodData(
              toY: points[index].expense / 100,
              color: Colors.red.shade600,
              width: 10,
              borderRadius: BorderRadius.circular(3),
            ),
          ],
        ),
    ],
  );
}
// #endregion

// #region 分类占比与排行
// 分类图既支持收入又支持支出，点击扇区或排行可聚焦；所有分类保留精确金额。
class _CategoryBreakdown extends StatefulWidget {
  const _CategoryBreakdown({
    super.key,
    required this.entries,
    required this.categories,
    required this.type,
  });

  final List<EntryRecord> entries;

  /// 分类定义，用于把分类 ID 换成名字。
  final List<LedgerCategory> categories;

  /// 统计类型：0 支出、1 收入。决定柱状图取哪一类。
  final int type;

  /// 创建分类构成卡状态；当前展开的分类名活在下面那个 State 里。
  @override
  State<_CategoryBreakdown> createState() => _CategoryBreakdownState();
}

/// 分类构成卡片的状态：只持有一个「当前展开的是哪个分类」。
///
/// 展开是单选：同时展开多个分类会让这张卡很长，
/// 用户真正关心的是「某一类具体由哪些条目构成」。
class _CategoryBreakdownState extends State<_CategoryBreakdown> {
  // 当前展开的分类名；null 表示全部收起。
  String? _selectedName;

  /// 分类构成布局：分类排行条 + 展开后的条目明细。
  @override
  Widget build(BuildContext context) {
    final allTotals = categoryTotals(widget.entries, type: widget.type);
    // 出现负净分类时改用完整有符号列表，环形占比无法正确表达负支出。
    if (allTotals.values.any((value) => value < 0)) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Text('本范围含退款形成的负净支出，以下列出全部分类净额；不以环形比例隐藏负值。'),
          // 出现负净额时完整列出各分类，避免环形图筛掉负数后误导占比。
          for (final entry in allTotals.entries)
            ListTile(
              title: Text(entry.key),
              trailing: Text('¥${centsToDisplay(entry.value)}'),
            ),
        ],
      );
    }
    final List<MapEntry<String, int>> items =
        categoryTotals(widget.entries, type: widget.type).entries
            .where((MapEntry<String, int> item) => item.value > 0)
            .toList()
          ..sort((MapEntry<String, int> a, MapEntry<String, int> b) {
            // 按金额降序排；金额相同时用名称兜底，保证顺序稳定可预期。
            final int amountOrder = b.value.compareTo(a.value);
            return amountOrder == 0 ? a.key.compareTo(b.key) : amountOrder;
          });
    final int sum = sumLedgerCents(
      items.map((MapEntry<String, int> item) => item.value),
      label: '分类报表合计',
    );
    if (items.isEmpty || sum <= 0) {
      // 该范围没有这一类金额时给空态，不画一个没有扇区的空环。
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 28),
        child: Center(child: Text('该范围暂无${widget.type == 0 ? '支出' : '收入'}')),
      );
    }
    MapEntry<String, int>? selected;
    // 用上次选中的名称回查当前条目：切范围后条目可能已不在列表里，
    // 这时 selected 为 null，自然回到「未选中」显示。
    for (final MapEntry<String, int> item in items) {
      // 只恢复仍存在分类的选中态，旧分类消失时不错误选中另一扇区。
      if (item.key == _selectedName) selected = item;
    }
    return Column(
      children: <Widget>[
        // 环形图：中间空白处显示选中分类的名称与占比。
        SizedBox(
          height: 180,
          child: Stack(
            alignment: Alignment.center,
            children: <Widget>[
              PieChart(
                PieChartData(
                  sectionsSpace: 2,
                  centerSpaceRadius: 48,
                  pieTouchData: PieTouchData(
                    touchCallback:
                        (FlTouchEvent event, PieTouchResponse? response) {
                          // 只响应真正的触摸交互，忽略滚动手势等非交互事件。
                          if (!event.isInterestedForInteractions) return;
                          final int? index =
                              response?.touchedSection?.touchedSectionIndex;
                          // 点到空白区域（index 为空或越界）时保持原选中不变。
                          if (index == null ||
                              index < 0 ||
                              index >= items.length) {
                            return;
                          }
                          // 点中扇区后记录真实分类名，让金额详情与当前选择保持一致。
                          setState(() => _selectedName = items[index].key);
                        },
                  ),
                  sections: <PieChartSectionData>[
                    // 选中的那一扇区半径更大（34 对 28），一眼能看出高亮的是哪块。
                    for (final MapEntry<String, int> item in items)
                      PieChartSectionData(
                        value: item.value.toDouble(),
                        color: _categoryColor(item.key),
                        radius: item.key == selected?.key ? 34 : 28,
                        showTitle: false,
                      ),
                  ],
                ),
              ),
              IgnorePointer(
                // 中心文字不接收点击，否则会挡住扇区自己的触摸事件。
                child: SizedBox(
                  width: 84,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Text(
                        // 有选中项显示分类名，没有则显示这一类别的总称。
                        selected?.key ?? (widget.type == 0 ? '支出' : '收入'),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.center,
                      ),
                      Text(
                        // 选中时显示占比，未选中显示分类数量。
                        selected == null
                            ? '${items.length} 个分类'
                            : '${(selected.value / sum * 100).toStringAsFixed(1)}%',
                        style: Theme.of(context).textTheme.labelSmall,
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        // 排行列表：序号 + 色点 + 名称 + 金额 + 占比 + 进度条。
        // 点一行可选中/取消该分类，与环形图联动。
        for (int index = 0; index < items.length; index++)
          InkWell(
            borderRadius: BorderRadius.circular(8),
            // 重复点击同一分类取消选中，切换时仅改变展示状态而不重算账目。
            onTap: () => setState(() {
              _selectedName = _selectedName == items[index].key
                  ? null
                  : items[index].key;
            }),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 4),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: <Widget>[
                      // 色点颜色与环形图里同一分类的颜色一致。
                      _Legend(
                        color: _categoryColor(items[index].key),
                        text: '${index + 1}. ${items[index].key}',
                      ),
                      Text('¥${centsToDisplay(items[index].value)}'),
                      // 占比保留一位小数，与图中心的口径一致。
                      Text(
                        '${(items[index].value / sum * 100).toStringAsFixed(1)}%',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  // 进度条长度 = 该分类占比，给一个直观的横向比较。
                  LinearProgressIndicator(
                    value: items[index].value / sum,
                    color: _categoryColor(items[index].key),
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }

  // 颜色由稳定分类 ID 决定，分类改名或金额排名变动不会改变视觉身份。
  Color _categoryColor(String name) {
    int? id;
    for (final LedgerCategory category in widget.categories) {
      if (category.type == widget.type && category.name == name) {
        id = category.id;
      }
    }
    final int index = id == null
        ? name.runes.fold(0, (int total, int rune) => total + rune)
        : id - 1;
    return _categoryPalette[index % _categoryPalette.length];
  }
}

// 固定调色板支持任意自定义分类，不把分类名写死在 UI 内。
const List<Color> _categoryPalette = <Color>[
  Color(0xFFEF5350),
  Color(0xFF42A5F5),
  Color(0xFFAB47BC),
  Color(0xFF26A69A),
  Color(0xFFFFB300),
  Color(0xFF66BB6A),
  Color(0xFFFF7043),
  Color(0xFF8D6E63),
  Color(0xFF5C6BC0),
  Color(0xFFEC407A),
  Color(0xFF78909C),
  Color(0xFF9E9D24),
];
// #endregion

// #region 年度明细与图例
// 年报给出逐月整数格式金额；图表负责比较，表格负责精确查阅。
class _MonthlyTable extends StatelessWidget {
  /// 构造：points 是要逐月列出的收支点。
  const _MonthlyTable({required this.points});

  /// 连续月份的数据点，按月顺序逐行展示金额。
  final List<MonthPoint> points;

  /// 年度明细表：每月一行，收入/支出/结余都用精确整数格式。
  ///
  /// 图表负责「看趋势」，表格负责「查准确数字」——
  /// 两者职责分开，所以表格不做任何取整或缩放。
  @override
  Widget build(BuildContext context) => Card(
    // 不带外边距：与页面标题、说明文字的左缘对齐。
    margin: EdgeInsets.zero,
    child: Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          // 表头标题带上单位，免得用户把整数当成元以外的单位。
          Text('逐月明细（元）', style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 8),
          // 表格允许横向滚动：列多时在窄屏上不至于把列挤成看不清的窄条。
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: DataTable(
              columnSpacing: 20,
              horizontalMargin: 0,
              columns: const <DataColumn>[
                DataColumn(label: Text('月份')),
                DataColumn(label: Text('收入'), numeric: true),
                DataColumn(label: Text('支出'), numeric: true),
                DataColumn(label: Text('结余'), numeric: true),
              ],
              rows: <DataRow>[
                // 每月一行：月份 + 收入 + 支出 + 结余（收入 − 支出）。
                for (final MonthPoint point in points)
                  DataRow(
                    cells: <DataCell>[
                      DataCell(Text(point.month.substring(5))),
                      DataCell(Text(centsToDisplay(point.income))),
                      DataCell(Text(centsToDisplay(point.expense))),
                      DataCell(
                        Text(centsToDisplay(point.income - point.expense)),
                      ),
                    ],
                  ),
              ],
            ),
          ),
        ],
      ),
    ),
  );
}

// 小图例采用 Wrap 的最小宽度，长中文分类不会挤出固定行。
class _Legend extends StatelessWidget {
  /// 构造：color 是色块颜色，text 是图例说明。
  const _Legend({required this.color, required this.text});

  /// 图例色块颜色，与图表中对应系列一致。
  final Color color;

  /// 图例文字（如「收入」「支出」）。
  final String text;

  /// 小图例：色块 + 文字，用最小宽度自适应长中文。
  ///
  /// 放进 Wrap 时不会撑出固定行宽，分类名很长也不会挤出边界。
  @override
  Widget build(BuildContext context) => Row(
    mainAxisSize: MainAxisSize.min,
    children: <Widget>[
      Container(
        width: 10,
        height: 10,
        decoration: BoxDecoration(color: color, shape: BoxShape.circle),
      ),
      const SizedBox(width: 6),
      Flexible(child: Text(text)),
    ],
  );
}
// #endregion
