// ─────────────────────────────────────────────────────────────
// 职责：当前书全部高亮/批注的不可变导出快照与 Markdown 文本、文件名生成。
// 对外入口：EbookAnnotationsExportSnapshot、ebookAnnotationsMarkdown、
//           ebookAnnotationsExportFileName；无 Flutter、IO、数据库或时钟依赖。
// 取舍：导出只用已保存的摘录和备注，不读全书、图片或动态页码；所有用户文字
//       转义为 Markdown 字面内容，避免摘录里的链接/图片或 HTML 在打开时被执行。
// ─────────────────────────────────────────────────────────────

import 'ebook_features.dart';

// #region 冻结业务值
/// 书名与全部批注由仓库同一读取事务提供，系统选位置期间不再读取业务数据。
class EbookAnnotationsExportSnapshot {
  /// 冻结集合，不允许页面筛选掉纯高亮或混入其他书籍条目。
  EbookAnnotationsExportSnapshot({
    required this.bookId,
    required this.title,
    required Iterable<EbookAnnotation> annotations,
  }) : annotations = List<EbookAnnotation>.unmodifiable(annotations);

  /// 当前私有书籍身份，仅用于范围校验，不保存阅读位置。
  final int bookId;

  /// 导出时书名快照，之后改名不改已生成文件。
  final String title;

  /// 当前书全部已保存高亮/批注，包含空备注的高亮。
  final List<EbookAnnotation> annotations;
}
// #endregion

// #region 字面 Markdown 格式化
// 先防 HTML 再转义 Markdown 标点，包括可能形成 Setext 标题的等号；
// 摘录和备注逐行输出也只成为可读字面文字，不因下一行“===”改变原文语义。
String _literalMarkdown(String text) => text
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAllMapped(
      RegExp(r'[\\`*_{}\[\]()#+\-.!|~=]'),
      (match) => '\\${match.group(0)}',
    );

// 标题不能跨行；仅在展示标题中折叠换行，不改变摘录或备注的段落。
String _headingText(String text) =>
    _literalMarkdown(text.replaceAll(RegExp(r'[\r\n]+'), ' '));

// 将原文换行规范为 Markdown 的换行，保留每行内容及空行而不解析原文语法。
List<String> _lines(String text) =>
    text.replaceAll('\r\n', '\n').replaceAll('\r', '\n').split('\n');

/// 生成按章节、原文位置排序的全部批注 Markdown；章节名仅用于展示，不反推锚点。
String ebookAnnotationsMarkdown({
  required EbookAnnotationsExportSnapshot snapshot,
  required List<String> chapterTitles,
}) {
  final List<EbookAnnotation> items = List<EbookAnnotation>.of(
    snapshot.annotations,
  );
  // 防御：快照里混入了别的书的批注说明调用方传错了对象，直接拒绝。
  // 宁可导出失败，也不能把两本书的批注混进同一个文件。
  if (items.any((item) => item.bookId != snapshot.bookId)) {
    throw ArgumentError('导出快照包含其他书籍批注，未生成文件');
  }
  // 排序：先按章节、再按原文起点、最后按 ID 兜底。
  // 这样导出文件的顺序与书中阅读顺序一致，ID 兜底保证同位置多条也有稳定次序。
  items.sort((a, b) {
    final int chapter = a.chapterIndex.compareTo(b.chapterIndex);
    if (chapter != 0) return chapter;
    final int offset = a.startOffset.compareTo(b.startOffset);
    return offset != 0 ? offset : a.id.compareTo(b.id);
  });
  // 文件头：书名 + 条数 + 一句重要的免责说明（这是摘录，不是完整备份）。
  final StringBuffer output = StringBuffer()
    ..writeln('# ${_headingText(snapshot.title)} — 高亮与批注')
    ..writeln()
    ..writeln('共 ${items.length} 条，包含全部纯高亮和批注。')
    ..writeln()
    ..writeln('此文件为明文摘录，不含全书、图片、书签或阅读进度，不是完整备份。')
    ..writeln();
  int? lastChapter;
  // 逐条输出：换章时先写一个二级标题（章节名取不到就说明不可用，不编一个）。
  for (int index = 0; index < items.length; index++) {
    final EbookAnnotation item = items[index];
    if (lastChapter != item.chapterIndex) {
      // 章节标题按索引查；越界或缺失时用占位文字，不中断整份导出。
      final String title =
          item.chapterIndex >= 0 && item.chapterIndex < chapterTitles.length
          ? chapterTitles[item.chapterIndex]
          : '章节标题不可用';
      output
        ..writeln('## 第 ${item.chapterIndex + 1} 章 · ${_headingText(title)}')
        ..writeln();
      lastChapter = item.chapterIndex;
    }
    // 每条：三级标题（序号 + 颜色），然后是引用原文（逐行加 > 前缀）。
    output
      ..writeln('### 摘录 ${index + 1} · ${item.color.label}')
      ..writeln();
    for (final String line in _lines(item.quote)) {
      // 引用块每行前加 "> "，行尾两个空格保证 Markdown 里强制换行。
      output.writeln('> ${_literalMarkdown(line)}  ');
    }
    // 备注区：没有备注就明说「仅高亮」，不留一个空标题让人疑惑。
    output
      ..writeln()
      ..writeln('**备注**')
      ..writeln();
    if (item.note.isEmpty) {
      output.writeln('（无备注，仅高亮）');
    } else {
      // 备注逐行原样写出，只做 Markdown 字面量转义。
      for (final String line in _lines(item.note)) {
        output.writeln('${_literalMarkdown(line)}  ');
      }
    }
    output.writeln();
  }
  return output.toString();
}
// #endregion

// #region 系统保存建议名
/// 文件名移除路径/控制字符并按完整码点限长，位置与覆盖仍由系统保存器交给用户。
String ebookAnnotationsExportFileName(String title) {
  String stem = title
      .replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1f\x7f]'), '_')
      .trim()
      .replaceAll(RegExp(r'[. ]+$'), '');
  if (stem.isEmpty) stem = '书籍';
  stem = String.fromCharCodes(stem.runes.take(60));
  return '${stem}_高亮与批注.md';
}
// #endregion
