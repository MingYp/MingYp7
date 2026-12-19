// ─────────────────────────────────────────────────────────────
// 文件：lib/features/timer/focus_sound_service.dart
// 职责：专注背景音（白噪音）播放的 Dart 边界：调用原生合成通道，支持开始/停止/音量/状态查询。
// 对外入口：FocusSoundService、FocusSoundKind。
// 取舍：声音由原生实时合成，不打包音频资源也不联网；不申请录音权限；
//       页面离开时由调用方显式停止，避免声音在后台无人察觉地继续。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/services.dart';

// #region 声音类型
/// 可选的专注背景音类型；对应原生合成算法。
enum FocusSoundKind {
  /// 雨声：低通白噪叠加缓慢起伏的雨滴包络。
  rain('雨声', 'rain'),

  /// 咖啡馆声：更慢的棕噪，接近嘈杂人声的底噪。
  cafe('咖啡馆声', 'cafe'),

  /// 海浪声：周期性起伏的棕噪，模拟潮起潮落。
  ocean('海浪声', 'ocean'),

  /// 纯白噪音：均匀白噪声样本。
  white('白噪音', 'white');

  const FocusSoundKind(this.label, this.id);

  /// 界面显示的中文名。
  final String label;

  /// 传给原生的声音标识。
  final String id;
}
// #endregion

// #region 播放服务
/// 专注背景音的 Dart 调用边界。
abstract final class FocusSoundService {
  static const MethodChannel _channel = MethodChannel(
    'com.love.mingyp/focus_sound',
  );

  /// 开始播放指定背景音；音量取 0..1。
  static Future<void> start(FocusSoundKind kind, {double volume = 0.6}) async {
    await _channel.invokeMethod<void>('start', <String, Object?>{
      'sound': kind.id,
      'volume': volume,
    });
  }

  /// 停止播放；未在播放时也安全返回。
  static Future<void> stop() => _channel.invokeMethod<void>('stop');

  /// 调整音量（0..1），不改变当前播放的声音。
  static Future<void> setVolume(double volume) =>
      _channel.invokeMethod<void>('volume', <String, Object?>{
        'volume': volume,
      });

  /// 查询当前播放状态；通道不可用时返回 null（界面按未播放处理）。
  static Future<({FocusSoundKind? kind, double volume})?> status() async {
    try {
      final Map<Object?, Object?>? raw =
          await _channel.invokeMapMethod<Object?, Object?>('status');
      if (raw == null) return null;
      final Object? sound = raw['sound'];
      final Object? volume = raw['volume'];
      // 声音标识未知时按未播放处理，避免界面显示不存在的音效。
      FocusSoundKind? kind;
      for (final FocusSoundKind item in FocusSoundKind.values) {
        if (item.id == sound) kind = item;
      }
      final double gain = volume is num ? volume.toDouble() : 0.6;
      return (kind: kind, volume: gain);
    } catch (_) {
      // 非 Android 或通道未注册时返回 null，不影响其它功能。
      return null;
    }
  }
}
// #endregion
