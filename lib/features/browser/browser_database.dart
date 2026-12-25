// ─────────────────────────────────────────────────────────────
// 职责：浏览器私有SQLite连接与无损迁移；v3离线正文，v4最近关闭页，v6本地 HTML 收藏。
// 对外入口：BrowserDatabase.instance；业务事务与数据校验交给 repository。
// 取舍：沿用 browser.db 和原 bookmarks/history，不重建、不重编号、不改旧时间；
//       仅加可空 folder_id、文件夹/设置表与排序索引，不预置任何收藏或文件夹。
//       schema 回调复用 sqflite 自带事务，不能再嵌套开事务。
// ─────────────────────────────────────────────────────────────

import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

// #region 连接与增量 schema
/// 只持有本模块连接，不共享其它功能的数据或平台状态。
class BrowserDatabase {
  /// 私有构造：本类只有静态成员，不允许被实例化。
  BrowserDatabase._();

  // 已打开的连接与正在打开的 Future 分开缓存，防止并发调用重复打开或迁移。
  static Database? _cache;
  static Future<Database>? _opening;

  /// 取得共享连接；打开失败不缓存失败 Future，用户重试可再次打开数据库。
  static Future<Database> instance() async {
    final Database? cached = _cache;
    if (cached != null && cached.isOpen) return cached;
    final Future<Database>? opening = _opening;
    if (opening != null) return opening;

    _cache = null;
    final Future<Database> pending = _open();
    _opening = pending;
    try {
      final Database database = await pending;
      _cache = database;
      return database;
    } finally {
      // 成功或失败都释放打开过程；已关闭的缓存同样会在下次访问时重新打开。
      _opening = null;
    }
  }

  /// 私有库按版本增量追加，不重建原收藏、访问历史、阅读数据或Cookie。
  static Future<Database> _open() async {
    // 连接建立与迁移统一捕获，避免异步打开失败绕过仓库错误边界。
    try {
      final String dir = await getDatabasesPath();
      return await openDatabase(
        p.join(dir, 'browser.db'),
        version: 6,
        onConfigure: (Database db) async {
          // 在 schema 事务之外启用外键，阻止孤立文件夹引用；不清理任何旧行。
          await db.execute('PRAGMA foreign_keys = ON');
        },
        onCreate: (Database db, int version) async {
          await _createFolders(db);
          // 与升级后的原表同构；URL 唯一约束只防重复，不允许 replace 改旧身份。
          await db.execute('''
            CREATE TABLE bookmarks (
              id INTEGER PRIMARY KEY AUTOINCREMENT,
              url TEXT NOT NULL UNIQUE,
              title TEXT NOT NULL DEFAULT '',
              created_at INTEGER NOT NULL,
              folder_id INTEGER REFERENCES bookmark_folders(id) ON DELETE SET NULL
            )
          ''');
          // 历史故意没有网址唯一约束，重复访问及所有旧历史均应保留。
          await db.execute('''
            CREATE TABLE history (
              id INTEGER PRIMARY KEY AUTOINCREMENT,
              url TEXT NOT NULL,
              title TEXT NOT NULL DEFAULT '',
              visited_at INTEGER NOT NULL
            )
          ''');
          await _createSettingsAndIndexes(db);
          // 离线纯文本与 WebView 的 Cookie 分开，备份时无需导出登录状态。
          await _createReaderSchema(db);
          await _createClosedTabs(db);
          await _createDownloadHistory(db);
          // 新安装也创建本地 HTML 索引表，与后续升级后的结构保持一致。
          await _createLocalHtmlDocuments(db);
        },
        onUpgrade: (Database db, int oldVersion, int newVersion) async {
          // v1 收藏保留身份，只增量补齐文件夹与设置。
          if (oldVersion < 2) {
            await _createFolders(db);
            // NULL 默认值符合启用外键后的 ADD COLUMN 规则；旧收藏无需回填或重建。
            // 保留旧 URL、标题、ID 和 created_at，旧行 folder_id 自然是默认收藏。
            await db.execute('''
              ALTER TABLE bookmarks
              ADD COLUMN folder_id INTEGER
              REFERENCES bookmark_folders(id) ON DELETE SET NULL
            ''');
            await _createSettingsAndIndexes(db);
          }
          // v3 仅新增阅读数据表，不重建收藏、脚本或历史。
          if (oldVersion < 3) {
            await _createReaderSchema(db);
          }
          // 最近关闭只记录URL和标题，不导入WebView现场，也不改写原历史身份。
          if (oldVersion < 4) await _createClosedTabs(db);
          // 下载清单只存显式请求的元数据，不保存Cookie、临时路径或可执行内容。
          if (oldVersion < 5) await _createDownloadHistory(db);
          // 本地 HTML 只追加元数据表，原收藏、历史、阅读数据和脚本不受影响。
          if (oldVersion < 6) await _createLocalHtmlDocuments(db);
        },
      );
    } // 保留原始打开原因供模块处理，不把失败数据库伪装成空库。
    catch (error) {
      throw _BrowserDatabaseOpenException(error);
    }
  }

  /// 每次明确开始下载记一个身份，失败/重试保留各次状态，不把旧成功覆盖为失败。
  static Future<void> _createDownloadHistory(Database db) async {
    await db.execute('''CREATE TABLE download_history (
      id INTEGER PRIMARY KEY AUTOINCREMENT, url TEXT NOT NULL, name TEXT NOT NULL,
      received INTEGER NOT NULL DEFAULT 0, total INTEGER NOT NULL DEFAULT -1,
      status TEXT NOT NULL, started_at INTEGER NOT NULL, updated_at INTEGER NOT NULL
    )''');
    await db.execute(
      'CREATE INDEX idx_download_started ON download_history(started_at DESC, id DESC)',
    );
  }

  /// 新建本地 HTML 收藏的元数据表；文件内容放在应用私有目录，避免大文件撑破单行游标。
  static Future<void> _createLocalHtmlDocuments(DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE local_html_documents (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        name TEXT NOT NULL,
        stored_name TEXT NOT NULL UNIQUE,
        imported_at INTEGER NOT NULL,
        byte_size INTEGER NOT NULL
      )
    ''');
    await db.execute(
      'CREATE INDEX local_html_imported_order '
      'ON local_html_documents(imported_at DESC, id DESC)',
    );
  }

  /// 原网址独立成行，恢复时重新导航，不保存网页表单、POST体或登录现场。
  static Future<void> _createClosedTabs(DatabaseExecutor db) => db.execute('''
    CREATE TABLE recently_closed_tabs (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      url TEXT NOT NULL, title TEXT NOT NULL, closed_at INTEGER NOT NULL
    )
  ''');

  /// 分块存正文，列表只读摘要，避免长文章触及 Android 单行游标大小限制。
  static Future<void> _createReaderSchema(DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS reader_documents (
        url TEXT PRIMARY KEY, title TEXT NOT NULL, saved_at INTEGER NOT NULL,
        byte_length INTEGER NOT NULL, chunk_count INTEGER NOT NULL
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS reader_chunks (
        url TEXT NOT NULL REFERENCES reader_documents(url) ON DELETE CASCADE,
        chunk_index INTEGER NOT NULL, bytes BLOB NOT NULL,
        PRIMARY KEY(url, chunk_index)
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS reader_positions (
        url TEXT PRIMARY KEY, paragraph_index INTEGER NOT NULL
      )
    ''');
  }

  // 新建与升级共用定义，改名只作用于 name，created_at 不会在业务更新中重写。
  static Future<void> _createFolders(DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE bookmark_folders (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        name TEXT NOT NULL UNIQUE,
        created_at INTEGER NOT NULL
      )
    ''');
  }

  // 设置缺省值由纯解析/仓库读取决定：无设置即 Bing、epoch=0，不产生预置网址。
  // 普通 B-tree 覆盖文件夹过滤和时间/ID 稳定降序；文字搜索不额外引入 FTS schema。
  static Future<void> _createSettingsAndIndexes(DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE settings (
        key TEXT PRIMARY KEY,
        value TEXT NOT NULL
      )
    ''');
    await db.execute('''
      CREATE INDEX bookmarks_created_order
      ON bookmarks(created_at DESC, id DESC)
    ''');
    await db.execute('''
      CREATE INDEX bookmarks_folder_order
      ON bookmarks(folder_id, created_at DESC, id DESC)
    ''');
    await db.execute('''
      CREATE INDEX history_visited_order
      ON history(visited_at DESC, id DESC)
    ''');
  }
}
// #endregion

// #region 中文连接错误
// 私有错误保留原因供调试，但给 UI 的文本不泄露 SQL/系统路径，也不丢失重试提示。
class _BrowserDatabaseOpenException implements Exception {
  /// 构造：保留底层原因用于调试，对外只暴露下面那句中文。
  const _BrowserDatabaseOpenException(this.cause);

  /// 底层原始异常，只供日志/调试查看，不进入界面文案。
  final Object cause;

  /// 给界面看的固定中文文案：不泄露 SQL 与系统路径，同时保留「可重试」的暗示。
  @override
  String toString() => '浏览器数据库打开失败，请稍后重试';
}
// #endregion
