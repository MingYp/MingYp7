// ─────────────────────────────────────────────────────────────
// 文件：lib/features/notes/notes_attachments_domain.dart
// 职责：笔记附件（PDF、压缩包、文档等非图片文件）的纯模型、扩展名白名单、引用格式与正文插入变换。
// 对外入口：NoteAttachment、notesAttachmentExtension、isNotesAttachmentReference、
//           insertNotesAttachment、notesMarkdownAttachmentSources。
// 取舍：附件与图片分开登记，附件只按扩展名与大小校验，不解析内容；正文用
//       `[名称](notes-attachments/<key>.<ext>)` 引用，便于导出与重新定位；
//       单文件上限 20 MiB，白名单外的扩展名直接拒绝，避免把任意可执行文件放进应用私有目录。
// ─────────────────────────────────────────────────────────────

import 'dart:convert';

import 'package:markdown/markdown.dart' as md;

import 'notes_editor_domain.dart';

// #region 附件模型与规则
/// 一个笔记附件：私有身份、扩展名、原文件名与字节数。
class NoteAttachment {
  /// 构造：key 为应用生成的独占身份，originalName 只作显示用。
  const NoteAttachment({
    required this.key,
    required this.extension,
    required this.originalName,
    required this.byteLength,
  });

  /// 独占身份（短随机串），不来自用户文件名。
  final String key;

  /// 规范扩展名（小写，不含点）。
  final String extension;

  /// 用户选择时的原始文件名，仅用于显示。
  final String originalName;

  /// 附件字节数。
  final int byteLength;

  /// 正文与导出共用的相对引用。
  String get reference => 'notes-attachments/$key.$extension';

  /// 显示用摘要：文件名与大小。
  String get displayLabel {
    // 超过 1 MiB 时用 MiB 显示，避免一长串字节数挤占界面。
    final String size = byteLength >= 1024 * 1024
        ? '${(byteLength / 1024 / 1024).toStringAsFixed(1)} MiB'
        : '${(byteLength / 1024).toStringAsFixed(0)} KiB';
    return '$originalName（$size）';
  }
}

/// 允许插入的附件扩展名白名单（不含图片，图片走独立通道）。
const List<String> notesAllowedAttachmentExtensions = <String>[
  'pdf', 'txt', 'md', 'csv', 'json', 'log',
  'zip', 'rar', '7z', 'tar', 'gz',
  'doc', 'docx', 'xls', 'xlsx', 'ppt', 'pptx',
  'epub', 'ics', 'vcf', 'xml', 'yaml', 'yml',
  'apk', 'jar', 'sh', 'py', 'dart', 'js', 'ts', 'java', 'kt', 'c', 'cpp', 'h',
];

/// 单个附件大小上限（20 MiB），超出时拒绝而不是截断。
const int notesMaxAttachmentBytes = 20 * 1024 * 1024;

// 只允许生成的短身份与白名单扩展名；百分号、斜杠与点段都不能混入身份。
final RegExp _attachmentReference = RegExp(
  r'^notes-attachments/([A-Za-z0-9_-]{1,100})\.([a-z0-9]{1,12})$',
);

/// 判断正文引用是否为合法附件引用。
bool isNotesAttachmentReference(String reference) =>
    _attachmentReference.hasMatch(reference);

/// 从文件名解析规范扩展名；不在白名单内返回 null。
String? notesAttachmentExtension(String fileName) {
  final int dot = fileName.lastIndexOf('.');
  // 没有扩展名的文件不支持作为附件。
  if (dot <= 0 || dot == fileName.length - 1) return null;
  final String extension = fileName.substring(dot + 1).toLowerCase();
  // 白名单外的扩展名拒绝，避免把未知/可执行文件放进私有目录。
  if (!notesAllowedAttachmentExtensions.contains(extension)) return null;
  return extension;
}
// #endregion

// #region 正文引用与插入
/// 解析正文里的附件引用（去重、保持首次出现顺序）。
List<String> notesMarkdownAttachmentSources(String content) {
  final md.Document document = md.Document(
    extensionSet: md.ExtensionSet.gitHubFlavored,
    encodeHtml: false,
  );
  final List<md.Node> stack = document
      .parseLines(const LineSplitter().convert(content))
      .reversed
      .toList();
  final List<String> sources = <String>[];
  // 显式栈遍历，避免深层嵌套递归溢出。
  while (stack.isNotEmpty) {
    final md.Node node = stack.removeLast();
    // 非元素节点没有链接信息。
    if (node is! md.Element) continue;
    // 只关心链接与图片的地址；图片不属于附件通道。
    if (node.tag != 'a') continue;
    final String? href = node.attributes['href'];
    // 不是附件引用时忽略，普通外链保持原样。
    if (href == null || !isNotesAttachmentReference(href)) continue;
    if (!sources.contains(href)) sources.add(href);
  }
  return List<String>.unmodifiable(sources);
}

/// 在正文的选区处插入附件引用行；选区为空时插入到光标处。
///
/// 生成 `[文件名](notes-attachments/<key>.<ext>)` 文本；正文变化后由页面统一更新选区。
NotesEditorChange insertNotesAttachment(
  String content, {
  required int selectionStart,
  required int selectionEnd,
  required NoteAttachment attachment,
}) {
  final int first = selectionStart < 0 || selectionStart > content.length
      ? content.length
      : selectionStart;
  final int second = selectionEnd < 0 || selectionEnd > content.length
      ? content.length
      : selectionEnd;
  final int start = first < second ? first : second;
  final int end = first < second ? second : first;
  // 引用文本使用原文件名；含括号或换行时用 Markdown 转义避免破坏链接语法。
  final String label = attachment.originalName
      .replaceAll('\\', '\\\\')
      .replaceAll('[', '\\[')
      .replaceAll(']', '\\]')
      .replaceAll('\n', ' ');
  final String link = '[$label](${attachment.reference})';
  final String next = content.replaceRange(start, end, link);
  // 光标停在引用之后，方便继续输入文字。
  final int cursor = start + link.length;
  return NotesEditorChange(
    text: next,
    selectionStart: cursor,
    selectionEnd: cursor,
  );
}
// #endregion
