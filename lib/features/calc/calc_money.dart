// ─────────────────────────────────────────────────────────────
// 文件：lib/features/calc/calc_money.dart
// 职责：金额在「元」和「分」之间换算与千分位显示；纯函数，不依赖界面。
// 对外入口：yuanToFen、fenToYuan、formatFen、formatYuan。
// 取舍：内部一律用整数分，避免浮点累加误差；只在输入/显示边界换算。
// ─────────────────────────────────────────────────────────────

// #region 换算
/// 元转分：四舍五入到整分，负数同样按绝对值取整后补回符号。
int yuanToFen(double yuan) => (yuan * 100).round();

/// 分转元：仅用于显示或与利率相乘，不把结果再存回整数分。
double fenToYuan(int fen) => fen / 100;
// #endregion

// #region 显示
/// 分转带千分位和两位小数的字符串，例如 1234567 → `12,345.67`。
String formatFen(int fen) {
  final bool negative = fen < 0;
  final int abs = fen.abs();
  final int integer = abs ~/ 100;
  final int fraction = abs % 100;
  final String grouped = _groupDigits('$integer');
  final String body = '$grouped.${fraction.toString().padLeft(2, '0')}';
  return negative ? '-$body' : body;
}

/// 元转显示字符串：先四舍五入到分，再套用同一个千分位规则。
String formatYuan(double yuan) => formatFen(yuanToFen(yuan));

// 从右往左每三位插一个逗号；整数部分不足四位时原样返回。
String _groupDigits(String digits) {
  if (digits.length <= 3) return digits;
  final StringBuffer buffer = StringBuffer();
  final int lead = digits.length % 3;
  if (lead > 0) buffer.write(digits.substring(0, lead));
  for (int i = lead; i < digits.length; i += 3) {
    if (buffer.isNotEmpty) buffer.write(',');
    buffer.write(digits.substring(i, i + 3));
  }
  return buffer.toString();
}
// #endregion
