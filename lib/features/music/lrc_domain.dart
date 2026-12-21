// ─────────────────────────────────────────────────────────────
// 文件：lib/features/music/lrc_domain.dart
// 职责：解码 LRC 歌词字节、解析歌词文本并按播放位置查找当前行；纯 Dart、无 IO、无 Flutter 依赖。
// 对外入口：decodeLyricsBytes、plainLyricLines、formatLyricTimestamp、parseLyricTimestamp、
//           buildTimedLrc、LrcLine、LrcDocument.parse、LrcDocument.indexAt、LrcDocument.textAt。
// 取舍：只支持最常见的「[分:秒.毫秒]歌词」和 [offset] 标签；不渲染翻译行、
//       不执行富文本，也不猜测没有时间标签的纯文本歌词。
// ─────────────────────────────────────────────────────────────

import 'dart:convert';

import 'package:fast_gbk/fast_gbk.dart';

// #region 歌词字节解码
/// 把用户选中的 `.lrc` 文件字节解码成文本：先严格按 UTF-8，失败再回退到 GBK。
///
/// 中文歌词常见 UTF-8 与 GBK 两种编码；先用严格 UTF-8 试探可避免正常字节被错误解成乱码。
/// 开头的 UTF-8 BOM 会被去掉，防止第一行歌词带上不可见字符导致时间标签匹配异常。
String decodeLyricsBytes(List<int> bytes) {
  String text;
  // 先严格解码 UTF-8：合法时完整保留中文与时间标签，典型 GBK 字节会抛 FormatException。
  try {
    text = utf8.decode(bytes);
  } on FormatException {
    // UTF-8 非法时按旧歌词文件常见的 GBK 容错解码，坏字节用替换字符而不是让导入失败。
    text = gbk.decode(bytes, allowMalformed: true);
  }
  // Windows 记事本保存的 UTF-8 歌词常带 BOM，去掉后才能让首行时间标签被正常解析。
  return text.startsWith('\uFEFF') ? text.substring(1) : text;
}
// #endregion

// #region 静态歌词与手动时间轴
/// 把歌词文本拆成可显示的纯文本行：去首尾空白、丢掉空行、LRC 元数据标签与行内时间标签。
///
/// 用于纯文本歌词的静态展示，也用于手动校准前的逐行拆分；带时间标签的歌词仍交给
/// [LrcDocument.parse] 解析，这样才能把一句歌词对应的时间点交给高亮逻辑。
List<String> plainLyricLines(String? raw) {
  // 没有歌词原文时直接返回空列表，调用方统一按暂无歌词处理。
  if (raw == null || raw.trim().isEmpty) return <String>[];
  final RegExp meta = RegExp(
    r'^\[(ti|ar|al|by|offset|re|ve|length):.*\]$',
    caseSensitive: false,
  );
  final RegExp timedTag = RegExp(r'\[\d{1,3}:\d{1,2}(?:[.:]\d{1,3})?\]');
  final List<String> lines = <String>[];
  // 逐行拆分：空行不占歌词位置，元数据标签也不是给人唱的内容，均跳过。
  for (final String rawLine in raw.split(RegExp(r'\r?\n'))) {
    final String line = rawLine.trim();
    // 空行或 LRC 元数据行没有可显示的歌词文字。
    if (line.isEmpty || meta.hasMatch(line)) continue;
    // 去掉行内时间标签后再判断，避免纯文本视图里出现「[00:12.00]」。
    final String text = line.replaceAll(timedTag, '').trim();
    // 只有时间标签没有文字的歌词行不生成可见行。
    if (text.isNotEmpty) lines.add(text);
  }
  return lines;
}

/// 把毫秒格式化为 LRC 时间标签里的「分:秒.百分秒」；负数按 0 处理。
///
/// 先四舍五入到 10 毫秒再拆分分钟/秒/百分秒，避免 59.999 秒被格式化成 00:59.100。
String formatLyricTimestamp(int milliseconds) {
  final int totalCentiseconds = ((milliseconds < 0 ? 0 : milliseconds) / 10)
      .round();
  final int minutes = totalCentiseconds ~/ 6000;
  final int seconds = (totalCentiseconds % 6000) ~/ 100;
  final int centiseconds = totalCentiseconds % 100;
  // 分钟至少补到两位，长音频超过两位时保留原位数方便阅读。
  return '${minutes.toString().padLeft(2, '0')}:'
      '${seconds.toString().padLeft(2, '0')}.'
      '${centiseconds.toString().padLeft(2, '0')}';
}

/// 解析手工输入或从已校准歌词回填的「分:秒.毫秒」时间；格式不合法返回 null。
int? parseLyricTimestamp(String raw) {
  final String text = raw.trim();
  // 先做严格格式检查，避免把多余字符也当成合法时间。
  final bool looksValid = RegExp(
    r'^\d{1,3}:\d{1,2}(?:[.:]\d{1,3})?$',
  ).hasMatch(text);
  // 空串或格式不符时返回 null，由调用方提示用户修改。
  if (!looksValid) return null;
  final LrcDocument? document = LrcDocument.parse('[$text]x');
  // 复用的解析器无结果时同样视为无效输入。
  if (document == null || document.lines.isEmpty) return null;
  return document.lines.first.timeMs;
}

/// 把逐句文字与对应毫秒时间组装成标准 LRC 文本，用于保存手动校准结果。
///
/// 时间必须非负且从左到右不递减；任一句倒退都抛 ArgumentError，避免保存后高亮顺序错乱。
String buildTimedLrc(List<String> lines, List<int> timesMs) {
  // 行数与时间数必须一一对应，否则后一句可能拿到上一句的时间。
  if (lines.length != timesMs.length) {
    throw ArgumentError('歌词行与时间数量不一致');
  }
  final StringBuffer buffer = StringBuffer();
  // 按界面顺序逐句输出时间标签与原文字，空行由调用方在前置校验时拒绝。
  for (int index = 0; index < lines.length; index++) {
    final int time = timesMs[index];
    // 时间不能为负；从第二句起还必须不早于上一句，保证高亮按顺序推进。
    if (time < 0 || (index > 0 && time < timesMs[index - 1])) {
      throw ArgumentError('歌词时间必须从早到晚且不能为负');
    }
    buffer.writeln('[${formatLyricTimestamp(time)}]${lines[index]}');
  }
  return buffer.toString().trimRight();
}
// #endregion

// #region 歌词行
/// 一行带时间戳的歌词；同一时间戳可能有多行，由解析顺序保留。
class LrcLine {
  /// 构造一行歌词；[timeMs] 已包含文件里的 offset 修正。
  const LrcLine({required this.timeMs, required this.text});

  /// 该行开始显示的毫秒位置。
  final int timeMs;

  /// 该行显示的文字，已去掉时间标签和首尾空白。
  final String text;
}
// #endregion

// #region 歌词文档
/// 一份解析完成的歌词；查找当前行用二分，播放进度每几百毫秒刷新也不会扫全表。
class LrcDocument {
  /// 只允许通过 [parse] 构造，保证行列表已经排序且不可变。
  LrcDocument._(this.lines, this.offsetMs);

  /// 按时间升序排列的歌词行。
  final List<LrcLine> lines;

  /// 文件里的 [offset] 值，正数表示歌词整体延后出现。
  final int offsetMs;

  /// 解析 LRC 文本；没有任何带时间标签的歌词时返回 null。
  ///
  /// 处理规则：
  /// - 一行可以有多个时间标签，拆成多条相同文字的歌词；
  /// - [offset:±毫秒] 单独记录，查询时统一修正；
  /// - [ti:]、[ar:]、[al:] 等元数据标签没有时间，直接忽略；
  /// - 空歌词行（只有时间标签、没有文字）跳过，避免悬浮窗出现空白高亮行。
  static LrcDocument? parse(String? raw) {
    // 没有歌词文本时直接返回 null，让界面显示「暂无歌词」而不是空文档。
    if (raw == null || raw.trim().isEmpty) return null;
    final RegExp tag = RegExp(r'\[(\d{1,3}):(\d{1,2})(?:[.:](\d{1,3}))?\]');
    final RegExp offsetTag = RegExp(
      r'^\[offset:([+-]?\d+)\]$',
      caseSensitive: false,
    );
    final List<LrcLine> parsed = <LrcLine>[];
    int offset = 0;
    // 逐行扫描：LRC 是文本格式，不需要完整语法树，逐行正则足够且容错。
    for (final String rawLine in raw.split(RegExp(r'\r?\n'))) {
      final String line = rawLine.trim();
      // 空行没有信息，直接跳过。
      if (line.isEmpty) continue;
      final RegExpMatch? offsetMatch = offsetTag.firstMatch(line);
      // offset 标签会改变整份歌词的时间基准，先记录再继续。
      if (offsetMatch != null) {
        offset = int.tryParse(offsetMatch.group(1) ?? '') ?? 0;
        continue;
      }
      final Iterable<RegExpMatch> matches = tag.allMatches(line);
      // 没有时间标签的行可能是标题或纯文本歌词，当前版本不猜测显示时机。
      if (matches.isEmpty) continue;
      final String text = line.replaceAll(tag, '').trim();
      // 只有时间标签、没有文字的行不生成歌词项。
      if (text.isEmpty) continue;
      // 一行多时间戳是 LRC 的合法写法，每个时间点都生成一条。
      for (final RegExpMatch match in matches) {
        final int minutes = int.tryParse(match.group(1) ?? '') ?? 0;
        final int seconds = int.tryParse(match.group(2) ?? '') ?? 0;
        final String fraction = match.group(3) ?? '';
        int milliseconds = 0;
        // 毫秒位可能是 1 到 3 位：1 位按 100ms、2 位按 10ms、3 位按 1ms。
        if (fraction.isNotEmpty) {
          final int value = int.tryParse(fraction) ?? 0;
          milliseconds = switch (fraction.length) {
            // 1 位小数表示十分之一秒，按百毫秒换算。
            1 => value * 100,
            // 2 位小数表示百分之一秒，按十毫秒换算。
            2 => value * 10,
            // 3 位小数表示毫秒本身，直接采用。
            _ => value,
          };
        }
        parsed.add(
          LrcLine(
            timeMs: minutes * 60 * 1000 + seconds * 1000 + milliseconds,
            text: text,
          ),
        );
      }
    }
    // 全部行都无效时按「没有歌词」处理，避免空列表让上层误以为有歌词。
    if (parsed.isEmpty) return null;
    parsed.sort((LrcLine a, LrcLine b) => a.timeMs.compareTo(b.timeMs));
    return LrcDocument._(List<LrcLine>.unmodifiable(parsed), offset);
  }

  /// 返回当前位置对应的歌词行下标；还没到第一行时返回 -1。
  ///
  /// 正 offset 表示歌词整体延后，所以查找时从播放位置里减去 offset。
  int indexAt(int positionMs) {
    final int target = positionMs - offsetMs;
    int low = 0;
    int high = lines.length - 1;
    int found = -1;
    // 二分找最后一个 timeMs <= target 的行；目标在首行之前时 found 保持 -1。
    while (low <= high) {
      final int middle = (low + high) >> 1;
      // 中间行已经开始或等于目标位置，记录候选并把左边界继续右移。
      if (lines[middle].timeMs <= target) {
        found = middle;
        low = middle + 1;
      } else {
        // 中间行还没到显示时间，把右边界左移寻找更早的行。
        high = middle - 1;
      }
    }
    return found;
  }

  /// 返回当前位置应显示的歌词文字；没有到达第一行时返回 null。
  String? textAt(int positionMs) {
    final int index = indexAt(positionMs);
    // 还没到第一行时没有可显示的歌词。
    if (index < 0 || index >= lines.length) return null;
    return lines[index].text;
  }
}
// #endregion
