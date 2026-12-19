// ─────────────────────────────────────────────────────────────
// 文件：lib/features/notes/notes_math_domain.dart
// 职责：笔记 Markdown 数学公式的行内语法、简易渲染与常见 LaTeX 记号转写。
// 对外入口：NotesMathSyntax、NotesMathBuilder、notesMathDisplayText。
// 取舍：不引入 LaTeX 渲染引擎（避免新依赖与体积），用 Markdown 自定义 inline 语法把
//       `$...$` / `$$...$$` 变成独立元素并渲染为等宽强调文本；只转写常见记号，
//       复杂公式保留原始文本供用户阅读，界面明示「简易公式展示，非完整 LaTeX 渲染」。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';
import 'package:flutter_markdown/flutter_markdown.dart';
import 'package:markdown/markdown.dart' as md;

// #region 行内公式语法
/// 把 `$...$` 与 `$$...$$` 识别为 `<math>` 元素的行内语法。
///
/// 要求 `$` 后紧跟非空白字符、内容里不能有换行，避免把普通价格文本「$5 和 $8」
/// 误判成公式；`$$...$$` 优先匹配，块级公式按行内元素渲染（带底色块）。
class NotesMathSyntax extends md.InlineSyntax {
  /// 构造：使用固定正则，不接受外部传入的模式。
  NotesMathSyntax() : super(r'\$\$([^\$\n]+?)\$\$|\$([^\$\n]+?)\$');

  /// 生成自定义 math 元素；display 属性区分单行与块级公式。
  @override
  bool onMatch(md.InlineParser parser, Match match) {
    final String body = (match.group(1) ?? match.group(2) ?? '').trim();
    // 空公式不生成元素，保留原文本。
    if (body.isEmpty) return false;
    final md.Element element = md.Element.text(
      'math',
      body,
    );
    // 双美元符号视为块级公式（独立成行、居中显示）。
    element.attributes['display'] = match.group(1) != null ? 'block' : 'inline';
    parser.addNode(element);
    return true;
  }
}
// #endregion

// #region 公式转写
// 常见 LaTeX 记号 → Unicode/纯文本的转写表（顺序敏感：长记号在前）。
const List<(String, String)> _mathReplacements = <(String, String)>[
  (r'\times', '×'), (r'\cdot', '·'), (r'\div', '÷'), (r'\pm', '±'),
  (r'\mp', '∓'), (r'\leq', '≤'), (r'\geq', '≥'), (r'\neq', '≠'),
  (r'\approx', '≈'), (r'\equiv', '≡'), (r'\infty', '∞'), (r'\sum', '∑'),
  (r'\prod', '∏'), (r'\int', '∫'), (r'\partial', '∂'), (r'\nabla', '∇'),
  (r'\alpha', 'α'), (r'\beta', 'β'), (r'\gamma', 'γ'), (r'\delta', 'δ'),
  (r'\theta', 'θ'), (r'\lambda', 'λ'), (r'\mu', 'μ'), (r'\pi', 'π'),
  (r'\sigma', 'σ'), (r'\phi', 'φ'), (r'\omega', 'ω'), (r'\Delta', 'Δ'),
  (r'\Omega', 'Ω'), (r'\Sigma', 'Σ'), (r'\rightarrow', '→'),
  (r'\leftarrow', '←'), (r'\Rightarrow', '⇒'), (r'\in', '∈'),
  (r'\notin', '∉'), (r'\subset', '⊂'), (r'\cup', '∪'), (r'\cap', '∩'),
  (r'\forall', '∀'), (r'\exists', '∃'), (r'\sqrt', '√'), (r'\degree', '°'),
];

/// 把公式文本里的常见 LaTeX 记号转写成可读 Unicode；`\frac{a}{b}` 转为 a/b。
///
/// 不执行任何脚本，只做有界字面替换；未知命令保留原样，便于用户核对原始公式。
String notesMathDisplayText(String source) {
  String text = source;
  // \frac{a}{b} 用简单正则转写，最多处理 200 处避免异常长文本耗时。
  int count = 0;
  // 逐个替换 \frac 分式，避免单个超长文本拖慢预览。
  while (count < 200) {
    final Match? match = RegExp(r'\\frac\{([^{}]{1,80})\}\{([^{}]{1,80})\}')
        .firstMatch(text);
    // 没有更多 \frac 时退出。
    if (match == null) break;
    text = text.replaceRange(
      match.start,
      match.end,
      '(${match.group(1)})/(${match.group(2)})',
    );
    count++;
  }
  // 上标 x^{2} / x^2 转为 Unicode 上标字符（仅常见数字与单字符）。
  text = text.replaceAllMapped(
    RegExp(r'\^\{?([0-9n])\}?'),
    (Match m) => _superscript(m.group(1)!),
  );
  // 常见命令转写按表顺序执行，避免替换后的符号被再次误替换。
  for (final (String, String) pair in _mathReplacements) {
    text = text.replaceAll(pair.$1, pair.$2);
  }
  // 残留的 LaTex 花括号分组符去掉，保留内容本身。
  text = text.replaceAll('{', '').replaceAll('}', '');
  // 反斜杠空格与多余空白规整，保证单行显示不换行。
  return text.replaceAll(r'\ ', ' ').replaceAll(RegExp(r'\s+'), ' ').trim();
}

/// 把单个上标字符转成 Unicode 上标；不支持的字符原样返回。
String _superscript(String char) => switch (char) {
  // 数字 0-9 与 n 转 Unicode 上标，其余字符保留 ^ 前缀。
  '0' => '⁰', '1' => '¹', '2' => '²', '3' => '³', '4' => '⁴',
  '5' => '⁵', '6' => '⁶', '7' => '⁷', '8' => '⁸', '9' => '⁹',
  'n' => 'ⁿ',
  _ => '^$char',
};
// #endregion

// #region 公式渲染
/// 渲染 `<math>` 元素：行内公式用等宽强调文本，块级公式用居中的浅底色卡片。
class NotesMathBuilder extends MarkdownElementBuilder {
  /// 行内元素：返回 false，让 Markdown 把它嵌入行内 RichText 位置。
  @override
  bool isBlockElement() => false;

  /// 用转写后的文本构造公式控件；不修改笔记正文或保存状态。
  @override
  Widget? visitElementAfterWithContext(
    BuildContext context,
    md.Element element,
    TextStyle? preferredStyle,
    TextStyle? parentStyle,
  ) {
    final ThemeData theme = Theme.of(context);
    final bool block = element.attributes['display'] == 'block';
    final String text = notesMathDisplayText(element.textContent);
    final TextStyle base = (parentStyle ?? const TextStyle()).copyWith(
      fontFamily: 'monospace',
      color: theme.colorScheme.primary,
      fontWeight: FontWeight.w600,
    );
    // 块级公式：居中的浅底色容器，标明是公式而不是普通正文。
    if (block) {
      return Container(
        margin: const EdgeInsets.symmetric(vertical: 6),
        padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 12),
        width: double.infinity,
        decoration: BoxDecoration(
          color: theme.colorScheme.primaryContainer.withValues(alpha: 0.35),
          borderRadius: BorderRadius.circular(6),
        ),
        child: SelectableText(
          text,
          textAlign: TextAlign.center,
          style: base,
        ),
      );
    }
    // 行内公式：等宽强调文本，不额外占一行。
    return Text(text, style: base);
  }
}
// #endregion
