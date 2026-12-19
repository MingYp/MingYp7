// ─────────────────────────────────────────────────────────────
// 文件：lib/features/calc/calc_json_domain.dart
// 职责：JSON 语法检查、格式化与压缩的纯函数，给出出错的行列位置。
// 对外入口：JsonFormatResult、transformJson。
// 取舍：用 dart:convert 解析与重排，不自行实现宽松 JSON 规则；
//       出错位置按原始文本逐字符换算成行列（都从 1 开始），不依赖任何界面。
// ─────────────────────────────────────────────────────────────

import 'dart:convert';

// #region 结果模型
/// JSON 处理结果：成功时 formatted 有值，失败时 error 与 line/column 指出位置。
class JsonFormatResult {
  /// 有效结果：排版或压缩后的完整文本。
  const JsonFormatResult.valid(this.formatted)
    : error = null,
      line = null,
      column = null;

  /// 无效结果：错误说明，能定位时附带从 1 开始的行号与列号。
  const JsonFormatResult.invalid(this.error, {this.line, this.column})
    : formatted = null;

  /// 成功时的输出文本；失败时为 null。
  final String? formatted;

  /// 失败时的错误说明；成功时为 null。
  final String? error;

  /// 出错行号（从 1 开始）；无法确定偏移时为 null。
  final int? line;

  /// 出错列号（从 1 开始）；无法确定偏移时为 null。
  final int? column;
}
// #endregion

// #region 转换
/// 解析并重新输出 JSON；[pretty] 为 true 时两空格缩进，否则压缩为一行。
JsonFormatResult transformJson(String input, {required bool pretty}) {
  // 全空白输入没有 JSON 可解析，直接提示粘贴内容。
  if (input.trim().isEmpty) return const JsonFormatResult.invalid('请粘贴 JSON 内容');
  // dart:convert 对非法语法抛 FormatException，这里转成带行列的结果对象。
  try {
    final Object? decoded = jsonDecode(input);
    // 只重排语法结构，不修改任何字符串值或数字精度；重复键按标准保留最后一个。
    final String text = pretty
        ? const JsonEncoder.withIndent('  ').convert(decoded)
        : jsonEncode(decoded);
    return JsonFormatResult.valid(text);
  } on FormatException catch (error) {
    // 偏移量来自原始输入；越界时夹回有效范围，避免 substring 抛异常。
    final int offset = (error.offset ?? 0).clamp(0, input.length).toInt();
    int line = 1;
    int column = 1;
    // 逐字符扫描到出错偏移之前：每遇换行行号加一、列号归 1，其余列号加一。
    for (int index = 0; index < offset; index++) {
      // 遇到换行符就把行号加一、列号归 1，进入下一行的开头。
      if (input.codeUnitAt(index) == 0x0A) {
        line++;
        column = 1;
      // 普通字符只推进列号，行号保持不变。
      } else {
        column++;
      }
    }
    return JsonFormatResult.invalid(
      'JSON 语法错误：${error.message}',
      line: line,
      column: column,
    );
  }
}
// #endregion
