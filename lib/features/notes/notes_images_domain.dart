// ─────────────────────────────────────────────────────────────
// 职责：笔记图片的纯值模型、规范引用、格式识别与光标插入变换。
// 对外入口：NoteImage、NotesImageBytes、格式/插入函数及与预览同配置的 AST 图片校验。
// 取舍：正文用稳定相对图片路径，ZIP 可原样保留引用；所有权由仓库按 note_id 校验。
//       本层不读文件、不取时钟、不解码像素，避免 domain 隐藏副作用。
// ─────────────────────────────────────────────────────────────

import 'dart:convert';
import 'dart:typed_data';

import 'package:markdown/markdown.dart' as md;

import 'notes_editor_domain.dart';

// #region 附件纯值及规范引用
/// 已登记或会话暂存的图片信息；不持有磁盘对象或公开绝对路径。
class NoteImage {
  /// 身份来自仓库独占目录，原名仅作提示，不能参与磁盘路径生成。
  const NoteImage({
    required this.key,
    required this.extension,
    required this.originalName,
    required this.byteLength,
  });

  /// 全局独占标识；读取仍必须同时核对所属笔记，不靠难猜标识充当权限。
  final String key;

  /// 原始格式的规范扩展名；JPEG 统一使用 jpg，不改变文件字节。
  final String extension;

  /// 用户选中文件的显示名，不可用于构建私有路径。
  final String originalName;

  /// 保存时的原始字节数，缺失或截断不能被当作可用附件。
  final int byteLength;

  /// ZIP 与 Markdown 共用的相对路径，不随正文副本目录变化。
  String get reference => 'notes-images/$key.$extension';
}

/// 一次图片读取的值快照，供导出层编码 ZIP 而不借用可变化的磁盘路径。
class NotesImageBytes {
  /// 私有读取结果只暴露只读视图，避免复制大图；模型内部不执行任何读取。
  NotesImageBytes({required this.image, required Uint8List bytes})
    : bytes = bytes.asUnmodifiableView();

  /// 已复核所有权的图片信息。
  final NoteImage image;

  /// 原始图片内容；不压缩、不转码或丢弃动画帧。
  final Uint8List bytes;
}

// 只允许生成器的短身份和已支持格式；百分号、斜线和点段均不能混入身份。
final RegExp _imageReference = RegExp(
  r'^notes-images/(image_[A-Za-z0-9_-]{1,100})\.(jpg|png|webp|gif)$',
);

/// 判断规范私有引用；调用方不能将未知/越界路径交给普通 File 读取。
bool isNotesImageReference(String reference) =>
    _imageReference.hasMatch(reference);

/// 保留命名空间的宽检测，用于拒绝编码穿越、绝对路径或伪造 scheme 的私有引用。
bool mentionsNotesImageNamespace(String reference) {
  String decoded = reference;
  // 有限两次解码只用来识别保留命名空间；最终规范匹配仍使用未解码原串。
  for (int index = 0; index < 2; index++) {
    try {
      decoded = Uri.decodeComponent(decoded);
    } on FormatException {
      break;
    }
  }
  return decoded.toLowerCase().contains('notes-images');
}

/// 校验身份/扩展名，元数据异常不能扩展读写或清理范围。
bool isValidNoteImage(NoteImage image) =>
    isNotesImageReference(image.reference) && image.byteLength > 0;
// #endregion

// #region 原始图片格式与正文插入
/// 依据原始签名识别常见格式，不信任来源文件名或选择器的扩展名筛选。
String? notesImageExtension(List<int> bytes) {
  if (bytes.length >= 3 &&
      bytes[0] == 0xff &&
      bytes[1] == 0xd8 &&
      bytes[2] == 0xff) {
    return 'jpg';
  }
  const List<int> png = <int>[137, 80, 78, 71, 13, 10, 26, 10];
  if (bytes.length >= png.length) {
    bool matches = true;
    for (int index = 0; index < png.length; index++) {
      if (bytes[index] != png[index]) matches = false;
    }
    if (matches) return 'png';
  }
  if (bytes.length >= 6 &&
      bytes[0] == 71 &&
      bytes[1] == 73 &&
      bytes[2] == 70 &&
      bytes[3] == 56 &&
      (bytes[4] == 55 || bytes[4] == 57) &&
      bytes[5] == 97) {
    return 'gif';
  }
  if (bytes.length >= 12 &&
      bytes[0] == 82 &&
      bytes[1] == 73 &&
      bytes[2] == 70 &&
      bytes[3] == 70 &&
      bytes[8] == 87 &&
      bytes[9] == 69 &&
      bytes[10] == 66 &&
      bytes[11] == 80) {
    return 'webp';
  }
  return null;
}

/// 在规范化选区插入单独图片段落；原名不参与 Markdown，防止括号/换行注入。
NotesEditorChange insertNotesImage(
  String content, {
  required int selectionStart,
  required int selectionEnd,
  required NoteImage image,
}) {
  if (!isValidNoteImage(image)) throw const FormatException('图片引用无效');
  final int first = selectionStart < 0 || selectionStart > content.length
      ? content.length
      : selectionStart;
  final int second = selectionEnd < 0 || selectionEnd > content.length
      ? content.length
      : selectionEnd;
  final int start = first < second ? first : second;
  final int end = first < second ? second : first;
  final String before = start > 0 && content[start - 1] != '\n' ? '\n' : '';
  final String after = end < content.length && content[end] != '\n' ? '\n' : '';
  final String replacement = '$before![图片](${image.reference})\n$after';
  return NotesEditorChange(
    text: content.replaceRange(start, end, replacement),
    selectionStart: start + replacement.length,
    selectionEnd: start + replacement.length,
  );
}

/// 预览与导出共用的 Markdown 扩展集，不让代码转义/引用式图片的解释出现两套规则。
md.ExtensionSet get notesMarkdownExtensionSet => md.ExtensionSet.gitHubFlavored;

/// 用与 Flutter Markdown 相同的纯 AST 提取实际图片，不自制正则剥代码或猜引用语法。
List<String> notesMarkdownImageSources(String content) {
  final md.Document document = md.Document(
    extensionSet: notesMarkdownExtensionSet,
    encodeHtml: false,
  );
  final List<md.Node> stack = document
      .parseLines(const LineSplitter().convert(content))
      .reversed
      .toList();
  final List<String> sources = <String>[];
  // 显式栈避免额外递归深度；code/转义文本没有 img 节点，引用式图片由解析器完整解析。
  while (stack.isNotEmpty) {
    final md.Node node = stack.removeLast();
    if (node is! md.Element) continue;
    if (node.tag == 'img') {
      final String? source = node.attributes['src'];
      if (source != null) sources.add(source);
    }
    final List<md.Node>? children = node.children;
    if (children != null) stack.addAll(children.reversed);
  }
  return List<String>.unmodifiable(sources);
}

/// 对真实图片的私有 namespace/所属做纯校验，坏图引用不能被误导成完整离线附件包。
void validateNotesImageReferences(String content, Iterable<NoteImage> images) {
  final Set<String> owned = images.map((image) => image.reference).toSet();
  for (final String source in notesMarkdownImageSources(content)) {
    // flutter_markdown 先剥 #宽x高，再解析 URI；同一规则避免尺寸标记导致预览/ZIP不一致。
    final String path = source.split('#').first;
    final Uri? uri = Uri.tryParse(path);
    final String reference = uri?.toString() ?? path;
    final String scheme = uri?.scheme.toLowerCase() ?? '';
    // 外部/内嵌/资源图片不下载，不因 URL 中含保留目录名字误判为私有附件。
    if (scheme == 'http' ||
        scheme == 'https' ||
        scheme == 'data' ||
        scheme == 'resource') {
      continue;
    }
    if (!mentionsNotesImageNamespace(reference)) continue;
    if (!isNotesImageReference(reference) || !owned.contains(reference)) {
      // 带私有命名空间但身份无效或不属于本篇：拒绝导出，避免泄露另一篇笔记的图片。
      throw const FormatException('正文含无效或未属于此笔记的私有图片路径，不能导出为完整图片包');
    }
  }
}
// #endregion
