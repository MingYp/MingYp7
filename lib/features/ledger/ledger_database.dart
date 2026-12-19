// ─────────────────────────────────────────────────────────────
// 文件：lib/features/ledger/ledger_database.dart
// 职责：记账私有ledger.db的单连接与增量迁移；v5追加账目截图元数据和分块原图。
// 对外入口：LedgerDatabase.instance()；数据业务统一经 LedgerRepository。
// 取舍：保留 entries/budgets 的旧表、字段与记录，只给账目增加可空关联；
//       分类初始数据与历史文本都映射到稳定 ID，不自动建立账户。新建与
//       升级复用同一组关联表和索引；sqflite 自带的建表/升级事务负责原子性，
//       回调内不另开嵌套事务，失败不会留下半套迁移结果。v3 仅追加收支模板表，
//       模板分类用普通稳定 ID 列；用户已确认分类仍按旧规则删除，模板保留失效
//       ID 并要求重选，不能通过外键阻断删除、清空关联或级联删除模板。
//       v4 仅追加固定收支规则与待确认表；确认前它们不进入 entries，报表天然不计入。
// ─────────────────────────────────────────────────────────────

import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

import 'ledger_domain.dart';

// #region 连接生命周期
/// 记账模块独立数据库，不与其他功能共享表或连接。
class LedgerDatabase {
  // 只允许使用静态入口，避免业务层意外创建不同的连接持有者。
  LedgerDatabase._();

  // 缓存已打开连接及首次打开的 Future，避免并行快照请求重复初始化数据库。
  static Database? _cache;
  static Future<Database>? _opening;

  /// 首次打开时完成迁移，之后复用同一连接；打开失败允许下次重试。
  static Future<Database> instance() async {
    final Database? cached = _cache;
    if (cached != null && cached.isOpen) {
      return cached;
    }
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

  /// 关联约束在连接时启用，截图只追加独立表，旧账目、金额和时间不重写。
  static Future<Database> _open() async {
    final String directory = await getDatabasesPath();
    return openDatabase(
      p.join(directory, 'ledger.db'),
      version: 12,
      onConfigure: (Database database) async {
        await database.execute('PRAGMA foreign_keys = ON');
      },
      onCreate: (Database database, int version) async {
        await _createRelatedTables(database);
        // 旧文本分类列仍保留：历史回退显示及兼容信息不因采用 ID 而丢失。
        await database.execute('''
          CREATE TABLE entries (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            type INTEGER NOT NULL,
            amount_cents INTEGER NOT NULL,
            category TEXT NOT NULL,
            note TEXT NOT NULL DEFAULT '',
            date TEXT NOT NULL,
            created_at INTEGER NOT NULL,
            category_id INTEGER REFERENCES categories(id) ON DELETE RESTRICT,
            account_id INTEGER REFERENCES accounts(id) ON DELETE RESTRICT,
            original_cents INTEGER,
            exclude_stats INTEGER NOT NULL DEFAULT 0,
            book_id INTEGER NOT NULL DEFAULT 1
          )
        ''');
        // 总月预算保持原结构与独立口径，不要求等于分类预算之和。
        await database.execute('''
          CREATE TABLE budgets (
            month TEXT PRIMARY KEY,
            limit_cents INTEGER NOT NULL
          )
        ''');
        await _seedCategories(database);
        await _createIndexes(database);
        await _createTemplateTable(database);
        await _createRecurringSchema(database);
        await _createAttachments(database);
        await _createRefunds(database);
        await _createSavedFilters(database);
        await _createInsightTables(database);
        await _createEntryTags(database);
        await _createLedgerPrefs(database);
        await _createDebtTable(database);
        await _createCreditCardsTable(database);
        await _createJobApplicationsTable(database);
        await _createBooksSchema(database);
      },
      onUpgrade: (Database database, int oldVersion, int newVersion) async {
        // 最早旧库先补原分类账户结构，再按原顺序升级，不丢失文本分类。
        if (oldVersion < 2) {
          await _createRelatedTables(database);
          // 只增加可空列；不重建旧表，不改 ID、金额、日期、备注或创建时间。
          await database.execute('''
            ALTER TABLE entries ADD COLUMN category_id
            INTEGER REFERENCES categories(id) ON DELETE RESTRICT
          ''');
          await database.execute('''
            ALTER TABLE entries ADD COLUMN account_id
            INTEGER REFERENCES accounts(id) ON DELETE RESTRICT
          ''');
          await _seedCategories(database);
          // 非预置历史分类也原样建档，按 type+原文本区分，不能只按名称合并。
          await database.execute('''
            INSERT OR IGNORE INTO categories (type, name, is_archived)
            SELECT DISTINCT type, category, 0 FROM entries
            ORDER BY type, category
          ''');
          await database.execute('''
            UPDATE entries SET category_id = (
              SELECT categories.id FROM categories
              WHERE categories.type = entries.type
                AND categories.name = entries.category
            )
          ''');
          // account_id 保持新增列默认的 null，旧流水不会被自动分配账户。
          await _createIndexes(database);
        }
        // 模板定义独立于流水，旧库没有该结构时才追加。
        if (oldVersion < 3) {
          // 仅追加空模板表；v2 旧字段、历史流水、账户、转账和预算完全不动。
          // v1 先执行既有 v2 迁移再追加，建表失败由升级事务整体回滚。
          await _createTemplateTable(database);
        }
        // 固定收支保持待确认语义，升级不自动记账。
        if (oldVersion < 4) {
          // 只追加独立表，旧账目、分类、账户、预算、转账和模板都不重写。
          await _createRecurringSchema(database);
        }
        // 图片进入同一私有库，整包备份无需扩展到外部相册或其他目录。
        if (oldVersion < 5) await _createAttachments(database);
        // 退款独立保存正分值，视图只读投影为到账月负支出，不重写旧流水。
        if (oldVersion < 6) await _createRefunds(database);
        // 常用筛选仅保存查询条件，不生成或改写任何流水。
        if (oldVersion < 7) await _createSavedFilters(database);
        // v8 只追加原价列与存钱计划/分期还款独立表，不改写旧账目、预算或统计。
        if (oldVersion < 8) {
          final List<Map<String, Object?>> columns = await database.rawQuery(
            'PRAGMA table_info(entries)',
          );
          // 只有缺少原价列时才补列；旧行原价保持 NULL（未记录原价）。
          if (!columns.any(
            (Map<String, Object?> column) => column['name'] == 'original_cents',
          )) {
            await database.execute(
              'ALTER TABLE entries ADD COLUMN original_cents INTEGER',
            );
          }
          await _createInsightTables(database);
        }
        // v9 追加流水标签与记账偏好表，并修复流水视图：显式列出列，避免 entries 加列后 UNION 列数不一致。
        if (oldVersion < 9) {
          await _createEntryTags(database);
          await _createLedgerPrefs(database);
          final List<Map<String, Object?>> columns = await database.rawQuery(
            'PRAGMA table_info(entries)',
          );
          // 只有缺少「不计入统计」列时才补列；旧流水默认计入统计。
          if (!columns.any(
            (Map<String, Object?> column) => column['name'] == 'exclude_stats',
          )) {
            await database.execute(
              'ALTER TABLE entries ADD COLUMN exclude_stats INTEGER NOT NULL DEFAULT 0',
            );
          }
          await _createEffectiveEntriesView(database);
        }
        // v10 只追加借入借出/报销登记表，不改任何流水、账户、预算或统计视图。
        if (oldVersion < 10) await _createDebtTable(database);
        // v11 只追加信用卡与求职进度两张独立表，不改写任何流水/账目/预算。
        if (oldVersion < 11) {
          await _createCreditCardsTable(database);
          await _createJobApplicationsTable(database);
        }
        // v12 追加账本表与 entries.book_id：旧流水默认归入「默认账本」，不改金额与日期。
        if (oldVersion < 12) {
          await _createBooksSchema(database);
        }
      },
    );
  }
  // #endregion

  /// 条件JSON独立保存，所引用分类/账户失效时由使用入口要求重选而非自动扩大范围。
  static Future<void> _createSavedFilters(Database db) =>
      db.execute('''CREATE TABLE ledger_saved_filters (
    id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL,
    filter_json TEXT NOT NULL, created_at INTEGER NOT NULL
  )''');

  /// 原支出受RESTRICT保护，退款必须先明确删除，避免丢失退款归属或凭空改变历史。
  static Future<void> _createRefunds(DatabaseExecutor db) async {
    await db.execute('''CREATE TABLE ledger_refunds (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      entry_id INTEGER NOT NULL REFERENCES entries(id) ON DELETE RESTRICT,
      amount_cents INTEGER NOT NULL CHECK(amount_cents > 0),
      account_id INTEGER REFERENCES accounts(id) ON DELETE RESTRICT,
      date TEXT NOT NULL, note TEXT NOT NULL DEFAULT '', created_at INTEGER NOT NULL
    )''');
    await db.execute(
      'CREATE INDEX idx_ledger_refunds_entry ON ledger_refunds(entry_id)',
    );
    await db.execute(
      'CREATE INDEX idx_ledger_refunds_date ON ledger_refunds(date)',
    );
    await _createEffectiveEntriesView(db);
  }

  /// 重建只读流水投影视图：显式列出全部列（含 original_cents），避免 entries 加列后 UNION 列数变化。
  ///
  /// 投影的第二支是退款负支出：金额取负、日期/备注取退款、分类/账户跟随原支出；
  /// 退款投影的 original_cents 为 NULL（优惠只属于原支出），exclude 等未来列也保持同数。
  static Future<void> _createEffectiveEntriesView(DatabaseExecutor db) async {
    await db.execute('DROP VIEW IF EXISTS ledger_effective_entries');
    await db.execute('''CREATE VIEW ledger_effective_entries AS
      SELECT e.id AS id, e.type AS type, e.amount_cents AS amount_cents,
        e.category AS category, e.note AS note, e.date AS date, e.created_at AS created_at,
        e.category_id AS category_id, e.account_id AS account_id,
        e.original_cents AS original_cents, e.exclude_stats AS exclude_stats, NULL AS refund_of_id,
        e.book_id AS book_id
      FROM entries e
      UNION ALL
      SELECT -r.id AS id, 0 AS type, -r.amount_cents AS amount_cents,
        e.category AS category, r.note AS note, r.date AS date, r.created_at AS created_at,
        e.category_id AS category_id, r.account_id AS account_id,
        NULL AS original_cents, e.exclude_stats AS exclude_stats, r.entry_id AS refund_of_id,
        e.book_id AS book_id
      FROM ledger_refunds r JOIN entries e ON e.id = r.entry_id
    ''');
  }

  /// v9 流水标签表：一条流水可多个标签，删除流水时由外键级联清理标签关联。
  static Future<void> _createEntryTags(DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS entry_tags (
        entry_id INTEGER NOT NULL REFERENCES entries(id) ON DELETE CASCADE,
        tag TEXT NOT NULL,
        PRIMARY KEY(entry_id, tag)
      )
    ''');
  }

  /// v9 记账键值偏好表：只保存短文本设置（如固定账单提醒开关），不复用账目数据。
  static Future<void> _createLedgerPrefs(DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS ledger_prefs (
        key TEXT PRIMARY KEY,
        value TEXT NOT NULL
      )
    ''');
  }

  /// v8 追加记账独立工具表：存钱计划与分期还款计划，均不参与流水收支统计。
  static Future<void> _createInsightTables(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS savings_plans (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        name TEXT NOT NULL,
        target_cents INTEGER NOT NULL CHECK(target_cents > 0),
        saved_cents INTEGER NOT NULL DEFAULT 0 CHECK(saved_cents >= 0),
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS installment_plans (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        name TEXT NOT NULL,
        total_cents INTEGER NOT NULL CHECK(total_cents > 0),
        periods INTEGER NOT NULL CHECK(periods > 0),
        paid_periods INTEGER NOT NULL DEFAULT 0 CHECK(paid_periods >= 0),
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL
      )
    ''');
  }

  /// v10 借入借出/报销登记表：独立于流水与账户，只记录谁欠谁/待报销与是否结清。
  static Future<void> _createDebtTable(DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS ledger_debts (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        direction TEXT NOT NULL,
        counterparty TEXT NOT NULL,
        amount_cents INTEGER NOT NULL CHECK(amount_cents > 0),
        date TEXT NOT NULL,
        status TEXT NOT NULL DEFAULT 'open',
        note TEXT NOT NULL DEFAULT '',
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL
      )
    ''');
  }

  /// v12 账本表：多账本（生活/工作/旅行）分组记账；entries.book_id 指向它。
  ///
  /// 只新增分组维度，不改分类/账户/预算结构；旧流水默认归入 id=1 的「默认账本」。
  static Future<void> _createBooksSchema(DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS ledger_books (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        name TEXT NOT NULL UNIQUE,
        is_archived INTEGER NOT NULL DEFAULT 0 CHECK(is_archived IN (0, 1)),
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL
      )
    ''');
    // 默认账本 id=1：旧流水的 book_id 默认值即指向它，插入一次即可。
    await db.insert(
      'ledger_books',
      <String, Object?>{
        'id': 1,
        'name': '默认账本',
        'is_archived': 0,
        'created_at': 0,
        'updated_at': 0,
      },
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );
    final List<Map<String, Object?>> columns = await db.rawQuery(
      'PRAGMA table_info(entries)',
    );
    // 只有缺少该列时补列，旧库升级后旧流水的 book_id 保持默认值 1。
    if (!columns.any((Map<String, Object?> row) => row['name'] == 'book_id')) {
      await db.execute(
        'ALTER TABLE entries ADD COLUMN book_id INTEGER NOT NULL DEFAULT 1',
      );
    }
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_entries_book ON entries(book_id, date)',
    );
  }

  /// v11 信用卡表：账单日/还款日/额度/本期应还由用户手动维护，不写流水也不自动扣款。
  static Future<void> _createCreditCardsTable(DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS credit_cards (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        name TEXT NOT NULL,
        bank TEXT NOT NULL DEFAULT '',
        last_four TEXT NOT NULL DEFAULT '',
        limit_cents INTEGER NOT NULL DEFAULT 0,
        current_due_cents INTEGER NOT NULL DEFAULT 0,
        billing_day INTEGER NOT NULL DEFAULT 1,
        repayment_day INTEGER NOT NULL DEFAULT 1,
        note TEXT NOT NULL DEFAULT '',
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL
      )
    ''');
  }

  /// v11 求职进度表：投递记录、阶段、面试时间与复盘由用户维护，面试提醒走本地通知。
  static Future<void> _createJobApplicationsTable(DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS job_applications (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        company TEXT NOT NULL,
        position TEXT NOT NULL,
        stage TEXT NOT NULL DEFAULT 'to_apply',
        interview_ms INTEGER,
        review TEXT NOT NULL DEFAULT '',
        note TEXT NOT NULL DEFAULT '',
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL
      )
    ''');
  }

  /// 附件只归属一笔收支或转账，删流水时由外键级联删除全部私有图片块。
  static Future<void> _createAttachments(DatabaseExecutor db) async {
    await db.execute('''CREATE TABLE ledger_attachments (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      entry_id INTEGER REFERENCES entries(id) ON DELETE CASCADE,
      transfer_id INTEGER REFERENCES transfers(id) ON DELETE CASCADE,
      name TEXT NOT NULL, extension TEXT NOT NULL, byte_length INTEGER NOT NULL CHECK(byte_length > 0),
      sort_order INTEGER NOT NULL,
      CHECK((entry_id IS NOT NULL AND transfer_id IS NULL) OR (entry_id IS NULL AND transfer_id IS NOT NULL))
    )''');
    await db.execute(
      'CREATE INDEX idx_ledger_attachments_entry ON ledger_attachments(entry_id)',
    );
    await db.execute(
      'CREATE INDEX idx_ledger_attachments_transfer ON ledger_attachments(transfer_id)',
    );
    await db.execute('''CREATE TABLE ledger_attachment_chunks (
      attachment_id INTEGER NOT NULL REFERENCES ledger_attachments(id) ON DELETE CASCADE,
      chunk_index INTEGER NOT NULL CHECK(chunk_index >= 0), data BLOB NOT NULL,
      PRIMARY KEY(attachment_id, chunk_index)
    )''');
  }

  // #region 新建与迁移共用结构
  // 类型与名称联合唯一，同名收支分类仍可各自拥有稳定 ID。
  static Future<void> _createRelatedTables(DatabaseExecutor database) async {
    await database.execute('''
      CREATE TABLE categories (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        type INTEGER NOT NULL CHECK (type IN (0, 1)),
        name TEXT NOT NULL,
        is_archived INTEGER NOT NULL DEFAULT 0 CHECK (is_archived IN (0, 1)),
        UNIQUE (type, name)
      )
    ''');
    // 没有任何账户预置；负期初余额是允许值，不增加非负约束。
    await database.execute('''
      CREATE TABLE accounts (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        name TEXT NOT NULL UNIQUE,
        opening_balance_cents INTEGER NOT NULL,
        is_archived INTEGER NOT NULL DEFAULT 0 CHECK (is_archived IN (0, 1)),
        created_at INTEGER NOT NULL
      )
    ''');
    // 转账独立持久化，不用 entries.type=2，避免旧收支/预算查询误算。
    await database.execute('''
      CREATE TABLE transfers (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        from_account_id INTEGER NOT NULL
          REFERENCES accounts(id) ON DELETE RESTRICT,
        to_account_id INTEGER NOT NULL
          REFERENCES accounts(id) ON DELETE RESTRICT,
        amount_cents INTEGER NOT NULL CHECK (amount_cents > 0),
        note TEXT NOT NULL DEFAULT '',
        date TEXT NOT NULL,
        created_at INTEGER NOT NULL,
        CHECK (from_account_id <> to_account_id)
      )
    ''');
    // 月键+分类 ID 唯一：预算按月独立，重命名不会产生第二份分类预算。
    await database.execute('''
      CREATE TABLE category_budgets (
        month TEXT NOT NULL,
        category_id INTEGER NOT NULL
          REFERENCES categories(id) ON DELETE RESTRICT,
        limit_cents INTEGER NOT NULL CHECK (limit_cents > 0),
        PRIMARY KEY (month, category_id)
      )
    ''');
  }

  // 模板独立表不存日期，也不用账目 ID。分类无外键是已确认的删除语义：
  // 无历史/预算引用的分类允许删除，模板保留失效 ID，在使用/编辑时明确重选。
  // 账户同样保留原 ID 供失效提示，不把删除或停用自动转换为未分配账户。
  static Future<void> _createTemplateTable(DatabaseExecutor database) async {
    await database.execute('''
      CREATE TABLE entry_templates (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        type INTEGER NOT NULL CHECK (type IN (0, 1)),
        category_id INTEGER NOT NULL CHECK (category_id > 0),
        account_id INTEGER CHECK (account_id IS NULL OR account_id > 0),
        note TEXT NOT NULL DEFAULT '',
        amount_cents INTEGER CHECK (amount_cents IS NULL OR amount_cents > 0)
      )
    ''');
  }

  // 固定规则与待确认项分表：规则是月度定义，待确认项保留用户可修改的快照。
  // 与模板一致不使用外键，分类/账户被删后仍保留原 ID 供确认时明确报错。
  static Future<void> _createRecurringSchema(DatabaseExecutor database) async {
    await database.execute('''
      CREATE TABLE recurring_rules (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        title TEXT NOT NULL,
        type INTEGER NOT NULL CHECK (type IN (0, 1)),
        amount_cents INTEGER NOT NULL CHECK (amount_cents > 0),
        category_id INTEGER NOT NULL CHECK (category_id > 0),
        account_id INTEGER CHECK (account_id IS NULL OR account_id > 0),
        note TEXT NOT NULL DEFAULT '',
        day_of_month INTEGER NOT NULL CHECK (day_of_month BETWEEN 1 AND 31),
        is_archived INTEGER NOT NULL DEFAULT 0 CHECK (is_archived IN (0, 1))
      )
    ''');
    // (rule_id, month) 唯一保证每月只生成一次；已处理项不会被重复生成覆盖。
    await database.execute('''
      CREATE TABLE recurring_pending (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        rule_id INTEGER NOT NULL CHECK (rule_id > 0),
        month TEXT NOT NULL,
        date TEXT NOT NULL,
        type INTEGER NOT NULL CHECK (type IN (0, 1)),
        amount_cents INTEGER NOT NULL CHECK (amount_cents > 0),
        category_id INTEGER NOT NULL CHECK (category_id > 0),
        account_id INTEGER CHECK (account_id IS NULL OR account_id > 0),
        note TEXT NOT NULL DEFAULT '',
        status INTEGER NOT NULL DEFAULT 0 CHECK (status IN (0, 1, 2)),
        entry_id INTEGER,
        UNIQUE (rule_id, month)
      )
    ''');
    await database.execute('''
      CREATE INDEX IF NOT EXISTS idx_recurring_pending_month
      ON recurring_pending(month, date, id)
    ''');
  }

  // 复用原分类常量，只补分类档案，不通过种子数据产生账目或账户。
  static Future<void> _seedCategories(DatabaseExecutor database) async {
    for (final String name in kExpenseCategories) {
      await database.insert('categories', <String, Object?>{
        'type': 0,
        'name': name,
        'is_archived': 0,
      }, conflictAlgorithm: ConflictAlgorithm.ignore);
    }
    for (final String name in kIncomeCategories) {
      await database.insert('categories', <String, Object?>{
        'type': 1,
        'name': name,
        'is_archived': 0,
      }, conflictAlgorithm: ConflictAlgorithm.ignore);
    }
  }

  // 日期范围和关联查询各有索引；预算主键本身已覆盖按月读取。
  static Future<void> _createIndexes(DatabaseExecutor database) async {
    await database.execute('''
      CREATE INDEX IF NOT EXISTS idx_entries_date ON entries(date DESC, id DESC)
    ''');
    await database.execute('''
      CREATE INDEX IF NOT EXISTS idx_entries_category_date
      ON entries(category_id, date)
    ''');
    await database.execute('''
      CREATE INDEX IF NOT EXISTS idx_entries_account_date
      ON entries(account_id, date)
    ''');
    await database.execute('''
      CREATE INDEX IF NOT EXISTS idx_transfers_date
      ON transfers(date DESC, id DESC)
    ''');
    await database.execute('''
      CREATE INDEX IF NOT EXISTS idx_transfers_from_date
      ON transfers(from_account_id, date)
    ''');
    await database.execute('''
      CREATE INDEX IF NOT EXISTS idx_transfers_to_date
      ON transfers(to_account_id, date)
    ''');
    await database.execute('''
      CREATE INDEX IF NOT EXISTS idx_category_budgets_category_month
      ON category_budgets(category_id, month)
    ''');
  }
  // #endregion
}
