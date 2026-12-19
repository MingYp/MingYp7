// ─────────────────────────────────────────────────────────────
// 文件：lib/features/notes/notes_reminder_repository.dart
// 职责：笔记提醒的持久化读写，只操作 notes.db v6 的 note_reminders 表。
// 对外入口：NotesReminderRepository。
// 取舍：只存触发时刻与类型，不保存正文副本；按笔记主键查询，删除笔记时由外键级联删除记录。
// ─────────────────────────────────────────────────────────────

import 'package:sqflite/sqflite.dart';

import 'notes_database.dart';
import 'notes_reminders_domain.dart';

/// 笔记提醒的数据读写入口。
abstract final class NotesReminderRepository {
  /// 读取某篇笔记的全部提醒，按触发时刻升序。
  static Future<List<NoteReminder>> listForNote(int noteId) async {
    final Database db = await NotesDatabase.instance();
    final List<Map<String, Object?>> rows = await db.query(
      'note_reminders',
      where: 'note_id = ?',
      whereArgs: <Object?>[noteId],
      orderBy: 'due_ms ASC, id ASC',
    );
    return rows
        .map(
          (Map<String, Object?> row) => NoteReminder(
            id: row['id'] as int,
            noteId: row['note_id'] as int,
            kind: row['kind'] == 'review'
                ? NoteReminderKind.review
                : NoteReminderKind.note,
            dueAt: DateTime.fromMillisecondsSinceEpoch(row['due_ms'] as int),
            createdAt: row['created_at'] as int,
          ),
        )
        .toList(growable: false);
  }

  /// 新增一条提醒并返回主键；类型与触发时刻由调用方保证有效。
  static Future<int> add({
    required int noteId,
    required NoteReminderKind kind,
    required DateTime dueAt,
  }) async {
    final Database db = await NotesDatabase.instance();
    return db.insert('note_reminders', <String, Object?>{
      'note_id': noteId,
      'kind': kind.name,
      'due_ms': dueAt.millisecondsSinceEpoch,
      'created_at': DateTime.now().millisecondsSinceEpoch,
    });
  }

  /// 按主键删除单条提醒；不存在时同样视为完成。
  static Future<void> delete(int id) async {
    final Database db = await NotesDatabase.instance();
    await db.delete('note_reminders', where: 'id = ?', whereArgs: <Object?>[id]);
  }

  /// 删除某篇笔记的全部提醒记录；用于清空该笔记提醒列表。
  static Future<void> deleteForNote(int noteId) async {
    final Database db = await NotesDatabase.instance();
    await db.delete(
      'note_reminders',
      where: 'note_id = ?',
      whereArgs: <Object?>[noteId],
    );
  }
}
