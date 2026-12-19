// ─────────────────────────────────────────────────────────────
// 文件：lib/features/calc/calc_date_domain.dart
// 职责：日期相差天数与日期加减的纯函数，只按自然日计算，不依赖界面与系统时钟。
// 对外入口：daysBetweenDates、addDays、formatCalcDate、weekdayLabel。
// 取舍：统一转成 UTC 零点再比较，避开本地夏令时让一天变成 23 或 25 小时；
//       调用方负责传入「今天」，纯函数不自己读取时钟，便于用户写测试。
// ─────────────────────────────────────────────────────────────

// #region 日期运算
/// 取日期的 UTC 零点，只保留年月日，丢弃时分秒与本地时区偏移。
DateTime _dateOnly(DateTime date) => DateTime.utc(date.year, date.month, date.day);

/// 计算 [b] 与 [a] 相差的自然日天数；结果为正表示 b 在 a 之后。
int daysBetweenDates(DateTime a, DateTime b) =>
    _dateOnly(b).difference(_dateOnly(a)).inDays;

/// 在 [date] 上加减 [days] 天，返回同一年月日口径的本地日期。
DateTime addDays(DateTime date, int days) {
  // 在 UTC 上加天数不受夏令时影响，再转回本地年月日供日期选择器继续使用。
  final DateTime shifted = _dateOnly(date).add(Duration(days: days));
  return DateTime(shifted.year, shifted.month, shifted.day);
}
// #endregion

// #region 日期显示
/// 格式化为「2026-12-19」这类补零的 ISO 日期，便于输入与核对。
String formatCalcDate(DateTime date) {
  final String month = date.month.toString().padLeft(2, '0');
  final String day = date.day.toString().padLeft(2, '0');
  return '${date.year.toString().padLeft(4, '0')}-$month-$day';
}

/// 返回中文星期名称；Dart 的 weekday 固定 1=周一、7=周日。
String weekdayLabel(DateTime date) {
  const List<String> labels = <String>['周一', '周二', '周三', '周四', '周五', '周六', '周日'];
  // 先把 weekday 取到局部变量，下面越界检查与下标访问共用同一个值。
  final int weekday = _dateOnly(date).weekday;
  // 防御非法 weekday：越界时回退空串，避免下标访问抛异常拖垮整个日期页面。
  if (weekday < 1 || weekday > 7) return '';
  return labels[weekday - 1];
}
// #endregion
