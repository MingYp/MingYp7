// ─────────────────────────────────────────────────────────────
// 文件：lib/features/ledger/ledger_insights_domain.dart
// 职责：记账洞察类纯计算：每天可用预算、资产（净资产）曲线、存款可支撑月数、按天支出汇总。
// 对外入口：DailyAllowance、computeDailyAllowance、NetWorthPoint、ledgerNetWorthSeries、
//           SavingsRunway、ledgerSavingsRunway、ledgerDailyExpenses。
// 取舍：所有结果均由整数分与调用方传入的日期算出，不读数据库、系统时钟或界面；
//       净资产只算「期初余额 + 收入 − 支出」，账户间转账不影响净资产，手续费需另记支出。
// ─────────────────────────────────────────────────────────────

import 'dart:math' as math;

import 'ledger_domain.dart';

// #region 每天还能花多少
/// 本月每天还能花的预算摘要：剩余金额、剩余天数（含今天）与每日可花额。
class DailyAllowance {
  /// 构造：所有字段由 [computeDailyAllowance] 从同一组预算数据算出。
  const DailyAllowance({
    required this.remainingCents,
    required this.daysRemaining,
    required this.perDayCents,
    required this.isOver,
  });

  /// 预算剩余（分）；超支时为负数，保留真实差额供页面提示。
  final int remainingCents;

  /// 本月剩余天数（含今天）。
  final int daysRemaining;

  /// 剩余预算平均到每天的可花金额（分）；超支时为 0。
  final int perDayCents;

  /// 是否已超出预算。
  final bool isOver;
}

/// 计算所选月份「每天还能花多少」：仅当所选月份等于今天所在月份时返回结果。
DailyAllowance? computeDailyAllowance({
  required int budgetCents,
  required int usedCents,
  required String month,
  required DateTime today,
}) {
  // 只有查看本月时「剩余天数」才有意义，历史月份不显示每日额度。
  if (month != monthKey(today)) return null;
  final int remaining = budgetCents - usedCents;
  // 本月总天数减去已过天数，再加今天本身，得到含今天在内的剩余天数。
  final int daysInMonth = DateTime(today.year, today.month + 1, 0).day;
  final int daysRemaining = daysInMonth - today.day + 1;
  // 已超支或刚好用完时每日可花额为 0，不返回负数误导用户。
  if (remaining <= 0) {
    return DailyAllowance(
      remainingCents: remaining,
      daysRemaining: daysRemaining,
      perDayCents: 0,
      isOver: true,
    );
  }
  return DailyAllowance(
    remainingCents: remaining,
    daysRemaining: daysRemaining,
    perDayCents: daysRemaining <= 0 ? remaining : remaining ~/ daysRemaining,
    isOver: false,
  );
}
// #endregion

// #region 净资产曲线
/// 资产曲线上的一个点：月份（yyyy-MM）与月末净资产（分）。
class NetWorthPoint {
  /// 构造：月份与金额由曲线函数按时间顺序生成。
  const NetWorthPoint({required this.month, required this.netWorthCents});

  /// 月份键 yyyy-MM。
  final String month;

  /// 该月末净资产（分），可为负数。
  final int netWorthCents;
}

/// 计算截至 [endMonth] 的最近 [months] 个月月末净资产（分）序列，按月份升序。
List<NetWorthPoint> ledgerNetWorthSeries(
  LedgerSnapshot snapshot, {
  required String endMonth,
  int months = 12,
}) {
  final int span = math.max(1, months);
  // 开头的月份：endMonth 往前推 span-1 个月。
  final String firstMonth = shiftMonthKey(endMonth, -(span - 1));
  int openingTotal = 0;
  // 所有账户期初余额合计是净资产曲线的起点，停用账户也照实计入。
  for (final LedgerAccount account in snapshot.accounts) {
    openingTotal = sumLedgerCents(
      <int>[openingTotal, account.openingBalanceCents],
      label: '期初余额合计',
    );
  }
  int running = openingTotal;
  // 先把首月之前的历史结余累计进起点，否则曲线会少算更早年份的积蓄。
  for (final EntryRecord entry in snapshot.reportEntries) {
    final String month = monthKeyOfDate(entry.date);
    // 只累计首月之前的月份，系列内的月份在循环里逐月加入。
    if (month.compareTo(firstMonth) >= 0) continue;
    running = sumLedgerCents(
      <int>[running, entry.isIncome ? entry.amountCents : -entry.amountCents],
      label: '累计净资产',
    );
  }
  final List<NetWorthPoint> points = <NetWorthPoint>[];
  // 逐月产出月末净资产点，没有流水的月份沿用上月数值。
  for (int offset = 0; offset < span; offset++) {
    final String month = shiftMonthKey(firstMonth, offset);
    // 加入该月全部收入与支出的净额（退款投影的负支出也会冲减支出）。
    for (final EntryRecord entry in snapshot.reportEntries) {
      // 只处理属于当前月份的汇总行。
      if (monthKeyOfDate(entry.date) != month) continue;
      running = sumLedgerCents(
        <int>[running, entry.isIncome ? entry.amountCents : -entry.amountCents],
        label: '月末净资产',
      );
    }
    points.add(NetWorthPoint(month: month, netWorthCents: running));
  }
  return List<NetWorthPoint>.unmodifiable(points);
}
// #endregion

// #region 存款能撑几个月
/// 存款可支撑月数摘要：净资产、近几个月平均支出与可支撑月数。
class SavingsRunway {
  /// 构造：净值、平均支出与月数由同一快照算出。
  const SavingsRunway({
    required this.netWorthCents,
    required this.averageMonthlyExpenseCents,
    required this.months,
    required this.lookbackMonths,
  });

  /// 当前净资产（分），等于全部账户期初加累计收入减累计支出。
  final int netWorthCents;

  /// 最近若干个月的平均月支出（分）；没有支出记录时为 0。
  final int averageMonthlyExpenseCents;

  /// 以当前净资产可支撑的月数（保留一位小数）；无支出记录时为 0。
  final double months;

  /// 参与平均的月数（当前月之前的完整自然月）。
  final int lookbackMonths;
}

/// 计算存款能撑几个月：净资产 ÷ 最近 [lookbackMonths] 个完整自然月的平均支出。
SavingsRunway ledgerSavingsRunway(
  LedgerSnapshot snapshot, {
  required String currentMonth,
  int lookbackMonths = 3,
}) {
  final int span = math.max(1, lookbackMonths);
  int netWorth = 0;
  // 期初余额合计作为净资产起点，停用账户也计入。
  for (final LedgerAccount account in snapshot.accounts) {
    netWorth = sumLedgerCents(
      <int>[netWorth, account.openingBalanceCents],
      label: '净资产',
    );
  }
  // 累计全部历史收入与支出得到当前净资产，转账只是内部搬移不影响净值。
  for (final EntryRecord entry in snapshot.reportEntries) {
    netWorth = sumLedgerCents(
      <int>[netWorth, entry.isIncome ? entry.amountCents : -entry.amountCents],
      label: '净资产',
    );
  }
  // 统计当前月之前 span 个完整月的支出合计；当月未过完不计入平均，避免低估支出。
  int expenseSum = 0;
  // 依次取当前月之前第 1 至第 span 个完整自然月，逐月累计支出。
  for (int offset = 1; offset <= span; offset++) {
    final String month = shiftMonthKey(currentMonth, -offset);
    // 逐条累加属于该月的支出，收入与转账不计入。
    for (final EntryRecord entry in snapshot.reportEntries) {
      // 只统计支出类型且日期月份匹配的汇总行。
      if (entry.type == 0 && monthKeyOfDate(entry.date) == month) {
        expenseSum = sumLedgerCents(
          <int>[expenseSum, entry.amountCents],
          label: '平均月支出',
        );
      }
    }
  }
  final int average = expenseSum ~/ span;
  final double monthsValue =
      netWorth > 0 && average > 0 ? netWorth / average : 0;
  return SavingsRunway(
    netWorthCents: netWorth,
    averageMonthlyExpenseCents: average,
    months: monthsValue,
    lookbackMonths: span,
  );
}
// #endregion

// #region 按天支出汇总
/// 汇总某个月每天的真实支出（分）：键为 1～31 的日号，没有支出的日期不出现。
Map<int, int> ledgerDailyExpenses(
  Iterable<EntryRecord> entries,
  String month,
) {
  final Map<int, int> totals = <int, int>{};
  final String prefix = '$month-';
  // 逐条把该月支出按日累加，退款负支出同样冲减所在日期的支出。
  for (final EntryRecord entry in entries) {
    // 只统计支出类型且属于目标月份的流水。
    if (entry.type != 0 || !entry.date.startsWith(prefix)) continue;
    final int? day = int.tryParse(entry.date.substring(8, 10));
    // 日期文本损坏无法对应日号时跳过，不把金额记到错误日期。
    if (day == null) continue;
    totals[day] = (totals[day] ?? 0) + entry.amountCents;
  }
  return totals;
}
// #endregion
