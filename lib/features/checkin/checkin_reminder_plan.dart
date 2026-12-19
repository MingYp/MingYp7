// ─────────────────────────────────────────────────────────────
// 职责：纯 Dart 的签到提醒分组，不访问数据库、插件或当前时钟。
// 对外入口：CheckinReminderInput、CheckinReminderGroup、planCheckinReminders。
// 取舍：按「本地分钟＋星期」生成确定身份；同时间当天适用项目只提醒一次，
//       每周次数目标每日提醒，不在后台根据签到记录猜测是否需要停止提醒。
// ─────────────────────────────────────────────────────────────

import 'checkin_domain.dart';

// #region 无副作用的调度输入与结果
/// 把项目的提醒信息抽成值对象，方便用户独立验证分组而不加载 SQLite。
class CheckinReminderInput {
  /// 调用方明确给出当前名称、规则与开关，规划器不读取全局状态。
  const CheckinReminderInput({
    required this.name,
    required this.schedule,
    required this.minutes,
    required this.archived,
  });

  /// 通知显示的项目名称；同名项目仍保留各自的一行。
  final String name;

  /// 每日或指定星期的调度规则；每周次数模式每日都可签到。
  final CheckinSchedule schedule;

  /// 本地零点后的分钟数；空值表示关闭提醒。
  final int? minutes;

  /// 归档保留设置但不生成通知，恢复后重新参与分组。
  final bool archived;
}

/// 一个本地钟点在某星期的合并提醒；列表不可变防止调度途中被修改。
class CheckinReminderGroup {
  /// 只由规划器创建有效星期和分钟，名称列表复制以隔离 UI 的修改。
  CheckinReminderGroup({
    required this.minutes,
    required this.weekday,
    required List<String> names,
  }) : names = List<String>.unmodifiable(names);

  /// 本地钟点，范围 0 至 1439。
  final int minutes;

  /// 周一为 1、周日为 7，和 Dart 的 weekday 定义一致。
  final int weekday;

  /// 当天需要提醒的项目名称，顺序沿用仓库的置顶与排序结果。
  final List<String> names;

  /// 使用 20000..30079，与计时器的 100000+记录 id 及旧 1001 错开。
  int get notificationId => 20000 + minutes * 7 + weekday - 1;

  /// 时分供 UI 与通知正文说明，不包含不必要的日期信息。
  String get timeLabel =>
      '${(minutes ~/ 60).toString().padLeft(2, '0')}:'
      '${(minutes % 60).toString().padLeft(2, '0')}';
}
// #endregion

// #region 同时间合并规划
/// 同一分钟当天适用项目合成一组；不同星期可能包含不同名称，不重复提醒。
/// 不判断今日是否已完成，这是用户已确认的预排本地通知边界。
List<CheckinReminderGroup> planCheckinReminders(
  Iterable<CheckinReminderInput> items,
) {
  final Map<int, List<String>> groups = <int, List<String>>{};
  for (final CheckinReminderInput item in items) {
    final int? minutes = item.minutes;
    if (item.archived || minutes == null) continue;
    // 拒绝坏输入而非截断，避免错误时间静默变成另一个用户未选择的钟点。
    if (minutes < 0 || minutes >= 24 * 60) {
      throw ArgumentError.value(minutes, 'minutes', '提醒时间必须在一天内');
    }
    for (int weekday = 1; weekday <= 7; weekday++) {
      // 2024-01-01 是周一，仅借它转换星期；不依赖实际今天或本地夏令时。
      final DateTime day = DateTime.utc(2024, 1, weekday);
      if (!item.schedule.isDue(day)) continue;
      final int key = minutes * 7 + weekday - 1;
      (groups[key] ??= <String>[]).add(item.name);
    }
  }
  final List<int> keys = groups.keys.toList()..sort();
  return List<CheckinReminderGroup>.unmodifiable(<CheckinReminderGroup>[
    for (final int key in keys)
      CheckinReminderGroup(
        minutes: key ~/ 7,
        weekday: key % 7 + 1,
        names: groups[key]!,
      ),
  ]);
}
// #endregion
