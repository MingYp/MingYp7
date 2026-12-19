// ─────────────────────────────────────────────────────────────
// 职责：记忆数值目标的纯值模型、同日累加、补记、自然周趋势与累计达标规则。
// 对外入口：NumericGoal、NumericRecord、NumericGoalSnapshot、computeGoalProgress、weeklyGoalTrend。
// 取舍：数值用千分之一单位整数精确累加，界面最多3位小数；补记计入所属日期，周从周一开始；
//       日模式按执行日达标、周模式按自然周累计；休息日可记录，连续统计排除日模式休息日。
// ─────────────────────────────────────────────────────────────

// #region 值模型
/// 一个数值目标定义；单位只是展示文本，不参与换算。
class NumericGoal {
  /// 字段均由持久化读取提供，构造不产生副作用。
  const NumericGoal({
    required this.id,
    required this.name,
    required this.unit,
    required this.target,
    required this.isArchived,
    this.targetHistory = const <String, int>{},
    this.plans = const <NumericGoalPlan>[],
  });

  /// 稳定身份，与打卡项目 ID 空间独立。
  final int id;

  /// 目标名称。
  final String name;

  /// 展示单位（毫升、分钟、题等）。
  final String unit;

  /// 每日目标以千分之一单位整数保存，避免小数累加出现二进制浮点误差。
  final int target;

  /// 归档后不再提示，历史记录保留。
  final bool isArchived;

  /// 生效日到目标值；由仓库提供不可变副本，纯函数不读系统时间。
  final Map<String, int> targetHistory;
  final List<NumericGoalPlan> plans;

  /// 生效版本按日期选择，未来计划不会提前改变本周或历史达标结果。
  NumericGoalPlan planAt(String date) {
    NumericGoalPlan? latest;
    // 不依赖输入集合顺序，历史迁移与SQL排序变化不会改变结果。
    for (final plan in plans) {
      // 只选择日期前已生效且更晚的计划版本，未来计划不提前覆盖。
      if (plan.effectiveDate.compareTo(date) <= 0 &&
          (latest == null ||
              plan.effectiveDate.compareTo(latest.effectiveDate) > 0))
        latest = plan;
    }
    return latest ??
        NumericGoalPlan(
          effectiveDate: '0001-01-01',
          target: _legacyTargetAt(date),
        );
  }

  /// 新目标启用前没有应完成任务；旧基线覆盖历史，补记仍按当时规则。
  bool startedAt(String date) =>
      plans.isEmpty ||
      plans.any((plan) => plan.effectiveDate.compareTo(date) <= 0);

  /// 查找所选日期最近一次生效值，补记始终按其归属日期的目标计算。
  int targetAt(String date) => planAt(date).target;

  /// 旧目标历史仅作为兼容回退，v11计划表已有版本时统一以计划为准。
  int _legacyTargetAt(String date) {
    String latest = '';
    int value = target;
    // 日期为固定 yyyy-MM-dd，字面顺序等于日历顺序，无需本地时区运算。
    for (final entry in targetHistory.entries) {
      // 只选已生效且比当前候选更晚的版本，不回写旧日期达标结果。
      if (entry.key.compareTo(date) <= 0 && entry.key.compareTo(latest) > 0) {
        latest = entry.key;
        value = entry.value;
      }
    }
    return value;
  }
}

/// 一次完整计划版本，量值/周期/执行日同时生效，避免历史混用不同版本。
class NumericGoalPlan {
  /// 调用方注入生效日，不读取当前时间；weekdayMask周一最低位。
  const NumericGoalPlan({
    required this.effectiveDate,
    required this.target,
    this.weekly = false,
    this.weekdayMask = 127,
  });
  final String effectiveDate;
  final int target, weekdayMask;
  final bool weekly;

  /// 执行日只决定提示和日模式达标，周模式休息日记录仍可进入周累计。
  bool due(String date) {
    final day = DateTime.parse('${date}T00:00:00Z');
    return weekdayMask & (1 << (day.weekday - 1)) != 0;
  }
}

/// 日期键直接取UTC日历部分，避免本地夏令时改变周边界。
String _goalKey(DateTime date) =>
    '${date.year.toString().padLeft(4, '0')}-${date.month.toString().padLeft(2, '0')}-${date.day.toString().padLeft(2, '0')}';

/// 修改统一从严格的下周一生效，即使今天是周一也不改当前周。
String nextNumericPlanMonday(DateTime now) =>
    _goalKey(DateTime.utc(now.year, now.month, now.day + 8 - now.weekday));

/// 某天所属自然周的周一，所有周累计及连续周共用。
String numericWeekStart(String date) {
  final day = DateTime.parse('${date}T00:00:00Z');
  return _goalKey(day.subtract(Duration(days: day.weekday - 1)));
}

/// 周模式整周累计，日模式仅当日；调用方明示该日期，不在纯函数读系统时钟。
({
  int total,
  int count,
  int makeup,
  int target,
  bool achieved,
  bool weekly,
  bool rest,
})
numericPeriodProgress(
  NumericGoal goal,
  String date,
  Iterable<NumericRecord> records,
) {
  final plan = goal.planAt(date), from = numericWeekStart(date);
  final end = _goalKey(
    DateTime.parse('${from}T00:00:00Z').add(const Duration(days: 7)),
  );
  final matched = records.where(
    (r) =>
        r.goalId == goal.id &&
        (plan.weekly
            ? r.date.compareTo(from) >= 0 && r.date.compareTo(end) < 0
            : r.date == date),
  );
  int total = 0, count = 0, makeup = 0;
  // 按正整数千分单位累加，休息日记录在周模式照常统计。
  for (final record in matched) {
    total += record.amount;
    count++;
    // 补记次数从真实标记累计，与量值一样计入所属周期。
    if (record.isMakeup) makeup++;
  }
  final rest = !plan.weekly && !plan.due(date);
  return (
    total: total,
    count: count,
    makeup: makeup,
    target: plan.target,
    achieved: goal.startedAt(date) && !rest && total >= plan.target,
    weekly: plan.weekly,
    rest: rest,
  );
}

/// 当前未完成周期暂不打断已完成序列；模式切换处停止，不混算连续天和连续周。
int numericGoalStreak(
  NumericGoal goal,
  String today,
  List<NumericRecord> records,
) {
  final relevant = records
      .where((r) => r.goalId == goal.id && r.date.compareTo(today) <= 0)
      .toList();
  // 没有事实记录时不扫描全历史，也不将休息日算作一次完成。
  if (relevant.isEmpty) return 0;
  relevant.sort((a, b) => a.date.compareTo(b.date));
  final weekly = goal.planAt(today).weekly;
  var cursor = DateTime.parse(
    '${weekly ? numericWeekStart(today) : today}T00:00:00Z',
  );
  final earliest = weekly
      ? numericWeekStart(relevant.first.date)
      : relevant.first.date;
  var count = 0, first = true;
  // 最早记录之前不可能达标，边界随真实资料规模而非迁移基线年份增长。
  while (_goalKey(cursor).compareTo(earliest) >= 0) {
    final key = _goalKey(cursor),
        probe = first
            ? today
            : weekly
            ? _goalKey(cursor.add(const Duration(days: 6)))
            : key;
    final plan = goal.planAt(probe);
    // 遇到模式切换或计划启用边界就停止，不能把连续天和周相加。
    if (plan.weekly != weekly || !goal.startedAt(probe)) break;
    // 日模式跳过休息日，不计完成也不打断序列。
    if (!weekly && !plan.due(key)) {
      first = false;
      cursor = cursor.subtract(const Duration(days: 1));
      continue;
    }
    final progress = numericPeriodProgress(goal, probe, relevant);
    // 实际达标才增加连续数；当前尚未完成周期暂不打断已有序列。
    if (progress.achieved) {
      count++;
    } else // 已经结束的历史周期未达标就结束连续计数，不能跨缺口拼接。
    if (!first) {
      break;
    }
    first = false;
    cursor = cursor.subtract(Duration(days: weekly ? 7 : 1));
  }
  return count;
}

/// 一条数值记录；同一目标同一天允许多条。
class NumericRecord {
  /// 字段均由持久化读取提供。
  const NumericRecord({
    required this.id,
    required this.goalId,
    required this.date,
    required this.amount,
    required this.isMakeup,
    required this.note,
  });

  /// 记录身份。
  final int id;

  /// 所属目标 ID。
  final int goalId;

  /// yyyy-MM-dd 记账日历日。
  final String date;

  /// 本条记录的增量，正数。
  final int amount;

  /// 是否为补记；补记仍计入所属日期。
  final bool isMakeup;

  /// 可选备注。
  final String note;
}

/// 单个目标在某天的进度快照。
class NumericGoalProgress {
  /// 由纯计算构造。
  const NumericGoalProgress({
    required this.goalId,
    required this.date,
    required this.total,
    required this.recordCount,
    required this.makeupCount,
    required this.achieved,
  });

  /// 目标身份。
  final int goalId;

  /// 归属日期 yyyy-MM-dd。
  final String date;

  /// 当日所有记录累加值。
  final int total;

  /// 当日记录条数。
  final int recordCount;

  /// 其中补记条数。
  final int makeupCount;

  /// 当日累计是否达到目标。
  final bool achieved;
}

/// 一周某天的数值汇总；用于趋势列表。
class NumericDayTrend {
  /// 由周趋势函数构造。
  const NumericDayTrend({
    required this.date,
    required this.total,
    required this.achieved,
  });

  /// 自然日 yyyy-MM-dd。
  final String date;

  /// 当日累计。
  final int total;

  /// 是否达标。
  final bool achieved;
}
// #endregion

// #region 纯计算
/// 计算某目标在指定日期的累计进度；未来记录由调用方过滤，不在这里读时钟。
NumericGoalProgress computeGoalProgress(
  NumericGoal goal,
  String date,
  Iterable<NumericRecord> records,
) {
  // 只累加该目标、该日期的记录；补记与当日记录一视同仁。
  final List<NumericRecord> matched = records
      .where(
        (NumericRecord record) =>
            record.goalId == goal.id && record.date == date,
      )
      .toList();
  int total = 0;
  int makeup = 0;
  // 逐条整数相加，不把多条记录合并成一次覆盖。
  for (final NumericRecord record in matched) {
    total += record.amount;
    // 补记次数单独展示，方便用户知道有多少来自补填。
    if (record.isMakeup) makeup++;
  }
  return NumericGoalProgress(
    goalId: goal.id,
    date: date,
    total: total,
    recordCount: matched.length,
    makeupCount: makeup,
    // 累计达标：同日多次记录相加即可，不要求单次达到目标。
    achieved:
        goal.startedAt(date) &&
        !goal.planAt(date).weekly &&
        goal.planAt(date).due(date) &&
        total >= goal.targetAt(date),
  );
}

/// 返回自然周（周一至周日）七天的趋势；目标日期所在周由 `date` 决定。
List<NumericDayTrend> weeklyGoalTrend(
  NumericGoal goal,
  DateTime date,
  Iterable<NumericRecord> records,
) {
  // 用 UTC 日历日做运算，避免本地夏令时改变天数。
  final DateTime day = DateTime.utc(date.year, date.month, date.day);
  final DateTime monday = day.subtract(Duration(days: day.weekday - 1));
  return List<NumericDayTrend>.generate(7, (int index) {
    final DateTime current = monday.add(Duration(days: index));
    final String key =
        '${current.year.toString().padLeft(4, '0')}-${current.month.toString().padLeft(2, '0')}-${current.day.toString().padLeft(2, '0')}';
    final NumericGoalProgress progress = computeGoalProgress(
      goal,
      key,
      records,
    );
    return NumericDayTrend(
      date: key,
      total: progress.total,
      achieved: progress.achieved,
    );
  }, growable: false);
}

/// 内部以千分之一单位保存，保留原来单次十亿单位的上限。
const int maxNumericAmount = 1000000000000;

/// 严格解析最多3位小数，正负号、科学计数或超长输入不悄悄截断为另一个数值。
int? parseNumericAmount(String source) {
  final text = source.trim();
  // 仅接受完整的非负普通十进制，正数校验由各表单和仓库共用边界完成。
  if (text.length > 32 || !RegExp(r'^[0-9]+(?:\.[0-9]{1,3})?$').hasMatch(text))
    return null;
  final parts = text.split('.');
  final value =
      BigInt.parse(parts.first) * BigInt.from(1000) +
      BigInt.parse(parts.length == 1 ? '0' : parts[1].padRight(3, '0'));
  // 转成int之前核对，防止异常输入在收窄时发生溢出。
  if (value > BigInt.from(maxNumericAmount)) return null;
  return value.toInt();
}

/// 精确把内部整数恢复为最多3位小数，整数旧记录仍显示原来的数字。
String formatNumericAmount(int amount) {
  final magnitude = BigInt.from(amount).abs();
  final whole = magnitude ~/ BigInt.from(1000);
  final fraction = (magnitude % BigInt.from(1000))
      .toString()
      .padLeft(3, '0')
      .replaceFirst(RegExp(r'0+$'), '');
  return '${amount < 0 ? '-' : ''}$whole${fraction.isEmpty ? '' : '.$fraction'}';
}
// #endregion
