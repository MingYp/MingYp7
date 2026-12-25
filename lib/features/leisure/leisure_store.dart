// ─────────────────────────────────────────────────────────────
// 文件：lib/features/leisure/leisure_store.dart
// 职责：读写 leisure.db 的 leisure_prefs 键值偏好——保存 5 款内置小游戏的最高纪录。
// 对外入口：LeisureStore。
// 取舍：只存轻量键值；HTML 游戏索引与文件由 leisure_html_store.dart 专门管理。
// ─────────────────────────────────────────────────────────────

import 'package:sqflite/sqflite.dart';

import 'leisure_database.dart';

/// 休闲模块内置游戏最好成绩读写。
abstract final class LeisureStore {
  /// 读取一个整数偏好（如内置游戏最高分、最少步数）；未设置或值损坏时返回 [fallback]。
  static Future<int> readInt(String key, {int fallback = 0}) async {
    final Database database = await LeisureDatabase.instance();
    final List<Map<String, Object?>> rows = await database.query(
      'leisure_prefs',
      columns: <String>['value'],
      where: 'key = ?',
      whereArgs: <Object?>[key],
      limit: 1,
    );
    // 键不存在属于首次游玩的正常状态，直接返回默认值。
    if (rows.isEmpty) return fallback;
    return int.tryParse(rows.first['value']! as String) ?? fallback;
  }

  /// 写入整数偏好；同名键覆盖旧值，不触碰其它键。
  static Future<void> writeInt(String key, int value) async {
    final Database database = await LeisureDatabase.instance();
    await database.insert('leisure_prefs', <String, Object?>{
      'key': key,
      'value': value.toString(),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }
}
