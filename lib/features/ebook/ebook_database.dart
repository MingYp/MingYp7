// ─────────────────────────────────────────────────────────────
// 文件：lib/features/ebook/ebook_database.dart
// 职责：电子书模块私有的 SQLite 连接（sqflite）与建表/迁移。
// 对外入口：EbookDatabase.instance()。
// 取舍：用户规则「六功能各管各的」——电子书持有 ebook.db。
//       books 表只存元数据（书名/格式/相对文件名/进度），书文件本体
//       放应用文档目录 ebook/ 下（与笔记同款「库存路径+文件存盘」策略）。
//       v3保留原文锚点/书架/书签设置；v4追加分组、批注与位置代号；
//       v5只追加独立正文停留历史、每日累计和幂等收据，不重排原文或倒推旧时长。
//       v6仅给批注追加删除标记，误删可跨重开恢复，不重写批注身份、备注和原文位置。
//       语音引擎和主阅读器使用独立连接，代号比较防止跨引擎旧进度覆盖新选择。
//       进度保存在本机；清除数据或未备份换机不承诺恢复。
// ─────────────────────────────────────────────────────────────

import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

// #region 数据库
/// 电子书模块数据库的打开与缓存。
class EbookDatabase {
  EbookDatabase._();

  // 缓存打开过程，避免书架、设置和书签并发首次读取重复打开或交错迁移。
  static Future<Database>? _opening;

  /// 同一主引擎复用打开任务；失败清缓存，页面可以明确重试而不永久停在错误状态。
  static Future<Database> instance() =>
      _opening ??= _open().catchError((Object error, StackTrace stack) {
        _opening = null;
        Error.throwWithStackTrace(error, stack);
      });

  /// 打开数据库并执行建表。
  static Future<Database> _open() async {
    final String dir = await getDatabasesPath();
    return openDatabase(
      p.join(dir, 'ebook.db'),
      version: 8,
      // 主阅读器与长期语音引擎独立连接，避免共享sqflite句柄的事务计数器干扰。
      singleInstance: false,
      onConfigure: (Database db) async {
        await db.execute('PRAGMA busy_timeout = 5000');
      },
      onCreate: (Database db, int version) async {
        // 书籍元数据：书文件本体在应用文档目录的 ebook 子目录。
        // anchor_chapter/anchor_offset 是新续读依据；last_chapter/last_offset仍保存章页用于展示。
        // last_page仅兼容更旧的全局页记录，迁移不抹掉原数值或将其猜成字符位置。
        await db.execute('''
          CREATE TABLE IF NOT EXISTS books (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            file_name TEXT NOT NULL UNIQUE,
            title TEXT NOT NULL,
            format TEXT NOT NULL,
            chapter_count INTEGER NOT NULL DEFAULT 0,
            last_chapter INTEGER NOT NULL DEFAULT 0,
            last_offset INTEGER NOT NULL DEFAULT 0,
            last_page INTEGER NOT NULL DEFAULT 0,
            imported_at INTEGER NOT NULL,
            is_pinned INTEGER NOT NULL DEFAULT 0,
            read_state TEXT NOT NULL DEFAULT 'unread',
            last_read_at INTEGER,
            anchor_chapter INTEGER,
            anchor_offset INTEGER,
            content_version INTEGER NOT NULL DEFAULT 3,
            group_id INTEGER,
            progress_epoch INTEGER NOT NULL DEFAULT 0,
            progress_owner TEXT NOT NULL DEFAULT 'reader'
          )
        ''');
        await _createAuxiliaryTables(db);
        await _createReadingSchema(db);
        await _createAnnotationRecovery(db);
        await _createBookReaderSettings(db);
        await _addReaderExtra(db);
      },
      // 仅追加字段/表，旧章页数值原样保留；首次打开由阅读器尽力映射为字符锚点。
      onUpgrade: (Database db, int oldVersion, int newVersion) async {
        // 早期旧库才补阅读页码字段，升级不重建或重写书籍内容。
        if (oldVersion < 2) {
          final List<Map<String, Object?>> columns = await db.rawQuery(
            'PRAGMA table_info(books)',
          );
          // 核对真实列后再追加，兼容历史异常版本号而不重复添加同名列。
          if (!columns.any(
            (Map<String, Object?> column) => column['name'] == 'last_page',
          )) {
            await db.execute(
              'ALTER TABLE books ADD COLUMN last_page INTEGER NOT NULL DEFAULT 0',
            );
          }
        }
        if (oldVersion < 3) {
          // 新锚点初始为NULL，保留旧进度待首次阅读映射，不擅自把旧页号当成字符。
          // 各引擎独立连接，等待锁之前可能同读旧版本，旧增量也按真实列幂等执行。
          await _addBookColumn(db, 'is_pinned', 'INTEGER NOT NULL DEFAULT 0');
          await _addBookColumn(
            db,
            'read_state',
            "TEXT NOT NULL DEFAULT 'unread'",
          );
          await _addBookColumn(db, 'last_read_at', 'INTEGER');
          await _addBookColumn(db, 'anchor_chapter', 'INTEGER');
          await _addBookColumn(db, 'anchor_offset', 'INTEGER');
          await _addBookColumn(
            db,
            'content_version',
            'INTEGER NOT NULL DEFAULT 2',
          );
          // 只在迁移时继承明确已有的阅读痕迹，不推断已读，更不伪造最近阅读时间。
          await db.execute(
            "UPDATE books SET read_state = 'reading' WHERE last_chapter > 0 OR last_offset > 0 OR last_page > 0",
          );
          await _createAuxiliaryTables(db);
        }
        if (oldVersion < 4) {
          // 新字段不修改已有字符锚点或旧进度，分组空值对应未分组。
          await _addBookColumn(db, 'group_id', 'INTEGER');
          await _addBookColumn(
            db,
            'progress_epoch',
            'INTEGER NOT NULL DEFAULT 0',
          );
          await _addBookColumn(
            db,
            'progress_owner',
            "TEXT NOT NULL DEFAULT 'reader'",
          );
          await _createFeatureTables(db);
        }
        if (oldVersion < 5) {
          // 只追加独立正文停留统计，不倒推旧时长，不动书籍、位置或朗读所有权。
          await _createReadingSchema(db);
        }
        // 仅追加可空删除时间；旧高亮和批注仍全部为活跃状态。
        if (oldVersion < 6) await _createAnnotationRecovery(db);
        // v7 只追加每本书的阅读设置表与全局设置两列，不改书、进度、批注或统计。
        if (oldVersion < 7) await _migrateReaderPreferences(db);
        // v8 只给 reader_settings 加一列扩展偏好 JSON，不重建或改写旧设置。
        if (oldVersion < 8) await _addReaderExtra(db);
      },
    );
  }

  /// 书签与设置使用独立表，删除书时仓库事务只清理该书书签，不影响全局样式。
  static Future<void> _createAuxiliaryTables(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS bookmarks (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        book_id INTEGER NOT NULL,
        chapter_index INTEGER NOT NULL,
        char_offset INTEGER NOT NULL,
        label TEXT NOT NULL,
        created_at INTEGER NOT NULL,
        UNIQUE(book_id, chapter_index, char_offset)
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS reader_settings (
        id INTEGER PRIMARY KEY CHECK(id = 1),
        font_size REAL NOT NULL DEFAULT 18,
        line_height REAL NOT NULL DEFAULT 1.6,
        margin REAL NOT NULL DEFAULT 20,
        theme TEXT NOT NULL DEFAULT 'paper',
        dim REAL NOT NULL DEFAULT 0,
        daily_goal_minutes INTEGER NOT NULL DEFAULT 0,
        extra_json TEXT NOT NULL DEFAULT ''
      )
    ''');
    await db.insert('reader_settings', <String, Object?>{
      'id': 1,
      'font_size': 18,
      'line_height': 1.6,
      'margin': 20,
      'theme': 'paper',
      'dim': 0,
      'daily_goal_minutes': 0,
    }, conflictAlgorithm: ConflictAlgorithm.ignore);
    await _createFeatureTables(db);
  }

  /// v7 新建每本书的阅读设置表：一本书一行，JSON 保存完整设置；删书时级联清除覆盖。
  static Future<void> _createBookReaderSettings(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS book_reader_settings (
        book_id INTEGER PRIMARY KEY REFERENCES books(id) ON DELETE CASCADE,
        settings_json TEXT NOT NULL,
        updated_at INTEGER NOT NULL
      )
    ''');
  }

  /// v7 迁移：幂等补 reader_settings 两列并建每本书设置表，旧全局设置保持原值。
  static Future<void> _migrateReaderPreferences(Database db) async {
    final List<Map<String, Object?>> columns = await db.rawQuery(
      'PRAGMA table_info(reader_settings)',
    );
    // 只补缺少的列；旧版本异常的列已存在时不重复 ALTER。
    if (!columns.any((Map<String, Object?> row) => row['name'] == 'dim')) {
      await db.execute(
        'ALTER TABLE reader_settings ADD COLUMN dim REAL NOT NULL DEFAULT 0',
      );
    }
    // 每日目标列同样按真实列补齐，旧用户默认 0（不设目标）。
    if (!columns.any(
      (Map<String, Object?> row) => row['name'] == 'daily_goal_minutes',
    )) {
      await db.execute(
        'ALTER TABLE reader_settings ADD COLUMN daily_goal_minutes INTEGER NOT NULL DEFAULT 0',
      );
    }
    await _createBookReaderSettings(db);
  }

  /// v8 给全局阅读设置加一列扩展偏好 JSON（字体/段距/翻页动画等），老行默认空串。
  static Future<void> _addReaderExtra(Database db) async {
    final List<Map<String, Object?>> columns = await db.rawQuery(
      'PRAGMA table_info(reader_settings)',
    );
    // 只有缺少该列时才补列，避免并行连接重复迁移。
    if (!columns.any((Map<String, Object?> row) => row['name'] == 'extra_json')) {
      await db.execute(
        "ALTER TABLE reader_settings ADD COLUMN extra_json TEXT NOT NULL DEFAULT ''",
      );
    }
  }

  /// 独立连接可能在锁前读取旧版本，按实际列幂等补齐，不重复ALTER或重建旧书表。
  static Future<void> _addBookColumn(
    Database db,
    String name,
    String definition,
  ) async {
    final List<Map<String, Object?>> columns = await db.rawQuery(
      'PRAGMA table_info(books)',
    );
    if (!columns.any((Map<String, Object?> row) => row['name'] == name)) {
      // 名称和类型只由本类固定字面量传入，不接收用户文本作为SQL结构。
      await db.execute('ALTER TABLE books ADD COLUMN $name $definition');
    }
  }

  /// 新表与旧书签分离，批注位置沿用v3 canonical，不因图片插入迁移原文。
  static Future<void> _createFeatureTables(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS book_groups (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        name TEXT NOT NULL UNIQUE,
        created_at INTEGER NOT NULL
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS annotations (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        book_id INTEGER NOT NULL,
        chapter_index INTEGER NOT NULL,
        start_offset INTEGER NOT NULL,
        end_offset INTEGER NOT NULL,
        color TEXT NOT NULL DEFAULT 'yellow',
        note TEXT NOT NULL DEFAULT '',
        quote TEXT NOT NULL,
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_annotations_book ON annotations(book_id, chapter_index, start_offset)',
    );
  }

  /// 双引擎按实际结构幂等补列，避免并发升级重复ALTER或清空原批注。
  static Future<void> _createAnnotationRecovery(Database db) async {
    final columns = await db.rawQuery('PRAGMA table_info(annotations)');
    // 只在旧表缺列时追加，删除时间不占用原created_at/updated_at语义。
    if (!columns.any((row) => row['name'] == 'deleted_at')) {
      await db.execute('ALTER TABLE annotations ADD COLUMN deleted_at INTEGER');
    }
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_annotations_recovery ON annotations(book_id, deleted_at)',
    );
  }

  /// 停留历史与书籍生命周期分离；没有级联删除，源书移除后日累计仍保留。
  static Future<void> _createReadingSchema(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS reading_books (
        book_key TEXT PRIMARY KEY,
        source_book_id INTEGER NOT NULL UNIQUE,
        title_snapshot TEXT NOT NULL
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS reading_daily (
        book_key TEXT NOT NULL,
        local_day TEXT NOT NULL,
        duration_ms INTEGER NOT NULL,
        PRIMARY KEY(book_key, local_day)
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS reading_receipts (
        segment_key TEXT PRIMARY KEY,
        generation INTEGER NOT NULL
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS reading_meta (
        id INTEGER PRIMARY KEY CHECK(id = 1),
        generation INTEGER NOT NULL DEFAULT 0
      )
    ''');
    // 代号只在用户明确清理统计时递增，迁移重复打开不重置它。
    await db.insert('reading_meta', <String, Object?>{
      'id': 1,
      'generation': 0,
    }, conflictAlgorithm: ConflictAlgorithm.ignore);
  }

  /// 只供语音后台引擎停止时关闭自己的连接，不关闭主阅读器或其他引擎的SQLite句柄。
  static Future<void> closeSpeechConnection() async {
    final Future<Database>? opening = _opening;
    _opening = null;
    if (opening != null) {
      final Database db = await opening;
      await db.close();
    }
  }
}
// #endregion
