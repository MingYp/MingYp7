// ─────────────────────────────────────────────────────────────
// 文件：lib/features/notes/notes_reminders_domain.dart
// 职责：笔记提醒与复习提醒的纯模型、间隔规则与时间格式化，不依赖数据库、通知插件或系统时钟。
// 对外入口：NoteReminderKind、NoteReminder、reviewReminderDays、buildReviewReminderTimes、formatNoteReminderTime。
// 取舍：提醒只保存触发时刻与类型，不保存正文副本；复习间隔固定 1、2、4、7、15、30 天，
//       由同一个起算时刻依次推后 N×24 小时（用本地日历日加天数，避免夏令时偏移）。
// ─────────────────────────────────────────────────────────────

// #region 模型
/// 提醒类型：一次性笔记提醒或按间隔复习提醒。
enum NoteReminderKind {
  /// 用户在选定日期时刻提醒查看这篇笔记。
  note,

  /// 间隔复习提醒：1、2、4、7、15、30 天后各提醒一次。
  review,
}

/// 提醒类型的中文标签，用于管理列表展示。
extension NoteReminderKindLabel on NoteReminderKind {
  /// 返回「笔记提醒」或「复习提醒」。
  String get label => switch (this) {
    NoteReminderKind.note => '笔记提醒',
    NoteReminderKind.review => '复习提醒',
  };
}

/// 一条已保存的笔记提醒：主键、所属笔记、类型、触发时刻与创建时间。
class NoteReminder {
  /// 构造：id 为空表示尚未落库；dueAt 为本地时间。
  const NoteReminder({
    this.id,
    required this.noteId,
    required this.kind,
    required this.dueAt,
    this.createdAt = 0,
  });

  /// 数据库主键；为空表示尚未保存。
  final int? id;

  /// 所属笔记主键。
  final int noteId;

  /// 提醒类型。
  final NoteReminderKind kind;

  /// 触发时刻（本地时间）。
  final DateTime dueAt;

  /// 创建时间毫秒时间戳。
  final int createdAt;
}

// 复习间隔（天）：固定六档，符合清单的 1、2、4、7、15、30 天口径。
const List<int> reviewReminderDays = <int>[1, 2, 4, 7, 15, 30];
// #endregion

// #region 纯规则
/// 以 [base] 的本地时分秒为基准，生成逐档加天数的复习提醒时刻（未过滤过去时刻）。
List<DateTime> buildReviewReminderTimes(DateTime base) {
  final List<DateTime> times = <DateTime>[];
  // 逐档按本地日历加天数，保持同一时分秒且不受夏令时 23/25 小时影响。
  for (final int days in reviewReminderDays) {
    times.add(
      DateTime(
        base.year,
        base.month,
        base.day + days,
        base.hour,
        base.minute,
        base.second,
      ),
    );
  }
  return List<DateTime>.unmodifiable(times);
}

/// 把提醒时刻格式化为「yyyy-MM-dd HH:mm」本地时间文本。
String formatNoteReminderTime(DateTime time) {
  String two(int value) => value.toString().padLeft(2, '0');
  return '${time.year.toString().padLeft(4, '0')}-${two(time.month)}-${two(time.day)} '
      '${two(time.hour)}:${two(time.minute)}';
}
// #endregion
