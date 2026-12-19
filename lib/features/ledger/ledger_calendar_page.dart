// ─────────────────────────────────────────────────────────────
// 文件：lib/features/ledger/ledger_calendar_page.dart
// 职责：记账日历视图：按月展示每天支出合计，点击某天查看当天明细。
// 对外入口：LedgerCalendarPage。
// 取舍：只读所选月份的真实流水，不修改任何账目；退款投影按到账日冲减当天支出，
//       日合计为负时如实显示负数，不隐瞒退款大于消费的日期。
// ─────────────────────────────────────────────────────────────

import 'dart:async';

import 'package:flutter/material.dart';

import '../../theme/app_widgets.dart';
import 'ledger_domain.dart';
import 'ledger_insights_domain.dart';
import 'ledger_repository.dart';

// #region 页面
/// 记账日历视图页。
class LedgerCalendarPage extends StatefulWidget {
  /// 构造：传入初始月份 yyyy-MM，页面自己维护切月状态。
  const LedgerCalendarPage({super.key, required this.initialMonth});

  /// 首次显示的月份键 yyyy-MM。
  final String initialMonth;

  /// 创建日历状态，由它加载所选月份流水。
  @override
  State<LedgerCalendarPage> createState() => _LedgerCalendarPageState();
}

/// 日历页的状态：当前月份、月份流水、选中日期与加载标记。
class _LedgerCalendarPageState extends State<LedgerCalendarPage> {
  late String _month = widget.initialMonth;
  List<EntryRecord> _entries = <EntryRecord>[];
  String? _selectedDate;
  bool _loading = true;
  String? _error;
  int _loadSequence = 0;

  /// 页面创建后读取初始月份流水。
  @override
  void initState() {
    super.initState();
    // 默认选中今天（若在本月），否则选中该月 1 号，方便直接查看明细。
    final DateTime now = DateTime.now();
    _selectedDate = monthKey(now) == _month
        ? ledgerDateKey(now)
        : '$_month-01';
    unawaited(_load());
  }

  /// 读取当前月份全部流水；读取失败保留界面并显示可重试提示。
  Future<void> _load() async {
    final int sequence = ++_loadSequence;
    // 进入加载态并清除旧错误，避免重试时还残留失败提示。
    setState(() {
      _loading = true;
      _error = null;
    });
    try { // 读取失败时保留界面并转为可重试的提示
      final List<EntryRecord> rows = await LedgerRepository.listMonth(_month);
      // 等待期间可能切月或离页，只有最新一次请求才发布结果。
      if (!mounted || sequence != _loadSequence) return;
      // 发布该月的真实流水并结束加载提示。
      setState(() {
        _entries = rows;
        _loading = false;
      });
    } catch (error) {
      // 读取失败时结束加载并提示用户，保留上次成功数据不被清空。
      if (!mounted || sequence != _loadSequence) return;
      // 写入错误原因并结束加载提示。
      setState(() {
        _loading = false;
        _error = '读取月份流水失败：$error';
      });
    }
  }

  /// 切换到上/下一个月并重新加载；选中日期落到新月份 1 号。
  void _shiftMonth(int delta) {
    final String next = shiftMonthKey(_month, delta);
    // 先切月份并清空旧月数据，选中日期落到新月份 1 号。
    setState(() {
      _month = next;
      _entries = <EntryRecord>[];
      _selectedDate = '$next-01';
    });
    unawaited(_load());
  }

  /// 回到今天所在月份并选中今天。
  void _goToday() {
    final DateTime now = DateTime.now();
    // 切回今天所在月份并选中今天，再重新读取该月流水。
    setState(() {
      _month = monthKey(now);
      _entries = <EntryRecord>[];
      _selectedDate = ledgerDateKey(now);
    });
    unawaited(_load());
  }

  /// 把元金额格式化为两位小数并带符号；退款负支出显示负号便于核对。
  String _amountText(int cents) {
    final String text = centsToDisplay(cents);
    return cents < 0 ? '-¥${text.substring(1)}' : '¥$text';
  }

  /// 构建月历网格：周一为首列，返回每周的日期列表，空格为 null。
  List<List<int?>> _monthWeeks() {
    final int year = int.parse(_month.substring(0, 4));
    final int month = int.parse(_month.substring(5, 7));
    final int days = DateTime(year, month + 1, 0).day;
    final int firstWeekday = DateTime(year, month, 1).weekday;
    final List<List<int?>> weeks = <List<int?>>[];
    List<int?> week = List<int?>.filled(7, null);
    int column = firstWeekday - 1;
    // 从 1 号排到月末，每填满七格收成一周。
    for (int day = 1; day <= days; day++) {
      week[column] = day;
      column++;
      // 列走到第八列说明这一周已排满，开启新的一行。
      if (column == 7) {
        weeks.add(week);
        week = List<int?>.filled(7, null);
        column = 0;
      }
    }
    // 最后一行未满七格也保留，空位显示为空白。
    if (column != 0) weeks.add(week);
    return weeks;
  }

  /// 页面布局：月份导航 + 月历网格 + 选中日明细 + 说明。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final Map<int, int> daily = ledgerDailyExpenses(_entries, _month);
    final List<List<int?>> weeks = _monthWeeks();
    final int monthTotal = daily.values.fold<int>(0, (int sum, int value) => sum + value);
    final List<EntryRecord> dayEntries = <EntryRecord>[
      // 只挑出选中日期的真实流水用于下方明细列表。
      for (final EntryRecord entry in _entries)
        // 日期等于选中日期的流水才进入当天明细。
        if (entry.date == _selectedDate) entry,
    ];
    return Scaffold(
      appBar: AppBar(
        title: Text('记账日历 $_month'),
        actions: <Widget>[
          IconButton(
            tooltip: '刷新日历',
            onPressed: _loading ? null : _load,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: <Widget>[
          // 读取中显示细进度条，不阻塞页面框架展示。
          if (_loading) const LinearProgressIndicator(minHeight: 2),
          // 读取失败时显示原因与重试按钮，保留已显示内容。
          if (_error != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      _error!,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.error,
                      ),
                    ),
                  ),
                  TextButton(onPressed: _load, child: const Text('重试')),
                ],
              ),
            ),
          Card(
            margin: const EdgeInsets.only(bottom: 12),
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Row(
                    children: <Widget>[
                      IconButton(
                        tooltip: '上个月',
                        onPressed: () => _shiftMonth(-1),
                        icon: const Icon(Icons.chevron_left),
                      ),
                      Expanded(
                        child: Text(
                          _month,
                          textAlign: TextAlign.center,
                          style: theme.textTheme.titleLarge,
                        ),
                      ),
                      IconButton(
                        tooltip: '下个月',
                        onPressed: () => _shiftMonth(1),
                        icon: const Icon(Icons.chevron_right),
                      ),
                      TextButton(onPressed: _goToday, child: const Text('今天')),
                    ],
                  ),
                  Text(
                    '本月支出合计 ${_amountText(monthTotal)} · 有支出 ${daily.values.where((int v) => v > 0).length} 天（按记账日期，含退款冲减）',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: <Widget>[
                      // 星期表头与下方七列网格一一对齐。
                      for (final String label in <String>['一', '二', '三', '四', '五', '六', '日'])
                        Expanded(
                          child: Center(
                            child: Text(
                              label,
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: theme.colorScheme.onSurfaceVariant,
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  // 逐周渲染日期格：日号在上，当天支出金额在下。
                  for (final List<int?> week in weeks)
                    Row(
                      children: <Widget>[
                        // 一周七格，空位用占位盒保持列宽。
                        for (final int? day in week)
                          Expanded(
                            child: day == null
                                ? const SizedBox(height: 58)
                                : _dayCell(context, day, daily[day] ?? 0),
                          ),
                      ],
                    ),
                ],
              ),
            ),
          ),
          Card(
            margin: const EdgeInsets.only(bottom: 12),
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Text(
                    '${_selectedDate ?? ''} 明细（${dayEntries.length} 条）',
                    style: theme.textTheme.titleMedium,
                  ),
                  const SizedBox(height: 8),
                  // 选中日没有流水时给出提示，避免空白区域像加载失败。
                  if (dayEntries.isEmpty)
                    const Text('这一天没有收支流水。'),
                  // 每条流水列出方向、分类、备注与金额，退款用负数标出。
                  for (final EntryRecord entry in dayEntries)
                    ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      title: Text(
                        '${entry.isRefund ? '退款' : (entry.isIncome ? '收入' : '支出')} · ${entry.category}',
                      ),
                      subtitle: Text(
                        entry.note.isEmpty
                            ? (entry.accountName ?? '未分配账户')
                            : '${entry.accountName ?? '未分配账户'} · ${entry.note}',
                      ),
                      trailing: Text(
                        _amountText(entry.isIncome ? entry.amountCents : -entry.amountCents),
                        style: theme.textTheme.bodyMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                          color: entry.isIncome ? Colors.green.shade700 : Colors.red.shade700,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          const AppCaption('按记账日期查看每天支出；仅统计真实流水与退款，不含转账、预算与账户余额。'),
        ],
      ),
    );
  }

  /// 构建月历中的一个日期格：显示日号与当天支出，点击选中查看明细。
  Widget _dayCell(BuildContext context, int day, int expenseCents) {
    final ThemeData theme = Theme.of(context);
    final String date = '$_month-${day.toString().padLeft(2, '0')}';
    final bool selected = date == _selectedDate;
    return InkWell(
      borderRadius: BorderRadius.circular(6),
      // 点击日期格只切换选中日期，明细区随选中日期刷新。
      onTap: () => setState(() => _selectedDate = date),
      child: Container(
        height: 58,
        padding: const EdgeInsets.symmetric(vertical: 3, horizontal: 2),
        decoration: BoxDecoration(
          color: selected ? theme.colorScheme.primaryContainer : null,
          borderRadius: BorderRadius.circular(6),
        ),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: <Widget>[
            Text(
              '$day',
              style: theme.textTheme.bodySmall?.copyWith(fontWeight: FontWeight.w600),
            ),
            // 只有当天有支出/退款才显示金额，避免空白日期被密集数字堆满。
            if (expenseCents != 0)
              FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  _amountText(expenseCents),
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: expenseCents < 0 ? Colors.green.shade700 : theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              )
            else
              const SizedBox(height: 14),
          ],
        ),
      ),
    );
  }
}
// #endregion
