// ─────────────────────────────────────────────────────────────
// 文件：lib/features/checkin/checkin_domain.dart
// 职责：签到单次备注校验、历史匹配、单层分类、稳定选择快照、周期、日期键、月历与统计的纯规则。
// 对外入口：validateCheckinRecordNote、matchesCheckinHistory、CheckinCategory、CheckinSelectionSnapshot、
//           normalizeCheckinCategoryName、CheckinSchedule、dateKey、parseDateKey、calendarCells、computeStats、computeMonthStats。
// 取舍：时钟一律由调用方传入；用 UTC 承载「日历日期」而非真实时刻，
//       所有跨日/周运算重新构造 UTC 日期，避免本地夏令时改变天数。
// ─────────────────────────────────────────────────────────────

// #region 单次纯文本备注
/// 备注上限按 Unicode 码点计算，中文与补充平面汉字都只计一字，不按 UTF-16 长度误计。
const int kCheckinRecordNoteLimit = 500;

/// 仅校验长度并原样返回；保留用户空白与换行，空文本表示主动清空备注。
/// 不读时钟、不生成记录，也不把备注混入签到次数或连续统计。
String validateCheckinRecordNote(String note) {
  if (note.runes.length > kCheckinRecordNoteLimit) {
    throw ArgumentError('单次打卡备注最多 $kCheckinRecordNoteLimit 字');
  }
  return note;
}
// #endregion

// #region 历史查询
/// 以签到日期键或原备注的字面子串匹配；补签开关独立限制记录的候选范围。
/// 日期不转时区、不要求查询词是完整日期；备注保留空白和大小写，不解释通配符。
bool matchesCheckinHistory({
  required String date,
  required String note,
  required bool isMakeup,
  required String query,
  required bool makeupOnly,
}) =>
    (!makeupOnly || isMakeup) &&
    (query.isEmpty || date.contains(query) || note.contains(query));
// #endregion

// #region 单层分类与稳定选择快照
/// 单层自定义分类只存稳定身份、名称和版本，不引入父分类或当前时钟。
class CheckinCategory {
  /// 版本缺省为零，便于旧构造入口及纯规则使用者独立构造分类。
  const CheckinCategory({
    required this.id,
    required this.name,
    this.revision = 0,
  });

  /// 分类身份不随重命名变化，项目始终通过此值关联。
  final int id;

  /// 展示名称；空白校验由纯函数统一处理，数据库不承担 UI 语义。
  final String name;

  /// 乐观版本防止删除或重命名确认期间覆盖另一份修改。
  final int revision;
}

/// 批量操作仅保存用户逐个勾选的身份和版本，不从筛选或分页推导隐含选区。
class CheckinSelectionSnapshot {
  /// 防御性复制并校验身份，等待确认或事务期间原集合无法扩大本次选区。
  CheckinSelectionSnapshot(Map<int, int> revisions)
    : revisions = Map<int, int>.unmodifiable(revisions) {
    if (revisions.isEmpty ||
        revisions.entries.any((entry) => entry.key <= 0 || entry.value < 0)) {
      throw ArgumentError('请选择有效的打卡项目');
    }
  }

  /// 键为项目稳定 ID，值为勾选时读到的版本；只读映射不能被页面后续修改。
  final Map<int, int> revisions;

  /// 人类可读数量与事务校验使用同一份集合，避免确认文案与实际写入数量不同。
  int get count => revisions.length;
}

/// 分类名称沿用项目的首尾空白归一策略，拒绝空输入但不偷偷改内部文字。
String normalizeCheckinCategoryName(String name) {
  final normalized = name.trim();
  if (normalized.isEmpty) throw ArgumentError('分类名称不能为空');
  return normalized;
}
// #endregion

// #region 周期规则
/// 三种周期分别以应签日或达标周计算连续，修改规则后直接重算全部历史。
enum CheckinScheduleType {
  /// 每个自然日都是应签日。
  daily,

  /// 仅勾选的星期是应签日，其余日期的额外签到只计入累计。
  weekdays,

  /// 每周达到指定次数即完成，不约束具体签到星期。
  weeklyCount,
}

/// 不可变周期配置；周一为位掩码的最低位，周目标只能是一至七次。
class CheckinSchedule {
  /// 默认每日，保留旧版调用入口；其他模式由编辑器显式选择。
  const CheckinSchedule({
    this.type = CheckinScheduleType.daily,
    this.weekdayMask = 127,
    this.weeklyTarget = 3,
  }) : assert(weekdayMask >= 1 && weekdayMask <= 127),
       assert(weeklyTarget >= 1 && weeklyTarget <= 7);

  /// 周期类型决定使用应签日连续还是达标周连续。
  final CheckinScheduleType type;

  /// 周一 bit0 至周日 bit6；指定日期模式至少保留一个应签日。
  final int weekdayMask;

  /// 每周次数模式的完整目标，创建所在的首周也不按剩余天数折算。
  final int weeklyTarget;

  /// 面向界面的中文周期说明，避免各入口自行拼接不同文案。
  String get label {
    switch (type) {
      case CheckinScheduleType.daily:
        return '每天';
      // 每周 N 次：把目标次数写进文案，让用户知道这周要签几次。
      case CheckinScheduleType.weeklyCount:
        return '每周 $weeklyTarget 次';
      case CheckinScheduleType.weekdays:
        const names = <String>['周一', '周二', '周三', '周四', '周五', '周六', '周日'];
        final selected = <String>[];
        for (var index = 0; index < names.length; index++) {
          if ((weekdayMask & (1 << index)) != 0) selected.add(names[index]);
        }
        return '每周 ${selected.join('、')}';
    }
  }

  /// 周次数模式允许任何一天推进目标，统计以周为单位。
  bool get isWeeklyCount => type == CheckinScheduleType.weeklyCount;

  /// 判断日期是否允许推进周期；周次数每天可签，非应签日仍允许额外记录。
  bool isDue(DateTime day) =>
      type != CheckinScheduleType.weekdays ||
      (weekdayMask & (1 << (day.weekday - 1))) != 0;

  /// 只比较当前模式真正使用的规则，隐藏字段变化不应误报周期改变。
  bool sameRule(CheckinSchedule other) =>
      type == other.type &&
      switch (type) {
        CheckinScheduleType.daily => true,
        CheckinScheduleType.weekdays => weekdayMask == other.weekdayMask,
        CheckinScheduleType.weeklyCount => weeklyTarget == other.weeklyTarget,
      };
}
// #endregion

// #region 日期键与月历
/// 将输入的日历年月日转换为固定宽度键，不把本地日期转成另一时区的日期。
String dateKey(DateTime day) {
  if (day.year < 1 || day.year > 9999) {
    throw ArgumentError.value(day, 'day', '日期年份必须在 1 至 9999 之间');
  }
  final month = day.month.toString().padLeft(2, '0');
  final date = day.day.toString().padLeft(2, '0');
  return '${day.year.toString().padLeft(4, '0')}-$month-$date';
}

/// 严格解析 yyyy-MM-dd 并返回 UTC 日历日期，拒绝解析器自动滚动的非法日期。
DateTime parseDateKey(String key) {
  if (!RegExp(r'^[0-9]{4}-[0-9]{2}-[0-9]{2}$').hasMatch(key)) {
    throw FormatException('打卡日期必须为 yyyy-MM-dd', key);
  }
  final year = int.parse(key.substring(0, 4));
  final month = int.parse(key.substring(5, 7));
  final day = int.parse(key.substring(8, 10));
  final result = DateTime.utc(year, month, day);
  if (year < 1 ||
      month < 1 ||
      month > 12 ||
      day < 1 ||
      result.year != year ||
      result.month != month ||
      result.day != day) {
    throw FormatException('打卡日期不是有效的日历日期', key);
  }
  return result;
}

/// 生成周一起始的月历格子；只在月初前补空格，月尾由界面自行排版。
List<DateTime?> calendarCells(int year, int month) {
  _validateMonth(year, month);
  final first = DateTime.utc(year, month);
  final last = DateTime.utc(year, month + 1, 0);
  return List<DateTime?>.unmodifiable(<DateTime?>[
    for (var index = 1; index < first.weekday; index++) null,
    for (var day = 1; day <= last.day; day++) DateTime.utc(year, month, day),
  ]);
}

/// 保留输入日历年月日，剔除时分秒，避免转换 UTC 时把本地日期移到前一天。
DateTime _dateOnly(DateTime day) => DateTime.utc(day.year, day.month, day.day);

/// 用 UTC 构造器跨日；不使用本地 Duration 运算，统一统计与月历口径。
DateTime _shiftDay(DateTime day, int offset) =>
    DateTime.utc(day.year, day.month, day.day + offset);

/// 所有周从周一归属，跨月签到也聚合到同一个周一日期键。
DateTime _weekStart(DateTime day) => _shiftDay(day, 1 - day.weekday);

/// 防止月份自动滚动掩盖调用错误，年份与日期键保持同一范围。
void _validateMonth(int year, int month) {
  if (year < 1 || year > 9999 || month < 1 || month > 12) {
    throw ArgumentError('月份必须为 1 至 9999 年中的有效月份');
  }
}

/// 在运行时也检查周期，避免发布构建关闭断言后写入非法配置。
void _validateSchedule(CheckinSchedule schedule) {
  if (schedule.weekdayMask < 1 ||
      schedule.weekdayMask > 127 ||
      schedule.weeklyTarget < 1 ||
      schedule.weeklyTarget > 7) {
    throw ArgumentError('周期须至少选择一天，且周目标须为 1 至 7 次');
  }
}
// #endregion

// #region 通用统计准备
/// 一次解析有效历史；未来记录不参与任何统计，非法日期则明确暴露给调用方。
List<DateTime> _historyDays(Set<String> signedDates, DateTime today) =>
    signedDates.map(parseDateKey).where((day) => !day.isAfter(today)).toList()
      ..sort();

/// 起点取创建日与最早有效签到的较早者，允许补签把历史向创建前延伸。
DateTime _historyStart(
  List<DateTime> days,
  DateTime today,
  DateTime? createdAt,
) {
  final created = createdAt == null ? today : _dateOnly(createdAt);
  return days.isNotEmpty && days.first.isBefore(created) ? days.first : created;
}

/// 汇总自然周实际签到次数；同日唯一，额外签到与补签都按所属周计数。
Map<String, int> _weekCounts(List<DateTime> days) {
  final counts = <String, int>{};
  for (final day in days) {
    final key = dateKey(_weekStart(day));
    counts.update(key, (count) => count + 1, ifAbsent: () => 1);
  }
  return counts;
}

/// 进度封顶于目标，防止周次数的额外签到把完成率推到百分之百以上。
int _cap(int value, int target) => value > target ? target : value;
// #endregion

// #region 连续与累计统计
/// 项目的不可变汇总；每日和指定日期用「天」，周次数用「周」。
class CheckinStats {
  /// 新字段提供默认值，兼容旧版仅传连续与累计的构造调用。
  const CheckinStats({
    required this.currentStreak,
    required this.longestStreak,
    required this.total,
    this.weekCompleted = 0,
    this.weekTarget = 0,
    this.todayDue = true,
    this.todaySigned = false,
  });

  /// 当前连续应签日或达标周；当天/本周未结束且未完成时不提前判断。
  final int currentStreak;

  /// 历史最长连续应签日或达标周，按项目当前周期重算。
  final int longestStreak;

  /// 截至今天全部实际签到天数，包含补签与非应签日的额外签到。
  final int total;

  /// 周次数模式本周已完成次数，封顶于目标；其他模式为零。
  final int weekCompleted;

  /// 周次数模式完整周目标；其他模式为零，也用于辨识统计单位。
  final int weekTarget;

  /// 当前周期今天是否应签；周次数每日均可推进目标。
  final bool todayDue;

  /// 今天是否已有记录，不因今天非应签日而隐藏额外签到。
  final bool todaySigned;

  /// 是否采用连续达标周统计。
  bool get weeklyMode => weekTarget > 0;

  /// 界面连续数字后的单位由统计模式统一提供。
  String get streakUnit => weeklyMode ? '周' : '天';
}

/// 以传入的今天与当前规则计算连续和累计，默认每日，且不修改输入集合。
CheckinStats computeStats(
  Set<String> signedDates, {
  required DateTime today,
  CheckinSchedule schedule = const CheckinSchedule(),
  DateTime? createdAt,
}) {
  _validateSchedule(schedule);
  final end = _dateOnly(today);
  final days = _historyDays(signedDates, end);
  final keys = days.map(dateKey).toSet();
  final start = _historyStart(days, end, createdAt);
  var current = 0;
  var longest = 0;
  var weekCompleted = 0;

  if (schedule.isWeeklyCount) {
    // 首周即使创建于周中也使用完整目标；本周未达标不清零，周日同样待定。
    final counts = _weekCounts(days);
    final currentWeek = _weekStart(end);
    weekCompleted = _cap(
      counts[dateKey(currentWeek)] ?? 0,
      schedule.weeklyTarget,
    );
    for (
      var week = _weekStart(start);
      !week.isAfter(currentWeek);
      week = _shiftDay(week, 7)
    ) {
      final completed = (counts[dateKey(week)] ?? 0) >= schedule.weeklyTarget;
      if (completed) {
        current++;
        if (current > longest) longest = current;
      } else if (week.isBefore(currentWeek)) {
        current = 0;
      }
    }
  } else {
    // 只遍历应签日：非应签日既不打断连续，也不能用额外签到增加连续。
    for (var day = start; !day.isAfter(end); day = _shiftDay(day, 1)) {
      if (!schedule.isDue(day)) continue;
      if (keys.contains(dateKey(day))) {
        current++;
        if (current > longest) longest = current;
      } else if (day.isBefore(end)) {
        current = 0;
      }
    }
  }

  return CheckinStats(
    currentStreak: current,
    longestStreak: longest,
    total: days.length,
    weekCompleted: weekCompleted,
    weekTarget: schedule.isWeeklyCount ? schedule.weeklyTarget : 0,
    todayDue: schedule.isDue(end),
    todaySigned: keys.contains(dateKey(end)),
  );
}
// #endregion

// #region 月度统计
/// 月份的不可变统计；实际签到数量与周期达成数量分别展示，避免混淆额外签到。
class CheckinMonthStats {
  /// 月份只从日期集合计算，补签数需要界面从带标记的记录中单独汇总。
  const CheckinMonthStats({
    required this.signedCount,
    required this.completed,
    required this.target,
    required this.weeklyMode,
  });

  /// 所选自然月的实际签到天数；忽略未来日期，包含非应签日与补签。
  final int signedCount;

  /// 每日/指定日期的已签应签日数，或归属本月各周封顶后完成次数之和。
  final int completed;

  /// 截至今天的应签日数，或周一归属本月的适用周完整目标之和。
  final int target;

  /// 周次数月统计按周一所属月聚合，可能包含相邻自然月的签到。
  final bool weeklyMode;

  /// 无目标返回零，其他情况下封顶于一，适合直接驱动进度组件。
  double get completionRate =>
      target == 0 ? 0 : (completed / target).clamp(0, 1);
}

/// 计算所选月进度；周次数以周一所在月份归属整周，当前周仍显示完整目标。
CheckinMonthStats computeMonthStats(
  Set<String> signedDates, {
  required DateTime today,
  required int year,
  required int month,
  required CheckinSchedule schedule,
  required DateTime createdAt,
}) {
  _validateMonth(year, month);
  _validateSchedule(schedule);
  final end = _dateOnly(today);
  final first = DateTime.utc(year, month);
  final last = DateTime.utc(year, month + 1, 0);
  final days = _historyDays(signedDates, end);
  final start = _historyStart(days, end, createdAt);
  final signedCount = days
      .where((day) => day.year == year && day.month == month)
      .length;
  var completed = 0;
  var target = 0;

  // 未来自然月没有目标，也不让异常未来记录产生进度。
  if (!first.isAfter(end)) {
    if (schedule.isWeeklyCount) {
      final counts = _weekCounts(days);
      final firstHistoryWeek = _weekStart(start);
      final firstMonday = _shiftDay(first, (8 - first.weekday) % 7);
      for (
        var week = firstMonday;
        !week.isAfter(last) && !week.isAfter(end);
        week = _shiftDay(week, 7)
      ) {
        if (week.isBefore(firstHistoryWeek)) continue;
        target += schedule.weeklyTarget;
        completed += _cap(counts[dateKey(week)] ?? 0, schedule.weeklyTarget);
      }
    } else {
      final keys = days.map(dateKey).toSet();
      final from = start.isAfter(first) ? start : first;
      final until = last.isBefore(end) ? last : end;
      for (var day = from; !day.isAfter(until); day = _shiftDay(day, 1)) {
        if (!schedule.isDue(day)) continue;
        target++;
        if (keys.contains(dateKey(day))) completed++;
      }
    }
  }

  return CheckinMonthStats(
    signedCount: signedCount,
    completed: completed,
    target: target,
    weeklyMode: schedule.isWeeklyCount,
  );
}
// #endregion
