// ─────────────────────────────────────────────────────────────
// 文件：lib/features/checkin/mood_domain.dart
// 职责：每日心情档位、月历网格与月度统计的纯函数，不依赖界面与存储。
// 对外入口：MoodOption、moodOptions、moodOptionOf、DailyMood、moodMonthWeeks、MoodMonthSummary、summarizeMoods。
// 取舍：心情用 1～5 的整数档位保存，emoji 与文字只是展示层映射，方便以后换表情不改数据。
// ─────────────────────────────────────────────────────────────

// #region 心情档位
/// 一个心情档位：分值、表情与中文标签。
class MoodOption {
  /// 构造：分值与表情、标签一一对应，页面与统计共用同一份定义。
  const MoodOption({
    required this.value,
    required this.emoji,
    required this.label,
  });

  /// 心情分值 1～5，越大表示越好。
  final int value;

  /// 表情符号，用于按钮与月历格子。
  final String emoji;

  /// 中文标签，例如「很好」。
  final String label;
}

/// 五个心情档位，顺序从低到高；存储只写分值，不写表情文本。
const List<MoodOption> moodOptions = <MoodOption>[
  MoodOption(value: 1, emoji: '😞', label: '很差'),
  MoodOption(value: 2, emoji: '😕', label: '较差'),
  MoodOption(value: 3, emoji: '😐', label: '一般'),
  MoodOption(value: 4, emoji: '🙂', label: '不错'),
  MoodOption(value: 5, emoji: '😄', label: '很好'),
];

/// 按分值查找心情档位；不在 1～5 范围内时返回 null。
MoodOption? moodOptionOf(int value) {
  // 线性遍历五个档位即可，数据量固定且可读性最好。
  for (final MoodOption option in moodOptions) {
    // 找到分值相同的档位就返回，供按钮与统计文案共用。
    if (option.value == value) return option;
  }
  return null;
}
// #endregion

// #region 记录与统计
/// 一天的心情记录：日期 yyyy-MM-dd、分值 1～5、一句备注与更新时间。
class DailyMood {
  /// 构造：日期与分值必填，备注可以为空。
  const DailyMood({
    required this.date,
    required this.mood,
    required this.note,
    required this.updatedAt,
  });

  /// 所属日期，格式 yyyy-MM-dd，同时是数据库主键。
  final String date;

  /// 心情分值 1～5。
  final int mood;

  /// 一句话备注，可为空串。
  final String note;

  /// 最近一次保存时间的毫秒时间戳。
  final int updatedAt;
}

/// 一个月的心情统计：记录天数与平均分。
class MoodMonthSummary {
  /// 构造：没有记录时平均分为 0，由页面决定显示「暂无」而不是 0 分。
  const MoodMonthSummary({required this.days, required this.average});

  /// 本月已记录的天数。
  final int days;

  /// 本月平均心情分（1～5）；无记录时为 0。
  final double average;
}

/// 生成某年某月的月历网格：每行 7 格，周一为首列，不属于本月的格子为 null。
List<List<int?>> moodMonthWeeks(int year, int month) {
  // DateTime.utc 的下个月第 0 天就是本月最后一天，不受本地时区影响。
  final int daysInMonth = DateTime.utc(year, month + 1, 0).day;
  final int firstWeekday = DateTime.utc(year, month, 1).weekday;
  final List<List<int?>> weeks = <List<int?>>[];
  List<int?> week = List<int?>.filled(7, null);
  int column = firstWeekday - 1;
  // 从 1 号排到月末，每填满 7 格就收成一周。
  for (int day = 1; day <= daysInMonth; day++) {
    week[column] = day;
    column++;
    // 列走到第 8 列说明这一周已满，换新的一行并从周一开始。
    if (column == 7) {
      weeks.add(week);
      week = List<int?>.filled(7, null);
      column = 0;
    }
  }
  // 最后一行没有填满 7 格也要保留，剩余位置保持 null。
  if (column != 0) weeks.add(week);
  return weeks;
}

/// 汇总指定年月的心情记录：返回记录天数与平均分，不属于该月的记录忽略。
MoodMonthSummary summarizeMoods(
  Iterable<DailyMood> moods, {
  required int year,
  required int month,
}) {
  final String prefix =
      '${year.toString().padLeft(4, '0')}-${month.toString().padLeft(2, '0')}-';
  int days = 0;
  int total = 0;
  // 逐条判断日期前缀是否属于本月，只累计本月记录。
  for (final DailyMood mood in moods) {
    // 不属于本月的记录不计入天数与平均分。
    if (!mood.date.startsWith(prefix)) continue;
    days++;
    total += mood.mood;
  }
  return MoodMonthSummary(days: days, average: days == 0 ? 0 : total / days);
}
// #endregion
