// 职责：重要计算单的纯值快照、复算参数兼容与可复制文本；对外入口CalcSavedCalculation。
// 取舍：参数保存用户实际输入文本，结果保存当时显示文本，不在回看时重新求值改变旧结果。

/// 用户主动收藏的一次计算，独立于公式定义和最近100条历史。
class CalcSavedCalculation {
  /// 调用方提供身份与时间，构造只冻结参数，不读时钟或存储。
  CalcSavedCalculation({
    required this.id,
    required this.title,
    required this.expression,
    required this.result,
    required Map<String, String> parameters,
    required this.note,
    required this.createdAt,
    this.group = '',
    this.pinned = false,
    Map<String, String> inputValues = const {},
    Map<String, String> units = const {},
    Map<String, String> hints = const {},
    this.angleMode,
    this.decimalPlaces,
  }) : parameters = Map.unmodifiable(parameters),
       inputValues = Map.unmodifiable(inputValues),
       units = Map.unmodifiable(units),
       hints = Map.unmodifiable(hints);
  final int id, createdAt;
  final String title, expression, result, note;
  final Map<String, String> parameters;
  final String group;
  final bool pinned;
  final Map<String, String> inputValues, units, hints;
  final String? angleMode;
  final int? decimalPlaces;

  /// 优先使用新结构参数；旧计算单只接受唯一匹配的展示键，歧义时留空让用户重填。
  String valueFor(String variable) {
    // 新结构由收藏时明确保存，不从当前公式定义补取已经变化的值。
    if (inputValues.containsKey(variable)) return inputValues[variable]!;
    final matches = parameters.entries
        .where(
          (entry) =>
              entry.key == variable ||
              entry.key.startsWith('$variable（') ||
              entry.key.startsWith('$variable · '),
        )
        .toList();
    return matches.length == 1 ? matches.single.value : '';
  }

  /// 复制内容包含全部已保存参数和用途，不从当前公式或历史补写缺失信息。
  String get copyText => [
    title, '算式：$expression',
    // 普通历史没有参数快照时保持空集合，不伪造当时的变量输入。
    for (final entry in parameters.entries) '${entry.key} = ${entry.value}',
    '结果：$result',
    // 用途允许为空，复制时不添加无意义空说明。
    if (note.isNotEmpty) '用途：$note',
  ].join('\n');
}
