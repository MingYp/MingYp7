// ─────────────────────────────────────────────────────────────
// 职责：前台正文停留的不可变片段、当地日边界拆分与纯汇总，不读取时钟或数据库。
// 对外入口：splitReadingInterval、sumReadingMilliseconds 与统计值对象。
// 取舍：输入时长是控制层测得的单调经过时间；日期归属由控制层明确提供，
//       不将停留、位置百分比或朗读片段解释为用户真实阅读量。
// ─────────────────────────────────────────────────────────────

// #region 纯区间拆分
/// 当地自然日边界在本段单调区间中的偏移；首项从零开始。
class EbookReadingDayBoundary {
  /// 日期格式由控制层固定为 yyyy-MM-dd，不在领域层猜测设备时区。
  const EbookReadingDayBoundary({required this.day, required this.offsetMs});

  /// 用户设备当地日期。
  final String day;

  /// 相对区间起点的毫秒偏移，而非系统绝对时间。
  final int offsetMs;
}

/// 可幂等提交的一个自然日停留片段，不含任何可变业务控制器。
class EbookReadingSegment {
  /// 同一片段重试时保持 key，避免失败应答后的重试重复累计。
  const EbookReadingSegment({
    required this.key,
    required this.bookId,
    required this.title,
    required this.generation,
    required this.day,
    required this.milliseconds,
  });

  /// 跨重试不变的提交身份，独立于章节和页号。
  final String key;

  /// 原 books 自增身份，不因书名修改而变化。
  final int bookId;

  /// 记录当时的书名，删书后仍能识别历史所属书籍。
  final String title;

  /// 统计清理代号，旧片段不能在清理后复活已清数据。
  final int generation;

  /// 此片段归属的设备当地自然日。
  final String day;

  /// 由单调时钟提供的实际经过毫秒，不是阅读字符数量。
  final int milliseconds;
}

/// 按调用方提供的当地日边界精确拆分，不读取日期、不补进程死亡间隙。
/// 校时造成的墙上时钟跳变不会改变已测得的单调时长。
List<EbookReadingSegment> splitReadingInterval({
  required String intervalKey,
  required int bookId,
  required String title,
  required int generation,
  required int milliseconds,
  required List<EbookReadingDayBoundary> boundaries,
}) {
  // 没有时长就不产生任何片段：这是正常的「没读」，不是错误。
  if (milliseconds <= 0) return const <EbookReadingSegment>[];
  // 边界必须从 0 ms 开始，否则第一段之前有一段时长会无处归属。
  if (boundaries.isEmpty || boundaries.first.offsetMs != 0) {
    throw ArgumentError('停留区间必须提供从零开始的当地日边界');
  }
  final List<EbookReadingSegment> result = <EbookReadingSegment>[];
  // 逐段切分：每段的结束位置就是下一段的起点，最后一段到 milliseconds 为止。
  for (int index = 0; index < boundaries.length; index++) {
    final EbookReadingDayBoundary boundary = boundaries[index];
    // 边界合法性：日期键非空、偏移非负、且严格递增（不允许重复或倒退）。
    if (boundary.day.isEmpty ||
        boundary.offsetMs < 0 ||
        (index > 0 && boundary.offsetMs <= boundaries[index - 1].offsetMs)) {
      throw ArgumentError('当地日边界必须按非负偏移严格递增');
    }
    // 起点夹到 [0, milliseconds]，终点夹到 [起点, milliseconds]。
    // 夹紧而不是报错：边界是调用方算的，超出的部分自然不该计入。
    final int start = boundary.offsetMs.clamp(0, milliseconds);
    final int end =
        (index + 1 < boundaries.length
                ? boundaries[index + 1].offsetMs
                : milliseconds)
            .clamp(start, milliseconds);
    // 零长度段（比如边界正好落在总时长上）跳过，不产生空片段。
    if (end <= start) continue;
    result.add(
      EbookReadingSegment(
        // key 带段序号：同一区间被重放时 key 相同，幂等写入靠它。
        key: '$intervalKey:$index',
        bookId: bookId,
        title: title,
        generation: generation,
        day: boundary.day,
        milliseconds: end - start,
      ),
    );
  }
  return List<EbookReadingSegment>.unmodifiable(result);
}
// #endregion

// #region 不可变统计与纯汇总
/// 一天内某本书的已持久化正文停留，不代表读字数或读完数量。
class EbookReadingDaily {
  /// 只接受已汇总数值，不在构造时推断日期或补充旧历史。
  const EbookReadingDaily({required this.day, required this.milliseconds});

  /// 汇总所属当地自然日。
  final String day;

  /// 已持久化的当日停留毫秒。
  final int milliseconds;
}

/// 稳定独立的书籍历史；源书删除也保留身份和名称快照。
class EbookReadingBook {
  /// 每日列表冻结，统计页排序不能改写领域快照。
  EbookReadingBook({
    required this.key,
    required this.title,
    required this.removed,
    required List<EbookReadingDaily> days,
  }) : days = List<EbookReadingDaily>.unmodifiable(days);

  /// 历史的独立稳定身份，源书移除后仍然保留。
  final String key;

  /// 当前书名或历史名称快照，不靠同名书合并历史。
  final String title;

  /// 源书已不存在时明确展示“已移除书籍”，不伪装可继续打开。
  final bool removed;

  /// 只读每日记录；空集合表示未记录而不是推算出的历史零值。
  final List<EbookReadingDaily> days;

  /// 累计只汇总已有片段，不读取当前页面计时器。
  int get totalMilliseconds => sumReadingMilliseconds(days);
}

/// 仅检查 SQLite/VM 有符号 64 位可表示性，不设新的产品时长上限。
/// 先用 BigInt 加法，避免原生 int 回绕或 SQLite 自动转 REAL 后静默破坏精度。
int addReadingMilliseconds(int left, int right) {
  if (left < 0 || right < 0) {
    throw ArgumentError('正文停留毫秒不能为负数');
  }
    final BigInt total = BigInt.from(left) + BigInt.from(right);
    if (total > BigInt.parse('9223372036854775807')) {
      // 相加后超过 int64 就拒绝合并，不写回一个溢出的值破坏历史有效数据。
      throw StateError('正文停留累计超出64位整数可表示范围；未改写历史有效值');
  }
  return total.toInt();
}

/// 日期汇总仍是纯值，不在读取期间推进正在计时的页面。
int sumReadingMilliseconds(Iterable<EbookReadingDaily> days) => days.fold<int>(
  0,
  (int total, EbookReadingDaily day) => addReadingMilliseconds(
    total,
    day.milliseconds < 0 ? 0 : day.milliseconds,
  ),
);

/// 合并各书同日停留；读书页的唯一活动所有者保证源区间没有叠页双计。
List<EbookReadingDaily> aggregateReadingDays(Iterable<EbookReadingBook> books) {
  final Map<String, int> totals = <String, int>{};
  for (final EbookReadingBook book in books) {
    for (final EbookReadingDaily day in book.days) {
      totals.update(
        day.day,
        (int old) => addReadingMilliseconds(
          old,
          day.milliseconds < 0 ? 0 : day.milliseconds,
        ),
        ifAbsent: () => addReadingMilliseconds(
          0,
          day.milliseconds < 0 ? 0 : day.milliseconds,
        ),
      );
    }
  }
  final List<String> days = totals.keys.toList()
    ..sort((a, b) => b.compareTo(a));
  return List<EbookReadingDaily>.unmodifiable(
    days.map(
      (String day) => EbookReadingDaily(day: day, milliseconds: totals[day]!),
    ),
  );
}

/// 展示已落盘毫秒，向下取整避免不足一秒被说成完整一秒的阅读。
String formatReadingStay(int milliseconds) {
  final int seconds = (milliseconds < 0 ? 0 : milliseconds) ~/ 1000;
  final int hours = seconds ~/ 3600;
  final int minutes = (seconds ~/ 60) % 60;
  final int rest = seconds % 60;
  return hours > 0 ? '$hours小时$minutes分$rest秒' : '$minutes分$rest秒';
}
// #endregion
