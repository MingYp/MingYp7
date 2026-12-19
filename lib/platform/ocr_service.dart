// ─────────────────────────────────────────────────────────────
// 文件：lib/platform/ocr_service.dart
// 职责：本地图片文字识别的 Dart 边界：把图片字节交给原生 OCR 引擎，取回识别文本。
// 对外入口：OcrService、OcrResult。
// 取舍：识别完全在设备上完成，图片与文字都不上传；只返回文本，不在这里做业务解析；
//       通道不可用时抛出明确错误，由调用方决定如何提示用户。
// ─────────────────────────────────────────────────────────────

import 'dart:typed_data';

import 'package:flutter/services.dart';

// #region 识别结果
/// 一次图片识别的结果：整段文本与逐行文本。
class OcrResult {
  /// 构造：text 为整段识别文本，lines 为去掉空行后的逐行文本。
  const OcrResult({required this.text, required this.lines});

  /// 整段识别文本。
  final String text;

  /// 逐行识别文本（已去掉空行与首尾空白）。
  final List<String> lines;

  /// 从原生 Map 还原结果；结构不符时返回 null。
  static OcrResult? fromPlatform(Object? raw) {
    // 原生只传 Map，其它类型视为无效。
    if (raw is! Map) return null;
    final Object? text = raw['text'];
    final Object? lines = raw['lines'];
    // 文本字段必须是字符串。
    if (text is! String) return null;
    final List<String> parsed = <String>[];
    // 逐行结果必须是列表；非列表时按空列表处理。
    if (lines is List) {
      for (final Object? line in lines) {
        // 只接受字符串行，忽略异常项。
        if (line is String && line.trim().isNotEmpty) parsed.add(line);
      }
    }
    return OcrResult(text: text, lines: List<String>.unmodifiable(parsed));
  }
}
// #endregion

// #region OCR 服务
/// 本地 OCR 服务。
abstract final class OcrService {
  static const MethodChannel _channel = MethodChannel(
    'com.love.mingyp/ocr',
  );

  /// 识别一张图片；返回识别文本，失败时抛出带中文原因的异常。
  static Future<OcrResult> recognize(Uint8List bytes) async {
    // 空图片没有可识别内容，直接拒绝。
    if (bytes.isEmpty) throw const FormatException('图片内容为空');
    final Object? raw = await _channel.invokeMethod<Object?>(
      'recognize',
      <String, Object?>{'bytes': bytes},
    );
    final OcrResult? result = OcrResult.fromPlatform(raw);
    // 解析不出结果时明确报错，不用空文本冒充成功。
    if (result == null) throw StateError('识别服务没有返回可用结果');
    return result;
  }
}
// #endregion
