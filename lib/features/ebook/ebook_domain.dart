// ─────────────────────────────────────────────────────────────
// 文件：lib/features/ebook/ebook_domain.dart
// 职责：电子书纯值对象与规则：保留 TXT 解码/分章，统一原文、搜索、字符进度和旧锚点匹配。
// 对外入口：EbookChapter、EbookLocation、chapterFullText()、searchChapters()、
//       progressAt()、locationForProgress()、matchLegacyLocation() 及原 TXT/书名/章级进度入口。
// 取舍：所有偏移都是包含标题的原文 UTF-16 索引；匹配只处理局部值，不读时钟、DB 或 UI。
// 取舍：中文 txt 网文多为 GBK/GB2312 编码——先 UTF-8 严格解码探测，失败
//       再走 fast_gbk 兜底。fast_gbk 1.0 的 decode 签名是
//       decode(List<int>, {bool? allowMalformed})（见其源码 gbk.dart:59）。
//       章节切分正则匹配「第X章/卷/节/回」，无结构书按 1500 字兜底切块。
// ─────────────────────────────────────────────────────────────

import 'dart:convert';
import 'dart:typed_data';

import 'package:fast_gbk/fast_gbk.dart';
import 'package:html/parser.dart' as html;

// #region 解码
/// 尝试 UTF-8 严格解码；含非法序列（典型 GBK 中文）则退回 GBK。
String decodeMaybeGbk(Uint8List bytes) {
  try {
    return utf8.decode(bytes); // 严格模式：非法即抛，作为编码探测
  } on FormatException {
    return gbk.decode(bytes, allowMalformed: true);
  }
}
// #endregion

// #region 章节切分
/// 目录与全书进度只需要标题和 UTF-16 字符长度，不依赖各章正文已读入内存。
class EbookChapterInfo {
  /// 长度包含标准标题和必要的分隔换行，和书签锚点使用同一口径。
  const EbookChapterInfo({required this.title, required this.textLength});

  final String title;
  final int textLength;
}

/// 已取回的单章；目录接口仍然能直接使用它，不需要另存一份标题。
class EbookChapter implements EbookChapterInfo {
  /// 可选来源保持旧构造调用兼容，同时让增强 EPUB 能追踪包内资源与片段。
  const EbookChapter({required this.title, required this.body, this.sourceId});

  /// 章节标题（如「第一章 xxx」；兜底切块时为「第 N 部分」）。
  @override
  final String title;

  /// 与只载入目录时相同的 canonical 长度，不拼接一份整章正文来计数。
  @override
  int get textLength => _chapterFullTextLength(this);

  /// 章节正文（不含标题行）。
  final String body;

  /// EPUB 规范化包内路径及可选片段；TXT 和旧调用可不提供。
  final String? sourceId;
}

/// 章节标题行正则：行首「第X章/卷/节/回/集」+ 标题文字，整行 ≤45 字防误伤正文。
final RegExp _chapterRe = RegExp(
  r'^\s*(第[0-9〇零一二三四五六七八九十百千两]+[章节卷回集][^\n]{0,40})$',
);

/// 把 txt 全文切成章节列表；无章节结构的书按 1500 字兜底切块。
List<EbookChapter> splitTxtChapters(String fullText) {
  final List<String> lines = fullText.split('\n');
  final List<int> titleIdx = <int>[];
  for (int i = 0; i < lines.length; i++) {
    if (_chapterRe.hasMatch(lines[i])) titleIdx.add(i);
  }
  // —— 兜底切块 ——
  if (titleIdx.isEmpty) {
    final List<EbookChapter> chunks = <EbookChapter>[];
    final StringBuffer buf = StringBuffer();
    int count = 0;
    for (final String line in lines) {
      buf.writeln(line);
      count += line.length;
      if (count >= 1500) {
        chunks.add(
          EbookChapter(
            title: '第 ${chunks.length + 1} 部分',
            body: buf.toString(),
          ),
        );
        buf.clear();
        count = 0;
      }
    }
    if (buf.isNotEmpty) {
      chunks.add(
        EbookChapter(title: '第 ${chunks.length + 1} 部分', body: buf.toString()),
      );
    }
    return chunks.isEmpty
        ? <EbookChapter>[EbookChapter(title: '全文', body: fullText)]
        : chunks;
  }
  // —— 按章节标题切 ——
  final List<EbookChapter> chapters = <EbookChapter>[];
  // 标题前的内容（书名页/前言）收进「开篇」。
  if (titleIdx.first > 0) {
    final String head = lines.take(titleIdx.first).join('\n').trim();
    if (head.isNotEmpty) {
      chapters.add(EbookChapter(title: '开篇', body: head));
    }
  }
  for (int i = 0; i < titleIdx.length; i++) {
    final int start = titleIdx[i];
    final int end = i + 1 < titleIdx.length ? titleIdx[i + 1] : lines.length;
    final String title = _chapterRe.firstMatch(lines[start])!.group(1)!.trim();
    final String body = lines.sublist(start + 1, end).join('\n').trim();
    chapters.add(EbookChapter(title: title, body: body));
  }
  return chapters;
}
// #endregion

// #region 字符锚点与全文搜索
/// 标题与正文的唯一标准文本；保持旧分页的空正文和双换行语义。
String chapterFullText(EbookChapter chapter) => chapter.body.trim().isEmpty
    ? chapter.title
    : '${chapter.title}\n\n${chapter.body}';

/// 从已确认的字符位置提取一小段真实原文；不为排版等待期分配整章的拼接字符串。
/// 不加省略标记或修改原文；完整的页、进度与选区仍由正式分页生成。
String chapterOpeningText(EbookChapter chapter, int offset) {
  const int limit = 1800;
  final bool hasBody = chapter.body.trim().isNotEmpty;
  final String header = hasBody ? '${chapter.title}\n\n' : chapter.title;
  final int length = header.length + (hasBody ? chapter.body.length : 0);
  final int start = offset.clamp(0, length);
  final int end = (start + limit).clamp(start, length);
  final String titlePart = start >= header.length
      ? ''
      : header.substring(_safeOffset(header, start), _safeOffset(header, end));
  final String bodyPart = !hasBody || end <= header.length
      ? ''
      : chapter.body.substring(
          _safeOffset(chapter.body, start - header.length),
          _safeOffset(chapter.body, end - header.length),
        );
  return titlePart + bodyPart;
}

// 只需字符数量时按同一空正文/双换行口径计数，避免每次翻页拼接整本正文。
int _chapterFullTextLength(EbookChapter chapter) =>
    chapter.title.length +
    (chapter.body.trim().isEmpty ? 0 : 2 + chapter.body.length);

/// 原文章内字符锚点，不依赖字号、屏幕或某次分页结果。
class EbookLocation {
  /// 接收 UTF-16 偏移；使用时由纯规则夹取到有效章节与完整字符边界。
  const EbookLocation({required this.chapterIndex, required this.offset});

  /// 从零开始的章节下标。
  final int chapterIndex;

  /// 包含章节标题的标准文本 UTF-16 偏移。
  final int offset;
}

/// 一处字面命中及原文片段，界面可直接用起点跳转，不必二次定位。
class EbookSearchHit {
  /// 保存原文范围而不是大小写转换后的位置，避免 Unicode 长度变化错位。
  const EbookSearchHit({
    required this.chapterIndex,
    required this.startOffset,
    required this.endOffset,
    required this.snippet,
  });

  /// 命中章节下标。
  final int chapterIndex;

  /// 命中起点，包含此位置。
  final int startOffset;

  /// 命中终点，不包含此位置。
  final int endOffset;

  /// 包含命中附近文字的原文摘要。
  final String snippet;
}

/// 不可变搜索快照；截断状态明确告知界面结果并非全部。
class EbookSearchResult {
  /// 隔离调用方列表修改，搜索上限只影响显示，不篡改章节内容。
  EbookSearchResult({
    required List<EbookSearchHit> hits,
    required this.truncated,
  }) : hits = List<EbookSearchHit>.unmodifiable(hits);

  /// 按阅读顺序排列的字面命中，最多五百处。
  final List<EbookSearchHit> hits;

  /// 实际仍有更多命中时为真。
  final bool truncated;
}

/// 按标准文本字面搜索并忽略字母大小写；直接读取正则的原文 UTF-16 范围。
/// 不整段 toLowerCase，因某些拉丁字母的大小写转换会改变字符串长度。
EbookSearchResult searchChapters(
  List<EbookChapter> chapters,
  String query, {
  int limit = 500,
}) {
  final List<EbookSearchHit> hits = <EbookSearchHit>[];
  if (query.isEmpty) return EbookSearchResult(hits: hits, truncated: false);
  final int cap = limit.clamp(0, 500);
  final RegExp literal = RegExp(
    RegExp.escape(query),
    caseSensitive: false,
    unicode: true,
  );
  for (int index = 0; index < chapters.length; index++) {
    final String text = chapterFullText(chapters[index]);
    for (final RegExpMatch match in literal.allMatches(text)) {
      // 多探一处才判定截断；恰好到上限但没有更多内容时仍是完整结果。
      if (hits.length >= cap) {
        return EbookSearchResult(hits: hits, truncated: true);
      }
      final int begin = _safeOffset(
        text,
        (match.start - 28).clamp(0, text.length),
      );
      final int end = _safeOffset(text, (match.end + 40).clamp(0, text.length));
      hits.add(
        EbookSearchHit(
          chapterIndex: index,
          startOffset: match.start,
          endOffset: match.end,
          snippet: text.substring(begin, end),
        ),
      );
    }
  }
  return EbookSearchResult(hits: hits, truncated: false);
}

/// 按所有标准文本的字符数近似计算进度，标题也计入以保持锚点口径一致。
double progressAt(List<EbookChapterInfo> chapters, EbookLocation location) {
  if (chapters.isEmpty) return 0;
  final int index = location.chapterIndex.clamp(0, chapters.length - 1);
  int total = 0;
  int before = 0;
  int currentLength = 0;
  for (int i = 0; i < chapters.length; i++) {
    final int length = chapters[i].textLength;
    total += length;
    if (i < index) before += length;
    if (i == index) currentLength = length;
  }
  if (total == 0) return 0;
  return ((before + location.offset.clamp(0, currentLength)) / total).clamp(
    0.0,
    1.0,
  );
}

/// 将全书字符进度映射回 canonical 锚点；不缓存全局正文，且不拆开 UTF-16 代理对。
/// 超界比例夹到 0..1，NaN 作为起点；仅目标章需要生成标准原文检查边界。
EbookLocation locationForProgress(
  List<EbookChapter> chapters,
  double fraction,
) {
  final EbookLocation location = outlineLocationForProgress(chapters, fraction);
  if (chapters.isEmpty || location.offset == 0) return location;
  return EbookLocation(
    chapterIndex: location.chapterIndex,
    offset: safeChapterOffset(chapters[location.chapterIndex], location.offset),
  );
}

/// 用章目录得到候选锚点；按需阅读只在取得目标章后修正其字符边界。
EbookLocation outlineLocationForProgress(
  List<EbookChapterInfo> chapters,
  double fraction,
  ) {
    if (chapters.isEmpty) {
      // 没有章节时任何比例位置都无意义，统一归零，避免返回越界下标。
      return const EbookLocation(chapterIndex: 0, offset: 0);
  }
  final double safe = fraction.isNaN ? 0 : fraction.clamp(0.0, 1.0);
  if (safe == 0) return const EbookLocation(chapterIndex: 0, offset: 0);
  if (safe == 1) {
    return EbookLocation(
      chapterIndex: chapters.length - 1,
      offset: chapters.last.textLength,
    );
  }
  int total = 0;
  for (final EbookChapterInfo chapter in chapters) {
    // 先累计全文总长度，才能把「全书比例」换算成章内偏移。
    total += chapter.textLength;
  }
  if (total == 0) return const EbookLocation(chapterIndex: 0, offset: 0);
  int remaining = (safe * total).round();
  for (int i = 0; i < chapters.length; i++) {
    final int length = chapters[i].textLength;
    if (remaining < length || i == chapters.length - 1) {
      return EbookLocation(chapterIndex: i, offset: remaining.clamp(0, length));
    }
    remaining -= length;
  }
  return const EbookLocation(chapterIndex: 0, offset: 0);
}

/// 将已取回的目标章中的候选偏移退到完整字符边界，不把目录估值直接交给朗读。
int safeChapterOffset(EbookChapter chapter, int offset) =>
    _safeOffset(chapterFullText(chapter), offset);
// #endregion

// #region 旧位置迁移
/// 旧文本锚点的迁移结果；尽力估计必须标为不精确，不能误导成完全恢复。
class LegacyLocationMatch {
  /// 只描述匹配结果，由界面决定提示，由仓库决定是否保存。
  const LegacyLocationMatch({required this.location, required this.exact});

  /// 当前增强章节中的 UTF-16 位置。
  final EbookLocation location;

  /// 原文相同或有可信附近文字匹配时为真；章名/比例兜底为假。
  final bool exact;
}

/// 优先来源、章名与旧锚点附近文本，失败后保留近原章范围或比例位置。
/// 旧 EPUB 的空白/实体只用于匹配，不改旧正文，也不返回规范化文本的索引。
LegacyLocationMatch matchLegacyLocation(
  List<EbookChapter> old,
  List<EbookChapter> current, {
  required int chapterIndex,
  required int offset,
  }) {
    if (current.isEmpty) {
      // 当前书没有章节可定位，返回一个标记为「不精确」的原点让调用方继续走流程。
      return const LegacyLocationMatch(
      location: EbookLocation(chapterIndex: 0, offset: 0),
      exact: false,
    );
  }
  final int oldIndex = old.isEmpty ? 0 : chapterIndex.clamp(0, old.length - 1);
  final EbookChapter? previous = old.isEmpty ? null : old[oldIndex];
  final String oldText = previous == null ? '' : chapterFullText(previous);
  final int oldOffset = _safeOffset(oldText, offset.clamp(0, oldText.length));
  final List<int> candidates = List<int>.generate(current.length, (int i) => i);

  /// 给候选章节排信用等级：数字越小越可信。
  ///
  /// 四级：同来源 id 最可信；同文件不同片段次之；标题相同再次之；其余垫底。
  /// 来源与名称只用来**排序候选**，不能仅凭它宣称位置已精确恢复，
  /// 所以后面还要用旧锚点附近的文本做一次实际匹配。
  int rank(int i) {
    final EbookChapter next = current[i];
    final String? a = previous?.sourceId;
    final String? b = next.sourceId;
    if (a != null && b != null && a == b) return 0;
    if (a != null && b != null && a.split('#').first == b.split('#').first) {
      return 1;
    }
    if (previous != null &&
        _normalText(previous.title).text == _normalText(next.title).text) {
      return 2;
    }
    return 3;
  }

  // 来源与名称只做候选排序，不能仅凭名称宣称恢复精确位置。
  candidates.sort((int a, int b) {
    final int priority = rank(a).compareTo(rank(b));
    return priority != 0
        ? priority
        : (a - oldIndex).abs().compareTo((b - oldIndex).abs());
  });
  if (previous != null) {
    for (final int i in candidates) {
      final String text = chapterFullText(current[i]);
      if (text == oldText) {
        return LegacyLocationMatch(
          location: EbookLocation(chapterIndex: i, offset: oldOffset),
          exact: true,
        );
      }
    }
    final _NormalizedText normalizedOld = _normalText(oldText);
    final int anchor = normalizedOld.normalOffset(oldOffset);
    // 越靠近旧锚点的长片段越可信；逐步缩短容忍新解析的段落边界差异。
    for (final int radius in <int>[72, 36, 18]) {
      final int start = (anchor - radius).clamp(0, normalizedOld.text.length);
      final int end = (anchor + radius).clamp(0, normalizedOld.text.length);
      final String needle = normalizedOld.text.substring(start, end);
      if (needle.length < 12) continue;
      EbookLocation? matched;
      int bestRank = 4;
      bool ambiguous = false;
      for (final int i in candidates) {
        final int priority = rank(i);
        if (matched != null && priority > bestRank) break;
        final String text = chapterFullText(current[i]);
        final _NormalizedText normalized = _normalText(text);
        final int found = normalized.text.indexOf(needle);
        if (found < 0) continue;
        // 同章或同优先级多章重复片段不当作可信锚点，避免公共套话冒充精确恢复。
        if (normalized.text.indexOf(needle, found + 1) >= 0) continue;
        if (matched != null) {
          ambiguous = true;
          continue;
        }
        bestRank = priority;
        final int target = found + anchor - start;
        matched = EbookLocation(
          chapterIndex: i,
          offset: _safeOffset(text, normalized.originalOffset(target)),
        );
      }
      if (matched != null && !ambiguous) {
        return LegacyLocationMatch(location: matched, exact: true);
      }
    }
  }
  // 无可信正文匹配时优先来源/标题对应章；没有对应再按全书字符比例保留大致范围。
  final int best = candidates.first;
  if (previous != null && rank(best) >= 3) {
    // 无目录旧书常是一整章、增强后却是多章；全书字符比例比固定留在第一章更可靠。
    final double fraction = progressAt(
      old,
      EbookLocation(chapterIndex: oldIndex, offset: oldOffset),
    );
    int total = 0;
    for (final EbookChapter chapter in current) {
      total += _chapterFullTextLength(chapter);
    }
    int remaining = (fraction * total).round();
    for (int i = 0; i < current.length; i++) {
      final int length = _chapterFullTextLength(current[i]);
      if (remaining <= length || i == current.length - 1) {
        // 比例扫描只数长度，确定目标章后才生成原文以检查代理对安全边界。
        final String text = chapterFullText(current[i]);
        return LegacyLocationMatch(
          location: EbookLocation(
            chapterIndex: i,
            offset: _safeOffset(text, remaining),
          ),
          exact: false,
        );
      }
      remaining -= length;
    }
  }
  final int fallback = rank(best) < 3
      ? best
      : oldIndex.clamp(0, current.length - 1);
  final String nextText = chapterFullText(current[fallback]);
  final int approximate = oldText.isEmpty
      ? offset.clamp(0, nextText.length)
      : ((oldOffset / oldText.length) * nextText.length).round();
  return LegacyLocationMatch(
    location: EbookLocation(
      chapterIndex: fallback,
      offset: _safeOffset(nextText, approximate),
    ),
    exact: false,
  );
}

// 规范化映射每个 UTF-16 单元到原文位置，实体解码和去空白也不丢失定位依据。
/// 归一化文本及其位置映射表。
///
/// 做两件事：去掉空白、解出实体，同时把「规范化后的每个字符」
/// 对应回「原文的哪个位置」，这样在规范化文本里找到匹配后
/// 还能换算出原始正文的偏移。
class _NormalizedText {
  /// 构造：text 是规范化结果，offsets 与它等长，记录每个字符在原文中的位置。
  const _NormalizedText(this.text, this.offsets, this.originalLength);

  /// 规范化后的文本。
  final String text;

  /// 与 text 一一对应的原文偏移列表。
  final List<int> offsets;

  /// 原文总长度；索引越界时用它作为安全回落值。
  final int originalLength;

  /// 规范化索引 → 原文偏移。
  ///
  /// 索引超出映射表时返回原文长度（表示落在末尾之后），
  /// 空映射表与负索引都夹到合法范围，不抛异常。
  int originalOffset(int index) => index >= offsets.length
      ? originalLength
      : offsets[index.clamp(0, offsets.length - 1)];

  /// 原文偏移 → 规范化索引（其中空格等被丢弃的字符不存在对应索引）。
  ///
  /// 二分查找第一个「原文位置 ≥ 给定值」的项；
  /// 这样落在被丢弃空白上的偏移会自然落到下一个有效字符。
  int normalOffset(int original) {
    int low = 0;
    int high = offsets.length;
    while (low < high) {
      final int middle = (low + high) ~/ 2;
      if (offsets[middle] < original) {
        low = middle + 1;
      } else {
        high = middle;
      }
    }
    return low;
  }
}

// 覆盖旧书常见命名实体与数字实体；未知实体保留字面，避免猜错吞掉正文。
const Map<String, String> _legacyEntities = <String, String>{
  'amp': '&',
  'lt': '<',
  'gt': '>',
  'quot': '"',
  'apos': "'",
  'nbsp': ' ',
  'ensp': ' ',
  'emsp': ' ',
  'thinsp': ' ',
  'hellip': '…',
  'mdash': '—',
  'ndash': '–',
  'lsquo': '‘',
  'rsquo': '’',
  'ldquo': '“',
  'rdquo': '”',
  'bull': '•',
  'middot': '·',
  'copy': '©',
  'reg': '®',
  'times': '×',
};
final RegExp _legacyEntityRe = RegExp(
  r'&(#x[0-9a-fA-F]+|#X[0-9a-fA-F]+|#[0-9]+|[A-Za-z][A-Za-z0-9]*);',
);
final RegExp _spaceRe = RegExp(r'\s', unicode: true);

_NormalizedText _normalText(String original) {
  final StringBuffer text = StringBuffer();
  final List<int> offsets = <int>[];

  /// 把一段文本追加进规范化结果，并记下它在原文中的起始位置。
  ///
  /// 逐个 UTF-16 单元处理而不是整段写入：
  /// 每个单元都要决定「保留还是丢弃」，并维护与之等长的偏移表。
  void append(String value, int at) {
    for (int j = 0; j < value.length; j++) {
      final String unit = value.substring(j, j + 1);
      if (_spaceRe.hasMatch(unit) || unit == '\u00a0' || unit == '\ufeff') {
        continue;
      }
      text.write(unit);
      offsets.add(at);
    }
  }

  for (int i = 0; i < original.length;) {
    if (original.codeUnitAt(i) == 38) {
      final Match? match = _legacyEntityRe.matchAsPrefix(original, i);
      if (match != null) {
        final String name = match.group(1)!;
        String? value = _legacyEntities[name];
        if (name.startsWith('#')) {
          final bool hex = name.length > 2 && name[1].toLowerCase() == 'x';
          final int? rune = int.tryParse(
            name.substring(hex ? 2 : 1),
            radix: hex ? 16 : 10,
          );
          if (rune != null &&
              rune > 0 &&
              rune <= 0x10ffff &&
              (rune < 0xd800 || rune > 0xdfff)) {
            value = String.fromCharCode(rune);
          }
        }
        if (value == null && !name.startsWith('#')) {
          // 罕见命名实体交给本地纯 DOM 解码；只解析这一枚实体，不读资源也不改旧正文。
          final String entity = match.group(0)!;
          final String? decoded = html.parseFragment(entity).text;
          if (decoded != null && decoded != entity) value = decoded;
        }
        if (value != null) {
          append(value, i);
          i = match.end;
          continue;
        }
      }
    }
    append(original.substring(i, i + 1), i);
    i++;
  }
  return _NormalizedText(text.toString(), offsets, original.length);
}

// 所有尽力定位都退到代理对前缘；即使用户旧偏移异常也不拆开 emoji。
int _safeOffset(String text, int offset) {
  final int safe = offset.clamp(0, text.length);
  if (safe > 0 &&
      safe < text.length &&
      text.codeUnitAt(safe - 1) >= 0xd800 &&
      text.codeUnitAt(safe - 1) <= 0xdbff &&
      text.codeUnitAt(safe) >= 0xdc00 &&
      text.codeUnitAt(safe) <= 0xdfff) {
    return safe - 1;
  }
  return safe;
}
// #endregion

// #region 书名与进度
/// 从文件名推断书名：去扩展名。
String guessBookName(String fileName) {
  String n = fileName;
  final int dot = n.lastIndexOf('.');
  if (dot > 0) n = n.substring(0, dot);
  return n.trim().isEmpty ? '未命名书籍' : n.trim();
}

/// 章级百分比（0~1）：阅读页顶部进度条用。
double percentOf({required int chapterIndex, required int chapterCount}) {
  if (chapterCount <= 0) return 0;
  return ((chapterIndex + 1) / chapterCount).clamp(0.0, 1.0);
}
// #endregion
