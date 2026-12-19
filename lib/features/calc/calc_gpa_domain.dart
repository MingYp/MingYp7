// ─────────────────────────────────────────────────────────────
// 文件：lib/features/calc/calc_gpa_domain.dart
// 职责：绩点与加权平均分的纯计算，支持常用 4.0 分段制与 5.0 制。
// 对外入口：GpaScale、GpaCourse、GpaResult、gpaGradePoint、calculateGpa。
// 取舍：不同学校换算规则差异很大，这里固定两套常见口径并在界面写清；
//       学分按正数权重参与加权，0 学分课程无法影响加权结果，由界面要求至少 0.01。
// ─────────────────────────────────────────────────────────────

// #region 规则与模型
/// 绩点换算制度：两种常见口径，用户自行选择。
enum GpaScale {
  /// 4.0 制：按分数段映射，90 分及以上 4.0，不及格 0。
  four,

  /// 5.0 制：分数 ÷ 10 − 5，60 分对应 1.0，100 分对应 5.0，不及格 0。
  five,
}

// 两种制度的标签集中成表，避免在 switch 分支里散落界面文字。
const Map<GpaScale, String> _gpaScaleLabels = <GpaScale, String>{
  GpaScale.four: '4.0 制（分段）',
  GpaScale.five: '5.0 制（分数÷10−5）',
};

/// 绩点制度的中文说明，页面选择器与提示直接使用。
extension GpaScaleLabel on GpaScale {
  /// 返回带口径的标签，避免用户只看到「4.0」却不知道具体分段。
  String get label => _gpaScaleLabels[this] ?? '';
}

/// 一门课程：名称、百分制成绩与学分。
class GpaCourse {
  /// 构造：成绩按 0～100 传入，学分必须为正，合法性由界面与调用方先行保证。
  const GpaCourse({
    required this.name,
    required this.score,
    required this.credits,
  });

  /// 课程名称，仅用于展示，不参与计算。
  final String name;

  /// 百分制成绩。
  final double score;

  /// 学分权重。
  final double credits;
}

/// 绩点计算结果：加权绩点、加权平均分与学分合计。
class GpaResult {
  /// 构造：所有数值由同一批课程一次算出，避免页面重复计算口径不一致。
  const GpaResult({
    required this.gpa,
    required this.weightedAverage,
    required this.totalCredits,
    required this.totalGradePoints,
  });

  /// 加权平均绩点 = Σ(单科绩点 × 学分) ÷ 总学分。
  final double gpa;

  /// 加权平均分 = Σ(成绩 × 学分) ÷ 总学分。
  final double weightedAverage;

  /// 参与计算的总学分。
  final double totalCredits;

  /// 总学分绩点 = Σ(单科绩点 × 学分)。
  final double totalGradePoints;
}
// #endregion

// #region 计算
/// 把百分制成绩按指定制度换算为单科绩点；低于 60 分一律为 0。
double gpaGradePoint(double score, GpaScale scale) {
  // 不及格没有绩点，两种制度口径一致。
  if (score < 60) return 0;
  // 5.0 制：线性映射，60 分 1.0、100 分 5.0。
  if (scale == GpaScale.five) return score / 10 - 5;
  // 4.0 制：按常用分段映射，区间端点归入较高档。
  if (score >= 90) return 4.0;
  // 85～89 分对应 3.7，是 4.0 制下的第二档。
  if (score >= 85) return 3.7;
  // 82～84 分对应 3.3，低于 85 分段。
  if (score >= 82) return 3.3;
  // 78～81 分对应 3.0，属于良好档。
  if (score >= 78) return 3.0;
  // 75～77 分对应 2.7，处于中上档。
  if (score >= 75) return 2.7;
  // 72～74 分对应 2.3，低于 75 分段。
  if (score >= 72) return 2.3;
  // 68～71 分对应 2.0，属于及格以上中等档。
  if (score >= 68) return 2.0;
  // 64～67 分对应 1.5，接近及格线。
  if (score >= 64) return 1.5;
  // 60～63 分对应 1.0，是及格最低档。
  if (score >= 60) return 1.0;
  return 0;
}

/// 按所选制度计算加权绩点与加权平均分；没有正学分课程时返回 null。
GpaResult? calculateGpa(Iterable<GpaCourse> courses, GpaScale scale) {
  double totalCredits = 0;
  double totalGradePoints = 0;
  double weightedScore = 0;
  // 逐门课累加学分、学分绩点与成绩加权，非正学分或非法成绩直接跳过。
  for (final GpaCourse course in courses) {
    // 学分非正或非有限时无法参与加权，跳过该门课。
    if (!course.credits.isFinite || course.credits <= 0) continue;
    // 成绩越界或非有限时不猜测修正，直接跳过该门课。
    if (!course.score.isFinite || course.score < 0 || course.score > 100) continue;
    totalCredits += course.credits;
    totalGradePoints += gpaGradePoint(course.score, scale) * course.credits;
    weightedScore += course.score * course.credits;
  }
  // 没有任何有效课程时无法除以总学分，返回 null 让页面提示先添加课程。
  if (totalCredits <= 0) return null;
  return GpaResult(
    gpa: totalGradePoints / totalCredits,
    weightedAverage: weightedScore / totalCredits,
    totalCredits: totalCredits,
    totalGradePoints: totalGradePoints,
  );
}
// #endregion
