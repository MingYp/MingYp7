// ─────────────────────────────────────────────────────────────
// 文件：lib/features/checkin/cumulative_goal_repository.dart
// 职责：累计目标与累计记录的持久化读写，只操作 checkin.db 的 cumulative_goals / cumulative_records。
// 对外入口：CumulativeGoalRepository。
// 取舍：删除目标时在同一事务内删除其全部记录，避免留下孤立数据；进度不落库，由记录实时求和。
// ─────────────────────────────────────────────────────────────

import 'package:sqflite/sqflite.dart';

import 'checkin_database.dart';
import 'checkin_domain.dart';
import 'cumulative_goal_domain.dart';

/// 累计目标的数据读写入口。
abstract final class CumulativeGoalRepository {
  /// 列出全部累计目标，最近创建的在前；归档目标也返回，由页面显示归档标记。
  static Future<List<CumulativeGoal>> listGoals() async {
    final Database db = await CheckinDatabase.instance();
    final List<Map<String, Object?>> rows = await db.query(
      'cumulative_goals',
      orderBy: 'created_at DESC, id DESC',
    );
    return rows.map(_decodeGoal).toList(growable: false);
  }

  /// 按主键读取单个目标；不存在时返回 null，供详情页判断失效身份。
  static Future<CumulativeGoal?> getGoal(int id) async {
    final Database db = await CheckinDatabase.instance();
    final List<Map<String, Object?>> rows = await db.query(
      'cumulative_goals',
      where: 'id = ?',
      whereArgs: <Object?>[id],
      limit: 1,
    );
    return rows.isEmpty ? null : _decodeGoal(rows.single);
  }

  /// 把一行目标记录解码为模型，字段类型由建表约束保证。
  static CumulativeGoal _decodeGoal(Map<String, Object?> row) => CumulativeGoal(
    id: row['id'] as int,
    name: row['name'] as String,
    unit: row['unit'] as String,
    target: row['target'] as int,
    isArchived: row['is_archived'] == 1,
    createdAt: row['created_at'] as int,
  );

  /// 校验目标输入：名称必填、单位必填、总量为 1～10 亿的整数。
  static (String, String, int) _cleanGoal(String name, String unit, int target) {
    final String cleanName = name.trim();
    final String cleanUnit = unit.trim();
    // 名称为空无法辨认目标，直接拒绝并提示。
    if (cleanName.isEmpty || cleanName.length > 100) {
      throw ArgumentError('目标名称需为 1 至 100 个字符');
    }
    // 单位为空会让「已累计 30」缺少含义，要求用户填写一个短单位。
    if (cleanUnit.isEmpty || cleanUnit.length > 20) {
      throw ArgumentError('单位需为 1 至 20 个字符，例如 集、道、页');
    }
    // 总量必须为正整数且在合理范围内，避免除以零或溢出展示。
    if (target <= 0 || target > 1000000000) {
      throw ArgumentError('目标总量需为 1 至 1000000000 的整数');
    }
    return (cleanName, cleanUnit, target);
  }

  /// 新建累计目标并返回主键；初始进度为 0，不自动生成任何记录。
  static Future<int> addGoal({
    required String name,
    required String unit,
    required int target,
  }) async {
    final (String cleanName, String cleanUnit, int cleanTarget) =
        _cleanGoal(name, unit, target);
    final Database db = await CheckinDatabase.instance();
    return db.insert('cumulative_goals', <String, Object?>{
      'name': cleanName,
      'unit': cleanUnit,
      'target': cleanTarget,
      'is_archived': 0,
      'created_at': DateTime.now().millisecondsSinceEpoch,
    });
  }

  /// 更新目标名称、单位与总量；已有累计记录保持不变，进度按新总量重新计算。
  static Future<void> updateGoal({
    required int id,
    required String name,
    required String unit,
    required int target,
  }) async {
    final (String cleanName, String cleanUnit, int cleanTarget) =
        _cleanGoal(name, unit, target);
    final Database db = await CheckinDatabase.instance();
    final int changed = await db.update(
      'cumulative_goals',
      <String, Object?>{
        'name': cleanName,
        'unit': cleanUnit,
        'target': cleanTarget,
      },
      where: 'id = ?',
      whereArgs: <Object?>[id],
    );
    // 目标已被删除时明确报错，页面据此提示用户刷新。
    if (changed != 1) throw StateError('累计目标已不存在，请刷新');
  }

  /// 设置归档状态；归档只影响页面展示，不删除任何累计记录。
  static Future<void> setArchived(int id, bool archived) async {
    final Database db = await CheckinDatabase.instance();
    final int changed = await db.update(
      'cumulative_goals',
      <String, Object?>{'is_archived': archived ? 1 : 0},
      where: 'id = ?',
      whereArgs: <Object?>[id],
    );
    // 目标不存在时不能假装归档成功。
    if (changed != 1) throw StateError('累计目标已不存在，请刷新');
  }

  /// 删除目标及其全部累计记录：同一事务保证不会留下孤立记录。
  static Future<void> deleteGoal(int id) async {
    final Database db = await CheckinDatabase.instance();
    await db.transaction((Transaction txn) async {
      // 先删子记录再删目标，任何一步失败都整次回滚。
      await txn.delete(
        'cumulative_records',
        where: 'goal_id = ?',
        whereArgs: <Object?>[id],
      );
      await txn.delete(
        'cumulative_goals',
        where: 'id = ?',
        whereArgs: <Object?>[id],
      );
    });
  }

  /// 读取某目标的全部累计记录，按日期升序、同日按主键升序。
  static Future<List<CumulativeRecord>> listRecords(int goalId) async {
    final Database db = await CheckinDatabase.instance();
    final List<Map<String, Object?>> rows = await db.query(
      'cumulative_records',
      where: 'goal_id = ?',
      whereArgs: <Object?>[goalId],
      orderBy: 'date ASC, id ASC',
    );
    return rows
        .map(
          (Map<String, Object?> row) => CumulativeRecord(
            id: row['id'] as int,
            goalId: row['goal_id'] as int,
            date: row['date'] as String,
            amount: row['amount'] as int,
            note: row['note'] as String,
            createdAt: row['created_at'] as int,
          ),
        )
        .toList(growable: false);
  }

  /// 给指定目标追加一条累计记录；目标必须仍然存在，数量为正整数。
  static Future<int> addRecord({
    required int goalId,
    required int amount,
    required String note,
    DateTime? date,
  }) async {
    // 数量必须在合理正数范围内，负数或零不是「增加进度」。
    if (amount <= 0 || amount > 1000000000) {
      throw ArgumentError('每次增加的数量需为 1 至 1000000000 的整数');
    }
    final String cleanNote = note.trim();
    // 备注限制长度，超出时由页面提示用户缩短。
    if (cleanNote.length > 200) throw ArgumentError('备注最多 200 个字符');
    final Database db = await CheckinDatabase.instance();
    final List<Map<String, Object?>> exists = await db.query(
      'cumulative_goals',
      columns: <String>['id'],
      where: 'id = ?',
      whereArgs: <Object?>[goalId],
      limit: 1,
    );
    // 目标已被删除时拒绝写入，避免制造没有归属的累计记录。
    if (exists.isEmpty) throw StateError('累计目标已不存在，请刷新');
    return db.insert('cumulative_records', <String, Object?>{
      'goal_id': goalId,
      'date': dateKey(date ?? DateTime.now()),
      'amount': amount,
      'note': cleanNote,
      'created_at': DateTime.now().millisecondsSinceEpoch,
    });
  }

  /// 按主键删除一条累计记录；不存在时同样视为删除完成。
  static Future<void> deleteRecord(int id) async {
    final Database db = await CheckinDatabase.instance();
    await db.delete(
      'cumulative_records',
      where: 'id = ?',
      whereArgs: <Object?>[id],
    );
  }
}
