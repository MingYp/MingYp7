// ─────────────────────────────────────────────────────────────
// 职责：命名公式收藏的纯值模型、参数提取与填写校验；不读时钟、数据库或界面。
// 对外入口：CalcFormula、CalcFormulaInput、CalcFormulaRules。
// 取舍：保存算式、名称、参数说明与单位和显示精度，参数名由求值器提取；不保存参数值，
//       下次使用时由用户显式填写，未填全不允许计算，也不写入历史。
// ─────────────────────────────────────────────────────────────

import 'calc_expression.dart';

/// 已持久化的命名公式；参数名按首次出现顺序保存，值不持久化。
class CalcFormula {
  /// 所有字段由仓库读取提供，构造不产生副作用。
  const CalcFormula({
    required this.id,
    required this.name,
    required this.expression,
    required this.variables,
    required this.createdAt,
    this.hints = const <String, String>{},
    this.units = const <String, String>{},
    this.decimalPlaces,
  });

  /// 收藏稳定身份，不与历史或计算器输入共享。
  final int id;

  /// 用户命名的公式名称，展示时允许折行。
  final String name;

  /// 原始算式快照；计算时只用它加参数，不擅自改写用户写法。
  final String expression;

  /// 需要填写的参数名，已由纯规则去重。
  final List<String> variables;

  /// 创建毫秒时间戳，编辑公式时不重置。
  final int createdAt;

  /// 参数说明与单位仅为提示，不参与隐式单位换算。
  final Map<String, String> hints;
  final Map<String, String> units;

  /// null 使用原自动显示，0～12 表示固定小数位；不改变求值精度。
  final int? decimalPlaces;
}

/// 保存前已校验的公式输入；只含算式与元数据，不含任何计算时刻。
class CalcFormulaInput {
  /// 已由工厂完整校验的定义，不接收参数数值。
  const CalcFormulaInput._({
    required this.name,
    required this.expression,
    required this.variables,
    required this.hints,
    required this.units,
    required this.decimalPlaces,
  });

  /// 去空白后的名称。
  final String name;

  /// 已通过求值器词法检查的算式。
  final String expression;

  /// 算式中的自定义参数名，至少一个。
  final List<String> variables;
  final Map<String, String> hints;
  final Map<String, String> units;
  final int? decimalPlaces;

  /// 公式编辑的统一校验入口，避免各页面各自决定什么算合法公式。
  factory CalcFormulaInput.fromValues({
    required String name,
    required String expression,
    Map<String, String> hints = const <String, String>{},
    Map<String, String> units = const <String, String>{},
    int? decimalPlaces,
  }) {
    final String trimmedName = name.trim();
    // 名称不能为空，否则收藏列表里只剩一串难以分辨的算式。
    if (trimmedName.isEmpty) {
      throw const CalcFormulaValidationException('请给公式填写名称');
    }
    final String trimmedExpression = expression.trim();
    // 空算式没有可复用价值，直接拒绝。
    if (trimmedExpression.isEmpty) {
      throw const CalcFormulaValidationException('算式不能为空');
    }
    // 参数提取会复用求值器的词法规则，坏字符在这里暴露给编辑页。
    late final List<String> variables;
    // 参数只从统一表达式解析器取得，保证元数据和求值器使用同一语法。
    try {
      variables = calcExpressionVariables(trimmedExpression);
    } // 语法异常转换成编辑校验错误，调用方无需解释底层求值异常。
    on CalcException catch (error) {
      throw CalcFormulaValidationException(error.message);
    }
    // 没有自定义参数的算式只是常数表达式，不符合「填写参数后计算」的用途。
    if (variables.isEmpty) {
      throw const CalcFormulaValidationException('公式至少需要一个自定义参数，如 r、x');
    }
    // 显示位数只影响结果文本，明确限制到 double 可合理展示的范围。
    if (decimalPlaces != null && (decimalPlaces < 0 || decimalPlaces > 12)) {
      throw const CalcFormulaValidationException('结果小数位需为 0～12，或使用自动');
    }
    return CalcFormulaInput._(
      name: trimmedName,
      expression: trimmedExpression,
      variables: List<String>.unmodifiable(variables),
      hints: Map<String, String>.unmodifiable({
        // 仅保留表达式实际参数的说明，防止废弃参数残留。
        for (final name in variables) name: (hints[name] ?? '').trim(),
      }),
      units: Map<String, String>.unmodifiable({
        // 单位同样按实际参数裁剪，只作填写提示而不换算。
        for (final name in variables) name: (units[name] ?? '').trim(),
      }),
      decimalPlaces: decimalPlaces,
    );
  }
}

/// 公式校验失败的可显示原因，不把存储异常混进来。
class CalcFormulaValidationException implements Exception {
  /// 直接给用户看的原因。
  const CalcFormulaValidationException(this.message);
  final String message;

  /// 页面展示错误时取中文消息，不显示异常类型。
  @override
  String toString() => message;
}

/// 收藏数量上限，防止公式列表无限增长并保护本地存储。
abstract final class CalcFormulaRules {
  /// 最多保存 100 条命名公式。
  static const int maxFormulas = 100;

  /// 参数名只展示，不限制用户用哪个字母；长度上限只保护输入异常。
  static const int maxVariableLength = 32;
}
