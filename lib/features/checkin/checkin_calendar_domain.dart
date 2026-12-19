// 职责：记忆月历标记与年度热力图的纯日期结构；入口MemoryDayCounts、checkinHeatmapWeeks。
// 取舍：UTC只作年月日载体，不读取系统时间、数据库或推算不存在的打卡。

/// 三种事实分别计数，不把日期定义当成实际打卡或数值记录。
class MemoryDayCounts {
  /// 空日也用相同结构，日期格尺寸不因标记数量变化。
  const MemoryDayCounts({this.signs = 0, this.values = 0, this.events = 0});
  final int signs;
  final int values;
  final int events;

  /// 同一日期的辅助语义与视觉标记共用真实计数。
  String get label => '$signs笔打卡，$values笔数值，$events个日期事件';
}

/// 周一至周日的年度列网格，年外留空，闰年不会丢掉2月29日。
List<List<DateTime?>> checkinHeatmapWeeks(int year) {
  // 和日期选择器一致限制公历范围，不能由溢出年份制造错误标签。
  if (year < 1 || year > 9999) throw ArgumentError('年份须为1至9999');
  final first = DateTime.utc(year);
  final days = DateTime.utc(year + 1).difference(first).inDays;
  final offset = first.weekday - DateTime.monday;
  return List.generate((offset + days + 6) ~/ 7, (week) {
    return List.generate(7, (weekday) {
      final index = week * 7 + weekday - offset;
      // 前后补位不借用其他年份日期，避免显示成该年的零记录。
      if (index < 0 || index >= days) return null;
      return first.add(Duration(days: index));
    }, growable: false);
  }, growable: false);
}
