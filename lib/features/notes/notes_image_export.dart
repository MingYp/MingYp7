// 职责：冻结已保存笔记的Markdown及实际图片，交给通用长图保存器；入口showNoteImageExport。
// 取舍：图片全部读取/解码成功后才允许导出，不用缺图占位假报完整图片，不修改笔记和历史。
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown/flutter_markdown.dart';
import 'package:markdown/markdown.dart' as md;

import '../../theme/app_document_image_export.dart';
import 'notes_images_domain.dart';
import 'notes_images_service.dart';
import 'notes_repository.dart';

/// 从仓库重新取得完整正文，不导出列表摘要或隐式提交正在编辑的草稿。
Future<void> showNoteImageExport(
  BuildContext context,
  int noteId, {
  bool includeDeleted = false,
}) => showDocumentImageExport(
  context,
  prepare: () => _prepare(noteId, includeDeleted),
);

/// 显式导出时加载原文引用的网络图，限流并设超时，失败停止整篇而不漏图。
Future<Uint8List> _networkImage(Uri uri) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 30);
  // 网络超时、HTTP失败和字节超限统一拒绝，避免缺图仍宣称完整导出。
  try {
    final request = await client
        .getUrl(uri)
        .timeout(const Duration(seconds: 30));
    final response = await request.close().timeout(const Duration(seconds: 30));
    // 错误响应不能作为图片或空占位计入完整长图。
    if (response.statusCode < 200 || response.statusCode >= 300)
      throw StateError('网络图片HTTP ${response.statusCode}');
    final data = BytesBuilder(copy: false);
    // 流式计数，异常大响应在读取途中停止，避免一次无上限下载占满内存。
    await for (final part in response.timeout(const Duration(seconds: 30))) {
      // 这是导出准备的内存预算，不改变原图或笔记可保存大小。
      if (data.length + part.length > 32 * 1024 * 1024)
        throw StateError('网络图片过大，未生成长图');
      data.add(part);
    }
    return data.takeBytes();
  } finally {
    client.close(force: true);
  }
}

/// 图片预解码为静止首帧，正文排版前确定全部尺寸，不靠延时猜测图片加载完成。
Future<DocumentImageSnapshot> _prepare(int noteId, bool includeDeleted) async {
  final note = await NotesRepository.getById(
    noteId,
    includeDeleted: includeDeleted,
  );
  // 丢失或读坏正文必须拒绝，不能输出一张空白的“完整笔记”。
  if (note == null || note.contentError != null)
    throw StateError(note?.contentError ?? '笔记已不存在');
  validateNotesImageReferences(note.content, note.images);
  final images = <String, ui.Image>{};
  int pixels = 0;
  // 准备全过程拥有图片资源，失败回收已经解码的部分而不输出半份文档。
  try {
    final sources = notesMarkdownImageSources(note.content)
        .map((value) => Uri.parse(value.split('#').first).toString())
        .toSet();
    // 同一个原图只解码一次，引用多次仍在正文原位置逐次渲染。
    for (final source in sources) {
      final uri = Uri.parse(source);
      Uint8List bytes;
      // 外链沿用预览的HTTP范围，只有用户显式导出才在这里重新获取。
      if (uri.scheme == 'http' || uri.scheme == 'https') {
        bytes = await _networkImage(uri);
      } else if (uri.scheme == 'resource') {
        // 资源协议只读取打包资产，不扩展任意磁盘访问。
        // 打包资源按预览相同键读取，不解释为开发机磁盘路径。
        final data = await rootBundle.load(uri.path);
        bytes = data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
      } else if (uri.scheme == 'data') {
        // 内嵌图必须真实图片MIME才进入解码。
        // 内嵌数据必须确实声明图片格式，不能把任意data协议当图片导出。
        if (uri.data == null || !uri.data!.mimeType.startsWith('image/'))
          throw StateError('内嵌图片格式无效');
        bytes = uri.data!.contentAsBytes();
      } else {
        // 私有图片每次复核正文版本和所有权，拒绝跨笔记引用；兼容旧图仍走原安全读取。
        final metadata = note.images
            .where((image) => image.reference == source)
            .firstOrNull;
        bytes = metadata == null
            ? await NotesRepository.readPreviewImage(
                noteId: note.id,
                reference: source,
              )
            : (await NotesRepository.readImageForExport(note, metadata)).bytes;
      }
      final size = await NotesImagesService.previewDecodeSize(
        bytes,
        viewportPixels: 1120,
      );
      pixels += size.$1 * size.$2;
      // 总解码预算提前拒绝，不能因多张大图让导出准备耗尽应用内存。
      if (pixels > 24 * 1024 * 1024) throw StateError('本篇图片解码总量过大，请分篇导出；未截断内容');
      final codec = await ui.instantiateImageCodec(
        bytes,
        targetWidth: size.$1,
        targetHeight: size.$2,
      );
      // 静止长图只使用首帧，编码器无论成功失败都立即释放。
      try {
        images[source] = (await codec.getNextFrame()).image;
      } finally {
        codec.dispose();
      }
    }
    return DocumentImageSnapshot(
      title: note.title,
      body: Builder(
        builder: (context) => MarkdownBody(
          data: note.content.isEmpty ? '（空笔记）' : note.content,
          selectable: false,
          softLineBreak: true,
          extensionSet: notesMarkdownExtensionSet,
          // 表格按固定纸面分配列宽并换行，不把水平滚动区外内容裁掉。
          fitContent: false,
          styleSheet: MarkdownStyleSheet.fromTheme(Theme.of(context))
              .copyWith(tableColumnWidth: const FlexColumnWidth()),
          builders: {'pre': _ExportCodeBlock()},
          sizedImageBuilder: (config) => RawImage(
            image: images[config.uri.toString().split('#').first],
            width: config.width,
            height: config.height,
            fit: BoxFit.contain,
            filterQuality: FilterQuality.medium,
          ),
        ),
      ),
      release: () {
        // 图片句柄只属于本次导出，释放不触碰永久附件或Flutter其他页的缓存。
        for (final image in images.values) {
          image.dispose();
        }
      },
    );
  } catch (_) {
    // 任一图片失败即拒绝整份准备，不能悄悄省略坏图或越权图。
    // 准备任一步失败即回收已解码图，未完成快照不能交给通用导出器。
    for (final image in images.values) {
      image.dispose();
    }
    rethrow;
  }
}

/// 代码块在固定纸面自动换行，不能把横向滚动条外的代码悄悄裁出长图。
class _ExportCodeBlock extends MarkdownElementBuilder {
  /// 仍由Markdown库判断代码块，不用正则重新解释用户正文。
  _ExportCodeBlock();

  /// 原文仅改变视觉换行，保留代码内容和空行，不增加省略号。
  @override
  Widget? visitElementAfter(md.Element element, TextStyle? preferredStyle) =>
      Container(
        width: double.infinity,
        padding: const EdgeInsets.all(12),
        color: const Color(0xFFF1F3F4),
        child: Text(
          element.textContent,
          softWrap: true,
          style: const TextStyle(
            fontFamily: 'monospace',
            fontSize: 14,
            color: Color(0xFF202124),
          ),
        ),
      );
}
