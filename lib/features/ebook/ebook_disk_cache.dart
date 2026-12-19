// ─────────────────────────────────────────────────────────────
// 职责：保存可丢弃的电子书解析结果，重启后优先复用已提取的章节与图文引用。
// 对外入口：EbookSourceStamp、readEbookDiskCache、writeEbookDiskCache。
// 取舍：只在应用缓存目录写本模块的派生文件；原书、副本、位置与数据库都不由缓存修改。
//       同时核对副本身份、文件元数据、解析版本和 CRC；不完整/过大/失效即按原书重解析。
// ─────────────────────────────────────────────────────────────

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:path/path.dart' as p;

import 'ebook_domain.dart';
import 'ebook_features.dart';
import 'ebook_models.dart';

part 'ebook_prepared_pack.dart';

// 改变章节拆分或原文字符范围时同步递增，不接受不同解析规则生成的旧缓存。
const int ebookDiskCacheVersion = 1;
const int _maxEntryBytes = 12 * 1024 * 1024;
const int _maxTotalBytes = 48 * 1024 * 1024;
const int _maxEntries = 6;
const int _crcBytes = 4;

/// 只从已经校验的应用私有书籍路径产生；不读取全书以确认缓存身份。
class EbookSourceStamp {
  const EbookSourceStamp._(
    this.path,
    this.size,
    this.modifiedUs,
    this.changedUs,
  );

  /// 已解析后的应用私有绝对路径。
  final String path;

  /// 文件字节数；内容、尺寸或时间有变化都不能复用旧快照。
  final int size;
  final int modifiedUs;
  final int changedUs;

  /// 文件系统暂不可用时不给旧缓存兜底，仍交原书读取报告真实结果。
  static Future<EbookSourceStamp?> capture(String path) async {
    try {
      final FileStat stat = await File(path).stat();
      if (stat.type != FileSystemEntityType.file) return null;
      return EbookSourceStamp._(
        path,
        stat.size,
        stat.modified.microsecondsSinceEpoch,
        stat.changed.microsecondsSinceEpoch,
      );
    } on FileSystemException {
      return null;
    }
  }

  // 严格匹配原副本；书架改名不会改 EPUB 元数据，也不会令缓存变成另一本书。
  bool _matches(Map<String, Object?> value) =>
      value['path'] == path &&
      value['size'] == size &&
      value['modified'] == modifiedUs &&
      value['changed'] == changedUs;
}

/// 复用的正文与 EPUB 元数据；不包含旧页号对应的临时迁移章节。
class EbookCachedText {
  /// 构造：title 是解析出来的书名，content 是可复用的正文快照。
  const EbookCachedText(this.title, this.content);

  /// 解析得出的名称，用户在数据库里改的书名仍由原界面使用。
  final String title;
  final EbookContent content;
}

/// 写入交后台 isolate 完成，即使新缓存写失败也不会阻止正在打开的阅读器。
class EbookDiskWrite {
  const EbookDiskWrite(
    this.destination,
    this.stamp,
    this.format,
    this.rich,
    this.book,
  );

  /// 调用方用固定整数书籍身份构成该缓存路径，不用用户书名或 EPUB 条目名。
  final String destination;
  final EbookSourceStamp stamp;
  final String format;
  final bool rich;
  final EbookCachedText book;
}

/// 读取带完整校验的派生数据；必须能确认原书仍在且版本/图文模式一致。
Future<EbookCachedText?> readEbookDiskCache(
  String path,
  EbookSourceStamp stamp, {
  required String format,
  required bool rich,
}) async {
  try {
    final File file = File(path);
    // 先看文件是否存在、大小是否在合理范围：太大的文件不该整份读进内存。
    final FileStat stat = await file.stat();
    if (stat.type != FileSystemEntityType.file ||
        stat.size <= _crcBytes ||
        stat.size > _maxEntryBytes) {
      return null;
    }
    final Uint8List bytes = await file.readAsBytes();
    // 读完再确认一次大小（读的同时文件可能被改写）。
    if (bytes.length <= _crcBytes || bytes.length > _maxEntryBytes) return null;
    // 前 4 字节是 CRC，后面才是正文负载。
    final Uint8List payload = Uint8List.sublistView(bytes, _crcBytes);
    final int expected = ByteData.sublistView(bytes).getUint32(0);
    // CRC 不过就整份弃用：宁可重新解析原书，也不用可能损坏的缓存。
    if (getCrc32(payload).toUnsigned(32) != expected) return null;
    final Object? decoded = jsonDecode(utf8.decode(payload));
    // 版本、格式、是否含图文、以及原书身份必须全部匹配，
    // 任何一项不符都说明这份缓存对不上当前请求。
    if (decoded is! Map<String, Object?> ||
        decoded['version'] != ebookDiskCacheVersion ||
        decoded['format'] != format ||
        decoded['rich'] != rich ||
        !stamp._matches(decoded)) {
      return null;
    }
    // 章节与图文块逐项还原；结构不对会在转换时抛异常，由外层 catch 兜住。
    final List<EbookChapter> chapters = <EbookChapter>[
      for (final row in decoded['chapters'] as List<Object?>)
        _readChapter(row as List<Object?>),
    ];
    if (chapters.isEmpty) return null;
    final blocks = rich
        ? _readRich(decoded['blocks'] as List<Object?>, chapters.length)
        : null;
    return EbookCachedText(
      decoded['title'] as String,
      EbookContent(chapters: chapters, richChapters: blocks),
    );
  } catch (_) {
    // 包括清缓存、外部回收、类型不符与部分写入；不记录文件内容或路径。
    return null;
  }
}

/// 从一行章节数据还原章节（标题、正文、来源 ID）。
EbookChapter _readChapter(List<Object?> row) => EbookChapter(
  title: row[0] as String,
  body: row[1] as String,
  sourceId: row[2] as String?,
);

/// 还原「章索引 → 图文块列表」的映射。
///
/// 两个防御：索引必须在合法范围内，且同一索引不能出现两次——
/// 否则后面的会悄悄覆盖前面的。
Map<int, List<EbookRichBlock>> _readRich(List<Object?> raw, int chapterCount) {
  final result = <int, List<EbookRichBlock>>{};
  for (final entry in raw) {
    final row = entry as List<Object?>;
    final int index = row[0] as int;
    // 越界或重复的章节索引都视为缓存损坏，抛错交给上层统一降级。
    if (index < 0 || index >= chapterCount || result.containsKey(index)) {
      throw const FormatException('缓存章节索引无效');
    }
    result[index] = <EbookRichBlock>[
      for (final block in row[1] as List<Object?>)
        _readBlock(block as List<Object?>),
    ];
  }
  return result;
}

/// 从一行数据还原一个图文块（类型、起止偏移、文本、图片与内部样式）。
EbookRichBlock _readBlock(List<Object?> row) => EbookRichBlock(
  kind: EbookRichBlockKind.values[row[0] as int],
  startOffset: row[1] as int,
  endOffset: row[2] as int,
  text: row[3] as String,
  imagePath: row[4] as String?,
  imageAlt: row[5] as String,
  styles: <EbookStyleRange>[
    for (final style in row[6] as List<Object?>)
      _readStyle(style as List<Object?>),
  ],
);

/// 从一行数据还原一个粗斜体样式范围。
EbookStyleRange _readStyle(List<Object?> row) => EbookStyleRange(
  startOffset: row[0] as int,
  endOffset: row[1] as int,
  bold: row[2] as bool,
  italic: row[3] as bool,
);

// 所有字符范围沿用解析器原值，不在缓存里重算标题、字符分段或 EPUB 路径。
List<Object?> _encodeBlock(EbookRichBlock block) => <Object?>[
  block.kind.index,
  block.startOffset,
  block.endOffset,
  block.text,
  block.imagePath,
  block.imageAlt,
  <Object?>[
    for (final s in block.styles)
      <Object?>[s.startOffset, s.endOffset, s.bold, s.italic],
  ],
];

/// 对同一个完整文件先写临时副本再替换，重启或两个引擎并行时都不会把半份缓存当成正文。
Future<void> writeEbookDiskCache(EbookDiskWrite request) async {
  try {
    final EbookContent content = request.book.content;
    // 只在「请求的图文模式与内容一致」且内容合格时才写，
    // 否则写出来的缓存会和将来读取时的期望对不上。
    if (request.rich != (content.richChapters != null) || !_eligible(content)) {
      return;
    }
    final EbookSourceStamp stamp = request.stamp;
    // 把整份内容序列化成一条 JSON：带版本、来源身份、格式与图文标记。
    final List<int> payload = utf8.encode(
      jsonEncode(<String, Object?>{
        'version': ebookDiskCacheVersion,
        'path': stamp.path,
        'size': stamp.size,
        'modified': stamp.modifiedUs,
        'changed': stamp.changedUs,
        'format': request.format,
        'rich': request.rich,
        'title': request.book.title,
        'chapters': <Object?>[
          for (final c in content.chapters)
            <Object?>[c.title, c.body, c.sourceId],
        ],
        if (content.richChapters != null)
          'blocks': <Object?>[
            for (final e in content.richChapters!.entries)
              <Object?>[e.key, e.value.map(_encodeBlock).toList()],
          ],
      }),
    );
    // 超过单份缓存上限就放弃写入：宁可不缓存，也不写一个读不回来的文件。
    if (payload.length + _crcBytes > _maxEntryBytes) return;
    // 前 4 字节放 CRC，后面是负载。
    final Uint8List bytes = Uint8List(payload.length + _crcBytes);
    ByteData.sublistView(bytes).setUint32(0, getCrc32(payload).toUnsigned(32));
    bytes.setAll(_crcBytes, payload);
    final Directory root = Directory(p.dirname(request.destination));
    await root.create(recursive: true);
    // 先写到同目录的临时文件，再原子改名到目标路径：
    // 中途崩溃只会留下一个无名的 .part，不会损坏已有的缓存。
    final Directory stage = await root.createTemp('entry_');
    final File staged = File(p.join(stage.path, 'cache.part'));
    try {
      await staged.writeAsBytes(bytes);
      // 写完后先确认原书身份没变（期间被改或被删就放弃）。
      final EbookSourceStamp? current = await EbookSourceStamp.capture(
        stamp.path,
      );
      if (current == null ||
          current.size != stamp.size ||
          current.modifiedUs != stamp.modifiedUs ||
          current.changedUs != stamp.changedUs) {
        return;
      }
      final File committed = await staged.rename(request.destination);
      // 原子替换到最终路径。
      // 与同一时刻的删书交错时，再查一次原书，避免已删除的正文快照重新留下。
      final EbookSourceStamp? after = await EbookSourceStamp.capture(
        stamp.path,
      );
      if (after == null ||
          after.size != stamp.size ||
          after.modifiedUs != stamp.modifiedUs ||
          after.changedUs != stamp.changedUs) {
        await committed.delete();
        return;
      }
    } finally {
      // 只清理由本次保存创建的文件和空临时目录，不递归触及书籍或其他缓存。
      if (await staged.exists()) await staged.delete();
      await stage.delete();
    }
    await _prune(root, request.destination);
  } catch (_) {
    // 只读存储、空间不足、系统清缓存等不是读书错误，后续照常解析原书。
  }
}

// 编码前先限制累计字符和对象数，避免巨著在判断写盘上限前先分配巨量 JSON。
bool _eligible(EbookContent content) {
  if (content.chapters.isEmpty) return false;
  int units = 0;
  int items = 0;
  for (final c in content.chapters) {
    // 先按字符数估算体积，超限即判「不适合缓存」，避免整份序列化后才失败。
    units += c.title.length + c.body.length + (c.sourceId?.length ?? 0);
    if (++items > 32768 || units > _maxEntryBytes) return false;
  }
  for (final chapter
  in content.richChapters?.values ?? const <List<EbookRichBlock>>[]) {
    for (final b in chapter) {
      // 图文字段同样计入估算；条目数也封顶，防止海量小块拖慢读写。
      units += b.text.length + b.imageAlt.length + (b.imagePath?.length ?? 0);
      items += 1 + b.styles.length;
      if (items > 32768 || units > _maxEntryBytes) return false;
    }
  }
  return true;
}

// 只淘汰本缓存的固定命名文件；按最近生成保留，不递归清理应用其他缓存。
Future<void> _prune(Directory root, String keep) async {
  final RegExp name = RegExp(r'^reader-\d+-\d+-[tr]\.cache$');
  final entries = <(File, FileStat)>[];
  await for (final entity in root.list(followLinks: false)) {
    if (entity is! File || !name.hasMatch(p.basename(entity.path))) continue;
    final stat = await entity.stat();
    if (stat.type == FileSystemEntityType.file) entries.add((entity, stat));
  }
  entries.sort((a, b) => b.$2.modified.compareTo(a.$2.modified));
  // 当前写入优先留存；即便文件时间相同也不误删刚写好的项。
  int kept = 0;
  int bytes = 0;
  for (final entry in entries.where((e) => e.$1.path == keep)) {
    kept++;
    bytes += entry.$2.size;
  }
  for (final (file, stat) in entries) {
  if (file.path == keep) continue;
  if (kept >= _maxEntries || bytes + stat.size > _maxTotalBytes) {
    // 按时间从旧到新清理：超过条数或总量上限就删，但保留刚写入的那份。
    try {
        await file.delete();
      } on FileSystemException {
        /* 其他引擎或系统已经清理。 */
      }
    } else {
      kept++;
      bytes += stat.size;
    }
  }
}
