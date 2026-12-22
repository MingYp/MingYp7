// ─────────────────────────────────────────────────────────────
// 文件：lib/features/music/music_platform.dart
// 职责：音乐主界面对 Android 原生音乐宿主的唯一通道封装：连接、播放命令、
//       元数据检索、悬浮权限与通知权限。
// 对外入口：MusicPlatform.channel / attach / command / inspect / canOverlay /
//           requestOverlayPermission / showOverlay / hideOverlay /
//           notificationsAllowed / requestNotifications / openApp。
// 取舍：只做类型转换，不解释播放业务；真正的队列、MediaPlayer 和通知都在原生，
//       这样离开页面后播放不会被 Dart 状态销毁。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/services.dart';

import 'music_domain.dart';

/// 主界面与原生音乐宿主之间的固定通道名；悬浮引擎使用另一个通道。
class MusicPlatform {
  /// 私有构造，只暴露静态入口。
  MusicPlatform._();

  /// 主 Flutter 引擎的音乐通道；必须与 MusicHost.UI_CHANNEL 完全一致。
  static const MethodChannel channel = MethodChannel(
    'com.love.mingyp/music_ui',
  );

  /// 连接主界面并取回当前快照；原生不会因为 attach 就启动播放服务。
  static Future<Map<String, Object?>?> attach() async {
    final Object? reply = await channel.invokeMethod<Object?>('attach');
    return _asMap(reply);
  }

  /// 发送一条播放命令；返回命令执行后的状态快照，异步准备完成后的变化由事件推送。
  static Future<Map<String, Object?>?> command(
    Map<String, Object?> arguments,
  ) async {
    final Object? reply = await channel.invokeMethod<Object?>(
      'command',
      arguments,
    );
    return _asMap(reply);
  }

  /// 读取音频文件的内嵌标签与封面；原生只读文件，不修改原文件。
  static Future<Map<String, Object?>?> inspect(String path) async {
    final Object? reply = await channel.invokeMethod<Object?>('inspect', <
      String,
      Object?
    >{'path': path});
    return _asMap(reply);
  }

  /// 查询系统是否允许显示在其他应用上层；只读状态，不主动弹设置页。
  static Future<bool> canOverlay() async =>
      await channel.invokeMethod<bool>('canOverlay') ?? false;

  /// 打开系统悬浮窗授权页；返回后仍需重新查询 [canOverlay]。
  static Future<void> requestOverlayPermission() async {
    await channel.invokeMethod<void>('requestOverlayPermission');
  }

  /// 显示或更新悬浮窗样式与歌词行数；原生负责挂载窗口和独立 Flutter 引擎。
  static Future<void> showOverlay(
    MusicOverlayStyle style, {
    int lyricsLines = 2,
  }) async {
    await channel.invokeMethod<void>('showOverlay', <String, Object?>{
      'style': style.id,
      'lines': lyricsLines,
    });
  }

  /// 关闭悬浮窗；不会停止音乐播放。
  static Future<void> hideOverlay() async {
    await channel.invokeMethod<void>('hideOverlay');
  }

  /// 查询通知权限与通知总开关是否允许显示媒体控制。
  static Future<bool> notificationsAllowed() async =>
      await channel.invokeMethod<bool>('notificationsAllowed') ?? false;

  /// 请求通知权限；Android 13 以下或已授权时直接返回当前状态。
  static Future<bool> requestNotifications() async =>
      await channel.invokeMethod<bool>('requestNotifications') ?? false;

  /// 把应用带回前台并尽量打开音乐页；由原生处理任务栈。
  static Future<void> openApp() async {
    await channel.invokeMethod<void>('openApp');
  }

  /// 把原生 Map 安全转换为 `Map<String, Object?>`；类型不符时返回 null。
  static Map<String, Object?>? _asMap(Object? value) {
    // 通道可能返回 null，直接交给调用方表示「没有快照」。
    if (value == null) return null;
    // 只接受 Map，避免把列表或字符串误当成状态。
    if (value is! Map) return null;
    return value.cast<String, Object?>();
  }
}
