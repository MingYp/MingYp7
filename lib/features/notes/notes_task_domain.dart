// 职责：用既有Markdown AST定位可见待办的原始勾选字符；入口notesTaskMarkers/toggleNotesTask。
// 取舍：只改原文中的一个字符，重复文字、代码块、嵌套列表和CRLF不靠全文替换猜位置。
import 'dart:convert';

import 'package:markdown/markdown.dart' as md;

import 'notes_images_domain.dart';

/// 原始正文中的待办身份，偏移与Flutter文本控制器同为UTF16。
class NotesTaskMarker {
  /// 状态和偏移都来自同一次解析，不在对象内部读取或修改正文。
  const NotesTaskMarker(this.offset, this.checked);
  final int offset;
  final bool checked;
}

/// 与flutter_markdown的checkboxBuilder一致，按li结束的后序取得真实可见勾选。
List<md.Element> _renderedTasks(String source) {
  final nodes = md.Document(
    extensionSet: notesMarkdownExtensionSet,
    encodeHtml: false,
  ).parseLines(const LineSplitter().convert(source));
  final result = <md.Element>[];
  // 递归只遍历解析后的元素，代码和HTML里的相似字符不会被当作待办。
  void visit(md.Node node) {
    // 普通文本没有子节点，也不可能产生可见复选框。
    if (node is! md.Element) return;
    // 子列表先结束，顺序与当前锁定flutter_markdown构建器一致。
    for (final child in node.children ?? <md.Node>[]) {
      visit(child);
    }
    final children = node.children;
    // 只收集渲染器确实在列表首节点识别的checkbox，不扩大Markdown语法。
    if (node.tag == 'li' &&
        children != null &&
        children.isNotEmpty &&
        children.first is md.Element &&
        (children.first as md.Element).attributes['type'] == 'checkbox')
      result.add(node);
  }

  // 根节点也按原始顺序进入，重复文字仍保留各自位置。
  for (final node in nodes) {
    visit(node);
  }
  return result;
}

/// 在解析副本插入唯一标记定位源字符，再与原AST逐项核对；正文自身不被重排。
List<NotesTaskMarker?> notesTaskMarkers(String content) {
  String prefix = 'MINGYPTASKMARK';
  // 标记不能与私人正文碰撞，重复前缀只改变解析副本，不改变存档。
  while (content.contains(prefix)) {
    prefix += 'Z';
  }
  final pattern = RegExp(
    r'^([ \t]*(?:>[ \t]*)*(?:[-+*]|\d+[.)])[ \t]+\[)([ xX])(\][ \t]+)',
    multiLine: true,
  );
  final positions = <int>[];
  final marked = StringBuffer();
  int cursor = 0;
  // 正则只负责候选偏移，是否真是待办仍以完整Markdown AST为准。
  for (final match in pattern.allMatches(content)) {
    positions.add(match.start + match.group(1)!.length);
    marked.write(content.substring(cursor, match.end));
    marked.write('$prefix${positions.length - 1}END ');
    cursor = match.end;
  }
  marked.write(content.substring(cursor));
  final original = _renderedTasks(content);
  final annotated = _renderedTasks(marked.toString());
  // 注入标记若改变了结构就全部只读，宁可不开放也不能勾错另一项。
  if (original.length != annotated.length)
    return List<NotesTaskMarker?>.filled(original.length, null);
  final token = RegExp('$prefix(\\d+)END ');
  return List.generate(original.length, (index) {
    final before = original[index];
    final after = annotated[index];
    final found = token.firstMatch(after.textContent);
    final originalInput = before.children!.first as md.Element;
    final annotatedInput = after.children!.first as md.Element;
    // 原文文本和状态必须一致，代码/复杂嵌套导致歧义时只禁用这一项。
    if (found == null ||
        after.textContent.replaceAll(token, '') != before.textContent ||
        originalInput.attributes['checked'] !=
            annotatedInput.attributes['checked'])
      return null;
    final sourceIndex = int.parse(found.group(1)!);
    // 限定标记来自本次候选，避免异常AST越界访问正文。
    if (sourceIndex >= positions.length) return null;
    return NotesTaskMarker(
      positions[sourceIndex],
      originalInput.attributes.containsKey('checked'),
    );
  });
}

/// 只切换真实待办状态字符，其他正文、空格和换行逐字保留。
String toggleNotesTask(String content, int offset, bool checked) {
  final valid = notesTaskMarkers(content)
      .whereType<NotesTaskMarker>()
      .any((marker) => marker.offset == offset);
  // 旧UI偏移或非待办目标一律拒绝，不通过全局替换修改相同文字。
  if (!valid) throw StateError('待办位置已变化，请重新打开笔记');
  return content.replaceRange(offset, offset + 1, checked ? 'x' : ' ');
}
