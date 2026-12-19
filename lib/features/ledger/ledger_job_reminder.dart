// ─────────────────────────────────────────────────────────────
// 文件：lib/features/ledger/ledger_job_reminder.dart
// 职责：求职面试提醒：读写 ledger_prefs 开关、按未来 90 天面试安排通知（身份 80000～80089）。
// 对外入口：LedgerJobReminderService。
// 取舍：不自动推进求职阶段、不改任何业务数据；每条面试在面试时刻前 1 小时提醒一次，
//       非精确调度可能延迟；只在用户主动开启时申请权限，关闭时取消本模块全部通知。
// ─────────────────────────────────────────────────────────────

import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_timezone/flutter_timezone.dart';
import 'package:sqflite/sqflite.dart';
import 'package:timezone/timezone.dart' as tz;

import '../../platform/notification_timezones.dart';
import 'ledger_database.dart';
import 'ledger_job_domain.dart';

/// 求职面试提醒的本地通知入口。
abstract final class LedgerJobReminderService {
  static const int _baseId = 80000;
  static const int _daysAhead = 90;
  static const String _prefsKey = 'job_interview_reminder_enabled';
  static final FlutterLocalNotificationsPlugin _plugin =
      FlutterLocalNotificationsPlugin();
  static Future<void>? _initializing;

  /// 并发复用插件初始化；失败清缓存允许重试。
  static Future<void> _ensureInitialized() async {
    final Future<void> opening = _initializing ??= _plugin.initialize(
      settings: const InitializationSettings(
        android: AndroidInitializationSettings('@drawable/ic_stat_mingyp'),
      ),
    );
    try { // 插件初始化失败时清缓存允许重试
      await opening;
    } catch (_) { // 重新抛出以便上层记录失败
      _initializing = null;
      rethrow;
    }
  }

  /// 读取提醒开关；偏好读取失败按关闭处理。
  static Future<bool> isEnabled() async {
    try { // 偏好读取失败按关闭处理
      final Database db = await LedgerDatabase.instance();
      final List<Map<String, Object?>> rows = await db.query(
        'ledger_prefs',
        columns: <String>['value'],
        where: 'key = ?',
        whereArgs: <Object?>[_prefsKey],
        limit: 1,
      );
      return rows.isNotEmpty && rows.single['value'] == '1';
    } catch (_) { // 偏好读取失败返回关闭
      return false;
    }
  }

  /// 保存提醒开关；不修改任何求职记录。
  static Future<void> setEnabled(bool enabled) async {
    final Database db = await LedgerDatabase.instance();
    await db.insert(
      'ledger_prefs',
      <String, Object?>{
        'key': _prefsKey,
        'value': enabled ? '1' : '0',
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  /// 开启提醒时申请通知权限；拒绝不影响求职记录。
  static Future<bool> requestPermissionIfNeeded() async {
    await _ensureInitialized();
    final AndroidFlutterLocalNotificationsPlugin? android = _plugin
        .resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();
    return await android?.requestNotificationsPermission() ?? false;
  }

  /// 取消本模块全部通知（只处理 80000～80089 区间）。
  static Future<void> cancelAll() async {
    await _ensureInitialized();
    final List<PendingNotificationRequest> pending =
        await _plugin.pendingNotificationRequests();
    // 只取消属于求职面试提醒区间的通知，不影响其他模块。
    for (final PendingNotificationRequest request in pending) {
      if (request.id >= _baseId && request.id < _baseId + _daysAhead) { // 只取消本模块身份区间的通知
        await _plugin.cancel(id: request.id);
      }
    }
  }

  /// 按未来 90 天的面试重排提醒：面试前 1 小时各安排一条；返回通知条数。
  static Future<int> reschedule({required List<JobApplication> jobs}) async {
    await _ensureInitialized();
    await cancelAll();
    ensureNotificationTimezones();
    final TimezoneInfo info = await FlutterTimezone.getLocalTimezone();
    final tz.Location location = tz.getLocation(info.identifier);
    final DateTime now = DateTime.now();
    final int nowMs = now.millisecondsSinceEpoch;
    final int endMs =
        now.add(Duration(days: _daysAhead)).millisecondsSinceEpoch;
    int scheduled = 0;
    // 逐条面试安排提醒，每条最多一个身份（按记录在列表中的序号）。
    for (int index = 0; index < jobs.length && index < _daysAhead; index++) {
      final JobApplication job = jobs[index];
      final int? interview = job.interviewAt;
      // 没有面试时间、已结束/已录用、或不在未来窗口内不提醒。
      if (interview == null ||
          interview <= nowMs ||
          interview > endMs ||
          job.stage == JobStage.closed ||
          job.stage == JobStage.offered) {
        continue;
      }
      final DateTime remindAt = DateTime.fromMillisecondsSinceEpoch(
        interview - const Duration(hours: 1).inMilliseconds,
      );
      // 提前一小时已过去的面试不补发。
      if (!remindAt.isAfter(now)) continue;
      final String timeText =
          '${DateTime.fromMillisecondsSinceEpoch(interview).hour.toString().padLeft(2, '0')}:'
          '${DateTime.fromMillisecondsSinceEpoch(interview).minute.toString().padLeft(2, '0')}';
      await _plugin.zonedSchedule(
        id: _baseId + index,
        title: '面试提醒',
        body: '${job.company} · ${job.position} 面试在 $timeText（约 1 小时后）',
        scheduledDate: tz.TZDateTime.from(remindAt, location),
        notificationDetails: const NotificationDetails(
          android: AndroidNotificationDetails(
            'job_interview_reminders',
            '求职面试提醒',
            channelDescription: '面试前 1 小时提醒，系统可能延迟送达',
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
