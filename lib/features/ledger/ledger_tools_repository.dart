// ─────────────────────────────────────────────────────────────
// 文件：lib/features/ledger/ledger_tools_repository.dart
// 职责：存钱计划与分期还款计划的持久化读写，只操作 ledger.db v8 的 savings_plans / installment_plans。
// 对外入口：LedgerToolsRepository。
// 取舍：两张表独立于流水、预算与账户，不参与收支统计或余额；所有金额保存为整数分。
// ─────────────────────────────────────────────────────────────

import 'package:sqflite/sqflite.dart';

import 'ledger_database.dart';
import 'ledger_tools_domain.dart';

/// 记账独立工具（存钱计划、分期还款）的数据读写入口。
abstract final class LedgerToolsRepository {
  // #region 存钱计划
  /// 列出全部存钱计划，最近更新的在前。
  static Future<List<SavingsPlan>> listSavingsPlans() async {
    final Database db = await LedgerDatabase.instance();
    final List<Map<String, Object?>> rows = await db.query(
      'savings_plans',
      orderBy: 'updated_at DESC, id DESC',
    );
    return rows
        .map(
          (Map<String, Object?> row) => SavingsPlan(
            id: row['id'] as int,
            name: row['name'] as String,
            targetCents: row['target_cents'] as int,
            savedCents: row['saved_cents'] as int,
            createdAt: row['created_at'] as int,
            updatedAt: row['updated_at'] as int,
          ),
        )
        .toList(growable: false);
  }

  /// 新增或修改存钱计划：名称 1～50 字，目标金额为 1 亿元以内的正整数分，已存金额非负。
  static Future<int> saveSavingsPlan({
    int? id,
    required String name,
    required int targetCents,
    required int savedCents,
  }) async {
    final String cleanName = name.trim();
    // 名称不能为空，便于在列表中区分不同计划。
    if (cleanName.isEmpty || cleanName.length > 50) {
      throw const FormatException('计划名称需为 1 至 50 个字符');
    }
    // 目标金额必须为 1 分至 100 亿元，零或负数没有存钱意义。
    if (targetCents <= 0 || targetCents > 100000000000) {
      throw const FormatException('目标金额需大于 0 且不超过 100 亿元');
    }
    // 已存金额不能为负；允许超过目标（超额完成）。
    if (savedCents < 0 || savedCents > 1000000000000) {
      throw const FormatException('已存金额不能为负数或超出范围');
    }
    final Database db = await LedgerDatabase.instance();
    final int now = DateTime.now().millisecondsSinceEpoch;
    final Map<String, Object?> values = <String, Object?>{
      'name': cleanName,
      'target_cents': targetCents,
      'saved_cents': savedCents,
      'updated_at': now,
    };
    // 没有主键表示新建：写入创建时间并返回新主键。
    if (id == null) {
      return db.insert('savings_plans', <String, Object?>{
        ...values,
        'created_at': now,
      });
    }
    final int changed = await db.update(
      'savings_plans',
      values,
      where: 'id = ?',
      whereArgs: <Object?>[id],
    );
    // 记录已被删除时明确报错，不静默新建一份丢失原身份的计划。
    if (changed != 1) throw StateError('存钱计划已不存在，请刷新');
    return id;
  }

  /// 给存钱计划存入（或取出，传负数）一笔金额；取出不能使已存金额为负。
  static Future<void> addToSavingsPlan(int id, int deltaCents) async {
    final Database db = await LedgerDatabase.instance();
    await db.transaction((Transaction txn) async {
      final List<Map<String, Object?>> rows = await txn.query(
        'savings_plans',
        columns: <String>['saved_cents'],
        where: 'id = ?',
        whereArgs: <Object?>[id],
        limit: 1,
      );
      // 计划不存在时拒绝，避免更新 0 行却被当作成功。
      if (rows.isEmpty) throw StateError('存钱计划已不存在，请刷新');
      final int current = rows.single['saved_cents'] as int;
      final int next = current + deltaCents;
      // 取出超过已存金额会让已存为负，直接拒绝并保留原值。
      if (next < 0) throw StateError('取出金额不能超过已存金额');
      await txn.update(
        'savings_plans',
        <String, Object?>{
          'saved_cents': next,
          'updated_at': DateTime.now().millisecondsSinceEpoch,
        },
        where: 'id = ?',
        whereArgs: <Object?>[id],
      );
    });
  }

  /// 删除一份存钱计划；不存在时同样视为删除完成。
  static Future<void> deleteSavingsPlan(int id) async {
    final Database db = await LedgerDatabase.instance();
    await db.delete('savings_plans', where: 'id = ?', whereArgs: <Object?>[id]);
  }
  // #endregion

  // #region 分期还款
  /// 列出全部分期还款计划，最近更新的在前。
  static Future<List<InstallmentPlan>> listInstallmentPlans() async {
    final Database db = await LedgerDatabase.instance();
    final List<Map<String, Object?>> rows = await db.query(
      'installment_plans',
      orderBy: 'updated_at DESC, id DESC',
    );
    return rows
        .map(
          (Map<String, Object?> row) => InstallmentPlan(
            id: row['id'] as int,
            name: row['name'] as String,
            totalCents: row['total_cents'] as int,
            periods: row['periods'] as int,
            paidPeriods: row['paid_periods'] as int,
            createdAt: row['created_at'] as int,
            updatedAt: row['updated_at'] as int,
          ),
        )
        .toList(growable: false);
  }

  /// 新增或修改分期还款计划；已还期数不得超过总期数。
  static Future<int> saveInstallmentPlan({
    int? id,
    required String name,
    required int totalCents,
    required int periods,
    required int paidPeriods,
  }) async {
    final String cleanName = name.trim();
    // 名称、金额、期数和已还期数逐项校验，非法输入不落库。
    if (cleanName.isEmpty || cleanName.length > 50) {
      throw const FormatException('分期名称需为 1 至 50 个字符');
    }
    if (totalCents <= 0 || totalCents > 100000000000) { // 总金额越界时拒绝保存
      throw const FormatException('分期总金额需大于 0 且不超过 100 亿元');
    }
    if (periods <= 0 || periods > 360) { // 期数越界时拒绝保存
      throw const FormatException('期数需为 1 至 360 的整数');
    }
    if (paidPeriods < 0 || paidPeriods > periods) { // 已还期数越界时拒绝保存
      throw FormatException('已还期数需在 0 至 $periods 之间');
    }
    final Database db = await LedgerDatabase.instance();
    final int now = DateTime.now().millisecondsSinceEpoch;
    final Map<String, Object?> values = <String, Object?>{
      'name': cleanName,
      'total_cents': totalCents,
      'periods': periods,
      'paid_periods': paidPeriods,
      'updated_at': now,
    };
    // 没有主键表示新建，补上创建时间并返回主键。
    if (id == null) {
      return db.insert('installment_plans', <String, Object?>{
        ...values,
        'created_at': now,
      });
    }
    final int changed = await db.update(
      'installment_plans',
      values,
      where: 'id = ?',
      whereArgs: <Object?>[id],
    );
    // 不存在的主键不能假装保存成功。
    if (changed != 1) throw StateError('分期计划已不存在，请刷新');
    return id;
  }

  /// 标记一期已还：已还期数加一，已还清时不再增加。
  static Future<void> markInstallmentPaid(int id) async {
    final Database db = await LedgerDatabase.instance();
    final List<Map<String, Object?>> rows = await db.query(
      'installment_plans',
      columns: <String>['paid_periods', 'periods'],
      where: 'id = ?',
      whereArgs: <Object?>[id],
      limit: 1,
    );
    // 记录不存在时明确报错，避免把 0 行更新当成成功。
    if (rows.isEmpty) throw StateError('分期计划已不存在，请刷新');
    final int paid = rows.single['paid_periods'] as int;
    final int periods = rows.single['periods'] as int;
    // 已还清时不再累加，直接返回即可。
    if (paid >= periods) return;
    await db.update(
      'installment_plans',
      <String, Object?>{
        'paid_periods': paid + 1,
        'updated_at': DateTime.now().millisecondsSinceEpoch,
      },
      where: 'id = ?',
      whereArgs: <Object?>[id],
    );
  }

  /// 删除一份分期还款计划；不存在时同样视为删除完成。
  static Future<void> deleteInstallmentPlan(int id) async {
    final Database db = await LedgerDatabase.instance();
    await db.delete(
      'installment_plans',
      where: 'id = ?',
      whereArgs: <Object?>[id],
    );
  }
  // #endregion
}
