// ─────────────────────────────────────────────────────────────
// 职责：离线朗读的纯 UTF16 定位与按段落分块，不读平台、时钟、文件或数据库。
// 对外入口：EbookSpeechChunk、safeSpeechOffset、normalizeSpeechLocation、nextSpeechChunk。
// 取舍：只用旧 canonical 的标题与正文；空白仍属于原文位置，图片不计数。
//       优先段落/句末，长段硬截也不劈代理对；系统上限更小时尊重系统值。
// ─────────────────────────────────────────────────────────────

import 'ebook_domain.dart';

// #region 不可变语音片段与安全位置
/// 一个系统 utterance 的原文范围，native 收到的文本已由 Dart 完整分好。
class EbookSpeechChunk {
  /// 范围左闭右开，text 必须与 canonical.substring(startOffset,endOffset) 相等。
  const EbookSpeechChunk({
    required this.chapterIndex,
    required this.startOffset,
    required this.endOffset,
    required this.text,
  });

  /// 所属 canonical 章节。
  final int chapterIndex;

  /// 系统 range 回调加上本值才是章内 UTF16 位置。
  final int startOffset;

  /// done 回调确认后才可以保存到此处，暂停不能猜测已读到段尾。
  final int endOffset;

  /// 原文片段；没有 normalize、trim 或 Kotlin 二次拆段。
  final String text;
}

/// 向前夹取到完整 UTF16 字符边界，不把半个代理对交给系统 TTS。
int safeSpeechOffset(String text, int offset) {
  final int value = offset.clamp(0, text.length);
  if (value > 0 && value < text.length) {
    final int previous = text.codeUnitAt(value - 1);
    final int next = text.codeUnitAt(value);
    if (previous >= 0xd800 &&
        previous <= 0xdbff &&
        next >= 0xdc00 &&
        next <= 0xdfff) {
      return value - 1;
    }
  }
  return value;
}

/// 只夹取现有章与字符，不把旧页号或图片高度转换成语音位置。
EbookLocation normalizeSpeechLocation(
  List<EbookChapter> chapters,
  EbookLocation location,
) {
  if (chapters.isEmpty) {
    // 没有章节时任何位置都无意义，归一到原点由调用方决定如何提示。
    return const EbookLocation(chapterIndex: 0, offset: 0);
  }
  final int index = location.chapterIndex.clamp(0, chapters.length - 1);
  return EbookLocation(
    chapterIndex: index,
    offset: safeSpeechOffset(chapterFullText(chapters[index]), location.offset),
  );
}
// #endregion

// #region 原文段落回听
/// 返回当前非空段落的上一非空段落起点；章首继续回到前章末段，全书首段停在起点。
/// 换行是 canonical 段落边界，空白行被跳过；系统 utterance 的硬截断不参与此规则。
EbookLocation previousSpeechParagraph(
  List<EbookChapter> chapters,
  EbookLocation location,
) {
  // 空书没有可回听段落，与既有位置归一化保持一致。
  if (chapters.isEmpty) return const EbookLocation(chapterIndex: 0, offset: 0);
  final EbookLocation current = normalizeSpeechLocation(chapters, location);
  // 当前章向前找不到时才进入前章，不扫描或缓存整本书的段落索引。
  for (int chapter = current.chapterIndex; chapter >= 0; chapter--) {
    final String text = chapterFullText(chapters[chapter]);
    int cursor = chapter == current.chapterIndex ? current.offset : text.length;
    // 当前章先退过所在段；若位于换行/空白间隙，则上一非空段就是回听目标。
    if (chapter == current.chapterIndex &&
        cursor < text.length &&
        !_isParagraphBreak(text.codeUnitAt(cursor))) {
      int lineStart = cursor;
      // 找到所在行首，不劈开 UTF16 字符，也不按语音片段大小猜原文边界。
      while (lineStart > 0 &&
          !_isParagraphBreak(text.codeUnitAt(lineStart - 1))) {
        lineStart--;
      }
      int lineEnd = cursor;
      // 只有这一行确实有文字才跳过它；纯空白间隙应回到紧邻的上一段。
      while (lineEnd < text.length &&
          !_isParagraphBreak(text.codeUnitAt(lineEnd))) {
        lineEnd++;
      }
      // 当前非空段整段跳过，连点可逐段向前；全书首段最终仍夹到起点。
      if (text.substring(lineStart, lineEnd).trim().isNotEmpty) {
        cursor = lineStart;
      }
    }
    // 跳过段间空白后寻找最近一个非空段，只向前扫描，不反复 split 大段正文。
    while (cursor > 0) {
      // 先跳过换行与缩进，避免把空白行当成一次有效回听。
      while (cursor > 0 && _isWhitespace(text.codeUnitAt(cursor - 1))) {
        cursor--;
      }
      // 当前章只剩空白时继续上一章。
      if (cursor == 0) break;
      int start = cursor;
      // 退到目标段的行首，保留真实原文偏移而非删除正文空白。
      while (start > 0 && !_isParagraphBreak(text.codeUnitAt(start - 1))) {
        start--;
      }
      // 行首缩进不需要发声，返回首个实际字符以避免额外无声片段。
      while (start < cursor && _isWhitespace(text.codeUnitAt(start))) {
        start++;
      }
      return EbookLocation(
        chapterIndex: chapter,
        offset: safeSpeechOffset(text, start),
      );
    }
  }
  return const EbookLocation(chapterIndex: 0, offset: 0);
}

// 与导入后 canonical 的行段边界一致，CRLF 两个码元都视为段间空白。
bool _isParagraphBreak(int unit) =>
    unit == 0x0a || unit == 0x0d || unit == 0x2028 || unit == 0x2029;
// #endregion

// #region 按 canonical 原文连续分块
/// 查找下一段可发声原文，默认约两千 UTF16、最高三千并受系统输入上限约束。
/// 短段/章尾可不足一千；不为凑长度拼入另一章，不缓存或修改整本正文。
EbookSpeechChunk? nextSpeechChunk(
  List<EbookChapter> chapters,
  EbookLocation location, {
  required int maxInputLength,
  int preferredLength = 2000,
}) {
  if (chapters.isEmpty) return null;
  if (maxInputLength < 2) throw ArgumentError('系统语音输入上限不足以容纳完整字符');
  final int cap = preferredLength.clamp(1000, 3000).clamp(2, maxInputLength);
  final EbookLocation normalized = normalizeSpeechLocation(chapters, location);
  for (
    int chapter = normalized.chapterIndex;
    chapter < chapters.length;
    chapter++
  ) {
    final String text = chapterFullText(chapters[chapter]);
    int start = chapter == normalized.chapterIndex ? normalized.offset : 0;
    // 跳过纯空白不产生无声 utterance，但仍用真实下一个原文偏移而非删除空白。
    while (start < text.length && _isWhitespace(text.codeUnitAt(start))) {
      start++;
    }
    if (start == text.length) continue;
    final int hardEnd = safeSpeechOffset(text, start + cap);
    int end = hardEnd;
    if (hardEnd < text.length) {
      final int minimum = start + (cap ~/ 2);
      // 在后半段优先完整段落，再退句末，防止一堆短段造成系统频繁切换。
      int sentenceEnd = -1;
      for (int index = hardEnd - 1; index >= minimum; index--) {
        final int unit = text.codeUnitAt(index);
        if (unit == 0x0a || unit == 0x0d) {
          end = index + 1;
          break;
        }
        if (sentenceEnd < 0 && _isSentenceEnd(unit)) sentenceEnd = index + 1;
      }
      if (end == hardEnd && sentenceEnd > start) end = sentenceEnd;
    }
    // cap>=2 且 start 已完整，至少一个 Unicode 字符可前进，不陷入代理对死循环。
    end = safeSpeechOffset(text, end);
    return EbookSpeechChunk(
      chapterIndex: chapter,
      startOffset: start,
      endOffset: end,
      text: text.substring(start, end),
    );
  }
  return null;
}

bool _isWhitespace(int unit) =>
    unit == 0x20 ||
    (unit >= 0x09 && unit <= 0x0d) ||
    unit == 0x85 ||
    unit == 0xa0 ||
    unit == 0x1680 ||
    (unit >= 0x2000 && unit <= 0x200a) ||
    unit == 0x2028 ||
    unit == 0x2029 ||
    unit == 0x202f ||
    unit == 0x205f ||
    unit == 0x3000 ||
    unit == 0xfeff;

bool _isSentenceEnd(int unit) =>
    unit == 0x3002 ||
    unit == 0xff01 ||
    unit == 0xff1f ||
    unit == 0x2e ||
    unit == 0x21 ||
    unit == 0x3f ||
    unit == 0x3b ||
    unit == 0xff1b;
// #endregion
