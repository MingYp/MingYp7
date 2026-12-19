// ─────────────────────────────────────────────────────────────
// 文件：lib/features/notes/notes_reminder_service.dart
// 职责：笔记提醒的本地通知边界：初始化插件、申请权限、安排与取消通知（身份 40000～49999）。
// 对外入口：NotesReminderService。
// 取舍：复用已有 flutter_local_notifications 与设备 IANA 时区；使用非精确调度避免额外精确闹钟权限，
//       同一提醒主键固定映射一个通知身份，重排只替换自身；不触碰打卡/计时/就寝通知。
// ─────────────────────────────────────────────────────────────

import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_timezone/flutter_timezone.dart';
import 'package:timezone/timezone.dart' as tz;

import '../../platform/notification_timezones.dart';
import 'notes_reminders_domain.dart';

/// 笔记提醒的本地通知入口。
abstract final class NotesReminderService {
  // 笔记提醒专用通知身份区间，避开打卡(20000～30079)、就寝(31000)、计时(100000+)。
  static const int _baseId = 40000;
  static const int _maxIdOffset = 9999;
  static final FlutterLocalNotificationsPlugin _plugin =
      FlutterLocalNotificationsPlugin();
  static Future<void>? _initializing;

  /// 并发复用初始化；失败清除缓存允许重试，避免插件故障永久锁死提醒。
  static Future<void> _ensureInitialized() async {
    final Future<void> opening = _initializing ??= _plugin.initialize(
      settings: const InitializationSettings(
        android: AndroidInitializationSettings('@drawable/ic_stat_mingyp'),
      ),
    );
    // 初始化失败时清掉缓存，允许用户稍后重试。
    try {
      await opening;
    } catch (_) {
      _initializing = null;
      rethrow;
    }
  }

  /// 只在用户主动添加提醒时申请系统通知权限；拒绝不影响已保存的提醒记录。
  static Future<bool> requestPermissionIfNeeded() async {
    await _ensureInitialized();
    final AndroidFlutterLocalNotificationsPlugin? android = _plugin
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >();
    return await android?.requestNotificationsPermission() ?? false;
  }

  /// 把提醒主键映射到本模块通知身份；越界时拒绝，避免覆盖其他模块通知。
  static int _notificationId(int reminderId) {
    // 主键必须为正且偏移在区间内，否则不安排通知。
    if (reminderId <= 0 || reminderId > _maxIdOffset) {
      throw ArgumentError('笔记提醒身份超出可用范围');
    }
    return _baseId + reminderId;
  }

  /// 为一条已保存的提醒安排通知；触发时刻已过去时只保留记录不补发通知。
  static Future<void> schedule(
    NoteReminder reminder, {
    required String noteTitle,
  }) async {
    final int? id = reminder.id;
    // 未落库的提醒没有稳定身份，无法安排可撤销的通知。
    if (id == null) return;
    final DateTime now = DateTime.now();
    // 已过期的提醒不应在保存后立刻弹窗，跳过调度即可。
    if (!reminder.dueAt.isAfter(now)) return;
    await _ensureInitialized();
    ensureNotificationTimezones();
    final TimezoneInfo info = await FlutterTimezone.getLocalTimezone();
    final tz.Location location = tz.getLocation(info.identifier);
    final String title = noteTitle.trim().isEmpty ? '笔记提醒' : noteTitle.trim();
    final String body = reminder.kind == NoteReminderKind.review
        ? '该复习这篇笔记了：$title'
        : '到时间查看这篇笔记：$title';
    await _plugin.zonedSchedule(
      id: _notificationId(id),
      title: reminder.kind.label,
      body: body,
      scheduledDate: tz.TZDateTime.from(reminder.dueAt, location),
      notificationDetails: const NotificationDetails(
        android: AndroidNotificationDetails(
          'note_reminders',
          '笔记提醒',
          channelDescription: '笔记到点提醒与间隔复习提醒，系统可能延迟送达',
          importance: Importance.defaultImportance,
          priority: Priority.defaultPriority,
          category: AndroidNotificationCategory.reminder,
        ),
      ),
      androidScheduleMode: AndroidScheduleMode.inexactAllowWhileIdle,
    );
  }

  /// 取消一条提醒对应的待触发通知；记录不存在时取消一个空身份也不影响其他通知。
  static Future<void> cancel(int reminderId) async {
    await _ensureInitialized();
    await _plugin.cancel(id: _notificationId(reminderId));
  }

  /// 清除笔记模块遗留的全部待触发通知（只取消 40000～49999 区间）。
  static Future<void> cancelAllPending() async {
    await _ensureInitialized();
    final List<PendingNotificationRequest> pending = await _plugin
        .pendingNotificationRequests();
    // 只处理本模块身份区间的通知，不碰其他模块的提醒。
    for (final PendingNotificationRequest request in pending) {
      // 身份落在本模块区间才取消，避免误取消打卡/计时/就寝通知。
      if (request.id >= _baseId && request.id <= _baseId + _maxIdOffset) {
        await _plugin.cancel(id: request.id);
      }
    }
  }
}
