// ─────────────────────────────────────────────────────────────
// 文件：lib/features/music/qrc_decoder.dart
// 职责：离线解密 QQ 音乐 .qrc 歌词并转换成项目使用的行级 LRC：兼容十六进制密文文本与
//       带 11 字节 QMC1 魔数的本地缓存；执行自定义 3DES、zlib 解压、读取 QrcInfos XML
//       中的 LyricContent，并去掉 QRC 的逐字时间标签。
// 对外入口：decodeQrcLyrics(List<int> bytes) → 标准 LRC 文本。
// 取舍：只解歌词文件，不处理加密音频、不联网；逐字时间被压成行级时间，
//       因为当前播放器与悬浮窗只做逐行高亮，不需要每个字单独上色。
// ─────────────────────────────────────────────────────────────

import 'dart:convert';

import 'package:archive/archive.dart';
import 'package:xml/xml.dart';

import 'lrc_domain.dart';

// #region QRC 固定常量
/// 本地缓存 QRC 的 11 字节魔数；带它的二进制需要先按 QMC1 表异或还原。
const List<int> _qmcMagic = <int>[
  0x98,
  0x25,
  0xb0,
  0xac,
  0xe3,
  0x02,
  0x83,
  0x68,
  0xe8,
  0xfc,
  0x6c,
];

/// QMC1 异或密钥表；本地 QRC 头部与正文都按偏移查这张表还原成十六进制文本。
const List<int> _qmc1Key = <int>[
  0xc3, 0x4a, 0xd6, 0xca, 0x90, 0x67, 0xf7, 0x52, 0xd8, 0xa1, 0x66, 0x62, 0x9f, 0x5b, 0x09, 0x00,
  0xc3, 0x5e, 0x95, 0x23, 0x9f, 0x13, 0x11, 0x7e, 0xd8, 0x92, 0x3f, 0xbc, 0x90, 0xbb, 0x74, 0x0e,
  0xc3, 0x47, 0x74, 0x3d, 0x90, 0xaa, 0x3f, 0x51, 0xd8, 0xf4, 0x11, 0x84, 0x9f, 0xde, 0x95, 0x1d,
  0xc3, 0xc6, 0x09, 0xd5, 0x9f, 0xfa, 0x66, 0xf9, 0xd8, 0xf0, 0xf7, 0xa0, 0x90, 0xa1, 0xd6, 0xf3,
  0xc3, 0xf3, 0xd6, 0xa1, 0x90, 0xa0, 0xf7, 0xf0, 0xd8, 0xf9, 0x66, 0xfa, 0x9f, 0xd5, 0x09, 0xc6,
  0xc3, 0x1d, 0x95, 0xde, 0x9f, 0x84, 0x11, 0xf4, 0xd8, 0x51, 0x3f, 0xaa, 0x90, 0x3d, 0x74, 0x47,
  0xc3, 0x0e, 0x74, 0xbb, 0x90, 0xbc, 0x3f, 0x92, 0xd8, 0x7e, 0x11, 0x13, 0x9f, 0x23, 0x95, 0x5e,
  0xc3, 0x00, 0x09, 0x5b, 0x9f, 0x62, 0x66, 0xa1, 0xd8, 0x52, 0xf7, 0x67, 0x90, 0xca, 0xd6, 0x4a,
];

/// QRC 3DES 使用的 24 字节密钥；按 ASCII 字符取码点即可还原字节。
const String _qqKey = '!@#)(*\$%123ZXC!@!@#)(NHL';

/// DES 初始置换的左半边取位表；与 QRC 定制 DES 的位编号一一对应。
const List<int> _ipLeftBits = <int>[
  57, 49, 41, 33, 25, 17, 9, 1, 59, 51, 43, 35, 27, 19, 11, 3,
  61, 53, 45, 37, 29, 21, 13, 5, 63, 55, 47, 39, 31, 23, 15, 7,
];

/// DES 初始置换的右半边取位表。
const List<int> _ipRightBits = <int>[
  56, 48, 40, 32, 24, 16, 8, 0, 58, 50, 42, 34, 26, 18, 10, 2,
  60, 52, 44, 36, 28, 20, 12, 4, 62, 54, 46, 38, 30, 22, 14, 6,
];

/// DES 每轮密钥循环左移位数表。
const List<int> _keyRndShift = <int>[
  1, 1, 2, 2, 2, 2, 2, 2, 1, 2, 2, 2, 2, 2, 2, 1,
];

/// DES 密钥置换 C 表。
const List<int> _keyPermC = <int>[
  56, 48, 40, 32, 24, 16, 8, 0, 57, 49, 41, 33, 25, 17, 9, 1,
  58, 50, 42, 34, 26, 18, 10, 2, 59, 51, 43, 35,
];

/// DES 密钥置换 D 表。
const List<int> _keyPermD = <int>[
  62, 54, 46, 38, 30, 22, 14, 6, 61, 53, 45, 37, 29, 21, 13, 5,
  60, 52, 44, 36, 28, 20, 12, 4, 27, 19, 11, 3,
];

/// DES 子密钥压缩置换表。
const List<int> _keyCompression = <int>[
  13, 16, 10, 23, 0, 4, 2, 27, 14, 5, 20, 9, 22, 18, 11, 3,
  25, 7, 15, 6, 26, 19, 12, 1, 40, 51, 30, 36, 46, 54, 29, 39,
  50, 44, 32, 47, 43, 48, 38, 55, 33, 52, 45, 41, 49, 35, 28, 31,
];

/// QRC 定制 DES 的 8 张 S 盒；按 QRC 的位编号顺序参与轮函数替换。
const List<List<int>> _desSBox = <List<int>>[
  <int>[
    14, 4, 13, 1, 2, 15, 11, 8, 3, 10, 6, 12, 5, 9, 0, 7, 0, 15, 7, 4, 14, 2, 13, 1,
    10, 6, 12, 11, 9, 5, 3, 8, 4, 1, 14, 8, 13, 6, 2, 11, 15, 12, 9, 7, 3, 10, 5, 0,
    15, 12, 8, 2, 4, 9, 1, 7, 5, 11, 3, 14, 10, 0, 6, 13,
  ],
  <int>[
    15, 1, 8, 14, 6, 11, 3, 4, 9, 7, 2, 13, 12, 0, 5, 10, 3, 13, 4, 7, 15, 2, 8, 15,
    12, 0, 1, 10, 6, 9, 11, 5, 0, 14, 7, 11, 10, 4, 13, 1, 5, 8, 12, 6, 9, 3, 2, 15,
    13, 8, 10, 1, 3, 15, 4, 2, 11, 6, 7, 12, 0, 5, 14, 9,
  ],
  <int>[
    10, 0, 9, 14, 6, 3, 15, 5, 1, 13, 12, 7, 11, 4, 2, 8, 13, 7, 0, 9, 3, 4, 6, 10,
    2, 8, 5, 14, 12, 11, 15, 1, 13, 6, 4, 9, 8, 15, 3, 0, 11, 1, 2, 12, 5, 10, 14, 7,
    1, 10, 13, 0, 6, 9, 8, 7, 4, 15, 14, 3, 11, 5, 2, 12,
  ],
  <int>[
    7, 13, 14, 3, 0, 6, 9, 10, 1, 2, 8, 5, 11, 12, 4, 15, 13, 8, 11, 5, 6, 15, 0, 3,
    4, 7, 2, 12, 1, 10, 14, 9, 10, 6, 9, 0, 12, 11, 7, 13, 15, 1, 3, 14, 5, 2, 8, 4,
    3, 15, 0, 6, 10, 10, 13, 8, 9, 4, 5, 11, 12, 7, 2, 14,
  ],
  <int>[
    2, 12, 4, 1, 7, 10, 11, 6, 8, 5, 3, 15, 13, 0, 14, 9, 14, 11, 2, 12, 4, 7, 13, 1,
    5, 0, 15, 10, 3, 9, 8, 6, 4, 2, 1, 11, 10, 13, 7, 8, 15, 9, 12, 5, 6, 3, 0, 14,
    11, 8, 12, 7, 1, 14, 2, 13, 6, 15, 0, 9, 10, 4, 5, 3,
  ],
  <int>[
    12, 1, 10, 15, 9, 2, 6, 8, 0, 13, 3, 4, 14, 7, 5, 11, 10, 15, 4, 2, 7, 12, 9, 5,
    6, 1, 13, 14, 0, 11, 3, 8, 9, 14, 15, 5, 2, 8, 12, 3, 7, 0, 4, 10, 1, 13, 11, 6,
    4, 3, 2, 12, 9, 5, 15, 10, 11, 14, 1, 7, 6, 0, 8, 13,
  ],
  <int>[
    4, 11, 2, 14, 15, 0, 8, 13, 3, 12, 9, 7, 5, 10, 6, 1, 13, 0, 11, 7, 4, 9, 1, 10,
    14, 3, 5, 12, 2, 15, 8, 6, 1, 4, 11, 13, 12, 3, 7, 14, 10, 15, 6, 8, 0, 5, 9, 2,
    6, 11, 13, 8, 1, 4, 10, 7, 9, 5, 0, 15, 14, 2, 3, 12,
  ],
  <int>[
    13, 2, 8, 4, 6, 15, 11, 1, 10, 9, 3, 14, 5, 0, 12, 7, 1, 15, 13, 8, 10, 3, 7, 4,
    12, 5, 6, 11, 0, 14, 9, 2, 7, 11, 4, 1, 9, 12, 14, 2, 0, 6, 10, 13, 15, 3, 5, 8,
    2, 1, 14, 7, 4, 10, 8, 13, 15, 12, 9, 0, 3, 5, 6, 11,
  ],
];
// #endregion

// #region 对外入口
/// 解密 QQ 音乐 .qrc 歌词文件并转换成标准 LRC 文本。
///
/// 兼容两种输入：QQ 音乐接口返回的十六进制密文文本，以及本地缓存中以 11 字节 QMC1
/// 魔数开头的二进制密文。全程在本机完成，不联网、不写文件；无法解密时抛 FormatException。
String decodeQrcLyrics(List<int> rawBytes) {
  // 空文件没有密文可解析，直接给出可读错误。
  if (rawBytes.isEmpty) throw const FormatException('QRC 文件为空。');
  final List<int> bytes = List<int>.from(rawBytes);
  // 本地缓存 QRC 带 11 字节 QMC1 魔数，异或还原并切头后就是二进制密文；
  // 接口导出的 QRC 则是十六进制文本，需要先转回密文字节。
  final List<int> cipher = _hasQmcMagic(bytes)
      ? _stripQmcHeader(bytes)
      : _decodeQrcHex(bytes);
  // QRC 密文按 8 字节块做 QQ 音乐变体 3DES 解密，再 zlib 解压成 XML。
  final List<int> inflated = _inflateQrc(_decryptQrcCipher(cipher));
  final String xmlText = utf8.decode(inflated, allowMalformed: true);
  // 从 XML 取 LyricContent，并把逐字时间压成标准 LRC 的行级时间。
  return _convertQrcContent(_extractQrcContent(xmlText));
}
// #endregion

// #region 输入归一化与解压
/// 判断输入是否以本地缓存 QRC 的 11 字节魔数开头。
bool _hasQmcMagic(List<int> bytes) {
  // 长度不足以容纳魔数时不可能是缓存格式。
  if (bytes.length < _qmcMagic.length) return false;
  // 逐字节比较，任一字节不同都按普通十六进制文本处理。
  for (int index = 0; index < _qmcMagic.length; index++) {
    if (bytes[index] != _qmcMagic[index]) return false;
  }
  return true;
}

/// 按 QMC1 固定密钥表异或还原本地缓存，并移掉魔数得到二进制密文。
List<int> _stripQmcHeader(List<int> bytes) {
  final List<int> data = List<int>.from(bytes);
  // 按原始偏移逐字节异或固定密钥表；超过 0x7FFF 后索引按 QMC1 规则回绕。
  for (int index = 0; index < data.length; index++) {
    final int keyIndex = index > 0x7FFF
        ? (index % 0x7FFF) & 0x7F
        : index & 0x7F;
    data[index] ^= _qmc1Key[keyIndex];
  }
  // 异或只是还原被伪装的十六进制文本；前 11 字节魔数不属于正文。
  return data.sublist(_qmcMagic.length);
}

/// 把十六进制 ASCII 字节解码为密文字节；去空白并校验格式。
List<int> _decodeQrcHex(List<int> bytes) {
  final String rawText;
  // 先按 ASCII 读成字符；遇到加密二进制或其他编码说明不是已知 QRC 形态。
  try {
    rawText = ascii.decode(bytes);
  } on FormatException {
    throw const FormatException('这不是有效的 QQ 音乐 QRC 歌词文件。');
  }
  // 去掉可能存在的换行/空白，QRC 十六进制正文本身不应含非十六进制字符。
  final String hexText = rawText.replaceAll(RegExp(r'\s+'), '');
  // 空串、奇数长度或非十六进制字符都不是可解的 QRC 密文。
  if (hexText.isEmpty ||
      hexText.length.isOdd ||
      !RegExp(r'^[0-9a-fA-F]+$').hasMatch(hexText)) {
    throw const FormatException('这不是有效的 QQ 音乐 QRC 歌词文件。');
  }
  final List<int> cipher = <int>[];
  // 每两个字符还原为一个密文字节。
  for (int index = 0; index < hexText.length; index += 2) {
    cipher.add(int.parse(hexText.substring(index, index + 2), radix: 16));
  }
  return cipher;
}

/// 用固定的 QQ 音乐密钥对密文逐块做自定义 3DES 解密；末块不足 8 字节时补零。
List<int> _decryptQrcCipher(List<int> cipher) {
  final List<List<List<int>>> schedules = _tripleDesDecryptSchedules();
  final List<int> plain = <int>[];
  // 每 8 字节为一组做 3DES 解密；不足一组时补零，解完再截回原长度。
  for (int offset = 0; offset < cipher.length; offset += 8) {
    final int end = offset + 8 <= cipher.length ? offset + 8 : cipher.length;
    final List<int> block = List<int>.filled(8, 0);
    // 将本组密文放进固定 8 字节块，末块缺少的字节保持 0。
    for (int index = offset; index < end; index++) {
      block[index - offset] = cipher[index];
    }
    final List<int> decrypted = _tripleDesBlock(block, schedules);
    // 只保留原密文实际存在的字节数，不把补齐的 0 输出到压缩流。
    plain.addAll(decrypted.sublist(0, end - offset));
  }
  return plain;
}

/// 对解密结果做 zlib 解压；失败时抛出对用户可读的格式错误。
List<int> _inflateQrc(List<int> compressed) {
  // 解密后是带 zlib 头的压缩流；archive 在纯 Dart 中展开，不调用系统命令。
  try {
    return ZLibDecoder().decodeBytes(compressed);
  } catch (_) {
    // 解压失败通常是文件损坏或并非此格式，给用户明确提示而不是崩溃。
    throw const FormatException('QRC 解密后的数据无法解压，文件可能损坏或版本不支持。');
  }
}
// #endregion

// #region XML 与逐字歌词转换
/// 从解密后的 QrcInfos XML 中取出 LyricContent 正文。
String _extractQrcContent(String xmlText) {
  final XmlDocument document;
  // XML 语法错误说明解密结果不是可识别的 QrcInfos 内容。
  try {
    document = XmlDocument.parse(xmlText);
  } on XmlParserException {
    throw const FormatException('QRC 解密后的内容不是有效的歌词文件。');
  }
  // QRC 的主歌词通常在 Lyric_1 的 LyricContent 属性，同时兼容小写属性名。
  for (final XmlElement element in document.findAllElements('Lyric_1')) {
    final String? content =
        element.getAttribute('LyricContent') ?? element.getAttribute('lyricContent');
    // 第一份非空 Lyric_1 就是主歌词；空属性继续找其它候选。
    if (content != null && content.trim().isNotEmpty) return content;
  }
  // 某些导出器把内容放在其它元素名上；再按属性名整体找一次兜底。
  for (final XmlElement element
      in document.descendants.whereType<XmlElement>()) {
    final String? content =
        element.getAttribute('LyricContent') ?? element.getAttribute('lyricContent');
    // 找到任一非空歌词正文即可使用，不限制外层元素名。
    if (content != null && content.trim().isNotEmpty) return content;
  }
  throw const FormatException('QRC 文件里没有找到歌词正文。');
}

/// 把 QRC 的 `[开始毫秒,时长]` 逐字行转成标准 LRC 行（去掉逐字括注，只保留行时间）。
String _convertQrcContent(String content) {
  final RegExp linePattern = RegExp(r'^\[(\d+),(\d+)\](.*)$');
  final RegExp wordPattern = RegExp(r'\(\d+,\d+\)');
  final StringBuffer buffer = StringBuffer();
  // QRC 逐字歌词每行以 [行开始毫秒,行时长] 开头，后续每个字带 (开始毫秒,时长)。
  for (final String rawLine in content.split(RegExp(r'\r?\n'))) {
    final String line = rawLine.trim();
    // 空行没有歌词，不需要写进转换结果。
    if (line.isEmpty) continue;
    final RegExpMatch? match = linePattern.firstMatch(line);
    // 非行级时间的标签（如 [ti:]、[offset:0]）原样保留给 LRC 解析器使用或忽略。
    if (match == null) {
      if (line.startsWith('[') && line.contains(':')) buffer.writeln(line);
      continue;
    }
    final int startMs = int.tryParse(match.group(1)!) ?? 0;
    // 去掉每个字的 (偏移,时长) 括注，只保留整行文字；当前播放器按行高亮即可。
    final String text = match.group(3)!.replaceAll(wordPattern, '').trim();
    // 只有逐字标签、没有可见文字的占位行不生成歌词。
    if (text.isEmpty) continue;
    buffer.writeln('[${formatLyricTimestamp(startMs)}]$text');
  }
  final String result = buffer.toString().trimRight();
  // 至少有一句带时间轴的歌词才认为解密成功，避免导入空文档覆盖原歌词。
  if (LrcDocument.parse(result) == null) {
    throw const FormatException('QRC 文件里没有可识别的歌词行。');
  }
  return result;
}
// #endregion

// #region QRC 定制 DES 基础运算
/// 按 DES 的位编号从输入字节中取出 1 位并放到结果的第 [c] 位。
int _bitNum(List<int> bytes, int b, int c) {
  final int byteIndex = (b ~/ 32) * 4 + 3 - (b % 32 ~/ 8);
  return ((bytes[byteIndex] >> (7 - b % 8)) & 1) << c;
}

/// 从 32 位状态的第 b 位（按高位计数）取出并放到结果的第 c 位。
int _bitNumIntr(int value, int b, int c) => ((value >> (31 - b)) & 1) << c;

/// 把 32 位状态左移后取最高位，再右移到结果的第 c 位。
int _bitNumIntl(int value, int b, int c) =>
    ((value << b) & 0x80000000) >> c;

/// 把 6 位地址折成 S 盒索引（把最低位折到最高位，匹配 QRC 的位布局）。
int _sBoxBit(int value) =>
    (value & 0x20) | ((value & 0x1f) >> 1) | ((value & 0x01) << 4);

/// 执行 QRC 版 DES 的初始置换，返回左右各 32 位的状态。
List<int> _initialPermutation(List<int> input) {
  int left = 0;
  int right = 0;
  // 从左、右两张置换表逐位取值，构造两半 32 位状态。
  for (int index = 0; index < 32; index++) {
    left |= _bitNum(input, _ipLeftBits[index], 31 - index);
    right |= _bitNum(input, _ipRightBits[index], 31 - index);
  }
  return <int>[left, right];
}

/// 逆初始置换：把左右 32 位状态还原成 8 字节密文块。
List<int> _inversePermutation(int s0, int s1) {
  final List<int> data = List<int>.filled(8, 0);
  data[3] = _bitNumIntr(s1, 7, 7) |
      _bitNumIntr(s0, 7, 6) |
      _bitNumIntr(s1, 15, 5) |
      _bitNumIntr(s0, 15, 4) |
      _bitNumIntr(s1, 23, 3) |
      _bitNumIntr(s0, 23, 2) |
      _bitNumIntr(s1, 31, 1) |
      _bitNumIntr(s0, 31, 0);
  data[2] = _bitNumIntr(s1, 6, 7) |
      _bitNumIntr(s0, 6, 6) |
      _bitNumIntr(s1, 14, 5) |
      _bitNumIntr(s0, 14, 4) |
      _bitNumIntr(s1, 22, 3) |
      _bitNumIntr(s0, 22, 2) |
      _bitNumIntr(s1, 30, 1) |
      _bitNumIntr(s0, 30, 0);
  data[1] = _bitNumIntr(s1, 5, 7) |
      _bitNumIntr(s0, 5, 6) |
      _bitNumIntr(s1, 13, 5) |
      _bitNumIntr(s0, 13, 4) |
      _bitNumIntr(s1, 21, 3) |
      _bitNumIntr(s0, 21, 2) |
      _bitNumIntr(s1, 29, 1) |
      _bitNumIntr(s0, 29, 0);
  data[0] = _bitNumIntr(s1, 4, 7) |
      _bitNumIntr(s0, 4, 6) |
      _bitNumIntr(s1, 12, 5) |
      _bitNumIntr(s0, 12, 4) |
      _bitNumIntr(s1, 20, 3) |
      _bitNumIntr(s0, 20, 2) |
      _bitNumIntr(s1, 28, 1) |
      _bitNumIntr(s0, 28, 0);
  data[7] = _bitNumIntr(s1, 3, 7) |
      _bitNumIntr(s0, 3, 6) |
      _bitNumIntr(s1, 11, 5) |
      _bitNumIntr(s0, 11, 4) |
      _bitNumIntr(s1, 19, 3) |
      _bitNumIntr(s0, 19, 2) |
      _bitNumIntr(s1, 27, 1) |
      _bitNumIntr(s0, 27, 0);
  data[6] = _bitNumIntr(s1, 2, 7) |
      _bitNumIntr(s0, 2, 6) |
      _bitNumIntr(s1, 10, 5) |
      _bitNumIntr(s0, 10, 4) |
      _bitNumIntr(s1, 18, 3) |
      _bitNumIntr(s0, 18, 2) |
      _bitNumIntr(s1, 26, 1) |
      _bitNumIntr(s0, 26, 0);
  data[5] = _bitNumIntr(s1, 1, 7) |
      _bitNumIntr(s0, 1, 6) |
      _bitNumIntr(s1, 9, 5) |
      _bitNumIntr(s0, 9, 4) |
      _bitNumIntr(s1, 17, 3) |
      _bitNumIntr(s0, 17, 2) |
      _bitNumIntr(s1, 25, 1) |
      _bitNumIntr(s0, 25, 0);
  data[4] = _bitNumIntr(s1, 0, 7) |
      _bitNumIntr(s0, 0, 6) |
      _bitNumIntr(s1, 8, 5) |
      _bitNumIntr(s0, 8, 4) |
      _bitNumIntr(s1, 16, 3) |
      _bitNumIntr(s0, 16, 2) |
      _bitNumIntr(s1, 24, 1) |
      _bitNumIntr(s0, 24, 0);
  return data;
}

/// DES 的轮函数：扩展置换、与子密钥异或、S 盒替换和 P 置换。
int _desF(int state, List<int> key) {
  final int t1 = _bitNumIntl(state, 31, 0) |
      ((state & 0xf0000000) >> 1) |
      _bitNumIntl(state, 4, 5) |
      _bitNumIntl(state, 3, 6) |
      ((state & 0x0f000000) >> 3) |
      _bitNumIntl(state, 8, 11) |
      _bitNumIntl(state, 7, 12) |
      ((state & 0x00f00000) >> 5) |
      _bitNumIntl(state, 12, 17) |
      _bitNumIntl(state, 11, 18) |
      ((state & 0x000f0000) >> 7) |
      _bitNumIntl(state, 16, 23);
  final int t2 = _bitNumIntl(state, 15, 0) |
      ((state & 0x0000f000) << 15) |
      _bitNumIntl(state, 20, 5) |
      _bitNumIntl(state, 19, 6) |
      ((state & 0x00000f00) << 13) |
      _bitNumIntl(state, 24, 11) |
      _bitNumIntl(state, 23, 12) |
      ((state & 0x000000f0) << 11) |
      _bitNumIntl(state, 28, 17) |
      _bitNumIntl(state, 27, 18) |
      ((state & 0x0000000f) << 9) |
      _bitNumIntl(state, 0, 23);
  final List<int> mixed = <int>[
    ((t1 >> 24) & 0xff) ^ key[0],
    ((t1 >> 16) & 0xff) ^ key[1],
    ((t1 >> 8) & 0xff) ^ key[2],
    ((t2 >> 24) & 0xff) ^ key[3],
    ((t2 >> 16) & 0xff) ^ key[4],
    ((t2 >> 8) & 0xff) ^ key[5],
  ];
  final int substituted =
      (_desSBox[0][_sBoxBit(mixed[0] >> 2)] << 28) |
      (_desSBox[1][_sBoxBit(((mixed[0] & 0x03) << 4) | (mixed[1] >> 4))] << 24) |
      (_desSBox[2][_sBoxBit(((mixed[1] & 0x0f) << 2) | (mixed[2] >> 6))] << 20) |
      (_desSBox[3][_sBoxBit(mixed[2] & 0x3f)] << 16) |
      (_desSBox[4][_sBoxBit(mixed[3] >> 2)] << 12) |
      (_desSBox[5][_sBoxBit(((mixed[3] & 0x03) << 4) | (mixed[4] >> 4))] << 8) |
      (_desSBox[6][_sBoxBit(((mixed[4] & 0x0f) << 2) | (mixed[5] >> 6))] << 4) |
      _desSBox[7][_sBoxBit(mixed[5] & 0x3f)];
  return (_bitNumIntl(substituted, 15, 0) |
          _bitNumIntl(substituted, 6, 1) |
          _bitNumIntl(substituted, 19, 2) |
          _bitNumIntl(substituted, 20, 3) |
          _bitNumIntl(substituted, 28, 4) |
          _bitNumIntl(substituted, 11, 5) |
          _bitNumIntl(substituted, 27, 6) |
          _bitNumIntl(substituted, 16, 7) |
          _bitNumIntl(substituted, 0, 8) |
          _bitNumIntl(substituted, 14, 9) |
          _bitNumIntl(substituted, 22, 10) |
          _bitNumIntl(substituted, 25, 11) |
          _bitNumIntl(substituted, 4, 12) |
          _bitNumIntl(substituted, 17, 13) |
          _bitNumIntl(substituted, 30, 14) |
          _bitNumIntl(substituted, 9, 15) |
          _bitNumIntl(substituted, 1, 16) |
          _bitNumIntl(substituted, 7, 17) |
          _bitNumIntl(substituted, 23, 18) |
          _bitNumIntl(substituted, 13, 19) |
          _bitNumIntl(substituted, 31, 20) |
          _bitNumIntl(substituted, 26, 21) |
          _bitNumIntl(substituted, 2, 22) |
          _bitNumIntl(substituted, 8, 23) |
          _bitNumIntl(substituted, 18, 24) |
          _bitNumIntl(substituted, 12, 25) |
          _bitNumIntl(substituted, 29, 26) |
          _bitNumIntl(substituted, 5, 27) |
          _bitNumIntl(substituted, 21, 28) |
          _bitNumIntl(substituted, 10, 29) |
          _bitNumIntl(substituted, 3, 30) |
          _bitNumIntl(substituted, 24, 31)) &
      0xffffffff;
}

/// 对单个 8 字节块执行 QRC 版 DES 运算；轮密钥顺序由调用方传入的子密钥决定。
List<int> _desCrypt(List<int> input, List<List<int>> schedule) {
  final List<int> state = _initialPermutation(input);
  int s0 = state[0];
  int s1 = state[1];
  // 前 15 轮交替更新左右半边。
  for (int round = 0; round < 15; round++) {
    final int previous = s1;
    s1 = _desF(s1, schedule[round]) ^ s0;
    s0 = previous;
  }
  // 最后一轮只更新左半边，然后做逆初始置换。
  s0 ^= _desF(s1, schedule[15]);
  return _inversePermutation(s0, s1);
}

/// 由 8 字节密钥生成 16 轮 DES 子密钥；[decrypt] 为真时按解密需求倒序排轮。
List<List<int>> _keySchedule(List<int> key, bool decrypt) {
  int c = 0;
  int d = 0;
  // 按 PC-1 表从密钥取 28+28 位。
  for (int index = 0; index < 28; index++) {
    c |= _bitNum(key, _keyPermC[index], 31 - index);
    d |= _bitNum(key, _keyPermD[index], 31 - index);
  }
  final List<List<int>> schedule = List<List<int>>.generate(
    16,
    (_) => List<int>.filled(6, 0),
  );
  // 16 轮循环左移并压缩置换，得到每轮 6 字节子密钥。
  for (int round = 0; round < 16; round++) {
    final int shift = _keyRndShift[round];
    c = ((c << shift) | (c >> (28 - shift))) & 0xfffffff0;
    d = ((d << shift) | (d >> (28 - shift))) & 0xfffffff0;
    final int target = decrypt ? 15 - round : round;
    final List<int> compressed = List<int>.filled(6, 0);
    // 前 24 位从 C 半区取、后 24 位从 D 半区取，拼成 48 位轮密钥。
    for (int j = 0; j < 24; j++) {
      compressed[j ~/ 8] |= _bitNumIntr(c, _keyCompression[j], 7 - (j % 8));
    }
    // 后 24 位的压缩表值减 27 是对 D 半区的下标修正。
    for (int j = 24; j < 48; j++) {
      compressed[j ~/ 8] |=
          _bitNumIntr(d, _keyCompression[j] - 27, 7 - (j % 8));
    }
    schedule[target] = compressed;
  }
  return schedule;
}

/// 生成 QRC 使用的 3DES 解密子密钥：K3 解密 → K2 加密 → K1 解密。
List<List<List<int>>> _tripleDesDecryptSchedules() {
  final List<int> key = _qqKey.codeUnits;
  // 24 字节密钥按 8 字节分成三份，解密顺序对应 K3/K2/K1。
  return <List<List<int>>>[
    _keySchedule(key.sublist(16, 24), true),
    _keySchedule(key.sublist(8, 16), false),
    _keySchedule(key.sublist(0, 8), true),
  ];
}

/// 对一个 8 字节块执行 3DES-EDE 解密。
List<int> _tripleDesBlock(List<int> input, List<List<List<int>>> schedules) {
  final List<int> first = _desCrypt(input, schedules[0]);
  final List<int> second = _desCrypt(first, schedules[1]);
  return _desCrypt(second, schedules[2]);
}
// #endregion
