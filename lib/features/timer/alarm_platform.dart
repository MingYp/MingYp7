// ─────────────────────────────────────────────────────────────
// 职责：闹钟主界面/后台 worker 到 Android 的独立平台边界。
// 对外入口：AlarmPlatform；只传已算好的绝对时间，不让原生解释重复周期。
// 取舍：与计时悬浮、签到通知通道隔离；权限仅由用户动作申请，调用有界超时，
//       打开设置不视为授权，锁屏权限不是普通响铃调度的必需条件。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_timezone/flutter_timezone.dart';
import 'package:timezone/timezone.dart' as tz;

import '../../platform/notification_timezones.dart';
import 'alarm_domain.dart';

// #region 当前时钟与时区边界
/// 一次操作的时钟/时区快照，规则层只接收它的值和解析回调，不读取全局时钟。
class AlarmClockContext {
  AlarmClockContext._(this.now, this.resolve);

  /// 已表达设备当地年月日的绝对当前时刻。
  final DateTime now;

  /// 将当地时分解析为绝对时刻，使用时区数据库的标准夏令时规则。
  final AlarmLocalTimeResolver resolve;

  /// 每次操作查询当前设备时区，校时/时区变化后不沿用旧偏移。
  static Future<AlarmClockContext> current() async {
    final TimezoneInfo info = await FlutterTimezone.getLocalTimezone();
    // 主引擎各提醒复用同一份数据；闹钟 worker 则按需载入自己 isolate 的那份。
    ensureNotificationTimezones();
    final tz.Location location = tz.getLocation(info.identifier);
    return AlarmClockContext._(
      tz.TZDateTime.now(location),
      (int year, int month, int day, int hour, int minute) =>
          tz.TZDateTime(location, year, month, day, hour, minute),
    );
  }

  /// 关闭/删除不依赖设备时区插件，避免时区查询失败反而阻止用户停止闹钟。
  static AlarmClockContext utcNow() => AlarmClockContext._(
    DateTime.now().toUtc(),
    (int year, int month, int day, int hour, int minute) =>
        DateTime.utc(year, month, day, hour, minute),
  );
}
// #endregion

// #region 主/后台共用的系统能力
/// 同一 APK 中各引擎使用各自通道实例，原生以持久版本协调完整计划。
class AlarmPlatform {
  AlarmPlatform._();

  /// 原生负责调度/音频与锁屏，周期和十分钟目标不通过此边界重新计算。
  static const MethodChannel channel = MethodChannel(
    'com.love.mingyp/alarm_platform',
  );
  static const Duration _timeout = Duration(seconds: 15);

  /// 当前真实响铃名单变化由控制器接收，不通过 DB 猜测声音是否正在播放。
  static void Function(List<AlarmRinging>)? onRingingChanged;

  /// 用户点通知/系统全屏通知后的导航意图，控制器负责等根 Navigator 挂载。
  static void Function()? onOpenAlarm;

  /// 仅主引擎连接事件；worker 不调用 attach，不订阅窗口或重复导航。
  static Future<Map<Object?, Object?>> attach() async {
    channel.setMethodCallHandler((MethodCall call) async {
      switch (call.method) {
        case 'ringingChanged':
    onRingingChanged?.call(parseRinging(call.arguments));
    // 主应用要打开闹钟页：由根组件回调统一导航，平台层不持有 Navigator。
    case 'openAlarm':
          onOpenAlarm?.call();
        default:
          throw MissingPluginException('未知闹钟主界面事件：${call.method}');
      }
    });
    final Map<Object?, Object?>? value = await channel
        .invokeMapMethod<Object?, Object?>('attach')
        .timeout(_timeout);
    if (value == null) throw StateError('闹钟平台未返回连接状态');
    return value;
  }

  /// 读取真实 Android 状态，不会自动弹权限框或打开设置。
  static Future<AlarmPermissions> status() async {
    final Map<Object?, Object?>? map = await channel
        .invokeMapMethod<Object?, Object?>('status')
        .timeout(_timeout);
    if (map == null) throw StateError('闹钟平台未返回权限状态');
    return AlarmPermissions.fromMap(map);
  }

  /// 同步完整一致计划，返回平台警告；较旧快照由 Android 忽略而非覆盖新配置。
  static Future<String?> sync(AlarmSnapshot snapshot) async {
    final Map<Object?, Object?>? map = await channel
        .invokeMapMethod<Object?, Object?>('sync', snapshot.toMessage())
        .timeout(_timeout);
    return map?['warning'] as String?;
  }

  /// 列出系统闹铃铃声（标题 + content URI）；系统不可用时返回空列表。
  ///
  /// 只读系统铃声库，不申请权限也不修改系统设置；用户选中的 URI 存入闹钟配置。
  static Future<List<({String title, String uri})>> listRingtones() async {
    final List<Object?>? raw = await channel
        .invokeListMethod<Object?>('listRingtones')
        .timeout(_timeout);
    final List<({String title, String uri})> result = <({String title, String uri})>[];
    // 逐项读取标题与 URI；类型不对的条目跳过，不影响其余铃声。
    for (final Object? item in raw ?? const <Object?>[]) {
      if (item is! Map) continue; // 类型不对的铃声条目跳过
      final Object? title = item['title'];
      final Object? uri = item['uri'];
      // 标题或 URI 缺失的条目无法用于选择，跳过。
      if (title is! String || uri is! String || uri.isEmpty) continue;
      result.add((title: title, uri: uri));
    }
    return List<({String title, String uri})>.unmodifiable(result);
  }

  /// 正在响铃的状态独立于配置开关，单次关闭后仍可停止/稍后本次响铃。
  static Future<List<AlarmRinging>> ringing() async => parseRinging(
    await channel.invokeListMethod<Object?>('ringing').timeout(_timeout),
  );

  /// 只在用户明确开启/保存启用项目时申请通知；系统拒绝不会默默替用户开启。
  static Future<bool> requestNotifications() async {
    final AndroidFlutterLocalNotificationsPlugin? android =
        FlutterLocalNotificationsPlugin()
            .resolvePlatformSpecificImplementation<
              AndroidFlutterLocalNotificationsPlugin
            >();
    return await android?.requestNotificationsPermission().timeout(_timeout) ??
        false;
  }

  /// 打开精确闹钟授权页，返回值不表示已经授权，用户回来后需要再次确认操作。
  static Future<void> openExactSettings() =>
      channel.invokeMethod<void>('openExactSettings').timeout(_timeout);

  /// 锁屏全屏能力只由用户按钮申请，不阻止已授权的声音和通知提醒。
  static Future<void> openFullScreenSettings() =>
      channel.invokeMethod<void>('openFullScreenSettings').timeout(_timeout);

  /// 原生立即停止当前名单的声音并把动作交 worker，稍后时刻仍由 Dart 计算。
  static Future<void> controlRinging(String action) => channel
      .invokeMethod<void>('controlRinging', <String, Object?>{'action': action})
      .timeout(_timeout);

  /// 完整响铃帧显示后才允许原生移除黑色保护层，不让旧笔记/账本过渡画面暴露。
  static Future<void> ringingViewReady() =>
      channel.invokeMethod<void>('ringingViewReady').timeout(_timeout);

  /// 离开响铃内容时撤销整个工具箱的锁屏展示资格，不让其他工具继承该能力。
  static Future<void> ringingViewHidden() =>
      channel.invokeMethod<void>('ringingViewHidden').timeout(_timeout);

  /// 活跃响铃期间只在系统已解锁后允许返回其它工具，不请求或绕过系统解锁。
  static Future<bool> canLeaveRinging() async =>
      await channel.invokeMethod<bool>('canLeaveRinging').timeout(_timeout) ??
      false;

  /// 标准通道列表转只读名单，缺失列表只表示没有当前响铃。
  static List<AlarmRinging> parseRinging(Object? value) =>
      List<AlarmRinging>.unmodifiable(<AlarmRinging>[
        for (final Object? row in value as List? ?? <Object?>[])
          AlarmRinging.fromMap((row as Map).cast<Object?, Object?>()),
      ]);
}
// #endregion
