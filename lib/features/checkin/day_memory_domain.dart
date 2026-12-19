// ─────────────────────────────────────────────────────────────
// 文件：lib/features/checkin/day_memory_domain.dart
// 职责：倒数日/纪念日的日期投影；入口 DayMemory，不读取数据库或系统时钟。
// 对外入口：DayMemory。
// 取舍：自然日用 UTC 日历字段相减，避开夏令时；每年重复的 2 月 29 日在非闰年按 2 月 28 日；
//       农历周年按基准日期的农历月日每年映射到新的公历日期，小月三十按廿九处理。
// ─────────────────────────────────────────────────────────────
import '../lunar/lunar_domain.dart';
import 'checkin_domain.dart';

/// 记忆管理的日期事件，时间模块只取得只读投影。
class DayMemory {
  /// 原始日期和重复规则保持独立，不把下一次日期回写成用户设定日期。
  const DayMemory({
    required this.id,
    required this.name,
    required this.date,
    required this.annual,
    this.lunar = false,
  });

  /// 数据库主键，用于编辑和删除时按稳定身份定位。
  final int id;

  /// 事件名称，例如「妈妈生日」。
  final String name;

  /// 基准日期 yyyy-MM-dd；农历周年取这一天的农历月日作为锚点。
  final String date;

  /// 是否每年重复。
  final bool annual;

  /// 是否按农历周年重复；仅在 [annual] 为 true 时生效。
  final bool lunar;

  /// 严格还原本模块保存的日期，坏记录不按今天伪装显示。
  factory DayMemory.fromRow(Map<String, Object?> row) {
    parseDateKey(row['date'] as String);
    return DayMemory(
      id: row['id'] as int,
      name: row['name'] as String,
      date: row['date'] as String,
      annual: row['annual'] == 1,
      lunar: row['lunar'] == 1,
    );
  }

  /// 把给定年份的公历周年映射到真实日期，不让闰日溢出到三月。
  DateTime _inYear(int year) {
    final original = parseDateKey(date);
    final lastDay = DateTime.utc(year, original.month + 1, 0).day;
    return DateTime.utc(year, original.month, original.day.clamp(1, lastDay));
  }

  /// 求某个农历年的对应公历日期；超出农历表范围时返回 null。
  DateTime? _lunarIn(int lunarYear, int month, int day) =>
      fromLunar(year: lunarYear, month: month, day: day);

  /// 农历周年的下次日期：按今天所在农历年取对应公历日，已过则顺延一个农历年。
  DateTime _nextLunar(DateTime today) {
    final DateTime original = parseDateKey(date);
    final DateTime day = DateTime.utc(today.year, today.month, today.day);
    final LunarDate? anchor = toLunar(original);
    // 基准日期超出农历表范围时退回公历周年，不给出没有依据的换算结果。
    if (anchor == null) {
      return _inYear(today.year < original.year ? original.year : today.year);
    }
    final LunarDate? todayLunar = toLunar(day);
    final int lunarYear = todayLunar?.year ?? today.year;
    DateTime? candidate = _lunarIn(lunarYear, anchor.month, anchor.day);
    // 当前农历年的对应日期已经过去，就改取下一个农历年的日期。
    if (candidate == null || candidate.isBefore(day)) {
      candidate = _lunarIn(lunarYear + 1, anchor.month, anchor.day) ?? candidate;
    }
    final DateTime originalDay = DateTime.utc(
      original.year,
      original.month,
      original.day,
    );
    // 原始设定日期在未来时，不把周年提前到设定之前。
    if (candidate != null && candidate.isBefore(originalDay)) {
      final DateTime? anchorDate = _lunarIn(
        anchor.year,
        anchor.month,
        anchor.day,
      );
      // 找到基准日期所在农历年的对应公历日时，直接作为周年日期返回。
      if (anchorDate != null) return anchorDate;
    }
    // 极端越界（如 2100 年之后的下一农历年）没有可用日期时退回今天，页面仍可展示。
    return candidate ?? day;
  }

  /// 按调用方给的今天求下次周年；原始日期在未来时不提前举办周年。
  DateTime occurrence(DateTime today) {
    final original = parseDateKey(date);
    final DateTime originalDay = DateTime.utc(
      original.year,
      original.month,
      original.day,
    );
    // 一次性事件始终锚定原日，过去的事件显示已过天数。
    if (!annual) return originalDay;
    // 农历周年需要换算农历月日，走单独的农历投影。
    if (lunar) return _nextLunar(today);
    final day = DateTime.utc(today.year, today.month, today.day);
    var candidate = _inYear(
      today.year < original.year ? original.year : today.year,
    );
    // 当天仍是本次周年，不因时间已过零点就跳到下一年。
    if (candidate.isBefore(day)) {
      candidate = _inYear(candidate.year + 1);
    }
    return candidate;
  }

  /// 指定日是否发生此事件；用于日历选日，不把今天的倒数带到历史月份。
  bool occursOn(DateTime day) {
    final target = DateTime.utc(day.year, day.month, day.day);
    final original = parseDateKey(date);
    // 周年不早于原始设定日期，历史日历不会凭空出现出生前的生日。
    if (annual) {
      final DateTime originalDay = DateTime.utc(
        original.year,
        original.month,
        original.day,
      );
      // 早于基准日期的日子不属于周年范围。
      if (target.isBefore(originalDay)) return false;
      // 农历周年先换算目标日期所在农历年的对应公历日，再与目标日比较。
      if (lunar) {
        final LunarDate? anchor = toLunar(original);
        final LunarDate? targetLunar = toLunar(target);
        // 超出农历表范围时无法判断，直接视为不发生。
        if (anchor == null || targetLunar == null) return false;
        final DateTime? occurrence = _lunarIn(
          targetLunar.year,
          anchor.month,
          anchor.day,
        );
        return occurrence != null && occurrence == target;
      }
      return target == _inYear(day.year);
    }
    return dateKey(day) == date;
  }

  /// 自然日差值以 0 代表当天，不把当天算成剩余一天。
  int daysFrom(DateTime today) =>
      occurrence(today)
          .difference(DateTime.utc(today.year, today.month, today.day))
          .inDays;

  /// 用同一口径生成卡片短文案，避免列表和日历各自计算。
  String label(DateTime today) {
    final days = daysFrom(today);
    // 今天独立显示，正负天数分别表示未来和已经过去。
    if (days == 0) return '就是今天 · 0天';
    return days > 0 ? '还有 $days 天' : '已过 ${-days} 天';
  }

  /// 基准日期对应的农历文本（如「冬月初五」）；超出农历表范围时为 null。
  String? get lunarLabel {
    final LunarDate? value = toLunar(parseDateKey(date));
    return value?.fullLabel;
  }
}
