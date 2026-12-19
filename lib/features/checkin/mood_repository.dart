// ─────────────────────────────────────────────────────────────
// 文件：lib/features/checkin/mood_repository.dart
// 职责：每日心情的持久化读写，只操作 checkin.db 的 daily_moods 表。
// 对外入口：MoodRepository。
// 取舍：日期作为主键，同一天重复保存以覆盖方式更新；读取按月份前缀查询，不一次读全库。
// ─────────────────────────────────────────────────────────────

import 'package:sqflite/sqflite.dart';

import 'checkin_database.dart';
import 'mood_domain.dart';

/// 每日心情的数据读写入口。
abstract final class MoodRepository {
  /// 读取某年某月的全部心情，按日期升序返回。
  static Future<List<DailyMood>> listMonth(int year, int month) async {
    final Database db = await CheckinDatabase.instance();
    final String prefix =
        '${year.toString().padLeft(4, '0')}-${month.toString().padLeft(2, '0')}-';
    final List<Map<String, Object?>> rows = await db.query(
      'daily_moods',
      where: 'date LIKE ?',
      whereArgs: <Object?>['$prefix%'],
      orderBy: 'date ASC',
    );
    return rows
        .map(
          (Map<String, Object?> row) => DailyMood(
            date: row['date'] as String,
            mood: row['mood'] as int,
            note: row['note'] as String,
            updatedAt: row['updated_at'] as int,
          ),
        )
        .toList(growable: false);
  }

  /// 保存某天的心情：日期必须是 yyyy-MM-dd，分值为 1～5，备注最多 200 字。
  static Future<void> save({
    required String date,
    required int mood,
    required String note,
  }) async {
    // 分值越界说明调用方传错，直接拒绝而不是写入无法展示的档位。
    if (mood < 1 || mood > 5) throw ArgumentError('心情分值必须在 1 至 5 之间');
    final String clean = note.trim();
    // 一句话备注限制长度，避免把长篇日记写进心情表；超出时由页面提示用户缩短。
    if (clean.length > 200) throw ArgumentError('一句话最多 200 个字符');
    final Database db = await CheckinDatabase.instance();
    await db.insert(
      'daily_moods',
      <String, Object?>{
        'date': date,
        'mood': mood,
        'note': clean,
        'updated_at': DateTime.now().millisecondsSinceEpoch,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  /// 删除某天的心情记录；当天没有记录时删除 0 行同样视为完成。
  static Future<void> delete(String date) async {
    final Database db = await CheckinDatabase.instance();
    await db.delete('daily_moods', where: 'date = ?', whereArgs: <Object?>[date]);
  }
}
