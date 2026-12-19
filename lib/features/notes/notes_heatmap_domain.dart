// ─────────────────────────────────────────────────────────────
// 文件：lib/features/notes/notes_heatmap_domain.dart
// 职责：按笔记最后保存日期统计每日写作字数的纯规则，不依赖界面、数据库或系统时钟。
// 对外入口：NotesWritingDay、NotesHeatmapData、notesHeatmap。
// 取舍：只按每篇笔记的最后保存日期归属当天，不重建历史版本；字数按非空白 Unicode 码点统计，
//       包含 Markdown 标记，与编辑器的字数口径一致；回收站笔记不计入。
// ─────────────────────────────────────────────────────────────

import 'notes_domain.dart';
import 'notes_editor_domain.dart';

// #region 数据模型
/// 一天的写作统计：日期（UTC 零点表示自然日）、当天更新的笔记数与字数。
class NotesWritingDay {
  /// 构造：没有记录的日期字数为 0、篇数为 0。
  const NotesWritingDay({
    required this.date,
    required this.notes,
    required this.characters,
  });

  /// 自然日，用 UTC 零点表示，避免时区偏移改变日期。
  final DateTime date;

  /// 当天最后保存过的活跃笔记数量。
  final int notes;

  /// 当天最后保存过的笔记字数合计（非空白 Unicode 码点）。
  final int characters;
}

/// 一段时间的写作热力图数据：逐日统计与汇总。
class NotesHeatmapData {
  /// 构造：days 按日期升序包含范围内每一天（没有写作的日期为 0）。
  const NotesHeatmapData({
    required this.days,
    required this.totalCharacters,
    required this.activeDays,
    required this.maxCharacters,
  });

  /// 逐日统计，长度等于请求的天数。
  final List<NotesWritingDay> days;

  /// 范围内总字数。
  final int totalCharacters;

  /// 有写作记录（字数大于 0）的天数。
  final int activeDays;

  /// 单日最大字数，用于图例分档或展示。
  final int maxCharacters;
}
// #endregion

// #region 统计
/// 把日期格式化为 yyyy-MM-dd 键，供按天聚合与页面查找共用。
String notesHeatmapDateKey(DateTime date) {
  final String month = date.month.toString().padLeft(2, '0');
  final String day = date.day.toString().padLeft(2, '0');
  return '${date.year.toString().padLeft(4, '0')}-$month-$day';
}

/// 统计截至 [today] 的最近 [days] 天写作量；[days] 小于 1 时按 1 天处理。
NotesHeatmapData notesHeatmap({
  required Iterable<Note> notes,
  required DateTime today,
  int days = 182,
}) {
  final int span = days < 1 ? 1 : days;
  // 只取年月日构造 UTC 零点，日期加减不受夏令时影响。
  final DateTime end = DateTime.utc(today.year, today.month, today.day);
  final DateTime start = end.subtract(Duration(days: span - 1));
  final Map<String, int> noteCounts = <String, int>{};
  final Map<String, int> characterCounts = <String, int>{};
  // 逐篇活跃笔记按其最后保存的本地日期归属到当天，同一天多篇累加。
  for (final Note note in notes) {
    // 回收站笔记不计入写作统计，避免已删除内容虚增字数。
    if (note.isDeleted) continue;
    final DateTime updated = note.updatedAt;
    final DateTime day = DateTime.utc(updated.year, updated.month, updated.day);
    // 不在统计范围内的更新不计入，避免把更早的写作算进近几周。
    if (day.isBefore(start) || day.isAfter(end)) continue;
    final String key = notesHeatmapDateKey(day);
    noteCounts[key] = (noteCounts[key] ?? 0) + 1;
    characterCounts[key] =
        (characterCounts[key] ?? 0) + notesEditorStatistics(note.content).characters;
  }
  final List<NotesWritingDay> result = <NotesWritingDay>[];
  int totalCharacters = 0;
  int activeDays = 0;
  int maxCharacters = 0;
  // 从最早一天逐日生成记录，没有写作的日期补 0，保证热力图日期连续。
  for (int offset = 0; offset < span; offset++) {
    final DateTime date = start.add(Duration(days: offset));
    final String key = notesHeatmapDateKey(date);
    final int characters = characterCounts[key] ?? 0;
    result.add(
      NotesWritingDay(
        date: date,
        notes: noteCounts[key] ?? 0,
        characters: characters,
      ),
    );
    totalCharacters += characters;
    // 只有字数大于 0 才算有写作记录的一天。
    if (characters > 0) activeDays++;
    // 记录单日最高字数，用于汇总展示。
    if (characters > maxCharacters) maxCharacters = characters;
  }
  return NotesHeatmapData(
    days: List<NotesWritingDay>.unmodifiable(result),
    totalCharacters: totalCharacters,
    activeDays: activeDays,
    maxCharacters: maxCharacters,
  );
}
// #endregion
