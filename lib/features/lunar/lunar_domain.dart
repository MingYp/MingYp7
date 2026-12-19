// ─────────────────────────────────────────────────────────────
// 文件：lib/features/lunar/lunar_domain.dart
// 职责：公历转农历（含闰月）、农历日/月中文名、二十四节气与中国传统节日的纯计算。
// 对外入口：LunarDate、toLunar、fromLunar、lunarDayLabel、solarTermOf、lunarFestivalsOf、solarFestivalsOf。
// 取舍：农历用「1900–2100 年压缩表」查表 + 天文近似计算节气，全部为纯函数、不依赖时区与界面；
//       表按常见公历农历对照数据整理，覆盖到 2100 年足够日常使用。
//       节日只收录全体中国人都过的传统节日（春节、元宵、端午、中秋、重阳、除夕）与几个固定公历日，
//       不引入调休、不猜放假安排——这是日历显示，不是放假通知。
// ─────────────────────────────────────────────────────────────

// #region 农历数据表
// 每年 32 位信息（十六进制）：
//   bit 0–3  闰月月份（0 表示无闰月）
//   bit 4–15 一月至十二月各月大小（1 为大月 30 天，0 为小月 29 天），从低位起依次是正月…腊月
//   bit 16–19 闰月天数（1 为大月 30 天，0 为小月 29 天）
//   bit 20–24 春节相对 1 月 31 日的偏移天数（用于内部换算）
// 表从 1900 年开始。
const List<int> _lunarInfo = <int>[
  0x04bd8, 0x04ae0, 0x0a570, 0x054d5, 0x0d260, 0x0d950, 0x16554, 0x056a0,
  0x09ad0, 0x055d2, 0x04ae0, 0x0a5b6, 0x0a4d0, 0x0d250, 0x1d255, 0x0b540,
  0x0d6a0, 0x0ada2, 0x095b0, 0x14977, 0x04970, 0x0a4b0, 0x0b4b5, 0x06a50,
  0x06d40, 0x1ab54, 0x02b60, 0x09570, 0x052f2, 0x04970, 0x06566, 0x0d4a0,
  0x0ea50, 0x06e95, 0x05ad0, 0x02b60, 0x186e3, 0x092e0, 0x1c8d7, 0x0c950,
  0x0d4a0, 0x1d8a6, 0x0b550, 0x056a0, 0x1a5b4, 0x025d0, 0x092d0, 0x0d2b2,
  0x0a950, 0x0b557, 0x06ca0, 0x0b550, 0x15355, 0x04da0, 0x0a5b0, 0x14573,
  0x052b0, 0x0a9a8, 0x0e950, 0x06aa0, 0x0aea6, 0x0ab50, 0x04b60, 0x0aae4,
  0x0a570, 0x05260, 0x0f263, 0x0d950, 0x05b57, 0x056a0, 0x096d0, 0x04dd5,
  0x04ad0, 0x0a4d0, 0x0d4d4, 0x0d250, 0x0d558, 0x0b540, 0x0b6a0, 0x195a6,
  0x095b0, 0x049b0, 0x0a974, 0x0a4b0, 0x0b27a, 0x06a50, 0x06d40, 0x0af46,
  0x0ab60, 0x09570, 0x04af5, 0x04970, 0x064b0, 0x074a3, 0x0ea50, 0x06b58,
  0x055c0, 0x0ab60, 0x096d5, 0x092e0, 0x0c960, 0x0d954, 0x0d4a0, 0x0da50,
  0x07552, 0x056a0, 0x0abb7, 0x025d0, 0x092d0, 0x0cab5, 0x0a950, 0x0b4a0,
  0x0baa4, 0x0ad50, 0x055d9, 0x04ba0, 0x0a5b0, 0x15176, 0x052b0, 0x0a930,
  0x07954, 0x06aa0, 0x0ad50, 0x05b52, 0x04b60, 0x0a6e6, 0x0a4e0, 0x0d260,
  0x0ea65, 0x0d530, 0x05aa0, 0x076a3, 0x096d0, 0x04afb, 0x04ad0, 0x0a4d0,
  0x1d0b6, 0x0d250, 0x0d520, 0x0dd45, 0x0b5a0, 0x056d0, 0x055b2, 0x049b0,
  0x0a577, 0x0a4b0, 0x0aa50, 0x1b255, 0x06d20, 0x0ada0, 0x14b63, 0x09370,
  0x049f8, 0x04970, 0x064b0, 0x168a6, 0x0ea50, 0x06b20, 0x1a6c4, 0x0aae0,
  0x0a2e0, 0x0d2e3, 0x0c960, 0x0d557, 0x0d4a0, 0x0da50, 0x05d55, 0x056a0,
  0x0a6d0, 0x055d4, 0x052d0, 0x0a9b8, 0x0a950, 0x0b4a0, 0x0b6a6, 0x0ad50,
  0x055a0, 0x0aba4, 0x0a5b0, 0x052b0, 0x0b273, 0x06930, 0x07337, 0x06aa0,
  0x0ad50, 0x14b55, 0x04b60, 0x0a570, 0x054e4, 0x0d160, 0x0e968, 0x0d520,
  0x0daa0, 0x16aa6, 0x056d0, 0x04ae0, 0x0a9d4, 0x0a2d0, 0x0d150, 0x0f252,
  0x0d520,
];

// 农历月份的基准日：1900 年 1 月 31 日（农历 1900 年正月初一）。
final DateTime _lunarBase = DateTime(1900, 1, 31);
// #endregion

// #region 农历结果
/// 一个农历日期：年、月、日、是否闰月，附带当天的节日与节气标签。
class LunarDate {
  const LunarDate({
    required this.year,
    required this.month,
    required this.day,
    required this.isLeap,
    required this.dayLabel,
    required this.monthLabel,
    this.festival,
    this.solarTerm,
  });

  /// 农历年（以正月初一为界，不是公历年）。
  final int year;

  /// 农历月 1–12。
  final int month;

  /// 农历日 1–30。
  final int day;

  /// 是否为闰月。
  final bool isLeap;

  /// 日的汉字写法，初一…三十。
  final String dayLabel;

  /// 月的汉字写法，正月…腊月。
  final String monthLabel;

  /// 当天的传统节日；没有则为 null。
  final String? festival;

  /// 当天的节气；没有则为 null。
  final String? solarTerm;

  /// 日历格子里的一行短标签：节日与节气优先（它们更值得一眼看到），
  /// 其余日子一律显示农历日（初一、初二…三十），否则格子里会空着，
  /// 看起来像「农历没显示全」。
  String get shortLabel {
    final String? event = festival ?? solarTerm;
    if (event != null) return event;
    // 初一同时把月份带出来，用户能看出这是几月开头（如「正月」）。
    if (day == 1) return isLeap ? '闰$monthLabel' : monthLabel;
    return dayLabel;
  }

  /// 完整中文描述，例如「正月初一」或「闰六月初五」。
  String get fullLabel => '${isLeap ? '闰' : ''}$monthLabel$dayLabel';
}
// #endregion

// #region 查表换算
// 某农历年的闰月月份；0 表示无闰月。
int _leapMonth(int year) => _lunarInfo[year - 1900] & 0xf;

// 某农历年闰月的天数；无闰月返回 0。
int _leapDays(int year) {
  if (_leapMonth(year) == 0) return 0;
  return (_lunarInfo[year - 1900] & 0x10000) != 0 ? 30 : 29;
}

// 某农历年第 month 月（不含闰月）的天数。
int _monthDays(int year, int month) {
  return (_lunarInfo[year - 1900] & (0x10000 >> month)) != 0 ? 30 : 29;
}

// 某农历年总天数，用于判断公历日期落在农历哪一年。
int _yearDays(int year) {
  int sum = 348; // 12 个月 × 29 天
  for (int bit = 0x8000; bit > 0x8; bit >>= 1) {
    if ((_lunarInfo[year - 1900] & bit) != 0) sum += 1;
  }
  return sum + _leapDays(year);
}

/// 公历日期转农历；超出 1900–2100 范围时返回 null，页面据此不显示农历。
LunarDate? toLunar(DateTime date) {
  final int year = date.year;
  if (year < 1900 || year > 2100) return null;
  // 只比较年月日，时分秒不参与换算。
  final DateTime day = DateTime(date.year, date.month, date.day);
  int offset = day.difference(_lunarBase).inDays;
  if (offset < 0) return null;

  int lunarYear = 1900;
  // 逐年扣减，直到落进某一年。
  while (lunarYear <= 2100) {
    final int days = _yearDays(lunarYear);
    if (offset < days) break;
    offset -= days;
    lunarYear++;
  }
  if (lunarYear > 2100) return null;

  final int leap = _leapMonth(lunarYear);
  bool isLeap = false;
  int lunarMonth = 1;
  // 按月扣减；闰月插在对应月份之后单独占一格。
  while (lunarMonth <= 12) {
    final int days = isLeap ? _leapDays(lunarYear) : _monthDays(lunarYear, lunarMonth);
    if (offset < days) break;
    offset -= days;
    if (leap == lunarMonth && !isLeap) {
      // 正常月走完先进入闰月，不增加月份序号。
      isLeap = true;
    } else {
      if (isLeap) isLeap = false;
      lunarMonth++;
    }
  }
  final int lunarDay = offset + 1;
  final LunarDate base = LunarDate(
    year: lunarYear,
    month: lunarMonth,
    day: lunarDay,
    isLeap: isLeap,
    dayLabel: lunarDayLabel(lunarDay),
    monthLabel: _monthLabel(lunarMonth),
  );
  // 节日与节气都按公历日附着，农历日期只提供身份。
  final String? festival =
      _lunarFestivalOf(lunarMonth, lunarDay, isLeap) ?? _solarFestivalOf(day);
  return LunarDate(
    year: base.year,
    month: base.month,
    day: base.day,
    isLeap: base.isLeap,
    dayLabel: base.dayLabel,
    monthLabel: base.monthLabel,
    festival: festival,
    solarTerm: solarTermOf(day),
  );
}

/// 农历转公历：按农历年、月、日求公历日期（UTC 零点）；只处理非闰月。
///
/// 年份限 1900～2100；某月只有 29 天而传入 30 日时按该月最后一天处理，
/// 与民间「腊月三十遇到小月就过廿九」的习惯一致。闰月没有独立参数，不支持。
DateTime? fromLunar({required int year, required int month, required int day}) {
  // 年份必须落在压缩表范围，月份限定 1～12，日必须为正数。
  if (year < 1900 || year > 2100 || month < 1 || month > 12 || day < 1) {
    return null;
  }
  int offset = 0;
  // 先累计从 1900 年到目标年前一年的总天数，再处理目标年内的月份。
  for (int y = 1900; y < year; y++) {
    offset += _yearDays(y);
  }
  final int leap = _leapMonth(year);
  // 逐月累加天数；闰月插在同序号正常月之后，需要一并计入偏移。
  for (int m = 1; m < month; m++) {
    offset += _monthDays(year, m);
    // 目标月之前的闰月也要计入，否则后续日期会整体提前一个月。
    if (leap == m) offset += _leapDays(year);
  }
  final int daysInMonth = _monthDays(year, month);
  // 只接受 1～30 日；29 天的小月传入 30 日按月末处理，更大的日期拒绝。
  if (day > 30 || (day > daysInMonth && !(day == 30 && daysInMonth == 29))) {
    return null;
  }
  final int effectiveDay = day > daysInMonth ? daysInMonth : day;
  offset += effectiveDay - 1;
  // 用 UTC 基准加天数，避免本地时区或夏令时影响日期结果。
  return DateTime.utc(1900, 1, 31).add(Duration(days: offset));
}
// #endregion

// #region 中文名
const List<String> _monthLabels = <String>[
  '正月', '二月', '三月', '四月', '五月', '六月',
  '七月', '八月', '九月', '十月', '冬月', '腊月',
];
// 日的十位前缀：1–9 号是「初」，10–19 号由下面单独处理成「十」开头，
// 20–29 号是「廿」，30 号是「三十」。
const List<String> _dayTens = <String>['初', '初', '廿', '三'];
const List<String> _dayDigits = <String>[
  '十', '一', '二', '三', '四', '五', '六', '七', '八', '九',
];

// 农历月名；超出范围按数字兜底，不抛错。
String _monthLabel(int month) =>
    month >= 1 && month <= 12 ? _monthLabels[month - 1] : '$month月';

/// 农历日的汉字写法：初一、十五、二十、廿一、三十。
String lunarDayLabel(int day) {
  if (day == 10) return '初十';
  if (day == 20) return '二十';
  if (day == 30) return '三十';
  final int tens = day ~/ 10;
  final int ones = day % 10;
  // 1–9 号读「初一…初九」，10–19 号读「十一…十九」，越界按数字兜底。
  if (tens == 0) return '初${_dayDigits[day]}';
  if (tens == 1) return '十${_dayDigits[ones]}';
  return '${_dayTens[tens]}${_dayDigits[ones]}';
}
// #endregion

// #region 节日与节气
// 农历固定日的传统节日；闰月不过节，与民间习惯一致。
String? _lunarFestivalOf(int month, int day, bool isLeap) {
  if (isLeap) return null;
  return switch ((month, day)) {
    (1, 1) => '春节',
    (1, 15) => '元宵',
    (5, 5) => '端午',
    (7, 7) => '七夕',
    (7, 15) => '中元',
    (8, 15) => '中秋',
    (9, 9) => '重阳',
    (12, 8) => '腊八',
    // 除夕是腊月最后一天，可能 29 也可能 30，这里两种都认。
    (12, 29) => '除夕',
    (12, 30) => '除夕',
    _ => null,
  };
}

// 公历固定日的节日：只放全国人民都过的几个，不做纪念日大全。
String? _solarFestivalOf(DateTime day) {
  return switch ((day.month, day.day)) {
    (1, 1) => '元旦',
    (3, 8) => '妇女节',
    (5, 1) => '劳动节',
    (5, 4) => '青年节',
    (6, 1) => '儿童节',
    (7, 1) => '建党节',
    (8, 1) => '建军节',
    (9, 10) => '教师节',
    (10, 1) => '国庆节',
    _ => null,
  };
}

// 二十四节气名，按公历顺序。
const List<String> _solarTerms = <String>[
  '小寒', '大寒', '立春', '雨水', '惊蛰', '春分',
  '清明', '谷雨', '立夏', '小满', '芒种', '夏至',
  '小暑', '大暑', '立秋', '处暑', '白露', '秋分',
  '寒露', '霜降', '立冬', '小雪', '大雪', '冬至',
];

/// 某天是否是节气日；返回节气名，否则 null。
///
/// 采用常用的「寿星公式」近似：日序 = INT(Y × 0.2422 + C) − L，
/// 其中 Y 是年份后两位、C 是该节气在 21 世纪的世纪常数、L 为闰年修正。
/// 它在 2000–2099 年与真实节气最多差一天，作为日历提示足够；
/// 不追求天文精密（真正精确需要太阳黄经计算）。
String? solarTermOf(DateTime date) {
  final int year = date.year;
  if (year < 2000 || year > 2099) return null;
  final int index = _solarTermIndexAt(date);
  if (index < 0) return null;
  return _solarTerms[index];
}

// 判断该日期是否落在某节气的当日，返回节气在 _solarTerms 中的下标。
int _solarTermIndexAt(DateTime date) {
  final int year = date.year;
  final int y = year % 100;
  for (int i = 0; i < 24; i++) {
    // 每个节气固定属于某个月；先按月份快速排除。
    final int month = i ~/ 2 + 1;
    if (date.month != month) continue;
    // 1、2 月的节气跨在上一年的闰年修正里，其余月份用当年修正。
    final int leapFix = month <= 2 ? (y - 1) ~/ 4 : y ~/ 4;
    final int day = ((y * 0.2422 + _solarTermC[i]).floor()) - leapFix;
    if (day == date.day) return i;
  }
  return -1;
}

// 二十四节气在 21 世纪（2000–2099）的世纪常数 C，按 _solarTerms 顺序。
// 这些是通行的寿星公式取值，个别年份有一天的例外，日历提示不追求逐日精确。
const List<double> _solarTermC = <double>[
  6.11, 20.84, 4.6295, 19.4599, 5.63, 20.646,
  5.59, 20.888, 5.52, 21.86, 5.638, 21.37,
  7.108, 23.13, 7.5, 23.35, 7.646, 23.042,
  8.318, 23.438, 7.438, 22.36, 7.18, 21.94,
];

/// 某天全部节日标签：农历传统节日 + 公历节日，去重后按出现顺序。
List<String> festivalsOf(DateTime date) {
  final LunarDate? lunar = toLunar(date);
  final List<String> result = <String>[];
  if (lunar?.festival != null) result.add(lunar!.festival!);
  final String? solar = _solarFestivalOf(DateTime(date.year, date.month, date.day));
  if (solar != null && !result.contains(solar)) result.add(solar);
  return result;
}
// #endregion
