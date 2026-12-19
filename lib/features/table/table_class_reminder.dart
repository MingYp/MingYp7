// ─────────────────────────────────────────────────────────────
// 文件：lib/features/table/table_class_reminder.dart
// 职责：课程表「课前 10 分钟提醒」的本地通知边界：读写 table_prefs 开关/第1节开始时间/每节时长，安排未来 60 天通知。
// 对外入口：TableClassReminderService、encodeClassReminderTime、decodeClassReminderTime。
// 取舍：课程表只存节次行不存钟点，因此由用户设置「第1节开始时间」与「每节时长」（默认 08:00、45 分钟），
//       第 N 节开始时刻 = 第1节开始 + (N-1)×每节时长；每条课程在该节开始前 10 分钟提醒，
//       同一节同一天多门课合并一条通知；只支持前 12 节（超出不提醒）；未来 60 天；
//       通知身份 70000～70719；非精确调度可能延迟；无课日/非教学周/归档课表不提醒。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_timezone/flutter_timezone.dart';
import 'package:sqflite/sqflite.dart';
import 'package:timezone/timezone.dart' as tz;

import '../../platform/notification_timezones.dart';
import 'table_database.dart';
import 'table_domain.dart';
import 'table_today_domain.dart';

// #region 提醒时间编码
/// 把 TimeOfDay 编码为 HH:mm 文本保存到 table_prefs。
String encodeClassReminderTime(TimeOfDay time) =>
    '${time.hour.toString().padLeft(2, '0')}:${time.minute.toString().padLeft(2, '0')}';

/// 解析 HH:mm 文本为 TimeOfDay；格式非法或越界返回 null。
TimeOfDay? decodeClassReminderTime(String? text) {
  // 空值或不符合两位:两位格式视为未设置提醒时间。
  if (text == null || !RegExp(r'^\d{2}:\d{2}$').hasMatch(text)) return null;
  final int? hour = int.tryParse(text.substring(0, 2));
  final int? minute = int.tryParse(text.substring(3, 5));
  // 小时/分钟越界拒绝，避免交给 TimeOfDay 抛错。
  if (hour == null || minute == null || hour < 0 || hour > 23 || minute < 0 || minute > 59) {
    return null;
  }
  return TimeOfDay(hour: hour, minute: minute);
}
// #endregion

// #region 通知服务
/// 课程表课前提醒的本地通知入口。
abstract final class TableClassReminderService {
  static const int _baseId = 70000;
  static const int _daysAhead = 60;
  // 最多提醒前 12 节：节次行下标 0..11，每节一个通知身份槽位。
  static const int _maxPeriods = 12;
  static const String _enabledKey = 'class_reminder_enabled';
  static const String _firstPeriodKey = 'class_reminder_first_period';
  static const String _periodMinutesKey = 'class_reminder_period_minutes';
  static final FlutterLocalNotificationsPlugin _plugin =
      FlutterLocalNotificationsPlugin();
  static Future<void>? _initializing;

  /// 并发复用插件初始化；失败清除缓存允许重试。
  static Future<void> _ensureInitialized() async {
    final Future<void> opening = _initializing ??= _plugin.initialize(
      settings: const InitializationSettings(
        android: AndroidInitializationSettings('@drawable/ic_stat_mingyp'),
      ),
    );
    // 初始化失败时清缓存，下一次操作可重试。
    try {
      await opening;
    } catch (_) {
      _initializing = null;
      rethrow;
    }
  }

  /// 读取表格偏好文本；不存在或读取失败返回 null。
  static Future<String?> _readPref(String key) async {
    try {
      final Database db = await TableDatabase.instance();
      final List<Map<String, Object?>> rows = await db.query(
        'table_prefs',
        columns: <String>['value'],
        where: 'key = ?',
        whereArgs: <Object?>[key],
        limit: 1,
      );
      return rows.isEmpty ? null : rows.single['value'] as String?;
    } catch (_) {
      // 偏好读取失败不影响课程表，提醒按未配置处理。
      return null;
    }
  }

  /// 写入表格偏好文本（覆盖同键旧值）。
  static Future<void> _writePref(String key, String value) async {
    final Database db = await TableDatabase.instance();
    await db.insert(
      'table_prefs',
      <String, Object?>{'key': key, 'value': value},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  /// 读取上课提醒设置：开关、第1节开始时间与每节时长（默认 08:00 / 45 分钟）。
  static Future<({bool enabled, TimeOfDay firstPeriod, int periodMinutes})>
      loadSettings() async {
    final bool enabled = await _readPref(_enabledKey) == '1';
    final TimeOfDay firstPeriod =
        decodeClassReminderTime(await _readPref(_firstPeriodKey)) ??
        const TimeOfDay(hour: 8, minute: 0);
    final int? minutes = int.tryParse(await _readPref(_periodMinutesKey) ?? '');
    // 每节时长限制 20～120 分钟，损坏值回退 45 分钟。
    final int periodMinutes = minutes != null && minutes >= 20 && minutes <= 120
        ? minutes
        : 45;
    return (
      enabled: enabled,
      firstPeriod: firstPeriod,
      periodMinutes: periodMinutes,
    );
  }

  /// 保存上课提醒设置；不修改任何课程表。
  static Future<void> saveSettings({
    required bool enabled,
    required TimeOfDay firstPeriod,
    required int periodMinutes,
  }) async {
    await _writePref(_enabledKey, enabled ? '1' : '0');
    await _writePref(_firstPeriodKey, encodeClassReminderTime(firstPeriod));
    await _writePref(_periodMinutesKey, '$periodMinutes');
  }

  /// 用户主动开启提醒时申请通知权限；拒绝不影响课程表数据。
  static Future<bool> requestPermissionIfNeeded() async {
    await _ensureInitialized();
    final AndroidFlutterLocalNotificationsPlugin? android = _plugin
        .resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();
    return await android?.requestNotificationsPermission() ?? false;
  }

  /// 取消本模块全部待触发通知（只处理 70000～70719 区间）。
  static Future<void> cancelAll() async {
    await _ensureInitialized();
    final List<PendingNotificationRequest> pending =
        await _plugin.pendingNotificationRequests();
    // 只取消属于课程表课前提醒身份区间的通知。
    for (final PendingNotificationRequest request in pending) {
      if (request.id >= _baseId && request.id < _baseId + _daysAhead * _maxPeriods) {
        await _plugin.cancel(id: request.id);
      }
    }
  }

  /// 重排未来 60 天的课前 10 分钟提醒；返回安排的通知数量。
  ///
  /// 每节开始时刻 = 第1节开始 + (节次行下标)×每节时长；同一节多门课程合并为一条通知。
  static Future<int> reschedule({
    required List<TableDoc> docs,
    required TimeOfDay firstPeriod,
    required int periodMinutes,
  }) async {
    await _ensureInitialized();
    await cancelAll();
    ensureNotificationTimezones();
    final TimezoneInfo info = await FlutterTimezone.getLocalTimezone();
    final tz.Location location = tz.getLocation(info.identifier);
    final DateTime now = DateTime.now();
    final DateTime today = DateTime(now.year, now.month, now.day);
    final int firstStartMinutes = firstPeriod.hour * 60 + firstPeriod.minute;
    int scheduled = 0;
    // 逐日扫描未来 60 天，只处理课程表类型。
    for (int offset = 0; offset < _daysAhead; offset++) {
      final DateTime date = DateTime(today.year, today.month, today.day + offset);
      final List<({TableDoc doc, List<TodayScheduleEntry> entries})> groups =
          todayScheduleGroups(docs, date);
      // 当天所有课程表都没有课则不提醒。
      if (groups.isEmpty) continue;
      // 按节次行归并当天多张课程表的课程，同一节合并为一条提醒。
      final Map<int, List<String>> byPeriod = <int, List<String>>{};
      for (final group in groups) {
        for (final TodayScheduleEntry entry in group.entries) {
          // 只支持前 12 节，超出部分不提醒（界面有说明）。
          if (entry.row < 0 || entry.row >= _maxPeriods) continue;
          (byPeriod[entry.row] ??= <String>[]).add(
            '${group.doc.name} ${entry.name}${entry.location.isEmpty ? '' : '（${entry.location}）'}',
          );
        }
      }
      // 逐节安排「开始前 10 分钟」的通知。
      for (final MapEntry<int, List<String>> period in byPeriod.entries) {
        final DateTime periodStart = DateTime(
          date.year,
          date.month,
          date.day,
        ).add(Duration(minutes: firstStartMinutes + period.key * periodMinutes));
        final DateTime remindAt = periodStart.subtract(const Duration(minutes: 10));
        // 已过去的时刻不补发提醒。
        if (!remindAt.isAfter(now)) continue;
        final String names = period.value.take(3).join('；');
        final String more = period.value.length > 3 ? '；等 ${period.value.length} 门课' : '';
        await _plugin.zonedSchedule(
          id: _baseId + offset * _maxPeriods + period.key,
          title: '上课提醒：第 ${period.key + 1} 节 10 分钟后上课',
          body: '$names$more',
          scheduledDate: tz.TZDateTime.from(remindAt, location),
          notificationDetails: const NotificationDetails(
            android: AndroidNotificationDetails(
              'table_class_reminders',
              '课程表课前提醒',
              channelDescription: '按课程表的节次时间提前 10 分钟提醒，系统可能延迟送达',
              importance: Importance.defaultImportance,
              priority: Priority.defaultPriority,
              category: AndroidNotificationCategory.reminder,
            ),
          ),
          androidScheduleMode: AndroidScheduleMode.inexactAllowWhileIdle,
        );
        scheduled++;
      }
    }
    return scheduled;
  }
}
// #endregion
