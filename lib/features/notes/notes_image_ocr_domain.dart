// ─────────────────────────────────────────────────────────────
// 文件：lib/features/notes/notes_image_ocr_domain.dart
// 职责：图片文字识别的纯规则：把 OCR 逐行文本整理成可插入正文的 Markdown 文本。
// 对外入口：buildOcrMarkdown、looksLikeCode。
// 取舍：识别结果默认按普通段落插入；整段看着像代码时用代码块包裹，
//       让识别出的代码保持缩进与换行；不猜代码语言，标为 text。
// ─────────────────────────────────────────────────────────────

// #region 文本整理
/// 逐行文本是否整体像代码：含大括号、分号或常见关键字。
///
/// 只用明显的代码信号判断，避免把普通中文段落误当代码块。
bool looksLikeCode(List<String> lines) {
  // 少于两行时不算代码：单行多半是金额或标题。
  if (lines.length < 2) return false;
  int signals = 0;
  for (final String line in lines) {
    if (line.contains('{') || line.contains('}') || line.contains(';')) {
      signals++;
    } else if (RegExp(
      r'\b(function|class|def|import|return|const|let|var|public|void)\b',
    ).hasMatch(line)) {
      signals++;
    }
  }
  // 半数以上行带代码信号才判定为代码。
  return signals * 2 >= lines.length;
}

/// 把 OCR 逐行文本整理成可插入正文的 Markdown。
///
/// 普通文本按原样逐行输出（保留换行）；像代码时用围栏代码块包裹，语言标注为 text。
String buildOcrMarkdown(List<String> lines, {String language = 'text'}) {
  // 空识别结果不生成任何内容，交给调用方提示。
  if (lines.isEmpty) return '';
  // 逐行去掉行尾空白，保留行的原始缩进（代码块靠它保持结构）。
  final List<String> cleaned = lines
      .map((String line) => line.trimRight())
      .toList(growable: false);
  // 普通文本：行与行之间保留换行，不额外加空行以免撑大正文。
  if (!looksLikeCode(cleaned)) return cleaned.join('\n');
  // 代码块：整体用围栏包住，内部缩进原样保留。
  return '```$language\n${cleaned.join('\n')}\n```';
}
// #endregion
