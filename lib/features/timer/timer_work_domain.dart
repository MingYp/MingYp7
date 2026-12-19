// ─────────────────────────────────────────────────────────────
// 文件：lib/features/timer/timer_work_domain.dart
// 职责：排班循环、临时请假/调休/休息覆盖、上下班工时会话与月度汇总的纯规则。
// 对外入口：ShiftPattern、ShiftOverride、ShiftOverrideKind、shiftLabelsOnDate、effectiveShiftLabels、
//           WorkSession、autoBreakMinutes、netWorkedMinutes、WorkMonthSummary、buildWorkMonthSummary、formatWorkDuration。
// 取舍：所有时间点为毫秒时间戳，日期按本地日历计算；排班周期从 startDate 起循环，startDate 之前不排班；
//       工时只在「下班打卡」后结算，午休自动扣除仅对毛时长 ≥5 小时的会话扣 60 分钟，其他情况不扣；
//       这些口径都会在界面写明，不自动生成补卡、加班倍率或工资。
// ─────────────────────────────────────────────────────────────

import 'dart:math' as math;

// #region 排班模型
/// 排班循环：起始日期 + 若干天的班次标签列表（同一天可多个班次，如「午班」「晚班」）。
class ShiftPattern {
  /// 构造：startDate 为本地日期 yyyy-MM-dd；cycle 每个元素是一天的班次标签（空列表表示休息）。
  const ShiftPattern({
    this.name = '我的排班',
    required this.startDate,
    required this.cycle,
  });

  /// 排班名称，仅用于界面展示。
  final String name;

  /// 周期第一天对应的本地日期键 yyyy-MM-dd。
  final String startDate;

  /// 每周期各天的班次标签；长度 1..28，空列表表示休息日。
  final List<List<String>> cycle;

  /// 校验范围并返回清理后的副本；非法时不静默截断，由界面提示修正。
  ShiftPattern normalized() {
    // 日期必须为真实存在的 yyyy-MM-dd。
    final DateTime? start = parseWorkDateKey(startDate);
    if (start == null) throw const FormatException('排班起始日期格式应为 yyyy-MM-dd');
    // 周期长度限制 1..28 天，既不支持空周期也避免异常长周期耗内存。
    if (cycle.isEmpty || cycle.length > 28) {
      throw const FormatException('排班周期需为 1 至 28 天');
    }
    final List<List<String>> days = <List<String>>[];
    // 逐天清理标签：去空白、跳过空串、同一天去重，限制标签长度与数量。
    for (final List<String> labels in cycle) {
      final List<String> clean = <String>[];
      // 每天最多 4 个班次标签，足够覆盖早中晚夜/半天等排法。
      for (final String raw in labels) {
        final String label = raw.trim();
        // 空标签不加入；重复标签只保留第一次出现的。
        if (label.isEmpty) continue;
        if (label.length > 20) throw const FormatException('班次标签不能超过 20 个字符');
        if (!clean.contains(label) && clean.length < 4) clean.add(label);
      }
      days.add(List<String>.unmodifiable(clean));
    }
    return ShiftPattern(
      name: name.trim().isEmpty ? '我的排班' : name.trim(),
      startDate: startDate,
      cycle: List<List<String>>.unmodifiable(days),
    );
  }

  /// 返回本周期第 [index] 天（0 基）的班次标签；越界返回空列表视为休息。
  List<String> cycleDay(int index) =>
      index < 0 || index >= cycle.length ? const <String>[] : cycle[index];
}

/// 某一天的手工覆盖类型：请假、调休或休息。
enum ShiftOverrideKind {
  /// 请假：当天不排班，统计为请假。
  leave,

  /// 调休：当天休息，统计为调休。
  compensatory,

  /// 休息：额外安排的休息日。
  rest,
}

/// 覆盖类型的中文标签与存储名解析。
extension ShiftOverrideKindLabel on ShiftOverrideKind {
  /// 界面展示用中文名。
  String get label => switch (this) {
    ShiftOverrideKind.leave => '请假',
    ShiftOverrideKind.compensatory => '调休',
    ShiftOverrideKind.rest => '休息',
  };
}

/// 某一天的手工覆盖记录：日期、类型与备注。
class ShiftOverride {
  /// 构造：date 为 yyyy-MM-dd，kind 为覆盖类型，note 可空。
  const ShiftOverride({required this.date, required this.kind, this.note = ''});

  /// 本地日期键 yyyy-MM-dd。
  final String date;

  /// 覆盖类型。
  final ShiftOverrideKind kind;

  /// 备注（如「事假半天」），最长 100 字。
  final String note;
}
// #endregion

// #region 日期与排班计算
/// 解析 yyyy-MM-dd 为本地零点 DateTime；格式非法或日期溢出返回 null。
DateTime? parseWorkDateKey(String key) {
  // 先按固定格式检查，避免 DateTime.tryParse 接受噪声格式。
  if (!RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(key)) return null;
  final int? year = int.tryParse(key.substring(0, 4));
  final int? month = int.tryParse(key.substring(5, 7));
  final int? day = int.tryParse(key.substring(8, 10));
  // 年份必须为正，月日由 DateTime 归一化后再核对是否溢出。
  if (year == null || month == null || day == null || year < 1) return null;
  final DateTime value = DateTime(year, month, day);
  // 例如 2 月 30 日会被归一化到 3 月，必须拒绝而不是静默改日期。
  if (value.year != year || value.month != month || value.day != day) return null;
  return value;
}

/// 把本地日期格式化为 yyyy-MM-dd 日期键，用于排班与工时归属。
String workDateKey(DateTime date) =>
    '${date.year.toString().padLeft(4, '0')}-'
    '${date.month.toString().padLeft(2, '0')}-'
    '${date.day.toString().padLeft(2, '0')}';

/// 计算日期 [date] 在排班周期中的原始班次标签；startDate 之前或解析失败返回空。
List<String> shiftLabelsOnDate(ShiftPattern pattern, DateTime date) {
  final DateTime? start = parseWorkDateKey(pattern.startDate);
  // 起始日期非法或周期为空时无法排班，返回空列表避免越界。
  if (start == null || pattern.cycle.isEmpty) return const <String>[];
  final DateTime day = DateTime(date.year, date.month, date.day);
  // 起始日期之前不排班，不把周期倒推成历史班次。
  if (day.isBefore(start)) return const <String>[];
  final int diffDays = day.difference(start).inDays;
  return pattern.cycleDay(diffDays % pattern.cycle.length);
}

/// 计算某天的最终班次：有手工覆盖（请假/调休/休息）优先，否则用排班周期。
List<String> effectiveShiftLabels(
  ShiftPattern pattern,
  Map<String, ShiftOverride> overrides,
  DateTime date,
) {
  final ShiftOverride? override = overrides[workDateKey(date)];
  // 手工覆盖优先：当天显示请假/调休/休息，不再显示原班次。
  if (override != null) return <String>[override.kind.label];
  return shiftLabelsOnDate(pattern, date);
}

/// 判断某天最终是否上班（存在非「休息」字样班次且无请假/调休/休息覆盖）。
bool isWorkDay(
  ShiftPattern pattern,
  Map<String, ShiftOverride> overrides,
  DateTime date,
) {
  // 任何手工覆盖（请假/调休/休息）都不算上班日。
  if (overrides.containsKey(workDateKey(date))) return false;
  final List<String> labels = shiftLabelsOnDate(pattern, date);
  // 有至少一个不含「休」的班次即视为上班日；纯「休息」标签不算。
  return labels.any((String label) => !label.contains('休'));
}
// #endregion

// #region 工时会话
/// 一次上下班打卡会话：上班时间、下班时间（未打卡为 null）、午休扣除与备注。
class WorkSession {
  /// 构造：时间点为毫秒时间戳，breakMinutes 为下班结算时自动扣除的午休分钟数。
  const WorkSession({
    this.id,
    required this.startMs,
    this.endMs,
    this.breakMinutes = 0,
    this.note = '',
    this.createdAt = 0,
  });

  /// 数据库主键；为空表示尚未落库。
  final int? id;

  /// 上班打卡时刻毫秒时间戳。
  final int startMs;

  /// 下班打卡时刻毫秒时间戳；null 表示仍在上班未打下班卡。
  final int? endMs;

  /// 午休扣除分钟数（下班时自动计算并保存）。
  final int breakMinutes;

  /// 备注，最长 200 字。
  final String note;

  /// 记录创建时刻毫秒时间戳。
  final int createdAt;

  /// 是否仍未打下班卡。
  bool get isOpen => endMs == null;

  /// 上班本地时间。
  DateTime get start => DateTime.fromMillisecondsSinceEpoch(startMs);

  /// 下班本地时间；未下班时返回 null。
  DateTime? get end =>
      endMs == null ? null : DateTime.fromMillisecondsSinceEpoch(endMs!);

  /// 毛时长（分钟，向下取整）；未下班返回 null。
  int? get grossMinutes {
    final int? stop = endMs;
    // 未打下班卡时不估算时长，避免把正在上班的时间当作已完成工时。
    if (stop == null) return null;
    final int minutes = (stop - startMs) ~/ 60000;
    return math.max(0, minutes);
  }

  /// 净工时（分钟）；未下班返回 0，毛时长减午休扣除且不小于 0。
  int get netMinutes {
    final int? gross = grossMinutes;
    // 未下班会话不计入工时统计与报表，返回 0。
    if (gross == null) return 0;
    return math.max(0, gross - breakMinutes);
  }

  /// 是否跨自然日（下班与上班不在同一本地日期）。
  bool get crossesMidnight {
    final DateTime? stop = end;
    // 未下班无法判断跨日，按否处理。
    if (stop == null) return false;
    final DateTime a = start;
    return a.year != stop.year || a.month != stop.month || a.day != stop.day;
  }
}

/// 自动午休扣除规则：毛时长 ≥5 小时扣 60 分钟，否则不扣。
int autoBreakMinutes(int grossMinutes) {
  // 短班次（不足 5 小时）不扣午休，避免把正常短班算成负工时。
  if (grossMinutes < 300) return 0;
  return 60;
}

/// 把分钟格式化为「X小时Y分」中文时长；负数按 0 显示。
String formatWorkDuration(int minutes) {
  final int safe = math.max(0, minutes);
  final int hours = safe ~/ 60;
  final int mins = safe % 60;
  // 整小时不显示「0分」，不足一小时不显示「0小时」前缀。
  if (hours == 0) return '$mins分钟';
  if (mins == 0) return '$hours小时';
  return '$hours小时$mins分钟';
}

/// 把毫秒时间戳格式化为本地「HH:mm」；用于上下班时间展示。
String formatWorkClock(int milliseconds) {
  final DateTime time = DateTime.fromMillisecondsSinceEpoch(milliseconds);
  return '${time.hour.toString().padLeft(2, '0')}:'
      '${time.minute.toString().padLeft(2, '0')}';
}

/// 把日期键 yyyy-MM-dd 转为「MM-DD」短文本，便于工时报表行显示。
String shortWorkDate(String dateKey) =>
    dateKey.length >= 10 ? dateKey.substring(5) : dateKey;

/// 星期中文标签（1=周一 … 7=周日）。
String weekdayLabel(DateTime date) =>
    const <String>['周一', '周二', '周三', '周四', '周五', '周六', '周日'][date.weekday - 1];
// #endregion

// #region 月度汇总
/// 某个月的工时汇总：只统计已打下班卡的会话。
class WorkMonthSummary {
  /// 构造：由 buildWorkMonthSummary 根据同一批已结算会话算出。
  const WorkMonthSummary({
    required this.month,
    required this.closedSessions,
    required this.workedDays,
    required this.totalGrossMinutes,
    required this.totalBreakMinutes,
    required this.totalNetMinutes,
  });

  /// 月份键 yyyy-MM。
  final String month;

  /// 已结算会话列表（按上班时间升序），供明细与导出复用。
  final List<WorkSession> closedSessions;

  /// 有已结算工时的自然日天数（按上班日期去重）。
  final int workedDays;

  /// 毛时长合计（分钟）。
  final int totalGrossMinutes;

  /// 午休扣除合计（分钟）。
  final int totalBreakMinutes;

  /// 净工时合计（分钟）。
  final int totalNetMinutes;
}

/// 计算指定月份（按上班打卡本地日期归属）的工时汇总；未下班会话不计入并保留原样。
WorkMonthSummary buildWorkMonthSummary(
  Iterable<WorkSession> allSessions,
  String month,
) {
  final List<WorkSession> closed = <WorkSession>[];
  final Set<String> days = <String>{};
  int grossSum = 0;
  int breakSum = 0;
  int netSum = 0;
  // 逐条筛选该月且已下班结算的会话，按分钟累加不重复计算。
  for (final WorkSession session in allSessions) {
    // 未下班的会话不参与汇总，也不进入报表明细。
    if (session.isOpen) continue;
    final String dayKey = workDateKey(session.start);
    // 只统计上班日期属于目标月份的会话，跨月由上班日期归属整条记录。
    if (!dayKey.startsWith('$month-')) continue;
    closed.add(session);
    days.add(dayKey);
    grossSum += session.grossMinutes ?? 0;
    breakSum += session.breakMinutes;
    netSum += session.netMinutes;
  }
  // 按上班时间升序排列，导出表格与界面明细共用这个稳定顺序。
  closed.sort((WorkSession a, WorkSession b) => a.startMs.compareTo(b.startMs));
  return WorkMonthSummary(
    month: month,
    closedSessions: List<WorkSession>.unmodifiable(closed),
    workedDays: days.length,
    totalGrossMinutes: grossSum,
    totalBreakMinutes: breakSum,
    totalNetMinutes: netSum,
  );
}
// #endregion
