// ─────────────────────────────────────────────────────────────
// 职责：电子书私有正文停留历史的进程内待提交交接、幂等事务提交、读取与显式清理。
// 对外入口：EbookReadingRepository；不保存阅读锚点、不修改手动已读状态。
// 取舍：独立统计身份使用旧 books 自增身份派生，源书删除后不级联清历史；
//       收据与日累计同事务，清理代号拒绝清理前的迟到提交，不补进程死亡间隙。
// ─────────────────────────────────────────────────────────────

import 'package:sqflite/sqflite.dart';

import 'ebook_database.dart';
import 'ebook_reading_domain.dart';
import 'ebook_repository.dart';

// #region 独立统计队列与事务
/// 仅接收已经结算的停留片段；时钟和页面生命周期不属于持久化层。
class EbookReadingRepository {
  EbookReadingRepository._();
  static Future<void> _tail = Future<void>.value();
  // 已测片段归模块而不是页面所有；正常销毁阅读器不会丢失失败待提交片段。
  // 只在当前进程保留，不假装能恢复系统杀进程前未落盘的内容。
  static final Map<String, EbookReadingSegment> _pending =
      <String, EbookReadingSegment>{};

  /// 同步接手已结算片段，保留原 key/清理代号；这里只转交所有权，不读取时钟或写库。
  static void retain(Iterable<EbookReadingSegment> segments) {
    for (final EbookReadingSegment segment in segments) {
      _pending.putIfAbsent(segment.key, () => segment);
    }
  }

  /// 后续阅读器、统计刷新或显式收尾都可重试模块待提交队列，不重复累计。
  static Future<bool> flushPending() => _enqueue(_flushPending);

  /// 真正把待提交队列写进数据库；队列为空时直接返回成功。
  ///
  /// 失败时保留队列内容，等下一次 flushPending 再试，
  /// 绝不重复累计已经成功的部分。
  static Future<bool> _flushPending() async {
    if (_pending.isEmpty) return true;
    final List<EbookReadingSegment> batch =
        List<EbookReadingSegment>.unmodifiable(_pending.values);
    // 保存抛错时原片段留在模块队列；事务成功或清理代号明确作废才释放。
    await _appendPersisted(batch);
    for (final EbookReadingSegment segment in batch) {
      _pending.remove(segment.key);
    }
    return true;
  }

  static Future<T> _enqueue<T>(Future<T> Function() action) {
    final Future<T> result = _tail.then((_) => action());
    _tail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  /// 显式重试全部已测片段；失败仍交给调用者报告，不仅等待一个已吞错的队尾。
  static Future<void> flush() async {
    await flushPending();
  }

  /// 新可见区间读取清理代号；失败不计时，避免提交到未知统计代号。
  static Future<int> generation() => _enqueue(() async {
    final Database db = await EbookDatabase.instance();
    final List<Map<String, Object?>> rows = await db.query(
      'reading_meta',
      columns: <String>['generation'],
      where: 'id = 1',
    );
    return rows.single['generation'] as int;
  });

  /// 转交模块后提交；同一片段重试命中收据，清理前片段被明确作废而非复活历史。
  static Future<bool> append(List<EbookReadingSegment> segments) {
    retain(segments);
    return flushPending();
  }

  static Future<bool> _appendPersisted(
    List<EbookReadingSegment> segments,
  ) async {
    if (segments.isEmpty) return true;
    final Database db = await EbookDatabase.instance();
    return db.transaction((Transaction tx) async {
      final List<Map<String, Object?>> meta = await tx.query(
        'reading_meta',
        columns: <String>['generation'],
        where: 'id = 1',
      );
      final int current = meta.single['generation'] as int;
      for (final EbookReadingSegment segment in segments) {
        // 失败待重试的旧片段可能与清理后的新片段同批；仅跳过旧代号，不能吞新数据。
        if (segment.generation != current || segment.milliseconds <= 0) {
          continue;
        }
        final List<Map<String, Object?>> receipt = await tx.query(
          'reading_receipts',
          columns: <String>['segment_key'],
          where: 'segment_key = ?',
          whereArgs: <Object?>[segment.key],
          limit: 1,
        );
        if (receipt.isNotEmpty) continue;
        // books 的 AUTOINCREMENT 身份不会因删除重用；独立文本身份不依赖源行存活。
        final String bookKey = 'book:${segment.bookId}';
        final List<Map<String, Object?>> source = await tx.query(
          'books',
          columns: <String>['title'],
          where: 'id = ?',
          whereArgs: <Object?>[segment.bookId],
          limit: 1,
        );
        final String title = source.isEmpty
            ? segment.title
            : source.single['title'] as String;
        await tx.insert('reading_books', <String, Object?>{
          'book_key': bookKey,
          'source_book_id': segment.bookId,
          'title_snapshot': title,
        }, conflictAlgorithm: ConflictAlgorithm.ignore);
        if (source.isNotEmpty) {
          await tx.update(
            'reading_books',
            <String, Object?>{'title_snapshot': title},
            where: 'book_key = ?',
            whereArgs: <Object?>[bookKey],
          );
        }
        final List<Map<String, Object?>> existing = await tx.query(
          'reading_daily',
          columns: <String>['duration_ms'],
          where: 'book_key = ? AND local_day = ?',
          whereArgs: <Object?>[bookKey, segment.day],
          limit: 1,
        );
        final Object? stored = existing.isEmpty
            ? 0
      : existing.single['duration_ms'];
    if (stored is! int || stored < 0) {
      // 历史时长必须是非负整数；损坏值拒绝合并，不覆盖原值。
      throw StateError('正文停留历史时长不是有效非负整数；未改写原值');
        }
        // 在 Dart BigInt 中验证后写回整数，不能让 SQL 自行溢出并升为 REAL。
        final int total = addReadingMilliseconds(stored, segment.milliseconds);
        if (existing.isEmpty) {
          await tx.insert('reading_daily', <String, Object?>{
            'book_key': bookKey,
            'local_day': segment.day,
            'duration_ms': total,
          });
        } else {
          await tx.update(
            'reading_daily',
            <String, Object?>{'duration_ms': total},
            where: 'book_key = ? AND local_day = ?',
            whereArgs: <Object?>[bookKey, segment.day],
          );
        }
        await tx.insert('reading_receipts', <String, Object?>{
          'segment_key': segment.key,
          'generation': current,
        });
      }
      return true;
    });
  }

  /// 同时返回当前书籍和已删除历史；无片段的书明确展示“未记录”，不假造零时长。
  static Future<List<EbookReadingBook>> listBooks() => _enqueue(() async {
    // 统计入口也是正常离页后失败片段的可控重试点；失败明确显示，不假装数据已齐全。
    await _flushPending();
    // 先让书架已提交的删除/改名完成，再以单一事务读取历史与当前书名。
    await EbookRepository.flushProgress();
    final Database db = await EbookDatabase.instance();
    return db.transaction((Transaction tx) async {
      // 查询一：有统计记录的书（含已删除的），用 LEFT JOIN 拿当前书名；
      // 当前书名优先，已删的书退回快照里的标题。
      final List<Map<String, Object?>> history = await tx.rawQuery('''
        SELECT r.book_key, r.title_snapshot, b.id AS active_id, b.title AS active_title
        FROM reading_books r LEFT JOIN books b ON b.id = r.source_book_id
        ORDER BY r.source_book_id DESC
      ''');
      // 查询二：书架上有、但还没有任何统计记录的书——显式列出并标「未记录」。
      final List<Map<String, Object?>> current = await tx.rawQuery('''
        SELECT b.id, b.title FROM books b
        LEFT JOIN reading_books r ON r.source_book_id = b.id
        WHERE r.book_key IS NULL ORDER BY b.id DESC
      ''');
      // 查询三：所有书的逐日时长，按日期倒序。
      final List<Map<String, Object?>> daily = await tx.query(
        'reading_daily',
        orderBy: 'local_day DESC',
      );
      final Map<String, List<EbookReadingDaily>> days =
          <String, List<EbookReadingDaily>>{};
      // 按 book_key 分组；某本书没有记录时不建空列表，后面查不到就回落空。
      for (final Map<String, Object?> row in daily) {
        days
            .putIfAbsent(row['book_key'] as String, () => <EbookReadingDaily>[])
            .add(
              EbookReadingDaily(
                day: row['local_day'] as String,
                milliseconds: row['duration_ms'] as int,
              ),
            );
      }
      // 先放有统计记录的书，再补上还没记录的书；
      // 两段分别保持 SQL 里的顺序（按 id 倒序），前端看到的顺序才稳定。
      final List<EbookReadingBook> result = <EbookReadingBook>[
        for (final Map<String, Object?> row in history)
          EbookReadingBook(
            key: row['book_key'] as String,
            title: (row['active_title'] ?? row['title_snapshot']) as String,
            removed: row['active_id'] == null,
            days: days[row['book_key']] ?? <EbookReadingDaily>[],
          ),
        for (final Map<String, Object?> row in current)
          EbookReadingBook(
            key: 'book:${row['id']}',
            title: row['title'] as String,
            removed: false,
            days: const <EbookReadingDaily>[],
          ),
      ];
      // 汇总的表示范围也在读取 Future 内校验，错误可由统计页承接而不是在 build 时崩出。
      sumReadingMilliseconds(aggregateReadingDays(result));
      return result;
    });
  });

  /// 仅由明确确认后的界面调用；事务清全部统计，不影响书籍/进度/批注或朗读。
  static Future<void> clearAll() => _enqueue(() async {
    final Database db = await EbookDatabase.instance();
    final int generation = await db.transaction((Transaction tx) async {
      await tx.rawUpdate(
        'UPDATE reading_meta SET generation = generation + 1 WHERE id = 1',
      );
      await tx.delete('reading_daily');
      await tx.delete('reading_receipts');
      await tx.delete('reading_books');
      final List<Map<String, Object?>> meta = await tx.query(
        'reading_meta',
        columns: <String>['generation'],
        where: 'id = 1',
      );
      return meta.single['generation'] as int;
    });
    // 仅在清理事务成功后作废旧待提交；事务失败不能静默丢掉仍有效的片段。
    _pending.removeWhere(
      (String key, EbookReadingSegment segment) =>
          segment.generation != generation,
    );
  });
}
// #endregion
