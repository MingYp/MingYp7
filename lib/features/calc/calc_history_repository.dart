// ─────────────────────────────────────────────────────────────
// 文件：lib/features/calc/calc_history_repository.dart
// 职责：计算历史与命名公式的读写，以及历史「只保留最近 100 条」的裁剪规则。
// 对外入口：CalcHistoryRepository.list / add / clear 与公式 CRUD、maxEntries。
// 取舍：写入与裁剪放在同一个事务里，避免并发写入时短暂出现 101 条之外的状态；
//       裁剪用「不在最新 N 条内就删除」，时间相同也按自增 id 兜底排序，结果稳定。
// ─────────────────────────────────────────────────────────────

import 'package:sqflite/sqflite.dart';

import 'dart:convert';

import 'calc_history_database.dart';
import 'calc_history_domain.dart';
import 'calc_formula_domain.dart';

// #region 仓库
/// 计算历史持久化边界。
class CalcHistoryRepository {
  // 纯静态接口，不持界面状态。
  CalcHistoryRepository._();

  /// 历史上限：按用户要求只保留最近 100 条。
  static const int maxEntries = 100;

  /// 按时间倒序读取，默认最多 100 条；[limit] 用于页内只取最近几条。
  static Future<List<CalcHistoryEntry>> list({int limit = maxEntries}) async {
    final Database database = await CalcHistoryDatabase.instance();
    final List<Map<String, Object?>> rows = await database.query(
      'history',
      orderBy: 'created_at DESC, id DESC',
      limit: limit,
    );
    return <CalcHistoryEntry>[
      // 每行恢复自己的备注，不把说明拼进后续可回填的算式或结果。
      for (final Map<String, Object?> row in rows)
        CalcHistoryEntry(
          id: row['id'] is int ? row['id']! as int : 0,
          expression: row['expression'] is String
              ? row['expression']! as String
              : '',
          result: row['result'] is String ? row['result']! as String : '',
          createdAt: row['created_at'] is int ? row['created_at']! as int : 0,
          note: row['note'] as String? ?? '',
        ),
    ];
  }

  /// 只更新仍存在的历史备注，不改变创建时间和最近100条的裁剪资格。
  static Future<void> updateNote(int id, String note) async {
    final database = await CalcHistoryDatabase.instance();
    final changed = await database.update(
      'history',
      {'note': note.trim()},
      where: 'id = ?',
      whereArgs: [id],
    );
    // 记录已清空或自动裁剪时明确拒绝，不能复活一条旧计算历史。
    if (changed != 1) throw StateError('该历史已删除或被裁剪，请刷新');
  }

  /// 追加一条历史并在同一事务内裁掉超额记录。
  static Future<void> add({
    required String expression,
    required String result,
  }) async {
    final Database database = await CalcHistoryDatabase.instance();
    final int now = DateTime.now().millisecondsSinceEpoch;
    await database.transaction((Transaction txn) async {
      await txn.insert('history', <String, Object?>{
        'expression': expression,
        'result': result,
        'created_at': now,
      });
      // 只保留最新 maxEntries 条：先按时间、再按 id 排序，保证裁剪结果可复现。
      await txn.rawDelete(
        'DELETE FROM history WHERE id NOT IN '
        '(SELECT id FROM history ORDER BY created_at DESC, id DESC LIMIT ?)',
        <Object?>[maxEntries],
      );
    });
  }

  /// 清空全部历史；页面在用户确认后调用。
  static Future<void> clear() async {
    final Database database = await CalcHistoryDatabase.instance();
    await database.delete('history');
  }

  // 公式收藏与历史同库但不同表，命名公式不写入 history，也不参与裁剪。
  /// 读取全部命名公式，创建时间倒序；参数名从 JSON 恢复为不可修改列表。
  static Future<List<CalcFormula>> listFormulas() async {
    final Database database = await CalcHistoryDatabase.instance();
    final List<Map<String, Object?>> rows = await database.query(
      'formula_favorites',
      orderBy: 'created_at DESC, id DESC',
    );
    return <CalcFormula>[
      // 逐条恢复公式元数据，仍不读取或保存用户计算时填写的参数值。
      for (final Map<String, Object?> row in rows)
        CalcFormula(
          id: row['id'] as int,
          name: row['name'] as String,
          expression: row['expression'] as String,
          variables: List<String>.unmodifiable(
            (jsonDecode(row['variables_json'] as String) as List)
                .cast<String>(),
          ),
          createdAt: row['created_at'] as int,
          hints: Map<String, String>.from(
            jsonDecode(row['hints_json'] as String) as Map,
          ),
          units: Map<String, String>.from(
            jsonDecode(row['units_json'] as String) as Map,
          ),
          decimalPlaces: row['decimal_places'] as int?,
        ),
    ];
  }

  /// 新增命名公式；上限到达时明确拒绝，不裁剪用户手动收藏的内容。
  static Future<CalcFormula> addFormula(CalcFormulaInput input) async {
    final Database database = await CalcHistoryDatabase.instance();
    final int count = await database
        .query('formula_favorites', columns: <String>['id'])
        .then((List<Map<String, Object?>> rows) => rows.length);
    // 历史按时间自动裁剪，但公式是用户主动收藏，超限时只能拒绝新增。
    if (count >= CalcFormulaRules.maxFormulas) {
      throw StateError(
        '公式收藏已满（最多 ${CalcFormulaRules.maxFormulas} 条），请先删除不用的公式',
      );
    }
    final int createdAt = DateTime.now().millisecondsSinceEpoch;
    final int id = await database.insert('formula_favorites', <String, Object?>{
      'name': input.name,
      'expression': input.expression,
      'variables_json': jsonEncode(input.variables),
      'created_at': createdAt,
      'hints_json': jsonEncode(input.hints),
      'units_json': jsonEncode(input.units),
      'decimal_places': input.decimalPlaces,
    });
    return CalcFormula(
      id: id,
      name: input.name,
      expression: input.expression,
      variables: input.variables,
      createdAt: createdAt,
      hints: input.hints,
      units: input.units,
      decimalPlaces: input.decimalPlaces,
    );
  }

  /// 编辑已有公式；只改收藏定义，不触碰任何历史记录。
  static Future<void> updateFormula(int id, CalcFormulaInput input) async {
    final Database database = await CalcHistoryDatabase.instance();
    final int changed = await database.update(
      'formula_favorites',
      <String, Object?>{
        'name': input.name,
        'expression': input.expression,
        'variables_json': jsonEncode(input.variables),
        'hints_json': jsonEncode(input.hints),
        'units_json': jsonEncode(input.units),
        'decimal_places': input.decimalPlaces,
      },
      where: 'id = ?',
      whereArgs: <Object?>[id],
    );
    // 过期界面不能把已删除的公式重新写回数据库。
    if (changed != 1) throw StateError('公式已不存在，请刷新后重试');
  }

  /// 删除命名公式；不修改同库的历史记录或其他公式。
  static Future<void> deleteFormula(int id) async {
    final Database database = await CalcHistoryDatabase.instance();
    await database.delete(
      'formula_favorites',
      where: 'id = ?',
      whereArgs: <Object?>[id],
    );
  }
}
// #endregion
