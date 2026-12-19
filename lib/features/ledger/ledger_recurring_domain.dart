// ─────────────────────────────────────────────────────────────
// 职责：固定收支规则与按月待确认事项的纯值模型、日期生成与状态规则。
// 对外入口：RecurringRule、RecurringPending、recurringDateForMonth、recurringPendingTitle。
// 取舍：规则不存当前月份，也不产生任何流水；待确认项与账目身份分离，
//       只有用户显式确认才入账。日期按当月实际天数生成，31 日在短月落到最后一天。
// ─────────────────────────────────────────────────────────────

// #region 规则与待确认值
/// 按月重复的收支定义；不保存日期，也不自动进入流水或报表。
class RecurringRule {
  /// 全部字段由持久化读取提供，构造时不读时钟或数据库。
  const RecurringRule({
    required this.id,
    required this.title,
    required this.type,
    required this.amountCents,
    required this.categoryId,
    required this.accountId,
    required this.note,
    required this.dayOfMonth,
    required this.isArchived,
  });

  /// 规则稳定身份，不等同于流水或模板身份。
  final int id;

  /// 用户命名的规则名称；显示时可编辑，不影响已确认账目。
  final String title;

  /// 0=支出、1=收入；固定规则不生成转账。
  final int type;

  /// 默认金额（分），正数；用户在确认前可以修改。
  final int amountCents;

  /// 默认分类稳定 ID，确认时必须在事务内复核仍可新选。
  final int categoryId;

  /// 默认账户 ID，null 表示未分配，确认时可修改。
  final int? accountId;

  /// 默认备注，仅预填待确认项。
  final String note;

  /// 每月计划日期 1～31；当月不足时落到最后一天。
  final int dayOfMonth;

  /// 归档后不再生成新的待确认项；已生成项不受影响。
  final bool isArchived;
}

/// 某月的一条待确认事项；状态为 0 待确认、1 已确认、2 已跳过。
class RecurringPending {
  /// 全部字段来自持久化快照，构造本身无副作用。
  const RecurringPending({
    required this.id,
    required this.ruleId,
    required this.month,
    required this.date,
    required this.type,
    required this.amountCents,
    required this.categoryId,
    required this.accountId,
    required this.note,
    required this.status,
    required this.entryId,
  });

  /// 待确认事项身份，确认后保留用于避免重复入账。
  final int id;

  /// 来源规则身份；规则删除不影响已生成的待确认项。
  final int ruleId;

  /// 所属月份 yyyy-MM，与规则一起构成唯一生成约束。
  final String month;

  /// 计划记账日 yyyy-MM-dd，用户可在确认前修改。
  final String date;

  /// 当前待确认的收支类型。
  final int type;

  /// 当前待确认金额（分），可由用户修改后确认。
  final int amountCents;

  /// 当前分类 ID，失效时确认会明确失败而不是静默替换。
  final int categoryId;

  /// 当前账户 ID，null 是明确的未分配。
  final int? accountId;

  /// 当前备注。
  final String note;

  /// 0 待确认、1 已确认并生成账目、2 用户主动跳过。
  final int status;

  /// 确认后生成的流水 ID；未确认/跳过为 null。
  final int? entryId;

  /// 是否仍可编辑和确认；已处理项只读，不提供二次入账入口。
  bool get isPending => status == 0;
}
// #endregion

// #region 纯日期与展示规则
/// 计算规则在某个月的实际计划日期；`month` 必须是 yyyy-MM。
///
/// 不足 31 天的月份取最后一天，保证每月只生成一次；闰年和平年按真实天数处理。
DateTime recurringDateForMonth(String month, int dayOfMonth) {
  // 月份格式由仓库生成，这里仍复核，避免坏值生成跨月日期。
  final RegExp valid = RegExp(r'^\d{4}-(0[1-9]|1[0-2])$');
  if (!valid.hasMatch(month)) throw FormatException('月份格式无效');
  if (dayOfMonth < 1 || dayOfMonth > 31) {
    throw ArgumentError('固定收支日期需在 1～31 之间');
  }
  final int year = int.parse(month.substring(0, 4));
  final int mon = int.parse(month.substring(5, 7));
  // 用下个月的第 0 天取当月最后一天，不需要查表或读取系统日历。
  final int lastDay = DateTime(year, mon + 1, 0).day;
  final int day = dayOfMonth > lastDay ? lastDay : dayOfMonth;
  return DateTime(year, mon, day);
}

/// 待确认清单标题：使用规则名，确认前可整体修改备注与日期。
String recurringPendingTitle(RecurringRule rule) => rule.title.trim().isEmpty
    ? (rule.type == 1 ? '固定收入' : '固定支出')
    : rule.title.trim();

/// 汇总未归档固定规则的每月金额合计（分），按 [type] 只算支出(0)或收入(1)。
int recurringMonthlyTotal(Iterable<RecurringRule> rules, {required int type}) {
  int total = 0;
  // 逐条累加未归档且类型匹配的规则金额；归档规则不再固定发生。
  for (final RecurringRule rule in rules) {
    // 归档规则不参与每月固定合计。
    if (rule.isArchived) continue;
    // 只累计请求的收支类型，不把收入混进固定支出。
    if (rule.type == type) total += rule.amountCents;
  }
  return total;
}
// #endregion
