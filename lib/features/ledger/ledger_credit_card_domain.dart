// ─────────────────────────────────────────────────────────────
// 文件：lib/features/ledger/ledger_credit_card_domain.dart
// 职责：信用卡纯模型与口径：账单日、还款日、免息期天数（按自然月计算）与本期应还汇总。
// 对外入口：CreditCard、CreditCardSummary、interestFreeDays、summarizeCreditCards。
// 取舍：全部为无副作用纯函数，输入由调用方提供，不读时钟/数据库；
//       免息期按「账单日到次月还款日」的自然日差估算（不跨月末自动调整还款日大于当月天数的情况由界面提示），
//       本期应还由用户手动维护，不自动从流水扣款或推算账单。
// ─────────────────────────────────────────────────────────────

// #region 模型
/// 一张信用卡的登记信息：账单日、还款日、额度与本期应还。
class CreditCard {
  /// 构造：id 为空表示尚未落库；日期日为 1..31，短月由界面提示不自动改。
  const CreditCard({
    this.id,
    required this.name,
    this.bank = '',
    this.lastFour = '',
    this.limitCents = 0,
    this.currentDueCents = 0,
    required this.billingDay,
    required this.repaymentDay,
    this.note = '',
    this.createdAt = 0,
    this.updatedAt = 0,
  });

  /// 数据库主键；为空表示尚未保存。
  final int? id;

  /// 用户命名（如「招行信用卡」）。
  final String name;

  /// 发卡行（可为空）。
  final String bank;

  /// 卡号后四位（可选，仅展示）。
  final String lastFour;

  /// 信用额度（分，0 表示未填）。
  final int limitCents;

  /// 本期应还（分，用户手动填写）。
  final int currentDueCents;

  /// 每月账单日 1..31。
  final int billingDay;

  /// 每月还款日 1..31。
  final int repaymentDay;

  /// 备注。
  final String note;

  /// 创建时间毫秒时间戳。
  final int createdAt;

  /// 最近更新时间毫秒时间戳。
  final int updatedAt;

  /// 额度使用率 0..1；额度为 0 时返回 0。
  double get usageRatio =>
      limitCents <= 0 ? 0 : (currentDueCents / limitCents).clamp(0.0, 1.0);
}

/// 信用卡整体汇总：本期应还合计、总额度与张数。
class CreditCardSummary {
  /// 构造：合计由同一批卡片算出。
  const CreditCardSummary({
    required this.totalDueCents,
    required this.totalLimitCents,
    required this.cardCount,
    required this.hasDue,
  });

  /// 本期应还合计（分）。
  final int totalDueCents;

  /// 总额度合计（分）。
  final int totalLimitCents;

  /// 卡片张数。
  final int cardCount;

  /// 是否有未还清的本期应还（>0）。
  final bool hasDue;
}
// #endregion

// #region 纯规则
/// 估算免息期天数：从 [billingDay] 所在月到次月 [repaymentDay] 的自然日差。
///
/// 只用于展示「约多少天」；当月天数不足 31 时按实际月末计算，界面需注明以银行账单为准。
int interestFreeDays(int billingDay, int repaymentDay, DateTime billingMonth) {
  // 日必须落在 1..31，非法输入返回 0 让界面显示「未设置」。
  if (billingDay < 1 || billingDay > 31 || repaymentDay < 1 || repaymentDay > 31) {
    return 0;
  }
  final int year = billingMonth.year;
  final int month = billingMonth.month;
  final int daysInMonth = DateTime(year, month + 1, 0).day;
  final DateTime bill = DateTime(year, month, billingDay.clamp(1, daysInMonth));
  final DateTime due = DateTime(year, month + 1, repaymentDay.clamp(1, 31));
  final int days = due.difference(bill).inDays;
  // 还款日早于账单日（跨月倒置）时按次月账单日的自然差，不会出现负数免息期。
  return days < 0 ? 0 : days;
}

/// 汇总全部信用卡的本期应还与额度。
CreditCardSummary summarizeCreditCards(Iterable<CreditCard> cards) {
  int due = 0;
  int limit = 0;
  int count = 0;
  // 逐卡累加，不跳过任何登记卡片（包括应还为 0 的卡）。
  for (final CreditCard card in cards) {
    due += card.currentDueCents;
    limit += card.limitCents;
    count++;
  }
  return CreditCardSummary(
    totalDueCents: due,
    totalLimitCents: limit,
    cardCount: count,
    hasDue: due > 0,
  );
}
// #endregion
