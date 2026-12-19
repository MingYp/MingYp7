// ─────────────────────────────────────────────────────────────
// 职责：本地图片系统选择、完整字节读取及平台解码检查；不持有页面状态。
// 对外入口：NotesImagesService.pickImage()、validateDecodable()。
// 取舍：沿用已有 file_picker 和 Flutter 解码器，不增加依赖/拍照/压缩；
//       原字节进入仓库暂存，只有显式保存才登记笔记所有权。
// ─────────────────────────────────────────────────────────────

import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:file_picker/file_picker.dart';

import 'notes_images_domain.dart';
import 'notes_repository.dart';

/// 图片文件副作用边界；格式筛选不是信任边界，选入和 ZIP 导出都须实际核对。
abstract final class NotesImagesService {
  /// 只选一张图并返回原始字节，不做暂存；供标注流程在合成后再统一登记。
  ///
  /// 用户取消时返回 null；读取或格式不支持时抛出中文错误，不返回半份内容。
  static Future<Uint8List?> pickImageBytes() async {
    final PlatformFile? file = await FilePicker.pickFile(
      dialogTitle: '选择要标注的图片',
      type: FileType.custom,
      allowedExtensions: const <String>['jpg', 'jpeg', 'png', 'webp', 'gif'],
    );
    // 用户取消即结束，不返回空字节冒充成功。
    if (file == null) return null;
    try {
      // 平台文件处理 SAF URI，不能把 content URI 当普通 File 路径。
      final Uint8List bytes = await file.readAsBytes();
      await validateDecodable(bytes);
      return bytes;
    } catch (error) { // 读取或格式不支持时明确报错
      throw StateError('“${file.name}”图片读取或格式不支持：$error');
    }
  }

  /// 一次选择一张已有图片；取消无副作用，读/解码失败不留下已登记的附件。
  static Future<NoteImage?> pickImage(NotesImageSession session) async {
    final PlatformFile? file = await FilePicker.pickFile(
      dialogTitle: '选择本地图片（原样保存私有副本）',
      type: FileType.custom,
      allowedExtensions: const <String>['jpg', 'jpeg', 'png', 'webp', 'gif'],
    );
    if (file == null) return null;
    try {
      // 平台文件处理 SAF URI，不能把 content URI 当普通 File 路径。
      final Uint8List bytes = await file.readAsBytes();
      await validateDecodable(bytes);
      return await NotesRepository.stageImage(session, bytes, file.name);
    } catch (error) {
      throw StateError('“${file.name}”图片读取或格式不支持，未插入：$error');
    }
  }

  // 按原比例只向下缩放，同时约束两边和像素数；极细长图片不能因短边目标被巨幅放大。
  static (int, int) _decodeSize(
    ui.ImageDescriptor descriptor,
    int maxWidth,
    int maxHeight,
    int maxPixels,
  ) {
    final int width = descriptor.width;
    final int height = descriptor.height;
    if (width <= 0 || height <= 0) throw const FormatException('图片尺寸无效');
    final double scale = math.min(
      1.0,
      math.min(
        math.min(maxWidth / width, maxHeight / height),
        math.sqrt(maxPixels / (width.toDouble() * height.toDouble())),
      ),
    );
    return (
      (width * scale).floor().clamp(1, maxWidth).toInt(),
      (height * scale).floor().clamp(1, maxHeight).toInt(),
    );
  }

  /// 先识别签名，再小比例核对首帧可解码；检查目标两边不超过 256，原字节不变。
  static Future<void> validateDecodable(Uint8List bytes) async {
    if (notesImageExtension(bytes) == null) {
      throw const FormatException('仅支持可解码的 JPEG、PNG、WebP、GIF 图片');
    }
    final ui.ImmutableBuffer buffer = await ui.ImmutableBuffer.fromUint8List(
      bytes,
    );
    try {
      final ui.ImageDescriptor descriptor = await ui.ImageDescriptor.encoded(
        buffer,
      );
      try {
        final (int, int) size = _decodeSize(descriptor, 256, 256, 256 * 256);
        final ui.Codec codec = await descriptor.instantiateCodec(
          targetWidth: size.$1,
          targetHeight: size.$2,
        );
        try {
          final ui.FrameInfo frame = await codec.getNextFrame();
          frame.image.dispose();
        } finally {
          codec.dispose();
        }
      } finally {
        descriptor.dispose();
      }
    } finally {
      buffer.dispose();
    }
  }

  /// 预览按视口物理宽/技术像素预算降采样，不是限制图片保存尺寸或张数。
  static Future<(int, int, double)> previewDecodeSize(
    Uint8List bytes, {
    required int viewportPixels,
  }) async {
    final ui.ImmutableBuffer buffer = await ui.ImmutableBuffer.fromUint8List(
      bytes,
    );
    try {
      final ui.ImageDescriptor descriptor = await ui.ImageDescriptor.encoded(
        buffer,
      );
      try {
        final (int, int) size = _decodeSize(
          descriptor,
          viewportPixels.clamp(1, 2048).toInt(),
          4096,
          4 * 1024 * 1024,
        );
        return (size.$1, size.$2, descriptor.width / descriptor.height);
      } finally {
        descriptor.dispose();
      }
    } finally {
      buffer.dispose();
    }
  }
}
