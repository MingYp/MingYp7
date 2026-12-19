// 职责：计算表单的纯数字解析与输入约束，不访问 Flutter、文件或数据库。
// 对外入口：CalcNumberInput、parseCalcNumber。
// 取舍：保留用户原文，不通过删字符把无效粘贴改成另一个有效数值；零与输入失败分开。

// #region 输入结果
/// 数字和错误互斥，调用方只有在 error 为空时才允许继续计算。
class CalcNumberInput {
  /// 有效输入保留解析值，避免页面再次解析时使用不同默认值。
  const CalcNumberInput.valid(double number) : value = number, error = null;

  /// 无效或尚未填完的输入没有数值，不能被当作有效的零。
  const CalcNumberInput.invalid(String message) : value = null, error = message;

  /// 仅有效输入存在；页面必须先判断错误再读取。
  final double? value;

  /// 供输入框和结果区共同展示的原因，不需要弹窗打断打字。
  final String? error;
}
// #endregion

// #region 纯解析
/// 接收完整十进制原文并校验可选约束，拒绝非有限值与未完成的符号。
CalcNumberInput parseCalcNumber(
  String text, {
  double? min,
  double? max,
  bool whole = false,
}) {
  final String trimmed = text.trim();
  // 清空输入代表正在填写，不以零产生看似有效的结果。
  if (trimmed.isEmpty) {
    return const CalcNumberInput.invalid('请填写数值');
  }
  // 表单只接受十进制数，完整匹配可识别重复小数点和粘贴进来的额外文字。
  if (!RegExp(r'^[+-]?(?:\d+(?:\.\d*)?|\.\d+)$').hasMatch(trimmed)) {
    return const CalcNumberInput.invalid('请输入完整有效的数字');
  }
  final double? value = double.tryParse(trimmed);
  // 过大的小数可能解析为无穷，提前拒绝，避免取整或金额格式化抛异常。
  if (value == null || !value.isFinite) {
    return const CalcNumberInput.invalid('数值超出计算范围');
  }
  // 期数等离散字段不允许四舍五入后悄悄参与计算。
  if (whole && value.truncateToDouble() != value) {
    return const CalcNumberInput.invalid('请输入整数');
  }
  // 只有具体业务传入下界才限制负数，单位换算等仍保留原有带符号能力。
  if (min != null && value < min) {
    return CalcNumberInput.invalid('数值不能小于 $min');
  }
  // 上界用于金额表示范围与本地明细数量保护，不静默截断用户输入。
  if (max != null && value > max) {
    return CalcNumberInput.invalid('数值不能大于 $max');
  }
  return CalcNumberInput.valid(value);
}
// #endregion
