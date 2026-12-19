// 职责：计时历史与分日实际时长的同事务写入和只读报表；入口TimerHistoryRepository。
// 取舍：倒计时/循环复用活动记录身份；秒表只在当前引擎明确暂停时记单调读数，不增加强停恢复承诺。
import 'package:sqflite/sqflite.dart';

import 'timer_database.dart';
import 'timer_history_domain.dart';

/// 由活动仓库在原事务中调用，页面只读历史不自行推算运行时长。
abstract final class TimerHistoryRepository {
  /// 只为本版新启动的会话建历史，升级前已经运行的记录不会被猜测起点。
  static Future<void> start(
    DatabaseExecutor db, {
    required String kind,
    required int sourceId,
    required String title,
    required DateTime now,
  }) async {
    await db.insert('timer_history', {
      'kind': kind,
      'source_id': sourceId,
      'title': title,
      'started_at': now.millisecondsSinceEpoch,
      'active_since': now.millisecondsSinceEpoch,
      'status': 'running',
    });
  }

  /// 一段运行区间逐日累加，同事务保存可避免阶段推进失败却重复记入时长。
  static Future<void> _addDays(
    DatabaseExecutor db,
    int historyId,
    DateTime start,
    int duration,
  ) async {
    final days = splitTimerHistoryDuration(start, duration);
    // 单次区间只在原事务内累加，任何一天失败整次状态切换回滚。
    for (final entry in days.entries) {
      await db.rawInsert(
        '''INSERT INTO timer_history_days(history_id, day, duration_ms)
        VALUES(?, ?, ?) ON CONFLICT(history_id, day)
        DO UPDATE SET duration_ms = duration_ms + excluded.duration_ms''',
        [historyId, entry.key, entry.value],
      );
    }
  }

  /// 暂停、恢复、加时、跳过和结束共用区间收尾；最多计到原阶段截止，不补足跳过时长。
  static Future<void> transition(
    DatabaseExecutor db, {
    required String kind,
    required int sourceId,
    required DateTime now,
    required DateTime oldDeadline,
    required bool paused,
    String? outcome,
    bool skipped = false,
  }) async {
    final rows = await db.query(
      'timer_history',
      where: 'kind = ? AND source_id = ? AND ended_at IS NULL',
      whereArgs: [kind, sourceId],
    );
    // 旧版本活动没有可信起点，不补造历史或根据预设时长倒推。
    if (rows.isEmpty) return;
    final row = rows.single;
    final since = row['active_since'] as int?;
    final stop = now.isBefore(oldDeadline) ? now : oldDeadline;
    int duration = 0;
    // 暂停区间没有active_since，恢复不会把中间等待时间计入。
    if (since != null) {
      duration = (stop.millisecondsSinceEpoch - since).clamp(
        0,
        9223372036854775807,
      );
      await _addDays(
        db,
        row['id'] as int,
        DateTime.fromMillisecondsSinceEpoch(since),
        duration,
      );
    }
    await db.update(
      'timer_history',
      {
        'duration_ms': (row['duration_ms'] as int) + duration,
        'active_since': outcome != null || paused
            ? null
            : now.millisecondsSinceEpoch,
        'ended_at': outcome == null ? null : stop.millisecondsSinceEpoch,
        'status': outcome ?? (paused ? 'paused' : 'running'),
        'skipped': (row['skipped'] as int) + (skipped ? 1 : 0),
      },
      where: 'id = ?',
      whereArgs: [row['id']],
    );
  }

  /// 秒表每次明确暂停保存单调读数增量，重复提交以累计读数去重，不靠设备校时求时长。
  static Future<void> stopwatch({
    required int sourceId,
    required DateTime startedAt,
    required DateTime segmentStart,
    required int totalMs,
    required bool finished,
  }) async {
    final db = await TimerDatabase.instance();
    await db.transaction((txn) async {
      final rows = await txn.query(
        'timer_history',
        where: 'kind = ? AND source_id = ?',
        whereArgs: ['stopwatch', sourceId],
      );
      int id, previous = 0;
      // 第一次明确暂停或复位才落盘，不复活强停前尚未保存的秒表会话。
      if (rows.isEmpty) {
        id = await txn.insert('timer_history', {
          'kind': 'stopwatch',
          'source_id': sourceId,
          'title': '秒表',
          'started_at': startedAt.millisecondsSinceEpoch,
          'active_since': null,
        });
      } else {
        // 同一秒表会话按已存累计值去重，重试不能把旧片段再次计入当天。
        id = rows.single['id'] as int;
        previous = rows.single['duration_ms'] as int;
      }
      final delta = (totalMs - previous).clamp(0, 9223372036854775807);
      await _addDays(txn, id, segmentStart, delta);
      await txn.update(
        'timer_history',
        {
          'duration_ms': previous + delta,
          'status': finished ? 'stopped' : 'paused',
          'ended_at': finished ? DateTime.now().millisecondsSinceEpoch : null,
        },
        where: 'id = ?',
        whereArgs: [id],
      );
    });
  }

  /// 只汇总已落盘区间；活动会话当前尚未收尾的运行片段不在报表中猜测追加。
  static Future<
    ({
      List<Map<String, Object?>> sessions,
      List<Map<String, Object?>> totals,
      List<Map<String, Object?>> days,
      List<String> categories,
    })
  >
  report(
    DateTime from,
    DateTime to, {
    String? category,
    String? kind,
    String? status,
    String query = '',
  }) async {
    final db = await TimerDatabase.instance();

    /// 日期键按同一自然日格式生成，SQL字面范围不受时分秒影响。
    String day(DateTime value) =>
        '${value.year.toString().padLeft(4, '0')}-${value.month.toString().padLeft(2, '0')}-${value.day.toString().padLeft(2, '0')}';
    return db.transaction((txn) async {
      final conditions = <String>['d.day >= ?', 'd.day < ?'];
      final args = <Object?>[day(from), day(to)];
      // 分类null代表全部，空串代表未分类；筛选只改变查看范围不重分类历史。
      if (category != null) {
        conditions.add('h.category_name = ?');
        args.add(category);
      }
      // 明确指定类型才增加SQL条件，未指定时保留全部来源。
      if (kind != null) {
        conditions.add('h.kind = ?');
        args.add(kind);
      }
      // 明确指定状态才过滤，不根据当前引擎状态猜历史结果。
      if (status != null) {
        conditions.add('h.status = ?');
        args.add(status);
      }
      // 标题按字面包含匹配，关键词不作为SQL片段拼接。
      if (query.trim().isNotEmpty) {
        conditions.add('instr(lower(h.title), lower(?)) > 0');
        args.add(query.trim());
      }
      final where = conditions.join(' AND ');
      final totals = await txn.rawQuery(
        '''SELECT h.kind, h.status, SUM(d.duration_ms) AS duration_ms
        FROM timer_history_days d JOIN timer_history h ON h.id = d.history_id
        WHERE $where GROUP BY h.kind, h.status''',
        args,
      );
      final sessions = await txn.rawQuery(
        '''SELECT h.*, SUM(d.duration_ms) AS range_ms FROM timer_history h
        JOIN timer_history_days d ON d.history_id = h.id WHERE $where
        GROUP BY h.id ORDER BY h.started_at DESC''',
        args,
      );
      final days = await txn.rawQuery(
        'SELECT d.day, SUM(d.duration_ms) AS duration_ms FROM timer_history_days d JOIN timer_history h ON h.id = d.history_id WHERE $where GROUP BY d.day ORDER BY d.day',
        args,
      );
      final categories = await txn.rawQuery(
        "SELECT DISTINCT category_name FROM timer_history WHERE category_name <> '' ORDER BY category_name",
      );
      return (
        sessions: sessions,
        totals: totals,
        days: days,
        categories: categories
            .map((row) => row['category_name'] as String)
            .toList(),
      );
    });
  }

  /// 手工分类只改独立元数据，不改实际片段、结束状态或后台计时对象。
  static Future<void> categorize(int historyId, String category) async {
    // 限制名称长度但不截断，不让展示名悄悄变成另一个分类。
    if (category.trim().length > 100)
      throw const FormatException('用途分类最多100个字符');
    final db = await TimerDatabase.instance();
    final count = await db.update(
      'timer_history',
      {'category_name': category.trim()},
      where: 'id = ?',
      whereArgs: [historyId],
    );
    // 分类目标不存在时拒绝假报成功，不创建一条没有时长来源的新历史。
    if (count != 1) throw StateError('历史记录已不存在，请刷新');
  }
}
