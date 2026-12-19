// ─────────────────────────────────────────────────────────────
// 职责：后台 Dart 到 Android 系统 TTS/焦点/通知宿主的有界平台桥。
// 对外入口：EbookSpeechPlatform；只能独立朗读引擎调用，不申请权限或创建主 UI。
// 取舍：正文、章节、位置都由 controller 决定，平台只接收完整文本和显式 token。
//       每个原生 Future 有超时，服务失败不能让启动或停止永久等待。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/services.dart';

import 'ebook_features.dart';

// #region 独立引擎平台能力
/// 只包装系统能力，不解释任何书籍数据或通知动作。
class EbookSpeechPlatform {
  /// 固定通道只属于独立后台引擎，避免把主 UI 的 handler 覆盖掉。
  static const MethodChannel channel = MethodChannel(
    'com.love.mingyp/ebook_speech_backend',
  );
  static const Duration _timeout = Duration(seconds: 12);

  /// 初始化系统 TTS 并读取最大 UTF16 输入长度；FGS 已由 native 提前显示。
  Future<int> initialize() async {
    final Map<Object?, Object?>? result = await channel
        .invokeMapMethod<Object?, Object?>('initialize')
        .timeout(_timeout);
    final Object? maximum = result?['maxInputLength'];
    if (maximum is! num || maximum.toInt() < 2) {
      // 系统没给有效上限时不能盲目分块，低于 2 连单字都无法发送。
      throw StateError('系统语音没有提供有效输入上限');
    }
    return maximum.toInt();
  }

  /// 只查询当前 TTS 已安装的离线声音，不以网络语音静默兜底。
  Future<List<EbookSpeechVoice>> voices() async {
    final List<Object?>? result = await channel
        .invokeListMethod<Object?>('voices')
        .timeout(_timeout);
    return List<EbookSpeechVoice>.unmodifiable(
      (result ?? <Object?>[]).map(
        (Object? row) =>
            EbookSpeechVoice.fromMap((row as Map).cast<Object?, Object?>()),
      ),
    );
  }

  /// 发声前明确设置离线 Voice 和语速，setVoice 失败会直接成为中文错误。
  Future<String> configure({required double rate, String? voiceId}) async {
    final String? result = await channel
        .invokeMethod<String>('configure', <String, Object?>{
          'rate': rate,
          'voiceId': voiceId,
        })
        .timeout(_timeout);
    if (result == null || result.isEmpty) throw StateError('系统未选择可用离线声音');
    return result;
  }

  /// 每次 utterance 都携帶 Dart token，所有 range/done/error 回调必须以它排除迟到事件。
  Future<void> speak({
    required String token,
    required String text,
    required double rate,
    required String voiceId,
  }) => channel
      .invokeMethod<void>('speak', <String, Object?>{
        'token': token,
        'text': text,
        'rate': rate,
        'voiceId': voiceId,
      })
      .timeout(_timeout);

  /// 同步请求系统停止发声并释放焦点/唤醒锁；paused 通知不因此被移除。
  Future<void> stopTts() =>
      channel.invokeMethod<void>('stopTts').timeout(_timeout);

  /// 原样发布业务快照与排序元信息；序号不是位置 lease，native 不保存正文或 SQLite。
  Future<void> publish(
    EbookSpeechState state, {
    required String engineToken,
    required int snapshotVersion,
  }) => channel
      .invokeMethod<void>('publish', <String, Object?>{
        ...state.toMessage(),
        'speechEngine': engineToken,
        'speechSnapshotVersion': snapshotVersion,
      })
      .timeout(_timeout);
}
// #endregion
