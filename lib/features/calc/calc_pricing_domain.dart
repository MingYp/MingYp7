// ─────────────────────────────────────────────────────────────
// 文件：lib/features/calc/calc_pricing_domain.dart
// 职责：毛利、毛利率、倒推售价、打折与满减的纯计算，不依赖界面。
// 对外入口：MarginResult、marginFromPrice、priceFromMargin、DiscountResult、discountPrice、FullReductionResult、fullReductionPrice。
// 取舍：毛利率按「售价」作分母（销售毛利率），这是商家常用口径；
//       倒推售价要求目标毛利率小于 100%，否则售价会趋于无穷，没有商业意义。
// ─────────────────────────────────────────────────────────────

// #region 毛利
/// 毛利结果：成本、售价、毛利额与毛利率（百分数）。
class MarginResult {
  /// 构造：四个数值由同一组输入算出，页面只负责展示。
  const MarginResult({
    required this.cost,
    required this.price,
    required this.grossProfit,
    required this.marginPercent,
  });

  /// 成本（元）。
  final double cost;

  /// 售价（元）。
  final double price;

  /// 毛利额 = 售价 − 成本（元）。
  final double grossProfit;

  /// 销售毛利率 = 毛利额 ÷ 售价 × 100。
  final double marginPercent;
}

/// 按成本与售价计算毛利额与毛利率；售价不大于 0 或输入非有限值时返回 null。
MarginResult? marginFromPrice({required double cost, required double price}) {
  // 售价必须为正，否则毛利率的分母为零或负数，结果没有意义。
  if (!cost.isFinite || !price.isFinite || price <= 0 || cost < 0) return null;
  final double grossProfit = price - cost;
  return MarginResult(
    cost: cost,
    price: price,
    grossProfit: grossProfit,
    marginPercent: grossProfit / price * 100,
  );
}

/// 按成本与目标毛利率倒推售价；目标毛利率须在 0～99.99% 之间。
MarginResult? priceFromMargin({
  required double cost,
  required double targetMarginPercent,
}) {
  // 毛利率必须小于 100%，否则分母为零或负数，售价无法确定。
  if (!cost.isFinite ||
      !targetMarginPercent.isFinite ||
      cost < 0 ||
      targetMarginPercent < 0 ||
      targetMarginPercent >= 100) {
    return null;
  }
  final double price = cost / (1 - targetMarginPercent / 100);
  // 极端输入可能让售价溢出，此时返回 null 由页面提示超范围。
  if (!price.isFinite) return null;
  return MarginResult(
    cost: cost,
    price: price,
    grossProfit: price - cost,
    marginPercent: targetMarginPercent,
  );
}
// #endregion

// #region 折扣与满减
/// 打折结果：原价、折后实付与节省金额。
class DiscountResult {
  /// 构造：三个数值由同一原价与折扣算出。
  const DiscountResult({
    required this.originalPrice,
    required this.finalPrice,
    required this.saved,
  });

  /// 原价（元）。
  final double originalPrice;

  /// 折后实付（元）。
  final double finalPrice;

  /// 节省金额 = 原价 − 折后实付（元）。
  final double saved;
}

/// 计算「打几折」后的价格；[discount] 为 0～10，例如 8.5 表示 85 折。
DiscountResult? discountPrice({
  required double originalPrice,
  required double discount,
}) {
  // 原价不能为负，折扣必须在 0～10 之间，否则不是有效的打折输入。
  if (!originalPrice.isFinite ||
      !discount.isFinite ||
      originalPrice < 0 ||
      discount < 0 ||
      discount > 10) {
    return null;
  }
  final double finalPrice = originalPrice * discount / 10;
  return DiscountResult(
    originalPrice: originalPrice,
    finalPrice: finalPrice,
    saved: originalPrice - finalPrice,
  );
}

/// 满减结果：是否达到门槛、实付金额与节省金额。
class FullReductionResult {
  /// 构造：是否满足门槛由 [applied] 标记，未满足时实付等于原价。
  const FullReductionResult({
    required this.applied,
    required this.finalPrice,
    required this.saved,
  });

  /// 是否达到满减门槛并已应用减免。
  final bool applied;

  /// 满减后实付（元），最低为 0。
  final double finalPrice;

  /// 实际节省（元）。
  final double saved;
}

/// 计算满减后的价格：原价达到门槛（门槛为 0 视为无门槛）才减，实付不低于 0。
FullReductionResult? fullReductionPrice({
  required double originalPrice,
  required double threshold,
  required double reduction,
}) {
  // 原价、门槛、减免都不能为负，负数不是有效的满减规则。
  if (!originalPrice.isFinite ||
      !threshold.isFinite ||
      !reduction.isFinite ||
      originalPrice < 0 ||
      threshold < 0 ||
      reduction < 0) {
    return null;
  }
  final bool applied = originalPrice >= threshold;
  // 未达到门槛时如实返回原价，不提前享受优惠。
  if (!applied) {
    return FullReductionResult(
      applied: false,
      finalPrice: originalPrice,
      saved: 0,
    );
  }
  // 减免金额可能大于原价，实付最低为 0，不让金额变成负数。
  final double finalPrice = originalPrice - reduction < 0
      ? 0
      : originalPrice - reduction;
  return FullReductionResult(
    applied: true,
    finalPrice: finalPrice,
    saved: originalPrice - finalPrice,
  );
}
// #endregion
