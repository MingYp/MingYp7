// ─────────────────────────────────────────────────────────────
// 文件：lib/features/timer/timer_work_repository.dart
// 职责：排班周期、每日请假/调休/覆盖与上下班工时会话的持久化（timer.db v11 三张独立表）。
// 对外入口：TimerWorkRepository。
// 取舍：排班与工时只属于时间模块，不改倒计时/闹钟/历史；打卡与结算在事务中重读未下班会话，
//       避免连点或并发造成两次下班结算或重复上班；只保存毫秒时间戳与整数分钟。
// ─────────────────────────────────────────────────────────────

import 'dart:convert';

import 'package:sqflite/sqflite.dart';

import 'timer_database.dart';
import 'timer_work_domain.dart';

/// 排班与工时的数据读写入口。
abstract final class TimerWorkRepository {
  // #region 排班周期
  /// 读取唯一排班周期；从未设置或 JSON 非法时返回 null。
  static Future<ShiftPattern?> loadPattern() async {
    final Database db = await TimerDatabase.instance();
    final List<Map<String, Object?>> rows = await db.query(
      'shift_patterns',
      where: 'id = 1',
      limit: 1,
    );
    // 无记录说明用户还没设置排班，不自动创建默认排班。
    if (rows.isEmpty) return null;
    try {
      final Object? decoded = jsonDecode(rows.single['cycle_json'] as String);
      // 周期必须是数组的数组，结构不对按无排班处理。
      if (decoded is! List) return null;
      final List<List<String>> cycle = <List<String>>[];
      // 逐天还原标签列表，跳过非字符串项。
      for (final Object? day in decoded) {
        if (day is! List) continue;
        cycle.add(<String>[
          for (final Object? label in day)
            if (label is String) label,
        ]);
      }
      return ShiftPattern(
        name: (rows.single['name'] as String?) ?? '我的排班',
        startDate: rows.single['start_date'] as String,
        cycle: cycle,
      ).normalized();
    } catch (_) {
      // JSON 损坏或周期结构不合法时按未设置处理，不影响其他时间功能。
      return null;
    }
  }

  /// 保存排班周期：先规范化校验，再覆盖唯一行；不清理已有的每日覆盖记录。
  static Future<void> savePattern(ShiftPattern pattern) async {
    final ShiftPattern clean = pattern.normalized();
    final Database db = await TimerDatabase.instance();
    await db.insert(
      'shift_patterns',
      <String, Object?>{
        'id': 1,
        'name': clean.name,
        'start_date': clean.startDate,
        'cycle_json': jsonEncode(clean.cycle),
        'updated_at': DateTime.now().millisecondsSinceEpoch,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }
  // #endregion

  // #region 每日覆盖
  /// 读取全部日期覆盖，键为 yyyy-MM-dd。
  static Future<Map<String, ShiftOverride>> loadOverrides() async {
    final Database db = await TimerDatabase.instance();
    final List<Map<String, Object?>> rows = await db.query('shift_overrides');
    final Map<String, ShiftOverride> result = <String, ShiftOverride>{};
    // 逐行还原覆盖类型；未知类型跳过，避免坏数据让日历打不开。
    for (final Map<String, Object?> row in rows) {
      ShiftOverrideKind? kind;
      // 只接受三种已定义覆盖类型。
      for (final ShiftOverrideKind item in ShiftOverrideKind.values) {
        if (item.name == row['kind']) kind = item;
      }
      // 未知类型行忽略，不猜测为休息。
      if (kind == null) continue;
      result[row['date'] as String] = ShiftOverride(
        date: row['date'] as String,
        kind: kind,
        note: (row['note'] as String?) ?? '',
      );
    }
    return result;
  }

  /// 设置某天的覆盖（请假/调休/休息），同一天再次设置会替换原类型与备注。
  static Future<void> setOverride({
    required String date,
    required ShiftOverrideKind kind,
    String note = '',
  }) async {
    // 日期必须是真实 yyyy-MM-dd，避免无效键污染日历。
    if (parseWorkDateKey(date) == null) {
      throw const FormatException('覆盖日期格式应为 yyyy-MM-dd');
    }
    final String cleanNote = note.trim();
    // 备注限制 100 字，超出明确拒绝而不是静默截断。
    if (cleanNote.length > 100) throw const FormatException('备注不能超过 100 个字符');
    final Database db = await TimerDatabase.instance();
    await db.insert(
      'shift_overrides',
      <String, Object?>{
        'date': date,
        'kind': kind.name,
        'note': cleanNote,
        'updated_at': DateTime.now().millisecondsSinceEpoch,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  /// 删除某天的手工覆盖（恢复按排班周期显示）；不存在时也视为完成。
  static Future<void> deleteOverride(String date) async {
    final Database db = await TimerDatabase.instance();
    await db.delete('shift_overrides', where: 'date = ?', whereArgs: <Object?>[date]);
  }
  // #endregion

  // #region 上下班打卡
  /// 读取全部工时会话（按上班时间倒序，最近在前）；未下班会话也包含。
  static Future<List<WorkSession>> listSessions() async {
    final Database db = await TimerDatabase.instance();
    final List<Map<String, Object?>> rows = await db.query(
      'work_sessions',
      orderBy: 'start_ms DESC, id DESC',
    );
    return rows
        .map(
          (Map<String, Object?> row) => WorkSession(
            id: row['id'] as int,
            startMs: row['start_ms'] as int,
            endMs: row['end_ms'] as int?,
            breakMinutes: (row['break_minutes'] as int?) ?? 0,
            note: (row['note'] as String?) ?? '',
            createdAt: (row['created_at'] as int?) ?? 0,
          ),
        )
        .toList(growable: false);
  }

  /// 读取当前未下班的会话；没有时返回 null。
  static Future<WorkSession?> openSession() async {
    final Database db = await TimerDatabase.instance();
    final List<Map<String, Object?>> rows = await db.query(
      'work_sessions',
      where: 'end_ms IS NULL',
      orderBy: 'start_ms DESC',
      limit: 1,
    );
    // 没有未结算记录说明当前未上班。
    if (rows.isEmpty) return null;
    return _sessionFromRow(rows.single);
  }

  /// 上班打卡：已有未下班会话时拒绝重复打卡，返回新会话。
  static Future<WorkSession> clockIn() async {
    final Database db = await TimerDatabase.instance();
    return db.transaction((Transaction txn) async {
      final List<Map<String, Object?>> openRows = await txn.query(
        'work_sessions',
        columns: <String>['id'],
        where: 'end_ms IS NULL',
        limit: 1,
      );
      // 还存在上一条未下班记录时必须先下班打卡，避免同一天多段重叠。
      if (openRows.isNotEmpty) {
        throw StateError('上一次上班还未打下班卡，请先打下班卡');
      }
      final int now = DateTime.now().millisecondsSinceEpoch;
      final int id = await txn.insert('work_sessions', <String, Object?>{
        'start_ms': now,
        'end_ms': null,
        'break_minutes': 0,
        'note': '',
        'created_at': now,
      });
      return WorkSession(id: id, startMs: now, createdAt: now);
    });
  }

  /// 下班打卡：结算当前未下班会话，按毛时长自动扣除午休并写入数据库。
  static Future<WorkSession> clockOut({String note = ''}) async {
    final Database db = await TimerDatabase.instance();
    return db.transaction((Transaction txn) async {
      final List<Map<String, Object?>> rows = await txn.query(
        'work_sessions',
        where: 'end_ms IS NULL',
        orderBy: 'start_ms DESC',
        limit: 1,
      );
      // 没有未下班会话时提示，不自动补一条上班记录。
      if (rows.isEmpty) throw StateError('当前没有已上班的打卡记录');
      final WorkSession session = _sessionFromRow(rows.single);
      final int now = DateTime.now().millisecondsSinceEpoch;
      final int gross = (now - session.startMs) ~/ 60000;
      final int breakMinutes = autoBreakMinutes(gross < 0 ? 0 : gross);
      final String cleanNote = note.trim();
      // 备注最长 200 字，超出明确拒绝而不是截断。
      if (cleanNote.length > 200) throw const FormatException('备注不能超过 200 个字符');
      await txn.update(
        'work_sessions',
        <String, Object?>{
          'end_ms': now,
          'break_minutes': breakMinutes,
          if (cleanNote.isNotEmpty) 'note': cleanNote,
        },
        where: 'id = ?',
        whereArgs: <Object?>[session.id],
      );
      return WorkSession(
        id: session.id,
        startMs: session.startMs,
        endMs: now,
        breakMinutes: breakMinutes,
        note: cleanNote.isEmpty ? session.note : cleanNote,
        createdAt: session.createdAt,
      );
    });
  }

  /// 更新一条已结算会话的备注；不修改上下班时间或午休扣除。
  static Future<void> updateNote(int id, String note) async {
    final String clean = note.trim();
    // 备注长度与下班打卡保持同样上限。
    if (clean.length > 200) throw const FormatException('备注不能超过 200 个字符');
    final Database db = await TimerDatabase.instance();
    await db.update(
      'work_sessions',
      <String, Object?>{'note': clean},
      where: 'id = ?',
      whereArgs: <Object?>[id],
    );
  }

  /// 删除一条工时会话；删除未下班会话等同放弃本次打卡且不可恢复。
  static Future<void> deleteSession(int id) async {
    final Database db = await TimerDatabase.instance();
    await db.delete('work_sessions', where: 'id = ?', whereArgs: <Object?>[id]);
  }

  /// 从数据库行还原工时会话；字段缺失时用安全默认值。
  static WorkSession _sessionFromRow(Map<String, Object?> row) => WorkSession(
    id: row['id'] as int,
    startMs: row['start_ms'] as int,
    endMs: row['end_ms'] as int?,
    breakMinutes: (row['break_minutes'] as int?) ?? 0,
    note: (row['note'] as String?) ?? '',
    createdAt: (row['created_at'] as int?) ?? 0,
  );
  // #endregion
}
