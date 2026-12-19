// 职责：选中跨书摘录生成字面Markdown；入口ebookCollectionMarkdown，纯函数不读取正文或时钟。
// 取舍：书名与章节序号作为来源，保留身份和原位置说明，不将私人引文当可执行Markdown。
import 'ebook_features.dart';

/// 所有外来文字转义为字面内容，复制成笔记后也不意外产生图片或外部链接。
String _literal(String text) => text
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAllMapped(
      RegExp(r'[\\`*_{}\[\]()#+\-.!|~=]'),
      (match) => '\\${match[0]}',
    );

/// 调用方冻结条目和用户标题，本函数仅排版，不修改任何书籍/批注/阅读位置。
String ebookCollectionMarkdown(
  String title,
  List<EbookAnnotationSearchHit> hits,
) {
  final output = StringBuffer(
    '# ${_literal(title.replaceAll(RegExp(r'[\r\n]+'), ' '))}\n\n共${hits.length}条所选摘录；此为明文汇编，不是完整备份。\n\n',
  );
  // 逐条写明真实来源，章节标题未知时只报可靠章节序号，不为导出解析整书。
  for (final hit in hits) {
    final item = hit.annotation;
    output.writeln(
      '## ${_literal(hit.bookTitle)} · 第${item.chapterIndex + 1}章\n',
    );
    output.writeln(
      '来源：书籍#${item.bookId}，批注#${item.id}，位置${item.startOffset}～${item.endOffset}，${item.color.label}\n',
    );
    // 每一原文行各自转义，防止引文中的标题、HTML或链接改变汇编语义。
    for (final line
        in item.quote
            .replaceAll('\r\n', '\n')
            .replaceAll('\r', '\n')
            .split('\n')) {
      output.writeln('> ${_literal(line)}  ');
    }
    output.writeln('\n备注：\n');
    // 无备注保持明确占位，不能误认导出漏了一段用户内容。
    if (item.note.isEmpty) {
      output.writeln('（无备注）');
    } else {
      // 备注同样视为字面段落，不执行用户可能用于记录的Markdown文本。
      for (final line
          in item.note
              .replaceAll('\r\n', '\n')
              .replaceAll('\r', '\n')
              .split('\n')) {
        output.writeln('${_literal(line)}  ');
      }
    }
    output.writeln();
  }
  return output.toString();
}
