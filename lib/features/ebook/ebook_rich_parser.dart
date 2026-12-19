// ─────────────────────────────────────────────────────────────
// 职责：图文旁路记录/投影与按需读取 EPUB 包内位图；不修改任何标准章节文本。
// 对外入口：readEpubImageBytes()；EbookRichSource 只供同模块解析器记录原 DOM 事件。
// 取舍：格式只有标签与有限 inline 粗斜体，图片零字符宽；所有返回值均为纯数据。
//       ZIP 只解所需图片，输出流在写入前限制 12MiB，不相信声明大小，不写文件/联网。
//       位图与 SVG 都按原字节读出：解析与绘制交给上层，避免这里引入渲染依赖。
// ─────────────────────────────────────────────────────────────

import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:html/dom.dart' as dom;
import 'package:path/path.dart' as p;

import 'ebook_domain.dart';
import 'ebook_features.dart';

// #region 图片按需读取与安全路径
const int _imageLimit = 12 * 1024 * 1024;
const Set<String> _bitmapExtensions = <String>{
  '.png',
  '.jpg',
  '.jpeg',
  '.gif',
  '.webp',
  '.bmp',
};

// EPUB 里允许的矢量图扩展名：SVG 是文本资源，按字节读出后交给 SVG 渲染器解析。
const Set<String> _vectorExtensions = <String>{'.svg'};
final RegExp _controlPathRe = RegExp(r'[\x00-\x1f\x7f]');
final RegExp _schemeRe = RegExp(r'^[A-Za-z][A-Za-z0-9+.-]*:');

// 此处路径已经是包内原始规范路径，不再 URI 解码，避免双重解码扩大读取范围。
bool _canonicalImagePath(String path) =>
    path.isNotEmpty &&
    !_controlPathRe.hasMatch(path) &&
    !path.contains('\\') &&
    !path.contains(':') &&
    !path.startsWith('/') &&
    !_schemeRe.hasMatch(path) &&
    path
        .split('/')
        .every(
          (String part) => part.isNotEmpty && part != '.' && part != '..',
        ) &&
    p.posix.normalize(path) == path;

// HTML src 相对当前 HTML 所在目录，点段允许消解但绝不能离开整个 EPUB 包。
String? _resolveImagePath(String htmlPath, String source) {
  if (source.isEmpty || _controlPathRe.hasMatch(source)) return null;
  final Uri? uri = Uri.tryParse(source);
  if (uri == null ||
      uri.hasScheme ||
      uri.hasAuthority ||
      source.startsWith('/') ||
      source.contains('\\')) {
    return null;
  }
  final String pathPart = source.split('#').first.split('?').first;
  String decoded;
  try {
    // 路径里的百分号编码可能损坏：解不出来就当这个资源不可用，不中断整本书解析。
    decoded = Uri.decodeComponent(pathPart);
  } on FormatException {
    return null;
  }
  if (decoded.isEmpty ||
      decoded.startsWith('/') ||
      decoded.contains('\\') ||
      decoded.contains(':') ||
      _controlPathRe.hasMatch(decoded)) {
    return null;
  }
  final String path = p.posix.normalize(
    p.posix.join(p.posix.dirname(htmlPath), decoded),
  );
  return _canonicalImagePath(path) ? path : null;
}

/// 按需返回一张包内图片资源的原始字节；严格规范路径、存在/文件类型、压缩法及大小校验。
///
/// 接受位图（PNG/JPEG/GIF/WebP/BMP）与矢量图（SVG）；远程、加密、符号链接明确报错，
/// 实际解压超过 12MiB 即停。SVG 是文本资源，这里同样按字节读出，由渲染层自行解析。
Uint8List readEpubImageBytes(Uint8List bytes, String path) {
  if (!_canonicalImagePath(path)) { // 路径不是包内规范相对路径时直接拒绝
    throw const FormatException('EPUB 图片路径不是包内规范相对路径');
  }
  final String extension = p.posix.extension(path).toLowerCase();
  if (!_bitmapExtensions.contains(extension) && // 既不是位图也不是 SVG 时拒绝
      !_vectorExtensions.contains(extension)) {
    // 只支持已知位图与 SVG：其它格式没有解码通路，明确拒绝而不是交给上层乱猜。
    throw FormatException('不支持的 EPUB 图片类型：$extension');
  }
  try {
    // 公共目录 API 不读取任何文件内容，避免 ZipDecoder 构造时解压其他条目/符号链接。
    final ZipDirectory directory = ZipDirectory.read(InputStream(bytes));
    final List<ZipFileHeader> matches = directory.fileHeaders
        .where((ZipFileHeader header) => header.filename == path)
        .toList();
    if (matches.isEmpty) throw FormatException('EPUB 图片不存在：$path'); // 包里没有这个资源时明确报错
    if (matches.length != 1) throw FormatException('EPUB 图片路径重复，无法确定资源：$path'); // 同名资源重复时无法确定用哪个
    final ZipFileHeader header = matches.single;
  final ZipFile? file = header.file;
  if (file == null || path.endsWith('/')) {
    // 目录项或缺失的文件不是图片内容，拒绝解码。
    throw const FormatException('EPUB 图片不是普通文件');
    }
    final int attributes = header.externalFileAttributes ?? 0;
    final int unixType = (attributes >> 16) & 0xf000;
    if ((attributes & 0x10) != 0 || // 目录或符号链接不是图片内容
        ((header.versionMadeBy >> 8) == 3 &&
            unixType != 0 &&
            unixType != 0x8000)) {
      throw const FormatException('EPUB 图片不能是目录或符号链接');
  }
  if (((header.generalPurposeBitFlag | file.flags) & 1) != 0) {
    // 加密条目的字节流是密文，直接解码只会得到乱码，明确拒绝。
    throw const FormatException('EPUB 加密图片暂不支持');
    }
    final int expected = header.uncompressedSize ?? -1;
  final int localSize = file.uncompressedSize ?? -1;
  if (expected < 0 || localSize < 0) {
    // ZIP 头没给出有效大小时不能预分配缓冲区，否则可能按 -1 分配或读到越界。
    throw const FormatException('EPUB 图片大小声明无效');
  }
  if (expected > _imageLimit || localSize > _imageLimit) {
    // 单张图过大可能耗尽内存：按声明大小提前拒绝，不进入实际解压。
    throw const FormatException('EPUB 单张图片超过 12MiB 解压上限');
    }
    final InputStreamBase? compressed = file.rawContent;
    if (compressed == null) throw const FormatException('EPUB 图片压缩内容缺失'); // 缺少压缩内容时无法解压
    final _LimitedImageOutput output = _LimitedImageOutput();
    if (file.compressionMethod == ZipFile.zipCompressionStore) { // 不压缩的条目直接写出
      output.writeInputStream(compressed);
    } else if (file.compressionMethod == ZipFile.zipCompressionDeflate) { // Deflate 条目走限额流解压
      // Inflate.stream 的写入经过限额流；不能先使用 file.content 再检查大小。
      Inflate.stream(compressed, output);
    } else { // 其它压缩方式不支持
      throw FormatException('EPUB 图片压缩方式不支持：${file.compressionMethod}');
    }
  final Uint8List result = Uint8List.fromList(output.getBytes());
  if (result.length != expected || result.length != localSize) {
    // 解压结果与两处声明的大小都对不上，说明资源损坏或被篡改。
    throw const FormatException('EPUB 图片实际大小与声明不一致，资源可能损坏');
    }
  final int? checksum = header.crc32;
  if (checksum == null || getCrc32(result) != checksum) {
    // CRC 校验不过就整张丢弃，避免把损坏的字节交给 Flutter 解码出花屏。
    throw const FormatException('EPUB 图片校验失败，资源可能损坏');
  }
  if (!_matchesBitmap(result, extension)) {
    // 扩展名与文件头魔数不一致时按实际内容判断为不可信，不冒名加载。
    throw const FormatException('EPUB 图片扩展名与位图内容不一致');
    }
    return result;
  } on FormatException { // 格式异常时按资源不可用处理
    rethrow;
  } catch (error) { // 其它异常同样按资源不可用处理
    throw FormatException('EPUB 图片读取失败：$error');
  }
}

// 仅检查固定魔数，不执行图片中的内容；像素解码由 Flutter 按需完成。
bool _matchesBitmap(Uint8List bytes, String extension) {
  /// 判断 bytes 从 at 位置起是否连续匹配给定的字节序列。
  ///
  /// 越界直接返回 false 而不是抛异常：文件被截断时应该判成「不是这种格式」，
  /// 而不是让解析中断。
  bool begins(List<int> signature, [int at = 0]) {
    if (bytes.length < at + signature.length) return false;
    for (int i = 0; i < signature.length; i++) {
      if (bytes[at + i] != signature[i]) return false;
    }
    return true;
  }

  return switch (extension) {
    '.png' => begins(<int>[137, 80, 78, 71, 13, 10, 26, 10]),
    '.jpg' || '.jpeg' => begins(<int>[255, 216, 255]),
    '.gif' =>
      begins(<int>[71, 73, 70, 56, 55, 97]) ||
          begins(<int>[71, 73, 70, 56, 57, 97]),
    '.webp' =>
      begins(<int>[82, 73, 70, 70]) && begins(<int>[87, 69, 66, 80], 8),
    '.bmp' => begins(<int>[66, 77]),
    _ => false,
  };
}

// 解码器的每类写入都先计数，伪造 ZIP size 也无法让解压输出越过上限。
class _LimitedImageOutput extends OutputStream {
  _LimitedImageOutput() : super(size: 32 * 1024);

  /// 预检「再写 count 字节会不会超限」；超了立刻抛错。
  ///
  /// 每类写入都先过这里：即使压缩包伪造了 size，
  /// 解压出来的字节数也不可能超过 12 MiB 上限。
  void _reserve(int count) {
    if (count < 0 || count > _imageLimit - length) {
      throw const FormatException('EPUB 单张图片超过 12MiB 解压上限');
    }
  }

  @override
  /// 写单字节前先计数检查。
  void writeByte(int value) {
    _reserve(1);
    super.writeByte(value);
  }

  @override
  /// 写一段字节前先按长度计数检查（可传 len 只写前一部分）。
  void writeBytes(List<int> bytes, [int? len]) {
    _reserve(len ?? bytes.length);
    super.writeBytes(bytes, len);
  }

  @override
  /// 从输入流拷贝前先按流长度计数检查。
  void writeInputStream(InputStreamBase stream) {
    _reserve(stream.length);
    super.writeInputStream(stream);
  }
}
// #endregion

// #region 原 DOM 事件旁路
// 记录时只用资源原文坐标；对外 RichBlock/StyleRange 必须经过章节投影成为 canonical 坐标。
class _SourceImage {
  const _SourceImage(this.offset, this.path, this.alt);
  final int offset;
  final String? path;
  final String alt;
}

/// 同模块 DOM 旁路记录器；构建期间持有纯存在判断，不会作为 isolate 返回值传递。
class EbookRichSource {
  /// 正文算法独立于本记录器；图片存在判断仅查看已解包目录，绝不读内容或写文件。
  EbookRichSource({required this.htmlPath, required this.imageExists});

  /// 当前 HTML 的包内规范路径，用于解析相对 src。
  final String htmlPath;

  /// 只查询包内普通文件目录的纯回调，不请求远程资源。
  final bool Function(String) imageExists;
  final List<EbookStyleRange> _styles = <EbookStyleRange>[];
  final List<_SourceImage> _images = <_SourceImage>[];
  bool _mergeStyle = false;

  /// 粗斜体只识别标签和两项 inline 声明，不加载 CSS 或推断外部样式。
  ({bool bold, bool italic}) styleFor(
    dom.Element node, {
    required bool bold,
    required bool italic,
  }) {
    final String tag = node.localName ?? '';
    // 先看标签：b/strong/h1~h6 表示粗体，i/em 表示斜体。
    // 父级已经粗/斜就会继承下来，所以这里用 || 而不是覆盖。
    bool nextBold =
        bold ||
        tag == 'b' ||
        tag == 'strong' ||
        RegExp(r'^h[1-6]$').hasMatch(tag);
    bool nextItalic = italic || tag == 'i' || tag == 'em';
    // 再看内联 style：只认 font-weight 与 font-style 两项声明，
    // 不加载外部 CSS、也不推断类名——EPUB 的样式表太自由，猜错比不认更糟。
    for (final String declaration in (node.attributes['style'] ?? '').split(
      ';',
    )) {
      final int colon = declaration.indexOf(':');
      // 没有冒号的片段不是一条有效声明，跳过。
      if (colon < 0) continue;
      final String key = declaration.substring(0, colon).trim().toLowerCase();
      final String value = declaration
          .substring(colon + 1)
          .replaceAll(RegExp(r'\s*!important\s*$', caseSensitive: false), '')
          .trim()
          .toLowerCase();
      if (key == 'font-weight') {
        final int? numeric = int.tryParse(value);
        // bold / bolder / ≥600 都算粗；normal / lighter / <600 显式取消粗体。
        if (value == 'bold' ||
            value == 'bolder' ||
            (numeric != null && numeric >= 600)) {
          nextBold = true;
        } else if (value == 'normal' ||
            value == 'lighter' ||
            (numeric != null && numeric < 600)) {
          nextBold = false;
        }
      } else if (key == 'font-style') {
        // italic 或 oblique 开头算斜体；normal 显式取消。
        if (value == 'italic' || value.startsWith('oblique')) nextItalic = true;
        if (value == 'normal') nextItalic = false;
      }
    }
    return (bold: nextBold, italic: nextItalic);
  }

  /// 每个原文词段都通知，包括普通文字，才能防止相邻格式跨过未格式化内容错误合并。
  void recordText(
    int start,
    int end, {
    required bool bold,
    required bool italic,
  }) {
    if (end <= start || (!bold && !italic)) {
      _mergeStyle = false;
      return;
    }
    if (_mergeStyle &&
        _styles.isNotEmpty &&
        _styles.last.bold == bold &&
        _styles.last.italic == italic) {
      final EbookStyleRange previous = _styles.removeLast();
      _styles.add(
        EbookStyleRange(
          startOffset: previous.startOffset,
          endOffset: end,
          bold: bold,
          italic: italic,
        ),
      );
    } else {
      _styles.add(
        EbookStyleRange(
          startOffset: start,
          endOffset: end,
          bold: bold,
          italic: italic,
        ),
      );
    }
    _mergeStyle = true;
  }

  /// 记录零宽图片事件，不 flush 正文分隔、不写 ALT/caption，保持原 body 完全不变。
  void recordImage(dom.Element node, int offset) {
    final String tag = node.localName ?? '';
    final String source = node.attributes['src'] ?? '';
    final String originalAlt = (node.attributes['alt'] ?? '').trim();
    final String? path = _resolveImagePath(htmlPath, source);
    final String extension = path == null
        ? ''
        : p.posix.extension(path).toLowerCase();
    String? readable;
    String warning = '';
    if (tag == 'svg' || extension == '.svg') {
      warning = 'SVG 图片暂不支持';
    } else if (path == null) {
      warning = '图片不是可读取的包内资源（远程或路径无效）';
    } else if (!_bitmapExtensions.contains(extension)) {
      warning = '该图片格式暂不支持';
    } else if (!imageExists(path)) {
      warning = '包内图片不存在';
    } else {
      readable = path;
    }
    final String alt = warning.isEmpty
        ? originalAlt
        : originalAlt.isEmpty
        ? warning
        : '$originalAlt（$warning）';
    _images.add(_SourceImage(offset, readable, alt));
  }

  /// 无文字资源的图像可在全书解析结束后并入邻章，不能为它插章破坏既有位置。
  List<EbookRichBlock> imageBlocks({int offset = 0}) => _images
      .map(
        (_SourceImage image) => EbookRichBlock(
          kind: EbookRichBlockKind.image,
          startOffset: offset,
          endOffset: offset,
          imagePath: image.path,
          imageAlt: image.alt,
        ),
      )
      .toList();

  /// 将原资源的范围投影到既有章节；所有文字块拼接严格等于 chapterFullText。
  List<EbookRichBlock> chapterBlocks(
    EbookChapter chapter, {
    required int bodyStart,
    required int imageStart,
    required int imageEnd,
    required bool last,
  }) {
    final String canonical = chapterFullText(chapter);
    final int prefix = chapter.body.trim().isEmpty
        ? chapter.title.length
        : chapter.title.length + 2;
    final int bodyEnd = bodyStart + chapter.body.length;
    final List<EbookStyleRange> projected = <EbookStyleRange>[];
    if (chapter.title.isNotEmpty) {
      projected.add(
        EbookStyleRange(
          startOffset: 0,
          endOffset: chapter.title.length,
          bold: true,
        ),
      );
    }
    // 单份 HTML 可含很多旧导航章，二分到当前章的首个格式范围，避免反复全表扫描。
    // 找第一个「结束位置晚于本章开头」的样式，之前的都不可能与本章有交集。
    int low = 0;
    int high = _styles.length;
    while (low < high) {
      final int middle = (low + high) ~/ 2;
      if (_styles[middle].endOffset <= bodyStart) {
        low = middle + 1;
      } else {
        high = middle;
      }
    }
    // 从二分位置往后扫：起点已经越过本章末尾就停。
    for (
      int i = low;
      i < _styles.length && _styles[i].startOffset < bodyEnd;
      i++
    ) {
      final EbookStyleRange style = _styles[i];
      // 把样式范围裁到本章区间内，再平移到输出偏移；空区间不产生记录。
      final int start = style.startOffset.clamp(bodyStart, bodyEnd);
      final int end = style.endOffset.clamp(bodyStart, bodyEnd);
      if (end > start) {
        projected.add(
          EbookStyleRange(
            startOffset: prefix + start - bodyStart,
            endOffset: prefix + end - bodyStart,
            bold: style.bold,
            italic: style.italic,
          ),
        );
      }
    }
    // 图片同理：先二分到本章会用到的那一段，再逐个换算到输出偏移。
    // 换算时经过 _pairBoundary，保证不落在代理对中间。
    final Map<int, List<_SourceImage>> images = <int, List<_SourceImage>>{};
    low = 0;
    high = _images.length;
    while (low < high) {
      final int middle = (low + high) ~/ 2;
      if (_images[middle].offset < imageStart) {
        low = middle + 1;
      } else {
        high = middle;
      }
    }
    for (int i = low; i < _images.length; i++) {
      final _SourceImage image = _images[i];
      // 非最后一段时，图片偏移越过本章末尾就停。
      if (!last && image.offset >= imageEnd) break;
      final int at = _pairBoundary(
        canonical,
        prefix + (image.offset - bodyStart).clamp(0, chapter.body.length),
      );
      images.putIfAbsent(at, () => <_SourceImage>[]).add(image);
    }
    // 切分点 = 首尾 + 所有图片位置 + 每段换行的结束位置。
    // 段落只决定块边界，换行本身仍完整留在文字里，供选字/批注/朗读共用。
    final Set<int> cutSet = <int>{0, canonical.length, ...images.keys};
    // 段落只决定文字块边界，换行仍完整保留在片段里，选字/批注/TTS 共用同一原文。
    for (final RegExpMatch newline in RegExp(r'\n+').allMatches(canonical)) {
      cutSet.add(newline.end);
    }
    final List<int> cuts = cutSet.toList()..sort();
    final List<EbookRichBlock> blocks = <EbookRichBlock>[];
    int styleCursor = 0;
    for (int i = 0; i < cuts.length; i++) {
      final int start = cuts[i];
      for (final _SourceImage image
          in images[start] ?? const <_SourceImage>[]) {
        blocks.add(
          EbookRichBlock(
            kind: EbookRichBlockKind.image,
            startOffset: start,
            endOffset: start,
            imagePath: image.path,
            imageAlt: image.alt,
          ),
        );
      }
      if (i == cuts.length - 1) continue;
      final int end = cuts[i + 1];
      final List<EbookStyleRange> styles = <EbookStyleRange>[];
      // 格式范围按原文顺序保存，游标跳过已结束范围，避免每个段落重扫整章全部格式。
      while (styleCursor < projected.length &&
          projected[styleCursor].endOffset <= start) {
        styleCursor++;
      }
      for (
        int j = styleCursor;
        j < projected.length && projected[j].startOffset < end;
        j++
      ) {
        final EbookStyleRange style = projected[j];
        final int a = style.startOffset.clamp(start, end);
        final int b = style.endOffset.clamp(start, end);
        if (b > a) {
          styles.add(
            EbookStyleRange(
              startOffset: a,
              endOffset: b,
              bold: style.bold,
              italic: style.italic,
            ),
          );
        }
      }
      blocks.add(
        EbookRichBlock(
          kind: EbookRichBlockKind.text,
          startOffset: start,
          endOffset: end,
          text: canonical.substring(start, end),
          styles: styles,
        ),
      );
    }
    return List<EbookRichBlock>.unmodifiable(blocks);
  }
}

// 图片/段落边界也是原文 UTF-16 边界，防御异常来源偏移把 emoji 劈成两段。
int _pairBoundary(String text, int offset) {
  final int safe = offset.clamp(0, text.length);
  if (safe > 0 &&
      safe < text.length &&
      text.codeUnitAt(safe - 1) >= 0xd800 &&
      text.codeUnitAt(safe - 1) <= 0xdbff &&
      text.codeUnitAt(safe) >= 0xdc00 &&
      text.codeUnitAt(safe) <= 0xdfff) {
    return safe - 1;
  }
  return safe;
}
// #endregion
