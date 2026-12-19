// ─────────────────────────────────────────────────────────────
// 文件：lib/features/table/table_database.dart
// 职责：表格私有 table.db 的单连接打开、建表与保留数据的增量迁移。
// 对外入口：TableDatabase.instance()；业务读写统一经 TableRepository。
// 取舍：一张表一行，单元格矩阵以 JSON 文本存在同一行里——本工具的表结构由用户随手改，
//       拆成 cells 表会让增删行列变成大量行操作，收益不抵复杂度。
//       独立数据库符合「功能各管各的」，不与其他工具共享连接。
// ─────────────────────────────────────────────────────────────

import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

// #region 连接生命周期
/// 表格模块独立数据库。
class TableDatabase {
  // 只允许静态入口，避免业务层创建多个连接持有者。
  TableDatabase._();

  // 缓存已打开连接与首次打开的 Future，并行请求不会重复初始化。
  static Database? _cache;
  static Future<Database>? _opening;

  /// 首次打开时建表，之后复用同一连接；失败允许下次重试。
  static Future<Database> instance() async {
    final Database? cached = _cache;
    if (cached != null && cached.isOpen) return cached;
    final Future<Database> opening = _opening ??= _open();
    try {
      final Database database = await opening;
      _cache = database;
      if (identical(_opening, opening)) _opening = null;
      return database;
    } catch (_) {
      if (identical(_opening, opening)) _opening = null;
      rethrow;
    }
  }

  // 第四版独立保存恢复草稿，不把自动暂存冒充正式正文提交。
  static Future<Database> _open() async {
    final String directory = await getDatabasesPath();
    return openDatabase(
      p.join(directory, 'table.db'),
      version: 5,
      onCreate: (Database database, int version) async {
        // 新安装直接建立完整结构，日期独立保存才能在下次打开后保持周次换算。
        await database.execute('''
          CREATE TABLE sheets (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            name TEXT NOT NULL,
            kind TEXT NOT NULL,
            row_count INTEGER NOT NULL,
            col_count INTEGER NOT NULL,
            cells TEXT NOT NULL,
            start_week INTEGER NOT NULL DEFAULT 1,
            week_count INTEGER NOT NULL DEFAULT 20,
            current_week INTEGER NOT NULL DEFAULT 1,
            term_start_ms INTEGER NOT NULL DEFAULT 0,
            updated_at INTEGER NOT NULL
          )
        ''');
        await _createViewSettings(database);
        await _createDrafts(database);
        await _createPrefs(database);
      },
      onUpgrade: (Database database, int oldVersion, int newVersion) async {
        // 旧版本从未保存过开学日期，保留为未设置，沿用页面已有的默认显示逻辑。
        if (oldVersion < 2) {
          await database.execute(
            'ALTER TABLE sheets ADD COLUMN term_start_ms INTEGER NOT NULL DEFAULT 0',
          );
        }
        // 视图设置不进入 cells，旧表内容和课程日期不变。
        if (oldVersion < 3) await _createViewSettings(database);
        // 草稿只追加新表，原表格、课程、名称和更新时间全部保留。
        if (oldVersion < 4) await _createDrafts(database);
        // v5 只追加课程表上课提醒偏好表，不改任何表格/课程/草稿/视图设置。
        if (oldVersion < 5) await _createPrefs(database);
      },
    );
  }

  /// v5 表格偏好键值表：只保存短文本设置（上课提醒开关与时间），不复用单元格数据。
  static Future<void> _createPrefs(Database database) async {
    await database.execute('''
      CREATE TABLE IF NOT EXISTS table_prefs (
        key TEXT PRIMARY KEY,
        value TEXT NOT NULL
      )
    ''');
  }

  /// 冻结与列宽属于浏览偏好，独立即时保存，不冒充表格正文已保存。
  static Future<void> _createViewSettings(Database db) async {
    await db.execute(
      'CREATE TABLE table_view_settings (sheet_id INTEGER PRIMARY KEY, value TEXT NOT NULL)',
    );
  }

  /// 每表只保留最新独立草稿及原存档基线，恢复前可以识别来源是否已变化。
  static Future<void> _createDrafts(Database db) async {
    await db.execute('''
      CREATE TABLE table_drafts (
        sheet_id INTEGER PRIMARY KEY,
        content TEXT NOT NULL,
        base_content TEXT NOT NULL,
        base_updated_at INTEGER NOT NULL,
        captured_at INTEGER NOT NULL
      )
    ''');
  }
}
// #endregion
