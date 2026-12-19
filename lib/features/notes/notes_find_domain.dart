// ─────────────────────────────────────────────────────────────
// 职责：当前笔记 Markdown 原文的字面查找，返回可直接用于编辑器的 UTF-16 范围。
// 对外入口：NotesFindMatch、findNotesText、nextNotesFindIndex；不碰控件、IO 或时钟。
// 取舍：只折叠英文 A-Z，且保持字符串长度不变，避免 Unicode 转小写改变原文偏移；
//       空关键词不匹配，空白与 Markdown 符号按原样匹配，不执行正则或替换。
// ─────────────────────────────────────────────────────────────

// #region 不可变命中与字面匹配
/// 原文内一处完整字面命中，范围左闭右开，不携带可变编辑状态。
class NotesFindMatch {
  /// 偏移由纯查找生成；页面只应用选区，不能用本对象改写正文。
  const NotesFindMatch({required this.start, required this.end});

  /// 原文 UTF-16 起点，与 Flutter TextSelection 共用计量。
  final int start;

  /// 原文 UTF-16 终点，不包含终点字符。
  final int end;
}

// 只转换 ASCII 英文字母，代理字符与其他文字原样保留，命中无需反向映射位置。
String _foldEnglishCase(String text) => String.fromCharCodes(
  text.codeUnits.map((unit) => unit >= 65 && unit <= 90 ? unit + 32 : unit),
);

/// 不区分英文大小写的原文字面查找；非重叠命中按位置升序，结果不可变。
List<NotesFindMatch> findNotesText(String text, String keyword) {
  if (keyword.isEmpty || text.isEmpty) return const <NotesFindMatch>[];
  final String haystack = _foldEnglishCase(text);
  final String needle = _foldEnglishCase(keyword);
  final List<NotesFindMatch> matches = <NotesFindMatch>[];
  int offset = 0;
  while (offset <= haystack.length - needle.length) {
    final int start = haystack.indexOf(needle, offset);
    if (start < 0) break;
    final int end = start + needle.length;
    // 拒绝落在代理对中间的范围，即使调用边界传入了孤立代理字符也不切坏正文选区。
    if (_isCharacterBoundary(text, start) && _isCharacterBoundary(text, end)) {
      matches.add(NotesFindMatch(start: start, end: end));
    }
    offset = end;
  }
  return List<NotesFindMatch>.unmodifiable(matches);
}

// Dart 字符串偏移是 UTF-16；只排除高低代理对之间的内部边界，不擅自合并字素簇。
bool _isCharacterBoundary(String text, int offset) {
  if (offset <= 0 || offset >= text.length) return true;
  final int left = text.codeUnitAt(offset - 1);
  final int right = text.codeUnitAt(offset);
  return !(left >= 0xd800 &&
      left <= 0xdbff &&
      right >= 0xdc00 &&
      right <= 0xdfff);
}
// #endregion

// #region 循环导航规则
/// 首次下一处选第一处、首次上一处选末处；之后循环导航，无命中返回 -1。
int nextNotesFindIndex({
  required int count,
  required int currentIndex,
  required bool previous,
}) {
  if (count <= 0) return -1;
  if (currentIndex < 0 || currentIndex >= count) {
    return previous ? count - 1 : 0;
  }
  return (currentIndex + (previous ? -1 : 1) + count) % count;
}
// #endregion
