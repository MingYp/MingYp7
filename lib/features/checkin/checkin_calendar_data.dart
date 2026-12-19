// 职责：按可见月份或年份读取原始记忆投影；入口CheckinCalendarData。
// 取舍：SQL仅聚合日期窗口，保留已归档项目历史，不创建统计库或触发提醒。
import 'checkin_database.dart';
import 'checkin_domain.dart';
import 'checkin_calendar_domain.dart';
import 'day_memory_domain.dart';

/// 年度筛选和计数同一事务读取，项目重命名或删除不会混用新旧快照。
class CheckinYearSnapshot {
  /// 防御性冻结投影，只在下一次明确刷新时替换。
  CheckinYearSnapshot(this.projects, this.counts);
  final List<({int id, String name, bool archived})> projects;
  final Map<DateTime, int> counts;
}

/// 只读投影使用所属模块连接，时间日历不能另开记忆业务连接。
class CheckinCalendarData {
  /// 静态接口不持有页面筛选和数据库连接的第二份生命周期。
  CheckinCalendarData._();

  /// 月历仅按范围分组事实，周年定义通过既有规则映射到该月真实日期。
  static Future<Map<DateTime, MemoryDayCounts>> month(DateTime month) async {
    final first = DateTime.utc(month.year, month.month);
    final last = DateTime.utc(month.year, month.month + 1, 0);
    final db = await CheckinDatabase.instance();
    return db.transaction((txn) async {
      final signs = await txn.rawQuery(
        '''
        SELECT r.date, COUNT(*) AS total FROM records r
        JOIN items i ON i.id = r.item_id WHERE r.date BETWEEN ? AND ? GROUP BY r.date
      ''',
        [dateKey(first), dateKey(last)],
      );
      final values = await txn.rawQuery(
        '''
        SELECT r.date, COUNT(*) AS total FROM numeric_records r
        JOIN numeric_goals g ON g.id = r.goal_id WHERE r.date BETWEEN ? AND ? GROUP BY r.date
      ''',
        [dateKey(first), dateKey(last)],
      );
      final events = (await txn.query('day_memories'))
          .map(DayMemory.fromRow)
          .toList();
      final signCounts = {
        // SQL已按日聚合，保留真实打卡笔数供图例和读屏一致使用。
        for (final row in signs) row['date'] as String: row['total'] as int,
      };
      final valueCounts = {
        // 数值每笔记录单独计数，不把一天多笔合并成一次打卡。
        for (final row in values) row['date'] as String: row['total'] as int,
      };
      final result = <DateTime, MemoryDayCounts>{};
      // 每个实际公历日独立投影，空日保留零计数而不伪造记录。
      for (int index = 1; index <= last.day; index++) {
        final day = DateTime.utc(first.year, first.month, index);
        result[day] = MemoryDayCounts(
          signs: signCounts[dateKey(day)] ?? 0,
          values: valueCounts[dateKey(day)] ?? 0,
          events: events.where((event) => event.occursOn(day)).length,
        );
      }
      return Map.unmodifiable(result);
    });
  }

  /// 热力图只统计原打卡事实，数值和纪念日不冒充打卡；补签范围由用户切换。
  static Future<CheckinYearSnapshot> year(
    int year, {
    int? itemId,
    required bool includeMakeup,
  }) async {
    // 日期边界先校验，SQL范围固定在所选年份而非加载全历史。
    if (year < 1 || year > 9999) throw ArgumentError('年份须为1至9999');
    final db = await CheckinDatabase.instance();
    return db.transaction((txn) async {
      final projects = await txn.query(
        'items',
        columns: ['id', 'name', 'is_archived'],
        orderBy: 'is_archived, sort_order, id',
      );
      // 已删除项目不能悄悄变成全部项目，必须由用户明确重选筛选。
      if (itemId != null && !projects.any((row) => row['id'] == itemId)) {
        throw StateError('所选项目已删除，请选择全部项目');
      }
      final counts = await txn.rawQuery(
        '''
        SELECT r.date, COUNT(*) AS total FROM records r JOIN items i ON i.id = r.item_id
        WHERE r.date BETWEEN ? AND ?
          AND (? IS NULL OR r.item_id = ?) AND (? = 1 OR r.is_makeup = 0)
        GROUP BY r.date ORDER BY r.date
      ''',
        [
          dateKey(DateTime.utc(year)),
          dateKey(DateTime.utc(year, 12, 31)),
          itemId,
          itemId,
          includeMakeup ? 1 : 0,
        ],
      );
      return CheckinYearSnapshot(
        List.unmodifiable(
          projects.map(
            (row) => (
              id: row['id'] as int,
              name: row['name'] as String,
              archived: row['is_archived'] == 1,
            ),
          ),
        ),
        Map.unmodifiable({
          // 日期解析复用严格规则，损坏键不能混入另一个公历日期。
          for (final row in counts)
            parseDateKey(row['date'] as String): row['total'] as int,
        }),
      );
    });
  }

  /// 点击热力图日期时读真实项目名称和备注，不从密度颜色猜测具体记录。
  static Future<List<Map<String, Object?>>> details(
    DateTime date, {
    int? itemId,
    required bool includeMakeup,
  }) async {
    final db = await CheckinDatabase.instance();
    return db.rawQuery(
      '''
      SELECT i.id, i.name, i.is_archived, r.note, r.is_makeup
      FROM records r JOIN items i ON i.id = r.item_id
      WHERE r.date = ? AND (? IS NULL OR r.item_id = ?) AND (? = 1 OR r.is_makeup = 0)
      ORDER BY i.id
    ''',
      [dateKey(date), itemId, itemId, includeMakeup ? 1 : 0],
    );
  }
}
