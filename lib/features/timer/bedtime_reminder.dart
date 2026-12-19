// ─────────────────────────────────────────────────────────────
// 文件：lib/features/timer/bedtime_reminder.dart
// 职责：就寝提醒的设置模型、偏好保存与每日本地通知安排。
// 对外入口：BedtimeSettings、BedtimeReminder。
// 取舍：使用独立的通知身份 31000 与自己的渠道，只撤销自己的通知，不影响打卡/计时/闹钟；
//       每日重复采用 DateTimeComponents.time，按设备当前 IANA 时区计算下一次时刻。
// ─────────────────────────────────────────────────────────────

import 'dart:convert';

import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_timezone/flutter_timezone.dart';
import 'package:timezone/timezone.dart' as tz;

import '../../platform/notification_timezones.dart';
import 'timer_prefs.dart';

// #region 设置模型
/// 就寝提醒设置：是否开启与每天提醒的时分（自午夜起的分钟数）。
class BedtimeSettings {
  /// 构造：minutes 必须在 0～1439 之间，调用方先通过界面选择保证合法。
  const BedtimeSettings({required this.enabled, required this.minutes});

  /// 是否开启每日提醒。
  final bool enabled;

  /// 提醒时刻距午夜的分钟数，例如 22:30 为 1350。
  final int minutes;

  /// 编码为 JSON 文本保存到 timer_prefs；只包含两个字段，便于以后扩展。
  String toJson() => jsonEncode(<String, Object?>{
    'enabled': enabled,
    'minutes': minutes,
  });

  /// 从保存的文本还原设置；没有记录、JSON 损坏或字段非法时返回 null。
  static BedtimeSettings? fromJson(String? raw) {
    // 没有保存过设置时返回 null，由调用方使用默认值。
    if (raw == null || raw.isEmpty) return null;
    // JSON 语法损坏时由 catch 转为 null，让调用方回退默认设置。
    try {
      final Object? decoded = jsonDecode(raw);
      // 只有 JSON 对象才可能包含设置字段，其他类型视为损坏。
      if (decoded is! Map) return null;
      final Object? enabled = decoded['enabled'];
      final Object? minutes = decoded['minutes'];
      // 字段类型与范围必须合法，否则回退默认值而不是显示错误时间。
      if (enabled is! bool || minutes is! int || minutes < 0 || minutes > 1439) {
        return null;
      }
      return BedtimeSettings(enabled: enabled, minutes: minutes);
    } on FormatException {
      // JSON 语法损坏时回退默认设置，不让页面打不开。
      return null;
    }
  }

  /// 把分钟数格式化为「HH:mm」文本，用于提示与调试。
  String get timeLabel {
    final String hour = (minutes ~/ 60).toString().padLeft(2, '0');
    final String minute = (minutes % 60).toString().padLeft(2, '0');
    return '$hour:$minute';
  }
}
// #endregion

// #region 通知与保存
/// 就寝提醒的本地通知边界：初始化、申请权限、安排或撤销每日提醒。
abstract final class BedtimeReminder {
  // 偏好键与通知身份集中声明；身份避开打卡(20000～30079)与计时(100000+)区间。
  static const String _prefKey = 'bedtime_reminder';
  static const int _notificationId = 31000;
  static final FlutterLocalNotificationsPlugin _plugin =
      FlutterLocalNotificationsPlugin();
  static Future<bool?>? _initializing;

  /// 初始化通知插件；并发调用复用同一个 Future，失败后允许重试。
  static Future<void> _ensureInitialized() async {
    final Future<bool?> opening = _initializing ??= _plugin.initialize(
      settings: const InitializationSettings(
        android: AndroidInitializationSettings('@drawable/ic_stat_mingyp'),
      ),
    );
    // 初始化失败要清掉缓存的 Future，允许用户稍后重试而不是永久失败。
    try {
      await opening;
    } catch (_) {
      // 初始化失败时清掉缓存，下次调用可以重新尝试而不是永久失败。
      _initializing = null;
      rethrow;
    }
  }

  /// 读取已保存的设置；没有保存或内容损坏时返回默认的「关闭、22:30」。
  static Future<BedtimeSettings> load() async {
    final String? raw = await TimerPrefsRepository.read(_prefKey);
    return BedtimeSettings.fromJson(raw) ??
        const BedtimeSettings(enabled: false, minutes: 22 * 60 + 30);
  }

  /// 只在用户主动开启提醒时申请系统通知权限；拒绝授权不改变已保存设置。
  static Future<bool> requestPermissionIfNeeded() async {
    await _ensureInitialized();
    final AndroidFlutterLocalNotificationsPlugin? android = _plugin
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >();
    return await android?.requestNotificationsPermission() ?? false;
  }

  /// 按设置安排或撤销每日就寝通知；关闭时只撤销自己的通知身份。
  static Future<void> apply(BedtimeSettings settings) async {
    await _ensureInitialized();
    // 关闭提醒时撤销本模块的唯一通知，不影响其他模块的提醒。
    if (!settings.enabled) {
      await _plugin.cancel(id: _notificationId);
      return;
    }
    ensureNotificationTimezones();
    final TimezoneInfo info = await FlutterTimezone.getLocalTimezone();
    final tz.Location location = tz.getLocation(info.identifier);
    final tz.TZDateTime now = tz.TZDateTime.now(location);
    final int hour = settings.minutes ~/ 60;
    final int minute = settings.minutes % 60;
    tz.TZDateTime next = tz.TZDateTime(
      location,
      now.year,
      now.month,
      now.day,
      hour,
      minute,
    );
    // 今天的提醒时刻已过就安排到明天同一时刻，避免刚保存就立即弹出。
    if (!next.isAfter(now)) {
      next = tz.TZDateTime(
        location,
        now.year,
        now.month,
        now.day + 1,
        hour,
        minute,
      );
    }
    await _plugin.zonedSchedule(
      id: _notificationId,
      title: '该准备睡觉了',
      body: '放下手机，早点休息吧。',
      scheduledDate: next,
      notificationDetails: const NotificationDetails(
        android: AndroidNotificationDetails(
          'bedtime_reminder',
          '就寝提醒',
          channelDescription: '每天到点提醒准备睡觉，系统可能延迟送达',
          importance: Importance.defaultImportance,
          priority: Priority.defaultPriority,
          category: AndroidNotificationCategory.reminder,
        ),
      ),
      // 非精确提醒不需要额外精确闹钟权限，允许系统在省电模式下稍后送达。
      androidScheduleMode: AndroidScheduleMode.inexactAllowWhileIdle,
      matchDateTimeComponents: DateTimeComponents.time,
    );
  }

  /// 先保存设置再安排通知；调度失败时设置已落盘，由调用方提示用户重试。
  static Future<void> save(BedtimeSettings settings) async {
    await TimerPrefsRepository.write(_prefKey, settings.toJson());
    await apply(settings);
  }
}
// #endregion
