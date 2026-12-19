// 职责：用与预览一致的 Markdown 解析器生成带原文偏移的正文标题目录。
// 对外入口：notesOutline、NotesHeading；纯计算，不触碰编辑器或存储。
// 取舍：只列出正文层级的 ATX/Setext 标题；列表、引用中的标题不混入正文目录。
// 行对象身份绑定偏移，重复标题不会误跳；代码块和 HTML 内的假标题由解析器排除。

import 'package:markdown/markdown.dart' as md;

import 'notes_images_domain.dart';

/// 标题的展示层级、原文行号与 UTF-16 选区，直接适配 TextSelection。
class NotesHeading {
  /// 保留源范围而不按标题名称反向搜索，重复标题仍可分别定位。
  const NotesHeading({
    required this.title,
    required this.level,
    required this.line,
    required this.start,
    required this.end,
  });

  /// 已经移除行内 Markdown 标记的展示文本。
  final String title;

  /// Markdown 标题级别（1～6）。
  final int level;

  /// 从 1 开始的原文行号，供同名标题区分位置。
  final int line;

  /// 标题首行在原文的起点。
  final int start;

  /// 标题首行在原文的终点，不包含换行。
  final int end;
}

/// 按需解析目录；使用真实行结束符长度，兼容 CRLF、CR 与 LF 原文偏移。
List<NotesHeading> notesOutline(String content) {
  final List<md.Line> lines = <md.Line>[];
  final Map<md.Line, (int, int, int)> positions =
      Map<md.Line, (int, int, int)>.identity();
  int start = 0;
  // 扫描行边界而非规范化原文，避免 Windows 换行导致后半篇选区错位。
  for (final RegExpMatch match in RegExp(r'\r\n|\r|\n').allMatches(content)) {
    final md.Line line = md.Line(content.substring(start, match.start));
    positions[line] = (start, match.start, lines.length + 1);
    lines.add(line);
    start = match.end;
  }
  final md.Line last = md.Line(content.substring(start));
  positions[last] = (start, content.length, lines.length + 1);
  lines.add(last);
  final md.Document document = md.Document(
    extensionSet: notesMarkdownExtensionSet,
    encodeHtml: false,
    blockSyntaxes: <md.BlockSyntax>[
      _OutlineHeader(positions),
      _OutlineSetext(positions),
    ],
  );
  final List<NotesHeading> headings = <NotesHeading>[];
  // 只读正文根节点；嵌套引用/列表创建的新行没有原文身份，不能猜测偏移。
  for (final md.Node node in document.parseLineList(lines)) {
    // 非标题或没有可靠源位置的节点不进入可点击目录。
    if (node is! md.Element || !node.attributes.containsKey('source-start')) {
      continue;
    }
    final String title = node.textContent
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    headings.add(
      NotesHeading(
        title: title.isEmpty ? '（空标题）' : title,
        level: int.parse(node.tag.substring(1)),
        start: int.parse(node.attributes['source-start']!),
        end: int.parse(node.attributes['source-end']!),
        line: int.parse(node.attributes['source-line']!),
      ),
    );
  }
  return List<NotesHeading>.unmodifiable(headings);
}

// 用解析时的行身份附上可靠位置，不替代 Markdown 的标题解释规则。
void _markHeading(md.Node? node, (int, int, int)? position) {
  // 仅原文根行可定位；嵌套生成行没有可靠源范围，因此不标记。
  if (node is! md.Element || position == null) return;
  node.attributes.addAll(<String, String>{
    'source-start': '${position.$1}',
    'source-end': '${position.$2}',
    'source-line': '${position.$3}',
  });
}

// 继承原 ATX 解析，只增加位置；代码块优先级仍由完整块解析器决定。
class _OutlineHeader extends md.HeaderSyntax {
  // 共享本次解析的只读位置表，不跨文档缓存节点。
  const _OutlineHeader(this.positions);
  final Map<md.Line, (int, int, int)> positions;

  // 解析前固定首行，super 会推进游标，因此不能在解析后猜首行。
  @override
  md.Node parse(md.BlockParser parser) {
    final (int, int, int)? position = positions[parser.current];
    final md.Node node = super.parse(parser);
    _markHeading(node, position);
    return node;
  }
}

// Setext 标题使用段落缓冲首行；支持多行标题，不把下划线当作标题位置。
class _OutlineSetext extends md.SetextHeaderSyntax {
  // 与 ATX 共用原始行身份，防止重复文字匹配到别处。
  const _OutlineSetext(this.positions);
  final Map<md.Line, (int, int, int)> positions;

  // 父类决定是否为合法 Setext，当前层只附加源行位置。
  @override
  md.Node? parse(md.BlockParser parser) {
    final (int, int, int)? position = positions[parser.linesToConsume.first];
    final md.Node? node = super.parse(parser);
    _markHeading(node, position);
    return node;
  }
}
