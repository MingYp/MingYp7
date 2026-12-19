// ─────────────────────────────────────────────────────────────
// 文件：lib/features/timer/timer_holiday_domain.dart
// 职责：2025、2026 年中国法定节假日与调休上班日的静态数据查询（来源：国务院办公厅年度放假通知）。
// 对外入口：DayHolidayInfo、holidayOn、legalHolidayYears、legalHolidayYearNote。
// 取舍：只收录已公布的 2025 与 2026 年（国务院办公厅 2024-11-12 / 2025-11-04 通知），
//       其他年份不猜测、不标注；「休」为放假调休日，「班」为调休上班日，周末普通休息不在此表内。
// ─────────────────────────────────────────────────────────────

// #region 数据模型
/// 一天的法定期节假日标注：日期键、节日名称与是否调休上班。
class DayHolidayInfo {
  /// 构造：isWorkday 为 true 表示调休上班日（「班」），否则为放假调休日（「休」）。
  const DayHolidayInfo({
    required this.date,
    required this.name,
    required this.isWorkday,
  });

  /// 本地日期键 yyyy-MM-dd。
  final String date;

  /// 节日名称，例如「春节」「国庆节」「春节调休上班」。
  final String name;

  /// 是否调休上班日；false 表示放假休息。
  final bool isWorkday;

  /// 格子里的短徽标：「班」或「休」。
  String get badge => isWorkday ? '班' : '休';
}
// #endregion

// #region 年度数据
/// 已收录的年份集合（2025、2026）。
const Set<int> legalHolidayYears = <int>{2025, 2026};

/// 页面说明文本：注明数据来源与未收录年份不标注。
const String legalHolidayYearNote =
    '只标注 2025、2026 年国务院办公厅公布的法定节假日与调休上班日；其他年份、普通周末不标注。';

// 静态表每小时只构建一次，查询按日期键 O(1)。
final Map<String, DayHolidayInfo> _holidays = _buildHolidayMap();

// 把 yyyy-MM-dd 键格式化为 4 位年-2 位月-2 位日。
String _holidayKey(DateTime date) =>
    '${date.year.toString().padLeft(4, '0')}-'
    '${date.month.toString().padLeft(2, '0')}-'
    '${date.day.toString().padLeft(2, '0')}';

/// 查询某天的法定节假日/调休标注；不在 2025–2026 年数据内返回 null。
DayHolidayInfo? holidayOn(DateTime date) =>
    _holidays[_holidayKey(DateTime(date.year, date.month, date.day))];

/// 构建 2025/2026 节假日与调休表：按国务院办公厅年度通知逐日展开日期区间。
Map<String, DayHolidayInfo> _buildHolidayMap() {
  final Map<String, DayHolidayInfo> map = <String, DayHolidayInfo>{};
  /// 展开一段连续放假日期：[from]..[to] 含首尾，每天写入同一节日名称。
  void addRest(DateTime from, DateTime to, String name) {
    DateTime cursor = DateTime(from.year, from.month, from.day);
    // 逐日推进到结束日期，包含首尾两天。
    while (!cursor.isAfter(to)) {
      map[_holidayKey(cursor)] = DayHolidayInfo(
        date: _holidayKey(cursor),
        name: name,
        isWorkday: false,
      );
      cursor = DateTime(cursor.year, cursor.month, cursor.day + 1);
    }
  }
  /// 写入若干调休上班日（「班」），日期为精确的一天。
  void addWork(List<DateTime> days, String name) {
    // 逐个写入调休上班日，同一天只保留最后一次定义。
    for (final DateTime day in days) {
      map[_holidayKey(day)] = DayHolidayInfo(
        date: _holidayKey(day),
        name: name,
        isWorkday: true,
      );
    }
  }
  // ── 2025 年（国办发明电〔2024〕12号）──
  addRest(DateTime(2025, 1, 1), DateTime(2025, 1, 1), '元旦');
  addRest(DateTime(2025, 1, 28), DateTime(2025, 2, 4), '春节');
  addRest(DateTime(2025, 4, 4), DateTime(2025, 4, 6), '清明节');
  addRest(DateTime(2025, 5, 1), DateTime(2025, 5, 5), '劳动节');
  addRest(DateTime(2025, 5, 31), DateTime(2025, 6, 2), '端午节');
  addRest(DateTime(2025, 10, 1), DateTime(2025, 10, 8), '国庆节、中秋节');
  addWork(
    <DateTime>[DateTime(2025, 1, 26), DateTime(2025, 2, 8)],
    '春节调休上班',
  );
  addWork(<DateTime>[DateTime(2025, 4, 27)], '劳动节调休上班');
  addWork(
    <DateTime>[DateTime(2025, 9, 28), DateTime(2025, 10, 11)],
    '国庆节调休上班',
  );
  // ── 2026 年（国办发明电〔2025〕7号）──
  addRest(DateTime(2026, 1, 1), DateTime(2026, 1, 3), '元旦');
  addRest(DateTime(2026, 2, 15), DateTime(2026, 2, 23), '春节');
  addRest(DateTime(2026, 4, 4), DateTime(2026, 4, 6), '清明节');
  addRest(DateTime(2026, 5, 1), DateTime(2026, 5, 5), '劳动节');
  addRest(DateTime(2026, 6, 19), DateTime(2026, 6, 21), '端午节');
  addRest(DateTime(2026, 9, 25), DateTime(2026, 9, 27), '中秋节');
  addRest(DateTime(2026, 10, 1), DateTime(2026, 10, 7), '国庆节');
  addWork(<DateTime>[DateTime(2026, 1, 4)], '元旦调休上班');
  addWork(
    <DateTime>[DateTime(2026, 2, 14), DateTime(2026, 2, 28)],
    '春节调休上班',
  );
  addWork(<DateTime>[DateTime(2026, 5, 9)], '劳动节调休上班');
  addWork(
    <DateTime>[DateTime(2026, 9, 20), DateTime(2026, 10, 10)],
    '国庆节调休上班',
  );
  return Map<String, DayHolidayInfo>.unmodifiable(map);
}
// #endregion
