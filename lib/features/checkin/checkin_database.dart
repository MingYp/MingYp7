// ─────────────────────────────────────────────────────────────
// 文件：lib/features/checkin/checkin_database.dart
// 职责：签到模块私有 SQLite 连接、首次建表及集中式增量迁移。
// 对外入口：CheckinDatabase.instance()。
// 取舍：只在数据库版本升级时补列，不在仓库捕获异常后随意修改结构；
//       缓存打开中的 Future，避免多个页面并发加载产生重复连接。
//       v6 只追加单次备注列，旧记录默认空；保留 v5 分类/版本与所有原始历史字段。
//       v7 只追加数值目标与数值记录两表；旧打卡项目、记录、分类完全不重写。
//       v8 追加目标生效历史；v9追加快捷数值和纪念日，不改旧记录日期或数值。
//       分类名由仓库先 trim 再写，分类表 UNIQUE 兜底已确认的同名禁止；项目名仍可重复。
//       v12 只追加记忆扩展：纪念日 lunar 列、每日心情、记忆卡片、累计目标与记录。
// ─────────────────────────────────────────────────────────────

import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

// #region 连接与缓存
/// 签到数据库的单连接入口，所有迁移都集中在本类，且不删除或重建旧库。
class CheckinDatabase {
  /// 静态入口无需实例，避免外部建立第二套连接生命周期。
  CheckinDatabase._();

  /// 同时缓存打开过程与完成结果；初始化失败才清除，允许后续显式重试。
  static Future<Database>? _cache;

  /// 首次访问打开并迁移数据库，后续包括并发访问复用同一个 Future。
  static Future<Database> instance() => _cache ??= _open();

  /// 在 sqflite 的版本事务中建表/迁移，不把失败掩盖成空数据或新数据库。
  static Future<Database> _open() async {
    // 建库和历史迁移统一等待完成，失败连接不能进入业务缓存。
    try {
      final directory = await getDatabasesPath();
      return await openDatabase(
        p.join(directory, 'checkin.db'),
      version: 14,
        onCreate: (Database db, int version) async {
          // 新库直接建立完整结构；旧版列的名称和语义保持不变以保留数据。
          await db.execute('''
            CREATE TABLE items (
              id INTEGER PRIMARY KEY AUTOINCREMENT,
              name TEXT NOT NULL,
              url TEXT,
              created_at INTEGER NOT NULL,
              is_pinned INTEGER NOT NULL DEFAULT 0,
              is_archived INTEGER NOT NULL DEFAULT 0,
              sort_order INTEGER NOT NULL DEFAULT 0,
              schedule_type TEXT NOT NULL DEFAULT 'daily',
              weekday_mask INTEGER NOT NULL DEFAULT 127,
              weekly_target INTEGER NOT NULL DEFAULT 3,
              reminder_minutes INTEGER,
              app_package TEXT,
              app_name TEXT,
              category_id INTEGER,
              revision INTEGER NOT NULL DEFAULT 0
            )
          ''');
          // 一项一天唯一；写入由事务判断，禁止 replace 覆盖真实补签标记和时刻。
          await db.execute('''
            CREATE TABLE records (
              id INTEGER PRIMARY KEY AUTOINCREMENT,
              item_id INTEGER NOT NULL,
              date TEXT NOT NULL,
              is_makeup INTEGER NOT NULL DEFAULT 0,
              signed_at INTEGER NOT NULL,
              note TEXT NOT NULL DEFAULT '',
              UNIQUE(item_id, date)
            )
          ''');
          await _createIndexes(db);
          await _createCategories(db);
          await _createNumericSchema(db);
          await _createGoalTargets(db);
          await _createPracticalSchema(db);
          await _createNumericPlans(db);
        await _createMemoryExtras(db);
        await _createRecordPhotos(db);
        await _createWishItems(db);
        },
        onUpgrade: (Database db, int oldVersion, int newVersion) async {
          // 从 v1 依次补网址、项目管理和 App 目标列，不跳过增量或丢弃历史记录。
          if (oldVersion < 2) {
            // 旧仓库可能先自行补过 url 却未提升版本号；只在迁移中检查真实列，
            // 避免 v1 已含 url 时重复补列失败，同时保留旧网址与全部历史。
            final columns = await db.rawQuery('PRAGMA table_info(items)');
            final hasUrl = columns.any((column) => column['name'] == 'url');
            // 兼容旧版缺少网址字段的库，只补结构不重写既有记录。
            if (!hasUrl) {
              await db.execute('ALTER TABLE items ADD COLUMN url TEXT');
            }
          }
          // 仅旧库补归档、排序与周期字段，以默认值保留原每日打卡口径。
          if (oldVersion < 3) {
            await db.execute(
              'ALTER TABLE items ADD COLUMN is_pinned INTEGER NOT NULL DEFAULT 0',
            );
            await db.execute(
              'ALTER TABLE items ADD COLUMN is_archived INTEGER NOT NULL DEFAULT 0',
            );
            await db.execute(
              'ALTER TABLE items ADD COLUMN sort_order INTEGER NOT NULL DEFAULT 0',
            );
            await db.execute(
              "ALTER TABLE items ADD COLUMN schedule_type TEXT NOT NULL DEFAULT 'daily'",
            );
            await db.execute(
              'ALTER TABLE items ADD COLUMN weekday_mask INTEGER NOT NULL DEFAULT 127',
            );
            await db.execute(
              'ALTER TABLE items ADD COLUMN weekly_target INTEGER NOT NULL DEFAULT 3',
            );
            await db.execute(
              'ALTER TABLE items ADD COLUMN reminder_minutes INTEGER',
            );
            // 旧项目顺序与原先 id ASC 一致，新项目随后由仓库追加到组尾。
            await db.execute('UPDATE items SET sort_order = id');
            await _createIndexes(db);
          }
          // 应用跳转字段按版本补齐，未设置的旧条目保持空值。
          if (oldVersion < 4) {
            // App 目标为可空配置，旧项目维持原网址/普通签到，不重建表也不改记录。
            await db.execute('ALTER TABLE items ADD COLUMN app_package TEXT');
            await db.execute('ALTER TABLE items ADD COLUMN app_name TEXT');
          }
          // 分类身份与修订号独立迁移，不重排既有签到记录。
          if (oldVersion < 5) {
            // 只追加可空分类列，活跃与归档旧项目自然归未分类，绝不改 records。
            await db.execute(
              'ALTER TABLE items ADD COLUMN category_id INTEGER',
            );
            await db.execute(
              'ALTER TABLE items ADD COLUMN revision INTEGER NOT NULL DEFAULT 0',
            );
            await _createCategories(db);
          }
          // 旧记录备注默认空串，避免迁移凭空制造备注内容。
          if (oldVersion < 6) {
            // 单列增量迁移由版本事务兜底，旧备注为空，不重建或改写日期/补签/时刻。
            await db.execute(
              "ALTER TABLE records ADD COLUMN note TEXT NOT NULL DEFAULT ''",
            );
          }
          // 数值目标独立建表，保持原打卡记录不被覆盖。
          if (oldVersion < 7) {
            // 数值目标独立成表，不改 records 的「项目+日期」唯一约束。
            await _createNumericSchema(db);
          }
          // 旧目标值作为全历史基线；之后只追加当天生效版本。
          if (oldVersion < 8) await _createGoalTargets(db);
          // 新功能独立建表，旧打卡、数值记录和目标生效历史原样保留。
          if (oldVersion < 9) {
            await _createPracticalSchema(db);
          }
          // 既有整数统一扩展到千分单位，目标/生效历史/记录/快捷值必须同事务迁移。
          if (oldVersion < 10) await _scaleNumericValues(db);
          // 旧生效历史逐行映射成每日/每天计划，原记录数值与达标口径不重写。
          if (oldVersion < 11) await _createNumericPlans(db);
          // 记忆扩展全部是独立新表与一个默认 0 的新列，不改旧记录或旧数值。
        if (oldVersion < 12) await _createMemoryExtras(db);
        // v13 只追加打卡记录照片索引表，不改任何项目、记录、备注或统计。
        if (oldVersion < 13) await _createRecordPhotos(db);
        // v14 只追加心愿单表，不改打卡记录、项目、照片或积分来源（积分实时统计打卡次数）。
        if (oldVersion < 14) await _createWishItems(db);
        },
      );
    } // 打开失败清连接缓存，用户重试必须真正重新迁移。
    catch (_) {
      // 只清理失败的打开缓存，不吞错；上层可以展示真实异常后再次加载。
      _cache = null;
      rethrow;
    }
  }
  // #endregion

  /// 量值和执行日同表分版本保存，已确认的下周生效规则不回改历史。
  static Future<void> _createNumericPlans(Database db) async {
    await db.execute('''CREATE TABLE numeric_goal_plans (
      goal_id INTEGER NOT NULL, effective_date TEXT NOT NULL,
      target INTEGER NOT NULL CHECK(target > 0), weekly INTEGER NOT NULL CHECK(weekly IN (0,1)),
      weekday_mask INTEGER NOT NULL CHECK(weekday_mask BETWEEN 1 AND 127),
      PRIMARY KEY(goal_id, effective_date)
    )''');
    await db.execute(
      'INSERT INTO numeric_goal_plans(goal_id,effective_date,target,weekly,weekday_mask) SELECT goal_id,effective_date,target,0,127 FROM numeric_goal_targets',
    );
  }

  /// v12 记忆扩展：纪念日农历标记、每日心情、记忆卡片、累计目标与累计记录。
  ///
  /// 新表全部用 IF NOT EXISTS 保证幂等；纪念日只补一个默认 0 的新列，旧事件仍按公历。
  static Future<void> _createMemoryExtras(Database db) async {
    final List<Map<String, Object?>> columns = await db.rawQuery(
      'PRAGMA table_info(day_memories)',
    );
    final bool hasLunar = columns.any((Map<String, Object?> column) => column['name'] == 'lunar');
    // 只有缺少 lunar 列时才补列；旧行默认 0 保持原来的公历口径。
    if (!hasLunar) {
      await db.execute(
        'ALTER TABLE day_memories ADD COLUMN lunar INTEGER NOT NULL DEFAULT 0',
      );
    }
    // 每日心情：日期为主键保证一天一条；mood 1～5 与页面五个档位一一对应。
    await db.execute('''
      CREATE TABLE IF NOT EXISTS daily_moods (
        date TEXT PRIMARY KEY,
        mood INTEGER NOT NULL CHECK(mood BETWEEN 1 AND 5),
        note TEXT NOT NULL DEFAULT '',
        updated_at INTEGER NOT NULL
      )
    ''');
    // 记忆卡片：stage 是连续记住的次数，due_date 是下次复习的公历日期。
    await db.execute('''
      CREATE TABLE IF NOT EXISTS memory_cards (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        front TEXT NOT NULL,
        back TEXT NOT NULL,
        stage INTEGER NOT NULL DEFAULT 0,
        due_date TEXT NOT NULL,
        review_count INTEGER NOT NULL DEFAULT 0,
        last_reviewed_at INTEGER,
        created_at INTEGER NOT NULL
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_memory_cards_due ON memory_cards(due_date, id)',
    );
    // 累计目标保存总量与单位，进度由记录求和得出，不另存可能失真的百分比。
    await db.execute('''
      CREATE TABLE IF NOT EXISTS cumulative_goals (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        name TEXT NOT NULL,
        unit TEXT NOT NULL DEFAULT '',
        target INTEGER NOT NULL CHECK(target > 0),
        is_archived INTEGER NOT NULL DEFAULT 0,
        created_at INTEGER NOT NULL
      )
    ''');
    // 累计记录每次只追加一条正数增量，按目标与日期查询。
    await db.execute('''
      CREATE TABLE IF NOT EXISTS cumulative_records (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        goal_id INTEGER NOT NULL,
        date TEXT NOT NULL,
        amount INTEGER NOT NULL CHECK(amount > 0),
        note TEXT NOT NULL DEFAULT '',
        created_at INTEGER NOT NULL
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_cumulative_records_goal ON cumulative_records(goal_id, date, id)',
    );
  }

  /// v13 打卡照片索引表：每条打卡最多一张照片，记录删除时关联行级联清理。
  ///
  /// 只保存私有文件名与原显示名，照片字节在应用文档目录 checkin/photos 下。
  static Future<void> _createRecordPhotos(DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS record_photos (
        record_id INTEGER PRIMARY KEY REFERENCES records(id) ON DELETE CASCADE,
        file_name TEXT NOT NULL,
        original_name TEXT NOT NULL DEFAULT '',
        updated_at INTEGER NOT NULL
      )
    ''');
  }

  /// v14 心愿单表：名称、所需积分、备注与兑换时间；积分本身不落库，由打卡次数实时统计。
  static Future<void> _createWishItems(DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS wish_items (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        name TEXT NOT NULL,
        cost_points INTEGER NOT NULL CHECK(cost_points > 0),
        note TEXT NOT NULL DEFAULT '',
        created_at INTEGER NOT NULL,
        redeemed_at INTEGER
      )
    ''');
  }

  /// 增量换算仅改变内部单位，原主键、日期、单位名称和实际数值含义全部保留。
  static Future<void> _scaleNumericValues(Database db) async {
    // 四个固定字段一起检查，不能让SQLite溢出后自动变成REAL破坏精确性。
    for (final pair in [
      ('numeric_goals', 'target'),
      ('numeric_goal_targets', 'target'),
      ('numeric_records', 'amount'),
      ('numeric_goal_quick_values', 'amount'),
    ]) {
      final invalid = await db.rawQuery(
        'SELECT 1 FROM ${pair.$1} WHERE typeof(${pair.$2}) != \'integer\' OR ${pair.$2} <= 0 OR ${pair.$2} > 9223372036854775 LIMIT 1',
      );
      // 异常旧值整次升级拒绝，迁移事务回滚而非部分换算。
      if (invalid.isNotEmpty) throw StateError('旧数值无法精确升级，原数据已保留');
      await db.execute('UPDATE ${pair.$1} SET ${pair.$2} = ${pair.$2} * 1000');
    }
  }

  /// 快捷值和纪念日由记忆统一管理，日历共用表单，不建立重复数据。
  static Future<void> _createPracticalSchema(Database db) async {
    await db.execute('''
      CREATE TABLE numeric_goal_quick_values (
        goal_id INTEGER NOT NULL, slot INTEGER NOT NULL CHECK(slot BETWEEN 0 AND 2),
        amount INTEGER NOT NULL CHECK(amount > 0), PRIMARY KEY(goal_id, slot)
      )
    ''');
    await db.execute('''
      CREATE TABLE day_memories (
        id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL,
        date TEXT NOT NULL, annual INTEGER NOT NULL CHECK(annual IN (0, 1))
      )
    ''');
  }

  /// 独立生效表不改变数值记录主键；同一目标同一天修改以最后一次为当天目标。
  static Future<void> _createGoalTargets(Database db) async {
    await db.execute('''
      CREATE TABLE numeric_goal_targets (
        goal_id INTEGER NOT NULL, effective_date TEXT NOT NULL,
        target INTEGER NOT NULL CHECK(target > 0), PRIMARY KEY(goal_id, effective_date)
      )
    ''');
    await db.execute(
      "INSERT INTO numeric_goal_targets(goal_id, effective_date, target) SELECT id, '0001-01-01', target FROM numeric_goals",
    );
  }

  // #region 单层分类增量结构
  /// 新库与未交付 v5 迁移复用唯一分类名结构；只约束分类，不建级联或改动历史。
  static Future<void> _createCategories(Database db) async {
    await db.execute('''
      CREATE TABLE categories (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        name TEXT NOT NULL UNIQUE,
        revision INTEGER NOT NULL DEFAULT 0
      )
    ''');
    await db.execute('''
      CREATE INDEX idx_checkin_items_category
      ON items(category_id, is_archived)
    ''');
  }

  // 数值目标与原打卡分开：同一天可有多条数值记录，补记也作为独立记录累加。
  static Future<void> _createNumericSchema(Database db) async {
    await db.execute('''
      CREATE TABLE numeric_goals (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        name TEXT NOT NULL,
        unit TEXT NOT NULL DEFAULT '',
        target INTEGER NOT NULL CHECK (target > 0),
        is_archived INTEGER NOT NULL DEFAULT 0 CHECK (is_archived IN (0, 1))
      )
    ''');
    await db.execute('''
      CREATE TABLE numeric_records (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        goal_id INTEGER NOT NULL,
        date TEXT NOT NULL,
        amount INTEGER NOT NULL CHECK (amount > 0),
        is_makeup INTEGER NOT NULL DEFAULT 0 CHECK (is_makeup IN (0, 1)),
        note TEXT NOT NULL DEFAULT ''
      )
    ''');
    // 按目标+日期查询当天记录与按日期做周趋势都用得到。
    await db.execute('''
      CREATE INDEX IF NOT EXISTS idx_numeric_records_goal_date
      ON numeric_records(goal_id, date, id)
    ''');
  }
  // #endregion

  // #region 查询索引
  /// 列表排序与同组重排分别走对应索引；记录唯一索引已覆盖 item_id/date 查询。
  static Future<void> _createIndexes(Database db) async {
    await db.execute('''
      CREATE INDEX IF NOT EXISTS idx_checkin_items_display
      ON items(is_pinned DESC, sort_order ASC, id ASC)
    ''');
    await db.execute('''
      CREATE INDEX IF NOT EXISTS idx_checkin_items_group
      ON items(is_archived, is_pinned, sort_order, id)
    ''');
  }
  // #endregion
}
