// ─────────────────────────────────────────────────────────────
// 文件：lib/features/timer/world_clock_domain.dart
// 职责：世界时钟城市清单与按 IANA 时区换算的时刻、日期与相对本机日期差。
// 对外入口：WorldCity、worldCities、WorldClockSnapshot、worldClockFor、formatClockTime、formatClockDate。
// 取舍：调用方先调用 ensureNotificationTimezones() 载入时区库，本文件再按城市时区换算；
//       使用完整时区规则自动处理夏令时，不手写固定 UTC 偏移，也不读取设备定位。
// ─────────────────────────────────────────────────────────────

import 'package:timezone/timezone.dart' as tz;

// #region 城市清单
/// 一个世界时钟城市：中文名与 IANA 时区标识。
class WorldCity {
  /// 构造：两个字段都来自常量清单，不在运行时拼装时区名。
  const WorldCity(this.name, this.zone);

  /// 中文城市名，例如「伦敦」。
  final String name;

  /// IANA 时区标识，例如 `Europe/London`。
  final String zone;
}

/// 常用城市清单；按常见关注度排列，全部使用标准 IANA 时区名。
const List<WorldCity> worldCities = <WorldCity>[
  WorldCity('北京', 'Asia/Shanghai'),
  WorldCity('香港', 'Asia/Hong_Kong'),
  WorldCity('台北', 'Asia/Taipei'),
  WorldCity('东京', 'Asia/Tokyo'),
  WorldCity('首尔', 'Asia/Seoul'),
  WorldCity('新加坡', 'Asia/Singapore'),
  WorldCity('曼谷', 'Asia/Bangkok'),
  WorldCity('雅加达', 'Asia/Jakarta'),
  WorldCity('新德里', 'Asia/Kolkata'),
  WorldCity('迪拜', 'Asia/Dubai'),
  WorldCity('莫斯科', 'Europe/Moscow'),
  WorldCity('柏林', 'Europe/Berlin'),
  WorldCity('巴黎', 'Europe/Paris'),
  WorldCity('伦敦', 'Europe/London'),
  WorldCity('开罗', 'Africa/Cairo'),
  WorldCity('约翰内斯堡', 'Africa/Johannesburg'),
  WorldCity('纽约', 'America/New_York'),
  WorldCity('芝加哥', 'America/Chicago'),
  WorldCity('多伦多', 'America/Toronto'),
  WorldCity('洛杉矶', 'America/Los_Angeles'),
  WorldCity('圣保罗', 'America/Sao_Paulo'),
  WorldCity('悉尼', 'Australia/Sydney'),
  WorldCity('奥克兰', 'Pacific/Auckland'),
];
// #endregion

// #region 时刻快照
/// 某个城市在给定时刻的快照：当地时间、偏移与相对本机日期的天数差。
class WorldClockSnapshot {
  /// 构造：所有文本都由同一个时区时刻算出，避免页面各自格式化产生分歧。
  const WorldClockSnapshot({
    required this.city,
    required this.localTime,
    required this.timeLabel,
    required this.dateLabel,
    required this.offsetLabel,
    required this.dayDifference,
  });

  /// 所属城市。
  final WorldCity city;

  /// 城市当地的时区时刻，可用于读取时、分、秒与日期字段。
  final tz.TZDateTime localTime;

  /// 时分秒文本，例如「23:05:09」。
  final String timeLabel;

  /// 日期与星期文本，例如「2026-12-19 周六」。
  final String dateLabel;

  /// UTC 偏移文本，例如「UTC+08:00」。
  final String offsetLabel;

  /// 城市日期相对本机日期的天数差：正数表示城市日期更晚（明天）。
  final int dayDifference;

  /// 相对本机日期的说明：同一天、日期 +1 天或日期 -1 天。
  String get dayLabel {
    // 日期相同就不额外标注，减少列表噪音。
    if (dayDifference == 0) return '同一天';
    return dayDifference > 0 ? '日期 +$dayDifference 天' : '日期 $dayDifference 天';
  }
}

// 星期名称按 DateTime.weekday（1=周一）下标取用。
const List<String> _weekdayNames = <String>['周一', '周二', '周三', '周四', '周五', '周六', '周日'];

/// 把时刻格式化为时分秒，固定两位补零。
String formatClockTime(tz.TZDateTime time) {
  /// 把单个数字补成两位文本，保证时分秒固定宽度显示。
  String two(int value) => value.toString().padLeft(2, '0');
  return '${two(time.hour)}:${two(time.minute)}:${two(time.second)}';
}

/// 把时刻格式化为「yyyy-MM-dd 周X」。
String formatClockDate(tz.TZDateTime time) {
  final String month = time.month.toString().padLeft(2, '0');
  final String day = time.day.toString().padLeft(2, '0');
  final String weekday = _weekdayNames[(time.weekday - 1).clamp(0, 6)];
  return '${time.year.toString().padLeft(4, '0')}-$month-$day $weekday';
}

/// 把 Duration 偏移写成 UTC±HH:MM；负偏移的分钟也要取绝对值正确显示。
String formatUtcOffset(Duration offset) {
  final String sign = offset.isNegative ? '-' : '+';
  final int totalMinutes = offset.inMinutes.abs();
  final String hours = (totalMinutes ~/ 60).toString().padLeft(2, '0');
  final String minutes = (totalMinutes % 60).toString().padLeft(2, '0');
  return 'UTC$sign$hours:$minutes';
}

/// 按城市时区与设备时区换算给定 UTC 时刻；时区标识无效时返回 null。
WorldClockSnapshot? worldClockFor(
  WorldCity city,
  DateTime nowUtc, {
  required String deviceZoneId,
}) {
  // 时区库未载入或标识无效时返回 null，由页面提示而不用错误时差显示。
  try {
    final tz.Location cityZone = tz.getLocation(city.zone);
    final tz.Location deviceZone = tz.getLocation(deviceZoneId);
    final DateTime utc = nowUtc.toUtc();
    final tz.TZDateTime cityTime = tz.TZDateTime.from(utc, cityZone);
    final tz.TZDateTime deviceTime = tz.TZDateTime.from(utc, deviceZone);
    // 只比较年月日，得到城市日期相对本机日期相差的自然日数。
    final int dayDifference = DateTime.utc(
      cityTime.year,
      cityTime.month,
      cityTime.day,
    ).difference(
      DateTime.utc(deviceTime.year, deviceTime.month, deviceTime.day),
    ).inDays;
    return WorldClockSnapshot(
      city: city,
      localTime: cityTime,
      timeLabel: formatClockTime(cityTime),
      dateLabel: formatClockDate(cityTime),
      offsetLabel: formatUtcOffset(cityTime.timeZoneOffset),
      dayDifference: dayDifference,
    );
  } catch (_) {
    // 时区库尚未载入或城市标识无效时返回 null，由页面提示而不用错误时差显示。
    return null;
  }
}
// #endregion
