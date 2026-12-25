// ─────────────────────────────────────────────────────────────
// 职责：应用壳设置的私有 SQLite 读写，以及各工具菜单显示隐藏配置的独立行读写。
// 对外入口：ToolboxRepository.read / save / readMenuVisibility / saveMenuHidden。
// 取舍：借用已有 sqflite 依赖做事务持久化，避免手工覆盖 JSON 文件留下半写状态。
// ─────────────────────────────────────────────────────────────

import 'dart:convert';

import 'package:path/path.dart' as path;
import 'package:sqflite/sqflite.dart';

import '../platform/cold_entry_probe.dart';
import 'toolbox_domain.dart';

/// 壳层连接独立于功能模块，仅主应用壳创建，不初始化计时或朗读引擎。
class ToolboxRepository {
  ToolboxRepository._();

  // 打开失败允许重试，不让失败的 Future 永久卡住设置入口。
  static Future<Database>? _database;

  /// 取得共享连接：已打开就直接复用，否则开始一次打开并缓存 Future。
  ///
  /// 打开失败时把缓存的 Future 清掉，让下一次访问能重新尝试，
  /// 而不是永远记住一次失败。
  static Future<Database> _open() =>
      _database ??= _create().catchError((Object error) {
        _database = null;
        throw error;
      });

  /// 真正打开数据库并执行建表/迁移。
  static Future<Database> _create() async {
    final String folder = await getDatabasesPath();
    return openDatabase(
      path.join(folder, 'toolbox.db'),
      version: 1,
      onCreate: (Database db, int version) async {
        // 只有一个完整快照，读者不会看到主题和顺序分开提交的中间状态。
        await db.execute(
          'CREATE TABLE preferences (id INTEGER PRIMARY KEY, payload TEXT NOT NULL)',
        );
      },
    );
  }

  /// 未创建设置时使用默认值；损坏数据抛错，由界面明确提示且禁止覆盖。
  static Future<ToolboxPreferences> read() async {
    final Database db = await ColdEntryProbe.measure(
      'home.toolbox.open',
      _open,
    );
    final List<Map<String, Object?>> rows = await ColdEntryProbe.measure(
      'home.toolbox.read',
      () => db.query('preferences', where: 'id = ?', whereArgs: <Object?>[1]),
    );
    if (rows.isEmpty) return ToolboxPreferences();
    final Object? decoded = jsonDecode(rows.single['payload'] as String);
    if (decoded is! Map<String, dynamic>) {
      // 存储里的设置必须是对象；损坏时明确报错让上层回落默认值，不猜字段。
      throw const FormatException('工具箱设置不是有效对象');
    }
    return ToolboxPreferences.fromJson(decoded.cast<String, Object?>());
  }

  /// 一条原子替换即可提交完整快照，避免每次导航额外往返 BEGIN 与 COMMIT。
  static Future<void> save(ToolboxPreferences preferences) async {
    final Database db = await _open();
    await db.insert('preferences', <String, Object?>{
      'id': 1,
      'payload': jsonEncode(preferences.toJson()),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  // 菜单隐藏配置独占 id=2 行，与壳设置快照 id=1 完全分开，既不升级 toolbox.db v1，
  // 也不会被 ToolboxController 的串行快照覆盖。
  static const int _menuVisibilityRowId = 2;

  /// 读取所有工具作用域的隐藏菜单键；无记录返回空表，结构异常的单个作用域跳过。
  static Future<Map<String, List<String>>> readMenuVisibility() async {
    final Database db = await _open();
    final List<Map<String, Object?>> rows = await db.query(
      'preferences',
      columns: <String>['payload'],
      where: 'id = ?',
      whereArgs: <Object?>[_menuVisibilityRowId],
      limit: 1,
    );
    // 首次使用尚未写入该行，直接返回空映射表示全部菜单显示。
    if (rows.isEmpty) return <String, List<String>>{};
    final Object? decoded = jsonDecode(rows.single['payload'] as String);
    if (decoded is! Map) return <String, List<String>>{};
    final Map<String, List<String>> result = <String, List<String>>{};
    // 只接受「字符串作用域 -> 字符串键列表」的合法条目，损坏条目不影响其他作用域。
    for (final MapEntry<Object?, Object?> entry in decoded.entries) {
      if (entry.key is! String || entry.value is! List) continue;
      result[entry.key! as String] = <String>[
        for (final Object? item in entry.value! as List)
          if (item is String) item,
      ];
    }
    return result;
  }

  /// 在单个事务内合并写入某个工具的隐藏键；空列表时删除该键以恢复全部显示。
  static Future<void> saveMenuHidden(String scope, List<String> hidden) async {
    final Database db = await _open();
    // 事务内读改写避免两个不同工具同时保存时互相覆盖对方的键。
    await db.transaction((Transaction txn) async {
      final List<Map<String, Object?>> rows = await txn.query(
        'preferences',
        columns: <String>['payload'],
        where: 'id = ?',
        whereArgs: <Object?>[_menuVisibilityRowId],
        limit: 1,
      );
      final Map<String, List<String>> next = <String, List<String>>{};
      if (rows.isNotEmpty) {
        try {
          final Object? decoded = jsonDecode(rows.single['payload'] as String);
          if (decoded is Map) {
            for (final MapEntry<Object?, Object?> entry in decoded.entries) {
              if (entry.key is! String || entry.value is! List) continue;
              next[entry.key! as String] = <String>[
                for (final Object? item in entry.value! as List)
                  if (item is String) item,
              ];
            }
          }
        } on FormatException {
          // 旧内容损坏时仅重建本次可修复的新映射，事务仍会原子提交。
        }
      }
      if (hidden.isEmpty) {
        next.remove(scope);
      } else {
        next[scope] = List<String>.unmodifiable(<String>{...hidden});
      }
      await txn.insert('preferences', <String, Object?>{
        'id': _menuVisibilityRowId,
        'payload': jsonEncode(next),
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    });
  }
}
