// ─────────────────────────────────────────────────────────────
// 文件：lib/features/ebook/ebook_pagination.dart
// 职责：只测量当前章节，生成安全页边界，并提供重排时的原文位置查找。
// 对外入口：paginateChapter()、clearLayoutCache()、chapterFullText()、
//       EbookFontSize、ChapterPages、EbookPageData、kLineHeight。
// 取舍：TextStyle.height 表示用户行距，未提供时仍用 1.6；实际行度量而非字号乘常量断页。
//       保留一行级安全余量并复核页片段高度，不靠裁剪掩盖 emoji/回退字体越界。
//       缓存按章节对象、精确尺寸与完整文字样式区分；只测当前章并保留连续 UTF-16 原文。
// ─────────────────────────────────────────────────────────────

import 'dart:math' as math;

import 'package:flutter/painting.dart';

import 'ebook_domain.dart';
import 'ebook_layout_work.dart';

// 旧调用仍可从分页层导入，但函数只在 domain 定义，避免双 import 名称冲突。
export 'ebook_domain.dart' show chapterFullText;

// #region 字号与行距
/// 保留中、大两档字号，避免稳定性修复改变用户既有选择。
enum EbookFontSize {
  medium('中', 18),
  large('大', 22);

  /// 只保留历史快捷档位，连续字号设置无需依赖此枚举。
  const EbookFontSize(this.label, this.size);

  /// 菜单使用中文标签，让档位比数值更容易辨认。
  final String label;

  /// 逻辑像素字号，测量与显示必须使用同一个值。
  final double size;
}

/// 未指定 TextStyle.height 时的兼容默认值；用户设置的行距优先。
const double kLineHeight = 1.6;
// #endregion

// #region 分页数据
/// 单页正文与原文章内范围，重排时据此保留正在阅读的内容。
class EbookPageData {
  /// 同时保存渲染片段与原文范围，避免显示字符串和续读位置使用不同口径。
  const EbookPageData({
    required this.text,
    required this.lineHeightFactor,
    required this.startOffset,
    required this.endOffset,
  });

  /// 完整的原文片段，不删断页处换行，以免字符位置失去对应关系。
  final String text;

  /// 与测量相同的行距，正文渲染不再另行估算。
  final double lineHeightFactor;

  /// 原文章内 UTF-16 起始位置，包含章节标题且从零开始。
  final int startOffset;

  /// 原文章内结束位置，不包含该位置字符，便于无缝拼接相邻页。
  final int endOffset;
}

/// 单章的不可变分页快照，翻页回调可以据此识别是否属于过期布局。
class ChapterPages {
  /// 冻结页列表并记录完整布局参数，重排和缓存都能识别同一份测量结果。
  ChapterPages(
    List<EbookPageData> pages, {
    required this.layoutSize,
    required this.textStyle,
    required this.locale,
  }) : pages = List<EbookPageData>.unmodifiable(pages);

  /// 按阅读顺序保存，禁止调用方改动缓存中的页边界。
  final List<EbookPageData> pages;

  /// 精确内容区尺寸，不能取整，否则亚像素变化可能反复重排。
  final Size layoutSize;

  /// 测量与显示共享完整样式，避免主题字体或字距造成断页差异。
  final TextStyle textStyle;

  /// 测量与显示共享语言环境，保证字体回退使用相同规则。
  final Locale? locale;

  /// 与正文样式一致的字号，供页面检测布局是否失效。
  double get fontSize => textStyle.fontSize!;

  /// 每章至少保留一页，空正文也能正常显示标题。
  int get pageCount => pages.length;

  /// 按章内下标读取单页，调用方负责使用已钳制的页号。
  EbookPageData page(int index) => pages[index];

  /// 二分找到包含原文位置的页，字号或屏幕变化后不再沿用旧页号。
  int pageForOffset(int offset) {
    int low = 0;
    int high = pages.length - 1;
    while (low < high) {
      final int middle = (low + high + 1) ~/ 2;
      if (pages[middle].startOffset <= offset) {
        low = middle;
      } else {
        high = middle - 1;
      }
    }
    return low;
  }
}

// #endregion

// #region 布局缓存
/// 章节按对象身份区分；同长度但不同内容的章节不会共用布局。
typedef _LayoutKey = (EbookChapter, int, Size, TextStyle, Locale?);

/// 最多保留八种布局，命中后移到末尾，优先淘汰最久未使用的结果。
final Map<_LayoutKey, ChapterPages> _layoutCache = <_LayoutKey, ChapterPages>{};

/// 删除书时清空布局缓存，释放被分页结果引用的正文与章节对象。
void clearLayoutCache() => _layoutCache.clear();
// #endregion

// #region 分页与断点
/// 只测量这一章，以真实内容区和正文样式计算安全页边界。
ChapterPages paginateChapter(
  EbookChapter chapter, {
  required int chapterIndex,
  required double width,
  required double height,
  required TextStyle textStyle,
  Locale? locale,
}) {
  final (key, effectiveStyle, cached) = _prepareChapter(
    chapter,
    chapterIndex,
    width,
    height,
    textStyle,
    locale,
  );
  return cached ??
      _rememberChapter(
        key,
        effectiveStyle,
        _paginate(
          chapter,
          width: width,
          height: height,
          textStyle: effectiveStyle,
          locale: locale,
        ).whereType<EbookPageData>().toList(),
      );
}

/// 阅读器先绘制原文，再分批计算同样的安全页边界；取消的任务不写布局缓存。
Future<ChapterPages?> paginateChapterInSlices(
  EbookChapter chapter, {
  required int chapterIndex,
  required double width,
  required double height,
  required TextStyle textStyle,
  required bool Function() isCurrent,
  Locale? locale,
}) async {
  if (!isCurrent()) return null;
  final (key, effectiveStyle, cached) = _prepareChapter(
    chapter,
    chapterIndex,
    width,
    height,
    textStyle,
    locale,
  );
  if (cached != null) return cached;
  final List<EbookPageData>? pages = await collectEbookLayout<EbookPageData>(
    _paginate(
      chapter,
      width: width,
      height: height,
      textStyle: effectiveStyle,
      locale: locale,
      isCurrent: isCurrent,
    ),
    isCurrent: isCurrent,
  );
  return pages == null || !isCurrent()
      ? null
      : _rememberChapter(key, effectiveStyle, pages);
}

// 老位置与分批阅读沿用同一种约束、比例和缓存键，不改变原文位置及候选页验证。
(_LayoutKey, TextStyle, ChapterPages?) _prepareChapter(
  EbookChapter chapter,
  int index,
  double width,
  double height,
  TextStyle style,
  Locale? locale,
) {
  final double? fontSize = style.fontSize;
  final double factor = style.height ?? kLineHeight;
  if (!factor.isFinite ||
      factor <= 0 ||
      !width.isFinite ||
      !height.isFinite ||
      width <= 0 ||
      height <= 0 ||
      fontSize == null ||
      !fontSize.isFinite ||
      fontSize <= 0) {
    throw ArgumentError('分页需要有效的宽高和字号');
  }
  final _LayoutKey key = (chapter, index, Size(width, height), style, locale);
  final ChapterPages? cached = _layoutCache.remove(key);
  if (cached != null) _layoutCache[key] = cached;
  // 未指定行距的旧调用也以同一默认值测量和渲染，不能用自然行高排版。
  return (
    key,
    style.height == null ? style.copyWith(height: kLineHeight) : style,
    cached,
  );
}

ChapterPages _rememberChapter(
  _LayoutKey key,
  TextStyle style,
  List<EbookPageData> pages,
) {
  final ChapterPages result = ChapterPages(
    pages,
    layoutSize: key.$3,
    textStyle: style,
    locale: key.$5,
  );
  _layoutCache.remove(key);
  if (_layoutCache.length >= 8) _layoutCache.remove(_layoutCache.keys.first);
  _layoutCache[key] = result;
  return result;
}

/// 整章测一次取得行首，再只复核候选页片段；安全性优先于勉强填满内容区。
Iterable<EbookPageData?> _paginate(
  EbookChapter chapter, {
  required double width,
  required double height,
  required TextStyle textStyle,
  required Locale? locale,
  bool Function()? isCurrent,
}) sync* {
  if (isCurrent?.call() == false) return;
  // 只在真正开始度量时才拼合标准正文，让分批路径先交出预览帧。
  final String text = chapterFullText(chapter);
  final double factor = textStyle.height ?? kLineHeight;
  if (text.isEmpty) {
    yield EbookPageData(
      text: '',
      lineHeightFactor: factor,
      startOffset: 0,
      endOffset: 0,
    );
    return;
  }

  // 两个 painter 仅持有当前章；候选页校验可发现页尾换行生成的额外空行。
  TextPainter createPainter(String value) => TextPainter(
    text: TextSpan(text: value, style: textStyle),
    textDirection: TextDirection.ltr,
    textScaler: TextScaler.noScaling,
    locale: locale,
  );
  final TextPainter painter = createPainter(text);
  final TextPainter pagePainter = createPainter('');
  try {
    painter.layout(maxWidth: width);
    if (isCurrent != null) {
      yield null;
      if (!isCurrent()) return;
    }
    final List<LineMetrics> metrics = painter.computeLineMetrics();
    if (metrics.isEmpty) throw StateError('当前章节未能生成文字行');
    final List<int> starts = <int>[0];
    final List<int> metricIndexes = <int>[0];
    double largestLine = 0;
    for (int line = 0; line < metrics.length; line++) {
      if (isCurrent != null && line > 0 && line % 16 == 0) {
        yield null;
        if (!isCurrent()) return;
      }
      final LineMetrics metric = metrics[line];
      largestLine = math.max(
        largestLine,
        math.max(metric.height, metric.ascent + metric.descent),
      );
      if (line == 0) continue;
      final double y = math.max(0, metric.baseline - metric.ascent / 2);
      final TextPosition position = painter.getPositionForOffset(Offset(0, y));
      // 视觉左端未必是逻辑行首，双向文本也必须用原文行边界。
      final int at = _safePairBoundary(
        text,
        painter.getLineBoundary(position).start,
      );
      if (at > starts.last && at < text.length) {
        starts.add(at);
        metricIndexes.add(line);
      }
    }
    starts.add(text.length);
    metricIndexes.add(metrics.length);

    // 基线/ascent/descent 和实际高度共同估计占用；不再假设每行等高。
    double occupied(int first, int end) {
      final LineMetrics top = metrics[metricIndexes[first]];
      final int lastIndex = math.max(
        metricIndexes[first],
        metricIndexes[end] - 1,
      );
      final LineMetrics bottom = metrics[lastIndex];
      return bottom.baseline +
          math.max(bottom.descent, bottom.height - bottom.ascent) -
          (top.baseline - top.ascent);
    }

    const double roundingReserve = 2;
    final double comfortable = height - math.max(roundingReserve, largestLine);
    int first = 0;
    while (first < starts.length - 1) {
      int end = first + 1;
      // 优先空出一行；小内容区至少尝试一行，仍超高则明确报错而不是裁剪。
      while (end + 1 < starts.length &&
          occupied(first, end + 1) <= comfortable) {
        end++;
      }
      while (true) {
        final String slice = text.substring(starts[first], starts[end]);
        pagePainter.text = TextSpan(text: slice, style: textStyle);
        pagePainter.layout(maxWidth: width);
        final List<LineMetrics> pageMetrics = pagePainter.computeLineMetrics();
        final double inkBottom = pageMetrics.isEmpty
            ? 0
            : pageMetrics.last.baseline + pageMetrics.last.descent;
        // 新页首尾的 leading 与 emoji 回退可能改变高度，因此以候选页实测兜底。
        if (math.max(pagePainter.height, inkBottom) + roundingReserve <=
            height) {
          yield EbookPageData(
            text: slice,
            lineHeightFactor: factor,
            startOffset: starts[first],
            endOffset: starts[end],
          );
          if (isCurrent?.call() == false) return;
          break;
    }
    if (end == first + 1) {
      // 连一行都放不下说明内容区太矮或字号太大，报错让用户调整而不是无限细分。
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
    pagePainter.dispose();
  }
}

/// 将断点退到完整代理对之前，避免 emoji 或生僻字被拆成两个残片。
int _safePairBoundary(String text, int offset) {
  if (offset <= 0 || offset >= text.length) return offset;
  final int previous = text.codeUnitAt(offset - 1);
  final int current = text.codeUnitAt(offset);
  if (previous >= 0xd800 &&
      previous <= 0xdbff &&
      current >= 0xdc00 &&
      current <= 0xdfff) {
    return offset - 1;
  }
  return offset;
}
// #endregion
