// ─────────────────────────────────────────────────────────────
// 文件：lib/features/timer/timer_notifications.dart
// 职责：倒计时与循环阶段通知初始化、前台权限请求、独立闹钟调度与取消。
// 对外入口：TimerNotifications；业务状态和悬浮交给独立计时引擎。
// 取舍：通知 id 按记录 id 派生，暂停或取消一个不会取消另一个；到期
//       循环阶段通知使用独立 id 段，取消当前阶段不会误撤其他会话；
//       保留精确闹钟提醒，但不
//       声称所有设备都允许锁屏全屏弹出，提醒权限未授予时计时仍可用。
// ─────────────────────────────────────────────────────────────

import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:timezone/timezone.dart' as tz;

import '../../platform/notification_timezones.dart';

// #region 通知边界
/// 倒计时通知包装；主引擎申请权限，后台计时引擎只调度和查询状态。
class TimerNotifications {
  TimerNotifications._();

  // 每个 Flutter 引擎初始化自己的插件实例；避免并发重复初始化。
  static final FlutterLocalNotificationsPlugin _plugin =
      FlutterLocalNotificationsPlugin();
  static Future<void>? _initializing;

  /// 初始化失败可重试；时区换算以绝对时间为准，不重新解释用户截止时刻。
  static Future<void> init() => _initializing ??= _initialize().catchError((
    Object error,
    StackTrace stack,
  ) {
    _initializing = null;
    Error.throwWithStackTrace(error, stack);
  });

  /// 初始化通知插件并建好渠道；此前已初始化过则直接复用。
  ///
  /// 通知图标固定用单色小图标，不跟随可切换的桌面图标：
  /// 引用不到的资源会让提醒安排直接失败。
  static Future<void> _initialize() async {
    // 沿用原有渠道，不升级第三方插件或改全局通知行为。
    // 通知图标用固定的单色小图标，不跟随可切换的桌面图标；资源不存在会让通知初始化失败。
    await _plugin.initialize(
      settings: const InitializationSettings(
        android: AndroidInitializationSettings('@drawable/ic_stat_mingyp'),
      ),
    );
  }

  static AndroidFlutterLocalNotificationsPlugin? get _android => _plugin
      .resolvePlatformSpecificImplementation<
        AndroidFlutterLocalNotificationsPlugin
      >();

  /// 此方法只从主 Activity 引擎调用，后台引擎没有 Activity 可弹权限框。
  static Future<bool> requestPermissionIfNeeded() async {
    await init();
    return await _android?.requestNotificationsPermission() ?? false;
  }

  /// 后台可查询通知授权，不在悬浮界面反复强行弹权限申请。
  static Future<bool> notificationsAllowed() async {
    await init();
    return await _android?.areNotificationsEnabled() ?? false;
  }

  // 与原生前台服务通知分段，数据库身份不因暂停或恢复而变更。
  static int _notificationId(int timerId) {
    if (timerId <= 0 || timerId > 2147383647) {
      throw ArgumentError('计时器通知身份超出 Android 范围');
    }
    return 100000 + timerId;
  }

  // 循环会话与单次倒计时共用插件，身份偏移分开避免相互取消。
  static int _cycleNotificationId(int cycleId) {
    if (cycleId <= 0 || cycleId > 2147383647) {
      throw ArgumentError('循环计时通知身份超出 Android 范围');
    }
    return 600000 + cycleId;
  }

  // 即时提醒单独占用一段 id，避免 show 覆盖同一会话已安排的下阶段通知。
  static int _cycleNoticeId(int cycleId) =>
      _cycleNotificationId(cycleId) + 100000;

  /// 调度这一项的到点提醒；重复恢复调度只替换自身，不覆盖其他倒计时。
  static Future<void> scheduleAt(
    DateTime when,
    String title, {
    required int timerId,
  }) async {
    await init();
    // 仅调度需要时区数据，查权限或撤通知都不需要在页面启动时预热。
    ensureNotificationTimezones();
    const AndroidNotificationDetails android = AndroidNotificationDetails(
      'timer_alarms',
      '计时器提醒',
      channelDescription: '倒计时到点提醒',
      importance: Importance.max,
      priority: Priority.max,
      // 提醒是警报类通知；不把系统不一定允许的全屏跳转作为计时前提。
      category: AndroidNotificationCategory.alarm,
    );
    await _plugin.zonedSchedule(
      id: _notificationId(timerId),
      title: '计时结束',
      body: title,
      scheduledDate: tz.TZDateTime.from(when, tz.local),
      notificationDetails: const NotificationDetails(android: android),
      androidScheduleMode: AndroidScheduleMode.exactAllowWhileIdle,
    );
  }

  /// 调度循环阶段到点提醒；标题包含阶段名，通知里能分辨处于哪一段。
  static Future<void> scheduleCycleAt(
    DateTime when,
    String title, {
    required int cycleId,
  }) async {
    await init();
    // 与倒计时共享渠道和精确提醒模式，不新增系统权限或静音行为。
    ensureNotificationTimezones();
    const AndroidNotificationDetails android = AndroidNotificationDetails(
      'timer_alarms',
      '计时器提醒',
      channelDescription: '倒计时到点提醒',
      importance: Importance.max,
      priority: Priority.max,
      category: AndroidNotificationCategory.alarm,
    );
    await _plugin.zonedSchedule(
      id: _cycleNotificationId(cycleId),
      title: '阶段结束',
      body: title,
      scheduledDate: tz.TZDateTime.from(when, tz.local),
      notificationDetails: const NotificationDetails(android: android),
      androidScheduleMode: AndroidScheduleMode.exactAllowWhileIdle,
    );
  }

  /// 暂停、阶段切换或取消循环时只撤该会话的阶段提醒。
  static Future<void> cancelCycle({required int cycleId}) async {
    await init();
    await _plugin.cancel(id: _cycleNotificationId(cycleId));
  }

  /// 阶段结束或全部完成时立即显示一次提醒，不安排新的未来通知。
  ///
  /// 后台到点推进阶段时用本方法告知用户，不与下一阶段的计划提醒混淆。
  static Future<void> showCycleNotice({
    required int cycleId,
    required String title,
    required String body,
  }) async {
    await init();
    const AndroidNotificationDetails android = AndroidNotificationDetails(
      'timer_alarms',
      '计时器提醒',
      channelDescription: '倒计时到点提醒',
      importance: Importance.max,
      priority: Priority.max,
      category: AndroidNotificationCategory.alarm,
    );
    await _plugin.show(
      id: _cycleNoticeId(cycleId),
      title: title,
      body: body,
      notificationDetails: const NotificationDetails(android: android),
    );
  }

  /// 暂停或取消只针对一条记录，不取消已送达的其他通知。
  static Future<void> cancel({required int timerId}) async {
    await init();
    await _plugin.cancel(id: _notificationId(timerId));
  }

  /// 首次恢复时撤销旧版本共享的 1001 调度，再逐项建立独立提醒。
  static Future<void> cancelLegacySchedule() async {
    await init();
    await _plugin.cancel(id: 1001);
  }
}
// #endregion
