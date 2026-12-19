// ─────────────────────────────────────────────────────────────
// 文件：lib/features/calc/calc_char_domain.dart
// 职责：字符与 ASCII、Unicode 码点、UTF-8 字节互查的纯函数。
// 对外入口：CharEncodingInfo、describeFirstCharacter、parseCodePointInput、decodeUtf8Hex、formatUtf8Hex。
// 取舍：只处理 Unicode 标量值，拒绝代理项（0xD800～0xDFFF）这类单独无意义的码点；
//       UTF-8 解码严格校验，坏字节直接返回 null 让界面提示，而不是显示替换字符。
// ─────────────────────────────────────────────────────────────

import 'dart:convert';

// #region 字符信息
/// 单个字符的编码信息：字符本身、码点、UTF-8 字节与可选 ASCII 码。
class CharEncodingInfo {
  /// 构造：所有字段由同一个 Unicode 标量值推导，保证彼此一致。
  const CharEncodingInfo({
    required this.character,
    required this.codePoint,
    required this.utf8Bytes,
    required this.ascii,
  });

  /// 字符本身（可能是占两个 UTF-16 码元的扩展字符）。
  final String character;

  /// Unicode 码点，例如「中」为 0x4E2D。
  final int codePoint;

  /// UTF-8 编码字节序列。
  final List<int> utf8Bytes;

  /// ASCII 码（0～127）；非 ASCII 字符为 null。
  final int? ascii;
}

/// 取文本的第一个 Unicode 标量值并给出编码信息；空文本返回 null。
CharEncodingInfo? describeFirstCharacter(String text) {
  // 空串没有字符可描述，返回 null 由页面提示用户输入。
  if (text.isEmpty) return null;
  final RuneIterator iterator = text.runes.iterator;
  // 正常情况下非空文本一定能取到第一个 rune，防御性检查避免对无效迭代器取值。
  if (!iterator.moveNext()) return null;
  final int rune = iterator.current;
  final List<int> bytes = utf8.encode(String.fromCharCode(rune));
  return CharEncodingInfo(
    character: String.fromCharCode(rune),
    codePoint: rune,
    utf8Bytes: List<int>.unmodifiable(bytes),
    ascii: rune <= 0x7F ? rune : null,
  );
}

/// 把字节序列写成空格分隔的两位大写十六进制，例如「E4 B8 AD」。
String formatUtf8Hex(List<int> bytes) => bytes
    .map((int byte) => byte.toRadixString(16).toUpperCase().padLeft(2, '0'))
    .join(' ');

/// 把码点写成「U+XXXX」形式；至少补足四位，扩展区按实际位数显示。
String formatCodePoint(int codePoint) =>
    'U+${codePoint.toRadixString(16).toUpperCase().padLeft(4, '0')}';
// #endregion

// #region 反向查询
/// 解析码点输入：支持 U+4E2D、0x4E2D、十六进制（含 a-f）或十进制 20013；无效返回 null。
int? parseCodePointInput(String text) {
  String normalized = text.trim();
  // 空输入代表尚未填写，不能当作码点 0（NUL 控制字符）返回。
  if (normalized.isEmpty) return null;
  bool hexadecimal = false;
  // 显式前缀明确表示十六进制；去掉前缀后只保留数字部分。
  if (normalized.toUpperCase().startsWith('U+')) {
    normalized = normalized.substring(2);
    hexadecimal = true;
  // 「0x」前缀同样明确表示十六进制，去掉后交给 BigInt 解析。
  } else if (normalized.startsWith('0x') || normalized.startsWith('0X')) {
    normalized = normalized.substring(2);
    hexadecimal = true;
  // 没有前缀但出现 a-f，说明用户显然想输入十六进制码点。
  } else if (RegExp(r'[a-fA-F]').hasMatch(normalized)) {
    hexadecimal = true;
  }
  final BigInt? value = BigInt.tryParse(normalized, radix: hexadecimal ? 16 : 10);
  // 非数字或超出 Unicode 最大码点 0x10FFFF 都视为无效。
  if (value == null || value < BigInt.zero || value > BigInt.from(0x10FFFF)) {
    return null;
  }
  final int codePoint = value.toInt();
  // 代理项码点不能单独表示字符，输入后拒绝以免显示乱码。
  if (codePoint >= 0xD800 && codePoint <= 0xDFFF) return null;
  return codePoint;
}

/// 把 UTF-8 十六进制字节（如「E4 B8 AD」）解码为文本；格式错误返回 null。
String? decodeUtf8Hex(String text) {
  // 先去掉常见分隔符与 0x 前缀，允许用户从调试工具里直接粘贴。
  final String cleaned = text
      .replaceAll(RegExp(r'0[xX]'), '')
      .replaceAll(RegExp(r'[\s,;:]+'), '');
  // 空输入、奇数个十六进制数字或含非十六进制字符都无法组成字节。
  if (cleaned.isEmpty || cleaned.length.isOdd || !RegExp(r'^[0-9a-fA-F]+$').hasMatch(cleaned)) {
    return null;
  }
  final List<int> bytes = <int>[];
  // 每两个十六进制数字组成一个字节。
  for (int index = 0; index < cleaned.length; index += 2) {
    bytes.add(int.parse(cleaned.substring(index, index + 2), radix: 16));
  }
  // 严格 UTF-8 解码：坏字节序列抛出 FormatException，由这里转成 null。
  try {
    return utf8.decode(bytes, allowMalformed: false);
  // 捕获解码失败并返回 null，让页面提示格式问题而不是显示乱码。
  } on FormatException {
    return null;
  }
}
// #endregion
