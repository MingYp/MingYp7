// 职责：跨笔记待办总览的纯值对象与原文行定位；入口pendingNotesTodos和NotesTodoBatch。
// 取舍：复用预览相同的AST源偏移，仅汇总可靠映射的未完成事项，不复制或另存任务状态。
import 'notes_task_domain.dart';

/// 一条已保存原文中的未完成事项，偏移只对本次笔记版本有效。
class NotesTodo {
  /// 调用方注入身份与版本，不通过任务文字猜测重复条目的位置。
  const NotesTodo({
    required this.noteId,
    required this.noteTitle,
    required this.updatedAt,
    required this.offset,
    required this.lineStart,
    required this.lineEnd,
    required this.lineNumber,
    required this.label,
    this.dueDate,
    this.repeatLabel,
    this.important = false,
  });
  final int noteId, updatedAt, offset, lineStart, lineEnd, lineNumber;
  final String noteTitle, label;

  /// 截止日期（yyyy-MM-dd）；空表示未设置。
  final String? dueDate;

  /// 重复标签（每天/每周/每月）；空表示不重复。
  final String? repeatLabel;

  /// 是否为重要待办（@important 标记）。
  final bool important;
}

/// 一批扫描结果只持有摘要与可靠位置，避免总览常驻全部私人笔记正文。
class NotesTodoBatch {
  /// 冻结集合以隔离界面筛选，失败条目也必须显式保留身份说明。
  NotesTodoBatch({
    required Iterable<NotesTodo> items,
    required Iterable<String> problems,
    required this.lastId,
    required this.scanned,
    required this.hasMore,
    required this.unmapped,
  }) : items = List.unmodifiable(items),
       problems = List.unmodifiable(problems);
  final List<NotesTodo> items;
  final List<String> problems;
  final int lastId, scanned, unmapped;
  final bool hasMore;
}

/// 保留原始换行长度逐行关联可靠勾选位置，代码块和歧义语法不作为可操作待办。
/// 待办元数据（截止/重复/重要）从行文本解析并从显示标签中移除，不改原文位置。
List<NotesTodo> pendingNotesTodos({
  required int noteId,
  required String title,
  required int updatedAt,
  required String content,
  required List<NotesTaskMarker?> markers,
}) {
  final pending =
      markers
          .whereType<NotesTaskMarker>()
          .where((marker) => !marker.checked)
          .toList()
        ..sort((left, right) => left.offset.compareTo(right.offset));
  final results = <NotesTodo>[];
  int start = 0, line = 1, index = 0;
  // 同一行可能出现复杂语法，但只有AST已经确认的真实复选框才进入此处。
  void collect(int end) {
    // 单次顺序扫描避免为每条待办反复统计此前所有行。
    while (index < pending.length && pending[index].offset < end) {
      final marker = pending[index++];
      // 偏移不属于当前行时拒绝，禁止错误源位置成为后续跳转目标。
      if (marker.offset < start || marker.offset + 2 > end) continue;
      final text = content.substring(marker.offset + 2, end).trim();
      final _NotesTodoMeta meta = parseNotesTodoMeta(text);
      final label = String.fromCharCodes(meta.cleanLabel.runes.take(240));
      results.add(
        NotesTodo(
          noteId: noteId,
          noteTitle: title,
          updatedAt: updatedAt,
          offset: marker.offset,
          lineStart: start,
          lineEnd: end,
          lineNumber: line,
          label: label.isEmpty
              ? '（空待办）'
              : '$label${meta.cleanLabel.runes.length > 240 ? '…' : ''}',
          dueDate: meta.dueDate,
          repeatLabel: meta.repeatLabel,
          important: meta.important,
        ),
      );
    }
  }

  // 原文保留CRLF、CR与LF，不能规范化换行后再把偏移传给编辑控件。
  for (final separator in RegExp(r'\r\n|\r|\n').allMatches(content)) {
    collect(separator.start);
    start = separator.end;
    line++;
  }
  collect(content.length);
  return List.unmodifiable(results);
}

// #region 待办增强元数据（截止日期/重复/重要）
// 截止日期标记：@due(YYYY-MM-DD)；重复标记：@repeat(每天/每周/每月)；重要标记：@important。
final RegExp _dueMarker = RegExp(r'@due\((\d{4}-\d{2}-\d{2})\)');
final RegExp _repeatMarker = RegExp(
  r'@repeat\((每天|每日|每周|每月|daily|weekly|monthly)\)',
  caseSensitive: false,
);
final RegExp _importantMarker = RegExp(
  r'@important\b',
  caseSensitive: false,
);

/// 待办解析结果：干净标签与三项增强元数据。
class _NotesTodoMeta {
  /// 构造：只存解析后的值，不持有原文本或偏移。
  const _NotesTodoMeta({
    required this.cleanLabel,
    this.dueDate,
    this.repeatLabel,
    this.important = false,
  });

  /// 移除全部标记后的展示标签。
  final String cleanLabel;

  /// 有效截止日期 yyyy-MM-dd，或 null。
  final String? dueDate;

  /// 规范化重复标签（每天/每周/每月），或 null。
  final String? repeatLabel;

  /// 是否含重要标记。
  final bool important;
}

/// 从待办文字中解析截止日期、重复规则与重要标记，返回清理后的标签。
NotesTodoMetaView parseTodoMetaForDisplay(String text) {
  final _NotesTodoMeta meta = parseNotesTodoMeta(text);
  return NotesTodoMetaView(
    cleanLabel: meta.cleanLabel,
    dueDate: meta.dueDate,
    repeatLabel: meta.repeatLabel,
    important: meta.important,
  );
}

/// 对外公开的只读元数据视图，避免暴露私有类型。
class NotesTodoMetaView {
  /// 构造：四个字段均由解析函数给出。
  const NotesTodoMetaView({
    required this.cleanLabel,
    this.dueDate,
    this.repeatLabel,
    this.important = false,
  });

  /// 移除标记后的展示标签。
  final String cleanLabel;

  /// 有效截止日期 yyyy-MM-dd，或 null。
  final String? dueDate;

  /// 规范化的重复标签，或 null。
  final String? repeatLabel;

  /// 是否重要。
  final bool important;
}

/// 解析待办行文本里的增强标记；无效日期/未知重复值保持原文字不清掉。
_NotesTodoMeta parseNotesTodoMeta(String text) {
  String work = text;
  String? dueDate;
  String? repeatLabel;
  // 截止日期：匹配后校验真实日历日期，非法日期不当作元数据以免误导排序。
  final RegExpMatch? dueMatch = _dueMarker.firstMatch(work);
  if (dueMatch != null) { // 找到 @due(...) 标记才校验并消费
    final String candidate = dueMatch.group(1)!;
    if (isValidNotesDueDate(candidate)) { // 合法日期才写入并移除标记，非法值保留在标签里
      dueDate = candidate;
      work = work.replaceFirst(_dueMarker, ' ');
    }
  }
  // 重复规则：中英文别名统一成「每天/每周/每月」。
  final RegExpMatch? repeatMatch = _repeatMarker.firstMatch(work);
  if (repeatMatch != null) { // 找到 @repeat(...) 才映射重复规则
    final String raw = repeatMatch.group(1)!.toLowerCase();
    // 英文 daily/weekly/monthly 映射到与中文一致的口径。
    repeatLabel = switch (raw) {
      '每天' || '每日' || 'daily' => '每天', // 中文别名与英文 daily 统一为每天
      '每周' || 'weekly' => '每周', // weekly 与每周等价
      '每月' || 'monthly' => '每月', // monthly 与每月等价
      _ => null, // 未知规则不识别，保留原文
    };
    // 只有识别出的重复规则才从标签中移除，未知值保留原文。
    if (repeatLabel != null) work = work.replaceFirst(_repeatMarker, ' ');
  }
  // 重要标记：出现即标记并移除，不区分大小写。
  final bool important = _importantMarker.hasMatch(work);
  if (important) work = work.replaceAll(_importantMarker, ' ');
  // 压缩被标记移除后留下的多余空白，保持标签可读。
  final String clean = work.replaceAll(RegExp(r'\s+'), ' ').trim();
  return _NotesTodoMeta(
    cleanLabel: clean,
    dueDate: dueDate,
    repeatLabel: repeatLabel,
    important: important,
  );
}

/// 判断 yyyy-MM-dd 是否为真实存在的公历日期。
bool isValidNotesDueDate(String key) {
  // 先按固定格式检查，再由 DateTime 构造核对溢出（如 2 月 30 日）。
  if (!RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(key)) return false;
  final int? year = int.tryParse(key.substring(0, 4));
  final int? month = int.tryParse(key.substring(5, 7));
  final int? day = int.tryParse(key.substring(8, 10));
  if (year == null || month == null || day == null || year < 1) return false; // 无法解析或年份非法时拒绝
  final DateTime value = DateTime.utc(year, month, day);
  return value.year == year && value.month == month && value.day == day;
}

/// 把截止日期换算成相对今天的中文提示；无有效日期时返回 null。
String? notesTodoDueLabel(String? dueDate, DateTime today) {
  // 没有设置或格式非法时不显示相对天数，避免算出无意义结果。
  if (dueDate == null || !isValidNotesDueDate(dueDate)) return null;
  final DateTime due = DateTime.utc(
    int.parse(dueDate.substring(0, 4)),
    int.parse(dueDate.substring(5, 7)),
    int.parse(dueDate.substring(8, 10)),
  );
  final DateTime base = DateTime.utc(today.year, today.month, today.day);
  final int days = due.difference(base).inDays;
  // 当天到期、已过期和还剩几天分别给出不同文案，便于一眼判断紧迫度。
  if (days == 0) return '今天到期';
  if (days < 0) return '已过期 ${-days} 天'; // 负数差表示已过期，取绝对值显示天数
  return '还有 $days 天';
}

/// 计算重复待办在 [today] 当天或之后的下一次到期日；不重复或无效时返回 null。
DateTime? notesTodoNextOccurrence({
  required String? dueDate,
  required String? repeatLabel,
  required DateTime today,
}) {
  // 只有同时具备有效截止日期与已知重复规则才算重复待办。
  if (dueDate == null ||
      repeatLabel == null ||
      !isValidNotesDueDate(dueDate)) {
    return null;
  }
  final int year = int.parse(dueDate.substring(0, 4));
  final int month = int.parse(dueDate.substring(5, 7));
  final int day = int.parse(dueDate.substring(8, 10));
  final DateTime base = DateTime.utc(today.year, today.month, today.day);
  DateTime cursor = DateTime.utc(year, month, day);
  // 已到期则按规则不断后移，最多循环 10000 次防止异常输入长耗时。
  for (int step = 0; step < 10000 && cursor.isBefore(base); step++) {
    if (repeatLabel == '每天') { // 每天重复：向后推一天直到今天或以后
      cursor = cursor.add(const Duration(days: 1));
    } else if (repeatLabel == '每周') { // 每周重复：向后推七天
      cursor = cursor.add(const Duration(days: 7));
    } else if (repeatLabel == '每月') { // 每月重复：按日历月递推并处理月末
      // 按月递推并夹到目标月最后一天，避免 1 月 31 日滚到 3 月。
      final int nextMonth = cursor.month + 1;
      final DateTime firstOfNext = DateTime.utc(cursor.year, nextMonth, 1);
      final int lastDay = DateTime.utc(firstOfNext.year, firstOfNext.month + 1, 0).day;
      cursor = DateTime.utc(
        firstOfNext.year,
        firstOfNext.month,
        day.clamp(1, lastDay),
      );
    } else { // 未知重复规则无法计算，返回空让界面不显示下次日期
      return null;
    }
  }
  return cursor;
}
// #endregion
