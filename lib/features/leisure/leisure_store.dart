// ─────────────────────────────────────────────────────────────
// 文件：lib/features/leisure/leisure_store.dart
// 职责：读写 leisure.db 的 leisure_prefs 键值偏好——保存每款 HTML 游戏绑定的自定义联机端口。
// 对外入口：LeisureStore。
// 取舍：只存轻量键值；HTML 游戏索引与文件由 leisure_html_store.dart 专门管理。
//       旧版 5 款单机小游戏的成绩键已无人读写，留在表里无害，不做主动清理。
// ─────────────────────────────────────────────────────────────

import 'package:sqflite/sqflite.dart';

import 'leisure_database.dart';

/// 休闲模块键值偏好读写。
abstract final class LeisureStore {
  /// 读取一个整数偏好（如 HTML 游戏联机端口）；未设置或值损坏时返回 [fallback]。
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

  /// 每款 HTML 游戏绑定的自定义局域网建房端口键名（存 leisure_prefs，不改库表结构）。
  static String htmlLanPortKey(int gameId) => 'html_lan_port_$gameId';

  /// 读取该 HTML 游戏绑定的联机端口；未设置或已失效（越界）时返回 0，表示跟随全局默认端口。
  static Future<int> readHtmlLanPort(int gameId) async {
    final int value = await readInt(htmlLanPortKey(gameId), fallback: 0);
    if (value < 1024 || value > 65535) return 0;
    return value;
  }

  /// 保存该 HTML 游戏绑定的联机端口；传 0 表示清除绑定恢复默认端口，合法范围为 1024～65535。
  static Future<void> writeHtmlLanPort(int gameId, int port) async {
    if (port != 0 && (port < 1024 || port > 65535)) {
      throw FormatException('端口需在 1024～65535 之间，填 0 或留空恢复默认');
    }
    await writeInt(htmlLanPortKey(gameId), port);
  }
}
