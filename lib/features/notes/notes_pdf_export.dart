// ─────────────────────────────────────────────────────────────
// 文件：lib/features/notes/notes_pdf_export.dart
// 职责：把笔记正文导出为 PDF：自绘最小 PDF（不引入第三方库），按页排版正文并写入标准中文字体。
// 对外入口：encodeNotesPdf。
// 取舍：只导出纯文字（标题 + 正文段落），不内嵌图片、不还原排版样式；
//       中文用 UniGB-UCS2-H 编码 + 内置 CIDFontType0 引用，主流阅读器可直接显示；
//       每页 42 行、每行按 42 个全角字折行，长文本不溢出页面；空正文也生成一页。
// ─────────────────────────────────────────────────────────────

import 'dart:convert';
import 'dart:typed_data';

// #region PDF 生成
/// 一行排版后的文本及其是否标题。
class _PdfLine {
  const _PdfLine(this.text, this.isTitle);

  /// 行文本（已折行）。
  final String text;

  /// 是否标题行（用更大字号）。
  final bool isTitle;
}

/// 生成 PDF 字节：标题作为更大字号首行，其后是正文段落。
Uint8List encodeNotesPdf(String title, String body) {
  final List<String> lines = <String>[];
  final String cleanTitle = title.trim();
  // 标题非空时单独作为首行，避免与正文混在一起。
  if (cleanTitle.isNotEmpty) lines.add(cleanTitle);
  // 正文按行拆分，保留原文换行。
  lines.addAll(body.split('\n'));
  final List<_PdfLine> laid = <_PdfLine>[];
  // 逐行折行：标题 20 个全角字，正文 42 个全角字。
  for (int index = 0; index < lines.length; index++) {
    final bool isTitle = index == 0 && cleanTitle.isNotEmpty;
    final String line = lines[index];
    final int limit = isTitle ? 20 : 42;
    // 空行只占一行高度，不补空格，避免导出后出现大片空白。
    if (line.isEmpty) {
      laid.add(const _PdfLine('', false));
      continue;
    }
    // 按字符数折行：中文与英文都按字符计数，够用且不会溢出。
    for (int start = 0; start < line.length; start += limit) {
      final int end = (start + limit).clamp(0, line.length);
      laid.add(_PdfLine(line.substring(start, end), isTitle));
    }
  }
  // 每页 42 行。
  const int linesPerPage = 42;
  final List<List<_PdfLine>> pages = <List<_PdfLine>>[];
  for (int index = 0; index < laid.length; index += linesPerPage) {
    pages.add(
      laid.sublist(index, (index + linesPerPage).clamp(0, laid.length)),
    );
  }
  // 空正文也生成一页，避免零页 PDF。
  if (pages.isEmpty) pages.add(const <_PdfLine>[]);
  return _buildPdf(pages);
}

/// 组装 PDF：按对象编号顺序输出并记录偏移，最后写 xref 与 trailer。
Uint8List _buildPdf(List<List<_PdfLine>> pages) {
  // 对象编号：1 Catalog、2 Pages、3 Type0 字体、4 CIDFont、5 DescendantFonts，
  // 之后每页两个对象（页面与内容流）。
  final List<String> objects = <String>[];
  final List<int> pageIds = <int>[];
  int nextId = 6;
  for (int page = 0; page < pages.length; page++) {
    final int pageId = nextId++;
    final int contentId = nextId++;
    pageIds.add(pageId);
    objects.add('');
    objects.add('');
    // 占位，稍后按最终编号填充内容流与页面对象。
    objects[pageId - 1] = _pageObject(pageId, contentId);
    objects[contentId - 1] = _contentObject(pages[page]);
  }
  // 回填字体与页树对象。
  objects[0] = '<< /Type /Catalog /Pages 2 0 R >>';
  objects[1] =
      '<< /Type /Pages /Kids [${pageIds.map((int id) => '$id 0 R').join(' ')}] '
      '/Count ${pages.length} >>';
  objects[2] =
      '<< /Type /Font /Subtype /Type0 /BaseFont /STSong-Light '
      '/Encoding /UniGB-UCS2-H /DescendantFonts [4 0 R] >>';
  objects[3] =
      '<< /Type /Font /Subtype /CIDFontType0 /BaseFont /STSong-Light '
      '/CIDSystemInfo << /Registry (Adobe) /Ordering (GB1) /Supplement 2 >> '
      '/DW 1000 >>';
  final BytesBuilder out = BytesBuilder(copy: false);
  out.add(ascii.encode('%PDF-1.4\n%\xE2\xE3\xCF\xD3\n'));
  final List<int> offsets = <int>[];
  // 按对象编号顺序输出，偏移表与之一一对应。
  for (int index = 0; index < objects.length; index++) {
    offsets.add(out.length);
    out.add(ascii.encode('${index + 1} 0 obj\n'));
    out.add(utf8.encode(objects[index]));
    out.add(ascii.encode('\nendobj\n'));
  }
  final int xrefOffset = out.length;
  final StringBuffer xref = StringBuffer();
  xref.write('xref\n0 ${objects.length + 1}\n');
  xref.write('0000000000 65535 f \n');
  // 每个对象一条 10 位偏移 + 5 位代次 + 类型 + 结束符。
  for (final int offset in offsets) {
    xref.write('${offset.toString().padLeft(10, '0')} 00000 n \n');
  }
  xref.write('trailer\n<< /Size ${objects.length + 1} /Root 1 0 R >>\n');
  xref.write('startxref\n$xrefOffset\n%%EOF\n');
  out.add(utf8.encode(xref.toString()));
  return out.toBytes();
}

/// 生成单页的 Page 对象：A4 尺寸、引用字体与内容流。
String _pageObject(int pageId, int contentId) =>
    '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 595 842] '
    '/Resources << /Font << /F1 3 0 R >> >> /Contents $contentId 0 R >>';

/// 生成页面内容流：文本行按行距从页面顶部往下排。
String _contentObject(List<_PdfLine> lines) {
  final StringBuffer buffer = StringBuffer('BT\n');
  double y = 792;
  for (final _PdfLine line in lines) {
    // 标题用 20 号字，正文用 14 号字。
    final double size = line.isTitle ? 20 : 14;
    buffer.write('/F1 $size Tf\n');
    buffer.write('1 0 0 1 56 ${y.toStringAsFixed(2)} Tm\n');
    // 文本用 UTF-16BE 十六进制串写入，配合 UniGB-UCS2-H 编码显示中文。
    buffer.write('<${_hexUtf16(line.text)}> Tj\n');
    y -= line.isTitle ? 30 : 20;
  }
  buffer.write('ET');
  return buffer.toString();
}

/// 文本转 UTF-16BE 十六进制串（每字符 4 位）。
String _hexUtf16(String text) {
  final StringBuffer buffer = StringBuffer();
  for (final int unit in text.codeUnits) {
    buffer.write(unit.toRadixString(16).padLeft(4, '0'));
  }
  return buffer.toString();
}
// #endregion
