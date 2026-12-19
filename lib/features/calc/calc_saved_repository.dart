// 职责：独立重要计算单的读写；入口CalcSavedRepository，不改变history的100条裁剪规则。
// 取舍：复用计算模块唯一数据库连接，参数JSON与结果一次写入，取消收藏不产生记录。
import 'dart:convert';

import 'calc_history_database.dart';
import 'calc_saved_domain.dart';

/// 只管理saved_calculations，不从公式名称或历史主键推测参数。
abstract final class CalcSavedRepository {
  /// 所有字段在写入前校验，用户输入超出单次存储预算时整份拒绝。
  static Future<void> add({
    required String title,
    required String expression,
    required String result,
    required Map<String, String> parameters,
    required String note,
    String group = '',
    Map<String, String> inputValues = const {},
    Map<String, String> units = const {},
    Map<String, String> hints = const {},
    String? angleMode,
    int? decimalPlaces,
  }) async {
    // 标题与结果必须明确，空结果不能作为一次成功计算收藏。
    if (title.trim().isEmpty ||
        expression.trim().isEmpty ||
        result.trim().isEmpty) {
      throw const FormatException('请填写名称，并先取得有效计算结果');
    }
    final encoded = jsonEncode(parameters);
    // 只接受求值器支持的角度与精度，避免保存一份以后无法解释的复算定义。
    if ((angleMode != null && !{'degree', 'radian'}.contains(angleMode)) ||
        (decimalPlaces != null && (decimalPlaces < 0 || decimalPlaces > 12))) {
      throw const FormatException('角度模式或显示精度无效');
    }
    // 只约束异常巨量文本，不截断任何参数或结果造成不完整计算单。
    if (utf8
            .encode(
              '$title$expression$result$encoded$note$group${jsonEncode(inputValues)}${jsonEncode(units)}${jsonEncode(hints)}',
            )
            .length >
        256 * 1024) {
      throw const FormatException('计算单文字超过256KiB，请缩短后收藏');
    }
    final db = await CalcHistoryDatabase.instance();
    await db.insert('saved_calculations', {
      'title': title.trim(),
      'expression': expression,
      'result': result,
      'parameters': encoded,
      'note': note.trim(),
      'created_at': DateTime.now().millisecondsSinceEpoch,
      'group_name': group.trim(),
      'input_values': jsonEncode(inputValues),
      'units_json': jsonEncode(units),
      'hints_json': jsonEncode(hints),
      'angle_mode': angleMode,
      'decimal_places': decimalPlaces,
    });
  }

  /// 分批读取完整计算单，首批100条不是自动裁剪上限，用户可继续加载。
  static Future<List<CalcSavedCalculation>> list({
    int offset = 0,
    String query = '',
    String? group,
  }) async {
    final db = await CalcHistoryDatabase.instance();
    final conditions = <String>[], arguments = <Object?>[];
    // 使用instr按字面包含匹配，不让用户输入的百分号变成SQL通配符。
    if (query.trim().isNotEmpty) {
      conditions.add(
        "instr(lower(title || char(10) || note || char(10) || expression || char(10) || parameters), lower(?)) > 0",
      );
      arguments.add(query.trim());
    }
    // null代表全部分组，空串代表未分组，不能把二者混为一个范围。
    if (group != null) {
      conditions.add('group_name = ?');
      arguments.add(group);
    }
    final rows = await db.query(
      'saved_calculations',
      where: conditions.isEmpty ? null : conditions.join(' AND '),
      whereArgs: arguments,
      orderBy: 'pinned DESC, created_at DESC, id DESC',
      limit: 100,
      offset: offset,
    );
    return List.unmodifiable(rows.map(_decode));
  }

  /// 一行解码共供搜索和按身份打开，确保旧快照兼容口径一致。
  static CalcSavedCalculation _decode(Map<String, Object?> row) =>
      CalcSavedCalculation(
        id: row['id'] as int,
        title: row['title'] as String,
        expression: row['expression'] as String,
        result: row['result'] as String,
        parameters: Map<String, String>.from(
          jsonDecode(row['parameters'] as String) as Map,
        ),
        note: row['note'] as String,
        createdAt: row['created_at'] as int,
        group: row['group_name'] as String,
        pinned: row['pinned'] == 1,
        inputValues: Map<String, String>.from(
          jsonDecode(row['input_values'] as String) as Map,
        ),
        units: Map<String, String>.from(
          jsonDecode(row['units_json'] as String) as Map,
        ),
        hints: Map<String, String>.from(
          jsonDecode(row['hints_json'] as String) as Map,
        ),
        angleMode: row['angle_mode'] as String?,
        decimalPlaces: row['decimal_places'] as int?,
      );

  /// 全局搜索点开后按稳定主键重查，删除的记录不以同名计算单代替。
  static Future<CalcSavedCalculation?> get(int id) async {
    final db = await CalcHistoryDatabase.instance();
    final rows = await db.query(
      'saved_calculations',
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    return rows.isEmpty ? null : _decode(rows.single);
  }

  /// 分组由用户文字定义且没有独立删除动作，移组不会误删其中任何计算单。
  static Future<List<String>> groups() async {
    final db = await CalcHistoryDatabase.instance();
    final rows = await db.rawQuery(
      "SELECT DISTINCT group_name FROM saved_calculations WHERE group_name <> '' ORDER BY group_name COLLATE NOCASE",
    );
    return rows
        .map((row) => row['group_name'] as String)
        .toList(growable: false);
  }

  /// 只修改组织字段，原算式、结果、参数和创建时间保持当时快照。
  static Future<void> organize(
    int id, {
    required String title,
    required String note,
    required String group,
    required bool pinned,
  }) async {
    // 限制元数据预算但不截断，用户可在原表单缩短后重试。
    if (title.trim().isEmpty ||
        utf8.encode('$title$note$group').length > 64 * 1024) {
      throw const FormatException('名称不能为空，名称、分组及用途合计不超过64KiB');
    }
    final db = await CalcHistoryDatabase.instance();
    final count = await db.update(
      'saved_calculations',
      {
        'title': title.trim(),
        'note': note.trim(),
        'group_name': group.trim(),
        'pinned': pinned ? 1 : 0,
      },
      where: 'id = ?',
      whereArgs: [id],
    );
    // 已删除身份明确报错，不通过insert重建一份失去原快照身份的记录。
    if (count != 1) throw StateError('计算单已不存在，请刷新');
  }

  /// 只删除用户确认的独立计算单，不修改公式、历史或计算器当前输入。
  static Future<void> delete(int id) async {
    final db = await CalcHistoryDatabase.instance();
    await db.delete('saved_calculations', where: 'id = ?', whereArgs: [id]);
  }
}
