// ─────────────────────────────────────────────────────────────
// 职责：电子书私有副本、书架/状态、续读候选、字符锚点、书签、批注导出快照与后台解析访问。
// 对外入口：EbookRepository、BookMeta；正文解析交独立纯 Dart 模块，不碰其他功能。
// 取舍：先复制用户文件再解析，副本独占目录；写入按调用顺序排队，旧章页保留
//       供首次迁移，不把页号当原文位置；EPUB旧书也增强并附旧正文用于尽力定位。
// ─────────────────────────────────────────────────────────────

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show compute, debugPrint;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';
import 'package:epubx/epubx.dart';

import '../../platform/sqlite_batch_rows.dart';
import 'ebook_annotations_export_domain.dart';
import 'ebook_database.dart';
import 'ebook_disk_cache.dart';
import 'ebook_domain.dart';
import 'ebook_epub_parser.dart';
import 'ebook_features.dart';
import 'ebook_rich_parser.dart' show readEpubImageBytes;
import 'ebook_models.dart';
import 'ebook_pagination.dart' show clearLayoutCache;
import 'ebook_reader_document.dart';
import 'ebook_text_rules_domain.dart';

// #region 后台纯数据任务
// 主 isolate 只传已校验的路径和解析选项，避免打开大书时把完整字节再复制给解析 isolate。
class _ContentRequest {
  /// 构造：只接收由调用方从书副本路径拼出的参数，不读取文件/数据库。
  const _ContentRequest(
    this.path,
    this.format,
    this.includeLegacy,
    this.includeRich,
    this.cacheFile,
    this.captureStamp,
    this.textRules,
  );
  final String path;
  final String format;
  final bool includeLegacy;
  final bool includeRich;
  final String? cacheFile;
  final bool captureStamp;
  // 本书文本处理规则：分章、净化与简繁转换，由调用方按当前设置注入。
  final EbookTextRules textRules;
}

/// 一次解析的结果：书名、正文，以及「是否可以据此写缓存」的凭证。
///
/// `stamp` 为空表示这份内容来自缓存命中，不需要再写回去；
/// 只有刚从原书解析且身份已确认时，才带上写缓存的依据。
class _ParsedContent {
  const _ParsedContent(this.title, this.content, {this.stamp});
  final String title;
  final EbookContent content;
  // 缓存命中不需要再写；原书刚解析出来且身份已确认才携带写缓存的依据。
  final EbookSourceStamp? stamp;
}

/// 后台解析入口：按请求类型解 TXT/EPUB，并应用调用方注入的文本规则。
Future<_ParsedContent> _parseContent(_ContentRequest request) async {
  final String? cacheFile = request.cacheFile;
  final EbookSourceStamp? stamp = request.captureStamp || cacheFile != null
      ? await EbookSourceStamp.capture(request.path) // 有缓存且版本一致时直接复用
      : null;
    if (!request.includeLegacy && cacheFile != null && stamp != null) { // 有缓存且时间戳一致时直接复用
    final EbookCachedText? cached = await readEbookDiskCache(
      cacheFile,
      stamp,
      format: request.format,
      rich: request.includeRich,
    );
    // 老整本缓存也能升级为章索引，不为了转换再次解包原 EPUB。
    if (cached != null)
      return _ParsedContent(cached.title, cached.content, stamp: stamp);
  }
  final Uint8List bytes = await File(request.path).readAsBytes();
  if (request.format == 'txt') {
    // 先按自定义分章规则切章，再对每章正文做净化与简繁转换。
    final List<EbookChapter> chapters = splitTxtChaptersWithRules(
      decodeMaybeGbk(bytes),
      rules: request.textRules,
    );
    final List<EbookChapter> processed = chapters
        .map(
          (EbookChapter chapter) => EbookChapter(
            title: applyEbookTextRules(chapter.title, request.textRules),
            body: applyEbookTextRules(chapter.body, request.textRules),
          ),
        )
        .toList(growable: false);
    return _ParsedContent(
      '',
      EbookContent(
        chapters: processed,
        legacyChapters: request.includeLegacy ? processed : null,
      ),
      stamp: stamp,
    ); // 非TXT非EPUB格式明确拒绝
  }
  if (request.format != 'epub') throw const FormatException('仅支持 TXT / EPUB'); // 非两种支持格式明确拒绝
  final ParsedEpub epub = await parseEpubBytes(
    bytes,
    includeLegacy: request.includeLegacy,
    includeRich: request.includeRich,
  );
  return _ParsedContent(
    epub.title,
    EbookContent(
      chapters: epub.chapters,
      legacyChapters: epub.legacyChapters,
      richChapters: epub.richChapters,
    ),
    stamp: stamp,
  );
}

/// 一次全文搜索的入参快照。
///
/// 做成不可变请求对象是为了能安全地丢进 isolate：
/// 只带数据，不带仓库实例或数据库连接。
class _SearchRequest {
  const _SearchRequest(this.chapters, this.query, this.limit);
  final List<EbookChapter> chapters;
  final String query;
  final int limit;
}

EbookSearchResult _searchContent(_SearchRequest request) =>
    searchChapters(request.chapters, request.query, limit: request.limit);

/// 一次包内图片读取的入参快照（同样只带纯数据，可直接送进 isolate）。
class _ImageRequest {
  const _ImageRequest(this.bytes, this.path);
  final Uint8List bytes;
  final String path;
}

// 包内图片读取/CRC检查在纯isolate完成，不把文件句柄或UI解码器传过去。
Uint8List _readImage(_ImageRequest request) =>
    readEpubImageBytes(request.bytes, request.path);
// #endregion

// #region 书架元数据快照
/// 保留原章页字段用于旧进度迁移，原文锚点成为新的续读依据。
class BookMeta {
  /// 所有字段只读，书架和阅读器各自读取最新数据库快照。
  const BookMeta({
    required this.id,
    required this.fileName,
    required this.title,
    required this.format,
    required this.chapterCount,
    required this.lastChapter,
    required this.lastOffset,
    required this.lastPage,
    required this.importedAt,
    this.isPinned = false,
    this.readState = BookReadState.unread,
    this.lastReadAt,
    this.anchorChapter,
    this.anchorOffset,
    this.contentVersion = 2,
    this.groupId,
    this.positionEpoch = 0,
    this.positionOwner = 'reader',
  });

  /// 数据库稳定身份，改书名或置顶不改变它。
  final int id;

  /// 私有ebook根目录内相对副本路径，兼容旧平铺文件。
  final String fileName;

  /// 用户可编辑书名，不影响原始章节标题或字符位置。
  final String title;

  /// txt或epub，其他格式不伪装支持。
  final String format;

  /// 最近解析出的章节数。
  final int chapterCount;

  /// 原章下标保留；新保存仍更新供书架显示，不作为新定位的唯一来源。
  final int lastChapter;

  /// 旧章内页号，首次转换时不能直接当字符偏移。
  final int lastOffset;

  /// 更早的全局页字段，保留数值兼容，不在升级中统一清空。
  final int lastPage;

  /// 真实导入时间。
  final DateTime importedAt;

  /// 用户置顶开关，排序时独立于阅读状态。
  final bool isPinned;

  /// 用户手动阅读状态，不随翻到最后一页自动变化。
  final BookReadState readState;

  /// 最近明确保存位置的时间，旧书无此记录时保持null。
  final DateTime? lastReadAt;

  /// 当前正文解析中的章节锚点；旧书初始null等待映射。
  final int? anchorChapter;

  /// 当前canonical章内UTF16原文位置；与字号、行距和屏幕尺寸无关。
  final int? anchorOffset;

  /// 新解析版本标记，只在明确保存新锚点时升级旧进度。
  final int contentVersion;

  /// 单一分组，null为未分组；解散不删除书籍。
  final int? groupId;

  /// 阅读位置当前写入代号，旧界面或旧朗读回调不得覆盖新持有者。
  final int positionEpoch;

  /// reader或speech，持有者切换与代号递增在同一事务完成。
  final String positionOwner;

  /// 两个字段都存在才可跳过旧页定位，零字符是有效书首位置。
  bool get hasPrecisePosition => anchorChapter != null && anchorOffset != null;

  /// 恢复新旧兼容字段，未知手动状态按未读展示但不擅自改数据库。
  factory BookMeta.fromMap(Map<String, Object?> row) => BookMeta(
    id: row['id'] as int,
    fileName: row['file_name'] as String,
    title: row['title'] as String,
    format: row['format'] as String,
    chapterCount: row['chapter_count'] as int? ?? 0,
    lastChapter: row['last_chapter'] as int? ?? 0,
    lastOffset: row['last_offset'] as int? ?? 0,
    lastPage: row['last_page'] as int? ?? 0,
    importedAt: DateTime.fromMillisecondsSinceEpoch(row['imported_at'] as int),
    isPinned: (row['is_pinned'] as int? ?? 0) != 0,
    readState: BookReadState.values.firstWhere(
      (BookReadState state) => state.name == row['read_state'],
      orElse: () => BookReadState.unread,
    ),
    lastReadAt: row['last_read_at'] == null
        ? null
        : DateTime.fromMillisecondsSinceEpoch(row['last_read_at'] as int),
    anchorChapter: row['anchor_chapter'] as int?,
    anchorOffset: row['anchor_offset'] as int?,
    contentVersion: row['content_version'] as int? ?? 2,
    groupId: row['group_id'] as int?,
    positionEpoch: row['progress_epoch'] as int? ?? 0,
    positionOwner: row['progress_owner'] as String? ?? 'reader',
  );
}
// #endregion

// #region 统一队列与私有副本
/// 书架/位置/书签写入共用队列，避免退出阅读器后旧位置迟到覆盖新记录。
class EbookRepository {
  EbookRepository._();
  static Future<void> _writeTail = Future<void>.value();
  static final Map<String, EbookContent> _contentCache =
      <String, EbookContent>{};
  // 图片按需加载，不随正文把整书图片解码；原始字节缓存总额限制32MiB。
  static final Map<String, Uint8List> _imageCache = <String, Uint8List>{};
  static int _imageBytes = 0;

  static Future<T> _enqueue<T>(Future<T> Function() action) {
    final Future<T> result = _writeTail.then((_) => action());
    _writeTail = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return result;
  }

  /// 等待调用时已入队的写入；每次具体错误由各自Future交给界面报告。
  static Future<void> flushProgress() => _writeTail;

  // 续读只检查副本是否仍在，不因只读查找重建已经丢失的副本目录。
  static Future<String> _booksDir({bool ensureExists = true}) async {
    final Directory base = await getApplicationDocumentsDirectory();
    final String path = p.join(base.path, 'ebook');
    if (ensureExists) await Directory(path).create(recursive: true);
    return path;
  }

  /// 只允许私有目录中的相对路径，坏旧记录不能越界读取用户原文件。
  static Future<String> bookPath(String fileName) async =>
      _resolveBookPath(await _booksDir(), fileName);

  // 续读查询与正常打开共用路径校验，不另行解释旧库中的相对路径。
  static String _resolveBookPath(String root, String fileName) {
    final String relative = p.normalize(fileName);
    final String path = p.normalize(p.join(root, relative));
    if (p.isAbsolute(relative) || !p.isWithin(root, path)) {
      // 文件名来自存储记录；绝对路径或 `..` 越界时拒绝，避免读到书籍私有目录外的文件。
      throw const FormatException('书籍副本路径不在书籍私有目录内');
    }
    return path;
  }

  /// 一次导入先自持副本，再后台解析和登记；不会在检查后重新读取临时提供方文件。
  static Future<BookMeta> importBook({
    required String sourcePath,
    required String originalName,
  }) => _importOwned(sourcePath, originalName);

  static Future<BookMeta> _importOwned(
    String sourcePath,
    String originalName, {
    String? explicitTitle,
  }) async {
    final String format = p
        .extension(originalName)
        .replaceFirst('.', '')
        .toLowerCase();
    if (format != 'txt' && format != 'epub') {
      // 只支持两种已知格式：其它扩展名解析结果不可预期，直接拒绝导入。
      throw const FormatException('仅支持 TXT / EPUB');
    }
    final String root = await _booksDir();
    final Directory owned = await Directory(root).createTemp('book_');
    final String relative = p.join(p.basename(owned.path), 'content.$format');
    final File copy = File(p.join(owned.path, 'content.$format'));
    try { // 复制与解析失败时删除临时目录并原样抛出错误
      await File(sourcePath).copy(copy.path);
      final _ParsedContent parsed = await _parseFile(
        copy.path,
        format,
        includeLegacy: false,
        captureStamp: true,
        // 图文书导入只取图片引用，不解码图片；允许此前拒绝的纯图片EPUB进入图文阅读器。
        includeRich: format == 'epub',
      );
      if (parsed.content.chapters.isEmpty) {
        // 解析成功但没有章节说明内容不可用；不登记一本书壳，让用户看到明确失败。
        throw const FormatException('书籍没有可阅读正文');
      }
      final String requestedTitle = explicitTitle?.trim() ?? '';
      final String title = requestedTitle.isNotEmpty
          ? requestedTitle
          : (parsed.title.trim().isEmpty
                ? guessBookName(originalName)
                : parsed.title.trim());
      final BookMeta meta = await _enqueue(() async {
        final Database db = await EbookDatabase.instance();
        final Map<String, Object?> values = <String, Object?>{
          'file_name': relative,
          'title': title,
          'format': format,
          'chapter_count': parsed.content.chapters.length,
          'last_chapter': 0,
          'last_offset': 0,
          'last_page': 0,
          'imported_at': DateTime.now().millisecondsSinceEpoch,
          'is_pinned': 0,
          'read_state': BookReadState.unread.name,
          'last_read_at': null,
          'anchor_chapter': 0,
          'anchor_offset': 0,
          'content_version': 3,
        };
        final int id = await db.insert('books', values);
        return BookMeta.fromMap(<String, Object?>{...values, 'id': id});
      });
      _cache(relative, parsed.content);
      _saveParsedLater(meta, parsed, rich: format == 'epub');
      return meta;
    } catch (_) {
      // 仅回滚自己原子分配的目录，非递归删除不伤害旧书或用户原文件。
      try {
        if (!p.isWithin(root, copy.path) ||
            p.dirname(copy.path) != owned.path) {
          throw StateError('本次导入副本清理路径不匹配');
        }
        if (await copy.exists()) await copy.delete();
        if (await owned.exists()) await owned.delete();
      } catch (cleanupError) {
        debugPrint('导入失败后本次私有副本清理未完成：$cleanupError');
      }
      rethrow;
    }
  }

  /// 兼容原导入API，实际章数以后端一次解析为准，不登记调用方的过时检查结果。
  static Future<BookMeta> import({
    required String sourcePath,
    required String format,
    required String title,
    required int chapterCount,
  }) => _importOwned(
    sourcePath,
    '${guessBookName(p.basename(sourcePath))}.$format',
    explicitTitle: title,
  );

  /// 后台解析：把路径、格式与文本规则打包给 compute，避免主线程阻塞。
  static Future<_ParsedContent> _parseFile(
    String path,
    String format, {
    required bool includeLegacy,
    bool includeRich = false,
    String? cacheFile,
  bool captureStamp = false,
  EbookTextRules textRules = const EbookTextRules(),
  }) => compute(
    _parseContent,
    _ContentRequest(
      path,
      format,
      includeLegacy,
      includeRich,
      cacheFile,
      captureStamp,
      textRules,
    ),
  );

  /// 原检查接口保留，仅取不可变结果，新书架不再使用检查+重复解析流程。
  static Future<(String, List<EbookChapter>)> inspectTxt(
    String sourcePath,
    String rawFileName,
  ) async {
    final _ParsedContent parsed = await _parseFile(
      sourcePath,
      'txt',
      includeLegacy: false,
    );
    return (guessBookName(rawFileName), parsed.content.chapters);
  }

  /// EPUB检查返回真实增强章数，失败不会伪造空成功。
  static Future<(String, int)> inspectEpub(String sourcePath) async {
    final _ParsedContent parsed = await _parseFile(
      sourcePath,
      'epub',
      includeLegacy: false,
    );
    return (
      parsed.title.trim().isEmpty
          ? guessBookName(p.basename(sourcePath))
          : parsed.title,
      parsed.content.chapters.length,
    );
  }
  // #endregion

  // #region 书架与手动管理
  /// 置顶优先，搜索为字面书名，状态筛选和排序互相独立。
  static Future<List<BookMeta>> listBooks({
    String query = '',
    BookSortOrder order = BookSortOrder.imported,
    BookReadState? state,
    int? groupId,
    bool onlyUngrouped = false,
    int? limit,
    int? offset,
  }) async {
    await flushProgress();
    final Database db = await EbookDatabase.instance();
    final criteria = _shelfCriteria(
      query,
      order,
      state,
      groupId,
      onlyUngrouped,
    );
    final List<Map<String, Object?>> rows = await db.query(
      'books',
      where: criteria.where,
      whereArgs: criteria.arguments,
      orderBy: criteria.orderBy,
      limit: limit,
      offset: offset,
    );
    return List<BookMeta>.unmodifiable(rows.map(BookMeta.fromMap));
  }

  /// 书架同时读取筛选后的书籍和全部分组；只等一次进度队列，不解析书本。
  static Future<({List<BookMeta> books, List<EbookGroup> groups})> loadShelf({
    String query = '',
    BookSortOrder order = BookSortOrder.imported,
    BookReadState? state,
    int? groupId,
    bool onlyUngrouped = false,
  }) async {
    await flushProgress();
    final Database db = await EbookDatabase.instance();
    final criteria = _shelfCriteria(
      query,
      order,
      state,
      groupId,
      onlyUngrouped,
    );
    final Batch batch = db.batch()
      ..query(
        'books',
        where: criteria.where,
        whereArgs: criteria.arguments,
        orderBy: criteria.orderBy,
      )
      ..query('book_groups', orderBy: _groupOrder);
    // 原书架是只读查询，不为合并平台消息再发一对事务开闭命令。
    final List<Object?> rows = await batch.apply();
    return (
      books: List<BookMeta>.unmodifiable(
        sqliteBatchRows(rows, 0).map(BookMeta.fromMap),
      ),
      groups: List<EbookGroup>.unmodifiable(
        sqliteBatchRows(rows, 1).map(EbookGroup.fromMap),
      ),
    );
  }

  // 普通书目查询与书架批次共用完全相同的排序、字面搜索和分组条件。
  static ({String? where, List<Object?>? arguments, String orderBy})
  _shelfCriteria(
    String query,
    BookSortOrder order,
    BookReadState? state,
    int? groupId,
    bool onlyUngrouped,
  ) {
    final List<String> conditions = <String>[];
    final List<Object?> arguments = <Object?>[];
    // 书名搜索：LIKE 里 % 与 _ 是通配符，用户输入的必须转义；
    // 反斜杠本身也要先转义，否则转义字符会吃掉后面那个字符。
    if (query.trim().isNotEmpty) {
      conditions.add("title LIKE ? ESCAPE '\\'");
      final String escaped = query
          .trim()
          .replaceAll('\\', '\\\\')
          .replaceAll('%', '\\%')
          .replaceAll('_', '\\_');
      arguments.add('%$escaped%');
    }
    // 阅读状态与分组是精确条件，直接等值比较。
    if (state != null) {
      conditions.add('read_state = ?');
      arguments.add(state.name);
    }
    // 「未分组」与「按分组筛」互斥：前者看 group_id 为空，后者看具体 ID。
    if (onlyUngrouped) {
      conditions.add('group_id IS NULL');
    } else if (groupId != null) {
      conditions.add('group_id = ?');
      arguments.add(groupId);
    }
    // 三种排序都以「置顶优先」开头：置顶书不论怎么排都在最上面。
    // 标题排序用 COLLATE NOCASE，英文标题大小写不参与比较。
    final String ordering = switch (order) {
      BookSortOrder.imported => 'is_pinned DESC, imported_at DESC, id DESC',
      BookSortOrder.recent =>
        'is_pinned DESC, COALESCE(last_read_at, imported_at) DESC, id DESC',
      BookSortOrder.title => 'is_pinned DESC, title COLLATE NOCASE ASC, id ASC',
    };
    return (
      // 没有任何条件时 where 与参数都返回 null，SQLite 才不会多出一条 WHERE。
      where: conditions.isEmpty ? null : conditions.join(' AND '),
      arguments: conditions.isEmpty ? null : arguments,
      orderBy: ordering,
    );
  }

  /// 全书架仅按已保存的阅读时间倒序找续读书籍；置顶、导入时间和筛选不改变目标。
  /// 只读已有书籍行与私有副本，跳过缺失副本，不用已删除书籍的停留统计兜底。
  static Future<int?> findLastReadBookId() async {
    await flushProgress();
    final Database db = await EbookDatabase.instance();
    final List<Map<String, Object?>> rows = await db.query(
      'books',
      columns: <String>['id', 'file_name'],
      where: 'last_read_at IS NOT NULL',
      orderBy: 'last_read_at DESC, id DESC',
    );
    if (rows.isEmpty) return null;

    final String root = await _booksDir(ensureExists: false);
    for (final Map<String, Object?> row in rows) {
      final String path;
      try {
        path = _resolveBookPath(root, row['file_name'] as String);
      } on FormatException {
        // 失效旧路径不进入阅读器，也不应挡住另一部仍存在的近期读物。
        continue;
      }
      if (await File(path).exists()) return row['id'] as int;
    }
    return null;
  }

  /// 读取最新书籍元数据，快速重开先等已有锚点写入。
  static Future<BookMeta?> getById(int id) async {
    await flushProgress();
    final Database db = await EbookDatabase.instance();
    final List<Map<String, Object?>> rows = await db.query(
      'books',
      where: 'id = ?',
      whereArgs: <Object?>[id],
      limit: 1,
    );
    return rows.isEmpty ? null : BookMeta.fromMap(rows.single);
  }

  /// 改名只动元数据及已有停留历史的名称快照，不修改章节正文、原文锚点或书签。
  static Future<void> rename(int id, String title) {
    final String clean = title.trim();
    if (clean.isEmpty) throw ArgumentError('书名不能为空');
    return _updateBook(id, <String, Object?>{'title': clean});
  }

  /// 置顶和阅读状态独立，不把调整顺序误当作阅读动作。
  static Future<void> setPinned(int id, bool pinned) =>
      _updateBook(id, <String, Object?>{'is_pinned': pinned ? 1 : 0});

  /// 用户手动状态不清除阅读锚点，不自动标记整本已读。
  static Future<void> setReadState(int id, BookReadState state) =>
      _updateBook(id, <String, Object?>{'read_state': state.name});

  /// 更新一本书的若干列，并在同一事务里同步相关快照字段。
  ///
  /// 为什么改名要顺带更新统计表的标题快照：
  /// 统计记录里存的是改名当时的书名，不同步的话，
  /// 用户改完名还没重新阅读就删书，统计里会退回旧名。
  /// 注意只更新**已存在**的统计行，不会为没读过的书新建统计条目。
  static Future<void> _updateBook(int id, Map<String, Object?> values) =>
      _enqueue(() async {
        final Database db = await EbookDatabase.instance();
        await db.transaction((Transaction tx) async {
          await _requireBook(tx, id);
          await tx.update(
            'books',
            values,
            where: 'id = ?',
            whereArgs: <Object?>[id],
          );
          if (values['title'] is String) {
            // 与改名同事务仅更新已有历史，避免改名后未再阅读就删书时名称退回旧快照。
            // 未记录书不新建统计条目，标题更新也不增加任何时长。
            await tx.update(
              'reading_books',
              <String, Object?>{'title_snapshot': values['title']},
              where: 'source_book_id = ?',
              whereArgs: <Object?>[id],
            );
          }
        });
      });

  /// 删除清该书记录/书签与私有副本但保留独立停留历史；使用数据库真实路径而非旧快照。
  static Future<void> delete(int id, String fileName) async {
    final String actual = await _enqueue(() async {
      final Database db = await EbookDatabase.instance();
      return db.transaction((Transaction tx) async {
        final BookMeta book = await _requireBook(tx, id);
        // 源书移除前将当前书名冻结到已有独立历史；不为未统计书虚造零时长条目。
        await tx.update(
          'reading_books',
          <String, Object?>{'title_snapshot': book.title},
          where: 'source_book_id = ?',
          whereArgs: <Object?>[id],
        );
        await tx.delete(
          'bookmarks',
          where: 'book_id = ?',
          whereArgs: <Object?>[id],
        );
        await tx.delete(
          'annotations',
          where: 'book_id = ?',
          whereArgs: <Object?>[id],
        );
        await tx.delete('books', where: 'id = ?', whereArgs: <Object?>[id]);
        return book.fileName;
      });
    });
    invalidateChapters(actual);
    clearLayoutCache();
    try {
      final String path = await bookPath(actual);
      final File copy = File(path);
      if (await copy.exists()) await copy.delete();
      final List<String> parts = p.split(p.normalize(actual));
      if (parts.length == 2 &&
          parts.first.startsWith('book_') &&
          parts.last.startsWith('content.')) {
        final Directory dir = Directory(p.dirname(path));
        if (await dir.exists() && await dir.list().isEmpty) await dir.delete();
      }
    } catch (error) {
      // 元数据已删，沿用原行为仅记录副本清理原因；不递归删除以免扩大范围。
      debugPrint('书架记录与书签已删除，私有副本清理未完成：$error');
    }
    // 只清除用户明确删除的书所对应的两种派生缓存，不动其他正文或独立停留历史。
    await _removeParsedCache(id);
  }
  // #endregion

  // #region 锚点保存与全局样式
  /// 位置在入队前冻结，快速翻页后退出不会让更早写入覆盖最终锚点。
  static Future<void> savePosition(
    int bookId, {
    required int chapterIndex,
    required int offset,
    required int pageIndex,
    int? positionEpoch,
  }) {
    if (chapterIndex < 0 || offset < 0 || pageIndex < 0) {
      // 位置是三元组且都从 0 起算；负数不对应任何真实位置，拒绝而不是夹成 0 掩盖错误。
      throw ArgumentError('阅读位置不能为负数');
    }
    final int readAt = DateTime.now().millisecondsSinceEpoch;
    return _enqueue(() async {
      final Database db = await EbookDatabase.instance();
      bool saved = false;
      final BookMeta book = await db.transaction((Transaction tx) async {
        final BookMeta book = await _requireBook(tx, bookId);
        saved =
            await tx.update(
              'books',
              <String, Object?>{
                'anchor_chapter': chapterIndex,
                'anchor_offset': offset,
                'last_chapter': chapterIndex,
                'last_offset': pageIndex,
                'last_read_at': readAt,
                'content_version': 3,
              },
              // 未带代号的旧主界面也不能写正在由speech持有的位置；新界面必须带reader代号。
              where: positionEpoch == null
                  ? "id = ? AND progress_owner = 'reader'"
                  : "id = ? AND progress_owner = 'reader' AND progress_epoch = ?",
              whereArgs: <Object?>[bookId, ?positionEpoch],
            ) >
            0;
        return book;
      });
      final EbookContent? cached = _contentCache[book.fileName];
      if (saved && cached?.legacyChapters != null) {
        // 只有本代号实际写入后释放旧正文；图文数据保持原来的canonical范围。
        _contentCache[book.fileName] = EbookContent(
          chapters: cached!.chapters,
          richChapters: cached.richChapters,
        );
      }
    });
  }

  /// 旧API只更新原章页字段，不假装知道字符位置；新阅读器使用savePosition。
  static Future<void> saveProgress(int id, int chapter, int page) =>
      _updateBook(id, <String, Object?>{
        'last_chapter': chapter,
        'last_offset': page,
      });

  /// 读取阅读样式：传入 bookId 时返回「该书覆盖优先、否则全局默认」的有效设置。
  static Future<EbookReaderSettings> getReaderSettings({int? bookId}) async {
    await flushProgress();
    final Database db = await EbookDatabase.instance();
    final List<Map<String, Object?>> rows = await db.query(
      'reader_settings',
      where: 'id = 1',
    );
    final EbookReaderSettings fallback = rows.isEmpty
        ? const EbookReaderSettings()
        : EbookReaderSettings.fromMap(
            rows.single,
            extra: _decodeReaderExtra(rows.single['extra_json']),
          );
    // 未指定书或该书没有单独设置时，直接使用全局默认。
    if (bookId == null) return fallback;
    final List<Map<String, Object?>> bookRows = await db.query(
      'book_reader_settings',
      columns: <String>['settings_json'],
      where: 'book_id = ?',
      whereArgs: <Object?>[bookId],
      limit: 1,
    );
    // 没有本书覆盖记录时沿用全局默认，不写空记录。
    if (bookRows.isEmpty) return fallback;
    try { // JSON 解析失败时回退全局默认
      final Object? decoded = jsonDecode(bookRows.single['settings_json'] as String);
      // JSON 必须是对象映射才可还原设置；类型异常按无覆盖处理。
      if (decoded is Map) {
        final EbookReaderSettings bookSettings = EbookReaderSettings.fromMap(
          <String, Object?>{
            for (final MapEntry<Object?, Object?> item in decoded.entries) // 逐项转回字符串键映射
              if (item.key is String) item.key as String: item.value, // 非字符串键不进入设置映射
          },
          // 本书 JSON 同时包含固定列与扩展偏好，扩展偏好从同一映射还原。
          extra: <String, Object?>{
            for (final MapEntry<Object?, Object?> item in decoded.entries) // 扩展映射逐项还原
              if (item.key is String) item.key as String: item.value, // 非字符串键不进入映射
          },
        );
        // 每日目标属于全局偏好，始终取全局列，避免不同书各自保存不同目标造成困惑。
        return bookSettings.copyWith(
          dailyGoalMinutes: fallback.dailyGoalMinutes,
        );
      }
    } catch (_) {
      // 设置 JSON 损坏时回退全局默认，避免一本书的设置坏值让阅读器打不开。
    }
    return fallback;
  }

  /// 保存前显式校验范围，取消设置对话框不会到达此方法。
  static Future<void> saveReaderSettings(EbookReaderSettings settings) {
    settings.validate();
    return _enqueue(() async {
      final Database db = await EbookDatabase.instance();
      await db.update(
        'reader_settings',
        <String, Object?>{
          ...settings.toMap(),
          'extra_json': jsonEncode(settings.toExtraMap()),
        },
        where: 'id = 1',
      );
    });
  }

  /// 解析 reader_settings.extra_json 为扩展偏好映射；空串或损坏时返回空映射。
  static Map<String, Object?> _decodeReaderExtra(Object? raw) {
    // 空值或空串说明还没有扩展偏好（旧版本保存的设置）。
    if (raw is! String || raw.isEmpty) return const <String, Object?>{};
    try { // 解析失败回退全局默认
      final Object? decoded = jsonDecode(raw);
      // 只有映射形式才包含有效偏好。
      return decoded is Map
          ? Map<String, Object?>.from(
              decoded.map(
                (Object? key, Object? value) => MapEntry<String, Object?>(
                  key is String ? key : key.toString(),
                  value,
                ),
              ),
            )
          : const <String, Object?>{};
    } catch (_) {
      // 损坏的扩展 JSON 不阻断阅读，按默认偏好处理。
      return const <String, Object?>{};
    }
  }

  /// 保存某一本书的独立阅读设置（字号、行距、边距、主题、亮度、每日目标）。
  ///
  /// 只改本书覆盖，不影响全局默认或其他书；写前显式校验范围，不静默截断非法值。
  static Future<void> saveBookReaderSettings(
    int bookId,
    EbookReaderSettings settings,
  ) {
    settings.validate();
    return _enqueue(() async {
      final Database db = await EbookDatabase.instance();
      await db.insert(
        'book_reader_settings',
        <String, Object?>{
          'book_id': bookId,
          'settings_json': jsonEncode(<String, Object?>{
            ...settings.toMap(),
            ...settings.toExtraMap(),
          }),
          'updated_at': DateTime.now().millisecondsSinceEpoch,
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    });
  }

  /// 删除某本书的独立覆盖，之后该书重新使用全局默认阅读设置。
  static Future<void> resetBookReaderSettings(int bookId) {
    return _enqueue(() async {
      final Database db = await EbookDatabase.instance();
      await db.delete(
        'book_reader_settings',
        where: 'book_id = ?',
        whereArgs: <Object?>[bookId],
      );
    });
  }

  /// 读取某本书的文本处理规则；没有设置时返回空规则（保持原文、默认分章）。
  static Future<EbookTextRules> getTextRules(int bookId) async {
    final Database db = await EbookDatabase.instance();
    final List<Map<String, Object?>> rows = await db.query(
      'book_reader_settings',
      columns: <String>['settings_json'],
      where: 'book_id = ?',
      whereArgs: <Object?>[bookId],
      limit: 1,
    ); // JSON解析失败按默认规则处理
    // 没有本书设置时自然没有文本规则。
    if (rows.isEmpty) return const EbookTextRules();
    try { // JSON 解析失败按空规则处理，不阻断阅读
      final Object? decoded = jsonDecode(rows.single['settings_json'] as String);
      // 只有映射且含 textRules 时才还原规则。
      if (decoded is Map && decoded['textRules'] is Map) {
        return EbookTextRules.fromMap(
          (decoded['textRules'] as Map).map(
            (Object? key, Object? value) => MapEntry<String, Object?>(
              key is String ? key : key.toString(),
              value,
            ),
          ),
        );
      }
    } catch (_) {
      // JSON 损坏时按默认规则处理，不阻断阅读。
    }
    return const EbookTextRules();
  }

  /// 保存某本书的文本处理规则；合并进该书设置 JSON，不影响字号/主题等既有偏好。
  ///
  /// 保存后清空正文缓存，下次打开按新规则重新解析。
  static Future<void> saveTextRules(int bookId, EbookTextRules rules) {
    return _enqueue(() async {
      final Database db = await EbookDatabase.instance();
      final List<Map<String, Object?>> rows = await db.query(
        'book_reader_settings',
        columns: <String>['settings_json'],
        where: 'book_id = ?',
        whereArgs: <Object?>[bookId],
        limit: 1,
      );
      final Map<String, Object?> merged = <String, Object?>{};
      // 有旧设置时先合并进来；JSON 只按字符串键还原，其他类型忽略。
      if (rows.isNotEmpty) {
        final Object? decoded = jsonDecode(rows.single['settings_json'] as String);
        // 只有映射形式才可合并。
        if (decoded is Map) {
          decoded.forEach((Object? key, Object? value) {
            // 非字符串键不进入设置映射。
            if (key is String) merged[key] = value;
          });
        }
      }
      // 只替换 textRules 字段，保留其他阅读设置。
      merged['textRules'] = rules.toMap();
      await db.insert(
        'book_reader_settings',
        <String, Object?>{
          'book_id': bookId,
          'settings_json': jsonEncode(merged),
          'updated_at': DateTime.now().millisecondsSinceEpoch,
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      // 规则变化后旧正文缓存不再适用，清理本解析缓存让下次打开重算。
      await clearParsedCache(bookId);
    });
  }

  /// 保存全局每日阅读目标（分钟，0 表示不设目标）；只改这一列，不动样式或书本。
  static Future<void> saveDailyGoalMinutes(int minutes) {
    // 目标范围与设置弹窗一致：0..600 分钟，越界直接拒绝而不静默截断。
    if (minutes < 0 || minutes > 600) {
      throw ArgumentError('每日阅读目标需在 0 至 600 分钟之间');
    }
    return _enqueue(() async {
      final Database db = await EbookDatabase.instance();
      await db.update(
        'reader_settings',
        <String, Object?>{'daily_goal_minutes': minutes},
        where: 'id = 1',
      );
    });
  }
  // #endregion

  // #region 封面与书签
  /// 读取 EPUB 原始封面图片字节；TXT、没有封面或图片损坏时返回 null（由书架用占位封面）。
  ///
  /// 只读私有副本，不修改书籍、封面缓存或数据库；解析失败按没有封面处理，不影响打开阅读。
  static Future<Uint8List?> readEpubCover(int bookId) async {
    try { // 读取或解析失败返回 null，由书架回退占位封面
      final Database db = await EbookDatabase.instance();
      final List<Map<String, Object?>> rows = await db.query(
        'books',
        columns: <String>['file_name', 'format'],
        where: 'id = ?',
        whereArgs: <Object?>[bookId],
        limit: 1,
      );
      // 书籍不存在或不是 EPUB 时没有 EPUB 封面可读。
      if (rows.isEmpty || rows.single['format'] != 'epub') return null;
      final String root = await _booksDir(ensureExists: false);
      final String path = _resolveBookPath(
        root,
        rows.single['file_name'] as String,
      );
      final File file = File(path);
      // 私有副本缺失时不抛错，由书架显示占位封面。
      if (!await file.exists()) return null;
      final List<int> bytes = await file.readAsBytes();
      final EpubBookRef reference = await EpubReader.openBook(bytes);
      final Image? cover = await reference.readCover();
      // 无封面声明时返回 null，书架用书名生成的占位封面。
      if (cover == null) return null;
      return cover.getBytes();
    } catch (_) {
      // 损坏 EPUB / 非法封面图只影响缩略图，不让整个书架列表失败。
      return null;
    }
  }

  /// 书签按新到旧显示，具体跳转用章/字符而非保存时的页号。
  static Future<List<EbookBookmark>> listBookmarks(int bookId) async {
    await flushProgress();
    final Database db = await EbookDatabase.instance();
    final List<Map<String, Object?>> rows = await db.query(
      'bookmarks',
      where: 'book_id = ?',
      whereArgs: <Object?>[bookId],
      orderBy: 'created_at DESC, id DESC',
    );
    return List<EbookBookmark>.unmodifiable(rows.map(EbookBookmark.fromMap));
  }

  /// 同一位置不重复插入书签，已有备注只有用户再次明确添加时才更新。
  static Future<EbookBookmark> addBookmark(
    int bookId, {
    required int chapterIndex,
    required int offset,
    String label = '',
  }) {
    if (chapterIndex < 0 || offset < 0) throw ArgumentError('书签位置不能为负数');
    // 没写备注就自动起一个「第 N 章书签」，保证列表里不是一片空白。
    final String clean = label.trim().isEmpty
        ? '第 ${chapterIndex + 1} 章书签'
        : label.trim();
    return _enqueue(() async {
      final Database db = await EbookDatabase.instance();
      return db.transaction((Transaction tx) async {
        await _requireBook(tx, bookId);
        // 同一位置（书 + 章 + 偏移）只留一条书签：重复添加视为更新备注。
        final List<Map<String, Object?>> existing = await tx.query(
          'bookmarks',
          where: 'book_id = ? AND chapter_index = ? AND char_offset = ?',
          whereArgs: <Object?>[bookId, chapterIndex, offset],
          limit: 1,
        );
        if (existing.isNotEmpty) {
          // 已有书签：只改 label，保留原来的 id 与创建时间。
          final int id = existing.single['id'] as int;
          await tx.update(
            'bookmarks',
            <String, Object?>{'label': clean},
            where: 'id = ?',
            whereArgs: <Object?>[id],
          );
          return EbookBookmark.fromMap(<String, Object?>{
            ...existing.single,
            'label': clean,
          });
        }
        // 没有就新建一条，返回带数据库 id 的对象。
        final Map<String, Object?> values = <String, Object?>{
          'book_id': bookId,
          'chapter_index': chapterIndex,
          'char_offset': offset,
          'label': clean,
          'created_at': DateTime.now().millisecondsSinceEpoch,
        };
        final int id = await tx.insert('bookmarks', values);
        return EbookBookmark.fromMap(<String, Object?>{...values, 'id': id});
      });
    });
  }

  /// 备注修改不改变书签位置或原文。
  static Future<void> renameBookmark(int id, String label) {
    final String clean = label.trim();
    if (clean.isEmpty) throw ArgumentError('书签备注不能为空');
    return _enqueue(() async {
      final Database db = await EbookDatabase.instance();
      final int updated = await db.update(
        'bookmarks',
        <String, Object?>{'label': clean},
        where: 'id = ?',
        whereArgs: <Object?>[id],
      );
      if (updated == 0) throw StateError('书签已不存在，请刷新');
    });
  }

  /// 只删除指定书签，不改变当前阅读位置。
  static Future<void> deleteBookmark(int id) => _enqueue(() async {
    final Database db = await EbookDatabase.instance();
    await db.delete('bookmarks', where: 'id = ?', whereArgs: <Object?>[id]);
  });
  // #endregion

  // #region 分组与批量管理
  // 单独管理分组和书架都使用同样的本地排序。
  static const String _groupOrder = 'name COLLATE NOCASE ASC, id ASC';

  /// 分组只管理归属，不涉及书籍文件或阅读进度。
  static Future<List<EbookGroup>> listGroups() async {
    await flushProgress();
    final Database db = await EbookDatabase.instance();
    final List<Map<String, Object?>> rows = await db.query(
      'book_groups',
      orderBy: _groupOrder,
    );
    return List<EbookGroup>.unmodifiable(rows.map(EbookGroup.fromMap));
  }

  /// 分组名去空白并拒绝空值，重名由数据库约束明确报错。
  static Future<EbookGroup> addGroup(String name) {
    final String clean = name.trim();
    if (clean.isEmpty) throw ArgumentError('分组名称不能为空');
    return _enqueue(() async {
      final Database db = await EbookDatabase.instance();
      final Map<String, Object?> values = <String, Object?>{
        'name': clean,
        'created_at': DateTime.now().millisecondsSinceEpoch,
      };
      final int id = await db.insert('book_groups', values);
      return EbookGroup.fromMap(<String, Object?>{...values, 'id': id});
    });
  }

  /// 改名不动任何成员书籍或锚点。
  static Future<void> renameGroup(int id, String name) {
    final String clean = name.trim();
    if (clean.isEmpty) throw ArgumentError('分组名称不能为空');
    return _enqueue(() async {
      final Database db = await EbookDatabase.instance();
      final int count = await db.update(
        'book_groups',
        <String, Object?>{'name': clean},
        where: 'id = ?',
        whereArgs: <Object?>[id],
      );
      if (count == 0) throw StateError('分组已不存在，请刷新');
    });
  }

  /// 解散分组只把成员回未分组，书、书签、批注和进度原样保留。
  static Future<void> deleteGroup(int id) => _enqueue(() async {
    final Database db = await EbookDatabase.instance();
    await db.transaction((Transaction tx) async {
      await _requireGroup(tx, id);
      await tx.update(
        'books',
        <String, Object?>{'group_id': null},
        where: 'group_id = ?',
        whereArgs: <Object?>[id],
      );
      await tx.delete('book_groups', where: 'id = ?', whereArgs: <Object?>[id]);
    });
  });

  /// 批量归组先校验整批，不因中间一书已删除而留下未声明的部分归组。
  static Future<void> assignGroup(List<int> bookIds, int? groupId) {
    final List<int> ids = bookIds.toSet().toList();
    return _enqueue(() async {
      final Database db = await EbookDatabase.instance();
      await db.transaction((Transaction tx) async {
        if (groupId != null) await _requireGroup(tx, groupId);
        for (final int id in ids) {
          await _requireBook(tx, id);
        }
        for (final int id in ids) {
          await tx.update(
            'books',
            <String, Object?>{'group_id': groupId},
            where: 'id = ?',
            whereArgs: <Object?>[id],
          );
        }
      });
    });
  }

  /// 手动阅读状态批量修改，不重置任何字符锚点。
  static Future<void> setReadStates(List<int> bookIds, BookReadState state) {
    final List<int> ids = bookIds.toSet().toList();
    return _enqueue(() async {
      final Database db = await EbookDatabase.instance();
      await db.transaction((Transaction tx) async {
        for (final int id in ids) {
          await _requireBook(tx, id);
        }
        for (final int id in ids) {
          await tx.update(
            'books',
            <String, Object?>{'read_state': state.name},
            where: 'id = ?',
            whereArgs: <Object?>[id],
          );
        }
      });
    });
  }

  /// 逐书完成删除并明确返回失败项目，不假装所有复制文件可以跨文件系统回滚。
  static Future<EbookBatchReport> deleteBooks(List<int> bookIds) async {
    final List<int> ids = bookIds.toSet().toList();
    final List<int> successes = <int>[];
    final List<EbookBatchFailure> failures = <EbookBatchFailure>[];
    // 逐本独立处理：某一本删除失败不影响其它书，最后统一报告成败清单。
    for (final int id in ids) {
      BookMeta? book;
      // 单本失败只记入报告，不中断整批；copy 是文件操作，跨文件系统无法整体回滚。
      try {
        book = await getById(id);
        if (book == null) throw StateError('书籍已不存在');
        await delete(id, book.fileName);
        successes.add(id);
      } catch (error) {
        failures.add(
          EbookBatchFailure(
            id: id,
            label: book?.title ?? '书籍$id',
            error: error.toString(),
          ),
        );
      }
    }
    return EbookBatchReport(successIds: successes, failures: failures);
  }

  /// 确认分组仍然存在；不存在则抛出可读错误。
  ///
  /// 所有引用分组的写操作前都要调它：
  /// 分组可能在另一处被解散，直接写入会留下一条指向空分组的记录。
  static Future<void> _requireGroup(DatabaseExecutor db, int id) async {
    final List<Map<String, Object?>> rows = await db.query(
      'book_groups',
      columns: <String>['id'],
      where: 'id = ?',
      whereArgs: <Object?>[id],
      limit: 1,
    );
    if (rows.isEmpty) throw StateError('分组已不存在，请刷新');
  }
  // #endregion

  // #region 原文批注
  /// 冻结用户勾选的活跃批注与书名；少一条都拒绝，避免把部分导出误报为完整选择。
  static Future<List<EbookAnnotationSearchHit>> selectedAnnotations(
    Iterable<int> selected,
  ) => _enqueue(() async {
    final ids = selected.toSet().toList()..sort();
    // 技术预算只限制一次汇编的体量，不会截断用户已选的尾部条目。
    if (ids.isEmpty || ids.length > 2000)
      throw const FormatException('请明确选择1～2000条批注');
    final db = await EbookDatabase.instance();
    return db.transaction((txn) async {
      final hits = <EbookAnnotationSearchHit>[];
      // 分块避免SQLite变量数限制，各块仍在同一事务取得一致快照。
      for (var start = 0; start < ids.length; start += 300) {
        final chunk = ids.skip(start).take(300).toList();
        final rows = await txn.rawQuery(
          'SELECT a.*, b.title AS book_title FROM annotations a JOIN books b ON b.id = a.book_id WHERE a.deleted_at IS NULL AND a.id IN (${List.filled(chunk.length, '?').join(',')})',
          chunk,
        );
        hits.addAll(
          rows.map(
            (row) => EbookAnnotationSearchHit(
              bookTitle: row['book_title'] as String,
              annotation: EbookAnnotation.fromMap(row),
            ),
          ),
        );
      }
      // 已删除或原书消失时不猜测替换条目，调用方刷新后重新选择。
      if (hits.length != ids.length) throw StateError('所选批注或原书已变化，请刷新后重新选择');
      hits.sort((a, b) {
        final book = a.annotation.bookId.compareTo(b.annotation.bookId);
        // 按书、章、偏移稳定排列，重名书保持各自独立身份。
        if (book != 0) return book;
        final chapter = a.annotation.chapterIndex.compareTo(
          b.annotation.chapterIndex,
        );
        // 同一本书内先按章节排序，保持读书顺序而非检索时间顺序。
        if (chapter != 0) return chapter;
        final offset = a.annotation.startOffset.compareTo(
          b.annotation.startOffset,
        );
        return offset != 0
            ? offset
            : a.annotation.id.compareTo(b.annotation.id);
      });
      return List.unmodifiable(hits);
    });
  });

  /// 跨书字面查找引文和备注，书籍与颜色先在SQL过滤；分批读取避免无限长列表阻塞进入。
  static Future<List<EbookAnnotationSearchHit>> searchAnnotations({
    String query = '',
    int? bookId,
    EbookHighlightColor? color,
    int offset = 0,
  }) => _enqueue(() async {
    final db = await EbookDatabase.instance();
    final where = <String>['a.deleted_at IS NULL'];
    final args = <Object?>[];
    // 关键词使用instr而非LIKE通配，百分号、下划线和引号都只作普通文字。
    if (query.trim().isNotEmpty) {
      where.add('(instr(a.quote, ?) > 0 OR instr(a.note, ?) > 0)');
      args.addAll([query.trim(), query.trim()]);
    }
    // 所属书使用稳定身份，同名书不会混到用户选定的范围内。
    if (bookId != null) {
      where.add('a.book_id = ?');
      args.add(bookId);
    }
    // 颜色仅筛选现存批注定义，不改变正文高亮或保存状态。
    if (color != null) {
      where.add('a.color = ?');
      args.add(color.name);
    }
    final rows = await db.rawQuery(
      '''
      SELECT a.*, b.title AS book_title FROM annotations a
      JOIN books b ON b.id = a.book_id
      WHERE ${where.join(' AND ')}
      ORDER BY a.updated_at DESC, a.id DESC LIMIT 80 OFFSET ?
    ''',
      [...args, offset],
    );
    return List<EbookAnnotationSearchHit>.unmodifiable(
      rows.map(
        (row) => EbookAnnotationSearchHit(
          bookTitle: row['book_title'] as String,
          annotation: EbookAnnotation.fromMap(row),
        ),
      ),
    );
  });

  /// 同一只读事务冻结书名和全部高亮/批注；不取得位置租约、不写进度或任何业务字段。
  static Future<EbookAnnotationsExportSnapshot> annotationsExportSnapshot(
    int bookId,
  ) => _enqueue(() async {
    final Database db = await EbookDatabase.instance();
    // 读事务保证并发改名/删除不产生混合快照；队列只协调既有写入，没有导出标记落库。
    return db.transaction((Transaction tx) async {
      final BookMeta book = await _requireBook(tx, bookId);
      final List<Map<String, Object?>> rows = await tx.query(
        'annotations',
        where: 'book_id = ? AND deleted_at IS NULL',
        whereArgs: <Object?>[bookId],
        orderBy: 'chapter_index ASC, start_offset ASC, id ASC',
      );
      return EbookAnnotationsExportSnapshot(
        bookId: bookId,
        title: book.title,
        annotations: rows.map(EbookAnnotation.fromMap),
      );
    });
  });

  /// 同一书的批注按章节和原文位置排列，图片不改变这些字符范围。
  static Future<List<EbookAnnotation>> listAnnotations(int bookId) async {
    await flushProgress();
    final Database db = await EbookDatabase.instance();
    final List<Map<String, Object?>> rows = await db.query(
      'annotations',
      where: 'book_id = ? AND deleted_at IS NULL',
      whereArgs: <Object?>[bookId],
      orderBy: 'chapter_index ASC, start_offset ASC, id ASC',
    );
    return List<EbookAnnotation>.unmodifiable(
      rows.map(EbookAnnotation.fromMap),
    );
  }

  /// 位置来自实际选区，原文片段仅作展示，不能用搜索重复文字反推位置。
  static Future<EbookAnnotation> addAnnotation(
    int bookId, {
    required int chapterIndex,
    required int startOffset,
    required int endOffset,
    required String quote,
    EbookHighlightColor color = EbookHighlightColor.yellow,
    String note = '',
  }) {
    if (chapterIndex < 0 ||
        startOffset < 0 ||
        endOffset <= startOffset ||
        quote.isEmpty) {
      throw ArgumentError('请选择一段有效原文后添加批注');
    }
    return _enqueue(() async {
      final Database db = await EbookDatabase.instance();
      return db.transaction((Transaction tx) async {
        await _requireBook(tx, bookId);
        final int now = DateTime.now().millisecondsSinceEpoch;
        final Map<String, Object?> values = <String, Object?>{
          'book_id': bookId,
          'chapter_index': chapterIndex,
          'start_offset': startOffset,
          'end_offset': endOffset,
          'color': color.name,
          'note': note.trim(),
          'quote': quote,
          'created_at': now,
          'updated_at': now,
        };
        final int id = await tx.insert('annotations', values);
        return EbookAnnotation.fromMap(<String, Object?>{...values, 'id': id});
      });
    });
  }

  /// 只改颜色和备注，不能在修改过程中移动或改写用户原文。
  static Future<void> updateAnnotation(
    int id, {
    String? note,
    EbookHighlightColor? color,
  }) => _enqueue(() async {
    final Database db = await EbookDatabase.instance();
    final Map<String, Object?> values = <String, Object?>{
      'updated_at': DateTime.now().millisecondsSinceEpoch,
      // 仅用户传入备注时才写该字段，省略值不会清空已有备注。
      if (note != null) 'note': note.trim(),
      // 仅显式选择颜色时更新标记，备注编辑不会顺带改高亮颜色。
      if (color != null) 'color': color.name,
    };
    final int count = await db.update(
      'annotations',
      values,
      where: 'id = ? AND deleted_at IS NULL',
      whereArgs: <Object?>[id],
    );
    // 目标已经软删或不存在时明确失败，旧编辑器不能冒充保存成功。
    if (count == 0) throw StateError('批注已不存在，请刷新');
  });

  /// 删除只写独立标记，保留原身份、时间、备注和原文范围，供最近删除恢复。
  static Future<void> deleteAnnotation(int id) => _enqueue(() async {
    final Database db = await EbookDatabase.instance();
    final changed = await db.update(
      'annotations',
      {'deleted_at': DateTime.now().millisecondsSinceEpoch},
      where: 'id = ? AND deleted_at IS NULL',
      whereArgs: [id],
    );
    // 过期菜单不能把重复删除误报为新的可撤销操作。
    if (changed != 1) throw StateError('批注已删除或不存在，请刷新');
  });

  /// 最近删除仍归属原书，不按时间自动清空，也不进入正文高亮或批注导出。
  static Future<List<EbookAnnotation>> listDeletedAnnotations(int bookId) =>
      _enqueue(() async {
        final db = await EbookDatabase.instance();
        final rows = await db.query(
          'annotations',
          where: 'book_id = ? AND deleted_at IS NOT NULL',
          whereArgs: [bookId],
          orderBy: 'deleted_at DESC, id DESC',
        );
        return List<EbookAnnotation>.unmodifiable(
          rows.map(EbookAnnotation.fromMap),
        );
      });

  /// 事务重查所属书籍与删除状态，只撤销该标记，完全保留原批注内容和位置。
  static Future<void> restoreAnnotation(int id, {required int bookId}) =>
      _enqueue(() async {
        final db = await EbookDatabase.instance();
        await db.transaction((txn) async {
          await _requireBook(txn, bookId);
          final changed = await txn.update(
            'annotations',
            {'deleted_at': null},
            where: 'id = ? AND book_id = ? AND deleted_at IS NOT NULL',
            whereArgs: [id, bookId],
          );
          // 已恢复或源书已移除时不重建身份，防止旧撤销入口覆盖后来内容。
          if (changed != 1) throw StateError('该批注已恢复或不存在，请刷新');
        });
      });
  // #endregion

  // #region 主界面与后台朗读的位置所有权
  /// 显式取得新代号，reader/speech旧异步回调从此不能再覆盖当前位置。
  static Future<int> acquirePositionLease(int bookId, {required String owner}) {
    if (owner != 'reader' && owner != 'speech') {
      throw ArgumentError('未知阅读位置持有者');
    }
    return _enqueue(() async {
      final Database db = await EbookDatabase.instance();
      return db.transaction((Transaction tx) async {
        final BookMeta book = await _requireBook(tx, bookId);
        final int epoch = book.positionEpoch + 1;
        await tx.update(
          'books',
          <String, Object?>{'progress_epoch': epoch, 'progress_owner': owner},
          where: 'id = ?',
          whereArgs: <Object?>[bookId],
        );
        return epoch;
      });
    });
  }

  /// 后台唯一写入朗读位置，CAS失败表示主界面或更新会话已接管，不是可忽略的覆盖许可。
  static Future<bool> saveSpeechPosition(
    int bookId, {
    required int chapterIndex,
    required int offset,
    required int positionEpoch,
  }) {
    if (chapterIndex < 0 || offset < 0 || positionEpoch < 0) {
      // 租约代号由系统分配必为正、位置从 0 起；负数说明调用方状态损坏。
      throw ArgumentError('朗读位置或代号无效');
    }
    final int readAt = DateTime.now().millisecondsSinceEpoch;
    return _enqueue(() async {
      final Database db = await EbookDatabase.instance();
      final int changed = await db.update(
        'books',
        <String, Object?>{
          'anchor_chapter': chapterIndex,
          'anchor_offset': offset,
          'last_chapter': chapterIndex,
          'last_read_at': readAt,
          'content_version': 3,
        },
        where: "id = ? AND progress_owner = 'speech' AND progress_epoch = ?",
        whereArgs: <Object?>[bookId, positionEpoch],
      );
      return changed > 0;
    });
  }

  /// 停止会话只释放自己仍持有的代号，不抢回已由新读者取得的位置。
  static Future<void> releasePositionLease(
    int bookId, {
    required int positionEpoch,
  }) => _enqueue(() async {
    final Database db = await EbookDatabase.instance();
    await db.update(
      'books',
      <String, Object?>{'progress_owner': 'reader'},
      where: "id = ? AND progress_owner = 'speech' AND progress_epoch = ?",
      whereArgs: <Object?>[bookId, positionEpoch],
    );
  });
  // #endregion

  // #region 按需本地图片
  /// 解压文件字节与UI像素解码分离，Lru仅存不可变原始位图字节且总额不超过32MiB。
  static Future<Uint8List> loadEpubImage(
    String fileName,
    String imagePath,
  ) async {
    final String key = '$fileName::$imagePath';
    final Uint8List? hit = _imageCache.remove(key);
    if (hit != null) {
      _imageCache[key] = hit;
      return hit;
    }
    final Uint8List zip = await File(await bookPath(fileName)).readAsBytes();
    final Uint8List bytes = (await compute(
      _readImage,
      _ImageRequest(zip, imagePath),
    )).asUnmodifiableView();
    // 同图并发请求完成可能先后到达，覆盖前扣回旧值，不能把同一份字节重复计入容量。
    final Uint8List? replaced = _imageCache.remove(key);
    if (replaced != null) _imageBytes -= replaced.length;
    while (_imageCache.isNotEmpty &&
        (_imageCache.length >= 8 ||
            _imageBytes + bytes.length > 32 * 1024 * 1024)) {
      final String oldest = _imageCache.keys.first;
      _imageBytes -= _imageCache.remove(oldest)!.length;
    }
    _imageCache[key] = bytes;
    _imageBytes += bytes.length;
    return bytes;
  }

  // #endregion

  // #region 正文缓存与全文搜索
  /// 已转换的书先读章目录，阅读器确认当前位置后再取那一章。旧页号迁移仍走原解析路径。
  static Future<({BookMeta book, EbookReaderDocument document})?>
  loadReaderBook(int id) async {
    final BookMeta? latest = await getById(id);
    if (latest == null) return null;
    final bool rich = latest.format == 'epub';
    final EbookPreparedIndex? index = latest.hasPrecisePosition
        ? await _openPreparedIndex(latest)
        : null;
    if (index != null) {
      Future<EbookContent>? fallback;
      return (
        book: latest,
        document: EbookReaderDocument.indexed(index.chapters, (int i) async {
          final EbookReaderChapter? part = await compute(
            readPreparedEbookChapter,
            index.request(i),
          );
          if (part != null) return part;
          // 副本丢失/损坏仍能回源，不让读取错误重置原进度。
          final EbookContent restored = await (fallback ??= _loadCurrentContent(
            latest,
            includeRich: rich,
          ));
          if (i >= restored.chapters.length ||
              restored.chapters.length != index.chapters.length ||
              restored.chapters[i].textLength != index.chapters[i].textLength ||
              restored.chapters[i].title != index.chapters[i].title) {
            throw StateError('书籍章节已发生变化，请重试加载');
          }
          return EbookReaderChapter(
            restored.chapters[i],
            restored.richChapters?[i],
          );
        }),
      );
    }
    return (
      book: latest,
      document: EbookReaderDocument.legacy(
        await _loadCurrentContent(latest, includeRich: rich),
      ),
    );
  }

  /// 尝试打开本机按章副本的索引。
  ///
  /// 返回 null 表示「用不了副本」，调用方会自动退回读原书：
  /// 目录被系统回收、IO 暂时不可用、后台任务启动失败都会走到这里。
  /// 这类失败不该让用户看到错误——原书还能读，体验没有损失。
  static Future<EbookPreparedIndex?> _openPreparedIndex(BookMeta book) async {
    try {
      final String? path = await _preparedFile(book.id);
      if (path == null) return null;
      final String source = await bookPath(book.fileName);
      return await compute(openPreparedEbook, (
        path: path,
        sourcePath: source,
        format: book.format,
      ));
    } catch (_) {
      // 目录被回收、IO 暂不可用或后台任务启动失败，不代替原书读法。
      return null;
    }
  }

  /// 搜索、朗读等入口可能持有旧书目，仍以仓库当前的位置与私有副本为准。
  static Future<EbookContent> loadContent(
    BookMeta book, {
    bool includeRich = false,
  }) async {
    final BookMeta? latest = await getById(book.id);
    if (latest == null) throw StateError('书籍已不存在，请刷新');
    return _loadCurrentContent(latest, includeRich: includeRich);
  }

  /// 读取当前正文：设置文本规则时跳过旧解析缓存，确保规则立即生效。
  static Future<EbookContent> _loadCurrentContent(
    BookMeta book, {
    required bool includeRich,
  }) async { // 缓存可用时跳过重新解析
    // 精确锚点缺失时仍解析旧章页供定位，不能把缓存的新正文误认成旧版本布局。
    final bool legacy = !book.hasPrecisePosition;
    final EbookContent? cached = _contentCache.remove(book.fileName);
    if (cached != null && // 缓存可用且满足富文本/旧排版要求时直接返回
        (!legacy || cached.legacyChapters != null) &&
        (!includeRich || cached.richChapters != null)) {
      _cache(book.fileName, cached);
      return cached;
    }
    // 设置了文本规则的书不使用旧解析缓存，确保规则变化立即生效。
    final EbookTextRules textRules = await getTextRules(book.id);
    final Future<String?> lookup = legacy || !textRules.isEmpty
        ? Future<String?>.value()
        : _parsedCacheFile(book.id, includeRich);
    final String path = await bookPath(book.fileName);
    final _ParsedContent parsed = await _parseFile(
      path,
      book.format,
      includeLegacy: legacy,
      includeRich: includeRich,
      cacheFile: await lookup,
      captureStamp: legacy,
      textRules: textRules,
    );
    if (parsed.content.chapters.isEmpty) { // 章数变化才更新书籍元数据
      // 没有章节的书无法分页或朗读，视为读取失败；不缓存空内容以免反复命中坏结果。
      throw const FormatException('书籍没有可阅读正文');
    }
    if (book.chapterCount != parsed.content.chapters.length) { // 章数变化才更新元数据
      await _updateBook(book.id, <String, Object?>{
        'chapter_count': parsed.content.chapters.length,
      });
    }
    _cache(book.fileName, parsed.content);
    _saveParsedLater(book, parsed, rich: includeRich);
    return parsed.content;
  }

  static Future<String?>? _parsedCacheRoot;

  /// 定位解析缓存的根目录。
  ///
  /// 拿不到缓存目录时返回 null，调用方会跳过缓存直接解析原书；
  /// 缓存只是加速手段，不应该成为阅读的前置条件。
  static Future<String?> _findParsedCacheDirectory() async {
    try {
      final Directory base = await getApplicationCacheDirectory();
      return p.join(base.path, 'ebook-parsed');
    } catch (_) {
      // 旧平台或忙碌的后台引擎拿不到缓存目录时，仍走原书，不扩大失败影响。
      return null;
    }
  }

  /// 拼出某本书的解析缓存文件路径。
  ///
  /// 文件名里带缓存版本号、书 ID 和「富文本/纯文本」标记：
  /// 版本号用于整体失效旧缓存，rich 标记让同一本书的两种解析结果互不覆盖。
  static Future<String?> _parsedCacheFile(int id, bool rich) async {
    final String? directory = await (_parsedCacheRoot ??=
        _findParsedCacheDirectory());
    return directory == null
        ? null
        : p.join(
            directory,
            'reader-$ebookDiskCacheVersion-$id-${rich ? 'r' : 't'}.cache',
          );
  }

  /// 清理某本书的解析缓存（纯文本与富文本两种），规则变化后强制重新解析。
  static Future<void> clearParsedCache(int id) async {
    final String? directory = await (_parsedCacheRoot ??=
        _findParsedCacheDirectory());
    // 没有缓存目录时无需清理。
    if (directory == null) return;
    // 两种解析结果都删除，避免一种命中旧缓存导致规则不一致。
    for (final String suffix in <String>['t', 'r']) {
      final String path = p.join( // 缓存清理失败不阻断规则保存
        directory,
        'reader-$ebookDiskCacheVersion-$id-$suffix.cache',
      );
      try { // 缓存清理失败不阻断规则保存
        final File file = File(path);
        // 文件不存在时视为已清理。
        if (await file.exists()) await file.delete();
      } catch (_) {
        // 清理失败不阻断规则保存，下次打开因规则标记仍会跳过缓存。
      }
    }
  }

  /// 拼出某本书的「按章副本」文件路径。
  ///
  /// 副本放在与解析缓存同一父目录下的 ebook-prepared 里，
  /// 同样带版本号，改格式时旧副本不会被误用。
  static Future<String?> _preparedFile(int id) async {
    final String? oldRoot = await (_parsedCacheRoot ??=
        _findParsedCacheDirectory());
    return oldRoot == null
        ? null
        : p.join(
            p.dirname(oldRoot),
            'ebook-prepared',
            'prepared-$ebookPreparedVersion-$id.book',
          );
  }

  // 导入或回源成功后才后台转换，使用同一份已解析正文，不在书架批量重读用户原件。
  /// 把已解析的正文排进后台保存队列。
  ///
  /// 几道精心的拦截：
  /// - 没有源文件时间戳（stamp）不保存，无法判断是否过期；
  /// - EPUB 的纯文本结果不能覆盖图文副本；
  /// - 同一本书已在保存中（`_preparingBooks`）就跳过，避免重复写。
  /// 最后用 `Timer.run` 推到下一轮事件循环，不阻塞当前阅读路径。
  static void _saveParsedLater(
    BookMeta book,
    _ParsedContent parsed, {
    required bool rich,
  }) {
    final EbookSourceStamp? stamp = parsed.stamp;
    // 语音或搜索的纯文本输出不能覆盖 EPUB 的图文副本。
    if (stamp == null ||
        (book.format == 'epub' && !rich) ||
        !_preparingBooks.add(book.id))
      return;
    // 推到下一轮事件循环：让当前的正文读取先返回，后台再写盘。
    Timer.run(() {
      unawaited(
        _persistParsed(book, parsed, stamp, rich).whenComplete(() {
          _preparingBooks.remove(book.id);
        }),
      );
    });
  }

  static final Set<int> _preparingBooks = <int>{};

  static Future<void> _persistParsed(
    BookMeta book,
    _ParsedContent parsed,
    EbookSourceStamp stamp,
    bool rich,
  ) async {
    try {
      final String? destination = await _preparedFile(book.id);
      if (destination == null) return;
      // 不把旧页迁移用的另一套正文写到新格式；只保存与当前阅读器一致的正文。
      final EbookContent source = parsed.content;
      // 含旧章数据时剥掉它：旧章只服务于一次性位置迁移，不该写进副本。
      final EbookContent content = source.legacyChapters == null
          ? source
          : EbookContent(
              chapters: source.chapters,
              richChapters: source.richChapters,
            );
      await compute(
        writePreparedEbook,
        EbookDiskWrite(
          destination,
          stamp,
          book.format,
          rich,
          EbookCachedText(parsed.title, content),
        ),
      );
    } catch (_) {
      // isolate 调度或存储失败不改变已经取得的原书，也不报告成打开书失败。
    }
  }

  /// 删除某本书的全部缓存文件（纯文本 + 富文本 + 按章副本）。
  ///
  /// 每一步都单独吞掉「文件不存在」：
  /// 缓存可能已被系统回收，删不掉缓存不该让删书动作失败。
  static Future<void> _removeParsedCache(int id) async {
    // 两种解析结果各一个文件，逐个尝试删除。
    for (final bool rich in <bool>[false, true]) {
      try {
        final String? path = await _parsedCacheFile(id, rich);
        if (path != null) await File(path).delete();
      } on FileSystemException {
        // 已被回收或者不存在；不回滚已经完成的删书动作。
      }
    }
    // 删除一册时也清它自己的转换副本，不影响其他书或缓存目录。
    try {
      final String? path = await _preparedFile(id);
      if (path != null) await File(path).delete();
    } on FileSystemException {
      // 无副本不改变原书删除结果。
    }
  }

  /// 把一份正文放进内存缓存，最多保留 3 本（最近使用优先淘汰）。
  ///
  /// 先 remove 再写入是为了把这本书移到「最近使用」的位置，
  /// 让淘汰顺序真正反映使用频率，而不是插入顺序。
  static void _cache(String fileName, EbookContent content) {
    _contentCache.remove(fileName);
    if (_contentCache.length >= 3) {
      _contentCache.remove(_contentCache.keys.first);
    }
    _contentCache[fileName] = content;
  }

  /// 字面搜索在后台isolate执行，命中与分页共享同一canonical正文。
  static Future<EbookSearchResult> search(
    BookMeta book,
    String query, {
    int limit = 500,
  }) async {
    final EbookContent content = await loadContent(book);
    return compute(
      _searchContent,
      _SearchRequest(content.chapters, query, limit),
    );
  }

  /// 保留旧章节读取入口，优先使用真实书籍元数据以便当前正文规则一致。
  static Future<List<EbookChapter>> loadChapters(
    String fileName,
    String format,
  ) async {
    await flushProgress();
    final Database db = await EbookDatabase.instance();
    final List<Map<String, Object?>> rows = await db.query(
      'books',
      where: 'file_name = ?',
      whereArgs: <Object?>[fileName],
      limit: 1,
    );
    if (rows.isNotEmpty) {
      return (await loadContent(BookMeta.fromMap(rows.single))).chapters;
    }
    return (await _parseFile(
      await bookPath(fileName),
      format,
      includeLegacy: false,
    )).content.chapters;
  }

  /// 原TXT读取入口与导入采用相同后台解码规则。
  static Future<List<EbookChapter>> loadTxt(String fileName) =>
      loadChapters(fileName, 'txt');

  /// 原EPUB读取入口采用增强纯文本规则。
  static Future<List<EbookChapter>> loadEpubChapters(String fileName) =>
      loadChapters(fileName, 'epub');

  /// 删除书后释放对应正文，不全局丢弃其他书的缓存。
  static void invalidateChapters(String fileName) {
    _contentCache.remove(fileName);
    // 删除一书只释放其图片，不使其他正在阅读的书丢失缓存。
    final List<String> images = _imageCache.keys
        .where((String key) => key.startsWith('$fileName::'))
        .toList();
    for (final String key in images) {
      _imageBytes -= _imageCache.remove(key)!.length;
    }
  }

  /// 确认书籍仍然存在，并返回它的元数据。
  ///
  /// 所有针对具体书籍的写操作都先经过这里：
  /// 书可能已在另一个页面被删掉，直接写入会留下孤儿记录。
  static Future<BookMeta> _requireBook(DatabaseExecutor db, int id) async {
    final List<Map<String, Object?>> rows = await db.query(
      'books',
      where: 'id = ?',
      whereArgs: <Object?>[id],
      limit: 1,
    );
    if (rows.isEmpty) throw StateError('书籍已不存在，请刷新');
    return BookMeta.fromMap(rows.single);
  }
  // #endregion
}
