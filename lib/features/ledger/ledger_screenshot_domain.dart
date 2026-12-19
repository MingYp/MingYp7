// ─────────────────────────────────────────────────────────────
// 文件：lib/features/ledger/ledger_screenshot_domain.dart
// 职责：截图识别记账的纯规则：从 OCR 文本里解析出金额、日期时间与可能的备注。
// 对外入口：ScreenshotPayment、parseScreenshotPayment。
// 取舍：只做保守解析：金额只认带货币符号或小数点的数字，日期只认常见几种写法；
//       字号明显大于正文的行（支付截图里的大号金额）优先于其它行；
//       解析不确定时返回 null，由界面让用户自己填，不猜金额；不引入任何正则黑名单以外的可变规则。
// ─────────────────────────────────────────────────────────────

import 'dart:math' as math;

// #region 解析结果
/// 从支付截图里解析出的付款信息。
class ScreenshotPayment {
  /// 构造：金额单位为分；日期为 yyyy-MM-dd 或 null；时间为 HH:mm 或 null。
  const ScreenshotPayment({
    required this.amountCents,
    this.date,
    this.time,
    this.note,
  });

  /// 识别到的金额（分）；为 null 表示没把握，需要用户自己填。
  final int? amountCents;

  /// 识别到的日期 yyyy-MM-dd。
  final String? date;

  /// 识别到的时间 HH:mm。
  final String? time;

  /// 从截图里提取的候选备注（商户名或商品说明）。
  final String? note;
}
// #endregion

// #region 金额解析
// 金额候选：可选货币符号 + 数字 + 可选小数部分。
final RegExp _amountPattern = RegExp(
  r'(?:¥|￥|\$)?\s*(\d{1,3}(?:,\d{3})+|\d+)(?:\.(\d{1,2}))?',
);

// 明确不该当金额的关键词：紧跟在这些词后面的数字多半是单号、卡号或时间。
const List<String> _amountSkipKeywords = <String>[
  '订单号',
  '订单',
  '交易单号',
  '交易号',
  '流水号',
  '商户单号',
  '卡号',
  '尾号',
  '余额',
  '积分',
  '余额宝',
  '额度',
  '券',
  '红包',
  '支付方式',
  '支付时间',
  '完成时间',
  '创建时间',
  '付款时间',
  '时间',
  '日期',
];

// 关键词最长四个字，再加上中间可能有的空白与冒号：往前看这么多字符足够。
const int _keywordLookBehind = 8;

/// 从一行文本里解析金额（分）；没有可信金额时返回 null。
///
/// 逐个数字看：紧跟在订单号、卡号、时间等关键词后面的是编号，跳过；
/// 其余数字只认「带货币符号或小数部分」的，取第一个可信的，避免把单号、日期里的整数当成金额。
int? parseAmountCents(String line) {
  final String trimmed = line.trim();
  // 空行没有金额。
  if (trimmed.isEmpty) return null;
  for (final RegExpMatch match in _amountPattern.allMatches(trimmed)) {
    // 取数字前面的几个字（去掉空白与冒号），看是不是关键词。
    final String before = trimmed
        .substring(math.max(0, match.start - _keywordLookBehind), match.start)
        .replaceAll(RegExp(r'[\s:：]*$'), '');
    // 紧跟关键词的数字是单号、卡号或时间，不是金额。
    if (_amountSkipKeywords.any((String keyword) => before.endsWith(keyword))) {
      continue;
    }
    // 货币符号若存在会落在匹配到的文本开头。
    final String matched = match.group(0)!;
    final bool hasCurrency = matched.startsWith('¥') ||
        matched.startsWith('￥') ||
        matched.startsWith('\$');
    // 数字后面紧跟「元」也算带货币单位。
    final bool followedByYuan = match.end < trimmed.length && trimmed[match.end] == '元';
    final bool hasDecimal = match.group(2) != null;
    // 既没有货币符号也没有小数：多半是编号或整数数字，不当作金额。
    if (!hasCurrency && !followedByYuan && !hasDecimal) continue;
    final String integerPart = match.group(1)!.replaceAll(',', '');
    final String decimalPart = match.group(2) ?? '';
    // 补足到两位小数；只有一位时按分处理。
    final int cents = decimalPart.isEmpty
        ? 0
        : int.parse(decimalPart.padRight(2, '0'));
    final int? value = int.tryParse(integerPart);
    // 解析不出数字或金额为 0 时不算金额，继续看下一个数字。
    if (value == null || value == 0) continue;
    return value * 100 + cents;
  }
  // 整行没有可信金额。
  return null;
}
// #endregion

// #region 日期时间解析
// 日期候选：2026-03-05 / 2026/03/05 / 2026年3月5日。
final RegExp _datePattern = RegExp(
  r'(\d{4})\s*[-/年.]\s*(\d{1,2})\s*[-/月.]\s*(\d{1,2})\s*日?',
);

// 时间候选：14:30 / 14：30（中文冒号）/ 14点30分。
final RegExp _timePattern = RegExp(
  r'(\d{1,2})\s*[:：点时]\s*(\d{1,2})',
);

/// 从一行文本里解析日期 yyyy-MM-dd；没有合法日期时返回 null。
String? parseScreenshotDate(String line) {
  final RegExpMatch? match = _datePattern.firstMatch(line);
  // 没有日期候选时返回 null。
  if (match == null) return null;
  final int year = int.parse(match.group(1)!);
  final int month = int.parse(match.group(2)!);
  final int day = int.parse(match.group(3)!);
  // 月份与日期范围不合法时拒绝，避免拼出 2026-13-45 这种假日期。
  if (month < 1 || month > 12 || day < 1 || day > 31) return null;
  return '${year.toString().padLeft(4, '0')}-'
      '${month.toString().padLeft(2, '0')}-'
      '${day.toString().padLeft(2, '0')}';
}

/// 从一行文本里解析时间 HH:mm；没有合法时间时返回 null。
String? parseScreenshotTime(String line) {
  final RegExpMatch? match = _timePattern.firstMatch(line);
  // 没有时间候选时返回 null。
  if (match == null) return null;
  final int hour = int.parse(match.group(1)!);
  final int minute = int.parse(match.group(2)!);
  // 小时与分钟超出范围时拒绝，避免把秒数或金额当成时间。
  if (hour > 23 || minute > 59) return null;
  return '${hour.toString().padLeft(2, '0')}:'
      '${minute.toString().padLeft(2, '0')}';
}
// #endregion

// #region 整体解析
// 备注里至少要有的文字：两个以上连续的汉字或字母，用来排除时间、单号这类行。
final RegExp _noteWordPattern = RegExp(r'[\u4e00-\u9fffA-Za-z]{2,}');

// 单个汉字与单个数字：用来判断一行是否含汉字、标签后面是否还接着汉字。
final RegExp _cjkCharPattern = RegExp(r'[\u4e00-\u9fff]');
final RegExp _digitPattern = RegExp(r'\d');

// 中英混排识别常在相邻汉字之间插入空格（如「万 家 隆」），也会在汉字标点前多出空格（如「店 )」）。
final RegExp _cjkSpacePattern = RegExp(r'([\u4e00-\u9fff])\s+(?=[\u4e00-\u9fff])');
final RegExp _spaceBeforePunctPattern = RegExp(r'\s+(?=[,，.。)）:：(（])');

// 状态栏的模样：以时钟时间开头；或不含汉字、只由少量英文单词和短数字组成（运营商、电量、信号）。
final RegExp _clockStartPattern = RegExp(r'^\d{1,2}:\d{2}');
final RegExp _shortTokensPattern = RegExp(r'^(?:[A-Za-z]{1,12}|\d{1,3}%?|[\s.…|·+\-xX])+$');

// 备注优先取自这些行首标签后面的内容：支付账单里「标签 内容」的写法最固定，比页面标题更像备注。
// 按从长到短排列，避免「商品说明」被「商品」截断。
const List<String> _noteLabels = <String>[
  '商品说明',
  '商品名称',
  '商户全称',
  '商户名称',
  '商品',
  '商家',
  '商户',
  '收款方',
  '付款方',
  '店铺',
  '门店',
  '备注',
];

// 账单里其它带标签的行：内容是单号、支付方式、时间，不该当备注。
const List<String> _otherRowLabels = <String>[
  '商户单号',
  '商户订单号',
  '订单号',
  '交易单号',
  '交易号',
  '流水号',
  '支付方式',
  '付款方式',
  '支付时间',
  '付款时间',
  '创建时间',
  '完成时间',
  '收单机构',
  '当前状态',
];

// 备注里不要的长串数字（订单号、商品编码），以及去掉它们后首尾留下的分隔符。
final RegExp _longDigitsPattern = RegExp(r'\d{6,}');
final RegExp _edgeSeparatorPattern = RegExp(
  r'^[\s\-—–:：|,，.。]+|[\s\-—–:：|,，.。]+$',
);

/// 判断一行是否像手机状态栏（截图时刻、运营商、电量）；这类行不参与任何解析。
bool _looksLikeStatusBar(String line) {
  // 以时钟时间开头的行就是状态栏。
  if (_clockStartPattern.hasMatch(line)) return true;
  // 不含汉字、带数字、只由少量英文单词和短数字拼成的碎片行（如「BATTLE 66」），同样按状态栏处理。
  return !_cjkCharPattern.hasMatch(line) &&
      _digitPattern.hasMatch(line) &&
      _shortTokensPattern.hasMatch(line);
}

/// 把一行整理成备注候选：去掉汉字之间多出来的空格；不像文字或是状态栏的行返回空串。
String _tidyNote(String line) {
  // 状态栏不适合当备注。
  if (_looksLikeStatusBar(line)) return '';
  // 先去掉汉字之间的空格，否则逐字分开的汉字（如「万 家 隆」）看不出是文字。
  final String collapsed = line
      .replaceAllMapped(
        _cjkSpacePattern,
        (Match match) => match.group(1)!,
      )
      .replaceAll(_spaceBeforePunctPattern, '')
      .trim();
  // 没有连续两个以上的汉字或字母，多半是时间或单号，不适合当备注。
  if (!_noteWordPattern.hasMatch(collapsed)) return '';
  return collapsed;
}

/// 判断整理过的一行是不是账单里「标签开头」的行（备注标签或其它行标签）。
bool _isRowStart(String line) {
  // 备注标签开头的行，其内容可能当备注，由调用方单独处理。
  for (final String label in _noteLabels) {
    if (line.startsWith(label)) return true;
  }
  // 其它行标签开头的行只用于排除。
  for (final String label in _otherRowLabels) {
    if (line.startsWith(label)) return true;
  }
  return false;
}

/// 取出「标签 内容」写法里标签后面的内容，并去掉订单号等多余部分；不是这种写法时返回空串。
///
/// [line] 与 [nextLine] 都是整理过（去掉汉字间空格）的行；标签后面只剩订单号时，内容多半换行到了下一行。
String _noteAfterLabel(String line, String nextLine) {
  // 以别的行标签开头（如「商户单号」）的行，内容不是备注，也不能被更短的标签误匹配。
  for (final String label in _otherRowLabels) {
    if (line.startsWith(label)) return '';
  }
  for (final String label in _noteLabels) {
    // 标签必须在行首。
    if (!line.startsWith(label)) continue;
    final String rest = line.substring(label.length);
    String content = rest
        .replaceAll(_longDigitsPattern, '')
        .replaceAll(_edgeSeparatorPattern, '')
        .trim();
    // 标签后面只剩订单号时，内容多半换行到了下一行（如「商品 订单号-」下面一行才是商品名）；
    // 下一行自己也是标签行时不算续行。
    if (!_noteWordPattern.hasMatch(content) &&
        _longDigitsPattern.hasMatch(rest) &&
        nextLine.isNotEmpty &&
        !_isRowStart(nextLine)) {
      content = nextLine;
    }
    // 标签后面没有像文字的内容就不采用。
    return _noteWordPattern.hasMatch(content) ? content : '';
  }
  return '';
}

// 「整行就是金额」的形状：一个数字，可带千分位逗号与一至两位小数。
final RegExp _pureAmountPattern = RegExp(r'^\d+(,\d{3})*(\.\d{1,2})?$');

/// 判断大字号行是否「整行就是一个金额」：去掉货币符号、正负号等非数字字符后只剩一个数。
///
/// 缩小后的补识别会夹带图标和乱码，只有整行干净的数字才可信。
bool _isPureAmountLine(String line) {
  // 只留数字、千分位逗号与小数点，再看剩下的还是不是一个金额。
  final String digits = line.replaceAll(RegExp(r'[^\d.,]'), '');
  return _pureAmountPattern.hasMatch(digits);
}

/// 从候选金额里取最像支付金额的一个：绝对值最小且不为零；候选为空时返回 null。
int? _pickAmount(List<int> candidates) {
  // 没有候选就是不猜。
  if (candidates.isEmpty) return null;
  // 取绝对值最小的一个：支付金额一般小于总额、余额与积分。
  final int smallest = candidates
      .map((int value) => value.abs())
      .reduce((int a, int b) => math.min(a, b));
  // 绝对值并列时取先出现的那个。
  return candidates.firstWhere(
    (int value) => value.abs() == smallest,
    orElse: () => candidates.first,
  );
}

/// 从 OCR 逐行文本里解析付款信息。
///
/// [bigLines] 是字号明显大于正文的行：支付截图里的大号金额，只要其中有可信金额就优先采用。
/// 否则金额取全部行里「最像金额」的一行：带货币符号或小数的金额；若多个金额，取绝对值最小且不为零的
/// （支付金额通常小于订单总额与余额）；日期与时间分别取第一个能解析出来的值；
/// 备注优先取「商品/商户/商家」这类标签后面的内容，没有时取第一行像文字的内容。
ScreenshotPayment parseScreenshotPayment(
  List<String> lines, {
  List<String> bigLines = const <String>[],
}) {
  final List<int> candidates = <int>[];
  final List<int> bigCandidates = <int>[];
  String? date;
  String? time;
  String? note;
  String? fallbackNote;
  for (final String raw in bigLines) {
    // 大字号行只在「整行就是金额」时才算数，其余（如大标题、图标误读）不参与。
    if (!_isPureAmountLine(raw.trim())) continue;
    final int? cents = parseAmountCents(raw.trim());
    if (cents != null) bigCandidates.add(cents);
  }
  for (int i = 0; i < lines.length; i++) {
    final String line = lines[i].trim();
    // 空行跳过。
    if (line.isEmpty) continue;
    // 状态栏行（截图时刻、运营商、电量）既不是金额也不是付款时间，整体跳过。
    if (_looksLikeStatusBar(line)) continue;
    final int? cents = parseAmountCents(line);
    if (cents != null) candidates.add(cents);
    // 日期与时间各取第一个能解析出来的值。
    if (date == null) date = parseScreenshotDate(line);
    if (time == null) time = parseScreenshotTime(line);
    // 像文字、长度适中且不是标签行的行留作兜底备注（多为商户名、页面标题或联系人）。
    final String cleaned = _tidyNote(line);
    if (fallbackNote == null &&
        !_isRowStart(cleaned) &&
        cleaned.length >= 2 &&
        cleaned.length <= 30) {
      fallbackNote = cleaned;
    }
    // 「标签 内容」写法里标签后面的内容更像备注，出现即优先采用。
    if (note == null && cleaned.isNotEmpty) {
      final String labelled = _noteAfterLabel(
        cleaned,
        i + 1 < lines.length ? _tidyNote(lines[i + 1].trim()) : '',
      );
      if (labelled.isNotEmpty) note = labelled;
    }
  }
  // 字号明显大于正文的数字行就是金额本身，优先采用；没有时才回到全部行里找。
  final int? amount = _pickAmount(bigCandidates) ?? _pickAmount(candidates);
  return ScreenshotPayment(
    amountCents: amount,
    date: date,
    time: time,
    note: note ?? fallbackNote,
  );
}
// #endregion
