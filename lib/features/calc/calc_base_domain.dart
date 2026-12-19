// ─────────────────────────────────────────────────────────────
// 文件：lib/features/calc/calc_base_domain.dart
// 职责：二进制、八进制、十进制、十六进制的整数互转；纯函数，不依赖界面。
// 对外入口：BaseConversionResult、convertBaseNumber。
// 取舍：用 BigInt 支持超过 64 位的大整数，不因超出 int 范围就报错；
//       输入允许常见前缀（0b/0o/0x）与正负号，但要求整串都是当前进制的数字。
// ─────────────────────────────────────────────────────────────

// #region 结果模型
/// 一次进制转换的结果：成功时同时给出四种进制，失败时只给原因。
class BaseConversionResult {
  /// 有效转换结果：四个字段都由同一个 BigInt 生成，保证彼此一致。
  const BaseConversionResult.valid({
    required this.binary,
    required this.octal,
    required this.decimal,
    required this.hexadecimal,
  }) : error = null;

  /// 无效输入：不产生任何进制文本，避免界面显示上一次的旧结果。
  const BaseConversionResult.invalid(this.error)
    : binary = null,
      octal = null,
      decimal = null,
      hexadecimal = null;

  /// 二进制文本，负数带前导负号。
  final String? binary;

  /// 八进制文本。
  final String? octal;

  /// 十进制文本。
  final String? decimal;

  /// 十六进制文本，字母统一大写便于阅读。
  final String? hexadecimal;

  /// 无效时的中文原因；有效时为 null。
  final String? error;
}
// #endregion

// #region 转换
// 各进制允许的数字集合，用于在交给 BigInt 之前给出更具体的错误提示。
const Map<int, String> _allowedDigits = <int, String>{
  2: '01',
  8: '01234567',
  10: '0123456789',
  16: '0123456789abcdefABCDEF',
};

/// 把 [input] 当作 [fromBase] 进制整数，转换为二/八/十/十六进制文本。
BaseConversionResult convertBaseNumber(String input, int fromBase) {
  // 只支持这四种常用进制，传错时直接拒绝而不是悄悄当作十进制。
  final String? allowed = _allowedDigits[fromBase];
  // 未知进制没有数字集合可用，直接拒绝并提示支持的范围。
  if (allowed == null) return const BaseConversionResult.invalid('只支持二、八、十、十六进制');
  String normalized = input.trim().replaceAll('_', '');
  // 空输入代表尚未填写，不能当成 0 输出四个看似有效的结果。
  if (normalized.isEmpty) return const BaseConversionResult.invalid('请填写要转换的整数');
  // 允许带与当前进制一致的前缀，方便直接粘贴程序里的字面量。
  final String lower = normalized.toLowerCase();
  // 前缀表集中声明，避免在分支里重复硬编码；十进制没有前缀。
  const Map<int, String> prefixes = <int, String>{2: '0b', 8: '0o', 16: '0x'};
  final String prefix = prefixes[fromBase] ?? '';
  // 只有前缀与当前进制一致时才剥离，防止把十进制里的「0x」误当合法输入。
  if (prefix.isNotEmpty && lower.startsWith(prefix)) {
    normalized = normalized.substring(2);
  }
  // 单独处理正负号，再逐字符核对是否属于当前进制。
  String sign = '';
  String digits = normalized;
  // 正负号单独剥离，真正的数字部分留给下面逐字符核对。
  if (digits.startsWith('-') || digits.startsWith('+')) {
    sign = digits.startsWith('-') ? '-' : '';
    digits = digits.substring(1);
  }
  // 只有符号没有数字不算有效输入，不能当成零处理。
  if (digits.isEmpty) return const BaseConversionResult.invalid('请填写要转换的整数');
  // 限制位数防止构造超大 BigInt 拖慢界面，超限时明确提示。
  if (digits.length > 256) return const BaseConversionResult.invalid('整数过长，最多 256 位');
  // 逐字符检查可把「12 是几进制」这类错误定位到具体进制，而不是笼统的解析失败。
  for (int index = 0; index < digits.length; index++) {
    // 发现不属于当前进制的字符立即指出具体字符，便于用户修正。
    if (!allowed.contains(digits[index])) {
      return BaseConversionResult.invalid('「${digits[index]}」不是 $fromBase 进制数字');
    }
  }
  final BigInt value = BigInt.parse('$sign$digits', radix: fromBase);
  // 负零没有意义，统一按 0 输出，避免出现「-0」这种结果。
  final BigInt canonical = value == BigInt.zero ? BigInt.zero : value;
  return BaseConversionResult.valid(
    binary: canonical.toRadixString(2),
    octal: canonical.toRadixString(8),
    decimal: canonical.toRadixString(10),
    hexadecimal: canonical.toRadixString(16).toUpperCase(),
  );
}
// #endregion
