// ─────────────────────────────────────────────────────────────
// 文件：lib/features/ledger/ledger_debt_domain.dart
// 职责：借入借出/报销登记的纯模型与汇总：方向、对方、金额、日期、结清状态及应收/应付合计。
// 对外入口：DebtDirection、DebtRecord、DebtSummary、summarizeDebts。
// 取舍：只做登记与汇总，不写入流水/账户/预算，也不自动计算利息或其他费用；
//       借出与报销未结清计入「别人欠我/待报销」，借入未结清计入「我欠别人」；已结清不计入合计。
// ─────────────────────────────────────────────────────────────

// #region 模型
/// 借入借出/报销方向：借出、借入、报销。
enum DebtDirection {
  /// 我借给别人的钱，对方欠我。
  lend,

  /// 我向别人借的钱，我欠对方。
  borrow,

  /// 我垫付待报销的钱，单位/他人欠我。
  reimburse,
}

/// 方向的中文标签、汇总归类与解析。
extension DebtDirectionLabel on DebtDirection {
  /// 界面显示的中文名称。
  String get label => switch (this) {
    DebtDirection.lend => '借出（对方欠我）', // 借出显示为应收
    DebtDirection.borrow => '借入（我欠对方）', // 借入显示为应付
    DebtDirection.reimburse => '报销（待报销）', // 报销显示为待报销
  };

  /// 简要标签（卡片标题用）。
  String get shortLabel => switch (this) {
    DebtDirection.lend => '借出', // 借出卡片短标签
    DebtDirection.borrow => '借入', // 借入卡片短标签
    DebtDirection.reimburse => '报销', // 报销卡片短标签
  };
}

/// 一条借入借出/报销登记。
class DebtRecord {
  /// 构造：id 为空表示尚未落库；date 为本地 yyyy-MM-dd；done 为是否已结清/已报销。
  const DebtRecord({
    this.id,
    required this.direction,
    required this.counterparty,
    required this.amountCents,
    required this.date,
    this.done = false,
    this.note = '',
    this.createdAt = 0,
    this.updatedAt = 0,
  });

  /// 数据库主键；为空表示尚未保存。
  final int? id;

  /// 方向（借出/借入/报销）。
  final DebtDirection direction;

  /// 对方名称或报销事项，例如「张三」「差旅报销」。
  final String counterparty;

  /// 金额（分，正整数）。
  final int amountCents;

  /// 发生日期 yyyy-MM-dd。
  final String date;

  /// 是否已结清（借出/借入）或已到账（报销）。
  final bool done;

  /// 备注，最长 200 字。
  final String note;

  /// 创建时间毫秒时间戳。
  final int createdAt;

  /// 最近更新时间毫秒时间戳。
  final int updatedAt;
}

/// 借入借出/报销汇总：未结清的应收、应付与计数。
class DebtSummary {
  /// 构造：所有合计均由同一批登记记录算出。
  const DebtSummary({
    required this.receivableCents,
    required this.payableCents,
    required this.openCount,
    required this.doneCount,
  });

  /// 未结清且属于别人欠我/待报销的合计（分）：借出 + 报销。
  final int receivableCents;

  /// 未结清且属于我欠别人的合计（分）：借入。
  final int payableCents;

  /// 未结清条数。
  final int openCount;

  /// 已结清条数。
  final int doneCount;
}
// #endregion

// #region 汇总
/// 按方向与结清状态汇总借入借出/报销记录；已结清项不计入应收应付合计。
DebtSummary summarizeDebts(Iterable<DebtRecord> records) {
  int receivable = 0;
  int payable = 0;
  int openCount = 0;
  int doneCount = 0;
  // 逐条按方向归类未结清金额，并统计结清数量。
  for (final DebtRecord record in records) {
    if (record.done) { // 已结清项只计数不计入应收应付
      doneCount++;
      continue;
    }
    openCount++;
    // 借入是应付；借出与报销是应收（待报销）。
    if (record.direction == DebtDirection.borrow) {
      payable += record.amountCents;
    } else { // 未结清借出或报销计入应收
      receivable += record.amountCents;
    }
  }
  return DebtSummary(
    receivableCents: receivable,
    payableCents: payable,
    openCount: openCount,
    doneCount: doneCount,
  );
}
// #endregion
