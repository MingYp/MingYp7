// ─────────────────────────────────────────────────────────────
// 文件：lib/platform/home_widget_sync.dart
// 职责：把签到与计时状态整理成桌面小组件要显示的文案，并推给原生刷新。
// 对外入口：HomeWidgetSync。
// 取舍：文案组装放在 Dart（业务口径在这里，原生只负责渲染）；
//       只读公开仓库接口，不做任何写入；失败只记日志，不影响签到或计时本身。
// ─────────────────────────────────────────────────────────────

import 'dart:async';

import 'package:flutter/foundation.dart';

import '../features/checkin/checkin_repository.dart';
import '../features/timer/timer_client.dart';
import '../features/timer/timer_domain.dart';
import 'home_widget_service.dart';

// #region 小组件数据同步
/// 桌面小组件数据同步器。
abstract final class HomeWidgetSync {
  /// 读取当前签到与计时状态，组装文案并推给原生刷新小组件。
  ///
  /// 任何一步失败都不抛出：小组件只是入口便利，失败时保留旧文案即可。
  static Future<void> refresh() async {
    try {
      final (String, String) checkin = await _checkinText();
      final (String, String) timer = _timerText();
      await HomeWidgetService.update(
        checkinText: checkin.$1,
        checkinSub: checkin.$2,
        timerText: timer.$1,
        timerSub: timer.$2,
        // 新笔记入口是固定文案，不需要额外状态。
        noteText: '快捷新笔记',
      );
    } catch (error) {
      // 刷新失败只记日志，不影响签到或计时功能。
      debugPrint('刷新桌面小组件失败：$error');
    }
  }

  /// 组装打卡区文案：今日是否已签与当前连续天数。
  static Future<(String, String)> _checkinText() async {
    final CheckinDataSnapshot snapshot = await CheckinRepository.loadSnapshot();
    // 只统计未归档项目：归档项不该影响「今日打卡」的显示。
    final List<CheckinEntry> active = snapshot.entries
        .where((CheckinEntry entry) => !entry.item.isArchived)
        .toList(growable: false);
    if (active.isEmpty) return ('今日打卡', '还没有打卡项目');
    final String today = _todayKey();
    // 找出今天已经打过卡的第一个项目：只要有一个项目签过就算今天已打卡。
    final CheckinEntry? signed = active
        .where((CheckinEntry entry) => entry.dates.contains(today))
        .firstOrNull;
    if (signed == null) {
      return ('今日打卡', '还没打卡，点我去签');
    }
    // 已打卡时给出项目名，说明是哪个项目签过。
    return ('今日已打卡', signed.item.name);
  }

  /// 组装倒计时区文案：最近一个倒计时的剩余时间。
  static (String, String) _timerText() {
    final TimerViewState state = TimerClient.instance.state;
    // 优先显示倒计时列表里最近到期的一个。
    final List<RunningTimer> timers = state.timers;
    if (timers.isEmpty) {
      // 没有倒计时但有秒表时显示秒表累计时长。
      if (state.stopwatchRunning || state.stopwatchElapsed > Duration.zero) {
        return ('秒表', _formatDuration(state.stopwatchElapsed));
      }
      return ('计时倒计时', '当前没有倒计时');
    }
    // 按结束时间排序，取最先到期的那个作为展示对象。
    final List<RunningTimer> sorted = List<RunningTimer>.of(timers)
      ..sort((RunningTimer a, RunningTimer b) => a.endsAt.compareTo(b.endsAt));
    final RunningTimer next = sorted.first;
    final Duration remaining = next.remainingAt(DateTime.now());
    // 剩余时间为零表示已到期，界面显示「已到时」而不是负数。
    final String text = remaining <= Duration.zero
        ? '已到时'
        : _formatDuration(remaining);
    return (next.title.isEmpty ? '倒计时' : next.title, text);
  }

  /// 把时长格式化为「MM:SS」或「H:MM:SS」。
  static String _formatDuration(Duration duration) {
    final int total = duration.inSeconds < 0 ? 0 : duration.inSeconds;
    final int hours = total ~/ 3600;
    final int minutes = (total % 3600) ~/ 60;
    final int seconds = total % 60;
    // 不足一小时只显示分秒，超过一小时补上小时段。
    if (hours == 0) {
      return '${minutes.toString().padLeft(2, '0')}:'
          '${seconds.toString().padLeft(2, '0')}';
    }
    return '$hours:${minutes.toString().padLeft(2, '0')}:'
        '${seconds.toString().padLeft(2, '0')}';
  }

  /// 取今天的日期键 yyyy-MM-dd（本地时区）。
  static String _todayKey() {
    final DateTime now = DateTime.now();
    return '${now.year.toString().padLeft(4, '0')}-'
        '${now.month.toString().padLeft(2, '0')}-'
        '${now.day.toString().padLeft(2, '0')}';
  }
}
// #endregion
