// ─────────────────────────────────────────────────────────────
// 文件：lib/features/calc/calc_bmi_domain.dart
// 职责：BMI（身体质量指数）纯计算与成人分级，不依赖界面与存储。
// 对外入口：BmiResult、calculateBmi。
// 取舍：分级采用中国成人标准（18.5 / 24 / 28 三个界值），
//       并在结果里给出该身高对应的健康体重范围，方便直接对照。
// ─────────────────────────────────────────────────────────────

// #region 结果模型
/// BMI 计算结果：指数、分级以及该身高下的健康体重区间。
class BmiResult {
  /// 构造：所有数值由同一身高体重算出，避免页面再次使用不同公式。
  const BmiResult({
    required this.bmi,
    required this.category,
    required this.healthyMinKg,
    required this.healthyMaxKg,
  });

  /// 身体质量指数 = 体重(kg) ÷ 身高(m)²。
  final double bmi;

  /// 分级名称：偏瘦、正常、超重、肥胖。
  final String category;

  /// 正常范围（BMI 18.5～23.9）对应的最低体重（kg）。
  final double healthyMinKg;

  /// 正常范围对应的最高体重（kg）。
  final double healthyMaxKg;
}
// #endregion

// #region 计算
/// 按身高（厘米）与体重（千克）计算 BMI；非正数或非有限值返回 null。
BmiResult? calculateBmi({required double heightCm, required double weightKg}) {
  // 身高体重必须为正且有限，否则除法会得到负数、无穷或 NaN，没有健康含义。
  if (!heightCm.isFinite ||
      !weightKg.isFinite ||
      heightCm <= 0 ||
      weightKg <= 0) {
    return null;
  }
  final double meters = heightCm / 100;
  final double bmi = weightKg / (meters * meters);
  // 极端输入仍可能让平方溢出，此时不返回一个不可显示的结果。
  if (!bmi.isFinite) return null;
  // 采用中国成人标准：<18.5 偏瘦，18.5～23.9 正常，24～27.9 超重，≥28 肥胖。
  final String category;
  // 低于 18.5 归入偏瘦，是最轻的一档。
  if (bmi < 18.5) {
    category = '偏瘦';
  // 18.5 及以上且不足 24 属于正常范围。
  } else if (bmi < 24) {
    category = '正常';
  // 24 及以上且不足 28 属于超重，需要提醒用户关注。
  } else if (bmi < 28) {
    category = '超重';
  // 其余（28 及以上）归入肥胖档，这是中国标准的最高风险档。
  } else {
    category = '肥胖';
  }
  return BmiResult(
    bmi: bmi,
    category: category,
    healthyMinKg: 18.5 * meters * meters,
    healthyMaxKg: 23.9 * meters * meters,
  );
}
// #endregion
