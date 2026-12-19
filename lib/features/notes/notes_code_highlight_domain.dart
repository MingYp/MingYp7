// ─────────────────────────────────────────────────────────────
// 文件：lib/features/notes/notes_code_highlight_domain.dart
// 职责：笔记代码块的轻量语法着色：把代码文本切成关键字/字符串/注释/数字/普通片段。
// 对外入口：NotesCodeTokenKind、NotesCodeSpan、highlightNotesCode。
// 取舍：不引入完整语法解析器，只做按语言关键字与常见字面量的词法着色；
//       未知语言或空语言原样返回普通文本，着色不改变代码文本本身，复制仍得到原文。
// ─────────────────────────────────────────────────────────────

// #region 模型
/// 代码片段类型：决定显示颜色，不改变文本内容。
enum NotesCodeTokenKind {
  /// 普通文本（标识符、运算符、空白等）。
  plain,

  /// 语言关键字。
  keyword,

  /// 字符串或字符字面量。
  string,

  /// 单行或块注释。
  comment,

  /// 数字字面量。
  number,
}

/// 一段着色的代码片段：类型 + 原始文本。
class NotesCodeSpan {
  /// 构造：片段文本保持原样，不丢空格或换行。
  const NotesCodeSpan(this.kind, this.text);

  /// 片段类型。
  final NotesCodeTokenKind kind;

  /// 原始文本片段。
  final String text;
}
// #endregion

// #region 语言关键字
// 常见语言的关键字集合；只覆盖用于着色的保留字，不参与任何语法校验。
const Map<String, Set<String>> _keywords = <String, Set<String>>{
  'dart': <String>{
    'abstract', 'as', 'async', 'await', 'break', 'case', 'catch', 'class',
    'const', 'continue', 'default', 'do', 'dynamic', 'else', 'enum', 'extends',
    'false', 'final', 'finally', 'for', 'if', 'implements', 'import', 'in',
    'is', 'late', 'new', 'null', 'on', 'required', 'return', 'static', 'super',
    'switch', 'this', 'throw', 'true', 'try', 'var', 'void', 'while', 'with',
  },
  'python': <String>{
    'and', 'as', 'assert', 'async', 'await', 'break', 'class', 'continue',
    'def', 'del', 'elif', 'else', 'except', 'False', 'finally', 'for', 'from',
    'global', 'if', 'import', 'in', 'is', 'lambda', 'None', 'nonlocal', 'not',
    'or', 'pass', 'raise', 'return', 'True', 'try', 'while', 'with', 'yield',
  },
  'javascript': <String>{
    'async', 'await', 'break', 'case', 'catch', 'class', 'const', 'continue',
    'default', 'delete', 'do', 'else', 'export', 'extends', 'false', 'finally',
    'for', 'from', 'function', 'if', 'import', 'in', 'instanceof', 'let', 'new',
    'null', 'of', 'return', 'static', 'super', 'switch', 'this', 'throw', 'true',
    'try', 'typeof', 'undefined', 'var', 'void', 'while', 'yield',
  },
  'typescript': <String>{
    'abstract', 'any', 'as', 'async', 'await', 'boolean', 'break', 'case',
    'catch', 'class', 'const', 'continue', 'default', 'else', 'enum', 'export',
    'extends', 'false', 'finally', 'for', 'from', 'function', 'if', 'implements',
    'import', 'in', 'interface', 'let', 'new', 'null', 'number', 'private',
    'protected', 'public', 'readonly', 'return', 'static', 'string', 'super',
    'switch', 'this', 'throw', 'true', 'try', 'type', 'undefined', 'var', 'void',
    'while',
  },
  'java': <String>{
    'abstract', 'boolean', 'break', 'case', 'catch', 'class', 'continue',
    'default', 'do', 'else', 'enum', 'extends', 'false', 'final', 'finally',
    'for', 'if', 'implements', 'import', 'int', 'interface', 'long', 'new',
    'null', 'package', 'private', 'protected', 'public', 'return', 'static',
    'super', 'switch', 'this', 'throw', 'throws', 'true', 'try', 'void', 'while',
  },
  'kotlin': <String>{
    'as', 'break', 'class', 'companion', 'const', 'continue', 'data', 'do',
    'else', 'enum', 'false', 'for', 'fun', 'if', 'import', 'in', 'interface',
    'internal', 'is', 'lateinit', 'null', 'object', 'override', 'package',
    'private', 'protected', 'public', 'return', 'sealed', 'super', 'suspend',
    'this', 'throw', 'true', 'try', 'val', 'var', 'when', 'while',
  },
  'c': <String>{
    'break', 'case', 'char', 'const', 'continue', 'default', 'do', 'double',
    'else', 'enum', 'extern', 'float', 'for', 'if', 'int', 'long', 'return',
    'short', 'sizeof', 'static', 'struct', 'switch', 'typedef', 'union',
    'unsigned', 'void', 'volatile', 'while',
  },
  'cpp': <String>{
    'auto', 'bool', 'break', 'case', 'catch', 'class', 'const', 'continue',
    'default', 'delete', 'do', 'double', 'else', 'enum', 'explicit', 'false',
    'float', 'for', 'friend', 'if', 'inline', 'int', 'long', 'namespace', 'new',
    'nullptr', 'operator', 'private', 'protected', 'public', 'return', 'short',
    'sizeof', 'static', 'struct', 'switch', 'template', 'this', 'throw', 'true',
    'try', 'typedef', 'typename', 'using', 'virtual', 'void', 'while',
  },
  'csharp': <String>{
    'abstract', 'as', 'async', 'await', 'bool', 'break', 'case', 'catch',
    'class', 'const', 'continue', 'default', 'do', 'double', 'else', 'enum',
    'false', 'finally', 'float', 'for', 'foreach', 'if', 'in', 'int', 'interface',
    'namespace', 'new', 'null', 'private', 'protected', 'public', 'readonly',
    'return', 'static', 'string', 'struct', 'switch', 'this', 'throw', 'true',
    'try', 'using', 'var', 'virtual', 'void', 'while',
  },
  'go': <String>{
    'break', 'case', 'chan', 'const', 'continue', 'default', 'defer', 'else',
    'fallthrough', 'false', 'for', 'func', 'go', 'goto', 'if', 'import',
    'interface', 'map', 'nil', 'package', 'range', 'return', 'select', 'struct',
    'switch', 'true', 'type', 'var',
  },
  'rust': <String>{
    'as', 'async', 'await', 'break', 'const', 'continue', 'crate', 'else',
    'enum', 'false', 'fn', 'for', 'if', 'impl', 'in', 'let', 'loop', 'match',
    'mod', 'move', 'mut', 'pub', 'ref', 'return', 'self', 'Self', 'static',
    'struct', 'super', 'trait', 'true', 'type', 'unsafe', 'use', 'where',
    'while',
  },
  'sql': <String>{
    'AND', 'AS', 'ASC', 'BETWEEN', 'BY', 'CASE', 'CREATE', 'DELETE', 'DESC',
    'DISTINCT', 'DROP', 'ELSE', 'END', 'FROM', 'GROUP', 'HAVING', 'IN', 'INDEX',
    'INNER', 'INSERT', 'INTO', 'IS', 'JOIN', 'LEFT', 'LIKE', 'LIMIT', 'NOT',
    'NULL', 'ON', 'OR', 'ORDER', 'OUTER', 'SELECT', 'SET', 'TABLE', 'THEN',
    'UNION', 'UPDATE', 'VALUES', 'WHEN', 'WHERE',
  },
  'bash': <String>{
    'case', 'do', 'done', 'elif', 'else', 'esac', 'export', 'fi', 'for', 'if',
    'in', 'local', 'return', 'then', 'until', 'while',
  },
  'json': <String>{'true', 'false', 'null'},
  'yaml': <String>{'true', 'false', 'null'},
  'markdown': <String>{},
  'html': <String>{},
  'xml': <String>{},
  'css': <String>{},
};

/// 使用 `#` 作为单行注释的语言集合。
const Set<String> _hashCommentLanguages = <String>{'python', 'bash', 'yaml'};

/// 使用 `--` 作为单行注释的语言集合。
const Set<String> _dashCommentLanguages = <String>{'sql'};

/// 支持 `<!-- -->` 注释的标记语言集合。
const Set<String> _markupLanguages = <String>{'html', 'xml'};

/// 把用户选择的语言标签归一为关键字表中的键；未知语言返回空串。
String normalizeNotesCodeLanguage(String language) {
  final String lower = language.trim().toLowerCase();
  // 常见别名映射到同一关键字集合，避免用户写 js/ts 后没有着色。
  switch (lower) {
    case 'js':
      return 'javascript';
    case 'ts':
      return 'typescript';
    case 'c++':
      return 'cpp';
    case 'cs':
      return 'csharp';
    case 'sh':
    case 'shell':
      return 'bash';
    case 'htm':
      return 'html';
    case 'yml':
      return 'yaml';
  }
  // 关键字表里存在的语言直接返回规范名，未知语言返回空串不着色。
  return _keywords.containsKey(lower) ? lower : '';
}
// #endregion

// #region 词法着色
// 标识符起始与后续字符判断：只做 ASCII 级别，足够覆盖主流编程语言。
bool _isIdentifierStart(int code) =>
    (code >= 65 && code <= 90) ||
    (code >= 97 && code <= 122) ||
    code == 95 ||
    code == 36;

bool _isIdentifierPart(int code) =>
    _isIdentifierStart(code) || (code >= 48 && code <= 57);

bool _isDigit(int code) => code >= 48 && code <= 57;

/// 把代码文本按语言切成着色片段；未知语言原样返回普通文本，片段拼接等于原文。
List<NotesCodeSpan> highlightNotesCode(String code, String language) {
  // 空文本没有可着色的内容，返回空列表避免界面构造无意义的 TextSpan。
  if (code.isEmpty) return const <NotesCodeSpan>[];
  final String lang = normalizeNotesCodeLanguage(language);
  final Set<String> keywords = _keywords[lang] ?? const <String>{};
  // 未知语言或不支持关键字的语言不做着色，整段普通文本保留原文。
  if (lang.isEmpty) return <NotesCodeSpan>[NotesCodeSpan(NotesCodeTokenKind.plain, code)];
  final List<NotesCodeSpan> spans = <NotesCodeSpan>[];
  final StringBuffer plain = StringBuffer();
  // 把累计的普通文本输出为一个片段，减少片段数量。
  void flushPlain() {
    // 缓冲为空时无需生成空片段。
    if (plain.isNotEmpty) {
      spans.add(NotesCodeSpan(NotesCodeTokenKind.plain, plain.toString()));
      plain.clear();
    }
  }
  void push(NotesCodeTokenKind kind, String text) {
    // 输出有色片段前先冲刷暂存的普通文本，保持原顺序。
    flushPlain();
    spans.add(NotesCodeSpan(kind, text));
  }
  int i = 0;
  // 从左到右扫描，每一种字面量/注释/标识符都完整消费自己的字符区间。
  while (i < code.length) {
    final int codeUnit = code.codeUnitAt(i);
    final String two = i + 1 < code.length ? code.substring(i, i + 2) : '';
    // HTML/XML 注释跨行：从 <!-- 找到 --> 结束，未闭合则到文本末尾。
    if (_markupLanguages.contains(lang) && code.startsWith('<!--', i)) {
      final int end = code.indexOf('-->', i + 4);
      final int stop = end < 0 ? code.length : end + 3;
      push(NotesCodeTokenKind.comment, code.substring(i, stop));
      i = stop;
      continue;
    }
    // 块注释 /* ... */：未闭合时一直着到末尾，不丢任何字符。
    if (lang != 'python' &&
        lang != 'sql' &&
        !_markupLanguages.contains(lang) &&
        two == '/*') {
      final int end = code.indexOf('*/', i + 2);
      final int stop = end < 0 ? code.length : end + 2;
      push(NotesCodeTokenKind.comment, code.substring(i, stop));
      i = stop;
      continue;
    }
    // 单行注释：按语言选择 //、# 或 --；到行尾不含换行符结束。
    final bool lineComment =
        (!_markupLanguages.contains(lang) &&
            lang != 'sql' &&
            lang != 'python' &&
            lang != 'yaml' &&
            lang != 'bash' &&
            two == '//') ||
        (_hashCommentLanguages.contains(lang) && code[i] == '#') ||
        (_dashCommentLanguages.contains(lang) && two == '--');
    if (lineComment) {
      int end = code.indexOf('\n', i);
      // 找不到换行说明注释延续到文本末尾。
      if (end < 0) end = code.length;
      push(NotesCodeTokenKind.comment, code.substring(i, end));
      i = end;
      continue;
    }
    // 字符串字面量：单/双引号以及 JS/TS 的反引号，允许反斜杠转义；不处理跨行特殊形式。
    final bool quoteChar = code[i] == "'" || code[i] == '"' ||
        ((lang == 'javascript' || lang == 'typescript' || lang == 'go') &&
            code[i] == '`');
    if (quoteChar) {
      final String quote = code[i];
      int end = i + 1;
      bool closed = false;
      // 逐字符寻找成对引号，跳过被反斜杠转义的引号。
      while (end < code.length) {
        // 遇到反斜杠时跳过下一个字符，避免把转义引号当作结束。
        if (code[end] == '\\' && end + 1 < code.length) {
          end += 2;
          continue;
        }
        // 找到未转义的同种引号即闭合，包含该引号。
        if (code[end] == quote) {
          end++;
          closed = true;
          break;
        }
        end++;
      }
      // 未闭合字符串按字符串着色到文本末尾，不让后续代码全部串色。
      push(NotesCodeTokenKind.string, code.substring(i, closed ? end : code.length));
      i = closed ? end : code.length;
      continue;
    }
    // 数字字面量：整数、小数与简单十六进制，不追求完整数值语法。
    if (_isDigit(codeUnit) ||
        (codeUnit == 46 && i + 1 < code.length && _isDigit(code.codeUnitAt(i + 1)))) {
      int end = i;
      // 连续数字、字母（十六进制/指数）与小数点都算在同一数字 token 里。
      while (end < code.length) {
        final int c = code.codeUnitAt(end);
        // 数字、字母、小数点和下划线可延续当前数字 token。
        if (_isDigit(c) ||
            (c >= 65 && c <= 90) ||
            (c >= 97 && c <= 122) ||
            c == 46 ||
            c == 95) {
          end++;
          continue;
        }
        break;
      }
      push(NotesCodeTokenKind.number, code.substring(i, end));
      i = end;
      continue;
    }
    // 标识符/关键字：以字母、下划线或 $ 开头，完整读取后查关键字表。
    if (_isIdentifierStart(codeUnit)) {
      int end = i + 1;
      // 继续消费标识符允许的字符（字母、数字、下划线、$）。
      while (end < code.length && _isIdentifierPart(code.codeUnitAt(end))) {
        end++;
      }
      final String word = code.substring(i, end);
      // SQL 关键字表是大写，比较时按语言决定是否忽略大小写。
      final bool isKeyword = lang == 'sql'
          ? keywords.contains(word.toUpperCase())
          : keywords.contains(word);
      // 关键字着关键字色，其他标识符合并进普通文本。
      if (isKeyword) {
        push(NotesCodeTokenKind.keyword, word);
      } else {
        plain.write(word);
      }
      i = end;
      continue;
    }
    // 其他字符（空白、运算符、标点）原样并入普通文本。
    plain.writeCharCode(codeUnit);
    i++;
  }
  flushPlain();
  return List<NotesCodeSpan>.unmodifiable(spans);
}
// #endregion
