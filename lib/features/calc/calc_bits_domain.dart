// ─────────────────────────────────────────────────────────────
// 文件：lib/features/calc/calc_bits_domain.dart
// 职责：64 位无符号整数位运算的纯函数：与、或、异或、取反、左移、右移。
// 对外入口：BitValue、BitOpsResult、parseBitOperand、parseBitShift、computeBitOps。
// 取舍：用 BigInt 做精确的 64 位掩码运算，避免 Dart 整数在不同平台上的位宽差异；
//       只接受 0～2^64−1 的非负操作数，语义固定为无符号，不做补码有符号解释。
// ─────────────────────────────────────────────────────────────

// #region 结果模型
/// 一个位运算结果的三种常用进制文本。
class BitValue {
  /// 构造：三个文本都由同一个 64 位结果生成，彼此等价。
  const BitValue({
    required this.decimal,
    required this.hexadecimal,
    required this.binary,
  });

  /// 十进制文本。
  final String decimal;

  /// 带 0x 前缀、补足 16 位的大写十六进制文本。
  final String hexadecimal;

  /// 补足 64 位的二进制文本。
  final String binary;
}

/// 全部位运算的结果集合。
class BitOpsResult {
  /// 构造：六个运算在同一输入上算出，避免页面重复计算。
  const BitOpsResult({
    required this.andValue,
    required this.orValue,
    required this.xorValue,
    required this.notValue,
    required this.shlValue,
    required this.shrValue,
  });

  /// A AND B（按位与）。
  final BitValue andValue;

  /// A OR B（按位或）。
  final BitValue orValue;

  /// A XOR B（按位异或）。
  final BitValue xorValue;

  /// NOT A（64 位按位取反）。
  final BitValue notValue;

  /// A 左移指定位数。
  final BitValue shlValue;

  /// A 无符号右移指定位数。
  final BitValue shrValue;

  /// 按页面展示顺序给出运算名称与结果，避免界面自己维护一份顺序。
  List<(String, BitValue)> get entries => <(String, BitValue)>[
    ('A AND B（按位与）', andValue),
    ('A OR B（按位或）', orValue),
    ('A XOR B（按位异或）', xorValue),
    ('NOT A（64 位按位取反）', notValue),
    ('A 左移指定位数', shlValue),
    ('A 无符号右移指定位数', shrValue),
  ];
}
// #endregion

// #region 解析
// 64 位无符号掩码与最大值：所有结果都按 2^64 取模。
final BigInt _bitMask = (BigInt.one << 64) - BigInt.one;

/// 解析操作数：支持十进制与 0x 十六进制，允许下划线分隔；超出 64 位无符号范围返回 null。
BigInt? parseBitOperand(String text) {
  final String normalized = text.trim().replaceAll('_', '');
  // 空输入代表尚未填写，不能当作 0 参与运算。
  if (normalized.isEmpty) return null;
  final bool hexadecimal = normalized.startsWith('0x') || normalized.startsWith('0X');
  final String digits = hexadecimal ? normalized.substring(2) : normalized;
  // 只接受纯数字（或十六进制数字），负号、小数、空格都不符合无符号整数输入。
  if (!RegExp(hexadecimal ? r'^[0-9a-fA-F]+$' : r'^[0-9]+$').hasMatch(digits)) {
    return null;
  }
  final BigInt? value = BigInt.tryParse(digits, radix: hexadecimal ? 16 : 10);
  // 超出 2^64−1 的值无法按 64 位运算，返回 null 让界面提示范围。
  if (value == null || value < BigInt.zero || value > _bitMask) return null;
  return value;
}

/// 解析移位位数：只接受 0～63 的十进制整数，其余返回 null。
int? parseBitShift(String text) {
  final String trimmed = text.trim();
  // 只接受纯十进制数字，避免「4 位」这类文字被误解析。
  if (!RegExp(r'^\d+$').hasMatch(trimmed)) return null;
  final int? value = int.tryParse(trimmed);
  // 超过 63 的移位在 64 位语义下结果恒为 0，直接拒绝让用户输入有意义的位数。
  if (value == null || value < 0 || value > 63) return null;
  return value;
}
// #endregion

// #region 计算
/// 把 64 位无符号结果格式化为十进制、十六进制与二进制文本。
BitValue _formatBits(BigInt value) {
  final BigInt masked = value & _bitMask;
  return BitValue(
    decimal: masked.toString(),
    hexadecimal: '0x${masked.toRadixString(16).toUpperCase().padLeft(16, '0')}',
    binary: masked.toRadixString(2).padLeft(64, '0'),
  );
}

/// 计算 A 与 B 的六种 64 位无符号位运算结果。
BitOpsResult computeBitOps({
  required BigInt a,
  required BigInt b,
  required int shift,
}) {
  // 先对输入做一次掩码，保证即使调用方传入更大值也只在 64 位内运算。
  final BigInt left = a & _bitMask;
  final BigInt right = b & _bitMask;
  return BitOpsResult(
    andValue: _formatBits(left & right),
    orValue: _formatBits(left | right),
    xorValue: _formatBits(left ^ right),
    // BigInt 的 ~ 是无限位补码，必须再与 64 位掩码相与才是 64 位取反。
    notValue: _formatBits((~left) & _bitMask),
    // 左移后高位可能超出 64 位，用掩码丢弃溢出位。
    shlValue: _formatBits((left << shift) & _bitMask),
    // 左操作数为非负，>> 即无符号逻辑右移，高位自动补 0。
    shrValue: _formatBits(left >> shift),
  );
}
// #endregion
