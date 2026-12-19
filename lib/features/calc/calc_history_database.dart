// ─────────────────────────────────────────────────────────────
// 文件：lib/features/calc/calc_history_database.dart
// 职责：计算历史与命名公式私有 calc.db 的单连接打开、建表与增量迁移。
// 对外入口：CalcHistoryDatabase.instance()；读写统一走各 Calc*Repository。
// 取舍：只有一张 history 表，算式与结果都以文本保存——计算器的输出已经是格式化文本，
//       存 double 反而要再决定一次显示格式；独立数据库不与其他工具共享连接。
//       v2追加命名公式；v3增加提示/单位和显示精度；v4只加历史备注，100条上限不变。
//       v5追加独立重要计算单；v6保存分组、置顶与复算元数据，不改变旧快照或history裁剪。
//       v7只追加扩展工具表（偏好、工资工作、计件记录），不修改任何旧表或旧行。
// ─────────────────────────────────────────────────────────────

import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

// #region 连接生命周期
/// 计算历史的独立数据库。
class CalcHistoryDatabase {
  // 只允许静态入口，避免多处各持一个连接。
  CalcHistoryDatabase._();

  // 缓存已打开连接与首次打开的 Future，并行请求不会重复初始化。
  static Database? _cache;
  static Future<Database>? _opening;

  /// 首次打开时建表，之后复用同一连接；失败允许重试。
  static Future<Database> instance() async {
    final Database? cached = _cache;
    // 已有打开且可用的连接时直接复用，避免重复打开同一个数据库文件。
    if (cached != null && cached.isOpen) return cached;
    final Future<Database> opening = _opening ??= _open();
    // 并行调用共享同一个打开 Future；任一失败时清掉缓存以便下次重试。
    try {
      final Database database = await opening;
      _cache = database;
      // 只有仍是当前这次打开时才清空占位，避免误清掉后来者的 Future。
      if (identical(_opening, opening)) _opening = null;
      return database;
    // 打开失败时保留异常向上抛出，同时清掉本次 Future 允许再次尝试。
    } catch (_) {
      // 同样只在仍是本次 Future 时清空，防止覆盖其他并发调用。
      if (identical(_opening, opening)) _opening = null;
      rethrow;
    }
  }

  /// 建表、索引和增量备注迁移集中处理，保留旧记录身份、时间与计算结果。
  static Future<Database> _open() async {
    final String directory = await getDatabasesPath();
    return openDatabase(
      p.join(directory, 'calc.db'),
      version: 7,
      onCreate: (Database database, int version) async {
        // 初次安装按历史增量顺序建立同一结构，避免新旧安装的列定义分叉。
        await database.execute('''
          CREATE TABLE history (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            expression TEXT NOT NULL,
            result TEXT NOT NULL,
            created_at INTEGER NOT NULL
          )
        ''');
        await database.execute(
          'CREATE INDEX idx_history_created ON history(created_at DESC)',
        );
        await _createFormulaTable(database);
        await _addFormulaMetadata(database);
        await _addHistoryNote(database);
        await _createSavedCalculations(database);
        await _addSavedOrganization(database);
        await _createExtras(database);
      },
      onUpgrade: (Database database, int oldVersion, int newVersion) async {
        // 公式是独立新表，历史行的算式/结果/时间与裁剪规则都不重写。
        if (oldVersion < 2) await _createFormulaTable(database);
        // 可空精度保留旧公式自动显示，空 JSON 保留参数名原有行为。
        if (oldVersion < 3) await _addFormulaMetadata(database);
        // 备注列默认空串，旧历史不用重写或重排，保留原裁剪口径。
        if (oldVersion < 4) await _addHistoryNote(database);
        // 独立计算单不重写原历史或命名公式，自动裁剪仍只作用于history。
        if (oldVersion < 5) await _createSavedCalculations(database);
        // 旧快照仅追加空元数据；原参数、显示结果与收藏时间都不重算。
        if (oldVersion < 6) await _addSavedOrganization(database);
        // v7 的扩展工具表全部是独立新表，旧历史、公式和收藏计算单保持原样。
        if (oldVersion < 7) await _createExtras(database);
      },
    );
  }

  /// v7 追加扩展工具专用表：汇率等键值偏好、多份工资工作与计件记录。
  ///
  /// 三张表都与历史、命名公式和收藏计算单无关，新建或迁移时用 IF NOT EXISTS 保证幂等。
  static Future<void> _createExtras(Database db) async {
    // 偏好表只保存少量 JSON 文本（如用户填写的汇率表），不存放正文或附件。
    await db.execute('''
      CREATE TABLE IF NOT EXISTS calc_prefs (
        key TEXT PRIMARY KEY,
        value TEXT NOT NULL
      )
    ''');
    // 每份工作一行：名称单独成列便于展示，其余输入以 JSON 快照保存避免频繁改表。
    await db.execute('''
      CREATE TABLE IF NOT EXISTS calc_wage_jobs (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        name TEXT NOT NULL,
        data TEXT NOT NULL,
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL
      )
    ''');
    // 最近更新的工作排前面，用户打开列表就能看到刚保存的那一份。
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_wage_jobs_updated ON calc_wage_jobs(updated_at DESC, id DESC)',
    );
    // 计件记录：数量按千分之一单位整数保存，单价按分保存，避免浮点误差。
    await db.execute('''
      CREATE TABLE IF NOT EXISTS calc_piecework_entries (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        work_date TEXT NOT NULL,
        item TEXT NOT NULL,
        quantity_milli INTEGER NOT NULL,
        unit_price_fen INTEGER NOT NULL,
        created_at INTEGER NOT NULL
      )
    ''');
    // 按日期倒序取记录，正好服务于当月列表与当天/当月合计。
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_piecework_date ON calc_piecework_entries(work_date DESC, id DESC)',
    );
  }

  /// 组织信息与复算输入独立加列，旧角度未知时保留NULL而不是猜测历史取值。
  static Future<void> _addSavedOrganization(Database db) async {
    // 所有空元数据均可回退到原只读快照，不要求旧数据具备新字段内容。
    for (final column in [
      "group_name TEXT NOT NULL DEFAULT ''",
      'pinned INTEGER NOT NULL DEFAULT 0',
      "input_values TEXT NOT NULL DEFAULT '{}'",
      "units_json TEXT NOT NULL DEFAULT '{}'",
      "hints_json TEXT NOT NULL DEFAULT '{}'",
      'angle_mode TEXT',
      'decimal_places INTEGER',
    ]) {
      await db.execute('ALTER TABLE saved_calculations ADD COLUMN $column');
    }
    await db.execute(
      'CREATE INDEX idx_saved_group_pin ON saved_calculations(group_name, pinned DESC, created_at DESC, id DESC)',
    );
  }

  /// 计算单保存一次计算的完整输入快照，公式后来修改也不改变既有结果证据。
  static Future<void> _createSavedCalculations(Database db) async {
    await db.execute('''
      CREATE TABLE saved_calculations (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        title TEXT NOT NULL,
        expression TEXT NOT NULL,
        result TEXT NOT NULL,
        parameters TEXT NOT NULL,
        note TEXT NOT NULL,
        created_at INTEGER NOT NULL
      )
    ''');
  }

  /// 独立说明列不替换算式文本，清空备注也不会删除历史记录。
  static Future<void> _addHistoryNote(Database db) async {
    await db.execute(
      "ALTER TABLE history ADD COLUMN note TEXT NOT NULL DEFAULT ''",
    );
  }

  /// 增量加列保留原公式身份和创建时间，不重写旧算式。
  static Future<void> _addFormulaMetadata(Database db) async {
    await db.execute(
      "ALTER TABLE formula_favorites ADD COLUMN hints_json TEXT NOT NULL DEFAULT '{}'",
    );
    await db.execute(
      "ALTER TABLE formula_favorites ADD COLUMN units_json TEXT NOT NULL DEFAULT '{}'",
    );
    await db.execute(
      'ALTER TABLE formula_favorites ADD COLUMN decimal_places INTEGER',
    );
  }

  // 公式只保存名称、算式与参数名；参数值在每次使用时由用户重新填写。
  static Future<void> _createFormulaTable(Database database) async {
    await database.execute('''
      CREATE TABLE IF NOT EXISTS formula_favorites (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        name TEXT NOT NULL,
        expression TEXT NOT NULL,
        variables_json TEXT NOT NULL,
        created_at INTEGER NOT NULL
      )
    ''');
  }
}
// #endregion
