// ─────────────────────────────────────────────────────────────
// 文件：lib/features/checkin/checkin_repository.dart
// 职责：签到项目/历史/单次备注/分类的同事务快照、乐观版本校验与原子写入。
// 对外入口：CheckinItem、CheckinRecord、CheckinEntry、CheckinDataSnapshot、CheckinRepository。
// 取舍：数据库结构只由 database 迁移；读写错误交给界面提示，不伪装成功。
//       时刻存毫秒戳，签到日期存严格日期键；归档保留记录，永久删除才删两表。
//       App 包名与名称只作跳转配置，打开 App 不写签到记录，也不影响网址入口。
// ─────────────────────────────────────────────────────────────

import 'package:sqflite/sqflite.dart';

import '../../platform/sqlite_batch_rows.dart';
import 'checkin_database.dart';
import 'checkin_domain.dart';
import 'checkin_goal_domain.dart';

// #region 不可变数据模型
/// 单个签到项目，默认每日、未置顶、未归档、无提醒，兼容旧版构造入口。
class CheckinItem {
  /// 配置和标识只读；编辑完成后由仓库重新加载，避免界面悄悄修改快照。
  const CheckinItem({
    required this.id,
    required this.name,
    required this.createdAt,
    this.url,
    this.appPackage,
    this.appName,
    this.isPinned = false,
    this.isArchived = false,
    this.sortOrder = 0,
    this.schedule = const CheckinSchedule(),
    this.reminderMinutes,
    this.categoryId,
    this.revision = 0,
  });

  /// 数据库自增主键，跨排序与归档保持不变。
  final int id;

  /// 已去首尾空白的名称；名称允许重复，记录仍按主键隔离。
  final String name;

  /// 可选网址；仓库只清理空白，不依赖其他功能模块的跳转工具。
  final String? url;

  /// 从可启动 App 列表选择的包名，作为稳定目标；null 表示未配置 App 跳转。
  final String? appPackage;

  /// 选择时的 App 名称快照用于卡片展示，不靠重新查询列表才能读取项目。
  final String? appName;

  /// 是否配置目标 App；与网址互相独立，可以同时提供两种打开入口。
  bool get hasApp => appPackage != null && appPackage!.trim().isNotEmpty;

  /// 创建时刻用于统计起点；签到可以补到此日期之前。
  final DateTime createdAt;

  /// 置顶项目在对应归档视图中排在普通项目之前。
  final bool isPinned;

  /// 归档暂停签到与提醒，但保留全部历史，恢复后继续使用。
  final bool isArchived;

  /// 同一归档/置顶组内的排序权重；最后以主键确保顺序稳定。
  final int sortOrder;

  /// 当前周期用于重算全部历史，不保留周期版本。
  final CheckinSchedule schedule;

  /// 每天本地零点起的分钟数；null 关闭，非空范围为 0 至 1439。
  final int? reminderMinutes;

  /// 单层分类稳定身份；null 表示未分类，兼容旧模型与旧数据。
  final int? categoryId;

  /// 任一项目数据写入后递增；批量确认使用勾选时版本拒绝陈旧快照。
  final int revision;

  /// 是否提供网站跳转入口；空白网址视为普通项目。
  bool get isSite => url != null && url!.trim().isNotEmpty;

  /// 从当前或旧版列快照构造，新增列缺省值与迁移默认保持一致。
  factory CheckinItem.fromMap(Map<String, Object?> map) => CheckinItem(
    id: map['id'] as int,
    name: map['name'] as String,
    url: map['url'] as String?,
    appPackage: map['app_package'] as String?,
    appName: map['app_name'] as String?,
    createdAt: DateTime.fromMillisecondsSinceEpoch(map['created_at'] as int),
    isPinned: (map['is_pinned'] as int? ?? 0) != 0,
    isArchived: (map['is_archived'] as int? ?? 0) != 0,
    sortOrder: map['sort_order'] as int? ?? 0,
    schedule: CheckinSchedule(
      type: switch (map['schedule_type'] as String? ?? 'daily') {
        'daily' => CheckinScheduleType.daily,
        'weekdays' => CheckinScheduleType.weekdays,
        'weeklyCount' => CheckinScheduleType.weeklyCount,
        final value => throw FormatException('未知打卡周期：$value'),
      },
      weekdayMask: map['weekday_mask'] as int? ?? 127,
      weeklyTarget: map['weekly_target'] as int? ?? 3,
    ),
    reminderMinutes: map['reminder_minutes'] as int?,
    categoryId: map['category_id'] as int?,
    revision: map['revision'] as int? ?? 0,
  );
}

/// 一条真实签到记录；补签标记取写入时是否早于当天，不由查看历史时推断。
class CheckinRecord {
  /// 历史数据全部只读，保证月历与补签计数观察同一份快照。
  const CheckinRecord({
    required this.id,
    required this.itemId,
    required this.date,
    required this.isMakeup,
    required this.signedAt,
    this.note = '',
  });

  /// 记录自增主键；取消签到删除该记录，再签到会建立新记录。
  final int id;

  /// 所属项目主键，聚合读取时据此关联。
  final int itemId;

  /// 严格 yyyy-MM-dd 签到日期键，不含时区和时分秒。
  final String date;

  /// 写入时是否为补签，正常当天签到以后查看仍为 false。
  final bool isMakeup;

  /// 实际写入时刻，与被补签的日历日期分开保存。
  final DateTime signedAt;

  /// 本次签到的独立纯文本备注；旧数据为空，不影响日期集合或补签统计。
  final String note;

  /// 仅替换已提交备注的展示值，保留记录身份、签到日期、原始时刻及补签标记。
  CheckinRecord withNote(String value) => CheckinRecord(
    id: id,
    itemId: itemId,
    date: date,
    isMakeup: isMakeup,
    signedAt: signedAt,
    note: value,
  );

  /// 从数据库原始记录恢复标记和时刻，不依据今天重写历史语义。
  factory CheckinRecord.fromMap(Map<String, Object?> map) => CheckinRecord(
    id: map['id'] as int,
    itemId: map['item_id'] as int,
    date: map['date'] as String,
    isMakeup: (map['is_makeup'] as int) != 0,
    signedAt: DateTime.fromMillisecondsSinceEpoch(map['signed_at'] as int),
    note: map['note'] as String? ?? '',
  );
}

/// 一个项目及其全部记录的不可变聚合，列表一次加载而非逐项目查询。
class CheckinEntry {
  /// 防御性复制记录集合，调用方若要排序必须先复制，不污染其他界面。
  CheckinEntry({required this.item, required List<CheckinRecord> records})
    : records = List<CheckinRecord>.unmodifiable(records);

  /// 同一数据库读事务取得的项目配置。
  final CheckinItem item;

  /// 全部记录，包含真实补签标记，按日期和主键升序。
  final List<CheckinRecord> records;

  /// 提供纯统计所需的只读日期集合，避免界面改集合却未同步数据库。
  Set<String> get dates =>
      Set<String>.unmodifiable(records.map((record) => record.date));
}
// #endregion

/// 分类与项目/历史的同事务快照，页面不会看到删除分类前后的混合状态。
class CheckinDataSnapshot {
  /// 所有集合防御性复制，防止确认期间通过外部列表改变已读事实。
  CheckinDataSnapshot({
    required List<CheckinEntry> entries,
    required List<CheckinCategory> categories,
  }) : entries = List<CheckinEntry>.unmodifiable(entries),
       categories = List<CheckinCategory>.unmodifiable(categories);

  /// 全量项目包含归档，供通知规划与分类删除后的重载统一使用。
  final List<CheckinEntry> entries;

  /// 分类只按稳定创建身份排列，重命名不会使项目归属漂移。
  final List<CheckinCategory> categories;
}

// #region 聚合读取
/// 项目和记录的静态访问入口；所有多步写入都在同一事务内完成。
class CheckinRepository {
  /// 静态入口不对外构造，保持模块私有连接的一致生命周期。
  CheckinRepository._();

  /// 项目列表统一排序；归档不过滤，由界面选择对应视图。
  static const String _itemOrder = 'is_pinned DESC, sort_order ASC, id ASC';

  /// 兼容旧聚合入口，数据仍来自包含分类的完整同事务快照。
  static Future<List<CheckinEntry>> loadEntries() async =>
      (await loadSnapshot()).entries;

  /// 用一个读事务读取分类、项目和记录，避免 N+1 查询及关联快照不一致。
  static Future<CheckinDataSnapshot> loadSnapshot() async {
    final db = await CheckinDatabase.instance();
    return db.transaction((transaction) async {
      // 把小表合在一次平台往返；可能很长的历史仍单独取，不放大一次消息的峰值。
      final Batch catalog = transaction.batch()
        ..query('items', orderBy: _itemOrder)
        ..query('categories', orderBy: 'id ASC');
      final List<Object?> data = await catalog.apply();
      final itemRows = sqliteBatchRows(data, 0);
      final categoryRows = sqliteBatchRows(data, 1);
      final recordRows = await transaction.query(
        'records',
        orderBy: 'item_id ASC, date ASC, id ASC',
      );
      final grouped = <int, List<CheckinRecord>>{};
      for (final row in recordRows) {
        final record = CheckinRecord.fromMap(row);
        grouped.putIfAbsent(record.itemId, () => <CheckinRecord>[]).add(record);
      }
      return CheckinDataSnapshot(
        categories: categoryRows.map(_categoryFromMap).toList(),
        entries: itemRows.map((row) {
          final item = CheckinItem.fromMap(row);
          return CheckinEntry(
            item: item,
            records: grouped[item.id] ?? <CheckinRecord>[],
          );
        }).toList(),
      );
    });
  }

  /// 保留旧版项目列表入口，顺序与聚合入口相同，并包括归档项目。
  static Future<List<CheckinItem>> listItems() async {
    final db = await CheckinDatabase.instance();
    final rows = await db.query('items', orderBy: _itemOrder);
    return List<CheckinItem>.unmodifiable(rows.map(CheckinItem.fromMap));
  }

  /// 读取指定项目全部记录；调用方自行筛月份，不把补签标记压成日期集合。
  static Future<List<CheckinRecord>> recordsForItem(int itemId) async {
    final db = await CheckinDatabase.instance();
    final rows = await db.query(
      'records',
      where: 'item_id = ?',
      whereArgs: <Object?>[itemId],
      orderBy: 'date ASC, id ASC',
    );
    return List<CheckinRecord>.unmodifiable(rows.map(CheckinRecord.fromMap));
  }

  /// 保留纯统计的日期集合入口，集合只读，界面需要修改时应先复制。
  static Future<Set<String>> signedDates(int itemId) async {
    final records = await recordsForItem(itemId);
    return Set<String>.unmodifiable(records.map((record) => record.date));
  }
  // #endregion

  // #region 数值目标与多次记录
  /// 时间日历只查询所选日真实记录，不复制记录，也不顺带调度通知。
  static Future<List<Map<String, Object?>>> calendarRecords(String date) async {
    parseDateKey(date);
    final db = await CheckinDatabase.instance();
    return db.transaction((txn) async {
      final signs = await txn.rawQuery(
        '''
        SELECT 'sign' AS kind, i.id AS owner_id, i.name, i.is_archived,
          r.note, r.is_makeup, 1 AS amount, '' AS unit
        FROM records r JOIN items i ON i.id = r.item_id WHERE r.date = ?
        ORDER BY i.id, r.id
      ''',
        [date],
      );
      final values = await txn.rawQuery(
        '''
        SELECT 'value' AS kind, g.id AS owner_id, g.name, g.is_archived,
          r.note, r.is_makeup, r.amount, g.unit
        FROM numeric_records r JOIN numeric_goals g ON g.id = r.goal_id WHERE r.date = ?
        ORDER BY g.id, r.id
      ''',
        [date],
      );
      return [...signs, ...values];
    });
  }

  /// 每个目标只读取自己的三个小值，未配置时不擅自代入默认份量。
  static Future<List<int>> quickValues(int goalId) async {
    final db = await CheckinDatabase.instance();
    final rows = await db.query(
      'numeric_goal_quick_values',
      where: 'goal_id = ?',
      whereArgs: [goalId],
      orderBy: 'slot',
    );
    return rows.map((row) => row['amount'] as int).toList(growable: false);
  }

  /// 一到三个正数值以千分之一单位整数保存，空输入不代表默认快捷记录。
  static Future<void> saveQuickValues(int goalId, List<int> amounts) async {
    final values = List<int>.unmodifiable(amounts);
    // 同一组不接受重复值或越界值，以免卡片出现含混的相同按钮。
    if (values.isEmpty ||
        values.length > 3 ||
        values.toSet().length != values.length ||
        values.any((value) => value <= 0 || value > maxNumericAmount)) {
      throw ArgumentError(
        '请设置1至3个不同的正数，最多3位小数，每个不超过${formatNumericAmount(maxNumericAmount)}',
      );
    }
    final db = await CheckinDatabase.instance();
    await db.transaction((txn) async {
      final goals = await txn.query(
        'numeric_goals',
        where: 'id = ?',
        whereArgs: [goalId],
      );
      // 删除或归档后的旧卡片不能继续配置新记录入口。
      if (goals.isEmpty || goals.single['is_archived'] == 1)
        throw StateError('目标已删除或归档，请刷新');
      await txn.delete(
        'numeric_goal_quick_values',
        where: 'goal_id = ?',
        whereArgs: [goalId],
      );
      // 顺序与用户填写顺序一致，整组替换在同一事务完成。
      for (int index = 0; index < values.length; index++) {
        await txn.insert('numeric_goal_quick_values', {
          'goal_id': goalId,
          'slot': index,
          'amount': values[index],
        });
      }
    });
  }

  /// 点一次只新增一笔；提交时取今天并复核配置，避免跨午夜或旧按钮记错。
  static Future<void> addQuickRecord(int goalId, int amount) async {
    final db = await CheckinDatabase.instance();
    await db.transaction((txn) async {
      final rows = await txn.rawQuery(
        '''
        SELECT g.id FROM numeric_goals g JOIN numeric_goal_quick_values q ON q.goal_id = g.id
        WHERE g.id = ? AND g.is_archived = 0 AND q.amount = ? LIMIT 1
      ''',
        [goalId, amount],
      );
      // 目标或按钮变化后必须重新读取，不把旧份量写入别的目标。
      if (rows.isEmpty) throw StateError('目标或快捷值已变化，请刷新');
      await txn.insert('numeric_records', {
        'goal_id': goalId,
        'date': dateKey(DateTime.now()),
        'amount': amount,
        'is_makeup': 0,
        'note': '',
      });
    });
  }

  /// 读取全部数值目标（含归档），界面据此展示进度与趋势。
  static Future<List<NumericGoal>> listGoals() async {
    final Database db = await CheckinDatabase.instance();
    return db.transaction((txn) async {
      final versions = await txn.query('numeric_goal_targets');
      final planRows = await txn.query(
        'numeric_goal_plans',
        orderBy: 'effective_date',
      );
      final plans = <int, List<NumericGoalPlan>>{};
      // 每个目标保留完整计划版本，未来周的配置不提前覆盖当前目标。
      for (final row in planRows) {
        plans
            .putIfAbsent(row['goal_id'] as int, () => [])
            .add(
              NumericGoalPlan(
                effectiveDate: row['effective_date'] as String,
                target: row['target'] as int,
                weekly: row['weekly'] == 1,
                weekdayMask: row['weekday_mask'] as int,
              ),
            );
      }
      final Map<int, Map<String, int>> histories = {};
      // 同一只读事务取得目标与生效历史，防止编辑中读到新旧混合口径。
      for (final row in versions) {
        histories.putIfAbsent(
          row['goal_id'] as int,
          () => {},
        )[row['effective_date'] as String] = row['target'] as int;
      }
      final List<Map<String, Object?>> rows = await txn.query(
        'numeric_goals',
        orderBy: 'id ASC',
      );
      return rows
          .map(
            (Map<String, Object?> row) => NumericGoal(
              id: row['id'] as int,
              name: row['name'] as String,
              unit: (row['unit'] as String?) ?? '',
              target: row['target'] as int,
              isArchived: row['is_archived'] == 1,
              targetHistory: Map<String, int>.unmodifiable(
                histories[row['id']] ?? {},
              ),
              plans: List.unmodifiable(plans[row['id']] ?? <NumericGoalPlan>[]),
            ),
          )
          .toList(growable: false);
    });
  }

  /// 读取数值记录；页面用纯层按目标/日期累加，不在这里聚合。
  static Future<List<NumericRecord>> listGoalRecords() async {
    final Database db = await CheckinDatabase.instance();
    final List<Map<String, Object?>> rows = await db.query(
      'numeric_records',
      orderBy: 'date DESC, id DESC',
    );
    return rows
        .map(
          (Map<String, Object?> row) => NumericRecord(
            id: row['id'] as int,
            goalId: row['goal_id'] as int,
            date: row['date'] as String,
            amount: row['amount'] as int,
            isMakeup: row['is_makeup'] == 1,
            note: (row['note'] as String?) ?? '',
          ),
        )
        .toList(growable: false);
  }

  /// 新增数值目标；名称和单位只 trim，目标值必须为正且在展示上限内。
  static Future<void> addGoal({
    required String name,
    required String unit,
    required int target,
    bool weekly = false,
    int weekdayMask = 127,
  }) async {
    final String trimmed = name.trim();
    // 空名称不能产生无法识别的数值目标，提交前明确拒绝。
    if (trimmed.isEmpty) throw ArgumentError('数值目标名称不能为空');
    // 目标值必须为正且在展示上限内，避免超标数值在界面上溢出。
    if (target <= 0 || target > maxNumericAmount) {
      throw ArgumentError(
        '目标值需在 0.001 至 ${formatNumericAmount(maxNumericAmount)} 之间',
      );
    }
    // 至少一个执行日，用途明确；周休息日仍允许记录和计入周累计。
    if (weekdayMask < 1 || weekdayMask > 127) throw ArgumentError('请至少选择一个执行日');
    final Database db = await CheckinDatabase.instance();
    // 新目标与历史基线一起创建，任何失败都不留下缺失口径的定义。
    await db.transaction((txn) async {
      final int id = await txn.insert('numeric_goals', <String, Object?>{
        'name': trimmed,
        'unit': unit.trim(),
        'target': target,
        'is_archived': 0,
      });
      await txn.insert('numeric_goal_targets', <String, Object?>{
        'goal_id': id,
        'effective_date': '0001-01-01',
        'target': target,
      });
      await txn.insert('numeric_goal_plans', {
        'goal_id': id,
        'effective_date': dateKey(DateTime.now()),
        'target': target,
        'weekly': weekly ? 1 : 0,
        'weekday_mask': weekdayMask,
      });
    });
  }

  /// 兼容旧调用入口，量值修改也遵守新规则从下周一生效，沿用当时周期和执行日。
  static Future<void> updateGoalTarget(int id, int target) async {
    final goals = await listGoals();
    final goal = goals.where((goal) => goal.id == id).firstOrNull;
    // 目标已删除时拒绝旧量值修改，不以同名新目标代替。
    if (goal == null) throw StateError('目标已不存在，请刷新');
    final plan = goal.planAt(nextNumericPlanMonday(DateTime.now()));
    await updateGoalPlan(
      id,
      target: target,
      weekly: plan.weekly,
      weekdayMask: plan.weekdayMask,
    );
  }

  /// 周期/量值/执行日一次提交为下周版本，同生效日再改只替换未开始的新计划。
  static Future<void> updateGoalPlan(
    int id, {
    required int target,
    required bool weekly,
    required int weekdayMask,
  }) async {
    // 仓库再次验证量值和星期掩码，防止绕过表单写入非法计划。
    if (target <= 0 ||
        target > maxNumericAmount ||
        weekdayMask < 1 ||
        weekdayMask > 127)
      throw ArgumentError('目标量或执行日无效');
    final effective = nextNumericPlanMonday(DateTime.now());
    final db = await CheckinDatabase.instance();
    await db.transaction((txn) async {
      final rows = await txn.query(
        'numeric_goals',
        columns: ['id'],
        where: 'id = ?',
        whereArgs: [id],
      );
      // 不复活删除的目标，也不移动已有数值记录或目标历史。
      if (rows.length != 1) throw StateError('目标已不存在，请刷新');
      await txn.insert('numeric_goal_plans', {
        'goal_id': id,
        'effective_date': effective,
        'target': target,
        'weekly': weekly ? 1 : 0,
        'weekday_mask': weekdayMask,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    });
  }

  /// 修改所选单条记录；按目标和记录身份约束，不重建或移动到其他目标。
  static Future<void> updateGoalRecord({
    required int id,
    required int goalId,
    required String date,
    required int amount,
    required bool isMakeup,
    required String note,
  }) async {
    parseDateKey(date);
    // 日期由用户指定，未来日拒绝；编辑归档记录也不代表重新启用目标。
    if (date.compareTo(dateKey(DateTime.now())) > 0)
      throw ArgumentError('不能记录未来日期');
    // 仓库再次校验记录数值，防止绕过界面校验写入异常值。
    if (amount <= 0 || amount > maxNumericAmount)
      throw ArgumentError(
        '数值需在 0.001 至 ${formatNumericAmount(maxNumericAmount)} 之间',
      );
    final db = await CheckinDatabase.instance();
    final changed = await db.update(
      'numeric_records',
      <String, Object?>{
        'date': date,
        'amount': amount,
        'is_makeup': isMakeup ? 1 : 0,
        'note': note.trim(),
      },
      where: 'id = ? AND goal_id = ?',
      whereArgs: <Object?>[id, goalId],
    );
    // 过期编辑不能默认为成功，也不能误改同日其他记录。
    if (changed != 1) throw StateError('记录已不存在，请返回刷新');
  }

  /// 归档/恢复目标；历史记录保持可读，不清空也不改数值。
  static Future<void> setGoalArchived(int id, bool archived) async {
    final Database db = await CheckinDatabase.instance();
    final int changed = await db.update(
      'numeric_goals',
      <String, Object?>{'is_archived': archived ? 1 : 0},
      where: 'id = ?',
      whereArgs: <Object?>[id],
    );
    // 过期界面不能把已删除目标当成仍存在。
    if (changed != 1) throw StateError('数值目标已不存在，请刷新');
  }

  /// 增加一条数值记录；同一目标同一天不覆盖旧记录，直接追加。
  static Future<void> addGoalRecord({
    required int goalId,
    required String date,
    required int amount,
    required bool isMakeup,
    required String note,
  }) async {
    // 单条记录也要限制，防止多次累加后总数超出可展示范围。
    if (amount <= 0 || amount > maxNumericAmount) {
      throw ArgumentError(
        '单次数值需在 0.001 至 ${formatNumericAmount(maxNumericAmount)} 之间',
      );
    }
    // 严格日期校验由 domain 的 parseDateKey 完成，非法日期不写库。
    parseDateKey(date);
    final DateTime day = DateTime.utc(
      int.parse(date.substring(0, 4)),
      int.parse(date.substring(5, 7)),
      int.parse(date.substring(8, 10)),
    );
    // 日期年份必须在支持范围内，拒绝归一化后无法可靠展示的历史日期。
    if (day.year < 1 || day.year > 9999) throw ArgumentError('日期超出支持范围');
    final Database db = await CheckinDatabase.instance();
    // 事务内确认目标仍存在，已归档目标不再接受新记录。
    await db.transaction((Transaction txn) async {
      final List<Map<String, Object?>> rows = await txn.query(
        'numeric_goals',
        columns: <String>['is_archived'],
        where: 'id = ?',
        whereArgs: <Object?>[goalId],
        limit: 1,
      );
      // 事务内复核目标仍存在，避免旧快捷卡片给已删除目标新增孤立记录。
      if (rows.isEmpty) throw StateError('数值目标已不存在，请刷新');
      // 归档目标不再接受新记录，但历史仍完整保留可查看。
      if (rows.first['is_archived'] == 1) {
        throw StateError('已归档目标不能新增记录，请先恢复');
      }
      await txn.insert('numeric_records', <String, Object?>{
        'goal_id': goalId,
        'date': date,
        'amount': amount,
        'is_makeup': isMakeup ? 1 : 0,
        'note': note.trim(),
      });
    });
  }

  /// 按目标与记录双重身份删除误填；过期快照报错，不误删其他目标或假报成功。
  static Future<void> deleteGoalRecord(int id, {required int goalId}) async {
    // 页面传入的身份必须有效，不能用无效条件执行范围不明的删除。
    if (id <= 0 || goalId <= 0) {
      throw ArgumentError('数值记录身份无效，请刷新');
    }
    final Database db = await CheckinDatabase.instance();
    final int changed = await db.delete(
      'numeric_records',
      where: 'id = ? AND goal_id = ?',
      whereArgs: <Object?>[id, goalId],
    );
    // 已被删除或不属于所选目标时不视为成功，避免界面隐去仍需核对的数据。
    if (changed != 1) throw StateError('数值记录已不存在或不属于该目标，请返回刷新');
  }

  /// 永久删除数值目标及它的全部数值记录；原打卡项目和记录不受影响。
  static Future<void> deleteGoal(int id) async {
    final Database db = await CheckinDatabase.instance();
    // 目标和它的记录必须同一事务提交，避免留下无主记录。
    await db.transaction((Transaction txn) async {
      final List<Map<String, Object?>> rows = await txn.query(
        'numeric_goals',
        columns: <String>['id'],
        where: 'id = ?',
        whereArgs: <Object?>[id],
        limit: 1,
      );
      // 已不存在的目标必须明确报错，避免过期列表误报删除成功。
      if (rows.isEmpty) throw StateError('数值目标已不存在，请刷新');
      // 只按 goal_id 清理本目标的记录，不触碰其他目标或原打卡数据。
      await txn.delete(
        'numeric_goal_quick_values',
        where: 'goal_id = ?',
        whereArgs: [id],
      );
      await txn.delete(
        'numeric_records',
        where: 'goal_id = ?',
        whereArgs: <Object?>[id],
      );
      // 生效历史与目标一起删除，不留下无主版本影响后续新增目标。
      await txn.delete(
        'numeric_goal_plans',
        where: 'goal_id = ?',
        whereArgs: [id],
      );
      await txn.delete(
        'numeric_goal_targets',
        where: 'goal_id = ?',
        whereArgs: <Object?>[id],
      );
      final int changed = await txn.delete(
        'numeric_goals',
        where: 'id = ?',
        whereArgs: <Object?>[id],
      );
      // 事务内目标应恰好删除一行，否则抛错让整笔删除回滚。
      if (changed != 1) throw StateError('数值目标删除失败，请重试');
    });
  }
  // #endregion

  // #region 项目编辑与管理
  /// 创建未归档普通项目并追加到组尾，名称可重复，但空名称和非法配置拒绝写入。
  static Future<CheckinItem> addItem(
    String name, {
    String? url,
    CheckinSchedule schedule = const CheckinSchedule(),
    int? reminderMinutes,
    String? appPackage,
    String? appName,
    int? categoryId,
  }) async {
    // 先把入参归一化成可写库的一行（去空白、校验 URL 与提醒时间等）。
    final values = _editValues(
      name,
      url,
      schedule,
      reminderMinutes,
      appPackage,
      appName,
    );
    final db = await CheckinDatabase.instance();
    return db.transaction((transaction) async {
      // 分类必须存在；传入无效 ID 直接拒绝，不写一条指向空分类的记录。
      await _requireCategory(transaction, categoryId);
      final now = DateTime.now();
      // 新项目追加到「未置顶、未归档」组的末尾。
      final order = await _nextOrder(
        transaction,
        pinned: false,
        archived: false,
      );
      // 初始状态：未置顶、未归档、版本号 0（乐观并发从 0 起步）。
      final row = <String, Object?>{
        ...values,
        'created_at': now.millisecondsSinceEpoch,
        'is_pinned': 0,
        'is_archived': 0,
        'sort_order': order,
        'category_id': categoryId,
        'revision': 0,
      };
      final id = await transaction.insert('items', row);
      // 返回带数据库 id 的完整对象，调用方不需要再查一次。
      return CheckinItem.fromMap(<String, Object?>{...row, 'id': id});
    });
  }

  /// 编辑配置并校验可选旧版本；旧调用不传分类时保留归属，updateCategory 可显式移未分类。
  static Future<void> updateItem(
    int itemId, {
    required String name,
    String? url,
    required CheckinSchedule schedule,
    int? reminderMinutes,
    String? appPackage,
    String? appName,
    int? categoryId,
    bool updateCategory = false,
    int? expectedRevision,
  }) async {
    final values = _editValues(
      name,
      url,
      schedule,
      reminderMinutes,
      appPackage,
      appName,
    );
    final db = await CheckinDatabase.instance();
    await db.transaction((transaction) async {
      final item = await _requireItem(transaction, itemId);
      _checkRevision(item, expectedRevision);
      if (updateCategory || categoryId != null) {
        await _requireCategory(transaction, categoryId);
        values['category_id'] = categoryId;
      }
      values['revision'] = item.revision + 1;
      await transaction.update(
        'items',
        values,
        where: 'id = ?',
        whereArgs: <Object?>[itemId],
      );
    });
  }

  /// 置顶或取消置顶后追加到目标组尾，保留该组其他项目的用户顺序。
  static Future<void> setPinned(
    int itemId,
    bool pinned, {
    int? expectedRevision,
  }) => _moveGroup(itemId, pinned: pinned, expectedRevision: expectedRevision);

  /// 归档/恢复只移动项目，不删除历史；归档项目的签到写入口会拒绝操作。
  static Future<void> setArchived(
    int itemId,
    bool archived, {
    int? expectedRevision,
  }) => _moveGroup(
    itemId,
    archived: archived,
    expectedRevision: expectedRevision,
  );

  /// 同组拖动重排：验证重复、存在与分组；子集重排保留未传项目相对位置。
  static Future<void> reorderItems(List<int> orderedIds) async {
    // 先复制，避免异步等待期间 UI 改动原列表影响事务实际排序。
    final requested = List<int>.of(orderedIds);
    if (requested.isEmpty) return;
    final requestedSet = requested.toSet();
    if (requestedSet.length != requested.length) {
      // 排序清单里出现重复 ID 说明调用方数据异常，写下去会破坏顺序的唯一性。
      throw ArgumentError('排序项目不能重复');
    }
    final db = await CheckinDatabase.instance();
    await db.transaction((transaction) async {
      final rows = await transaction.query('items', orderBy: _itemOrder);
      final items = rows.map(CheckinItem.fromMap).toList();
      final byId = <int, CheckinItem>{for (final item in items) item.id: item};
      for (final id in requested) {
        // 先核对每个 ID 都还在库里；少一个就整批拒绝，避免部分排序。
        if (!byId.containsKey(id)) throw StateError('排序项目不存在，请刷新后重试');
      }
      final first = byId[requested.first]!;
      for (final id in requested) {
        // 只允许同组排序：跨置顶或跨归档组调序会破坏分组语义。
        final item = byId[id]!;
        if (item.isPinned != first.isPinned ||
            item.isArchived != first.isArchived) {
          throw ArgumentError('只能在同一归档及置顶组内排序');
        }
      }
      final group = items
          .where(
            (item) =>
                item.isPinned == first.isPinned &&
                item.isArchived == first.isArchived,
          )
          .map((item) => item.id)
          .toList();
      // 仅替换被传入项目占据的槽位，过滤后的拖动不会挤走其他未展示项目。
      var next = 0;
      for (var index = 0; index < group.length; index++) {
        if (requestedSet.contains(group[index])) {
          group[index] = requested[next++];
        }
      }
      for (var index = 0; index < group.length; index++) {
        await transaction.update(
          'items',
          <String, Object?>{
            'sort_order': index,
            'revision': byId[group[index]]!.revision + 1,
          },
          where: 'id = ?',
          whereArgs: <Object?>[group[index]],
        );
      }
    });
  }

  /// 永久删除在一个事务内移除两表，失败时整体回滚，不留下孤儿记录。
  static Future<void> deleteItem(int itemId, {int? expectedRevision}) async {
    final db = await CheckinDatabase.instance();
    await db.transaction((transaction) async {
      final item = await _requireItem(transaction, itemId);
      _checkRevision(item, expectedRevision);
      await transaction.delete(
        'records',
        where: 'item_id = ?',
        whereArgs: <Object?>[itemId],
      );
      await transaction.delete(
        'items',
        where: 'id = ?',
        whereArgs: <Object?>[itemId],
      );
    });
  }
  // #endregion

  // #region 分类与批量原子管理
  /// 新建单层分类先 trim，再在同一事务复核同名；数据库唯一约束兜底，不改变项目归属。
  static Future<CheckinCategory> addCategory(String name) async {
    final cleanName = normalizeCheckinCategoryName(name);
    final db = await CheckinDatabase.instance();
    try {
      return await db.transaction((transaction) async {
        await _requireUniqueCategoryName(transaction, cleanName);
        final id = await transaction.insert('categories', <String, Object?>{
          'name': cleanName,
          'revision': 0,
        });
        return CheckinCategory(id: id, name: cleanName);
      });
    } on DatabaseException catch (error) {
      // 唯一兜底冲突仍给用户明确的同名反馈，绝不 replace 或静默合并另一个分类。
      if (error.isUniqueConstraintError()) {
        throw _duplicateCategoryName(cleanName);
      }
      rethrow;
    }
  }

  /// 重命名在事务内校验身份、版本和 trim 后同名；排除自身，保留原名合法且历史不变。
  static Future<void> renameCategory(
    CheckinCategory category,
    String name,
  ) async {
    final cleanName = normalizeCheckinCategoryName(name);
    final db = await CheckinDatabase.instance();
    try {
      await db.transaction((transaction) async {
        await _requireCategory(
          transaction,
          category.id,
          expectedRevision: category.revision,
        );
        await _requireUniqueCategoryName(
          transaction,
          cleanName,
          excludingId: category.id,
        );
        await transaction.update(
          'categories',
          <String, Object?>{
            'name': cleanName,
            'revision': category.revision + 1,
          },
          where: 'id = ?',
          whereArgs: <Object?>[category.id],
        );
      });
    } on DatabaseException catch (error) {
      // 数据库兜底与前置校验使用同一错误文案；失败回滚，名称表单会保留原输入。
      if (error.isUniqueConstraintError()) {
        throw _duplicateCategoryName(cleanName);
      }
      rethrow;
    }
  }

  /// 删除分类在一个事务把活跃和归档项目移未分类，保留设置、置顶、排序和全部记录。
  static Future<void> deleteCategory(CheckinCategory category) async {
    final db = await CheckinDatabase.instance();
    await db.transaction((transaction) async {
      await _requireCategory(
        transaction,
        category.id,
        expectedRevision: category.revision,
      );
      // 分类关系由本模块维护；不使用外键级联，不删除或重建任何签到历史。
      await transaction.rawUpdate(
        'UPDATE items SET category_id = NULL, revision = revision + 1 WHERE category_id = ?',
        <Object?>[category.id],
      );
      await transaction.delete(
        'categories',
        where: 'id = ?',
        whereArgs: <Object?>[category.id],
      );
    });
  }

  /// 批量分类移动先校验完整选择快照和目标身份，再原子更新；null 显式移未分类。
  static Future<void> moveItemsToCategory(
    CheckinSelectionSnapshot selection,
    int? categoryId, {
    int? expectedCategoryRevision,
  }) async {
    final db = await CheckinDatabase.instance();
    await db.transaction((transaction) async {
      final items = await _requireSelection(transaction, selection);
      await _requireCategory(
        transaction,
        categoryId,
        expectedRevision: expectedCategoryRevision,
      );
      for (final item in items) {
        if (item.categoryId == categoryId) continue;
        await transaction.update(
          'items',
          <String, Object?>{
            'category_id': categoryId,
            'revision': item.revision + 1,
          },
          where: 'id = ?',
          whereArgs: <Object?>[item.id],
        );
      }
    });
  }

  /// 批量归档/恢复保留置顶和配置，每个原置顶组按当前顺序追加目标组尾；失败整体回滚。
  static Future<void> setItemsArchived(
    CheckinSelectionSnapshot selection,
    bool archived,
  ) async {
    final db = await CheckinDatabase.instance();
    await db.transaction((transaction) async {
      final items = await _requireSelection(transaction, selection);
      // 活跃页只能归档、归档页只能恢复；旧快照状态冲突不可偷偷扩大或部分执行。
      if (items.any((item) => item.isArchived == archived)) {
        throw StateError('项目归档状态已改变，请刷新后重新选择');
      }
      items.sort((first, second) {
        final order = first.sortOrder.compareTo(second.sortOrder);
        return order != 0 ? order : first.id.compareTo(second.id);
      });
      final nextOrders = <bool, int>{};
      for (final item in items) {
        final order =
            nextOrders[item.isPinned] ??
            await _nextOrder(
              transaction,
              pinned: item.isPinned,
              archived: archived,
            );
        nextOrders[item.isPinned] = order + 1;
        await transaction.update(
          'items',
          <String, Object?>{
            'is_archived': archived ? 1 : 0,
            'sort_order': order,
            'revision': item.revision + 1,
          },
          where: 'id = ?',
          whereArgs: <Object?>[item.id],
        );
      }
    });
  }

  /// 完整验证后才返回项目；逐 ID 查询避免 SQLite 参数上限及筛选集合替代真实选区。
  static Future<List<CheckinItem>> _requireSelection(
    DatabaseExecutor transaction,
    CheckinSelectionSnapshot selection,
  ) async {
    final items = <CheckinItem>[];
    for (final entry in selection.revisions.entries) {
      // 批量操作前逐项校验版本号，任一项被改过就整批拒绝，防止覆盖较新的修改。
      final item = await _requireItem(transaction, entry.key);
      _checkRevision(item, entry.value);
      items.add(item);
    }
    return items;
  }

  /// 同一版本校验贯穿单项编辑及批量管理，不容许确认期间覆写新配置。
  static void _checkRevision(CheckinItem item, int? expectedRevision) {
    if (expectedRevision != null && item.revision != expectedRevision) {
      throw StateError('「${item.name}」已改变，请刷新后重试；本次未写入');
    }
  }

  /// 在当前写事务中复核已归一名称，排除当前分类身份以允许用户保留自己的原名。
  static Future<void> _requireUniqueCategoryName(
    DatabaseExecutor transaction,
    String name, {
    int? excludingId,
  }) async {
    final rows = await transaction.query(
      'categories',
      columns: <String>['id'],
      where: excludingId == null ? 'name = ?' : 'name = ? AND id != ?',
      whereArgs: <Object?>[name, ?excludingId],
      limit: 1,
    );
    if (rows.isNotEmpty) throw _duplicateCategoryName(name);
  }

  /// 校验与数据库唯一兜底共享文案，不把同名失败伪装成保存成功或自动更名。
  static ArgumentError _duplicateCategoryName(String name) =>
      ArgumentError('已存在同名打卡分类「$name」，请使用其他名称');

  /// 分类关联写入前查存在与可选版本，删除或重命名后的旧目标不会默默替换。
  static Future<void> _requireCategory(
    DatabaseExecutor transaction,
    int? categoryId, {
    int? expectedRevision,
  }) async {
    if (categoryId == null) return;
    final rows = await transaction.query(
      'categories',
      where: 'id = ?',
      whereArgs: <Object?>[categoryId],
      limit: 1,
    );
    if (rows.isEmpty) throw StateError('分类已删除，请刷新后重新选择');
    final category = _categoryFromMap(rows.first);
    if (expectedRevision != null && category.revision != expectedRevision) {
      // 版本不匹配说明分类在别处被改名/删除过，拒绝写入避免覆盖新状态。
      throw StateError('分类已改变，请刷新后重新选择');
    }
  }

  /// 私有数据库映射不放进纯领域，使分类模型无需依赖 SQLite 或 IO。
  static CheckinCategory _categoryFromMap(Map<String, Object?> row) =>
      CheckinCategory(
        id: row['id'] as int,
        name: row['name'] as String,
        revision: row['revision'] as int? ?? 0,
      );
  // #endregion

  // #region 单次备注事务
  /// 只写已存在记录的备注；按稳定记录 ID 定位，取消后再签的新记录不会被旧表单误改。
  /// 在事务内复核归档与原备注，拒绝覆盖并发编辑；不改日期、时刻或补签标记。
  static Future<void> updateRecordNote({
    required int itemId,
    required int recordId,
    required String note,
    required String expectedNote,
  }) async {
    final value = validateCheckinRecordNote(note);
    final db = await CheckinDatabase.instance();
    await db.transaction((transaction) async {
      final item = await _requireItem(transaction, itemId);
      if (item.isArchived) throw StateError('归档项目不能编辑备注，请先恢复');
      final rows = await transaction.query(
        'records',
        columns: <String>['note'],
        where: 'id = ? AND item_id = ?',
        whereArgs: <Object?>[recordId, itemId],
        limit: 1,
      );
      if (rows.isEmpty) throw StateError('这次打卡已不存在，请返回后刷新');
      final current = rows.first['note'] as String? ?? '';
      if (current != expectedNote) {
        // 备注在读取后被别的页面改过；不基于过期内容覆盖，提示用户刷新再编辑。
        throw StateError('备注已被其他页面修改，请返回后刷新再编辑');
      }
      if (current == value) return;
      await transaction.update(
        'records',
        <String, Object?>{'note': value},
        where: 'id = ? AND item_id = ?',
        whereArgs: <Object?>[recordId, itemId],
      );
      // 记录备注也是项目数据修改，提升版本使确认中的批量操作不能忽略新变更。
      await transaction.update(
        'items',
        <String, Object?>{'revision': item.revision + 1},
        where: 'id = ?',
        whereArgs: <Object?>[itemId],
      );
    });
  }
  // #endregion

  // #region 签到事务
  /// 切换签到并返回最新状态；存在/归档/严格日期/未来校验与查询写入处于同一事务。
  static Future<bool> toggleSign(int itemId, String key) async {
    final requestedDay = parseDateKey(key);
    final db = await CheckinDatabase.instance();
    return db.transaction((transaction) async {
      final item = await _requireItem(transaction, itemId);
      if (item.isArchived) throw StateError('归档项目不能打卡，请先恢复');
      final existing = await transaction.query(
        'records',
        columns: <String>['id'],
        where: 'item_id = ? AND date = ?',
        whereArgs: <Object?>[itemId, key],
        limit: 1,
      );
      // 查询完成后紧邻写入取时钟，避免等待查询期间跨午夜误标补签。
      final now = DateTime.now();
      final actualDay = DateTime.utc(now.year, now.month, now.day);
      if (requestedDay.isAfter(actualDay)) {
        throw ArgumentError('不能打卡未来日期');
      }
      // 记录变更也提升项目版本，批量确认期间的其他编辑或签到不会被旧快照忽略。
      await transaction.update(
        'items',
        <String, Object?>{'revision': item.revision + 1},
        where: 'id = ?',
        whereArgs: <Object?>[itemId],
      );
      if (existing.isNotEmpty) {
        await transaction.delete(
          'records',
          where: 'id = ?',
          whereArgs: <Object?>[existing.first['id']],
        );
        return false;
      }
      // 不用 replace：唯一约束或其他失败必须显式抛出，而非覆盖历史记录。
      await transaction.insert('records', <String, Object?>{
        'item_id': itemId,
        'date': key,
        'is_makeup': requestedDay.isBefore(actualDay) ? 1 : 0,
        'signed_at': now.millisecondsSinceEpoch,
      });
      return true;
    });
  }
  // #endregion

  // #region 写入校验与组移动
  /// 统一编辑入口校验，保证新增/修改采用相同的空白归一和合法范围。
  static Map<String, Object?> _editValues(
    String name,
    String? url,
    CheckinSchedule schedule,
    int? reminderMinutes,
    String? appPackage,
    String? appName,
  ) {
    final cleanName = name.trim();
    if (cleanName.isEmpty) throw ArgumentError('打卡项目名称不能为空');
    if (schedule.weekdayMask < 1 ||
        schedule.weekdayMask > 127 ||
        schedule.weeklyTarget < 1 ||
        schedule.weeklyTarget > 7) {
      throw ArgumentError('周期须至少选择一天，且周目标须为 1 至 7 次');
    }
    if (reminderMinutes != null &&
        (reminderMinutes < 0 || reminderMinutes > 1439)) {
      throw ArgumentError('提醒时间必须在 0 至 1439 分钟之间');
    }
    final cleanUrl = url?.trim();
    final cleanPackage = appPackage?.trim();
    final hasApp = cleanPackage != null && cleanPackage.isNotEmpty;
    // 包名只描述已选启动目标，不接收 URI/Scheme，避免把普通 App 跳转变成深链执行。
    if (hasApp &&
        !RegExp(r'^[A-Za-z0-9_]+(?:\.[A-Za-z0-9_]+)*$')
            .hasMatch(cleanPackage)) {
      throw ArgumentError('目标 App 包名无效，请重新选择 App');
    }
    final cleanAppName = appName?.trim();
    return <String, Object?>{
      'name': cleanName,
      'url': cleanUrl == null || cleanUrl.isEmpty ? null : cleanUrl,
      'app_package': hasApp ? cleanPackage : null,
      // 清除目标时同步清名称；没有名称时回退包名，不残留上一次选中的 App 标签。
      'app_name': hasApp
          ? (cleanAppName == null || cleanAppName.isEmpty
                ? cleanPackage
                : cleanAppName)
          : null,
      'schedule_type': schedule.type.name,
      'weekday_mask': schedule.weekdayMask,
      'weekly_target': schedule.weeklyTarget,
      'reminder_minutes': reminderMinutes,
    };
  }

  /// 所有项目写入口都拒绝已删除的旧快照，供界面提示用户刷新。
  static Future<CheckinItem> _requireItem(
    DatabaseExecutor transaction,
    int itemId,
  ) async {
    final rows = await transaction.query(
      'items',
      where: 'id = ?',
      whereArgs: <Object?>[itemId],
      limit: 1,
    );
    if (rows.isEmpty) throw StateError('打卡项目不存在，请刷新后重试');
    return CheckinItem.fromMap(rows.first);
  }

  /// 在事务中读取目标组尾权重，新增和组移动不会并发取得同一个位置。
  static Future<int> _nextOrder(
    DatabaseExecutor transaction, {
    required bool pinned,
    required bool archived,
  }) async {
    final rows = await transaction.rawQuery(
      'SELECT COALESCE(MAX(sort_order), -1) + 1 AS next_order '
      'FROM items WHERE is_pinned = ? AND is_archived = ?',
      <Object?>[pinned ? 1 : 0, archived ? 1 : 0],
    );
    return rows.first['next_order'] as int;
  }

  /// 保留未修改的分组维度；未发生移动时不重排，重复操作不会改变现有顺序。
  static Future<void> _moveGroup(
    int itemId, {
    bool? pinned,
    bool? archived,
    int? expectedRevision,
  }) async {
    final db = await CheckinDatabase.instance();
    await db.transaction((transaction) async {
      final item = await _requireItem(transaction, itemId);
      _checkRevision(item, expectedRevision);
      final nextPinned = pinned ?? item.isPinned;
      final nextArchived = archived ?? item.isArchived;
      if (nextPinned == item.isPinned && nextArchived == item.isArchived) {
        return;
      }
      final order = await _nextOrder(
        transaction,
        pinned: nextPinned,
        archived: nextArchived,
      );
      await transaction.update(
        'items',
        <String, Object?>{
          'is_pinned': nextPinned ? 1 : 0,
          'is_archived': nextArchived ? 1 : 0,
          'sort_order': order,
          'revision': item.revision + 1,
        },
        where: 'id = ?',
        whereArgs: <Object?>[itemId],
      );
    });
  }
  // #endregion
}
