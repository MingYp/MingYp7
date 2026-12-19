// 职责：列表搜索命中片段与原文UTF16定位；入口firstNotesSearchMatch和notesSearchExcerpt。
// 取舍：用转义后的字面正则取得原文范围，不拿转小写后的字符偏移直接切正文。
import 'notes_domain.dart';
import 'notes_find_domain.dart';

/// 返回第一处真实原文命中，查询为空或没有可靠范围时不猜测位置。
NotesFindMatch? firstNotesSearchMatch(String content, String keyword) {
  // 空词不是一个可定位的正文目标，保留原编辑器默认光标。
  if (keyword.trim().isEmpty) return null;
  final match = RegExp(
    RegExp.escape(keyword.trim()),
    caseSensitive: false,
    unicode: true,
  ).firstMatch(content);
  // 未命中时标题仍可能匹配，不能错误跳到原文第一行当作正文命中。
  if (match == null) return null;
  return NotesFindMatch(start: match.start, end: match.end);
}

/// 截取第一处命中周围的正文，省略只影响摘要，不改变源范围或保存内容。
String notesSearchExcerpt(String content, String keyword) {
  final match = firstNotesSearchMatch(content, keyword);
  // 标题命中或没有正文词时沿用普通摘要，用户仍能打开完整笔记。
  if (match == null) return extractExcerpt(content);
  int start = (match.start - 80).clamp(0, content.length);
  int end = (match.end + 100).clamp(0, content.length);
  // 摘要边缘不切开UTF16代理对，含表情的笔记也不生成孤立字符。
  if (start > 0 &&
      content.codeUnitAt(start) >= 0xdc00 &&
      content.codeUnitAt(start) <= 0xdfff)
    start--;
  // 右边缘落在低代理字符前时补齐完整码点，不截掉命中附近文字。
  if (end < content.length &&
      content.codeUnitAt(end) >= 0xdc00 &&
      content.codeUnitAt(end) <= 0xdfff)
    end++;
  return '${start > 0 ? '…' : ''}${extractExcerpt(content.substring(start, end))}${end < content.length ? '…' : ''}';
}
