// ─────────────────────────────────────────────────────────────
// 文件：lib/features/checkin/cumulative_goal_domain.dart
// 职责：累计目标、累计记录与进度估算的纯规则，不依赖界面、数据库或系统时钟。
// 对外入口：CumulativeGoal、CumulativeRecord、CumulativeProgress、cumulativeProgress。
// 取舍：进度永远由记录求和得出，不单独保存可能失真的百分比；
//       预计完成日按「首条记录到今天的日均增量」估算，只作参考，不保证实际进度。
// ─────────────────────────────────────────────────────────────

import 'dart:math' as math;

import 'checkin_domain.dart';

// #region 模型
/// 一个累计目标：名称、单位、目标总量与归档标记。
class CumulativeGoal {
  /// 构造：总量为正整数；[id] 为空表示尚未保存。
  const CumulativeGoal({
    this.id,
    required this.name,
    required this.unit,
    required this.target,
    required this.isArchived,
    this.createdAt = 0,
  });

  /// 数据库主键；为空表示尚未落库。
  final int? id;

  /// 目标名称，例如「看完 Python 教程」。
  final String name;

  /// 计量单位，例如「集」「道」「页」。
  final String unit;

  /// 目标总量，正整数。
  final int target;

  /// 是否已归档；归档只是收起，不删除记录。
  final bool isArchived;

  /// 创建时间毫秒时间戳，用于列表排序。
  final int createdAt;
}

/// 一条累计记录：某天为目标增加了多少。
class CumulativeRecord {
  /// 构造：数量为正整数，备注可为空。
  const CumulativeRecord({
    this.id,
    required this.goalId,
    required this.date,
    required this.amount,
    this.note = '',
    this.createdAt = 0,
  });

  /// 数据库主键；为空表示尚未保存。
  final int? id;

  /// 所属目标主键。
  final int goalId;

  /// 记录日期 yyyy-MM-dd。
  final String date;

  /// 本次增加的数量，正整数。
  final int amount;

  /// 可选备注。
  final String note;

  /// 创建时间毫秒时间戳。
  final int createdAt;
}

/// 累计进度：已累计总量、百分比、剩余量与按日均估算的完成日期。
class CumulativeProgress {
  /// 构造：没有足够数据时 estimatedFinishDate 为 null。
  const CumulativeProgress({
    required this.total,
    required this.percent,
    required this.remaining,
    required this.averagePerDay,
    this.estimatedFinishDate,
  });

  /// 已累计的总量。
  final int total;

  /// 完成百分比，范围 0～100（超额完成也只显示 100）。
  final double percent;

  /// 距离目标还差多少；已达成时为 0。
  final int remaining;

  /// 从首条记录到今天的平均每日增量；无记录时为 0。
  final double averagePerDay;

  /// 按平均进度估算的完成日期；没有记录或已达成时为 null 或今天。
  final DateTime? estimatedFinishDate;
}
// #endregion

// #region 进度估算
/// 计算一个目标的累计进度：只统计属于该目标的正数记录。
CumulativeProgress cumulativeProgress({
  required CumulativeGoal goal,
  required Iterable<CumulativeRecord> records,
  required DateTime today,
}) {
  int total = 0;
  DateTime? firstDate;
  // 逐条累加正数记录，同时找出最早的一条记录日期用于算日均。
  for (final CumulativeRecord record in records) {
    // 传入了别的目标的记录或非法数量时跳过，不让它们影响当前目标的进度。
    if (goal.id != null && record.goalId != goal.id) continue;
    // 非正数记录不是有效增量，跳过以免把总量算少或算错。
    if (record.amount <= 0) continue;
    total += record.amount;
    final DateTime date = parseDateKey(record.date);
    // 第一条记录或更早的日期成为新的起算点。
    if (firstDate == null || date.isBefore(firstDate)) firstDate = date;
  }
  final int remaining = math.max(0, goal.target - total);
  final double percent = goal.target <= 0
      ? 0
      : math.min(100, total / goal.target * 100).toDouble();
  double averagePerDay = 0;
  DateTime? estimatedFinishDate;
  // 只有存在记录且已累计正数时才能算日均；否则无法估算完成日期。
  if (total > 0 && firstDate != null) {
    final DateTime day = DateTime.utc(today.year, today.month, today.day);
    // 首尾两天都算在内，避免第一天记录时天数变成 0。
    final int days = day.difference(firstDate).inDays + 1;
    // 记录日期晚于今天时 days 可能不为正，此时无法估算日均，保持为空。
    if (days > 0) {
      averagePerDay = total / days;
      // 已达成目标时把完成日期记为今天；未达成且日均大于 0 时按剩余量估算。
      if (remaining == 0) {
        estimatedFinishDate = day;
      // 未达成且日均大于 0 时，用剩余量除以日均并向上取整得到所需天数。
      } else if (averagePerDay > 0) {
        estimatedFinishDate = day.add(
          Duration(days: (remaining / averagePerDay).ceil()),
        );
      }
    }
  }
  return CumulativeProgress(
    total: total,
    percent: percent,
    remaining: remaining,
    averagePerDay: averagePerDay,
    estimatedFinishDate: estimatedFinishDate,
  );
}
// #endregion
