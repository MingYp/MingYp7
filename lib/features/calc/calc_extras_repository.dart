// ─────────────────────────────────────────────────────────────
// 文件：lib/features/calc/calc_extras_repository.dart
// 职责：计算模块扩展工具的数据读写：汇率偏好、多份工资工作与计件记录。
// 对外入口：CalcExtrasRepository。
// 取舍：复用 calc.db 的唯一连接与 v7 新表，不另开数据库；偏好保存 JSON 文本，
//       读取时严格校验，坏记录跳过而不是让整个页面打不开。
// ─────────────────────────────────────────────────────────────

import 'dart:convert';

import 'package:sqflite/sqflite.dart';

import 'calc_exchange_domain.dart';
import 'calc_history_database.dart';
import 'calc_piecework_domain.dart';
import 'calc_wage_domain.dart';

/// 计算扩展工具的数据读写入口，全部方法按需打开连接。
abstract final class CalcExtrasRepository {
  // #region 键值偏好
  /// 读取指定键的偏好文本；没有记录时返回 null。
  static Future<String?> readPref(String key) async {
    final Database db = await CalcHistoryDatabase.instance();
    final List<Map<String, Object?>> rows = await db.query(
      'calc_prefs',
      where: 'key = ?',
      whereArgs: <Object?>[key],
      limit: 1,
    );
    // 没有该键属于正常的首次使用，不用抛异常打断页面初始化。
    if (rows.isEmpty) return null;
    return rows.single['value'] as String?;
  }

  /// 写入偏好键值；同一个键只保留最新一份值。
  static Future<void> writePref(String key, String value) async {
    final Database db = await CalcHistoryDatabase.instance();
    await db.insert(
      'calc_prefs',
      <String, Object?>{'key': key, 'value': value},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }
  // #endregion

  // #region 汇率
  /// 读取用户保存的汇率并与默认清单合并；没有记录或内容损坏时回退默认值。
  static Future<Map<String, double>> readExchangeRates() async {
    // 保存的 JSON 可能损坏，用 try 捕获后回退默认值，不能让汇率页打不开。
    try {
      final String? raw = await readPref('exchange_rates');
      // 首次打开没有保存值，直接使用默认清单的示例汇率。
      if (raw == null) return normalizeRates(const <String, double>{});
      final Object? decoded = jsonDecode(raw);
      // 只有 JSON 对象才能当作汇率表，其他类型视为损坏内容回退默认。
      if (decoded is! Map) return normalizeRates(const <String, double>{});
      final Map<String, double> saved = <String, double>{};
      // 只接收字符串键和正有限数值，非法项交给 normalizeRates 回退默认。
      decoded.forEach((Object? key, Object? value) {
        // 只收集类型正确的条目，其余条目忽略并由默认值补上。
        if (key is String && value is num && value.isFinite) {
          saved[key] = value.toDouble();
        }
      });
      return normalizeRates(saved);
    } on FormatException {
      // JSON 文本损坏时不能让汇率页打不开，回退到默认值并允许用户重新保存。
      return normalizeRates(const <String, double>{});
    }
  }

  /// 把汇率表规范化后写成 JSON 文本，由页面在用户点击保存时调用。
  static Future<void> writeExchangeRates(Map<String, double> rates) async {
    final Map<String, double> normalized = normalizeRates(rates);
    await writePref('exchange_rates', jsonEncode(normalized));
  }
  // #endregion

  // #region 工资工作
  /// 列出所有已保存的工作，最近更新的在前；损坏的单条记录跳过。
  static Future<List<WageJob>> listWageJobs() async {
    final Database db = await CalcHistoryDatabase.instance();
    final List<Map<String, Object?>> rows = await db.query(
      'calc_wage_jobs',
      orderBy: 'updated_at DESC, id DESC',
    );
    final List<WageJob> jobs = <WageJob>[];
    // 逐行还原：一条记录损坏不影响其他可用的工作，用户仍能打开并重新保存。
    for (final Map<String, Object?> row in rows) {
      final int? id = row['id'] as int?;
      // 没有主键的行无法定位更新或删除，直接跳过。
      if (id == null) continue;
      // 单条记录 JSON 损坏时只跳过这一条，不影响其他可用的工作。
      try {
        final WageJob? job = WageJob.fromJson(
          jsonDecode(row['data'] as String),
          id: id,
        );
        // 字段不完整的记录不能当作零工资展示，跳过等待用户重新保存。
        if (job != null) jobs.add(job);
      } on FormatException {
        // JSON 语法损坏同样跳过这一条，保留其余工作。
        continue;
      }
    }
    return jobs;
  }

  /// 新增或更新一份工作：id 为空时新增并返回新主键，否则按 id 更新。
  static Future<int> saveWageJob(WageJob job) async {
    final Database db = await CalcHistoryDatabase.instance();
    final int now = DateTime.now().millisecondsSinceEpoch;
    final String data = jsonEncode(job.toJson());
    final int? id = job.id;
    // 没有主键表示第一次保存，插入新行并把新主键交回页面。
    if (id == null) {
      return db.insert('calc_wage_jobs', <String, Object?>{
        'name': job.name,
        'data': data,
        'created_at': now,
        'updated_at': now,
      });
    }
    // 已有主键只更新原行，不重建身份，避免列表顺序与选择状态错乱。
    final int count = await db.update(
      'calc_wage_jobs',
      <String, Object?>{'name': job.name, 'data': data, 'updated_at': now},
      where: 'id = ?',
      whereArgs: <Object?>[id],
    );
    // 记录已被删除时明确报错，让页面提示用户重新选择而不是静默丢失输入。
    if (count != 1) throw StateError('这份工作已不存在，请重新选择');
    return id;
  }

  /// 按主键删除一份工作；不存在时同样视为删除完成。
  static Future<void> deleteWageJob(int id) async {
    final Database db = await CalcHistoryDatabase.instance();
    await db.delete('calc_wage_jobs', where: 'id = ?', whereArgs: <Object?>[id]);
  }
  // #endregion

  // #region 计件记录
  /// 列出全部计件记录，按日期倒序、同一天最新录入在前。
  static Future<List<PieceworkEntry>> listPieceworkEntries() async {
    final Database db = await CalcHistoryDatabase.instance();
    final List<Map<String, Object?>> rows = await db.query(
      'calc_piecework_entries',
      orderBy: 'work_date DESC, id DESC',
    );
    return rows
        .map(
          (Map<String, Object?> row) => PieceworkEntry(
            id: row['id'] as int?,
            date: row['work_date'] as String,
            item: row['item'] as String,
            quantityMilli: row['quantity_milli'] as int,
            unitPriceFen: row['unit_price_fen'] as int,
          ),
        )
        .toList(growable: false);
  }

  /// 新增一条计件记录并返回新主键。
  static Future<int> addPieceworkEntry(PieceworkEntry entry) async {
    final Database db = await CalcHistoryDatabase.instance();
    return db.insert('calc_piecework_entries', <String, Object?>{
      'work_date': entry.date,
      'item': entry.item,
      'quantity_milli': entry.quantityMilli,
      'unit_price_fen': entry.unitPriceFen,
      'created_at': DateTime.now().millisecondsSinceEpoch,
    });
  }

  /// 按主键删除一条计件记录；不存在时同样视为删除完成。
  static Future<void> deletePieceworkEntry(int id) async {
    final Database db = await CalcHistoryDatabase.instance();
    await db.delete(
      'calc_piecework_entries',
      where: 'id = ?',
      whereArgs: <Object?>[id],
    );
  }
  // #endregion
}
