// ─────────────────────────────────────────────────────────────
// 文件：lib/features/notes/notes_transfer_domain.dart
// 职责：笔记正文传输的纯值对象、严格解码、文件名和结果文案。
// 对外入口：NotesTextEncoding、NotesExportFormat、NotesImportDocument、
//       NotesImportBatch、NotesExportResult 及正文解码/编码/文件名函数。
// 取舍：不读文件、不取时钟、不访问仓库或 UI；只描述正文/图片包格式，不备份元数据。
//       编码由应用内显式选择，坏字节不替换、不自动猜测 GBK。
// ─────────────────────────────────────────────────────────────

import 'dart:convert';
import 'dart:typed_data';

import 'package:fast_gbk/fast_gbk.dart';
import 'package:path/path.dart' as p;

// #region 传输选项与导入快照
/// 导入批次采用一种用户明确选择的编码，避免失败后自动换编码造成乱码。
enum NotesTextEncoding {
  /// 默认严格 UTF-8；非法序列拒绝整批，不用替换字符掩盖损坏。
  utf8,

  /// 仅当用户明确选择时严格读取 GBK；不声称支持 GB18030 的四字节扩展。
  gbk,
}

/// MD/TXT 原样导出正文；图片 ZIP 保持相对引用并携带本篇全部私有图片。
enum NotesExportFormat {
  /// Markdown 正文单独保存，便于继续用 Markdown 工具打开。
  markdown,

  /// 文本正文单独保存，不将原文渲染成另一份内容。
  text,

  /// 单篇正文和全部已登记私有图片；不下载网络图、不含分类标签或 ZIP 导入。
  imageZip;

  /// 扩展名集中定义，确保界面显示和保存建议名一致。
  String get extension => switch (this) {
    NotesExportFormat.markdown => 'md',
    NotesExportFormat.text => 'txt',
    NotesExportFormat.imageZip => 'zip',
  };

  /// 告诉系统选择器文件类型，不使用已无效的扩展名过滤参数。
  String get mimeType => switch (this) {
    NotesExportFormat.markdown => 'text/markdown',
    NotesExportFormat.text => 'text/plain',
    NotesExportFormat.imageZip => 'application/zip',
  };
}

/// 已读入的单个正文；来源名只用于本次确认，不作为笔记元数据写入仓库。
class NotesImportDocument {
  /// 保留严格解码得到的全部原文，空正文也能成为一篇新笔记。
  const NotesImportDocument({required this.name, required this.content});

  /// 原始显示名帮助用户发现选错的文件，不用它决定正文存储路径。
  final String name;

  /// 不 trim、不拼接、不按内容去重，保持用户选中正文的语义。
  final String content;
}

/// 整批已读取且已解码的快照；提交前确认不会再重读可变化的来源文件。
class NotesImportBatch {
  /// 冻结文件列表，防止 UI 选择变化扩大一次原子导入的范围。
  NotesImportBatch(Iterable<NotesImportDocument> documents)
    : documents = List<NotesImportDocument>.unmodifiable(documents);

  /// 保留选择器顺序及所有文件，包括空文件和相同正文的独立文件。
  final List<NotesImportDocument> documents;

  /// 仅将正文交给 importTexts，来源名和编码选择不进入元数据备份。
  List<String> get contents =>
      List<String>.unmodifiable(documents.map((document) => document.content));
}
// #endregion

// #region 严格正文编解码
/// 二次核对扩展名；系统提供方的筛选不是信任边界，不能放行 ZIP 等文件。
bool isNotesTextFile(String name) {
  final String extension = p.extension(name).toLowerCase();
  return extension == '.md' || extension == '.txt';
}

/// 按明确选择严格解码，不自动降级；换行、空正文和 Markdown 原文不变。
String decodeNotesText(List<int> bytes, NotesTextEncoding encoding) {
  if (encoding == NotesTextEncoding.utf8) {
    return utf8.decode(bytes, allowMalformed: false);
  }
  // fast_gbk 会跳过 FE FF 这个非法字节对；先验证 GBK 字节形状，避免静默丢字。
  for (int index = 0; index < bytes.length; index++) {
    final int lead = bytes[index];
  if (lead >= 0 && lead <= 0x7f) continue;
  if (lead < 0x81 || lead > 0xfe || index + 1 >= bytes.length) {
    // GBK 双字节首字节必须在合法区间且后面还有尾字节，否则整份文件不可信。
    throw FormatException('不是完整的 GBK 字节序列', null, index);
    }
  final int trail = bytes[++index];
  if (trail < 0x40 || trail > 0xfe || trail == 0x7f) {
    // 尾字节越界或是保留值 0x7f，按损坏处理而不是替换成「?」丢失正文。
    throw FormatException('GBK 字节对无效', null, index);
    }
  }
  return gbk.decode(bytes, allowMalformed: false);
}

/// 先拒绝未配对代理字符，避免 Dart UTF-8 编码器将原文静默替换成坏字符。
void validateNotesExportText(String content) {
  final List<int> units = content.codeUnits;
  for (int index = 0; index < units.length; index++) {
  final int unit = units[index];
  if (unit >= 0xd800 && unit <= 0xdbff) {
    // 高位代理必须紧跟低位代理，否则导出时会丢失字符，拒绝而非替换。
    if (index + 1 >= units.length ||
          units[index + 1] < 0xdc00 ||
          units[index + 1] > 0xdfff) {
        throw FormatException('正文含未配对的 Unicode 字符，不能无损导出', null, index);
      }
    index++;
    // 单独的低位代理同样无法无损导出，拒绝整份内容。
  } else if (unit >= 0xdc00 && unit <= 0xdfff) {
      throw FormatException('正文含未配对的 Unicode 字符，不能无损导出', null, index);
    }
  }
}

/// 正文原样编码为 UTF-8；不插入标题、标签、日期、分隔符或末尾换行。
Uint8List encodeNotesExportText(String content) {
  validateNotesExportText(content);
  return Uint8List.fromList(utf8.encode(content));
}
// #endregion

// #region 建议文件名
/// 只生成单个安全文件名，不生成目录路径；用户在系统保存器决定实际位置。
String notesExportFileStem(String title) {
  String stem = title
      .replaceAll(RegExp(r'[\x00-\x1f\x7f<>:"/\\|?*]'), '_')
      .trim()
      .replaceAll(RegExp(r'^[. ]+|[. ]+$'), '');
  // 标题摘要可能截在代理对中间；坏标题字符只影响建议名，不能让平台保存器失败。
  // 同时按完整码点和 UTF-8 字节限制长度，为重名后缀留余量，兼容 Android 文件名上限。
  final StringBuffer safeStem = StringBuffer();
  int byteLength = 0;
  int runeCount = 0;
  for (final int rune in stem.runes) {
    final String character = rune >= 0xd800 && rune <= 0xdfff
        ? '_'
        : String.fromCharCode(rune);
    final int characterBytes = utf8.encode(character).length;
    if (runeCount >= 80 || byteLength + characterBytes > 200) break;
    safeStem.write(character);
    byteLength += characterBytes;
    runeCount++;
  }
  stem = safeStem.toString().replaceAll(RegExp(r'[. ]+$'), '');
  if (stem.isEmpty) stem = '笔记';
  // 保留跨文件提供方的兼容性；CON 等设备名也不能用带扩展名的形式保存。
  if (RegExp(
    r'^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(?:\.|$)',
    caseSensitive: false,
  ).hasMatch(stem)) {
    stem = '_$stem';
  }
  return stem;
}

/// 为本批次重名标题给不同建议名；只改文件名，不添加任何备份元数据。
List<String> notesExportFileNames(
  Iterable<String> titles,
  NotesExportFormat format,
) {
  final Set<String> used = <String>{};
  final List<String> names = <String>[];
  for (final String title in titles) {
    final String stem = notesExportFileStem(title);
    String candidate = '$stem.${format.extension}';
    int suffix = 2;
    while (!used.add(candidate.toLowerCase())) {
      candidate = '$stem ($suffix).${format.extension}';
      suffix++;
    }
    names.add(candidate);
  }
  return List<String>.unmodifiable(names);
}
// #endregion

// #region 明确的逐篇导出结果
/// 区分全部写出、用户取消和中途错误，不能把部分结果统一显示为成功。
enum NotesExportStatus {
  /// 每次系统保存均已返回已写出 URI，才计为本批完成。
  completed,

  /// 用户取消某篇保存；不回滚之前已经独立写出的文件。
  cancelled,

  /// 某篇失败后停止，不为剩余篇数继续弹出位置选择器。
  failed,
}

/// 逐篇保存的计数快照；失败文件可能由提供方留下残片，但不计为成功写出。
class NotesExportResult {
  /// 结果只描述选择器明确返回的成功数量，不推测未返回的写入是否完整。
  const NotesExportResult({
    required this.status,
    required this.exportedCount,
    required this.totalCount,
    this.error,
  });

  /// 用于界面区分停止原因，不以导出数非零冒充全部成功。
  final NotesExportStatus status;

  /// 已由系统保存器确认完成的文件数，取消和错误都保留这个数量。
  final int exportedCount;

  /// 调用前冻结的总篇数，返回后不会随外部选区变化。
  final int totalCount;

  /// 失败时的中文原因，允许补充文件提供方的原始错误以便定位。
  final String? error;

  /// 未成功确认的数量包含当前取消/失败的一篇及尚未开始的其他篇。
  int get remainingCount => totalCount - exportedCount;

  /// 所有结束分支都明确数量，避免部分导出后用户误以为需要全部重来。
  String get summary {
    final String counts = '已导出 $exportedCount 篇，未导出 $remainingCount 篇。';
    return switch (status) {
      NotesExportStatus.completed => '导出完成。$counts',
      NotesExportStatus.cancelled => '已取消后续保存。$counts\n已导出的文件仍保留。',
      NotesExportStatus.failed => '导出中止。$counts\n已导出的文件仍保留。',
    };
  }
}
// #endregion
