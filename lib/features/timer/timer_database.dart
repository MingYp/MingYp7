// ─────────────────────────────────────────────────────────────
// 文件：lib/features/timer/timer_database.dart
// 职责：计时器模块私有的 SQLite 连接（sqflite）与建表/迁移。
// 对外入口：TimerDatabase.instance()，以及仅供临时worker清理的closeWorkerConnection()。
// 取舍：用户规则「六功能各管各的」——计时器持有 timer.db。
//       倒计时快照仍使用绝对 endsAt/冻结 remaining_ms，闹钟另用独立表。
//       v2 补暂停字段；v3 新增闹钟相关表；v4 追加倒计时预设表。
//       v5 仅为预设追加可空整秒列；旧记录仍用原分钟，不换算或重写数据库行。
//       v6 追加循环会话；v7 追加自定义循环计划，旧倒计时、闹钟和预设记录不重写。
//       旧计时与闹钟记录不重置；预设种子仅在独立表首次创建时插入，删空不复活。
//       秒表仍是会话内行为，不增加开机或杀进程恢复承诺。
// ─────────────────────────────────────────────────────────────

import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

import 'timer_preset_domain.dart';

// #region 数据库
/// 计时器模块数据库的打开与缓存。
class TimerDatabase {
  TimerDatabase._();

  // 缓存打开任务而非结果，避免并发首次访问创建多个连接和重复迁移。
  static Future<Database>? _opening;

  /// 首次打开或迁移失败可再次尝试，不能永久缓存一个失败任务。
  static Future<Database> instance() {
    return _opening ??= _open().catchError((Object error, StackTrace stack) {
      _opening = null;
      Error.throwWithStackTrace(error, stack);
    });
  }

  /// 打开数据库并执行建表。
  static Future<Database> _open() async {
    final String dir = await getDatabasesPath();
    return openDatabase(
      p.join(dir, 'timer.db'),
      version: 12,
      // 各 Flutter 引擎需要独立 SQLite 连接，不能共享 sqflite 原生事务计数器。
      // 否则后台打开时的恢复事务会干扰主引擎迁移，引发 COMMIT 没有事务的错误。
      singleInstance: false,
      onConfigure: (Database db) async {
        // 同文件的多个独立连接由 SQLite 锁协调，短暂迁移/写入竞争等待而非立即报忙。
        await db.execute('PRAGMA busy_timeout = 5000');
      },
      onCreate: (Database db, int version) async {
        // 进行中的倒计时：id 自增（通知分组备用）、标题、绝对结束时刻（毫秒戳）。
        await db.execute('''
          CREATE TABLE IF NOT EXISTS running (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            title TEXT NOT NULL DEFAULT '计时器',
            ends_at INTEGER NOT NULL,
            remaining_ms INTEGER
          )
        ''');
        await _createAlarmSchema(db);
        await _createPresetSchema(db);
        await _addPresetDurationSeconds(db);
        await _createCycleSchema(db);
        await _createCyclePresetSchema(db);
        await _createHistorySchema(db);
        await _addHistoryCategory(db);
        await _createTimerPrefs(db);
        await _createWorkSchema(db);
        await _addAlarmRingtoneColumn(db);
      },
      onUpgrade: (Database db, int oldVersion, int newVersion) async {
        // 仅补可空字段，NULL 即原来的运行状态；不清理或重建用户记录。
        if (oldVersion < 2) {
          // 不同引擎可能在等待数据库锁前都读到旧版本，迁移须按真实列幂等补齐。
          final List<Map<String, Object?>> columns = await db.rawQuery(
            'PRAGMA table_info(running)',
          );
          // 旧版缺少暂停余量才补字段，避免重复迁移破坏运行记录。
          if (!columns.any(
            (Map<String, Object?> column) => column['name'] == 'remaining_ms',
          )) {
            await db.execute(
              'ALTER TABLE running ADD COLUMN remaining_ms INTEGER',
            );
          }
        }
        // 旧库独立补闹钟结构，不改已有倒计时身份。
        if (oldVersion < 3) {
          // 新闹钟表不修改旧 running，升级不影响倒计时/暂停恢复或原通知身份。
          await _createAlarmSchema(db);
        }
        // 预设定义与运行会话分表迁移，旧计时不受影响。
        if (oldVersion < 4) {
          // v2/v3 均只追加预设定义，不改 running 或闹钟表中的已有记录。
          await _createPresetSchema(db);
        }
        // 秒级预设字段使用原迁移规则，保留旧分钟数含义。
        if (oldVersion < 5) {
          // v4 旧预设原地保留，已开始或暂停的记录不参与本次迁移。
          await _addPresetDurationSeconds(db);
        }
        // 仅旧库建立循环会话结构，与本次可复用计划定义分离。
        if (oldVersion < 6) {
          // 循环会话是独立新表，不修改 running/alarms/presets 的任何既有行。
          await _createCycleSchema(db);
        }
        // 计划定义与运行会话分表，编辑计划不会改变正在执行的阶段。
        if (oldVersion < 7) {
          await _createCyclePresetSchema(db);
        }
        // 新历史只记录本版之后开始的运行，不倒推旧活动记录的开始时间或暂停时长。
        if (oldVersion < 8) await _createHistorySchema(db);
        // 用途由用户手动归类，默认未分类，不根据标题猜测历史内容。
        if (oldVersion < 9) await _addHistoryCategory(db);
        // v10 只追加键值偏好表（就寝提醒、教学周设置），不改动任何计时或闹钟数据。
        if (oldVersion < 10) await _createTimerPrefs(db);
        // v11 只追加排班/覆盖/上下班工时三张独立表，不改计时、闹钟、历史数据。
        if (oldVersion < 11) await _createWorkSchema(db);
        // v12 只给 alarms 追加自定义铃声 URI 列，旧闹钟按系统默认铃声响铃。
        if (oldVersion < 12) await _addAlarmRingtoneColumn(db);
      },
    );
  }

  /// 多引擎可能排队进入迁移，以实际列状态幂等补齐，不重写历史时长。
  static Future<void> _addHistoryCategory(Database db) async {
    final columns = await db.rawQuery('PRAGMA table_info(timer_history)');
    // 已有列说明其他引擎完成迁移，本连接只沿用结果。
    if (!columns.any((row) => row['name'] == 'category_name')) {
      await db.execute(
        "ALTER TABLE timer_history ADD COLUMN category_name TEXT NOT NULL DEFAULT ''",
      );
    }
  }

  /// v10 追加时间模块的键值偏好表：只保存少量 JSON/日期文本，不存计时记录。
  static Future<void> _createTimerPrefs(Database db) async {
    // IF NOT EXISTS 保证首次建库与旧库升级重复调用都安全。
    await db.execute('''
      CREATE TABLE IF NOT EXISTS timer_prefs (
        key TEXT PRIMARY KEY,
        value TEXT NOT NULL
      )
    ''');
  }

  /// v11 排班与工时表：排班周期唯一一行、每日覆盖按日期主键、上下班会话独立自增。
  ///
  /// 只保存用户设定与打卡记录，不参与倒计时/闹钟/历史统计，也不触发通知。
  /// v12 追加 alarms.ringtone_uri 列：空串表示沿用系统默认闹铃，旧记录不改动。
  static Future<void> _addAlarmRingtoneColumn(Database db) async {
    final List<Map<String, Object?>> columns = await db.rawQuery(
      'PRAGMA table_info(alarms)',
    );
    // 只在缺少该列时补列，避免并行引擎重复迁移。
    if (!columns.any((Map<String, Object?> row) => row['name'] == 'ringtone_uri')) {
      await db.execute(
        "ALTER TABLE alarms ADD COLUMN ringtone_uri TEXT NOT NULL DEFAULT ''",
      );
    }
  }

  /// v11 排班与工时表：排班周期、每日覆盖与上下班会话，均不参与计时/闹钟统计。
  static Future<void> _createWorkSchema(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS shift_patterns (
        id INTEGER PRIMARY KEY CHECK(id = 1),
        name TEXT NOT NULL DEFAULT '我的排班',
        start_date TEXT NOT NULL,
        cycle_json TEXT NOT NULL,
        updated_at INTEGER NOT NULL
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS shift_overrides (
        date TEXT PRIMARY KEY,
        kind TEXT NOT NULL,
        note TEXT NOT NULL DEFAULT '',
        updated_at INTEGER NOT NULL
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS work_sessions (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        start_ms INTEGER NOT NULL,
        end_ms INTEGER,
        break_minutes INTEGER NOT NULL DEFAULT 0,
        note TEXT NOT NULL DEFAULT '',
        created_at INTEGER NOT NULL
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_work_sessions_start ON work_sessions(start_ms DESC)',
    );
  }

  /// 历史与自然日时长分表，活动状态切换与统计片段由仓库同事务提交。
  static Future<void> _createHistorySchema(Database db) async {
    await db.execute('''CREATE TABLE IF NOT EXISTS timer_history (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      kind TEXT NOT NULL, source_id INTEGER NOT NULL, title TEXT NOT NULL,
      started_at INTEGER NOT NULL, ended_at INTEGER, active_since INTEGER,
      duration_ms INTEGER NOT NULL DEFAULT 0,
      status TEXT NOT NULL DEFAULT 'running', skipped INTEGER NOT NULL DEFAULT 0,
      UNIQUE(kind, source_id)
    )''');
    await db.execute('''CREATE TABLE IF NOT EXISTS timer_history_days (
      history_id INTEGER NOT NULL, day TEXT NOT NULL, duration_ms INTEGER NOT NULL,
      PRIMARY KEY(history_id, day)
    )''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_timer_history_day ON timer_history_days(day)',
    );
  }

  /// 保存用户命名的完整计划，不存运行进度，不增加后台恢复承诺。
  static Future<void> _createCyclePresetSchema(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS timer_cycle_presets (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        plan_json TEXT NOT NULL,
        updated_at INTEGER NOT NULL
      )
    ''');
  }

  // 循环计时只存当前阶段进度与计划 JSON；阶段推进由后台引擎显式更新。
  static Future<void> _createCycleSchema(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS timer_cycles (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        plan_json TEXT NOT NULL,
        current_round INTEGER NOT NULL,
        current_stage INTEGER NOT NULL,
        ends_at INTEGER NOT NULL,
        remaining_ms INTEGER
      )
    ''');
  }

  /// 仅临时闹钟 worker 在事件结束时关闭自己的连接，不影响其他引擎的独立句柄。
  static Future<void> closeWorkerConnection() async {
    final Future<Database>? opening = _opening;
    _opening = null;
    if (opening == null) return;
    final Database db = await opening;
    await db.close();
  }

  /// 仅独立预设表第一次创建时种入原八项；重复迁移和用户删空均不再补种。
  static Future<void> _createPresetSchema(Database db) async {
    // 多引擎可能等待迁移锁后仍带旧版本参数；按表存在性判断而非行数判断。
    // 回调本身处于 sqflite 迁移事务，建表与种子插入一起提交或一起回滚。
    final List<Map<String, Object?>> existing = await db.query(
      'sqlite_master',
      columns: <String>['name'],
      where: 'type = ? AND name = ?',
      whereArgs: <Object?>['table', 'timer_presets'],
    );
    if (existing.isNotEmpty) return;
    await db.execute('''
      CREATE TABLE timer_presets (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        name TEXT NOT NULL COLLATE BINARY UNIQUE CHECK(length(name) > 0),
        minutes INTEGER NOT NULL CHECK(
          typeof(minutes) = 'integer' AND
          minutes > 0 AND minutes <= ${TimerPresetRules.maxMinutes}
        )
      )
    ''');
    for (final (int, String) preset in initialTimerPresets) {
      await db.insert('timer_presets', <String, Object?>{
        'name': preset.$2,
        'minutes': preset.$1,
      });
    }
  }

  // 多个引擎可能从同一个旧版本排队升级，取到写锁后按真实列幂等补齐。
  // 不做 SQL 乘法也不回写旧行，NULL 表示必须按原分钟值无损读取。
  static Future<void> _addPresetDurationSeconds(Database db) async {
    final List<Map<String, Object?>> columns = await db.rawQuery(
      'PRAGMA table_info(timer_presets)',
    );
    if (columns.any(
      (Map<String, Object?> column) => column['name'] == 'duration_seconds',
    )) {
      return;
    }
    await db.execute('''
      ALTER TABLE timer_presets ADD COLUMN duration_seconds INTEGER CHECK(
        duration_seconds IS NULL OR (
          typeof(duration_seconds) = 'integer' AND
          duration_seconds > 0 AND duration_seconds <= ${TimerPresetRules.maxSeconds}
        )
      )
    ''');
  }

  /// 单独建闹钟与同步元数据，事件收据防止后台回复丢失后重试重复稍后操作。
  static Future<void> _createAlarmSchema(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS alarms (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        label TEXT NOT NULL DEFAULT '闹钟',
        minutes INTEGER NOT NULL,
        weekday_mask INTEGER NOT NULL DEFAULT 0,
        enabled INTEGER NOT NULL DEFAULT 1,
        vibrate INTEGER NOT NULL DEFAULT 1,
        ringtone_uri TEXT NOT NULL DEFAULT '',
        generation INTEGER NOT NULL DEFAULT 1,
        next_at INTEGER,
        snooze_at INTEGER,
        created_at INTEGER NOT NULL
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS alarm_meta (
        id INTEGER PRIMARY KEY CHECK(id = 1),
        state_version INTEGER NOT NULL DEFAULT 0
      )
    ''');
    await db.insert('alarm_meta', <String, Object?>{
      'id': 1,
      'state_version': 0,
    }, conflictAlgorithm: ConflictAlgorithm.ignore);
    await db.execute('''
      CREATE TABLE IF NOT EXISTS alarm_events (
        event_key TEXT PRIMARY KEY,
        handled_at INTEGER NOT NULL
      )
    ''');
  }
}
// #endregion
