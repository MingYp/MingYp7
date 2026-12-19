// ─────────────────────────────────────────────────────────────
// 职责：时间模块的公历月网格、翻月日期与闹钟计划按天投影。
// 对外入口：calendarDay、shiftCalendarMonth、calendarMonthCells、calendarAlarmPlans。
// 取舍：日期用 UTC 载体保存年月日，不随夏令时偏移；时钟和当地时区由调用方传入。
//       只使用闹钟已有的下一次/稍后时刻，不推演重复规则、不安排新提醒。
// ─────────────────────────────────────────────────────────────

import 'alarm_domain.dart';

// #region 公历日期网格
/// 保存调用方给出的年月日，不把日历日期误当成需要转换时区的时间戳。
DateTime calendarDay(DateTime date) =>
    DateTime.utc(date.year, date.month, date.day);

/// 翻到相邻月份时尽量保留日号；目标月较短就落到月末，避免滚进另一个月。
/// 年份限制与页面内日期选择器一致，边界返回 null 供页面禁用翻月。
DateTime? shiftCalendarMonth(DateTime selected, int delta) {
  final DateTime target = DateTime.utc(selected.year, selected.month + delta);
  if (target.year < 1 || target.year > 9999) return null;
  final int lastDay = _daysOfMonth(target);
  return DateTime.utc(
    target.year,
    target.month,
    selected.day.clamp(1, lastDay),
  );
}

/// 周一开始、固定六行的公历网格；非本月留空，不让相邻月份改变行高。
List<DateTime?> calendarMonthCells(DateTime month) {
  final DateTime first = DateTime.utc(month.year, month.month);
  final int offset = first.weekday - DateTime.monday;
  final int days = _daysOfMonth(first);
  return List<DateTime?>.generate(42, (int index) {
    final int day = index - offset + 1;
    return day < 1 || day > days
        ? null
        : DateTime.utc(first.year, first.month, day);
  }, growable: false);
}

// 用下月第零天取得月末，闰年交给公历日期构造，不受本地一天小时数影响。
int _daysOfMonth(DateTime month) =>
    DateTime.utc(month.year, month.month + 1, 0).day;
// #endregion

// #region 只读计划投影
/// 某天的一条闹钟计划；保留来源与稍后标记，不另建日程或复制闹钟数据。
typedef CalendarAlarmPlan = ({
  AlarmEntry alarm,
  DateTime localTime,
  bool snoozed,
});

/// 按显示月份分组未来的已有计划，按当天实际时刻排序。
/// 常规提醒依赖启用开关；单次闹钟关闭后仍可能有独立的稍后提醒。
Map<DateTime, List<CalendarAlarmPlan>> calendarAlarmPlans(
  Iterable<AlarmEntry> alarms, {
  required DateTime month,
  required DateTime now,
  required DateTime Function(DateTime instant) toLocal,
}) {
  final Map<DateTime, List<CalendarAlarmPlan>> groups =
      <DateTime, List<CalendarAlarmPlan>>{};
  void add(AlarmEntry alarm, DateTime? at, {required bool snoozed}) {
    if (at == null || !at.isAfter(now)) return;
    final DateTime local = toLocal(at);
    if (local.year != month.year || local.month != month.month) return;
    groups.putIfAbsent(calendarDay(local), () => <CalendarAlarmPlan>[]).add((
      alarm: alarm,
      localTime: local,
      snoozed: snoozed,
    ));
  }

  for (final AlarmEntry alarm in alarms) {
    if (alarm.enabled) add(alarm, alarm.nextAt, snoozed: false);
    add(alarm, alarm.snoozeAt, snoozed: true);
  }
  for (final List<CalendarAlarmPlan> plans in groups.values) {
    plans.sort((CalendarAlarmPlan a, CalendarAlarmPlan b) {
      final int time = a.localTime.compareTo(b.localTime);
      if (time != 0) return time;
      final int id = a.alarm.id.compareTo(b.alarm.id);
      if (id != 0 || a.snoozed == b.snoozed) return id;
      return a.snoozed ? 1 : -1;
    });
  }
  // 防止页面改掉本次分组，详情列表和日期圆点始终使用同一份数据。
  return Map<DateTime, List<CalendarAlarmPlan>>.unmodifiable(
    <DateTime, List<CalendarAlarmPlan>>{
      for (final MapEntry<DateTime, List<CalendarAlarmPlan>> group
          in groups.entries)
        group.key: List<CalendarAlarmPlan>.unmodifiable(group.value),
    },
  );
}
// #endregion
