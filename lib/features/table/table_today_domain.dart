// ─────────────────────────────────────────────────────────────
// 文件：lib/features/table/table_today_domain.dart
// 职责：从课程表文档计算某天（默认今天）的课程列表与周次，供首页今日面板与时间日历共用。
// 对外入口：TodayScheduleEntry、scheduleWeekOf、todayScheduleEntries。
// 取舍：周次按开学第一周周一的本地日期计算（(日期−开学日)÷7+1），超出 1..weekCount 不显示；
//       星期列取 weekday-1（周一为第 0 列），只读课程表数据，不修改任何表、不读写数据库。
// ─────────────────────────────────────────────────────────────

import 'table_domain.dart';

// #region 模型
/// 某天的一节课程：节次、课程名、地点与所在周次。
class TodayScheduleEntry {
  /// 构造：课程来自某张课程表文档，row 为 0 基节次行号（显示「第 row+1 节」）。
  const TodayScheduleEntry({
    required this.row,
    required this.name,
    required this.location,
    required this.week,
    this.note = '',
  });

  /// 节次行下标（0 基），第 N 节 = row + 1。
  final int row;

  /// 课程名称（已去除首尾空白）。
  final String name;

  /// 上课地点（可为空）。
  final String location;

  /// 所在教学周（1 开始）。
  final int week;

  /// 临时调课备注（如「调至第 3 节」「换到 302 教室」）；普通课程为空。
  final String note;

  /// 界面展示用节次文本，如「第1节」。
  String get periodLabel => '第 ${row + 1} 节';
}
// #endregion

// #region 计算函数
/// 计算日期 [date] 在课程表中的教学周；未设置开学日期、在开学前或超过总周数返回 null。
int? scheduleWeekOf(TableDoc doc, DateTime date) {
  // 非课程表或未设置开学日期时不能换算周次。
  if (doc.kind != TableKind.schedule) return null;
  final DateTime? start = doc.termStartDate;
  // 没有开学日期时无法判断当前第几周。
  if (start == null) return null;
  final DateTime day = DateTime(date.year, date.month, date.day);
  // 开学日之前不属于任何教学周。
  if (day.isBefore(start)) return null;
  final int week = day.difference(start).inDays ~/ 7 + 1;
  // 超过总周数不在课程表范围内。
  if (week < 1 || week > doc.weekCount) return null;
  return week;
}

/// 只按教学周与星期列计算原始课程（不含临时调课覆盖），供调课界面选择原课程。
List<TodayScheduleEntry> baseScheduleEntries(TableDoc doc, DateTime date) {
  final int? week = scheduleWeekOf(doc, date);
  // 不在教学周范围内时当天没有课程。
  if (week == null) return const <TodayScheduleEntry>[];
  // 星期列：DateTime.weekday 1=周一..7=周日，对应列 0..6。
  final int col = date.weekday - 1;
  // 课程表固定七列；若表列数异常不足则当天无法取到对应列。
  if (col < 0 || col >= doc.colCount) return const <TodayScheduleEntry>[];
  final List<TodayScheduleEntry> entries = <TodayScheduleEntry>[];
  // 逐节次取该星期列的课程，只收当周可见且名称非空的课程。
  for (int row = 0; row < doc.rowCount; row++) {
    for (final ScheduleCourse course in doc.cellAt(row, col).courses) {
      // 周次/单双周不满足或课程名为空的课程不上当天列表。
      if (!course.visibleInWeek(week) || course.name.trim().isEmpty) continue;
      entries.add(
        TodayScheduleEntry(
          row: row,
          name: course.name.trim(),
          location: course.location.trim(),
          week: week,
        ),
      );
    }
  }
  return List<TodayScheduleEntry>.unmodifiable(entries);
}

/// 计算某张课程表在 [date] 当天的最终课程（含临时调课覆盖），按节次升序。
///
/// 覆盖以「原节次 + 原课程名」匹配：可取消课程、改到新节次、改地点；取消的课不返回。
List<TodayScheduleEntry> todayScheduleEntries(TableDoc doc, DateTime date) {
  final List<TodayScheduleEntry> base = baseScheduleEntries(doc, date);
  final String key =
      '${date.year.toString().padLeft(4, '0')}-${date.month.toString().padLeft(2, '0')}-${date.day.toString().padLeft(2, '0')}';
  final List<ScheduleOverride> overrides =
      doc.scheduleOverrides[key] ?? const <ScheduleOverride>[];
  // 没有临时调课时直接使用原始课程，不做额外排序复制。
  if (overrides.isEmpty) return base;
  final List<TodayScheduleEntry> effective = <TodayScheduleEntry>[];
  // 逐门原始课程应用对应覆盖（同一天同一门课只有一个覆盖）。
  for (final TodayScheduleEntry entry in base) {
    ScheduleOverride? matched;
    // 按原节次与原课程名匹配覆盖；找不到时保持原课程。
    for (final ScheduleOverride o in overrides) {
      if (o.originalRow == entry.row && o.courseName == entry.name) matched = o;
    }
    // 没有覆盖或覆盖是调整时保留/修改课程；覆盖取消则跳过。
    if (matched == null) {
      effective.add(entry);
    } else if (!matched.cancelled) {
      effective.add(
        TodayScheduleEntry(
          row: matched.newRow ?? entry.row,
          name: entry.name,
          location: matched.newLocation ?? entry.location,
          week: entry.week,
          note: matched.note,
        ),
      );
    }
  }
  // 调换节次后重新按节次稳定排序，保证详情/首页按上课顺序显示。
  effective.sort((TodayScheduleEntry a, TodayScheduleEntry b) => a.row.compareTo(b.row));
  return List<TodayScheduleEntry>.unmodifiable(effective);
}

/// 汇总 [docs] 全部课程表在 [date] 的课程，返回 (课程表文档, 当天课程列表) 列表。
List<({TableDoc doc, List<TodayScheduleEntry> entries})> todayScheduleGroups(
  Iterable<TableDoc> docs,
  DateTime date,
) {
  final List<({TableDoc doc, List<TodayScheduleEntry> entries})> groups =
      <({TableDoc doc, List<TodayScheduleEntry> entries})>[];
  // 逐张课程表计算当天课程，没有课程的课程表不进入结果。
  for (final TableDoc doc in docs) {
    // 只处理课程表类型，自由表格没有课表语义。
    if (doc.kind != TableKind.schedule) continue;
    final List<TodayScheduleEntry> entries = todayScheduleEntries(doc, date);
    // 当天没有课就不产生分组，避免首页列出空条目。
    if (entries.isEmpty) continue;
    groups.add((doc: doc, entries: entries));
  }
  return List<({TableDoc doc, List<TodayScheduleEntry> entries})>.unmodifiable(groups);
}
// #endregion
