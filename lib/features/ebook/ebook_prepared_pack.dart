// 职责：把解析后的原书存成可定位的本地阅读副本；开书只读取目录与实际所在章。
// 入口：openPreparedEbook、readPreparedEbookChapter、writePreparedEbook；任何失败都可以回源。
// 取舍：只写私有派生文件，保留原书和字符坐标；图片字节继续从原 EPUB 按需取，避免复制压缩图。
part of 'ebook_disk_cache.dart';

/// 文件格式版本；原文解析的版本还需独立核对，避免同名目录迁移后沿用旧字符坐标。
const int ebookPreparedVersion = 1;
const int _preparedMagic = 0x4d454250; // 私有 MEBP，避免把普通缓存或半写入文件当成目录。
const int _headerBytes = 20;
const int _maxPreparedBytes = 128 * 1024 * 1024;
const int _maxPreparedChapter = 32 * 1024 * 1024;
const int _maxPreparedIndex = 8 * 1024 * 1024;
const int _maxPreparedTotal = 256 * 1024 * 1024;
const int _maxPreparedCount = 16;

/// 真正取得的一章。空图文引用仍可按原阅读器的纯文本兜底处理。
class EbookReaderChapter {
  /// 章正文与图文引用来自同一次转换，不能用另一份布局的字符坐标拼接。
  const EbookReaderChapter(this.chapter, this.blocks);

  final EbookChapter chapter;
  final List<EbookRichBlock>? blocks;
}

// 目录记录只保存原字符长度与文件位置，不含其他章正文。
typedef _PreparedEntry = ({
  EbookChapterInfo info,
  String? sourceId,
  int start,
  int size,
  int crc,
});

/// 已核对版本和原件身份的目录，后续按记录直接读取，不重新启动全书解析。
class EbookPreparedIndex {
  EbookPreparedIndex._(this._path, this._size, this._entries)
    : chapters = List<EbookChapterInfo>.unmodifiable(
        _entries.map((e) => e.info),
      );

  final String _path;
  final int _size;
  final List<_PreparedEntry> _entries;

  /// 目录、进度和目标章选择都只依赖这份便宜的元数据。
  final List<EbookChapterInfo> chapters;

  /// 背景任务只接收一条记录，不为每次切章复制整份目录。
  EbookPreparedRead request(int index) =>
      EbookPreparedRead._(_path, _size, _entries[index]);
}

/// 一次读取的固定位置和校验，用来识别断电半写、缓存被回收和另一个版本覆盖。
class EbookPreparedRead {
  const EbookPreparedRead._(this._path, this._fileSize, this._entry);
  final String _path;
  final int _fileSize;
  final _PreparedEntry _entry;
}

/// 开书只取末尾的目录：前 20 字节为标识、64 位目录偏移、目录长与 CRC。
Future<EbookPreparedIndex?> openPreparedEbook(
  ({String path, String sourcePath, String format}) request,
) async {
  RandomAccessFile? file;
  try {
    // 1) 先确认原书还在：源文件被删或改名，这份副本就作废。
    final EbookSourceStamp? stamp = await EbookSourceStamp.capture(
      request.sourcePath,
    );
    if (stamp == null) return null;
    final input = await File(request.path).open();
    file = input;
    // 2) 校验文件头：大小合理、魔数正确、目录区落在文件内且恰好到文件末尾。
    final int size = await input.length();
    if (size <= _headerBytes || size > _maxPreparedBytes) return null;
    final Uint8List headerBytes = await input.read(_headerBytes);
    if (headerBytes.length != _headerBytes) return null;
    final ByteData header = ByteData.sublistView(headerBytes);
    if (header.getUint32(0) != _preparedMagic) return null;
    final int start = header.getUint64(4);
    final int length = header.getUint32(12);
    // 目录区必须从头部之后开始、长度合法、且起点加长度正好等于文件大小。
    // 这能挡住截断文件与「声明比实际大」的伪造。
    if (start < _headerBytes ||
        length <= 0 ||
        length > _maxPreparedIndex ||
        start + length != size)
      return null;
    await input.setPosition(start);
    final Uint8List bytes = await input.read(length);
    // 3) 校验目录区 CRC，再解析 JSON。
    if (bytes.length != length || _preparedCrc(bytes) != header.getUint32(16))
      return null;
    final Object? raw = jsonDecode(utf8.decode(bytes));
    // 4) 版本与来源都要对得上：格式变化、解析器变化或原书变了都直接弃用副本。
    if (raw is! Map<String, Object?> ||
        raw['schema'] != ebookPreparedVersion ||
        raw['parser'] != ebookDiskCacheVersion ||
        raw['format'] != request.format ||
        !stamp._matches(raw)) {
      return null;
    }
    int cursor = _headerBytes;
    final entries = <_PreparedEntry>[];
    // 5) 逐章校验目录条目：长度合法、偏移必须首尾相接（不允许空洞或重叠）。
    for (final Object? item in raw['chapters'] as List<Object?>) {
      final row = item as List<Object?>;
      final int partStart = row[3] as int;
      final int partSize = row[4] as int;
      final int chars = row[2] as int;
      if (row.length != 6 ||
          chars < 0 ||
          partStart != cursor ||
          partSize <= 0 ||
          partSize > _maxPreparedChapter ||
          partStart + partSize > start)
        return null;
      entries.add((
        info: EbookChapterInfo(title: row[0] as String, textLength: chars),
        sourceId: row[1] as String?,
        start: partStart,
        size: partSize,
        crc: row[5] as int,
      ));
      cursor += partSize;
    }
    // 没有章节或游标没有刚好停在目录区开头，都说明副本不完整。
    return entries.isEmpty || cursor != start
        ? null
        : EbookPreparedIndex._(request.path, size, entries);
  } catch (_) {
    // 转换副本可能被系统回收或损坏，不把它误报为用户原文件损坏。
    return null;
  } finally {
    try {
      await file?.close();
    } on FileSystemException {
      /* 只读句柄无需用户干预。 */
    }
  }
}

/// 读取并校验一章；包括正文和同章样式，不拼接、不解包或解析其他章节。
Future<EbookReaderChapter?> readPreparedEbookChapter(
  EbookPreparedRead request,
) async {
  RandomAccessFile? file;
  try {
    // 打开副本并做完整校验；任一步失败都返回 null，让调用方退回读原书。
    final input = await File(request._path).open();
    file = input;
    if (await input.length() != request._fileSize) return null;
    final entry = request._entry;
    await input.setPosition(entry.start);
    final Uint8List bytes = await input.read(entry.size);
    if (bytes.length != entry.size || _preparedCrc(bytes) != entry.crc)
      return null;
    final row = jsonDecode(utf8.decode(bytes)) as List<Object?>;
    final chapter = EbookChapter(
      title: entry.info.title,
      body: row[0] as String,
      sourceId: entry.sourceId,
    );
    if (chapter.textLength != entry.info.textLength) return null;
    final rawBlocks = row[1] as List<Object?>?;
    return EbookReaderChapter(
      chapter,
      rawBlocks == null
          ? null
          : List<EbookRichBlock>.unmodifiable(
              rawBlocks.map((raw) => _readBlock(raw as List<Object?>)),
            ),
    );
  } catch (_) {
    return null;
  } finally {
    try {
      await file?.close();
    } on FileSystemException {
      /* 原书回退不依赖该句柄。 */
    }
  }
}

int _preparedCrc(List<int> bytes) => getCrc32(bytes).toUnsigned(32);

// 源文件的可见身份必须始终相同；重命名只发生在派生目录，不触及原书。
Future<bool> _samePreparedSource(EbookSourceStamp expected) async {
  final actual = await EbookSourceStamp.capture(expected.path);
  return actual != null &&
      actual.size == expected.size &&
      actual.modifiedUs == expected.modifiedUs &&
      actual.changedUs == expected.changedUs;
}

/// 转换只序列化已有的解析结果，不重新解 EPUB/TXT。逐章写入，原子发布后才允许读取。
Future<void> writePreparedEbook(EbookDiskWrite request) async {
  final EbookContent content = request.book.content;
  if (content.chapters.isEmpty ||
      (request.rich && content.richChapters == null))
    return;
  final Directory root = Directory(p.dirname(request.destination));
  Directory? stage;
  File? temporary;
  RandomAccessFile? file;
  try {
    if (!await _samePreparedSource(request.stamp)) return;
    await root.create(recursive: true);
    final Directory work = await root.createTemp('prepared_');
    stage = work;
    final File target = File(p.join(work.path, 'pending.part'));
    temporary = target;
    final output = await target.open(mode: FileMode.write);
    file = output;
    await output.writeFrom(Uint8List(_headerBytes));
    final directory = <List<Object?>>[];
    int cursor = _headerBytes;
    // 逐章写入：每章独立 JSON，记录偏移、长度与 CRC，方便将来只取单章。
    for (int i = 0; i < content.chapters.length; i++) {
      final EbookChapter chapter = content.chapters[i];
      // 字符数也有上限，不能先给异常巨大的单章分配无限编码空间。
      if (chapter.textLength > _maxPreparedChapter) return;
      final List<EbookRichBlock>? blocks = request.rich
          ? (content.richChapters?[i])
          : null;
      final List<int> payload = utf8.encode(
        jsonEncode(<Object?>[chapter.body, blocks?.map(_encodeBlock).toList()]),
      );
      // 写前检查单章与整包上限，写爆了直接放弃这份副本而不是抛错。
      if (payload.length > _maxPreparedChapter ||
          cursor + payload.length > _maxPreparedBytes)
        return;
      await output.writeFrom(payload);
      directory.add(<Object?>[
        chapter.title,
        chapter.sourceId,
        chapter.textLength,
        cursor,
        payload.length,
        _preparedCrc(payload),
      ]);
      cursor += payload.length;
    }
    final stamp = request.stamp;
    // 目录区记录格式版本、解析器版本与源书身份（路径、大小、修改时间、变更时间）。
    final List<int> index = utf8.encode(
      jsonEncode(<String, Object?>{
        'schema': ebookPreparedVersion,
        'parser': ebookDiskCacheVersion,
        'format': request.format,
        'path': stamp.path,
        'size': stamp.size,
        'modified': stamp.modifiedUs,
        'changed': stamp.changedUs,
        'chapters': directory,
      }),
    );
    if (index.length > _maxPreparedIndex ||
        cursor + index.length > _maxPreparedBytes)
      return;
    await output.writeFrom(index);
    // 先把头部占位，最后回填真实偏移/长度/CRC：前面写章节时还不知道目录位置。
    final ByteData header = ByteData(_headerBytes)
      ..setUint32(0, _preparedMagic)
      ..setUint64(4, cursor)
      ..setUint32(12, index.length)
      ..setUint32(16, _preparedCrc(index));
    await output.setPosition(0);
    await output.writeFrom(header.buffer.asUint8List());
    await output.close();
    file = null;
    // 发布前再确认一次原书身份：期间被删或改名就不留下派生文件。
    if (!await _samePreparedSource(stamp)) return;
    final File published = await target.rename(request.destination);
    // 改名之后同样要查：删除与转换并发时可能刚好错过。
    if (!await _samePreparedSource(stamp)) {
      // 删除与转换并发时不重新留下已删书的派生文件。
      await published.delete();
      return;
    }
    await _prunePrepared(root, request.destination);
  } catch (_) {
    // 空间不足或系统回收只影响快速开书，不中止导入或读取，也不改进度。
  } finally {
    try {
      await file?.close();
    } on FileSystemException {
      /* 临时句柄可能已关闭。 */
    }
    try {
      if (temporary != null && await temporary.exists())
        await temporary.delete();
    } on FileSystemException {
      /* 仅清理本次临时副本。 */
    }
    try {
      await stage?.delete();
    } on FileSystemException {
      /* 不递归删除任何文件。 */
    }
  }
}

// 只整理固定命名的转换副本；不清旧缓存以外的目录，也不触碰原件或数据库。
Future<void> _prunePrepared(Directory root, String keep) async {
  final files = <(File, FileStat)>[];
  final pattern = RegExp(r'^prepared-\d+-\d+\.book$');
  await for (final item in root.list(followLinks: false)) {
    if (item is! File || !pattern.hasMatch(p.basename(item.path))) continue;
    final stat = await item.stat();
    if (stat.type == FileSystemEntityType.file) files.add((item, stat));
  }
  files.sort((a, b) => b.$2.modified.compareTo(a.$2.modified));
  int count = 0;
  int bytes = 0;
  for (final (_, stat) in files.where((e) => e.$1.path == keep)) {
    count++;
    bytes += stat.size;
  }
  for (final (item, stat) in files) {
  if (item.path == keep) continue;
  if (count >= _maxPreparedCount || bytes + stat.size > _maxPreparedTotal) {
    // 按数量/总量上限淘汰旧副本；保留刚写入的那份，避免刚生成就被删。
    try {
        await item.delete();
      } on FileSystemException {
        /* 可能已被回收。 */
      }
    } else {
      count++;
      bytes += stat.size;
    }
  }
}
