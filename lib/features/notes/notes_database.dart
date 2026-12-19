// ─────────────────────────────────────────────────────────────
// 职责：笔记私有 notes.db 的单连接打开、v4 建表及不重写正文的增量迁移。
// 对外入口：NotesDatabase.instance()；业务全部由 NotesRepository 串行读写。
// 取舍：正文仍在应用私有 notes 目录，迁移仅增量增加分类/回收站与独立附件所有权，
//       不重写正文、原笔记 ID、时间或标签。单层文件夹是档案而非磁盘目录；
//       删除时迁移归属，不产生文件移动。首次打开 Future 也缓存，避免并发初始化。
// ─────────────────────────────────────────────────────────────

import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

import '../../platform/cold_entry_probe.dart';

// #region 连接生命周期
/// 模块独立数据库入口，不与其他五个功能共享表或连接。
class NotesDatabase {
  // 不允许业务创建另一套连接状态，保证同模块迁移和事务有一致边界。
  NotesDatabase._();
  static Database? _cache;
  static Future<Database>? _opening;

  /// 首次完成迁移后复用连接；打开失败不缓存失败 Future，允许页面重试。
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

  // sqflite 已将建表/迁移包进事务；回调中不另外嵌套事务或清理历史正文。
  static Future<Database> _open() async {
    final String dir = await ColdEntryProbe.measure(
      'notes.path',
      getDatabasesPath,
    );
    ColdEntryProbe.mark('notes.open.dispatch');
    return openDatabase(
      p.join(dir, 'notes.db'),
      version: 7,
      onConfigure: (Database db) async {
        // 所有归属关系交给外键约束，模板删除也同步释放其独立图片快照。
        await ColdEntryProbe.measure(
          'notes.configure',
          () => db.execute('PRAGMA foreign_keys = ON'),
        );
      },
      onCreate: (Database db, int version) async {
        // 新库一次创建完整结构，和逐版升级最终保持一致。
        await _createFolders(db);
        await db.execute('''
          CREATE TABLE notes (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            file_name TEXT NOT NULL UNIQUE,
            title_hint TEXT NOT NULL DEFAULT '',
            pinned INTEGER NOT NULL DEFAULT 0,
            created_at INTEGER NOT NULL,
            updated_at INTEGER NOT NULL,
            deleted_at INTEGER,
            folder_id INTEGER REFERENCES note_folders(id) ON DELETE SET NULL
          )
        ''');
        await db.execute('''
          CREATE TABLE tags (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            name TEXT NOT NULL UNIQUE
          )
        ''');
        // 新库带关联约束；旧库的关联表原样保留，仓库仍显式校验与清理关联。
        await db.execute('''
          CREATE TABLE note_tags (
            note_id INTEGER NOT NULL REFERENCES notes(id) ON DELETE CASCADE,
            tag_id INTEGER NOT NULL REFERENCES tags(id) ON DELETE CASCADE,
            UNIQUE(note_id, tag_id)
          )
        ''');
        await _createIndexes(db);
        await _createImages(db);
        await _createTemplates(db);
        await _createRecovery(db);
        await _createReminders(db);
        await _createAttachments(db);
      },
      onUpgrade: (Database db, int oldVersion, int newVersion) async {
        // v2 只扩充归属和回收站字段，不搬动已有正文文件。
        if (oldVersion < 2) {
          await _createFolders(db);
          // null 的新增列让旧笔记仍是活跃、未分类，不按现有标签擅自分文件夹。
          await db.execute('ALTER TABLE notes ADD COLUMN deleted_at INTEGER');
          await db.execute('''
            ALTER TABLE notes ADD COLUMN folder_id
            INTEGER REFERENCES note_folders(id) ON DELETE SET NULL
          ''');
          await _createIndexes(db);
        }
        // v3 只增加附件所有权表；旧正文、ID、标签及回收站状态完全保留。
        if (oldVersion < 3) await _createImages(db);
        // v4 模板完全独立于笔记身份，删除原笔记不会破坏模板。
        if (oldVersion < 4) await _createTemplates(db);
        // 恢复条目复用独立含图快照，隐藏于模板列表之外，不重写旧笔记。
        if (oldVersion < 5) await _createRecovery(db);
        // v6 只追加笔记提醒表，不改正文文件、回收站、模板或历史。
        if (oldVersion < 6) await _createReminders(db);
        // v7 只追加笔记附件表（PDF/压缩包等非图片文件），不改正文、图片与回收站。
        if (oldVersion < 7) await _createAttachments(db);
      },
    );
  }
  // #endregion

  // #region 新建与迁移共用结构
  /// 历史与草稿只登记快照身份；正文和图片继续使用已分块的独立模板载体。
  static Future<void> _createRecovery(DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE note_recovery (
        template_id INTEGER PRIMARY KEY REFERENCES note_templates(id) ON DELETE CASCADE,
        note_key INTEGER NOT NULL, kind TEXT NOT NULL, folder_id INTEGER,
        raw_tags TEXT NOT NULL DEFAULT '', captured_at INTEGER NOT NULL
      )
    ''');
    await db.execute(
      'CREATE INDEX note_recovery_lookup ON note_recovery(note_key, kind, captured_at DESC)',
    );
  }

  /// v6 笔记提醒表：每条提醒一行，关联笔记主键（笔记删除时级联删除记录）。
  ///
  /// 只保存触发时刻与类型，不复制笔记正文；通知内容在调度时即时取标题生成。
  static Future<void> _createReminders(DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS note_reminders (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        note_id INTEGER NOT NULL REFERENCES notes(id) ON DELETE CASCADE,
        kind TEXT NOT NULL,
        due_ms INTEGER NOT NULL,
        created_at INTEGER NOT NULL
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_note_reminders_note ON note_reminders(note_id, due_ms)',
    );
  }

  // 模板及所引用图片同一事务提交；图片字节独立保存，不借用原笔记所有权。
  static Future<void> _createTemplates(DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE note_templates (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        name TEXT NOT NULL,
        content_bytes INTEGER NOT NULL,
        tags_bytes INTEGER NOT NULL,
        updated_at INTEGER NOT NULL
      )
    ''');
    await db.execute('''
      CREATE TABLE note_template_images (
        template_id INTEGER NOT NULL REFERENCES note_templates(id) ON DELETE CASCADE,
        reference TEXT NOT NULL,
        original_name TEXT NOT NULL,
        byte_length INTEGER NOT NULL,
        PRIMARY KEY(template_id, reference)
      )
    ''');
    // 正文和原图均以小块存储，避免 Android CursorWindow 对单行大字段的限制。
    await db.execute('''
      CREATE TABLE note_template_chunks (
        template_id INTEGER NOT NULL REFERENCES note_templates(id) ON DELETE CASCADE,
        part TEXT NOT NULL,
        chunk_index INTEGER NOT NULL,
        bytes BLOB NOT NULL,
        PRIMARY KEY(template_id, part, chunk_index)
      )
    ''');
  }

  // 单层文件夹只保存名称和创建时间，避免加入用户未选择的父子层级。
  static Future<void> _createFolders(DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE note_folders (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        name TEXT NOT NULL UNIQUE,
        created_at INTEGER NOT NULL
      )
    ''');
  }

  // 附件全局身份唯一且只能归属一篇；不共享副本，防止永久删除时误删其他笔记。
  static Future<void> _createImages(DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE note_images (
        image_key TEXT PRIMARY KEY NOT NULL,
        note_id INTEGER NOT NULL REFERENCES notes(id) ON DELETE CASCADE,
        extension TEXT NOT NULL,
        original_name TEXT NOT NULL,
        byte_length INTEGER NOT NULL
      )
    ''');
    await db.execute('''
      CREATE INDEX idx_note_images_note ON note_images(note_id, image_key)
    ''');
  }

  /// 笔记附件表：PDF、压缩包等非图片文件的归属登记；删笔记时级联清理索引。
  static Future<void> _createAttachments(DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS note_attachments (
        attachment_key TEXT PRIMARY KEY NOT NULL,
        note_id INTEGER NOT NULL REFERENCES notes(id) ON DELETE CASCADE,
        extension TEXT NOT NULL,
        original_name TEXT NOT NULL,
        byte_length INTEGER NOT NULL
      )
    ''');
    await db.execute('''
      CREATE INDEX IF NOT EXISTS idx_note_attachments_note
      ON note_attachments(note_id, attachment_key)
    ''');
  }

  // 状态/归属与反向标签引用都建索引，大批量管理无需逐篇查询关联。
  static Future<void> _createIndexes(DatabaseExecutor db) async {
    await db.execute('''
      CREATE INDEX IF NOT EXISTS idx_notes_deleted_updated
      ON notes(deleted_at, pinned DESC, updated_at DESC, id DESC)
    ''');
    await db.execute('''
      CREATE INDEX IF NOT EXISTS idx_notes_folder ON notes(folder_id)
    ''');
    await db.execute('''
      CREATE INDEX IF NOT EXISTS idx_note_tags_tag ON note_tags(tag_id, note_id)
    ''');
  }
  // #endregion
}
