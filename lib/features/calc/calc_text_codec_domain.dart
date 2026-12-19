// ─────────────────────────────────────────────────────────────
// 文件：lib/features/calc/calc_text_codec_domain.dart
// 职责：Base64、URL 编码与 HTML 实体的文本编解码纯函数。
// 对外入口：TextCodecResult、encodeBase64Text、decodeBase64Text、encodeUrlText、decodeUrlText、encodeHtmlText、decodeHtmlText。
// 取舍：Base64 按 UTF-8 文本处理并严格解码；URL 用 Uri.encodeComponent 的组件口径；
//       HTML 只还原常见命名实体与合法数字实体，不认识的实体原样保留，不猜含义。
// ─────────────────────────────────────────────────────────────

import 'dart:convert';

// #region 结果模型
/// 编解码结果：成功给 output，失败给 error，两者互斥。
class TextCodecResult {
  /// 有效结果：输出文本可以为空串，调用方用 error 判断是否成功。
  const TextCodecResult.valid(this.output) : error = null;

  /// 无效输入：不返回部分输出，避免复制到不完整的结果。
  const TextCodecResult.invalid(this.error) : output = null;

  /// 成功时的输出文本；失败时为 null。
  final String? output;

  /// 失败时的中文原因；成功时为 null。
  final String? error;
}
// #endregion

// #region Base64
/// 把普通文本按 UTF-8 编码为 Base64 文本；空输入返回提示。
TextCodecResult encodeBase64Text(String input) {
  // 空输入没有可编码内容，提示用户填写而不是输出空串。
  if (input.isEmpty) return const TextCodecResult.invalid('请填写要编码的文本');
  return TextCodecResult.valid(base64.encode(utf8.encode(input)));
}

/// 把 Base64 文本解码为 UTF-8 文本；格式或字节非法时返回原因。
TextCodecResult decodeBase64Text(String input) {
  // 粘贴的 Base64 常带换行或空格，先全部去掉再解码。
  final String normalized = input.replaceAll(RegExp(r'\s+'), '');
  // 去掉空白后为空说明尚未填写，直接提示。
  if (normalized.isEmpty) return const TextCodecResult.invalid('请填写要解码的 Base64 文本');
  try {
    // 先规范化补齐填充，再解码字节并严格按 UTF-8 还原文本。
    final List<int> bytes = base64.decode(base64.normalize(normalized));
    return TextCodecResult.valid(utf8.decode(bytes));
  } on FormatException {
    // 非 Base64 字符、错误填充或解出的字节不是合法 UTF-8 都归为格式错误。
    return const TextCodecResult.invalid('Base64 格式无效，或解码结果不是 UTF-8 文本');
  }
}
// #endregion

// #region URL 编码
/// 把文本编码为可安全放进 URL 查询参数的组件形式。
TextCodecResult encodeUrlText(String input) {
  // 空输入提示填写，避免用户误以为编码失败。
  if (input.isEmpty) return const TextCodecResult.invalid('请填写要编码的文本');
  return TextCodecResult.valid(Uri.encodeComponent(input));
}

/// 把 URL 组件编码还原为原文；非法百分号序列返回原因。
TextCodecResult decodeUrlText(String input) {
  // 空输入没有可解码内容，提示用户填写。
  if (input.isEmpty) return const TextCodecResult.invalid('请填写要解码的 URL 编码文本');
  // Uri.decodeComponent 对非法百分号或非法 UTF-8 抛 ArgumentError，这里转为提示。
  try {
    return TextCodecResult.valid(Uri.decodeComponent(input));
  } on ArgumentError {
    // % 后不足两位十六进制数或不是合法 UTF-8 时，Uri 会抛出参数错误。
    return const TextCodecResult.invalid('URL 编码格式无效，例如 % 后应跟两位十六进制数');
  }
}
// #endregion

// #region HTML 实体
/// 把文本中的 HTML 特殊字符转义为命名实体，防止放进网页时被当成标签。
TextCodecResult encodeHtmlText(String input) {
  // 空输入提示填写，不输出空串。
  if (input.isEmpty) return const TextCodecResult.invalid('请填写要编码的文本');
  // 必须先替换 & 再替换其他字符，否则会把新生成的 &amp; 再转义一次。
  final String escaped = input
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('"', '&quot;')
      .replaceAll("'", '&#39;');
  return TextCodecResult.valid(escaped);
}

// 常见 HTML 命名实体表；键统一小写，匹配时先把实体名转小写再查。
const Map<String, String> _htmlNamedEntities = <String, String>{
  'amp': '&',
  'lt': '<',
  'gt': '>',
  'quot': '"',
  'apos': "'",
  'nbsp': '\u00A0',
  'copy': '©',
  'reg': '®',
  'trade': '™',
  'hellip': '…',
  'mdash': '—',
  'ndash': '–',
  'ldquo': '“',
  'rdquo': '”',
  'lsquo': '‘',
  'rsquo': '’',
  'times': '×',
  'divide': '÷',
  'yen': '¥',
  'euro': '€',
  'pound': '£',
  'deg': '°',
  'middot': '·',
  'bull': '•',
};

/// 把文本中的常见命名实体与合法数字实体还原为字符；无法识别的实体原样保留。
TextCodecResult decodeHtmlText(String input) {
  // 空输入提示填写，不返回空串。
  if (input.isEmpty) return const TextCodecResult.invalid('请填写要解码的 HTML 文本');
  final RegExp entity = RegExp(r'&(#[xX][0-9a-fA-F]+|#\d+|[a-zA-Z][a-zA-Z0-9]+);');
  final String output = input.replaceAllMapped(entity, (Match match) {
    final String body = match.group(1)!;
    // 数字实体：&#十进制; 或 &#x十六进制;，需要校验码点范围。
    if (body.startsWith('#')) {
      final bool hexadecimal = body.length > 1 && (body[1] == 'x' || body[1] == 'X');
      final String digits = hexadecimal ? body.substring(2) : body.substring(1);
      final BigInt? value = BigInt.tryParse(digits, radix: hexadecimal ? 16 : 10);
      // 超出 Unicode 范围或代理项无法组成合法字符，保持原实体文本不变。
      if (value == null || value < BigInt.zero || value > BigInt.from(0x10FFFF)) {
        return match.group(0)!;
      }
      final int codePoint = value.toInt();
      // 代理项码点不能单独成字，保留原实体文本比输出乱码更诚实。
      if (codePoint >= 0xD800 && codePoint <= 0xDFFF) return match.group(0)!;
      return String.fromCharCode(codePoint);
    }
    // 命名实体：不区分大小写查表，不认识的保持原样而不是替换成空。
    return _htmlNamedEntities[body.toLowerCase()] ?? match.group(0)!;
  });
  return TextCodecResult.valid(output);
}
// #endregion
