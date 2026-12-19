// ─────────────────────────────────────────────────────────────
// 文件：lib/features/notes/notes_editor_domain.dart
// 职责：纯 Markdown 文本变换与编辑统计；不依赖 Flutter、文件、数据库或时钟。
// 对外入口：NotesMarkdownTool、NotesEditorChange、applyNotesMarkdownTool、applyNotesCodeBlock、notesCodeBlockLanguages、
//           NotesEditorStatistics、notesEditorStatistics，以及标签输入编解码。
// 取舍：选区使用 Dart/Flutter 共用的 UTF-16 偏移；操作只返回新值，
//       是否应用及显式保存仍由页面决定。字数按非空白 Unicode 码点统计，
//       包含 Markdown 标记，不宣称是渲染后的字数或字素簇数量。
// ─────────────────────────────────────────────────────────────

// #region 纯编辑数据
/// 常用 Markdown 操作；枚举不携带控件，方便调用者独立检查文本结果。
enum NotesMarkdownTool {
  /// 一级标题；对已为一级标题的选中行再次操作可还原正文。
  heading,

  /// 加粗；已有匹配标记时还原，不重复叠加相同外壳。
  bold,

  /// 斜体；只处理明确的单星号外壳，不猜测整个 Markdown 语法树。
  italic,

  /// 引用；针对选中行操作，不破坏未选中的段落。
  quote,

  /// 无序列表；统一使用短横线，降低输入成本。
  bulletList,

  /// 有序列表；选区接着上方连续列表的序号往后排，不再每次都从 1 开始。
  numberedList,

  /// 未完成的任务列表；保留已有任务正文而不叠加列表标记。
  taskList,

  /// 行内代码；适用于短文本，不自动解释代码内容。
  inlineCode,

  /// 围栏代码块；仅包装原文，不判断语言或更改缩进。
  codeBlock,

  /// 链接；选中 URL 占位供用户明确填写，不自动打开外部地址。
  link,

  /// 删除线；成对使用 ~~ 包裹，再次点击可还原。
  strikethrough,

  /// 分割线；在光标处插入单独一行的 ---，不删除已选中的文字。
  horizontalRule,

  /// 表格；在光标处插入 3 列 Markdown 表格模板。
  table,

  /// 数学公式；选中文字用 $...$ 包裹为行内公式，无选中时插入示例公式。
  math,
}

/// 一次无副作用的文本编辑结果；选区偏移指向返回的 text。
class NotesEditorChange {
  /// 同时保存文本与选区，避免控件先后更新造成光标跳到末尾。
  const NotesEditorChange({
    required this.text,
    required this.selectionStart,
    required this.selectionEnd,
  });

  /// 变换后的完整 Markdown 原文；调用方决定是否应用。
  final String text;

  /// 变换后的选区起点（UTF-16）；起点不会超过终点。
  final int selectionStart;

  /// 变换后的选区终点（UTF-16）；空选区表示插入光标。
  final int selectionEnd;
}

/// 编辑统计快照；统计口径与 UI 分离，用户可自己检查边界。
class NotesEditorStatistics {
  /// 统计只存值，不监听文本或读取任何外部状态。
  const NotesEditorStatistics({required this.characters, required this.lines});

  /// 非空白 Unicode 码点数量；包含 Markdown 标记，不按 UTF-16 双算汉字补充区。
  final int characters;

  /// 原文行数；空正文为零行，末尾换行也保留其空行。
  final int lines;
}

// 使用明确的 Unicode 空白码点，避免敲字时为每个字符分配字符串并运行正则。
// 口径与 Dart 的常见空白规则一致；只用于统计，不删除或规范化正文。
bool _isEditorWhitespace(int rune) =>
    (rune >= 0x09 && rune <= 0x0d) ||
    rune == 0x20 ||
    rune == 0x85 ||
    rune == 0xa0 ||
    rune == 0x1680 ||
    (rune >= 0x2000 && rune <= 0x200a) ||
    rune == 0x2028 ||
    rune == 0x2029 ||
    rune == 0x202f ||
    rune == 0x205f ||
    rune == 0x3000 ||
    rune == 0xfeff;

/// 统计非空白字数与原文行数，不去除 Markdown 标记或折叠正文。
NotesEditorStatistics notesEditorStatistics(String text) {
  int characters = 0;
  int lines = text.isEmpty ? 0 : 1;
  for (final int rune in text.runes) {
    if (!_isEditorWhitespace(rune)) characters++;
    if (rune == 10) lines++;
  }
  return NotesEditorStatistics(characters: characters, lines: lines);
}
// #endregion

// #region 标签无损输入
/// 标签输入的纯解析结果；错误和已解析数据分开，页面不能静默保存半个名称。
class NotesEditorTags {
  /// 防止调用方修改解析快照；不在纯模型内弹窗或写数据库。
  NotesEditorTags({required Iterable<String> tags, this.error})
    : tags = Set<String>.unmodifiable(tags);

  /// 去空去重后的完整标签；只有 error 为 null 时才可用于保存。
  final Set<String> tags;

  /// 引号结构错误的中文原因；原始输入由页面继续保留供修正。
  final String? error;
}

// 沿用原空格/逗号分隔规则；带这些字符的完整标签通过双引号无损表示。
final RegExp _tagInputSeparator = RegExp(r'[\s,，]');

/// 为已有标签生成可编辑文本；对分隔符、双引号和反斜线做明确转义。
String formatNotesEditorTags(Iterable<String> tags) => tags
    .map((tag) {
      if (!_tagInputSeparator.hasMatch(tag) &&
          !tag.contains('"') &&
          !tag.contains('\\')) {
        return tag;
      }
      final String escaped = tag
          .replaceAll('\\', '\\\\')
          .replaceAll('"', '\\"');
      return '"$escaped"';
    })
    .join(' ');

/// 解析旧分隔输入与双引号名称；坏引号拒绝保存，不擅自拆坏已有标签。
NotesEditorTags parseNotesEditorTags(String text) {
  final Set<String> tags = <String>{};
  int offset = 0;
  while (offset < text.length) {
    if (_tagInputSeparator.hasMatch(text[offset])) {
      offset++;
      continue;
    }
    final StringBuffer name = StringBuffer();
    if (text[offset] == '"') {
      offset++;
      bool closed = false;
      while (offset < text.length) {
        final String character = text[offset++];
        if (character == '"') {
          closed = true;
          break;
        }
        if (character == '\\' &&
            offset < text.length &&
            (text[offset] == '"' || text[offset] == '\\')) {
          name.write(text[offset++]);
        } else {
          name.write(character);
        }
      }
      if (!closed) return NotesEditorTags(tags: tags, error: '标签的双引号尚未闭合');
      if (offset < text.length && !_tagInputSeparator.hasMatch(text[offset])) {
        return NotesEditorTags(tags: tags, error: '双引号标签后请用空格或逗号分隔');
      }
    } else {
      // 未加引号的输入沿用旧语义，名称中间的引号/反斜线不被自动删除。
      while (offset < text.length &&
          !_tagInputSeparator.hasMatch(text[offset])) {
        name.write(text[offset++]);
      }
    }
    final String normalized = name.toString().trim();
    if (normalized.isNotEmpty) tags.add(normalized);
  }
  return NotesEditorTags(tags: tags);
}
// #endregion

// #region 公共变换入口
/// 对原文和选区执行指定操作；失效选区落到末尾，反向选区先规范化。
NotesEditorChange applyNotesMarkdownTool(
  String text, {
  required int selectionStart,
  required int selectionEnd,
  required NotesMarkdownTool tool,
}) {
  final int first = _boundOffset(selectionStart, text.length);
  final int second = _boundOffset(selectionEnd, text.length);
  final int start = first < second ? first : second;
  final int end = first < second ? second : first;
  // 按格式化方式分成两类：加粗/斜体/代码/链接是「就地包裹」，
  // 标题/引用/列表是「逐行加前缀」——后者必须按行首处理，不能只包住选区两端。
  switch (tool) {
    case NotesMarkdownTool.bold:
      // 成对包裹标记，光标落在原文两侧之外，方便继续输入。
      return _wrap(text, start, end, '**', '**', '加粗文字');
    case NotesMarkdownTool.italic:
      // 斜体用单星号，与加粗的「**」区分。
      return _wrap(text, start, end, '*', '*', '斜体文字');
    case NotesMarkdownTool.inlineCode:
      // 行内代码用反引号包裹，里面的文本不做任何 Markdown 解释。
      return _wrap(text, start, end, '`', '`', '代码');
  case NotesMarkdownTool.strikethrough:
  // 删除线用双波浪号成对包裹，再次点击可还原。
  return _wrap(text, start, end, '~~', '~~', '删除线文字');
  case NotesMarkdownTool.math:
  // 行内公式用美元符号成对包裹；无选中时插入示例公式供用户改写。
  return _wrap(text, start, end, r'$', r'$', 'E=mc^2');
    case NotesMarkdownTool.horizontalRule:
      // 分割线独立成行，在光标处插入且不覆盖已选文字。
      return _insertBlockAt(text, start, '---');
    case NotesMarkdownTool.table:
      // 表格模板 3 列 2 行，第一行留给表头，后续由用户填写。
      return _insertBlockAt(
        text,
        start,
        '| 列 1 | 列 2 | 列 3 |\n| --- | --- | --- |\n|  |  |  |\n|  |  |  |',
      );
    case NotesMarkdownTool.codeBlock:
      // 边界补换行只发生在包裹附近，代码正文始终原样保留。
      final String before = start > 0 && text[start - 1] != '\n' ? '\n' : '';
      final String after = end < text.length && text[end] != '\n' ? '\n' : '';
      return _wrap(text, start, end, '$before```\n', '\n```$after', '代码');
    // 链接：保留选中文字作为标签，并把地址占位替换成可编辑选区。
    case NotesMarkdownTool.link:
      final String label = start == end ? '链接文字' : text.substring(start, end);
      const String url = 'https://';
      final String replacement = '[$label]($url)';
      final int urlStart = start + label.length + 3;
      return NotesEditorChange(
        text: text.replaceRange(start, end, replacement),
        selectionStart: urlStart,
        selectionEnd: urlStart + url.length,
      );
    case NotesMarkdownTool.heading:
      // 以下几种都按行加前缀；共同交给 _prefixLines 处理多行选区的每一行。
    case NotesMarkdownTool.quote:
      // 引用：每行前加「> 」。
    case NotesMarkdownTool.bulletList:
      // 无序列表：每行前加「- 」。
    case NotesMarkdownTool.numberedList:
      // 有序列表：逐行编号。
    case NotesMarkdownTool.taskList:
      // 任务列表：每行前加「- [ ] 」。
      return _prefixLines(text, start, end, tool);
  }
}

// 可选代码块语言清单；空串表示不标注语言，其余使用常见小写标识。
const List<String> notesCodeBlockLanguages = <String>[
  '',
  'dart',
  'python',
  'javascript',
  'typescript',
  'java',
  'kotlin',
  'c',
  'cpp',
  'csharp',
  'go',
  'rust',
  'html',
  'css',
  'sql',
  'json',
  'bash',
  'xml',
  'yaml',
  'markdown',
];

/// 把选区包装成带可选语言的围栏代码块；空选区插入占位文字并选中它。
NotesEditorChange applyNotesCodeBlock(
  String text, {
  required int selectionStart,
  required int selectionEnd,
  required String language,
}) {
  final int first = _boundOffset(selectionStart, text.length);
  final int second = _boundOffset(selectionEnd, text.length);
  final int start = first < second ? first : second;
  final int end = first < second ? second : first;
  // 只接受清单内的语言标识，防止把任意文字写进围栏信息串。
  final String safeLanguage = notesCodeBlockLanguages.contains(language)
      ? language
      : '';
  // 围栏前后各保证一个换行，避免与相邻段落粘在同一行。
  final String before = start > 0 && text[start - 1] != '\n' ? '\n' : '';
  final String after = end < text.length && text[end] != '\n' ? '\n' : '';
  final String body = start == end ? '在这里写代码' : text.substring(start, end);
  final String opening = '```$safeLanguage\n';
  final String replacement = '$before$opening$body\n```$after';
  final int contentStart = start + before.length + opening.length;
  return NotesEditorChange(
    text: text.replaceRange(start, end, replacement),
    selectionStart: contentStart,
    selectionEnd: contentStart + body.length,
  );
}

// 在光标处插入独立成行的块；只插入、不删除选区，避免误吞用户已选中的内容。
NotesEditorChange _insertBlockAt(String text, int offset, String block) {
  final String before = offset > 0 && text[offset - 1] != '\n' ? '\n' : '';
  final String after = offset < text.length && text[offset] != '\n' ? '\n' : '';
  final String insertion = '$before$block$after';
  final int cursor = offset + before.length + block.length;
  return NotesEditorChange(
    text: text.replaceRange(offset, offset, insertion),
    selectionStart: cursor,
    selectionEnd: cursor,
  );
}

// 负值表示控件暂无有效选区；使用末尾而不是覆盖首字符。
int _boundOffset(int offset, int length) {
  if (offset < 0 || offset > length) return length;
  return offset;
}

// 选中已有标记或标记内部时都可解包；空选区插入可替换的中文占位。
NotesEditorChange _wrap(
  String text,
  int start,
  int end,
  String prefix,
  String suffix,
  String placeholder,
) {
  final String selected = text.substring(start, end);
  final bool selectedBold =
      prefix == '*' &&
      selected.startsWith('**') &&
      selected.endsWith('**') &&
      !selected.startsWith('***') &&
      !selected.endsWith('***');
  if (!selectedBold &&
      selected.length >= prefix.length + suffix.length &&
      selected.startsWith(prefix) &&
      selected.endsWith(suffix)) {
    final String inner = selected.substring(
      prefix.length,
      selected.length - suffix.length,
    );
    return NotesEditorChange(
      text: text.replaceRange(start, end, inner),
      selectionStart: start,
      selectionEnd: start + inner.length,
    );
  }
  // 单星号不要把加粗外壳当斜体解包；复杂嵌套只按本次明确边界处理。
  final bool insideBold =
      prefix == '*' &&
      start >= 2 &&
      end + 2 <= text.length &&
      text.substring(start - 2, start) == '**' &&
      text.substring(end, end + 2) == '**' &&
      (start < 3 || text[start - 3] != '*') &&
      (end + 2 == text.length || text[end + 2] != '*');
  if (!insideBold &&
      start >= prefix.length &&
      end + suffix.length <= text.length &&
      text.substring(start - prefix.length, start) == prefix &&
      text.substring(end, end + suffix.length) == suffix) {
    return NotesEditorChange(
      text: text.replaceRange(
        start - prefix.length,
        end + suffix.length,
        selected,
      ),
      selectionStart: start - prefix.length,
      selectionEnd: end - prefix.length,
    );
  }
  final String inner = start == end ? placeholder : selected;
  return NotesEditorChange(
    text: text.replaceRange(start, end, '$prefix$inner$suffix'),
    selectionStart: start + prefix.length,
    selectionEnd: start + prefix.length + inner.length,
  );
}
// #endregion

// #region 按行变换
// 同类前缀再次点击还原；列表之间切换只替换前缀，不重复叠加条目外壳。
RegExp _requestedPrefix(NotesMarkdownTool tool) => switch (tool) {
  NotesMarkdownTool.heading => RegExp(r'^# '),
  NotesMarkdownTool.quote => RegExp(r'^> '),
  NotesMarkdownTool.bulletList => RegExp(r'^[-+*] (?!\[[ xX]\] )'),
  NotesMarkdownTool.numberedList => RegExp(r'^\d+\. '),
  NotesMarkdownTool.taskList => RegExp(r'^[-+*] \[[ xX]\] '),
  _ => RegExp(r'(?!)'),
};

// 不吞缩进，避免把代码缩进当普通列表；只识别行首明确的 Markdown 前缀。
RegExp _replaceablePrefix(NotesMarkdownTool tool) => switch (tool) {
  NotesMarkdownTool.heading => RegExp(r'^#{1,6} '),
  NotesMarkdownTool.quote => RegExp(r'^> '),
  _ => RegExp(r'^(?:[-+*] (?:\[[ xX]\] )?|\d+\. )'),
};

// 从 lineStart 往回数「紧邻上方的有序列表条目」，用最大编号作为偏移。
// 只跨越连续的有序列表行，遇到空行或其他内容立即停止——那是另一个列表。
int _precedingNumberedCount(String text, int lineStart) {
  if (lineStart <= 0) return 0;
  final RegExp numbered = RegExp(r'^\s*(\d+)\. ');
  int cursor = lineStart;
  int maxNumber = 0;
  while (cursor > 0) {
    // 上一行的结束位置（不含换行符）。
    final int prevEnd = cursor - 1;
    final int prevStart = prevEnd == 0
        ? 0
        : text.lastIndexOf('\n', prevEnd - 1) + 1;
    final String line = text.substring(prevStart, prevEnd);
    if (line.trim().isEmpty) break;
    final RegExpMatch? match = numbered.firstMatch(line);
    if (match == null) break;
    final int number = int.tryParse(match.group(1)!) ?? 0;
    if (number > maxNumber) maxNumber = number;
    cursor = prevStart;
  }
  return maxNumber;
}

// 行操作映射每个端点，不用全选整篇，从而保留用户输入位置及未选中的行。
NotesEditorChange _prefixLines(
  String text,
  int start,
  int end,
  NotesMarkdownTool tool,
) {
  final int lineStart = start == 0 ? 0 : text.lastIndexOf('\n', start - 1) + 1;
  // 选区恰好停在下一行开头时，不应把未选中的下一行也变成列表。
  final int lastSelected = end > start && text[end - 1] == '\n' ? end - 1 : end;
  final int newline = text.indexOf('\n', lastSelected);
  final int lineEnd = newline < 0 ? text.length : newline;
  final List<String> lines = text.substring(lineStart, lineEnd).split('\n');
  final RegExp wanted = _requestedPrefix(tool);
  final RegExp replaceable = _replaceablePrefix(tool);
  final bool remove = lines.every((line) => wanted.hasMatch(line));
  // 有序列表要接着上方同段列表的序号：只选区从 1 编号会让同段列表全是 1，
  // 这正是「怎么点都是 1 开头」的原因，所以先回头数出已有条数。
  final int numberOffset = tool == NotesMarkdownTool.numberedList && !remove
      ? _precedingNumberedCount(text, lineStart)
      : 0;
  final StringBuffer result = StringBuffer();
  int oldOffset = lineStart;
  int newOffset = lineStart;
  int mappedStart = start;
  int mappedEnd = end;
  for (int index = 0; index < lines.length; index++) {
    final String line = lines[index];
    final RegExpMatch? match = (remove ? wanted : replaceable).firstMatch(line);
    final int removed = match?.end ?? 0;
    final String prefix = remove
        ? ''
        : switch (tool) {
            NotesMarkdownTool.heading => '# ',
            NotesMarkdownTool.quote => '> ',
            NotesMarkdownTool.bulletList => '- ',
            NotesMarkdownTool.numberedList => '${numberOffset + index + 1}. ',
            NotesMarkdownTool.taskList => '- [ ] ',
            _ => '',
          };
    final String originalBody = line.substring(removed);
    // 空行插入占位并选中，避免用户不知道要在标记后输入。
    final bool placeholder = !remove && originalBody.isEmpty && start == end;
    final String body = placeholder
        ? (tool == NotesMarkdownTool.heading ? '标题' : '内容')
        : originalBody;
    final String changed = '$prefix$body';
    if (start >= oldOffset && start <= oldOffset + line.length) {
      final int relative = start - oldOffset - removed;
      mappedStart = newOffset + prefix.length + (relative < 0 ? 0 : relative);
      if (placeholder) mappedStart = newOffset + prefix.length;
    }
    if (end >= oldOffset && end <= oldOffset + line.length) {
      final int relative = end - oldOffset - removed;
      mappedEnd = newOffset + prefix.length + (relative < 0 ? 0 : relative);
      if (placeholder) mappedEnd = newOffset + changed.length;
    }
    result.write(changed);
    if (index < lines.length - 1) result.write('\n');
    oldOffset += line.length + 1;
    newOffset += changed.length + 1;
  }
  final String replacement = result.toString();
  if (end > lineEnd) {
    mappedEnd = end + replacement.length - (lineEnd - lineStart);
  }
  return NotesEditorChange(
    text: text.replaceRange(lineStart, lineEnd, replacement),
    selectionStart: mappedStart,
    selectionEnd: mappedEnd,
  );
}
// #endregion
