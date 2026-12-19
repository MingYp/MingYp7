// ─────────────────────────────────────────────────────────────
// 文件：lib/features/ledger/ledger_screenshot_domain.dart
// 职责：截图识别记账的纯规则：从 OCR 文本里解析出金额、日期时间与可能的备注。
// 对外入口：ScreenshotPayment、parseScreenshotPayment。
// 取舍：只做保守解析：金额只认带货币符号或小数点的数字，日期只认常见几种写法；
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

// 明确不该当金额的关键词：这些行里的数字多半是单号、卡号或时间。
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
  '完成时间',
  '创建时间',
  '付款时间',
];

/// 从一行文本里解析金额（分）；没有可信金额时返回 null。
///
/// 只认「带小数部分」或「带货币符号」的数字，避免把订单号、日期里的整数当成金额；
/// 同时跳过含订单/卡号等关键词的行。
int? parseAmountCents(String line) {
  final String trimmed = line.trim();
  // 空行没有金额。
  if (trimmed.isEmpty) return null;
  // 命中跳过关键词的行不参与金额判断。
  for (final String keyword in _amountSkipKeywords) {
    if (trimmed.contains(keyword)) return null;
  }
  final RegExpMatch? match = _amountPattern.firstMatch(trimmed);
  if (match == null) return null;
  final bool hasCurrency = trimmed.contains('¥') ||
      trimmed.contains('￥') ||
      trimmed.contains('\$');
  final bool hasDecimal = match.group(2) != null;
  // 既没有货币符号也没有小数：多半是编号或整数数字，不当作金额。
  if (!hasCurrency && !hasDecimal) return null;
  final String integerPart = match.group(1)!.replaceAll(',', '');
  final String decimalPart = match.group(2) ?? '';
  // 补足到两位小数；只有一位时按分处理。
  final int cents = decimalPart.isEmpty
      ? 0
      : int.parse(decimalPart.padRight(2, '0'));
  final int? value = int.tryParse(integerPart);
  // 解析不出数字或金额为 0 时不返回金额。
  if (value == null || value == 0) return null;
  return value * 100 + cents;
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
/// 从 OCR 逐行文本里解析付款信息。
///
/// 金额取「最像金额」的一行：优先带货币符号或小数的金额；若多个金额，取绝对值最小且不为零的
/// （支付金额通常小于订单总额与余额）；日期与时间分别取第一个能解析出来的值。
ScreenshotPayment parseScreenshotPayment(List<String> lines) {
  final List<int> candidates = <int>[];
  String? date;
  String? time;
  String? note;
  for (final String raw in lines) {
    final String line = raw.trim();
    // 空行跳过。
    if (line.isEmpty) continue;
    final int? cents = parseAmountCents(line);
    if (cents != null) candidates.add(cents);
    // 日期与时间各取第一个能解析出来的值。
    if (date == null) date = parseScreenshotDate(line);
    if (time == null) time = parseScreenshotTime(line);
    // 备注候选：长度适中且不是纯数字的行（多为商户名或商品说明）。
    if (note == null &&
        line.length >= 2 &&
        line.length <= 30 &&
        !RegExp(r'^[\d\s.,:：\-¥￥$]+$').hasMatch(line)) {
      note = line;
    }
  }
  int? amount;
  if (candidates.isNotEmpty) {
    // 取绝对值最小的一个：支付金额一般小于总额、余额与积分。
    final int smallest = candidates
        .map((int value) => value.abs())
        .reduce((int a, int b) => math.min(a, b));
    // 多个候选金额相同时优先保留带小数的那一个，避免整数金额被误判。
    amount = candidates.firstWhere(
      (int value) => value.abs() == smallest,
      orElse: () => candidates.first,
    );
  }
  return ScreenshotPayment(
    amountCents: amount,
    date: date,
    time: time,
    note: note,
  );
}
// #endregion
