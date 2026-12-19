// ─────────────────────────────────────────────────────────────
// 文件：lib/features/timer/timer_prefs.dart
// 职责：时间模块键值偏好的读写（就寝提醒设置、教学周开学日期等）。
// 对外入口：TimerPrefsRepository。
// 取舍：复用 timer.db 的 v10 新表 timer_prefs，只保存短文本，不存计时或闹钟业务记录。
// ─────────────────────────────────────────────────────────────

import 'package:sqflite/sqflite.dart';

import 'timer_database.dart';

/// 时间模块键值偏好的读写入口。
abstract final class TimerPrefsRepository {
  /// 读取指定键的偏好文本；没有记录时返回 null。
  static Future<String?> read(String key) async {
    final Database db = await TimerDatabase.instance();
    final List<Map<String, Object?>> rows = await db.query(
      'timer_prefs',
      where: 'key = ?',
      whereArgs: <Object?>[key],
      limit: 1,
    );
    // 没有该键属于首次使用，不用抛异常打断页面初始化。
    if (rows.isEmpty) return null;
    return rows.single['value'] as String?;
  }

  /// 写入键值偏好；同一个键只保留最新值。
  static Future<void> write(String key, String value) async {
    final Database db = await TimerDatabase.instance();
    await db.insert(
      'timer_prefs',
      <String, Object?>{'key': key, 'value': value},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  /// 删除指定键的偏好；不存在时同样视为完成。
  static Future<void> remove(String key) async {
    final Database db = await TimerDatabase.instance();
    await db.delete('timer_prefs', where: 'key = ?', whereArgs: <Object?>[key]);
  }
}
