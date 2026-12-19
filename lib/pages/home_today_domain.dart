// ─────────────────────────────────────────────────────────────
// 文件：lib/pages/home_today_domain.dart
// 职责：首页今日面板的纯计算：今日待签、最近倒计时、今日支出与续读摘要，不读取数据库或系统时钟。
// 对外入口：TodayCheckinSummary、summarizeTodayCheckins、TodayCountdownInfo、nearestRunningCountdown、summarizeTodayExpense。
// 取舍：所有日期与当前时刻由调用方传入，方便用户自己写测试；只做摘要，不修改任何模块数据。
// ─────────────────────────────────────────────────────────────

import '../features/checkin/checkin_domain.dart';
import '../features/checkin/checkin_repository.dart';
import '../features/ledger/ledger_domain.dart';
import '../features/timer/timer_domain.dart';

// #region 今日待签
/// 今日待签摘要：待签项目数量与名称列表。
class TodayCheckinSummary {
  /// 构造：数量与名称由 [summarizeTodayCheckins] 从同一批记录算出。
  const TodayCheckinSummary({required this.pendingCount, required this.names});

  /// 今天还应打卡的项目数量。
  final int pendingCount;

  /// 今天待打卡项目的名称，最多取前若干项用于展示。
  final List<String> names;
}

/// 计算今天还应打卡的项目：排除归档，按周期判断是否为应签日，并按周次数判断本周是否已完成。
TodayCheckinSummary summarizeTodayCheckins(
  Iterable<CheckinEntry> entries,
  DateTime today,
) {
  final String todayKey = dateKey(today);
  // 计算本周周一的日期键，用于周次数模式的进度统计。
  final DateTime weekStart = DateTime.utc(
    today.year,
    today.month,
    today.day,
  ).subtract(Duration(days: today.weekday - 1));
  final String weekStartKey = dateKey(weekStart);
  final List<String> names = <String>[];
  int pending = 0;
  // 逐个项目判断是否属于今天待办。
  for (final CheckinEntry entry in entries) {
    final CheckinItem item = entry.item;
    // 归档项目暂停打卡，不计入今日待签。
    if (item.isArchived) continue;
    bool shouldSignToday;
    // 周次数模式：本周已签次数达到目标即算完成，否则今天仍可推进。
    if (item.schedule.type == CheckinScheduleType.weeklyCount) {
      int weekCount = 0;
      // 只统计本周一至今天的记录，不把上周或未来补签算进本周次数。
      for (final CheckinRecord record in entry.records) {
        // 日期在本周范围内才计入本周次数。
        if (record.date.compareTo(weekStartKey) >= 0 &&
            record.date.compareTo(todayKey) <= 0) {
          weekCount++;
        }
      }
      shouldSignToday = weekCount < item.schedule.weeklyTarget;
    } else {
      // 其他模式：只有应签日且今天尚未打卡才算待签。
      shouldSignToday =
          item.schedule.isDue(today) && !entry.dates.contains(todayKey);
    }
    // 今天需要签且未完成才计入待签数量与名称。
    if (shouldSignToday) {
      pending++;
      names.add(item.name);
    }
  }
  return TodayCheckinSummary(
    pendingCount: pending,
    names: List<String>.unmodifiable(names.take(5)),
  );
}
// #endregion

// #region 最近倒计时
/// 最近一个运行中的倒计时摘要：标题与剩余时长。
class TodayCountdownInfo {
  /// 构造：标题与剩余时长由 [nearestRunningCountdown] 从同一快照算出。
  const TodayCountdownInfo({required this.title, required this.remaining});

  /// 倒计时标题，空标题显示「倒计时」。
  final String title;

  /// 距离结束的剩余时长；暂停的倒计时为冻结的剩余时长。
  final Duration remaining;
}

/// 从计时器快照里找剩余时间最短的运行/暂停倒计时；没有时返回 null。
TodayCountdownInfo? nearestRunningCountdown(TimerViewState state, DateTime now) {
  TodayCountdownInfo? nearest;
  // 逐个比较活动倒计时的剩余时间，取最短的一个作为「最近」。
  for (final RunningTimer timer in state.timers) {
    final Duration remaining = timer.pausedRemaining ?? timer.endsAt.difference(now);
    // 已到点的倒计时不再展示为活动项，跳过即可。
    if (remaining <= Duration.zero) continue;
    // 还没有最近项或当前项剩余更短时替换。
    if (nearest == null || remaining < nearest.remaining) {
      nearest = TodayCountdownInfo(
        title: timer.title.trim().isEmpty ? '倒计时' : timer.title.trim(),
        remaining: remaining,
      );
    }
  }
  return nearest;
}

/// 把剩余时长格式化为「HH:MM:SS」或「MM:SS」，便于首页一眼读出。
String formatTodayCountdown(Duration remaining) {
  final int totalSeconds = remaining.inSeconds < 0 ? 0 : remaining.inSeconds;
  final int hours = totalSeconds ~/ 3600;
  final int minutes = (totalSeconds % 3600) ~/ 60;
  final int seconds = totalSeconds % 60;
  final String mm = minutes.toString().padLeft(2, '0');
  final String ss = seconds.toString().padLeft(2, '0');
  // 不足一小时省略小时位，超过一小时显示 HH:MM:SS。
  return hours > 0 ? '${hours.toString().padLeft(2, '0')}:$mm:$ss' : '$mm:$ss';
}
// #endregion

// #region 今日支出
/// 计算指定日期的支出合计（分）；只统计该日真实支出，不含收入、转账与退款投影以外的调整。
int summarizeTodayExpense(Iterable<EntryRecord> entries, DateTime today) {
  final String todayKey = ledgerDateKey(today);
  int total = 0;
  // 逐条累加当天真实支出，退款负支出与收入都不计入今日支出。
  for (final EntryRecord entry in entries) {
    // 只统计类型为支出且日期为今天的流水。
    if (entry.type == 0 && entry.date == todayKey) total += entry.amountCents;
  }
  return total;
}
// #endregion
