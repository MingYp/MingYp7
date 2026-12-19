// ─────────────────────────────────────────────────────────────
// 文件：lib/features/calc/calc_interest_domain.dart
// 职责：存款单利与复利的纯计算，不依赖界面、存储或系统时钟。
// 对外入口：InterestResult、simpleInterest、compoundInterest。
// 取舍：年利率一律以百分数传入，在函数内转成小数；结果保留未四舍五入的 double，
//       显示层再决定保留几位小数，避免中间舍入误差累积。
// ─────────────────────────────────────────────────────────────

import 'dart:math' as math;

// #region 结果模型
/// 一次利息计算的结果：本金、利息、本息合计与实际年化。
class InterestResult {
  /// 构造：四个数值都由同一组输入推导，调用方不需要再自行相乘。
  const InterestResult({
    required this.principal,
    required this.interest,
    required this.total,
    required this.effectiveAnnualRate,
  });

  /// 投入的本金（元）。
  final double principal;

  /// 到期所得利息（元）。
  final double interest;

  /// 到期本息合计（元）。
  final double total;

  /// 实际年化收益率（百分数）；单利时等于名义年利率。
  final double effectiveAnnualRate;
}
// #endregion

// #region 计算
/// 单利计算：利息 = 本金 × 年利率 × 年数，常见于普通定期存款。
InterestResult simpleInterest({
  required double principal,
  required double annualRatePercent,
  required double years,
}) {
  final double rate = annualRatePercent / 100;
  final double interest = principal * rate * years;
  return InterestResult(
    principal: principal,
    interest: interest,
    total: principal + interest,
    effectiveAnnualRate: annualRatePercent,
  );
}

/// 复利计算：本金 × (1 + 年利率 / 每年复利次数)^(每年复利次数 × 年数)。
///
/// [periodsPerYear] 必须为正整数；为 1 时就是按年复利。
InterestResult compoundInterest({
  required double principal,
  required double annualRatePercent,
  required double years,
  required int periodsPerYear,
}) {
  final double rate = annualRatePercent / 100;
  final double ratePerPeriod = rate / periodsPerYear;
  final double growth = math
      .pow(1 + ratePerPeriod, periodsPerYear * years)
      .toDouble();
  final double total = principal * growth;
  // 实际年化把一年内的复利效应也算进去，便于与单利或其他产品比较。
  final double effective = (math.pow(1 + ratePerPeriod, periodsPerYear) - 1) * 100;
  return InterestResult(
    principal: principal,
    interest: total - principal,
    total: total,
    effectiveAnnualRate: effective,
  );
}
// #endregion
