// ─────────────────────────────────────────────────────────────
// 职责：独立朗读 FlutterEngine 的无界面入口与消息分发，不初始化其它工具。
// 对外入口：runEbookSpeechService，由 main.dart 的保留入口调用。
// 取舍：仅 WidgetsBinding + handler + 后台 Dart 业务，没有 runApp/第二套工具箱。
//       先装 handler 再 ready；启动失败明确告知 native 清 FGS，不能永久等候。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'ebook_speech_controller.dart';
import 'ebook_speech_platform.dart';

// #region 独立后台入口
/// 原生只在合法前台用户动作后启动此入口，进程重启不会恢复旧会话。
Future<void> runEbookSpeechService() async {
  WidgetsFlutterBinding.ensureInitialized();
  final EbookSpeechController controller = EbookSpeechController();
  EbookSpeechPlatform.channel.setMethodCallHandler((MethodCall call) async {
    // 命令与 TTS 事件分两条通路：前者回传状态快照，后者只消费事件不回值。
    switch (call.method) {
      case 'command':
        return controller.command(
          (call.arguments as Map).cast<Object?, Object?>(),
        );
      // TTS 回调由控制器按 token 核对后更新状态，避免迟到事件推进当前段。
      case 'ttsEvent':
        return controller.handleTtsEvent(
          (call.arguments as Map).cast<Object?, Object?>(),
        );
      case 'shutdown':
        // 系统结束或超时也要停止/保存/关闭本引擎连接，不创建新的后台任务。
        return controller.shutdown();
      default:
        throw MissingPluginException('未知后台朗读方法：${call.method}');
    }
  });
  try {
    await controller.initialize();
    await EbookSpeechPlatform.channel
        .invokeMethod<void>('ready')
        .timeout(const Duration(seconds: 12));
  } catch (error) {
    try {
      await controller.shutdown();
    } catch (_) {
      // native 仍会有界销毁失败引擎，不能因为清理异常吞掉原始启动错误。
    }
    await EbookSpeechPlatform.channel
        .invokeMethod<void>('startupFailed', <String, Object?>{
          'message': '离线朗读服务准备失败：$error',
        })
        .timeout(const Duration(seconds: 12));
  }
}
// #endregion
