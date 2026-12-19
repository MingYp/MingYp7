// ─────────────────────────────────────────────────────────────
// 文件：lib/features/ledger/ledger_debt_repository.dart
// 职责：借入借出/报销登记的持久化读写（ledger.db v10 ledger_debts 表）。
// 对外入口：LedgerDebtRepository。
// 取舍：只操作 ledger_debts，不写流水/账户/预算；保存前核对方向、对方名、金额与日期；
//       结清/恢复用事务按主键更新状态，记录不存在时明确报错而不是静默成功。
// ─────────────────────────────────────────────────────────────

import 'package:sqflite/sqflite.dart';

import 'ledger_database.dart';
import 'ledger_debt_domain.dart';
import 'ledger_domain.dart' show ledgerDateKey;

/// 借入借出/报销登记的数据读写入口。
abstract final class LedgerDebtRepository {
  /// 列出全部登记（未结清在前，再按日期倒序/主键倒序）。
  static Future<List<DebtRecord>> listDebts() async {
    final Database db = await LedgerDatabase.instance();
    final List<Map<String, Object?>> rows = await db.query(
      'ledger_debts',
      orderBy: "CASE WHEN status = 'open' THEN 0 ELSE 1 END, date DESC, id DESC",
    );
    return rows
        .map(
          (Map<String, Object?> row) => DebtRecord(
            id: row['id'] as int,
            direction: _directionFromName(row['direction'] as String?),
            counterparty: row['counterparty'] as String,
            amountCents: row['amount_cents'] as int,
            date: row['date'] as String,
            done: row['status'] == 'done',
            note: (row['note'] as String?) ?? '',
            createdAt: (row['created_at'] as int?) ?? 0,
            updatedAt: (row['updated_at'] as int?) ?? 0,
          ),
        )
        .toList(growable: false);
  }

  /// 方向的存储名转枚举；未知值按借出处理并尽量不丢记录。
  static DebtDirection _directionFromName(String? name) {
    // 已知名称逐一匹配，未知值回落借出（数据异常时仍可编辑修正）。
    for (final DebtDirection direction in DebtDirection.values) {
      if (direction.name == name) return direction; // 名称匹配的方向即返回
    }
    return DebtDirection.lend;
  }

  /// 新增或修改登记；校验名称、金额、日期与备注，返回主键。
  static Future<int> saveDebt({
    int? id,
    required DebtDirection direction,
    required String counterparty,
    required int amountCents,
    required String date,
    bool done = false,
    String note = '',
  }) async {
    final String cleanName = counterparty.trim();
    final String cleanNote = note.trim();
    // 对方/事项名称不能为空或超过 50 字。
    if (cleanName.isEmpty || cleanName.length > 50) {
      throw const FormatException('对方或事项名称需为 1 至 50 个字符');
    }
    // 金额需为 1 分至 100 亿元的正整数分。
    if (amountCents <= 0 || amountCents > 100000000000) {
      throw const FormatException('金额需大于 0 且不超过 100 亿元');
    }
    // 日期必须是真实存在的 yyyy-MM-dd。
    final DateTime? parsed = DateTime.tryParse(date);
    // 校验日期格式与回写一致（拒绝 2026-02-30 这类溢出日期）。
    if (parsed == null || ledgerDateKey(parsed) != date) {
      throw const FormatException('日期格式应为真实存在的 yyyy-MM-dd');
    }
    // 备注最长 200 字。
    if (cleanNote.length > 200) throw const FormatException('备注不能超过 200 个字符');
    final Database db = await LedgerDatabase.instance();
    final int now = DateTime.now().millisecondsSinceEpoch;
    final Map<String, Object?> values = <String, Object?>{
      'direction': direction.name,
      'counterparty': cleanName,
      'amount_cents': amountCents,
      'date': date,
      'status': done ? 'done' : 'open',
      'note': cleanNote,
      'updated_at': now,
    };
    // 无主键为新增：补创建时间并返回主键。
    if (id == null) {
      return db.insert('ledger_debts', <String, Object?>{
        ...values,
        'created_at': now,
      });
    }
    final int changed = await db.update(
      'ledger_debts',
      values,
      where: 'id = ?',
      whereArgs: <Object?>[id],
    );
    // 主键不存在时明确报错，不假装保存成功。
    if (changed != 1) throw StateError('这条登记已不存在，请刷新');
    return id;
  }

  /// 设置结清/未结清状态（报销为已到账/待报销）；不存在的主键明确报错。
  static Future<void> setDone(int id, bool done) async {
    final Database db = await LedgerDatabase.instance();
    final int changed = await db.update(
      'ledger_debts',
      <String, Object?>{
        'status': done ? 'done' : 'open',
        'updated_at': DateTime.now().millisecondsSinceEpoch,
      },
      where: 'id = ?',
      whereArgs: <Object?>[id],
    );
    // 未更新到任何行说明记录已删除，提示刷新。
    if (changed != 1) throw StateError('这条登记已不存在，请刷新');
  }

  /// 删除一条借入借出/报销登记；不存在时同样视为删除完成。
  static Future<void> deleteDebt(int id) async {
    final Database db = await LedgerDatabase.instance();
    await db.delete('ledger_debts', where: 'id = ?', whereArgs: <Object?>[id]);
  }
}
