// ─────────────────────────────────────────────────────────────
// 职责：笔记正文/图片、独立模板、元数据、分类及手动回收站的串行持久化边界。
// 对外入口：NotesRepository；纯模型从 notes_domain.dart 导出以兼容原 import。
// 取舍：正文仍在应用私有 notes 目录。保存/整批导入先写独占副本并 flush，
//       再同一 SQLite 事务提交路径及关联；失败只撤销本批副本，不截断旧正文。
//       文件与 SQLite 没有跨介质事务，杀进程可能留下孤立副本，本层不扫描旧文件。
//       普通删除只标记回收站；彻底删除先提交元数据删除再清理明确的私有副本，
//       清理失败不误报提交失败。所有批量目标入队前固定，事务内复核身份及状态。
// ─────────────────────────────────────────────────────────────

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';

import '../../platform/cold_entry_probe.dart';
import '../../platform/sqlite_batch_rows.dart';
import 'notes_database.dart';
import 'notes_domain.dart';
import 'notes_attachments_domain.dart';
import 'notes_attachments_service.dart';
import 'notes_images_domain.dart';
import 'notes_images_file_io.dart';
import 'notes_template_domain.dart';
import 'notes_task_domain.dart';
import 'notes_todo_domain.dart';
import 'notes_search_domain.dart';

export 'notes_domain.dart';
export 'notes_images_file_io.dart' show NotesImageSession;

// #region 串行入口与正文副本
/// 模块唯一持久化入口；界面不持有事务、磁盘目录或自动回收站清理任务。
class NotesRepository {
  // 静态队列覆盖读写和副本清理，避免同进程列表碰到半次提交。
  NotesRepository._();
  static Future<void> _tail = Future<void>.value();
  static const int _chunkSize = 400;

  // 入队先于返回 Future；单次失败仍传给调用方，但不会卡住后续读取或重试。
  static Future<T> _run<T>(Future<T> Function() operation) {
    final Future<T> result = _tail.then((_) async {
      try {
        return await operation();
      } on DatabaseException catch (_) {
        throw const _NotesRepositoryException('笔记数据库操作失败，原事务未提交，请重试。');
      } on FileSystemException catch (_) {
        throw const _NotesRepositoryException('笔记文件读写失败，请检查可用空间后重试。');
      }
    });
    _tail = result.then<void>(
      (_) {},
      onError: (Object error, StackTrace stack) {
        // 仅恢复队列；页面等待的 result 仍携带原始错误，不假装操作成功。
      },
    );
    return result;
  }

  // 正文始终属于本功能的私有目录，文件夹只是数据库分类，不移动正文。
  static Future<String> _notesDir() async {
    final Directory base = await getApplicationDocumentsDirectory();
    final String dir = p.join(base.path, 'notes');
    await Directory(dir).create(recursive: true);
    return dir;
  }

  // 路径校验先于任何读写或清理，旧的异常记录不能把操作扩到 notes 目录以外。
  static String _filePath(String dir, String fileName) {
    final String relative = p.normalize(fileName);
    final String absolute = p.normalize(p.join(dir, relative));
    if (p.isAbsolute(relative) || !p.isWithin(dir, absolute)) {
      // 文件名来自外部输入：绝对路径或 `..` 越界时拒绝，防止读写应用笔记目录外的文件。
      throw const _NotesRepositoryException('笔记正文路径不在应用笔记目录内。');
    }
    return absolute;
  }

  // 一次写入拥有独占目录，不依赖毫秒时间戳保证不同笔记的文件名唯一。
  static Future<String> _writeCopy(String dir, String content) async {
    final Directory copyDir = await Directory(dir).createTemp('note_');
    final String fileName = p.join(p.basename(copyDir.path), 'content.md');
    try {
      await File(_filePath(dir, fileName)).writeAsString(content, flush: true);
      return fileName;
    } catch (_) {
      await _cleanupCopy(dir, fileName);
      rethrow;
    }
  }

  // 只清理明确定义的文件和空独占目录，非递归删除不能连带清掉其他笔记。
  // 提交已成功后清理失败只是遗留副本，不让用户重复新建或误以为未删除。
  static Future<void> _cleanupCopy(String dir, String fileName) async {
    try {
      final String absolute = _filePath(dir, fileName);
      final File file = File(absolute);
      if (await file.exists()) await file.delete();
      final List<String> parts = p.split(p.normalize(fileName));
      if (parts.length == 2 &&
          parts.first.startsWith('note_') &&
          parts.last == 'content.md') {
        final Directory copyDir = Directory(p.dirname(absolute));
        if (await copyDir.exists() && await copyDir.list().isEmpty) {
          await copyDir.delete();
        }
      }
    } catch (error) {
      debugPrint('笔记副本清理未完成（不影响已提交内容）：$error');
    }
  }

  // 单篇正文读取失败仍保留身份和元数据，禁止把失败渲染成可覆盖的空正文。
  static Future<Note> _hydrate(
    Map<String, Object?> row,
    Set<String> tags,
    String dir, {
    List<NoteImage> images = const <NoteImage>[],
  }) async {
    String content = '';
    String? contentError;
    try {
      content = await File(_filePath(dir, row['file_name'] as String))
          .readAsString();
    } catch (_) {
      contentError = '正文无法读取，请重试；不能编辑或导出为一个空文件。';
    }
    final String hint = (row['title_hint'] as String? ?? '').trim();
    final int? deletedAt = row['deleted_at'] as int?;
    return Note(
      id: row['id'] as int,
      fileName: row['file_name'] as String,
      title: contentError == null
          ? extractTitle(content)
          : (hint.isEmpty ? '正文不可用的笔记' : hint),
      content: content,
      contentError: contentError,
      pinned: (row['pinned'] as int) == 1,
      createdAt: DateTime.fromMillisecondsSinceEpoch(row['created_at'] as int),
      updatedAt: DateTime.fromMillisecondsSinceEpoch(row['updated_at'] as int),
      tags: tags,
      folderId: row['folder_id'] as int?,
      images: images,
      deletedAt: deletedAt == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(deletedAt),
    );
  }
  // #endregion

  // #region 一致快照与兼容读取
  /// 同一元数据事务读取全部档案及关联，再在串行队列内读取正文，不混用旧分类。
  static Future<NotesSnapshot> loadSnapshot() => _run(_loadSnapshot);

  /// 进入普通列表只读活跃笔记的全文和附件信息；回收站只读计数，进回收站再读正文。
  static Future<NotesListSnapshot> loadActiveList() => _run(() async {
    ColdEntryProbe.mark('notes.queue.enter');
    final data = await _readSnapshot(activeOnly: true);
    ColdEntryProbe.mark('notes.repository.return');
    return NotesListSnapshot(
      activeNotes: data.notes,
      folders: data.folders,
      tags: data.tags,
      deletedCount: data.deletedCount,
    );
  });

  /// 每页最多40个摘要；分类先交SQL过滤，全文只在有搜索词时逐篇读取。
  /// 不持久化另一份全文索引，避免正文与索引失配；搜索耗时仍需用户真机测量。
  static Future<NotesListSnapshot> loadSummaryPage({
    String keyword = '',
    String? tag,
    int? folderId,
    bool unfiledOnly = false,
    NoteSortOrder sortOrder = NoteSortOrder.updated,
    int offset = 0,
  }) => _run(() async {
    final Database db = await NotesDatabase.instance();
    final String dir = await _notesDir();
    final String query = keyword.trim().toLowerCase();
    final List<String> where = <String>['deleted_at IS NULL'];
    final List<Object?> args = <Object?>[];
    // 未分类和具体文件夹都在分页之前过滤，页数不会因客户端过滤而失真。
    if (unfiledOnly) where.add('folder_id IS NULL');
    // 具体文件夹筛选先交SQL，避免分页后再过滤导致漏项。
    if (folderId != null) {
      where.add('folder_id = ?');
      args.add(folderId);
    }
    // 标签使用关联子查询，避免多标签JOIN重复同一篇笔记。
    if (tag != null) {
      where.add(
        'id IN (SELECT nt.note_id FROM note_tags nt JOIN tags t ON t.id = nt.tag_id WHERE t.name = ?)',
      );
      args.add(tag);
    }
    final String predicate = where.join(' AND ');
    final int total =
        Sqflite.firstIntValue(
          await db.rawQuery(
            'SELECT COUNT(*) FROM notes WHERE deleted_at IS NULL',
          ),
        ) ??
        0;
    final int candidates =
        Sqflite.firstIntValue(
          await db.rawQuery(
            'SELECT COUNT(*) FROM notes WHERE $predicate',
            args,
          ),
        ) ??
        0;
    int scanned = offset;
    final List<Note> summaries = <Note>[];
    // 搜索按小批扫描并即时释放全文，不把所有正文保存在列表快照中。
    while (scanned < candidates && summaries.length < 40) {
      final rows = await db.query(
        'notes',
        where: predicate,
        whereArgs: args,
        orderBy:
            'pinned DESC, ${sortOrder == NoteSortOrder.created ? 'created_at' : 'updated_at'} DESC, id DESC',
        offset: scanned,
        limit: 40,
      );
      // 外部数据变化造成短页时及时结束，禁止无进展循环。
      if (rows.isEmpty) {
        scanned = candidates;
        break;
      }
      // 每篇先读取有限摘要；有关键词才按需读取该篇完整正文作字面匹配。
      for (final row in rows) {
        scanned++;
        final Note note = await _summary(
          row,
          await _tagsOf(db, row['id'] as int),
          dir,
          fullSearch: query,
        );
        // 读取失败保留可见错误卡片，不能静默丢失档案。
        if (query.isEmpty ||
            note.contentError != null ||
            note.title.toLowerCase().contains(query) ||
            note.content.toLowerCase().contains(query)) {
          summaries.add(
            Note(
              id: note.id,
              fileName: note.fileName,
              title: note.title,
              content: query.isEmpty
                  ? extractExcerpt(note.content)
                  : notesSearchExcerpt(note.content, query),
              contentError: note.contentError,
              pinned: note.pinned,
              createdAt: note.createdAt,
              updatedAt: note.updatedAt,
              tags: note.tags,
              folderId: note.folderId,
            ),
          );
        }
        // 满页后记住实际扫描位置，下一次不会跳过本批尚未处理的候选。
        if (summaries.length == 40) break;
      }
    }
    return NotesListSnapshot(
      activeNotes: summaries,
      folders: await _folders(db),
      tags: await _tagDetails(db),
      deletedCount:
          Sqflite.firstIntValue(
            await db.rawQuery(
              'SELECT COUNT(*) FROM notes WHERE deleted_at IS NOT NULL',
            ),
          ) ??
          0,
      totalCount: total,
      nextOffset: scanned,
      hasMore: scanned < candidates,
    );
  });

  /// 普通浏览最多读取8KiB预览；UTF8尾部截断只影响摘要，不参与任何正文写入。
  static Future<Note> _summary(
    Map<String, Object?> row,
    Set<String> tags,
    String dir, {
    required String fullSearch,
  }) async {
    // 标题提示已明确命中时只读有限摘要，避免为标题搜索再次读取整篇大正文。
    final hint = (row['title_hint'] as String? ?? '').toLowerCase();
    // 其余候选仍保持原全文匹配语义，不以8KiB摘要代替正文搜索。
    if (fullSearch.isNotEmpty && !hint.contains(fullSearch))
      return _hydrate(row, tags, dir);
    String content = '';
    String? error;
    // 预览只有限读取正文前段，错误保留元数据而不写回空文。
    try {
      final RandomAccessFile file = await File(
        _filePath(dir, row['file_name'] as String),
      ).open();
      // 句柄必须关闭，翻阅许多摘要也不能耗尽文件描述符。
      try {
        content = utf8.decode(await file.read(8192), allowMalformed: true);
      } finally {
        // 成功或UTF8读取失败都归还句柄，大量摘要翻页不应耗尽文件描述符。
        await file.close();
      }
    } // 摘要失败显示可重试错误，不能使笔记从列表悄悄消失。
    catch (_) {
      // 元数据仍可展示；打开时会重新严格读取，而非拿预览覆盖正文。
      error = '摘要无法读取，请打开后重试';
    }
    return Note(
      id: row['id'] as int,
      fileName: row['file_name'] as String,
      title: (row['title_hint'] as String?) ?? extractTitle(content),
      content: content,
      contentError: error,
      pinned: row['pinned'] == 1,
      folderId: row['folder_id'] as int?,
      createdAt: DateTime.fromMillisecondsSinceEpoch(row['created_at'] as int),
      updatedAt: DateTime.fromMillisecondsSinceEpoch(row['updated_at'] as int),
      tags: tags,
    );
  }

  /// 读取完整快照（活跃 + 回收站），供统计与分类管理这类需要全量数据的页面使用。
  static Future<NotesSnapshot> _loadSnapshot() async {
    final data = await _readSnapshot(activeOnly: false);
    return NotesSnapshot(
      notes: data.notes,
      folders: data.folders,
      tags: data.tags,
    );
  }

  // 内部读取不再次排队；同一元数据事务后，才在原仓库队列中读取对应正文。
  static Future<
    ({
      List<Note> notes,
      List<NoteFolder> folders,
      List<NoteTag> tags,
      int deletedCount,
    })
  >
  _readSnapshot({required bool activeOnly}) async {
    ColdEntryProbe.mark('notes.connection.wait');
    final Database db = await NotesDatabase.instance();
    ColdEntryProbe.mark('notes.connection.ready');
    final catalog = await db.transaction((txn) async {
      ColdEntryProbe.mark('notes.catalog.enter');
      // 分类、标签与计数同批取回；大关联表仍单独读取。排序、标签计数口径不变。
      final Batch index = txn.batch()
        ..query(
          'notes',
          where: activeOnly ? 'deleted_at IS NULL' : null,
          orderBy: 'pinned DESC, updated_at DESC, id DESC',
        )
        ..query('note_folders', orderBy: _folderOrder)
        ..rawQuery(_tagDetailSql);
      if (activeOnly) {
        index.rawQuery(
          'SELECT COUNT(*) AS amount FROM notes WHERE deleted_at IS NOT NULL',
        );
      }
      final List<Object?> data = await index.apply();
      final List<Map<String, Object?>> relations = await txn.rawQuery('''
        SELECT nt.note_id, t.name FROM tags t
        JOIN note_tags nt ON nt.tag_id = t.id
        ${activeOnly ? 'JOIN notes n ON n.id = nt.note_id WHERE n.deleted_at IS NULL' : ''}
        ORDER BY nt.note_id, t.name
      ''');
      final Map<int, Set<String>> names = <int, Set<String>>{};
      for (final Map<String, Object?> relation in relations) {
        names
            .putIfAbsent(relation['note_id'] as int, () => <String>{})
            .add(relation['name'] as String);
      }
      // 只取当前视图会用到的附件归属，但不读任何图片字节；导出所选仍可取得关联。
      final List<Map<String, Object?>> imageRows = activeOnly
          ? await txn.rawQuery('''
              SELECT i.* FROM note_images i JOIN notes n ON n.id = i.note_id
              WHERE n.deleted_at IS NULL
            ''')
          : await txn.query('note_images');
      final Map<int, List<NoteImage>> images = <int, List<NoteImage>>{};
      for (final Map<String, Object?> row in imageRows) {
        images
            .putIfAbsent(row['note_id'] as int, () => <NoteImage>[])
            .add(_imageFromRow(row));
      }
      return (
        rows: sqliteBatchRows(data, 0),
        folders: sqliteBatchRows(data, 1).map(_folderFromRow).toList(),
        tags: sqliteBatchRows(data, 2).map(_tagFromRow).toList(),
        names: names,
        images: images,
        deletedCount: activeOnly
            ? sqliteBatchRows(data, 3).single['amount'] as int
            : 0,
      );
    });
    ColdEntryProbe.mark('notes.catalog.return');
    final List<Note> notes = <Note>[];
    if (catalog.rows.isNotEmpty) {
      final String dir = await _notesDir();
      // 每次最多八个文件并行读取，不为大量笔记无限打开文件句柄。
      for (int start = 0; start < catalog.rows.length; start += 8) {
        notes.addAll(
          await Future.wait(
            catalog.rows
                .skip(start)
                .take(8)
                .map(
                  (row) => _hydrate(
                    row,
                    catalog.names[row['id'] as int] ?? <String>{},
                    dir,
                    images: catalog.images[row['id'] as int] ?? <NoteImage>[],
                  ),
                ),
          ),
        );
      }
    }
    return (
      notes: notes,
      folders: catalog.folders,
      tags: catalog.tags,
      deletedCount: catalog.deletedCount,
    );
  }

  /// 旧列表默认只读活跃笔记；显式 includeDeleted 才包含回收站。
  static Future<List<Note>> listAll({
    bool includeDeleted = false,
    bool deletedOnly = false,
  }) => _run(() async {
    final NotesSnapshot snapshot = await _loadSnapshot();
    if (deletedOnly) return filterNotes(snapshot.notes, deletedOnly: true);
    if (includeDeleted) return snapshot.notes.toList();
    return filterNotes(snapshot.notes);
  });

  /// 读取单篇，默认隐藏回收站；只读回收站预览可显式 includeDeleted。
  static Future<Note?> getById(int id, {bool includeDeleted = false}) =>
      _run(() async {
        _positiveId(id, '笔记');
        final Database db = await NotesDatabase.instance();
        final List<Map<String, Object?>> rows = await db.query(
          'notes',
          where: includeDeleted ? 'id = ?' : 'id = ? AND deleted_at IS NULL',
          whereArgs: <Object?>[id],
          limit: 1,
        );
        if (rows.isEmpty) return null;
        return _hydrate(
          rows.first,
          await _tagsOf(db, id),
          await _notesDir(),
          images: await _imagesOf(db, id),
        );
      });

  /// 总览按主键分批读取完整原文，逐篇释放正文，不把回收站或未保存草稿当作待办来源。
  static Future<NotesTodoBatch> loadTodoBatch({int afterId = 0}) =>
      _run(() async {
        final db = await NotesDatabase.instance();
        final dir = await _notesDir();
        final rows = await db.query(
          'notes',
          where: 'deleted_at IS NULL AND id > ?',
          whereArgs: [afterId],
          orderBy: 'id ASC',
          limit: 24,
        );
        final items = <NotesTodo>[];
        final problems = <String>[];
        int unmapped = 0;
        // 只保留摘要和源偏移，原图、历史及模板都不参与总览扫描。
        for (final row in rows) {
          final note = await _hydrate(row, const <String>{}, dir);
          // 读失败必须单独报告，不能把缺失正文说成没有待办。
          if (note.contentError != null) {
            problems.add('${note.title} · #${note.id}：正文读取失败');
            continue;
          }
          final markers = notesTaskMarkers(note.content);
          unmapped += markers.where((marker) => marker == null).length;
          items.addAll(
            pendingNotesTodos(
              noteId: note.id,
              title: note.title,
              updatedAt: note.updatedAt.millisecondsSinceEpoch,
              content: note.content,
              markers: markers,
            ),
          );
        }
        return NotesTodoBatch(
          items: items,
          problems: problems,
          scanned: rows.length,
          unmapped: unmapped,
          lastId: rows.isEmpty ? afterId : rows.last['id'] as int,
          hasMore: rows.length == 24,
        );
      });

  /// 保持标题/正文搜索范围，排除回收站，不另外建立全文索引或导入服务端。
  static Future<List<Note>> search(String keyword) => _run(
    () async => filterNotes((await _loadSnapshot()).notes, keyword: keyword),
  );

  /// 全部文件夹，未分类没有数据库档案。
  static Future<List<NoteFolder>> listFolders() =>
      _run(() async => _folders(await NotesDatabase.instance()));

  /// 保留旧字符串标签接口，未引用档案仍可管理，不自动清除标签。
  static Future<List<String>> listTags() => _run(() async {
    final Database db = await NotesDatabase.instance();
    final List<Map<String, Object?>> rows = await db.query(
      'tags',
      orderBy: 'name ASC',
    );
    return rows.map((row) => row['name'] as String).toList();
  });

  /// 活跃和回收站引用分别计数，供重命名、合并或删除前说明影响。
  static Future<List<NoteTag>> listTagDetails() =>
      _run(() async => _tagDetails(await NotesDatabase.instance()));

  /// 兼容旧标签查询，不改变标签名大小写。
  static Future<Set<String>> tagsOf(int noteId) => _run(() async {
    _positiveId(noteId, '笔记');
    return _tagsOf(await NotesDatabase.instance(), noteId);
  });

  // 单独读取和首屏批次共用口径，不能在性能分支改变文件夹或标签的顺序。
  static const String _folderOrder = 'name ASC, id ASC';

  // COUNT DISTINCT 防旧关联异常重复造成引用数膨胀；孤立关联不伪装成活跃笔记。
  static const String _tagDetailSql = '''
    SELECT t.id, t.name,
      COUNT(DISTINCT CASE WHEN n.id IS NOT NULL AND n.deleted_at IS NULL
        THEN n.id END) AS active_count,
      COUNT(DISTINCT CASE WHEN n.deleted_at IS NOT NULL
        THEN n.id END) AS deleted_count
    FROM tags t LEFT JOIN note_tags nt ON nt.tag_id = t.id
    LEFT JOIN notes n ON n.id = nt.note_id
    GROUP BY t.id, t.name ORDER BY t.name ASC, t.id ASC
  ''';

  /// 读取全部文件夹，按仓库约定的展示顺序排列。
  static Future<List<NoteFolder>> _folders(DatabaseExecutor db) async =>
      (await db.query(
        'note_folders',
        orderBy: _folderOrder,
      )).map(_folderFromRow).toList();

  /// 读取全部标签及其在活跃/回收站笔记上的引用次数。
  ///
  /// 两个计数分开给出，是为了让删除标签前的确认文案能说清影响面。
  static Future<List<NoteTag>> _tagDetails(DatabaseExecutor db) async =>
      (await db.rawQuery(_tagDetailSql)).map(_tagFromRow).toList();

  // 读取档案只映射纯模型，不创建目录、不取当前时间。
  static NoteFolder _folderFromRow(Map<String, Object?> row) => NoteFolder(
    id: row['id'] as int,
    name: row['name'] as String,
    createdAt: DateTime.fromMillisecondsSinceEpoch(row['created_at'] as int),
  );

  /// 把一行查询结果转成标签对象（含两种引用计数）。
  static NoteTag _tagFromRow(Map<String, Object?> row) => NoteTag(
    id: row['id'] as int,
    name: row['name'] as String,
    activeCount: row['active_count'] as int,
    deletedCount: row['deleted_count'] as int,
  );

  // 接受事务执行器，标签查询不在事务内部绕回数据库连接。
  static Future<Set<String>> _tagsOf(DatabaseExecutor db, int id) async {
    final List<Map<String, Object?>> rows = await db.rawQuery(
      '''
      SELECT t.name FROM tags t JOIN note_tags nt ON nt.tag_id = t.id
      WHERE nt.note_id = ? ORDER BY t.name
    ''',
      <Object?>[id],
    );
    return rows.map((row) => row['name'] as String).toSet();
  }
  // #endregion

  // #region 独立模板快照
  // 每次数据库行读写最多 256 KiB；这只是传输块大小，不限制模板或图片总大小。
  static const int _templateChunkBytes = 256 * 1024;

  // 调用方已进入事务，小块与摘要同成同败，不留下已登记但不完整的模板。
  static Future<void> _writeTemplateBytes(
    DatabaseExecutor db,
    int id,
    String part,
    Uint8List bytes,
  ) async {
    // 用视图拆块而非再复制整个原图，保持原始字节和动画帧不变。
    for (int start = 0; start < bytes.length; start += _templateChunkBytes) {
      final int end = (start + _templateChunkBytes).clamp(0, bytes.length);
      await db.insert('note_template_chunks', <String, Object?>{
        'template_id': id,
        'part': part,
        'chunk_index': start ~/ _templateChunkBytes,
        'bytes': Uint8List.sublistView(bytes, start, end),
      });
    }
  }

  // 按预期字节数逐块核对，缺块/截断不可被当作一份可保存的新草稿。
  static Future<Uint8List> _readTemplateBytes(
    DatabaseExecutor db,
    int id,
    String part,
    int length,
  ) async {
    // 非法摘要先拒绝，避免损坏记录导致无限读取或错误空值。
    if (length < 0) throw StateError('模板大小记录无效，请重新制作模板');
    final BytesBuilder result = BytesBuilder(copy: false);
    // 每次只查询一个小字段，避免 Android 游标因多 MB 图片而无法读取单行。
    for (int start = 0; start < length; start += _templateChunkBytes) {
      final List<Map<String, Object?>> rows = await db.query(
        'note_template_chunks',
        columns: <String>['bytes'],
        where: 'template_id = ? AND part = ? AND chunk_index = ?',
        whereArgs: <Object?>[id, part, start ~/ _templateChunkBytes],
      );
      final int expected = (length - start).clamp(0, _templateChunkBytes);
      // 缺失或错长都明确失败，不生成正文或图片只有一半的模板草稿。
      if (rows.length != 1 ||
          (rows.single['bytes'] as Uint8List).length != expected) {
        throw StateError('模板内容不完整，请重新制作模板');
      }
      result.add(rows.single['bytes'] as Uint8List);
    }
    return result.takeBytes();
  }

  /// 只加载模板名称与身份，不提前读取正文和图片，列表保持轻量。
  static Future<List<NotesTemplate>> listTemplates() => _run(() async {
    final Database db = await NotesDatabase.instance();
    return (await db.query(
          'note_templates',
          columns: <String>['id', 'name'],
          where: 'id NOT IN (SELECT template_id FROM note_recovery)',
          orderBy: 'updated_at DESC, id DESC',
        ))
        .map(
          (row) =>
              NotesTemplate(id: row['id'] as int, name: row['name'] as String),
        )
        .toList(growable: false);
  });

  /// 把当前草稿独立存成模板，不提交笔记，也不关闭当前图片会话。
  static Future<void> saveTemplate({
    required String name,
    required String content,
    required List<String> tags,
    required int? noteId,
    required NotesImageSession? session,
    String? recoveryKind,
    int? recoveryFolder,
    String rawTags = '',
  }) {
    final String fixedName = notesTemplateName(name);
    final Uint8List contentBytes = Uint8List.fromList(utf8.encode(content));
    final Uint8List tagBytes = Uint8List.fromList(
      utf8.encode(jsonEncode(List<String>.of(tags))),
    );
    return _run(() async {
      // 无内容不能成为可复用格式；先校验，保证失败不留下空模板。
      if (content.trim().isEmpty && recoveryKind == null)
        throw const FormatException('正文为空，未保存模板');
      _requireImageSession(session, noteId);
      final Database db = await NotesDatabase.instance();
      // 有源身份时复核仍是活跃笔记，不凭页面携带的旧 ID 读取已删除记录。
      if (noteId != null) {
        await _requireNotes(db, _selectedIds(<int>[noteId]), deleted: false);
      }
      final List<NoteImage> owned = <NoteImage>[
        ...noteId == null ? <NoteImage>[] : await _imagesOf(db, noteId),
        ...?session?.images,
      ];
      validateNotesImageReferences(content, owned);
      final Set<String> references = notesMarkdownImageSources(content)
          .map((source) => source.split('#').first)
          .toSet();
      // 正文、标签及实际引用图片一起提交；任一图片失败则整份模板回滚。
      await db.transaction((txn) async {
        final int templateId = await txn.insert(
          'note_templates',
          <String, Object?>{
            'name': fixedName,
            'content_bytes': contentBytes.length,
            'tags_bytes': tagBytes.length,
            'updated_at': DateTime.now().millisecondsSinceEpoch,
          },
        );
        await _writeTemplateBytes(txn, templateId, 'content', contentBytes);
        await _writeTemplateBytes(txn, templateId, 'tags', tagBytes);
        // 恢复快照不出现在普通模板库；历史保留20份，草稿仅保留最新一份。
        if (recoveryKind != null) {
          final int key = noteId ?? 0;
          await txn.insert('note_recovery', <String, Object?>{
            'template_id': templateId,
            'note_key': key,
            'kind': recoveryKind,
            'folder_id': recoveryFolder,
            'raw_tags': rawTags,
            'captured_at': DateTime.now().millisecondsSinceEpoch,
          });
          final obsolete = await txn.query(
            'note_recovery',
            columns: <String>['template_id'],
            where: 'note_key = ? AND kind = ?',
            whereArgs: <Object?>[key, recoveryKind],
            orderBy: 'captured_at DESC, template_id DESC',
            offset: recoveryKind == 'history' ? 20 : 1,
          );
          // 删除旧载体时由外键同步删除恢复元信息和图片块，避免孤立大对象。
          for (final old in obsolete) {
            await txn.delete(
              'note_templates',
              where: 'id = ?',
              whereArgs: <Object?>[old['template_id']],
            );
          }
        }
        // 逐张读取与写入，避免另建一份包含所有原图字节的内存集合。
        for (final NoteImage image in owned) {
          // 已从正文删去的附件不进入格式模板，源笔记附件本身仍保留。
          if (!references.contains(image.reference)) continue;
          final Uint8List? staged = session == null
              ? null
              : await NotesImagesFileIo.readStaged(session, image.reference);
          final Uint8List bytes =
              staged ?? await NotesImagesFileIo.readImage(image);
          await txn.insert('note_template_images', <String, Object?>{
            'template_id': templateId,
            'reference': image.reference,
            'original_name': image.originalName,
            'byte_length': bytes.length,
          });
          await _writeTemplateBytes(txn, templateId, image.reference, bytes);
        }
      });
    });
  }

  /// 只改模板名称，不重写正文或图片，不以同名模板为覆盖目标。
  static Future<void> renameTemplate(int id, String name) {
    final String fixed = notesTemplateName(name);
    return _run(() async {
      final Database db = await NotesDatabase.instance();
      final int count = await db.update(
        'note_templates',
        <String, Object?>{
          'name': fixed,
          'updated_at': DateTime.now().millisecondsSinceEpoch,
        },
        where: 'id = ?',
        whereArgs: <Object?>[id],
      );
      // 过期身份明确报错，防止列表把未发生的重命名显示成成功。
      if (count != 1) throw StateError('模板已不存在，请刷新重试');
    });
  }

  /// 明确删除独立模板及其级联图片，不影响任何已经生成的笔记。
  static Future<void> deleteTemplate(int id) => _run(() async {
    final Database db = await NotesDatabase.instance();
    final int count = await db.delete(
      'note_templates',
      where: 'id = ?',
      whereArgs: <Object?>[id],
    );
    // 不把过期列表上的删除当成一次新提交，提示用户重新读列表。
    if (count != 1) throw StateError('模板已不存在，请刷新重试');
  });

  /// 模板变为尚未保存的草稿；新图片暂存到独占会话，手动保存才登记笔记。
  static Future<(String, List<String>, NotesImageSession?)> draftFromTemplate(
    int id, {
    int? ownerNoteId,
  }) => _run(() async {
    final Database db = await NotesDatabase.instance();
    final List<Map<String, Object?>> rows = await db.query(
      'note_templates',
      where: 'id = ?',
      whereArgs: <Object?>[id],
      limit: 1,
    );
    // 在列表与编辑页之间模板可能已删除，禁止以空正文代替。
    if (rows.isEmpty) throw StateError('模板已不存在，请返回刷新');
    String content = utf8.decode(
      await _readTemplateBytes(
        db,
        id,
        'content',
        rows.single['content_bytes'] as int,
      ),
    );
    final List<String> tags = (jsonDecode(
      utf8.decode(
        await _readTemplateBytes(
          db,
          id,
          'tags',
          rows.single['tags_bytes'] as int,
        ),
      ),
    ) as List).cast<String>();
    final List<Map<String, Object?>> images = await db.query(
      'note_template_images',
      columns: <String>['reference', 'original_name', 'byte_length'],
      where: 'template_id = ?',
      whereArgs: <Object?>[id],
    );
    NotesImageSession? session;
    // 所有复制完成才把草稿交给页面；中途失败清理本次独占暂存。
    try {
      final Map<String, String> replacements = <String, String>{};
      // 只为含私有图片的模板创建会话，纯文本模板无文件副作用。
      if (images.isNotEmpty) {
        session = await NotesImagesFileIo.beginSession(ownerNoteId);
      }
      // 每次新建分配新图片 key，不能复用模板或原笔记的附件身份。
      for (final Map<String, Object?> row in images) {
        final String reference = row['reference'] as String;
        final Uint8List bytes = await _readTemplateBytes(
          db,
          id,
          reference,
          row['byte_length'] as int,
        );
        final NoteImage image = await NotesImagesFileIo.stage(
          session!,
          bytes,
          row['original_name'] as String,
        );
        replacements[reference] = image.reference;
      }
      // 单遍重映射模板内的私有附件身份，正文中的同路径引用一起保持指向新副本。
      if (replacements.isNotEmpty) {
        final RegExp pattern = RegExp(
          replacements.keys.map(RegExp.escape).join('|'),
        );
        content = content.replaceAllMapped(
          pattern,
          (match) => replacements[match[0]]!,
        );
      }
      validateNotesImageReferences(content, session?.images ?? <NoteImage>[]);
      return (content, List<String>.unmodifiable(tags), session);
    } // 恢复副本构造失败关闭新图片会话，避免失败草稿残留句柄。
    catch (_) {
      // 只关闭本次新建句柄，不删除模板快照；下次仍可重新尝试。
      await NotesImagesFileIo.closeSession(session);
      rethrow;
    }
  });

  /// 列出小型恢复摘要，不提前读取正文或图片；noteId为空对应新建草稿。
  static Future<List<Map<String, Object?>>> listRecovery(
    int? noteId,
    String kind,
  ) => _run(() async {
    final db = await NotesDatabase.instance();
    return db.query(
      'note_recovery',
      where: 'note_key = ? AND kind = ?',
      whereArgs: <Object?>[noteId ?? 0, kind],
      orderBy: 'captured_at DESC, template_id DESC',
    );
  });

  /// 丢弃草稿只删除恢复载体，原笔记、历史与已保存图片不受影响。
  static Future<void> clearRecoveryDraft(int? noteId) => _run(() async {
    final db = await NotesDatabase.instance();
    await db.transaction((txn) async {
      final rows = await txn.query(
        'note_recovery',
        where: 'note_key = ? AND kind = ?',
        whereArgs: <Object?>[noteId ?? 0, 'draft'],
      );
      // 草稿关联只指向隐藏快照，逐项删载体让外键同步清理分块。
      for (final row in rows) {
        await txn.delete(
          'note_templates',
          where: 'id = ?',
          whereArgs: <Object?>[row['template_id']],
        );
      }
    });
  });
  // #endregion

  // #region 图片会话、所有权与导出字节快照
  // 元数据构造仍是纯值；异常路径不能被拿来生成任何文件操作目标。
  static NoteImage _imageFromRow(Map<String, Object?> row) => NoteImage(
    key: row['image_key'] as String,
    extension: row['extension'] as String,
    originalName: row['original_name'] as String,
    byteLength: row['byte_length'] as int,
  );

  // 始终按所属笔记查询，不能通过全局身份直接借用另一篇的图片。
  static Future<List<NoteImage>> _imagesOf(
    DatabaseExecutor db,
    int noteId,
  ) async => (await db.query(
    'note_images',
    where: 'note_id = ?',
    whereArgs: <Object?>[noteId],
    orderBy: 'image_key ASC',
  )).map(_imageFromRow).toList(growable: false);

  // 空会话表示无新增附件；非空会话必须与本次笔记身份一致，禁止重复提交或跨笔记挪用。
  static void _requireImageSession(NotesImageSession? session, int? noteId) {
    if (session != null && (session.isClosed || session.noteId != noteId)) {
      throw const _NotesRepositoryException('图片会话与本次笔记不一致，未提交。');
    }
  }

  /// 第一次选图才创建暂存句柄，不提前创建笔记记录或占用新笔记 ID。
  static Future<NotesImageSession> beginImageSession({int? noteId}) =>
      _run(() async {
        if (noteId != null) {
          final Database db = await NotesDatabase.instance();
          await _requireNotes(db, _selectedIds(<int>[noteId]), deleted: false);
        }
        return NotesImagesFileIo.beginSession(noteId);
      });

  /// 暂存完整原字节；入队前固定内容，来源文件后续变化不能改变本次附件。
  static Future<NoteImage> stageImage(
    NotesImageSession session,
    Uint8List bytes,
    String originalName,
  ) {
    final Uint8List fixed = Uint8List.fromList(bytes);
    return _run(() => NotesImagesFileIo.stage(session, fixed, originalName));
  }

  // 补偿/放弃只允许清理本会话尚未DB登记的永久目标，不凭内存标识误删已保存附件。
  static Future<void> _requireUnregisteredSessionImages(
    DatabaseExecutor db,
    NotesImageSession? session, {
    bool includeStaged = false,
  }) async {
    final List<NoteImage> candidates = <NoteImage>[
      ...?session?.pendingPermanentImages,
      if (includeStaged) ...?session?.images,
    ];
    for (final NoteImage image in candidates) {
      final List<Map<String, Object?>> rows = await db.query(
        'note_images',
        columns: <String>['image_key'],
        where: 'image_key = ?',
        whereArgs: <Object?>[image.key],
        limit: 1,
      );
      if (rows.isNotEmpty) {
        // 已有登记记录说明图片归别的笔记所有，不能当作本会话的未提交目标清理。
        throw const _NotesRepositoryException('有图片已经登记，禁止作为未提交目标清理。');
      }
    }
  }

  static Future<List<NoteImage>> _promoteImages(
    DatabaseExecutor db,
    NotesImageSession? session,
  ) async {
    // 新暂存身份也先核对全局登记，避免旧记录文件缺失时误创建同名副本。
    await _requireUnregisteredSessionImages(db, session, includeStaged: true);
    return NotesImagesFileIo.promote(session);
  }

  /// 放弃等待本页暂存和失败新副本的清理；先复核未登记，不碰旧附件。
  static Future<void> discardImageSession(NotesImageSession? session) =>
      _run(() async {
        if (session != null && session.pendingPermanentImages.isNotEmpty) {
          await _requireUnregisteredSessionImages(
            await NotesDatabase.instance(),
            session,
          );
        }
        await NotesImagesFileIo.closeSession(session);
      });

  /// 私有图片读取同时核对规范路径及笔记/会话所属，不能靠复制引用读取其他笔记图片。
  static Future<Uint8List> readPreviewImage({
    required int? noteId,
    required String reference,
    NotesImageSession? session,
  }) => _run(() async {
    if (!isNotesImageReference(reference)) {
      // 旧格式引用要区分「本应用的私有图片」和「普通本地路径」：
      // 带私有命名空间却解析不出完整身份，说明数据损坏，拒绝而不是当普通文件读。
      if (mentionsNotesImageNamespace(reference)) {
        throw const _NotesRepositoryException('私有图片引用格式无效或越界。');
      }
      return NotesImagesFileIo.readLegacyLocal(reference);
    }
    _requireImageSession(session, noteId);
    if (session != null) {
      final Uint8List? staged = await NotesImagesFileIo.readStaged(
        session,
        reference,
      );
      if (staged != null) return staged;
    }
    if (noteId == null) throw const _NotesRepositoryException('图片不属于此新建笔记。');
    _positiveId(noteId, '笔记');
    final Database db = await NotesDatabase.instance();
    final List<NoteImage> images = await _imagesOf(db, noteId);
    for (final NoteImage image in images) {
      // 只有在本次笔记的图片清单里找得到的引用才允许读，避免借引用读到别的文件。
      if (image.reference == reference) {
        return NotesImagesFileIo.readImage(image);
      }
    }
    throw const _NotesRepositoryException('图片未登记在此笔记中，不能跨笔记读取。');
  });

  // ZIP每次读图前都复核正文身份；中途修改/删除必须停止，不混合两版正文与图片。
  static Future<void> _requireImageExportSnapshot(
    DatabaseExecutor db,
    Note snapshot,
  ) async {
    final Map<String, Object?> row = (await _requireNotes(
      db,
      _selectedIds(<int>[snapshot.id]),
      deleted: snapshot.isDeleted,
    )).single;
    if (row['file_name'] != snapshot.fileName) {
      // 正文文件名变了说明这篇笔记被重新保存过：旧快照对应的图片归属已失效。
      throw const _NotesRepositoryException('笔记已重新保存，请刷新后再导出图片包。');
    }
  }

  /// 冻结全部私有附件清单并用同配置AST核对真实图片引用，不全篇预读原图字节。
  static Future<List<NoteImage>> imageManifestForExport(Note snapshot) =>
      _run(() async {
        final Database db = await NotesDatabase.instance();
        await _requireImageExportSnapshot(db, snapshot);
        final List<NoteImage> images = await _imagesOf(db, snapshot.id);
        validateNotesImageReferences(snapshot.content, images);
        if (images.any((image) => !isValidNoteImage(image))) {
          // 打包前先校验全部图片元数据，避免写一半才发现坏条目、留下不完整 ZIP。
          throw const _NotesRepositoryException('图片元数据异常，不能导出完整图片包。');
        }
        // 用户确认每个ZIP原始图片总量32MiB；先用所属元数据BigInt累加，不先读原图。
        BigInt total = BigInt.zero;
        for (final NoteImage image in images) {
          total += BigInt.from(image.byteLength);
        }
        if (total > BigInt.from(32 * 1024 * 1024)) {
          // 先按元数据里的字节数累加判断总量，超限时整批拒绝：
          // 不先读原图再发现超限，避免白读几十 MiB；笔记与图片本身都保留。
          throw const _NotesRepositoryException(
            '此笔记全部私有图片原始总量超过32MiB，未打包；笔记和图片仍保留，可继续MD/TXT正文导出。',
          );
        }
        return List<NoteImage>.unmodifiable(images);
      });

  /// 逐张读取已冻结清单中的图片；所属、正文版本、大小或格式不一致均拒绝。
  static Future<NotesImageBytes> readImageForExport(
    Note snapshot,
    NoteImage image,
  ) => _run(() async {
    final Database db = await NotesDatabase.instance();
    await _requireImageExportSnapshot(db, snapshot);
    final List<Map<String, Object?>> rows = await db.query(
      'note_images',
      where: 'note_id = ? AND image_key = ?',
      whereArgs: <Object?>[snapshot.id, image.key],
      limit: 1,
    );
    if (rows.isEmpty) throw const _NotesRepositoryException('图片已不存在或不属于此笔记。');
    final NoteImage current = _imageFromRow(rows.single);
    if (current.extension != image.extension ||
        current.byteLength != image.byteLength) {
      throw const _NotesRepositoryException('图片清单已变化，未混用旧附件导出。');
    }
    return NotesImageBytes(
      image: current,
      bytes: await NotesImagesFileIo.readImage(current),
    );
  });

  // 与正文、标签同一 SQLite 事务登记新增附件；全局主键拒绝共享/冲突身份。
  static Future<void> _registerImages(
    DatabaseExecutor db,
    int noteId,
    List<NoteImage> images,
  ) async {
    for (final NoteImage image in images) {
      // 登记前逐张校验，坏元数据不写库，防止后续导出/清理时越界。
      if (!isValidNoteImage(image)) {
        throw const _NotesRepositoryException('图片元数据无效。');
      }
      await db.insert('note_images', <String, Object?>{
        'image_key': image.key,
        'note_id': noteId,
        'extension': image.extension,
        'original_name': image.originalName,
        'byte_length': image.byteLength,
      });
    }
  }

  /// 读取某篇笔记的全部附件（按身份排序）。
  static Future<List<NoteAttachment>> listAttachments(int noteId) => _run(() async {
    final Database db = await NotesDatabase.instance();
    return _attachmentsOf(db, noteId);
  });

  /// 按所属笔记查询附件；不能通过全局身份借用另一篇的附件。
  static Future<List<NoteAttachment>> _attachmentsOf(
    DatabaseExecutor db,
    int noteId,
  ) async => (await db.query(
    'note_attachments',
    where: 'note_id = ?',
    whereArgs: <int>[noteId],
    orderBy: 'attachment_key ASC',
  )).map(_attachmentFromRow).toList(growable: false);

  /// 数据库行还原附件；字段缺失用安全默认值。
  static NoteAttachment _attachmentFromRow(Map<String, Object?> row) =>
      NoteAttachment(
        key: row['attachment_key'] as String,
        extension: row['extension'] as String,
        originalName: row['original_name'] as String,
        byteLength: row['byte_length'] as int,
      );

  /// 在事务内登记附件索引；元数据非法时拒绝写入。
  static Future<void> _registerAttachments(
    DatabaseExecutor db,
    int noteId,
    List<NoteAttachment> attachments,
  ) async {
    for (final NoteAttachment attachment in attachments) {
      // 登记前校验身份格式与大小，防止后续读写时越界或读到空副本。
      if (!isNotesAttachmentReference(attachment.reference) ||
          attachment.byteLength <= 0) {
        throw const _NotesRepositoryException('附件元数据无效。');
      }
      await db.insert('note_attachments', <String, Object?>{
        'attachment_key': attachment.key,
        'note_id': noteId,
        'extension': attachment.extension,
        'original_name': attachment.originalName,
        'byte_length': attachment.byteLength,
      });
    }
  }
  // #endregion

  // #region 正文保存与整批正文导入
  /// 新建正文、标签、文件夹及会话图片一次提交；失败补偿新副本并保留暂存重试。
  static Future<Note> create(
    String content, {
    List<String> tags = const <String>[],
    int? folderId,
    NotesImageSession? imageSession,
    NotesAttachmentSession? attachmentSession,
  }) {
    final Set<String> names = Set<String>.unmodifiable(normalizeNoteTags(tags));
    return _run(
      () async => (await _insertTexts(
        <String>[content],
        tags: names,
        folderId: folderId,
        imageSession: imageSession,
        attachmentSession: attachmentSession,
      )).single,
    );
  }

  /// MD/TXT 内容全部作为新笔记，包含空文和重复文；本批失败不覆盖或半批写入。
  static Future<int> importTexts(List<String> contents, {int? folderId}) {
    final List<String> fixed = List<String>.unmodifiable(contents);
    return _run(
      () async => (await _insertTexts(
        fixed,
        tags: const <String>{},
        folderId: folderId,
      )).length,
    );
  }

  // 外部文件选择和解码由导入层承担；本方法只把完整正文副本原子地登记为新记录。
  static Future<List<Note>> _insertTexts(
    List<String> contents, {
    required Set<String> tags,
    int? folderId,
    NotesImageSession? imageSession,
    NotesAttachmentSession? attachmentSession,
  }) async {
    // 图片会话只能用于「导入为一篇新笔记」：多篇时它该归谁说不清，直接拒绝。
    _requireImageSession(imageSession, null);
    if (imageSession != null && contents.length != 1) { // 图片会话只能提交一篇笔记
      throw const _NotesRepositoryException('图片会话只能提交为一篇新笔记。');
    }
    if (contents.isEmpty) return <Note>[]; // 空内容不产生任何笔记
    final Database db = await NotesDatabase.instance();
    final String dir = await _notesDir();
    // 先把每篇正文写成私有副本，再统一登记数据库；
    // 任一步失败就回滚已写出的文件和图片，不留半截导入。
    final List<String> copies = <String>[];
    List<NoteImage> newImages = <NoteImage>[];
    List<NoteAttachment> newAttachments = <NoteAttachment>[];
    final List<Note> inserted = <Note>[];
    try {
      // 第一步：写正文副本（按给定顺序）。
      for (final String content in contents) {
        copies.add(await _writeCopy(dir, content));
      }
      // 第二步：把本次图片会话提升为正式图片，拿到可登记的新图片列表。
      newImages = await _promoteImages(db, imageSession);
      // 第三步：把本次附件会话提升为私有副本，拿到可登记的附件列表。
      newAttachments = await NotesAttachmentsService.promote(attachmentSession);
      // 第四步：单事务登记全部笔记、标签、图片与附件关联。
      await db.transaction((txn) async {
        await _requireFolder(txn, folderId);
        final int now = DateTime.now().millisecondsSinceEpoch;
        for (int index = 0; index < contents.length; index++) { // 按内容顺序逐篇登记
          final String content = contents[index];
          final String title = extractTitle(content);
          final int id = await txn.insert('notes', <String, Object?>{
            'file_name': copies[index],
            'title_hint': title,
            'pinned': 0,
            'created_at': now,
            'updated_at': now,
            'deleted_at': null,
            'folder_id': folderId,
          });
          // 标签、图片与附件都在同一事务里挂上：要么全成、要么全不成。
          await _setNoteTags(txn, id, tags);
          await _registerImages(txn, id, newImages);
          await _registerAttachments(txn, id, newAttachments);
          inserted.add(
            Note(
              id: id,
              fileName: copies[index],
              title: title,
              content: content,
              pinned: false,
              createdAt: DateTime.fromMillisecondsSinceEpoch(now),
              updatedAt: DateTime.fromMillisecondsSinceEpoch(now),
              tags: tags,
              folderId: folderId,
              images: newImages,
            ),
          );
        }
      });
    } catch (_) {
      // 回滚：删掉已经写出的正文副本与提升后的图片文件。
      for (final String fileName in copies) {
        await _cleanupCopy(dir, fileName);
      }
      await NotesImagesFileIo.cleanupImages(newImages);
      await NotesAttachmentsService.cleanup(newAttachments);
      rethrow;
    }
    // 成功：关闭图片与附件会话并标记已提交（不清理文件）。
    await NotesImagesFileIo.closeSession(imageSession, committed: true);
    await NotesAttachmentsService.closeSession(attachmentSession, committed: true);
    // 直接返回已提交的值，不在提交后读盘而误报保存失败、诱导重复导入。
    return inserted;
  }

  /// 更新保持旧正文直到新副本提交；未显式 updateFolder 时保留旧文件夹。
  static Future<void> update(
    int id,
    String content, {
    String? expectedContent,
    List<String>? tags,
    int? folderId,
    bool updateFolder = false,
    NotesImageSession? imageSession,
    NotesAttachmentSession? attachmentSession,
  }) {
    final Set<String>? names = tags == null
        ? null
        : Set<String>.unmodifiable(normalizeNoteTags(tags));
    return _run(() async {
      _requireImageSession(imageSession, id);
      final Database db = await NotesDatabase.instance();
      final Map<String, Object?> original = (await _requireNotes(
        db,
        _selectedIds(<int>[id]),
        deleted: false,
      )).single;
      final String dir = await _notesDir();
      final String oldName = original['file_name'] as String;
      final File oldFile = File(_filePath(dir, oldName));
      // 快捷待办必须基于仍相同的全文快照，拒绝覆盖别处刚保存的正文。
      if (expectedContent != null &&
          (!await oldFile.exists() ||
              await oldFile.readAsString() != expectedContent)) {
        throw const _NotesRepositoryException('笔记已变化，请重新读取后勾选。');
      }
      // 原文件存在但不可读时不替换；文件已经缺失时保留旧接口的显式修复能力。
      if (await oldFile.exists()) {
        // 原文件不可读时中止更新，避免把读取错误变成空正文修复。
        try {
          await oldFile.readAsString();
        } // 不可读与不存在分开处理，前者不能继续覆盖。
        catch (_) {
          throw const _NotesRepositoryException('原正文无法读取，为避免覆盖已中止保存。');
        }
      }
      final String newName = await _writeCopy(dir, content);
      List<NoteImage> newImages = <NoteImage>[];
      List<NoteAttachment> newAttachments = <NoteAttachment>[];
      // 新正文与附件先准备，再用事务比较旧身份后切换路径。
      try {
        newImages = await _promoteImages(db, imageSession);
        // 附件与图片同样在事务前提升为私有副本，失败时一起补偿。
        newAttachments = await NotesAttachmentsService.promote(attachmentSession);
        await db.transaction((txn) async {
          await _requireNotes(txn, <int>[id], deleted: false);
          // 仅显式变更归属时复核文件夹，快捷勾选保留原关系。
          if (updateFolder) await _requireFolder(txn, folderId);
          final int changed = await txn.update(
            'notes',
            <String, Object?>{
              'file_name': newName,
              'title_hint': extractTitle(content),
              'updated_at': DateTime.now().millisecondsSinceEpoch,
              // 未指定更新归属时不拿旧页面的文件夹覆盖当前关系。
              if (updateFolder) 'folder_id': folderId,
            },
            where: 'id = ? AND file_name = ? AND deleted_at IS NULL',
            whereArgs: <Object?>[id, oldName],
          );
          // 旧文件身份已经变更时回滚本次，不能覆盖更晚的编辑结果。
          if (changed != 1) {
            // 更新影响行数不为 1 说明笔记已被改过或删除：整个事务回滚，不覆盖用户的新内容。
            throw const _NotesRepositoryException('笔记已变化，未覆盖原内容，请重新读取。');
          }
          // 标签未显式提交时保持原关联，待办勾选不重写标签。
          if (names != null) await _setNoteTags(txn, id, names);
          // 不删除未引用的旧附件；本次新图片与新附件随正文和元数据一起登记。
          await _registerImages(txn, id, newImages);
          await _registerAttachments(txn, id, newAttachments);
        });
      } // 事务失败只补偿本次新副本，旧正文仍由原身份引用。
      catch (_) {
        await _cleanupCopy(dir, newName);
        await NotesImagesFileIo.cleanupImages(newImages);
        await NotesAttachmentsService.cleanup(newAttachments);
        rethrow;
      }
      await NotesImagesFileIo.closeSession(imageSession, committed: true);
      await NotesAttachmentsService.closeSession(attachmentSession, committed: true);
      await _cleanupCopy(dir, oldName);
    });
  }
  // #endregion

  // #region 批量笔记状态与手动回收站
  /// 旧单条置顶入口保留，回收站笔记不能以编辑接口修改。
  static Future<void> togglePin(int id, bool pinned) =>
      setPinnedMany(<int>[id], pinned);

  /// 普通删除兼容旧入口，但现在只移入回收站，正文和关联完整保留。
  static Future<void> delete(int id) => trashMany(<int>[id]);

  /// 整批活跃笔记移入回收站，不改变正文、编辑时间、标签或置顶。
  static Future<void> trashMany(Iterable<int> ids) => _changeMany(
    _selectedIds(ids),
    deleted: false,
    values: () => <String, Object?>{
      'deleted_at': DateTime.now().millisecondsSinceEpoch,
    },
  );

  /// 整批恢复原有正文、标签和置顶；文件夹若已被删除，之前已统一迁回未分类。
  static Future<void> restoreMany(Iterable<int> ids) => _changeMany(
    _selectedIds(ids),
    deleted: true,
    values: () => <String, Object?>{'deleted_at': null},
  );

  /// 置顶只改用户标记，不把批量管理伪装成正文修改。
  static Future<void> setPinnedMany(Iterable<int> ids, bool pinned) =>
      _changeMany(
        _selectedIds(ids),
        deleted: false,
        values: () => <String, Object?>{'pinned': pinned ? 1 : 0},
      );

  // 在事务中一次复核全选区，再分块更新；分块不是独立事务，失败整体回滚。
  static Future<void> _changeMany(
    List<int> ids, {
    required bool deleted,
    required Map<String, Object?> Function() values,
  }) => _run(() async {
    final Database db = await NotesDatabase.instance();
    await db.transaction((txn) async {
      await _requireNotes(txn, ids, deleted: deleted);
      final Map<String, Object?> fixedValues = values();
      for (final List<int> chunk in _chunks(ids)) {
        await txn.update(
          'notes',
          fixedValues,
          where: 'id IN (${_placeholders(chunk.length)})',
          whereArgs: chunk,
        );
      }
    });
  });

  /// 批量移动活跃笔记到一个明确文件夹；null 是未分类，不移动磁盘文件。
  static Future<void> moveMany(Iterable<int> ids, int? folderId) {
    final List<int> fixed = _selectedIds(ids);
    return _run(() async {
      final Database db = await NotesDatabase.instance();
      await db.transaction((txn) async {
        await _requireNotes(txn, fixed, deleted: false);
        await _requireFolder(txn, folderId);
        for (final List<int> chunk in _chunks(fixed)) {
          await txn.update(
            'notes',
            <String, Object?>{'folder_id': folderId},
            where: 'id IN (${_placeholders(chunk.length)})',
            whereArgs: chunk,
          );
        }
      });
    });
  }

  /// 仅对勾选的活跃笔记添加或移除标签，不覆盖未涉及的其他标签。
  static Future<void> changeTagsMany(
    Iterable<int> ids,
    Iterable<String> names, {
    required bool add,
  }) {
    final List<int> fixed = _selectedIds(ids);
    final Set<String> tags = Set<String>.unmodifiable(normalizeNoteTags(names));
    return _run(() async {
      if (tags.isEmpty) throw const _NotesRepositoryException('请先输入要添加或移除的标签。');
      final Database db = await NotesDatabase.instance();
      await db.transaction((txn) async {
        await _requireNotes(txn, fixed, deleted: false);
        for (final String name in tags) {
          final int? tagId = add
              ? await _ensureTag(txn, name)
              : await _tagIdByName(txn, name);
          if (tagId == null) continue;
          if (add) {
            for (final int id in fixed) {
              await txn.insert('note_tags', <String, Object?>{
                'note_id': id,
                'tag_id': tagId,
              }, conflictAlgorithm: ConflictAlgorithm.ignore);
            }
          } else {
            for (final List<int> chunk in _chunks(fixed)) {
              await txn.delete(
                'note_tags',
                where:
                    'tag_id = ? AND note_id IN (${_placeholders(chunk.length)})',
                whereArgs: <Object?>[tagId, ...chunk],
              );
            }
          }
        }
      });
    });
  }

  /// 仅回收站中的选中笔记可彻底删除，界面必须先确认，不允许绕过回收站删除活跃项。
  static Future<void> permanentlyDeleteMany(Iterable<int> ids) {
    final List<int> fixed = _selectedIds(ids);
    return _run(() => _permanentlyDelete(fixed));
  }

  // 先验证路径并提交整批元数据删除，之后清理明确的正文；无跨介质原子删除承诺。
  static Future<void> _permanentlyDelete(List<int> ids) async {
    final Database db = await NotesDatabase.instance();
    final String dir = await _notesDir();
    final (List<String>, List<NoteImage>) files = await db.transaction((
      txn,
    ) async {
      final List<Map<String, Object?>> rows = await _requireNotes(
        txn,
        ids,
        deleted: true,
      );
      final List<String> names = rows
          .map((row) => row['file_name'] as String)
          .toList();
      for (final String name in names) {
        _filePath(dir, name);
      }
      final List<NoteImage> images = await _imagesForDeletion(txn, ids);
      await _deleteRows(txn, ids);
      return (names, images);
    });
    for (final String name in files.$1) {
      await _cleanupCopy(dir, name);
    }
    await NotesImagesFileIo.cleanupImages(files.$2);
  }

  /// 用户明确清空时以执行当下的回收站为范围；不按搜索条件缩小，也不自动定时清理。
  static Future<void> emptyTrash() => _run(() async {
    final Database db = await NotesDatabase.instance();
    final String dir = await _notesDir();
    final (List<String>, List<NoteImage>) files = await db.transaction((
      txn,
    ) async {
      final List<Map<String, Object?>> rows = await txn.query(
        'notes',
        columns: <String>['id', 'file_name'],
        where: 'deleted_at IS NOT NULL',
      );
      final List<int> ids = rows.map((row) => row['id'] as int).toList();
      final List<String> names = rows
          .map((row) => row['file_name'] as String)
          .toList();
      for (final String name in names) {
        _filePath(dir, name);
      }
      final List<NoteImage> images = await _imagesForDeletion(txn, ids);
      await _deleteRows(txn, ids);
      return (names, images);
    });
    for (final String name in files.$1) {
      await _cleanupCopy(dir, name);
    }
    await NotesImagesFileIo.cleanupImages(files.$2);
  });

  // 删除事务内冻结附件列表并先校验安全身份；只从目标 note_id 读取，不扫描/共享图片。
  static Future<List<NoteImage>> _imagesForDeletion(
    DatabaseExecutor db,
    List<int> ids,
  ) async {
    final List<NoteImage> images = <NoteImage>[];
    for (final List<int> chunk in _chunks(ids)) {
      images.addAll(
        (await db.query(
          'note_images',
          where: 'note_id IN (${_placeholders(chunk.length)})',
          whereArgs: chunk,
        )).map(_imageFromRow),
      );
    }
    if (images.any((image) => !isValidNoteImage(image))) {
      // 删除前也要校验元数据；发现越界条目时宁可不删，避免误清理。
      throw const _NotesRepositoryException('图片元数据异常，为避免越界清理已中止删除。');
    }
    return images;
  }

  // 旧关联表可能没有级联外键，所以始终显式删除关联；空回收站是合法无修改。
  static Future<void> _deleteRows(DatabaseExecutor db, List<int> ids) async {
    // 永久删除同时清理该身份的历史与恢复载体；回收站普通移动不走这里。
    for (final int id in ids) {
      await db.rawDelete(
        'DELETE FROM note_templates WHERE id IN (SELECT template_id FROM note_recovery WHERE note_key = ?)',
        <Object?>[id],
      );
    }
    // 分块删除关联以遵守SQLite参数限制，历史载体已在前面单独处理。
    for (final List<int> chunk in _chunks(ids)) {
      final String placeholders = _placeholders(chunk.length);
      await db.delete(
        'note_tags',
        where: 'note_id IN ($placeholders)',
        whereArgs: chunk,
      );
      await db.delete(
        'note_images',
        where: 'note_id IN ($placeholders)',
        whereArgs: chunk,
      );
      await db.delete(
        'notes',
        where: 'id IN ($placeholders)',
        whereArgs: chunk,
      );
    }
  }
  // #endregion

  // #region 单层文件夹与标签档案
  /// 创建或重命名单层文件夹，同名拒绝；修改名称不改变其笔记身份。
  static Future<void> saveFolder({int? id, required String name}) {
    final String normalized = _name(name, '文件夹');
    return _run(() async {
      final Database db = await NotesDatabase.instance();
      await db.transaction((txn) async {
        if (id != null) await _requireFolder(txn, id);
        final List<Map<String, Object?>> duplicates = await txn.query(
          'note_folders',
          columns: <String>['id'],
          where: id == null ? 'name = ?' : 'name = ? AND id <> ?',
          whereArgs: <Object?>[normalized, ?id],
          limit: 1,
        );
        if (duplicates.isNotEmpty) {
          // 文件夹同层不允许重名；改名时排除自身，避免无意义的自冲突。
          throw const _NotesRepositoryException('已有同名文件夹，请换一个名称。');
        }
        if (id == null) {
          await txn.insert('note_folders', <String, Object?>{
            'name': normalized,
            'created_at': DateTime.now().millisecondsSinceEpoch,
          });
        } else {
          await txn.update(
            'note_folders',
            <String, Object?>{'name': normalized},
            where: 'id = ?',
            whereArgs: <Object?>[id],
          );
        }
      });
    });
  }

  /// 删除文件夹时所有笔记（含回收站）迁回未分类；正文、标签和回收站时间不变。
  static Future<void> deleteFolder(int id) => _run(() async {
    final Database db = await NotesDatabase.instance();
    await db.transaction((txn) async {
      await _requireFolder(txn, id);
      await txn.update(
        'notes',
        <String, Object?>{'folder_id': null},
        where: 'folder_id = ?',
        whereArgs: <Object?>[id],
      );
      await txn.delete(
        'note_folders',
        where: 'id = ?',
        whereArgs: <Object?>[id],
      );
    });
  });

  /// 重命名保留标签 ID；重名默认拒绝，只有用户明确确认 mergeExisting 才合并关联。
  static Future<void> renameTag(
    int id,
    String name, {
    bool mergeExisting = false,
  }) {
    final String normalized = _name(name, '标签');
    return _run(() async {
      final Database db = await NotesDatabase.instance();
      await db.transaction((txn) async {
        await _requireTag(txn, id);
        final int? targetId = await _tagIdByName(txn, normalized);
        if (targetId == id) return;
        if (targetId != null) {
          // 目标标签名已存在：合并会影响其它笔记的标签关联，必须由用户明确确认。
          if (!mergeExisting) {
            throw const _NotesRepositoryException('已有同名标签，请明确确认合并后再提交。');
          }
          // 新关联先写入，重叠的同笔记标签由唯一键去重，再清除来源；失败整体回滚。
          await txn.rawInsert(
            '''
            INSERT OR IGNORE INTO note_tags (note_id, tag_id)
            SELECT note_id, ? FROM note_tags WHERE tag_id = ?
          ''',
            <Object?>[targetId, id],
          );
          await txn.delete(
            'note_tags',
            where: 'tag_id = ?',
            whereArgs: <Object?>[id],
          );
          await txn.delete('tags', where: 'id = ?', whereArgs: <Object?>[id]);
        } else {
          await txn.update(
            'tags',
            <String, Object?>{'name': normalized},
            where: 'id = ?',
            whereArgs: <Object?>[id],
          );
        }
      });
    });
  }

  /// 删除标签只解除全部活跃及回收站笔记的关联，不删除或改写正文。
  static Future<void> deleteTag(int id) => _run(() async {
    final Database db = await NotesDatabase.instance();
    await db.transaction((txn) async {
      await _requireTag(txn, id);
      await txn.delete(
        'note_tags',
        where: 'tag_id = ?',
        whereArgs: <Object?>[id],
      );
      await txn.delete('tags', where: 'id = ?', whereArgs: <Object?>[id]);
    });
  });
  // #endregion

  // #region 事务内校验与标签关联
  // 入队之前冻结整个选区并去重，不能让 UI 的可变集合改变待提交目标。
  static List<int> _selectedIds(Iterable<int> ids) {
    final List<int> fixed = List<int>.unmodifiable(ids.toSet());
    if (fixed.isEmpty) throw const _NotesRepositoryException('请先勾选笔记。');
    for (final int id in fixed) {
      _positiveId(id, '笔记');
    }
    return fixed;
  }

  // 批量读取同样分块；缺失或状态变化导致整批拒绝，不静默处理剩余的一部分。
  static Future<List<Map<String, Object?>>> _requireNotes(
    DatabaseExecutor db,
    List<int> ids, {
    required bool deleted,
  }) async {
    final Map<int, Map<String, Object?>> found = <int, Map<String, Object?>>{};
    for (final List<int> chunk in _chunks(ids)) {
      final List<Map<String, Object?>> rows = await db.query(
        'notes',
        where: 'id IN (${_placeholders(chunk.length)})',
        whereArgs: chunk,
      );
      for (final Map<String, Object?> row in rows) {
        found[row['id'] as int] = row;
      }
    }
    if (found.length != ids.length) {
      // 批量操作前先核对全部 ID 都存在：少一个就整批不提交，避免部分成功。
      throw const _NotesRepositoryException('有笔记已不存在，本批未提交，请刷新后重新勾选。');
    }
    final List<Map<String, Object?>> rows = ids
        .map((id) => found[id]!)
        .toList();
    if (rows.any((row) => (row['deleted_at'] != null) != deleted)) {
      // 回收站状态决定允许的写入类型；期间有笔记被移入/移出就整批拒绝，防止状态错配。
      throw const _NotesRepositoryException('有笔记的回收站状态已变化，本批未提交，请刷新。');
    }
    return rows;
  }

  // 可空文件夹仅表达未分类；所有非空身份都需在当前事务重新确认存在。
  static Future<void> _requireFolder(DatabaseExecutor db, int? id) async {
    if (id == null) return;
    _positiveId(id, '文件夹');
    final List<Map<String, Object?>> rows = await db.query(
      'note_folders',
      columns: <String>['id'],
      where: 'id = ?',
      whereArgs: <Object?>[id],
      limit: 1,
    );
    if (rows.isEmpty) throw const _NotesRepositoryException('文件夹已不存在，请刷新后选择。');
  }

  // 标签档案校验与改名/删除同事务，不相信页面可能已经过期的计数。
  static Future<void> _requireTag(DatabaseExecutor db, int id) async {
    _positiveId(id, '标签');
    final List<Map<String, Object?>> rows = await db.query(
      'tags',
      columns: <String>['id'],
      where: 'id = ?',
      whereArgs: <Object?>[id],
      limit: 1,
    );
    if (rows.isEmpty) throw const _NotesRepositoryException('标签已不存在，请刷新后重试。');
  }

  // 只改变外围空白；多字标签和大小写仍是用户输入的完整名字。
  static String _name(String value, String label) {
    final String normalized = value.trim();
    if (normalized.isEmpty) throw _NotesRepositoryException('请输入$label名称。');
    return normalized;
  }

  // 主键不接受零/负值作为特殊状态，避免无效请求误报操作成功。
  static void _positiveId(int id, String label) {
    if (id <= 0) throw _NotesRepositoryException('$label身份无效，请刷新后重试。');
  }

  // 参数绑定只拼接固定占位符，不拼接用户名称或正文进入 SQL。
  static String _placeholders(int count) =>
      List<String>.filled(count, '?').join(',');

  // 每块控制在较低 SQLite 参数上限以内；移除标签额外一参数也仍有余量。
  static Iterable<List<int>> _chunks(List<int> ids) sync* {
    for (int start = 0; start < ids.length; start += _chunkSize) {
      final int end = start + _chunkSize < ids.length
          ? start + _chunkSize
          : ids.length;
      yield ids.sublist(start, end);
    }
  }

  // 保存标签时只重设该篇关联，不自动删除其他笔记使用的档案或未引用标签。
  static Future<void> _setNoteTags(
    DatabaseExecutor db,
    int noteId,
    Set<String> tags,
  ) async {
    await db.delete(
      'note_tags',
      where: 'note_id = ?',
      whereArgs: <Object?>[noteId],
    );
    for (final String name in tags) {
      final int tagId = await _ensureTag(db, name);
      await db.insert('note_tags', <String, Object?>{
        'note_id': noteId,
        'tag_id': tagId,
      }, conflictAlgorithm: ConflictAlgorithm.ignore);
    }
  }

  // ignore 的返回值不能当作平台无关主键，始终按唯一名称查回。
  static Future<int> _ensureTag(DatabaseExecutor db, String name) async {
    await db.insert('tags', <String, Object?>{
      'name': name,
    }, conflictAlgorithm: ConflictAlgorithm.ignore);
    final int? id = await _tagIdByName(db, name);
    if (id == null) throw const _NotesRepositoryException('标签登记失败，未提交笔记。');
    return id;
  }

  // 缺失标签是正常值，移除未知标签不会创建无引用的新标签。
  static Future<int?> _tagIdByName(DatabaseExecutor db, String name) async {
    final List<Map<String, Object?>> rows = await db.query(
      'tags',
      columns: <String>['id'],
      where: 'name = ?',
      whereArgs: <Object?>[name],
      limit: 1,
    );
    return rows.isEmpty ? null : rows.single['id'] as int;
  }
  // #endregion
}

// 私有中文异常不附带 SQL 或平台路径，页面可直接展示可修正的原因。
class _NotesRepositoryException implements Exception {
  const _NotesRepositoryException(this.message);
  final String message;

  @override
  String toString() => message;
}
