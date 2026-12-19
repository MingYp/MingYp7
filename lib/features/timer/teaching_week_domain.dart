// ─────────────────────────────────────────────────────────────
// 文件：lib/features/timer/teaching_week_domain.dart
// 职责：教学周计算的纯规则：以开学日期为第 1 教学周第一天，每 7 天一周。
// 对外入口：teachingWeekOf、teachingWeekLabel。
// 取舍：只做自然日差计算，不读取校历、不判断节假日；开学日期由用户设置并保存在偏好中。
// ─────────────────────────────────────────────────────────────

// #region 计算
/// 计算给定日期是第几教学周；早于开学日期时返回 null（学期尚未开始）。
int? teachingWeekOf({required DateTime semesterStart, required DateTime date}) {
  final DateTime start = DateTime.utc(
    semesterStart.year,
    semesterStart.month,
    semesterStart.day,
  );
  final DateTime day = DateTime.utc(date.year, date.month, date.day);
  final int difference = day.difference(start).inDays;
  // 早于开学日期还没有进入教学周，返回 null 由页面显示「学期尚未开始」。
  if (difference < 0) return null;
  // 第 1 周覆盖开学起的前 7 天，之后每满 7 天进入下一周。
  return difference ~/ 7 + 1;
}

/// 把教学周序号转成显示文本；null 表示学期尚未开始。
String teachingWeekLabel(int? week) =>
    week == null ? '学期尚未开始' : '第 $week 教学周';
// #endregion
