// ─────────────────────────────────────────────────────────────
// 职责：签到模块独立的 Android 本地提醒初始化、授权与合并调度。
// 对外入口：CheckinNotifications 的授权查询、同步及启动按存储恢复。
// 取舍：使用已有通知插件与设备 IANA 时区；相同本地时间当天只一条通知，
//       归档不提醒，周次数目标每日提醒，不读其它模块、不取消计时通知。
//       非精确通知允许系统延迟；强行停止应用后的送达不作保证。
// ─────────────────────────────────────────────────────────────

import 'package:flutter_local_notifications/flutter_local_notifications.dart';

import 'dart:async';

import 'package:flutter_timezone/flutter_timezone.dart';
import 'package:timezone/timezone.dart' as tz;

import '../../platform/cold_entry_probe.dart';
import '../../platform/app_diagnostics.dart';
import '../../platform/notification_timezones.dart';
import 'checkin_reminder_plan.dart';
import 'checkin_repository.dart';

// #region 初始化与用户授权
/// 签到自己的调度边界；启动只恢复既有设置，权限仅在用户主动开启时申请。
class CheckinNotifications {
  CheckinNotifications._();

  // 与其它模块使用各自包装，通知身份区间隔离，不设置全局时区或点击回调。
  static final FlutterLocalNotificationsPlugin _plugin =
      FlutterLocalNotificationsPlugin();
  static Future<void>? _initializing;
  static Future<void> _queue = Future<void>.value();

  /// 并发复用初始化，失败后可重试，避免插件故障永久锁住提醒设置。
  static Future<void> init() => _initializing ??= _initialize().catchError((
    Object error,
    StackTrace stack,
  ) {
    _initializing = null;
    Error.throwWithStackTrace(error, stack);
  });

  // 先让插件可撤通知或查权限；没有要安排的提醒时不用解码时区库。
  // 通知图标用固定的单色小图标，不跟随可切换的桌面图标；资源不存在会让提醒安排失败。
  static Future<void> _initialize() async {
    await _plugin.initialize(
      settings: const InitializationSettings(
        android: AndroidInitializationSettings('@drawable/ic_stat_mingyp'),
      ),
    );
  }

  /// Android 专属能力在一个位置解析，签到业务无需了解平台插件类型。
  static AndroidFlutterLocalNotificationsPlugin? get _android => _plugin
      .resolvePlatformSpecificImplementation<
        AndroidFlutterLocalNotificationsPlugin
      >();

  /// 仅由编辑器主动开启提醒时调用；拒绝授权不改变已存的项目数据。
  static Future<bool> requestPermissionIfNeeded() async {
    await init();
    return await _android?.requestNotificationsPermission() ?? false;
  }

  /// 恢复页面时可查授权，向用户说明设置存在但系统可能不送达。
  static Future<bool> notificationsAllowed() async {
    await init();
    return await _android?.areNotificationsEnabled() ?? false;
  }
  // #endregion

  // #region 同时间合并与独立通知身份
  /// 首帧后的启动恢复，在排到执行时才读最新项目，不带一份预先缓存的启动快照。
  /// 和页面修改后的同步共用队列，避免后台恢复覆盖用户刚改好的提醒。
  static Future<void> restoreFromStorage() => _enqueue(() async {
    ColdEntryProbe.mark('checkin.queue.enter');
    final items = await ColdEntryProbe.measure(
      'checkin.storage',
      CheckinRepository.listItems,
    );
    await ColdEntryProbe.measure(
      'checkin.platform',
      () => _sync(_inputsFor(items)),
    );
  });

  /// 同步项目快照；串行执行防止快速编辑导致旧撤销操作覆盖新调度。
  /// 必须传全量项目（包括归档），规划器会排除归档与关闭提醒的项目。
  static Future<void> sync(List<CheckinItem> items) {
    final List<CheckinReminderInput> inputs = _inputsFor(items);
    return _enqueue(() => _sync(inputs));
  }

  // 页面已有快照时先冻结输入；启动恢复则从库读到后再冻结。
  static List<CheckinReminderInput> _inputsFor(List<CheckinItem> items) =>
      <CheckinReminderInput>[
        for (final CheckinItem item in items)
          CheckinReminderInput(
            name: item.name,
            schedule: item.schedule,
            minutes: item.reminderMinutes,
            archived: item.isArchived,
          ),
      ];

  /// 把一次通知操作排进串行队列，保证插件的调用顺序与调用方一致。
  ///
  /// 队列尾部吞掉异常，避免一次失败让后续所有操作都卡住；
  /// 具体错误仍由各自的 Future 交给调用方。
  static Future<void> _enqueue(Future<void> Function() task) {
    final Future<void> operation = _queue.then((_) => task());
    // 本次错误交还调用方显示；队尾吞掉已交付错误，让下次修改仍能重试。
    _queue = operation.catchError((Object _) {
      // 只记录固定同步失败代码，不把打卡名称或通知正文交给统一诊断。
      unawaited(AppDiagnostics.record('checkin', 'SCHEDULE_FAILED'));
    });
    return operation;
  }

  /// 核对已有计划，只撤销签到专属身份；禁用/改时间后不会留下旧重复提醒。
  static Future<void> _sync(List<CheckinReminderInput> inputs) async {
    await init();
    final List<CheckinReminderGroup> groups = planCheckinReminders(inputs);
    final Set<int> desired = groups
        .map((CheckinReminderGroup group) => group.notificationId)
        .toSet();
    final List<PendingNotificationRequest> pending = await _plugin
        .pendingNotificationRequests();
    for (final PendingNotificationRequest request in pending) {
      if (_isCheckinId(request.id) && !desired.contains(request.id)) {
        await _plugin.cancel(id: request.id);
      }
    }
    // 全部关闭时无需依赖时区插件，也能撤销旧计划。
    if (groups.isEmpty) return;
    final TimezoneInfo deviceZone = await FlutterTimezone.getLocalTimezone();
    // 只在确实要安排提醒时载入；和主引擎其他提醒共用同一份时区数据。
    ensureNotificationTimezones();
    final tz.Location location = tz.getLocation(deviceZone.identifier);
    final tz.TZDateTime now = tz.TZDateTime.now(location);
    for (final CheckinReminderGroup group in groups) {
      final String body = group.names.join('、');
      await _plugin.zonedSchedule(
        id: group.notificationId,
        title: '打卡提醒 · ${group.timeLabel}',
        body: body,
        scheduledDate: _nextOccurrence(group, now, location),
        notificationDetails: NotificationDetails(
          android: AndroidNotificationDetails(
            'checkin_reminders',
            '打卡提醒',
            channelDescription: '相同时间的打卡项目合并提醒，系统可延迟送达',
            importance: Importance.defaultImportance,
            priority: Priority.defaultPriority,
            category: AndroidNotificationCategory.reminder,
            // 展开后保留完整项目列表，普通通知行仍由系统自行截断。
            styleInformation: BigTextStyleInformation(body),
          ),
        ),
        androidScheduleMode: AndroidScheduleMode.inexactAllowWhileIdle,
        matchDateTimeComponents: DateTimeComponents.dayOfWeekAndTime,
        payload: 'checkin:${group.minutes}:${group.weekday}',
      );
    }
  }

  /// 身份范围和纯规划器一致，故无需枚举或取消其它模块的通知。
  static bool _isCheckinId(int id) => id >= 20000 && id <= 30079;

  /// 按设备本地年月日构造下一次周提醒，不用固定 24 小时跨越夏令时。
  static tz.TZDateTime _nextOccurrence(
    CheckinReminderGroup group,
    tz.TZDateTime now,
    tz.Location location,
  ) {
    final int offset = (group.weekday - now.weekday + 7) % 7;
    tz.TZDateTime next = tz.TZDateTime(
      location,
      now.year,
      now.month,
      now.day + offset,
      group.minutes ~/ 60,
      group.minutes % 60,
    );
    if (!next.isAfter(now)) {
      next = tz.TZDateTime(
        location,
        now.year,
        now.month,
        now.day + offset + 7,
        group.minutes ~/ 60,
        group.minutes % 60,
      );
    }
    return next;
  }
  // #endregion
}
