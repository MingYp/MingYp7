// ─────────────────────────────────────────────────────────────
// 文件：lib/features/leisure/leisure_database.dart
// 职责：休闲模块独立的 leisure.db 单连接与增量迁移；保存 HTML 小游戏索引（含专属回环端口）
//       与休闲键值偏好（如 HTML 游戏绑定的联机端口）。
// 对外入口：LeisureDatabase.instance()。
// 取舍：HTML 游戏有独立的元数据与文件目录，不再混用上网的 local_html_documents；
//       端口写在游戏表里保证重开 App 后仍用同一 origin，localStorage 存档不丢。
// ─────────────────────────────────────────────────────────────

import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

/// 休闲模块独立数据库；全局只允许通过静态 [instance] 获取连接。
class LeisureDatabase {
  /// 私有构造，防止业务层各自打开第二份连接导致升级竞态。
  LeisureDatabase._();

  /// 已打开连接缓存；若被外部关闭，下次调用会重新打开。
  static Database? _cache;

  /// 首次打开中的 Future，合并并发首次调用，避免重复建库。
  static Future<Database>? _opening;

  /// 获取共享数据库连接；失败时清理进行中记录，允许用户重试。
  static Future<Database> instance() async {
    final Database? cached = _cache;
    // 缓存连接仍有效时直接复用，不必重复走一次 openDatabase。
    if (cached != null && cached.isOpen) return cached;
    final Future<Database> opening = _opening ??= _open();
    try {
      // 并发调用共享同一个打开 Future，成功后写入连接缓存。
      final Database database = await opening;
      _cache = database;
      // 只有当前 Future 仍是最新请求时才清空进行中标记。
      if (identical(_opening, opening)) _opening = null;
      return database;
    } catch (_) {
      // 打开失败不能缓存坏 Future，否则后续重试永远拿到同一异常。
      if (identical(_opening, opening)) _opening = null;
      rethrow;
    }
  }

  /// 打开 leisure.db；当前版本 v2（v1 仅键值表，v2 增量补 HTML 游戏索引表）。
  static Future<Database> _open() async {
    final String directory = await getDatabasesPath();
    return openDatabase(
      p.join(directory, 'leisure.db'),
      version: 2,
      onCreate: (Database database, int version) async {
        // 首次建库直接建两张最新表：HTML 游戏索引 + 通用键值偏好。
        await _createHtmlGameTable(database);
        await database.execute('''
          CREATE TABLE leisure_prefs (
            key TEXT PRIMARY KEY,
            value TEXT NOT NULL
          )
        ''');
      },
      onUpgrade: (Database database, int oldVersion, int newVersion) async {
        // 从 v1 升级时只补建 HTML 游戏表，不动原有键值偏好（含旧版内置游戏成绩键）。
        if (oldVersion < 2) {
          await _createHtmlGameTable(database);
        }
      },
    );
  }

  /// 创建 HTML 游戏索引表及导入时间排序索引；表结构保持增量可重复安全执行。
  static Future<void> _createHtmlGameTable(Database database) async {
    await database.execute('''
      CREATE TABLE IF NOT EXISTS leisure_html_games (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        title TEXT NOT NULL,
        dir_token TEXT NOT NULL UNIQUE,
        entry_name TEXT NOT NULL DEFAULT 'index.html',
        server_port INTEGER NOT NULL,
        imported_at INTEGER NOT NULL,
        byte_size INTEGER NOT NULL DEFAULT 0,
        play_count INTEGER NOT NULL DEFAULT 0,
        last_played_at INTEGER
      )
    ''');
    await database.execute('''
      CREATE INDEX IF NOT EXISTS idx_leisure_html_games_imported
      ON leisure_html_games (imported_at DESC, id DESC)
    ''');
  }
}
