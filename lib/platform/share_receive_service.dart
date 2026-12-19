// ─────────────────────────────────────────────────────────────
// 文件：lib/platform/share_receive_service.dart
// 职责：系统分享接收的 Dart 边界：读取冷启动缓存内容、监听暖启动 sharedText 事件并交给应用壳保存。
// 对外入口：SharedReceiveContent、ShareReceiveService.attach、ShareReceiveService.consumePending。
// 取舍：只接收原生已校验的纯文本或图片临时副本路径；本层不直接写数据库、不申请权限；
//       原生失败/通道不可用（如桌面运行）时静默返回 null，不阻断应用启动。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/services.dart';

// #region 分享内容
/// 系统分享接收内容：文字（kind=text）或图片临时文件路径（kind=image）。
class SharedReceiveContent {
  /// 构造：文字分享设 [text]，图片分享设 [path]；缺失对应字段时为 null。
  const SharedReceiveContent({required this.kind, this.text, this.path});

  /// 内容类型：'text' 或 'image'。
  final String kind;

  /// 文字分享内容。
  final String? text;

  /// 图片分享的缓存临时文件绝对路径。
  final String? path;

  /// 从原生 Map 还原分享内容；非法参数返回 null。
  static SharedReceiveContent? fromPlatform(Object? raw) {
    // 原生只传 Map，其他类型视为无效。
    if (raw is! Map) return null;
    final Object? kind = raw['kind'];
    if (kind == 'text') {
      final Object? text = raw['text'];
      // 文字内容必须是非空字符串。
      final String clean = text is String ? text.trim() : '';
      return clean.isEmpty ? null : SharedReceiveContent(kind: 'text', text: clean);
    }
    if (kind == 'image') {
      final Object? path = raw['path'];
      // 图片路径必须为非空字符串。
      return path is String && path.trim().isNotEmpty
          ? SharedReceiveContent(kind: 'image', path: path.trim())
          : null;
    }
    return null;
  }
}
// #endregion

// #region 分享接收服务
/// 系统分享内容接收入口。
abstract final class ShareReceiveService {
  static const MethodChannel _channel = MethodChannel(
    'com.love.mingyp/share_receive',
  );
  static bool _attached = false;

  /// 注册暖启动回调（原生收到新分享时调用）；重复调用只保留第一次注册的回调。
  static void attach(Future<void> Function(SharedReceiveContent content) onContent) {
    // 通道只挂一次处理器，避免配置重建后出现重复回调。
    if (_attached) return;
    _attached = true;
    _channel.setMethodCallHandler((MethodCall call) async {
      // 只处理 sharedText 事件；地图参数解析失败时忽略本次分享。
      if (call.method == 'sharedText') {
        final SharedReceiveContent? content = SharedReceiveContent.fromPlatform(
          call.arguments,
        );
        if (content != null) await onContent(content);
      }
      return null;
    });
  }

  /// 读取并清空原生缓存中的冷启动分享内容；没有或通道不可用时返回 null。
  static Future<SharedReceiveContent?> consumePending() async {
    try {
      final Object? raw = await _channel.invokeMethod<Object?>('consumeSharedText');
      return SharedReceiveContent.fromPlatform(raw);
    } catch (_) {
      // 非 Android 或通道未注册时不抛出，应用正常启动。
      return null;
    }
  }
}
// #endregion
