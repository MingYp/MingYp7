// ─────────────────────────────────────────────────────────────
// 文件：lib/features/ledger/ledger_month_domain.dart
// 职责：月起始日自定义纯规则：按「发工资那天算一个月」计算自定义账期起止日与归属月份。
// 对外入口：ledgerCycleRange、ledgerCycleOfDate、ledgerCycleLabel、normalizeMonthStartDay。
// 取舍：全部为无副作用纯函数，不读时钟/数据库；startDay 1 表示自然月，2..31 表示自定义每月起始日；
//       短月不足时起始日落到当月最后一天；归属月份用账期起始日所在自然月键 yyyy-MM 表示。
// ─────────────────────────────────────────────────────────────

import 'ledger_domain.dart';

// #region 月起始日规则
/// 规范化月起始日：1 表示自然月，2..31 为自定义起始日，其余回退 1。
int normalizeMonthStartDay(int? day) {
  // 空值或越界都回退自然月，避免异常偏好让账期算不出来。
  if (day == null || day < 1 || day > 31) return 1;
  return day;
}

/// 计算某个自然月 [month]（yyyy-MM）在自定义起始日下的账期起止日期键。
///
/// startDay=1 时就是自然月 1 号到月末；startDay>1 时账期从该月 startDay 开始，
/// 到次月 (startDay-1) 结束（短月按当月最后一天夹取）。
({String start, String end}) ledgerCycleRange(
  String month,
  int startDay,
) {
  final int year = int.parse(month.substring(0, 4));
  final int mon = int.parse(month.substring(5, 7));
  final int day = normalizeMonthStartDay(startDay);
  // 自然月：直接取当月 1 号到月末。
  if (day == 1) {
    final DateTime last = DateTime(year, mon + 1, 0);
    return (
      start: ledgerDateKey(DateTime(year, mon, 1)),
      end: ledgerDateKey(last),
    );
  }
  final int daysInMonth = DateTime(year, mon + 1, 0).day;
  final DateTime start = DateTime(year, mon, day.clamp(1, daysInMonth));
  final DateTime nextMonth = DateTime(year, mon + 1, 1);
  final int daysInNext = DateTime(nextMonth.year, nextMonth.month + 1, 0).day;
  final DateTime end = DateTime(
    nextMonth.year,
    nextMonth.month,
    (day - 1).clamp(1, daysInNext),
  );
  return (start: ledgerDateKey(start), end: ledgerDateKey(end));
}

/// 计算某日期 [date] 归属的账期起始日期（返回 yyyy-MM-dd）。
///
/// 例如每月 25 日发工资：2026-03-10 仍属于 2 月 25 日开始的账期。
String ledgerCycleOfDate(DateTime date, int startDay) {
  final int day = normalizeMonthStartDay(startDay);
  // 自然月直接返回当月 1 号。
  if (day == 1) return ledgerDateKey(DateTime(date.year, date.month, 1));
  final int daysInMonth = DateTime(date.year, date.month + 1, 0).day;
  final DateTime cycleStart = DateTime(
    date.year,
    date.month,
    day.clamp(1, daysInMonth),
  );
  // 日期还没到本月起始日，归属上月账期。
  if (date.isBefore(cycleStart)) {
    final DateTime previous = DateTime(date.year, date.month - 1, 1);
    final int daysInPrev = DateTime(previous.year, previous.month + 1, 0).day;
    return ledgerDateKey(
      DateTime(previous.year, previous.month, day.clamp(1, daysInPrev)),
    );
  }
  return ledgerDateKey(cycleStart);
}

/// 账期显示文本：如「每月25日起（02-25 ~ 03-24）」；startDay=1 返回「自然月」。
String ledgerCycleLabel(String month, int startDay) {
  final int day = normalizeMonthStartDay(startDay);
  // 自然月不需要额外说明。
  if (day == 1) return '自然月（每月 1 日起）';
  final ({String start, String end}) range = ledgerCycleRange(month, day);
  return '每月 $day 日起（${range.start.substring(5)} ~ ${range.end.substring(5)}）';
}
// #endregion
