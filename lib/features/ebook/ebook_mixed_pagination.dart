// ─────────────────────────────────────────────────────────────
// 职责：只测当前章的连续文字段，图片截断文字段并各自占一页，保留canonical原文。
// 对外入口：paginateMixedChapter、EbookMixedPages、EbookMixedPage、buildMixedTextSpan。
// 取舍：分页与选字共用纯Span规则；绝不依赖rich_view、读取图片或重新解析EPUB。
//       只返回不可变布局快照，由宿主保留一份；没有跨书籍的全局无界缓存。
// ─────────────────────────────────────────────────────────────

import 'dart:math' as math;

import 'package:flutter/foundation.dart' show immutable;
import 'package:flutter/painting.dart';

import 'ebook_domain.dart';
import 'ebook_features.dart';
import 'ebook_layout_work.dart';

// #region 不可变混合页及字符定位
/// 一页连续原文或一张零字符图片；图片ALT和错误提示都不计入canonical。
@immutable
class EbookMixedPage {
  /// 文字范围保留原章绝对偏移，样式集合冻结以免测量后被外部改变。
  EbookMixedPage.text({
    required this.startOffset,
    required this.endOffset,
    required this.text,
    required List<EbookStyleRange> styles,
  }) : styles = List<EbookStyleRange>.unmodifiable(styles),
       imageBlock = null;

  /// 每个图片块单独建页，即使与相邻图片同offset、同路径也不能合并。
  EbookMixedPage.image(EbookRichBlock block)
    : startOffset = block.startOffset,
      endOffset = block.endOffset,
      text = '',
      styles = const <EbookStyleRange>[],
      imageBlock = block;

  /// 章内UTF16起点；图片仅以这个位置作为阅读锚点。
  final int startOffset;

  /// 章内UTF16终点，图片必须与起点相等。
  final int endOffset;

  /// 不修剪换行或空白的字面原文，所有文字页拼接仍等于原blocks正文。
  final String text;

  /// 当前片段涉及的绝对粗斜体范围，不转换成页内偏移。
  final List<EbookStyleRange> styles;

  /// 原始图片块身份；重排时优先保留这张图，而非复用旧页号。
  final EbookRichBlock? imageBlock;

  /// 明确区分图片与文字，不能用零长度范围猜测类型。
  bool get isImage => imageBlock != null;
}

/// 单章唯一布局快照，供宿主以身份key拥有PageController的整个生命周期。
@immutable
class EbookMixedPages {
  /// 不包含跨章哨兵，页码与canonical范围都只属于当前章。
  EbookMixedPages({
    required List<EbookMixedPage> pages,
    required this.layoutSize,
    required this.textStyle,
    required this.locale,
    required this.chapterLength,
  }) : pages = List<EbookMixedPage>.unmodifiable(pages);

  /// 阅读顺序中的真实文字/图片页；空章不制造空文字占位页。
  final List<EbookMixedPage> pages;

  /// 已扣除四周边距和页脚的实际文字内容区。
  final Size layoutSize;

  /// 完整基样式与UI共用，粗斜体由相同Span规则叠加。
  final TextStyle textStyle;

  /// 与SelectableText一致的字体回退语言。
  final Locale? locale;

  /// 原章最后UTF16位置，显式跳到此处表示最后一页，包括末尾图片。
  final int chapterLength;

  /// 同offset优先含字符文字页，避免朗读每次重复定位都越过下一张图片。
  /// imageBlock仅用于普通重排保留当前图片；显式导航不应传入图片身份。
  int pageForOffset(int offset, {EbookRichBlock? imageBlock}) {
    if (pages.isEmpty) return 0;
    if (imageBlock != null) {
      final int imageIndex = pages.indexWhere(
        (EbookMixedPage page) => identical(page.imageBlock, imageBlock),
      );
      if (imageIndex >= 0) return imageIndex;
    }
    // 零字符章的offset=0无法区分首尾，以首张为初始位置，保证不会漏看前图。
    if (chapterLength > 0 && offset >= chapterLength) return pages.length - 1;
    final int target = offset.clamp(0, chapterLength);
    for (int index = 0; index < pages.length; index++) {
      final EbookMixedPage page = pages[index];
      if (!page.isImage &&
          page.startOffset <= target &&
          target < page.endOffset) {
        return index;
      }
    }
    // 纯图片章或非文字锚点选择首个同位页，不按“最后一个<=offset”误越过连续图。
    for (int index = 0; index < pages.length; index++) {
      if (pages[index].startOffset >= target) return index;
    }
    return pages.length - 1;
  }
}
// #endregion

// #region 度量与绘制共用的纯Span规则
/// 按canonical绝对范围切Span；背景不改字宽，粗斜体同时参与分页和实际绘制。
/// TXT可经buildEbookTextSpan转调，原文、背景优先级和UTF16选区语义不变。
TextSpan buildMixedTextSpan({
  required String text,
  required int startOffset,
  required TextStyle style,
  List<EbookAnnotation> annotations = const <EbookAnnotation>[],
  List<EbookStyleRange> styles = const <EbookStyleRange>[],
  EbookSearchHit? searchHit,
}) {
  // 没有覆盖层就直接度量原文，不构造只含一个无样式子段的树。
  if (annotations.isEmpty && styles.isEmpty && searchHit == null) {
    return TextSpan(text: text, style: style);
  }
  final int end = startOffset + text.length;
  final Set<int> cuts = <int>{startOffset, end};
  // 叠加样式在区间两端更新计数，行文顺序内不再为每一段循环整章样式。
  final deltas = <int, (int, int)>{};

  /// 在某个偏移处累加/累减粗斜体计数（区间两端各调一次）。
  ///
  /// 用「差分表」而不是每段扫一遍全部样式：
  /// 扫描时只要在边界处加上这一点的增量，就能得到当前段是否粗/斜，
  /// 复杂度从「段数 × 样式数」降到线性。
  void changeStyle(int offset, int bold, int italic) {
    final (int, int) old = deltas[offset] ?? (0, 0);
    deltas[offset] = (old.$1 + bold, old.$2 + italic);
  }

  /// 把一个覆盖范围的两端加进边界集合（超出本段的部分会先裁剪掉）。
  ///
  /// 无论粗斜体、批注还是搜索命中，都先用它把边界收集起来，
  /// 这样后面切段时所有区间的端点都对齐，不会出现半截样式。
  void addRange(int begin, int finish) {
    // 与当前段完全不相交的区间直接跳过。
    if (finish <= startOffset || begin >= end) return;
    // 两端都裁剪到当前段范围内，避免引入越界边界。
    cuts.add(begin.clamp(startOffset, end));
    cuts.add(finish.clamp(startOffset, end));
  }

  for (final EbookAnnotation item in annotations) {
    addRange(item.startOffset, item.endOffset);
  }
  for (final EbookStyleRange item in styles) {
    addRange(item.startOffset, item.endOffset);
    final int begin = item.startOffset.clamp(startOffset, end);
    final int finish = item.endOffset.clamp(startOffset, end);
    if (begin >= finish || (!item.bold && !item.italic)) continue;
    final int bold = item.bold ? 1 : 0;
    final int italic = item.italic ? 1 : 0;
    changeStyle(begin, bold, italic);
    changeStyle(finish, -bold, -italic);
  }
  if (searchHit != null) addRange(searchHit.startOffset, searchHit.endOffset);
  final List<int> boundaries = cuts.toList()..sort();
  final List<TextSpan> spans = <TextSpan>[];
  int activeBold = 0;
  int activeItalic = 0;
  for (int index = 0; index + 1 < boundaries.length; index++) {
    final int begin = boundaries[index];
    final int finish = boundaries[index + 1];
    // 左闭右开；同一位置结束和开始的叠加范围在画新段前一并处理。
    final (int, int)? change = deltas[begin];
    if (change != null) {
      activeBold += change.$1;
      activeItalic += change.$2;
    }
    Color? background;
    for (final EbookAnnotation item in annotations) {
      if (item.startOffset < finish && item.endOffset > begin) {
        background = Color(item.color.argb);
      }
    }
    if (searchHit != null &&
        searchHit.startOffset < finish &&
        searchHit.endOffset > begin) {
      background = const Color(0x99ff9800);
    }
    spans.add(
      TextSpan(
        text: text.substring(begin - startOffset, finish - startOffset),
        style: TextStyle(
          backgroundColor: background,
          fontWeight: activeBold > 0 ? FontWeight.bold : null,
          fontStyle: activeItalic > 0 ? FontStyle.italic : null,
        ),
      ),
    );
  }
  return TextSpan(style: style, children: spans);
}
// #endregion

// #region 先按图片截段，再以真实行度量分页
/// 只接受当前章原始块，不重新parse、修剪原文、插入图片占位字符或修改绝对offset。
/// width/height必须已扣边距与页脚；inherit=false时基样式必须具备字号和基线。
EbookMixedPages paginateMixedChapter(
  List<EbookRichBlock> blocks, {
  required double width,
  required double height,
  required TextStyle textStyle,
  Locale? locale,
}) {
  final pages = _mixedSteps(
    blocks,
    width,
    height,
    textStyle,
    locale,
  ).whereType<EbookMixedPage>().toList();
  return _mixedSnapshot(blocks, pages, width, height, textStyle, locale);
}

/// 图文阅读采用同一算法分批度量；尺寸或章节变化时废弃上一份未完成结果。
Future<EbookMixedPages?> paginateMixedChapterInSlices(
  List<EbookRichBlock> blocks, {
  required double width,
  required double height,
  required TextStyle textStyle,
  required bool Function() isCurrent,
  Locale? locale,
}) async {
  final List<EbookMixedPage>? pages = await collectEbookLayout<EbookMixedPage>(
    _mixedSteps(blocks, width, height, textStyle, locale, isCurrent: isCurrent),
    isCurrent: isCurrent,
  );
  return pages == null || !isCurrent()
      ? null
      : _mixedSnapshot(blocks, pages, width, height, textStyle, locale);
}

// 只有整章验证成功后才建可用快照；图片身份与原块顺序不因分批改变。
/// 把已验证的分页结果与度量参数封成一份不可变快照。
EbookMixedPages _mixedSnapshot(
  List<EbookRichBlock> blocks,
  List<EbookMixedPage> pages,
  double width,
  double height,
  TextStyle textStyle,
  Locale? locale,
) => EbookMixedPages(
  pages: pages,
  layoutSize: Size(width, height),
  textStyle: textStyle,
  locale: locale,
  // 章节长度取最后一个块的结束偏移；空章为 0，作为「跳到末尾」的合法值。
  chapterLength: blocks.isEmpty ? 0 : blocks.last.endOffset,
);

/// 把一章节的块序列按顺序切成「文字页 / 图片页」的生成器。
///
/// 用 sync* 按需产出，宿主可以一边收页一边渲染，长章首屏更快。
/// 开头先做参数校验：宽高、字号、行距与文字基线必须合法，
/// 否则度量结果不可信，不如直接报错。
Iterable<EbookMixedPage?> _mixedSteps(
  List<EbookRichBlock> blocks,
  double width,
  double height,
  TextStyle textStyle,
  Locale? locale, {
  bool Function()? isCurrent,
}) sync* {
  if (isCurrent?.call() == false) return;
  final double? fontSize = textStyle.fontSize;
  // 度量相关的全部前置条件：宽高与字号必须为正的有限数；
  // 行距若给了也必须为正；不继承样式时必须有文字基线，否则对齐无法计算。
  if (!width.isFinite ||
      !height.isFinite ||
      width <= 0 ||
      height <= 0 ||
      fontSize == null ||
      !fontSize.isFinite ||
      fontSize <= 0 ||
      (!textStyle.inherit && textStyle.textBaseline == null) ||
      (textStyle.height != null &&
          (!textStyle.height!.isFinite || textStyle.height! <= 0))) {
    throw ArgumentError('混合分页需要有效的宽高、字号、行距及不继承样式的文字基线');
  }
  // 累积中的文字段：内容、起点偏移，以及这一段覆盖的粗斜体范围。
  final List<EbookStyleRange> runStyles = <EbookStyleRange>[];
  final StringBuffer run = StringBuffer();
  int runStart = 0;
  int cursor = 0;
  /// 把已累积的文字段按当前度量切成若干页并依次产出。
  ///
  /// 用 `sync*` 生成器按需产出：调用方拿到一页就可以先给界面，
  /// 不必等整章都切完才返回，长章节的首屏会明显更快。
  Iterable<EbookMixedPage?> flushText() sync* {
    if (run.isEmpty || isCurrent?.call() == false) return;
    yield* _paginateRun(
      run.toString(),
      startOffset: runStart,
      styles: runStyles,
      width: width,
      height: height,
      textStyle: textStyle,
      locale: locale,
      isCurrent: isCurrent,
    );
    run.clear();
    runStyles.clear();
  }

  for (int i = 0; i < blocks.length; i++) {
    if (isCurrent != null && i > 0 && i % 64 == 0) {
      yield null;
      if (!isCurrent()) return;
    }
    final EbookRichBlock block = blocks[i];
    // 解析协议一旦违约便明确报错，不通过补空格或重编号掩盖canonical损坏。
    if (block.startOffset != cursor ||
        block.endOffset != cursor + block.text.length ||
        (block.isImage && block.text.isNotEmpty)) {
      throw ArgumentError('图文块不是连续canonical范围，不能安全分页');
    }
    if (block.isImage) {
      yield* flushText();
      if (isCurrent?.call() == false) return;
      yield EbookMixedPage.image(block);
      if (isCurrent?.call() == false) return;
    } else {
      if (run.isEmpty) runStart = block.startOffset;
      run.write(block.text);
      runStyles.addAll(block.styles);
    }
    cursor = block.endOffset;
  }
  yield* flushText();
}

// 按原序建立前缀最远终点，找候选页所需的样式，不给每一页都复制和扫描整段格式。
class _RunStyles {
  _RunStyles(this._ranges) {
    int? lastStart;
    for (final item in _ranges) {
      if (lastStart != null && item.startOffset < lastStart) {
        // 非顺序输入仍使用原过滤路径，既不重排来源也不误漏重叠区间。
        _maxEnds.clear();
        return;
      }
      _maxEnds.add(
        _maxEnds.isEmpty
            ? item.endOffset
            : math.max(_maxEnds.last, item.endOffset),
      );
      lastStart = item.startOffset;
    }
  }

  final List<EbookStyleRange> _ranges;
  final List<int> _maxEnds = <int>[];

  /// 查出与 [begin, end) 有交集的所有粗斜体范围。
  ///
  /// 先用「最大结束位置」做二分跳过完全在区间之前的项，
  /// 再线性扫到起点超过区间的项为止；找不到索引缓冲时退回全表过滤，
  /// 保证索引未建好也不会算错。
  List<EbookStyleRange> overlapping(int begin, int end) {
    // 索引长度对不上说明还没建好，退回一次全表过滤。
    if (_maxEnds.length != _ranges.length) {
      return _ranges
          .where((item) => item.startOffset < end && item.endOffset > begin)
          .toList();
    }
    // 二分找到「可能还有交集」的第一项：maxEnds 已经按升序预处理过。
    int low = 0;
    int high = _maxEnds.length;
    while (low < high) {
    final int middle = (low + high) ~/ 2;
    if (_maxEnds[middle] <= begin) {
      // 二分查找第一个结束位置超过 begin 的范围；之前的都不可能与本段相交。
      low = middle + 1;
      } else {
        high = middle;
      }
    }
    final matches = <EbookStyleRange>[];
    // 从二分位置开始往后扫，遇到起点已经越过区间就停。
    for (int i = low; i < _ranges.length; i++) {
      final EbookStyleRange item = _ranges[i];
      if (item.startOffset >= end) break;
      if (item.endOffset > begin) matches.add(item);
    }
    return matches;
  }
}

// 一个text-run测一次行边界，候选片段再按同样粗斜体复测，宁留余量也不裁剪文字。
Iterable<EbookMixedPage?> _paginateRun(
  String text, {
  required int startOffset,
  required List<EbookStyleRange> styles,
  required double width,
  required double height,
  required TextStyle textStyle,
  required Locale? locale,
  bool Function()? isCurrent,
}) sync* {
  if (isCurrent?.call() == false) return;
  // 粗斜体区间先建一次索引，后续每个候选片段都复用它。
  final _RunStyles styleIndex = _RunStyles(styles);

  /// 以某个局部起点构造这一段文字的 Span（叠加粗斜体范围）。
  TextSpan span(String value, int localStart, List<EbookStyleRange> ranges) =>
      buildMixedTextSpan(
        text: value,
        startOffset: startOffset + localStart,
        style: textStyle,
        styles: ranges,
      );

  /// 为一段 Span 构造测量器（方向、字体缩放与语言都要和绘制时一致）。
  TextPainter painterFor(TextSpan value) => TextPainter(
    text: value,
    textDirection: TextDirection.ltr,
    textScaler: TextScaler.noScaling,
    locale: locale,
  );
  // 整段一次排版取行度量，再用候选片段复核，避免逐字测量太慢。
  final TextPainter painter = painterFor(span(text, 0, styles));
  final TextPainter candidate = painterFor(
    span('', 0, const <EbookStyleRange>[]),
  );
  try {
    painter.layout(maxWidth: width);
    if (isCurrent != null) {
      // 排版可能耗时，中间让出一次机会给宿主检查「这次分页是否还有效」。
      yield null;
      if (!isCurrent()) return;
    }
    final List<LineMetrics> lines = painter.computeLineMetrics();
    if (lines.isEmpty) throw StateError('当前文字段未能生成文字行');
    final List<int> starts = <int>[0];
    final List<int> metricIndexes = <int>[0];
    double largestLine = 0;
    // 逐行取起始字符位置；每 16 行让出一次，长段不会长时间占住主线程。
    for (int index = 0; index < lines.length; index++) {
      if (isCurrent != null && index > 0 && index % 16 == 0) {
        yield null;
        if (!isCurrent()) return;
      }
      final LineMetrics metric = lines[index];
      // 记录最高的那一行，供后续计算可用行高。
      largestLine = math.max(
        largestLine,
        math.max(metric.height, metric.ascent + metric.descent),
      );
      if (index == 0) continue;
      // 用该行的基线反推一个位于行内的 y，再问「这个位置属于第几个字符」。
      final double y = math.max(0, metric.baseline - metric.ascent / 2);
      final TextPosition position = painter.getPositionForOffset(Offset(0, y));
      // 视觉左端可能处于双向文本中间，用逻辑行首且不得劈开代理对。
      final int at = _safePairBoundary(
        text,
        painter.getLineBoundary(position).start,
      );
      // 只接受「确实向前推进了、且没到结尾」的边界，避免死循环或越界。
      if (at > starts.last && at < text.length) {
        starts.add(at);
        metricIndexes.add(index);
      }
    }
    starts.add(text.length);
    metricIndexes.add(lines.length);

    /// 计算从第 first 行到第 end 行所占的纵向高度。
    ///
    /// 用第一行的 ascent 到最后一行的 descent，而不是简单累加行高：
    /// 行高包含行距，累加会把余量越算越大，最后几行被挤掉。
    double occupied(int first, int end) {
      final LineMetrics top = lines[metricIndexes[first]];
      final LineMetrics bottom =
          lines[math.max(metricIndexes[first], metricIndexes[end] - 1)];
      return bottom.baseline +
          math.max(bottom.descent, bottom.height - bottom.ascent) -
          (top.baseline - top.ascent);
    }

    const double reserve = 2;
    final double comfortable = height - math.max(reserve, largestLine);
    int first = 0;
    while (first < starts.length - 1) {
      int end = first + 1;
      while (end + 1 < starts.length &&
          occupied(first, end + 1) <= comfortable) {
        end++;
      }
      while (true) {
        final int beginOffset = starts[first];
        final int endOffset = starts[end];
        final int absoluteStart = startOffset + beginOffset;
        final int absoluteEnd = startOffset + endOffset;
        final String slice = text.substring(beginOffset, endOffset);
        final List<EbookStyleRange> pageStyles = styleIndex.overlapping(
          absoluteStart,
          absoluteEnd,
        );
        // 复核用的样式直接给最终页，测量与阅读一致且不再做一次章级过滤。
        candidate.text = span(slice, beginOffset, pageStyles);
        candidate.layout(maxWidth: width);
        final List<LineMetrics> candidateLines = candidate.computeLineMetrics();
        final double inkBottom = candidateLines.isEmpty
            ? 0
    : candidateLines.last.baseline + candidateLines.last.descent;
    if (math.max(candidate.height, inkBottom) + reserve <= height) {
      // 候选片段连同行高与余量都能放下才成页，宁可少放也不裁掉文字。
      yield EbookMixedPage.text(
            startOffset: absoluteStart,
            endOffset: absoluteEnd,
            text: slice,
            styles: pageStyles,
          );
          if (isCurrent?.call() == false) return;
          break;
    }
    if (end == first + 1) {
      // 连一行都放不下说明内容区过矮或字号过大，报错让用户调整而不是无限切分。
      throw ArgumentError('当前内容区过矮，无法完整显示一行；请调整字号或边距');
        }
        end--;
        if (isCurrent != null) {
          yield null;
          if (!isCurrent()) return;
        }
      }
      first = end;
    }
  } finally {
    painter.dispose();
    candidate.dispose();
  }
}

// 仅调整新页断点，绝不修改原文或把emoji的两个UTF16单元拆到不同页面。
int _safePairBoundary(String text, int offset) {
  if (offset <= 0 || offset >= text.length) return offset;
  final int previous = text.codeUnitAt(offset - 1);
  final int current = text.codeUnitAt(offset);
  return previous >= 0xd800 &&
          previous <= 0xdbff &&
          current >= 0xdc00 &&
          current <= 0xdfff
      ? offset - 1
      : offset;
}
// #endregion
