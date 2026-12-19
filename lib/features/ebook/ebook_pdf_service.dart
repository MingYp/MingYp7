// ─────────────────────────────────────────────────────────────
// 文件：lib/features/ebook/ebook_pdf_service.dart
// 职责：PDF 阅读的 Dart 边界：调用原生 PdfRenderer 打开本地 PDF、逐页渲染成 PNG 字节。
// 对外入口：PdfRenderService。
// 取舍：只按字节传入 PDF，不把路径交给原生；渲染结果在 Dart 侧缓存少量页，
//       避免翻页时重复渲染同一页；关闭时显式释放原生渲染器。
// ─────────────────────────────────────────────────────────────

import 'dart:typed_data';

import 'package:flutter/services.dart';

// #region PDF 渲染服务
/// PDF 渲染服务：把本地 PDF 转成可翻阅的页图。
abstract final class PdfRenderService {
  static const MethodChannel _channel = MethodChannel(
    'com.love.mingyp/pdf_render',
  );

  /// 打开 PDF 并返回总页数；文件损坏或非 PDF 时抛出中文错误。
  static Future<int> open(Uint8List bytes) async {
    final int? pages = await _channel.invokeMethod<int>('open', <String, Object?>{
      'bytes': bytes,
    });
    // 页数缺失说明原生未返回有效结果，不能当成空文档继续。
    if (pages == null || pages <= 0) throw StateError('PDF 没有可显示的页面');
    return pages;
  }

  /// 渲染指定页为 PNG 字节；width 为目标宽度（像素）。
  static Future<Uint8List> renderPage(int index, {int width = 1200}) async {
    final Uint8List? bytes = await _channel.invokeMethod<Uint8List>(
      'renderPage',
      <String, Object?>{'index': index, 'width': width},
    );
    // 渲染失败时明确报错，不用空图冒充成功。
    if (bytes == null || bytes.isEmpty) throw StateError('PDF 页面渲染失败');
    return bytes;
  }

  /// 关闭原生渲染器并删除临时副本；未打开时也安全返回。
  static Future<void> close() async {
    try {
      await _channel.invokeMethod<void>('close');
    } catch (_) {
      // 通道不可用时忽略，避免离开页面时报错。
    }
  }
}
// #endregion
