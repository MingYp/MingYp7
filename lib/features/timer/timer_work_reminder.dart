// ─────────────────────────────────────────────────────────────
// 文件：lib/features/timer/timer_work_reminder.dart
// 职责：排班「上班前提醒」的本地通知边界：按未来 14 天上班日安排每日到点提醒（身份 50000～50013）。
// 对外入口：TimerWorkReminderService、encodeWorkReminderTime、decodeWorkReminderTime。
// 取舍：课表/排班模型没有具体上班时刻，因此提醒时间由用户自行设置（默认 07:30）；
//       使用非精确调度避免额外精确闹钟权限；每天预测未来 14 天并在打开/修改排班时重排。
//       只提醒「上班日」，请假/调休/休息日不提醒；关闭提醒或没有排班时取消自己的通知。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_timezone/flutter_timezone.dart';
import 'package:timezone/timezone.dart' as tz;

import '../../platform/notification_timezones.dart';
import 'timer_work_domain.dart';

// #region 提醒时间文本
/// 把 TimeOfDay 编码为 HH:mm 文本保存到 timer_prefs。
String encodeWorkReminderTime(TimeOfDay time) =>
    '${time.hour.toString().padLeft(2, '0')}:${time.minute.toString().padLeft(2, '0')}';

/// 解析 HH:mm 文本为 TimeOfDay；格式非法或越界返回 null。
TimeOfDay? decodeWorkReminderTime(String? text) {
  // 空值或不符合两位:两位格式时视为未设置提醒。
  if (text == null || !RegExp(r'^\d{2}:\d{2}$').hasMatch(text)) return null;
  final int? hour = int.tryParse(text.substring(0, 2));
  final int? minute = int.tryParse(text.substring(3, 5));
  // 小时分钟必须在合法范围内，否则拒绝而不是交给 TimeOfDay 抛错。
  if (hour == null || minute == null || hour < 0 || hour > 23 || minute < 0 || minute > 59) {
    return null;
  }
  return TimeOfDay(hour: hour, minute: minute);
}
// #endregion

// #region 通知服务
/// 排班上班提醒的本地通知入口。
abstract final class TimerWorkReminderService {
  static const int _baseId = 50000;
  static const int _daysAhead = 14;
  static final FlutterLocalNotificationsPlugin _plugin =
      FlutterLocalNotificationsPlugin();
  static Future<void>? _initializing;

  /// 并发复用插件初始化；失败清除缓存允许之后重试。
  static Future<void> _ensureInitialized() async {
    final Future<void> opening = _initializing ??= _plugin.initialize(
      settings: const InitializationSettings(
        android: AndroidInitializationSettings('@drawable/ic_stat_mingyp'),
      ),
    );
    // 初始化失败时清掉缓存，避免一次插件故障让提醒永久失效。
    try {
      await opening;
    } catch (_) {
      _initializing = null;
      rethrow;
    }
  }

  /// 用户主动设置提醒时申请通知权限；拒绝不影响排班与工时记录。
  static Future<bool> requestPermissionIfNeeded() async {
    await _ensureInitialized();
    final AndroidFlutterLocalNotificationsPlugin? android = _plugin
        .resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();
    return await android?.requestNotificationsPermission() ?? false;
  }

  /// 取消本模块全部待触发通知（只处理 50000～50013 区间，不影响其他模块）。
  static Future<void> cancelAll() async {
    await _ensureInitialized();
    final List<PendingNotificationRequest> pending =
        await _plugin.pendingNotificationRequests();
    // 只取消落在此模块身份区间的通知。
    for (final PendingNotificationRequest request in pending) {
      if (request.id >= _baseId && request.id < _baseId + _daysAhead) {
        await _plugin.cancel(id: request.id);
      }
    }
  }

  /// 重排上班提醒：取消本模块旧通知后，为今天起 14 天内的每个上班日安排一条提醒。
  ///
  /// 返回实际安排的通知数量；没有排班或没有上班日时只取消不安排。
  static Future<int> reschedule({
    required ShiftPattern? pattern,
    required Map<String, ShiftOverride> overrides,
    required TimeOfDay reminderTime,
  }) async {
    await _ensureInitialized();
    await cancelAll();
    // 没有排班周期时没有上班日，取消后返回 0。
    if (pattern == null) return 0;
    ensureNotificationTimezones();
    final TimezoneInfo info = await FlutterTimezone.getLocalTimezone();
    final tz.Location location = tz.getLocation(info.identifier);
    final DateTime now = DateTime.now();
    final DateTime today = DateTime(now.year, now.month, now.day);
    int scheduled = 0;
    // 逐日预测未来 14 天，只有最终为上班日才安排一条提醒。
    for (int offset = 0; offset < _daysAhead; offset++) {
      final DateTime date = DateTime(today.year, today.month, today.day + offset);
      if (!isWorkDay(pattern, overrides, date)) continue;
      final DateTime due = DateTime(
        date.year,
        date.month,
        date.day,
        reminderTime.hour,
        reminderTime.minute,
      );
      // 今天的提醒时刻已过时只跳过今天，不补发立刻弹窗。
      if (!due.isAfter(now)) continue;
      final List<String> labels = effectiveShiftLabels(pattern, overrides, date);
      await _plugin.zonedSchedule(
        id: _baseId + offset,
        title: '上班提醒',
        body: '${workDateKey(date)} 今天班次：${labels.isEmpty ? '上班' : labels.join(' / ')}',
        scheduledDate: tz.TZDateTime.from(due, location),
        notificationDetails: const NotificationDetails(
          android: AndroidNotificationDetails(
            'work_shift_reminders',
            '排班上班提醒',
            channelDescription: '排班上班日到点提醒，系统可能延迟送达',
            importance: Importance.defaultImportance,
            priority: Priority.defaultPriority,
            category: AndroidNotificationCategory.reminder,
          ),
        ),
        androidScheduleMode: AndroidScheduleMode.inexactAllowWhileIdle,
      );
      scheduled++;
    }
    return scheduled;
  }
}
// #endregion
