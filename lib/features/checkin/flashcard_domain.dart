// ─────────────────────────────────────────────────────────────
// 文件：lib/features/checkin/flashcard_domain.dart
// 职责：记忆卡片模型与自测后的复习安排纯规则，不依赖界面、数据库或系统时钟。
// 对外入口：Flashcard、FlashcardReview、flashcardIntervals、reviewFlashcard。
// 取舍：采用简单的间隔表：记住后依次延长到 1/2/4/7/15/30 天，没记住重置为明天再来；
//       不引入复杂记忆算法，规则透明可预期，日期一律由调用方传入。
// ─────────────────────────────────────────────────────────────

import 'checkin_domain.dart';

// #region 间隔与模型
/// 连续记住后的复习间隔（天）：次数越多间隔越长，最长 30 天。
const List<int> flashcardIntervals = <int>[1, 2, 4, 7, 15, 30];

/// 一张记忆卡片：正面问题、背面答案、连续记住次数与下次到期日。
class Flashcard {
  /// 构造：新卡片 stage 为 0、dueDate 为今天，复习后由仓库写回新值。
  const Flashcard({
    this.id,
    required this.front,
    required this.back,
    required this.stage,
    required this.dueDate,
    required this.reviewCount,
  });

  /// 数据库主键；为空表示尚未保存。
  final int? id;

  /// 正面：问题或提示词。
  final String front;

  /// 背面：答案或解释。
  final String back;

  /// 连续记住的次数，用来在间隔表里选择下一次间隔。
  final int stage;

  /// 下次到期复习的公历日期 yyyy-MM-dd。
  final String dueDate;

  /// 累计自测次数，仅用于展示。
  final int reviewCount;

  /// 判断今天是否到期：yyyy-MM-dd 字符串按字典序比较等价于日期先后。
  bool isDue(DateTime today) => dueDate.compareTo(dateKey(today)) <= 0;
}

/// 一次自测后的复习安排：新的连续次数、间隔天数与下次到期日。
class FlashcardReview {
  /// 构造：三个字段由 [reviewFlashcard] 一次算出，仓库按它写回数据库。
  const FlashcardReview({
    required this.stage,
    required this.intervalDays,
    required this.nextDueDate,
  });

  /// 新的连续记住次数；没记住时重置为 0。
  final int stage;

  /// 本次安排的间隔天数。
  final int intervalDays;

  /// 下次到期的日期 yyyy-MM-dd。
  final String nextDueDate;
}
// #endregion

// #region 复习安排
/// 根据当前连续次数、是否记住与今天日期计算下次复习安排。
FlashcardReview reviewFlashcard({
  required int stage,
  required bool remembered,
  required DateTime today,
}) {
  // 防御异常保存值：把次数夹在 0 到间隔表长度之间，避免下标越界。
  final int safeStage = stage.clamp(0, flashcardIntervals.length);
  // 记住时按当前次数取间隔；没记住固定明天再来，让难记的卡片尽快重现。
  final int interval = remembered
      ? flashcardIntervals[safeStage.clamp(0, flashcardIntervals.length - 1)]
      : 1;
  // 记住后次数加一（最多到间隔表长度），没记住清零重新开始。
  final int nextStage = remembered
      ? (safeStage + 1).clamp(0, flashcardIntervals.length)
      : 0;
  // 用 UTC 日历日加天数，不受本地夏令时影响；再格式化为日期键。
  final DateTime base = DateTime.utc(today.year, today.month, today.day);
  final DateTime next = base.add(Duration(days: interval));
  return FlashcardReview(
    stage: nextStage,
    intervalDays: interval,
    nextDueDate: dateKey(next),
  );
}
// #endregion
