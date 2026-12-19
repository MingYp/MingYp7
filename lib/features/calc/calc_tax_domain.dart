// ─────────────────────────────────────────────────────────────
// 文件：lib/features/calc/calc_tax_domain.dart
// 职责：通用税率换算（税额、含税价与不含税价互算）、月度工资个税与年终奖单独计税；纯函数。
// 对外入口：TaxPair、TaxBracket、monthlyBrackets、monthlyThreshold、
//           taxFromAmount、taxFromGross、monthlyIncomeTax、annualBonusTax。
// 取舍：个税采用现行月度税率表（7 级超额累进 + 固定速算扣除数），只做快速估算；
//       不处理年度汇算、累计预扣和专项附加扣除明细项，页面须标注「估算值」。
// ─────────────────────────────────────────────────────────────

// #region 通用税额
/// 税率换算结果：不含税金额与税额，含税金额由两者相加得到。
class TaxPair {
  const TaxPair({required this.netAmount, required this.taxAmount});

  /// 不含税金额。
  final double netAmount;

  /// 税额。
  final double taxAmount;

  /// 含税金额。
  double get grossAmount => netAmount + taxAmount;
}

/// 已知不含税金额和税率，求税额。
TaxPair taxFromAmount(double netAmount, double ratePercent) {
  _validateRate(ratePercent);
  return TaxPair(
    netAmount: netAmount,
    taxAmount: netAmount * ratePercent / 100,
  );
}

/// 已知含税金额和税率，反算不含税金额与税额。
TaxPair taxFromGross(double grossAmount, double ratePercent) {
  _validateRate(ratePercent);
  final double netAmount = grossAmount / (1 + ratePercent / 100);
  return TaxPair(netAmount: netAmount, taxAmount: grossAmount - netAmount);
}

// 税率不能小于等于 -100%，否则含税价反算会除零或得到负数。
void _validateRate(double ratePercent) {
  if (ratePercent <= -100) throw ArgumentError('税率不合法：$ratePercent');
}
// #endregion

// #region 个税税率表
/// 月度起征点（元）。
const double monthlyThreshold = 5000;

/// 一级税率：上限（元，含）、税率（百分数）、速算扣除数（元）。
class TaxBracket {
  const TaxBracket({
    required this.upperBound,
    required this.ratePercent,
    required this.quickDeduction,
  });

  /// 本级应纳税所得额上限；最高一级为无穷大。
  final double upperBound;

  /// 本级税率百分数。
  final double ratePercent;

  /// 本级速算扣除数，用于简化超额累进计算。
  final double quickDeduction;
}

/// 现行月度税率表（综合所得），按上限升序排列，最后一级覆盖以上全部金额。
const List<TaxBracket> monthlyBrackets = <TaxBracket>[
  TaxBracket(upperBound: 3000, ratePercent: 3, quickDeduction: 0),
  TaxBracket(upperBound: 12000, ratePercent: 10, quickDeduction: 210),
  TaxBracket(upperBound: 25000, ratePercent: 20, quickDeduction: 1410),
  TaxBracket(upperBound: 35000, ratePercent: 25, quickDeduction: 2660),
  TaxBracket(upperBound: 55000, ratePercent: 30, quickDeduction: 4410),
  TaxBracket(upperBound: 80000, ratePercent: 35, quickDeduction: 7160),
  TaxBracket(upperBound: double.infinity, ratePercent: 45, quickDeduction: 15160),
];

/// 按应纳税所得额找到所属税率级；负数按最低一级处理。
TaxBracket bracketFor(double taxable) {
  final double value = taxable < 0 ? 0 : taxable;
  for (final TaxBracket bracket in monthlyBrackets) {
    if (value <= bracket.upperBound) return bracket;
  }
  return monthlyBrackets.last;
}
// #endregion

// #region 工资个税与年终奖
/// 月度个税计算结果。
class IncomeTaxResult {
  const IncomeTaxResult({
    required this.taxable,
    required this.bracket,
    required this.tax,
    required this.afterTax,
  });

  /// 应纳税所得额（收入减起征点、社保公积金与专项附加扣除后的余额）。
  final double taxable;

  /// 命中的税率级。
  final TaxBracket bracket;

  /// 应缴个税，永不为负。
  final double tax;

  /// 到手金额：收入减去社保公积金与个税（不含专项附加扣除，因为那是扣除额而非支出）。
  final double afterTax;
}

/// 月度工资个税估算。
/// [income] 税前月收入，[insurance] 社保公积金个人部分，[specialAdditional] 专项附加扣除合计。
IncomeTaxResult monthlyIncomeTax({
  required double income,
  required double insurance,
  required double specialAdditional,
}) {
  final double taxable = income - monthlyThreshold - insurance - specialAdditional;
  if (taxable <= 0) {
    return IncomeTaxResult(
      taxable: 0,
      bracket: monthlyBrackets.first,
      tax: 0,
      afterTax: income - insurance,
    );
  }
  final TaxBracket bracket = bracketFor(taxable);
  // 超额累进：应纳税所得额 × 税率 − 速算扣除数。
  final double tax = taxable * bracket.ratePercent / 100 - bracket.quickDeduction;
  final double safeTax = tax < 0 ? 0 : tax;
  return IncomeTaxResult(
    taxable: taxable,
    bracket: bracket,
    tax: safeTax,
    afterTax: income - insurance - safeTax,
  );
}

/// 年终奖单独计税结果。
class BonusTaxResult {
  const BonusTaxResult({
    required this.bonus,
    required this.monthlyized,
    required this.bracket,
    required this.tax,
    required this.afterTax,
  });

  /// 年终奖总额。
  final double bonus;

  /// 按 12 个月均摊后的金额，用于确定税率级。
  final double monthlyized;

  /// 命中的税率级。
  final TaxBracket bracket;

  /// 应缴个税。
  final double tax;

  /// 税后金额。
  final double afterTax;
}

/// 年终奖单独计税：先按奖金 ÷ 12 找税率级，再用「奖金 × 税率 − 速算扣除数」。
BonusTaxResult annualBonusTax(double bonus) {
  final double safeBonus = bonus < 0 ? 0 : bonus;
  final double monthlyized = safeBonus / 12;
  final TaxBracket bracket = bracketFor(monthlyized);
  final double tax = safeBonus * bracket.ratePercent / 100 - bracket.quickDeduction;
  final double safeTax = tax < 0 ? 0 : tax;
  return BonusTaxResult(
    bonus: safeBonus,
    monthlyized: monthlyized,
    bracket: bracket,
    tax: safeTax,
    afterTax: safeBonus - safeTax,
  );
}
// #endregion
