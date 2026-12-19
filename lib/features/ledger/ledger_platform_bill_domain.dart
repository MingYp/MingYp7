// ─────────────────────────────────────────────────────────────
// 文件：lib/features/ledger/ledger_platform_bill_domain.dart
// 职责：解析微信/支付宝导出的账单CSV为记账导入候选，纯函数不读文件/数据库/时钟。
// 对外入口：detectPlatformBill、decodePlatformBillCsv。
// 取舍：只识别两类账单的典型表头与列（微信「交易时间/交易类型/收/支/金额(元)/…」，
//       支付宝「交易时间/交易分类/收/收支/金额(元)/…」）；不猜分类/账户，只预填日期、金额、
//       收支方向与备注，用户须在预览里确认；无法识别的CSV返回空列表并给出原因。
// ─────────────────────────────────────────────────────────────

import 'dart:convert';

import 'ledger_csv_import_domain.dart';
import 'ledger_domain.dart';

// #region 类型识别
/// 平台账单类型：未知、微信、支付宝。
enum PlatformBillKind {
  /// 无法识别表头，不提供导入。
  unknown,

  /// 微信支付账单 CSV。
  wechat,

  /// 支付宝账单 CSV（GBK 版本需先在源软件另存为 UTF-8）。
  alipay,
}

/// 根据表头前几行检测账单来源；只看文本特征，不读文件元数据。
PlatformBillKind detectPlatformBill(String source) {
  final List<String> lines = const LineSplitter()
      .convert(source.startsWith('\uFEFF') ? source.substring(1) : source)
      .take(12)
      .toList();
  // 微信账单：含「交易时间」「收/支」「金额(元)」且有「当前所在」。
  if (lines.any(
    (String line) =>
        line.contains('交易时间') && line.contains('收/支') && line.contains('金额'),
  )) {
    return PlatformBillKind.wechat;
  }
  // 支付宝账单：含「交易时间」「收/支」「交易分类」，表头常有「支付宝交易号」。
  if (lines.any(
    (String line) =>
        line.contains('交易时间') && line.contains('交易分类') && line.contains('金额'),
  )) {
    return PlatformBillKind.alipay;
  }
  return PlatformBillKind.unknown;
}
// #endregion

// #region 解析
/// 解析平台账单 CSV 为导入候选；[kind] 由 [detectPlatformBill] 检测，unknown 返回空。
List<LedgerCsvRow> decodePlatformBillCsv(
  String source,
  PlatformBillKind kind,
  LedgerSnapshot catalog, {
  int maxRows = 5000,
}) {
  // 未知来源不猜测，直接返回空列表让界面提示。
  if (kind == PlatformBillKind.unknown) return const <LedgerCsvRow>[];
  final List<List<String>> rows = _parseCsv(
    source.startsWith('\uFEFF') ? source.substring(1) : source,
  );
  // 至少需要表头一行；表头行由 _headerIndex 定位。
  if (rows.isEmpty) return const <LedgerCsvRow>[];
  final int header = _headerIndex(rows, kind);
  // 找不到有效表头时不猜列含义。
  if (header < 0) return const <LedgerCsvRow>[];
  final Map<String, int> columns = <String, int>{};
  // 按表头文字建立列索引，只保留需要的几列。
  for (int c = 0; c < rows[header].length; c++) {
    columns[rows[header][c].trim()] = c;
  }
  final int? timeCol = columns['交易时间'] ?? columns['交易日期'];
  final int? ioCol = columns['收/支'] ?? columns['收支'];
  final int? amountCol = columns['金额(元)'] ?? columns['金额'];
  final int? typeCol = columns['交易类型'] ?? columns['交易分类'];
  final int? noteCol = columns['商品说明'] ?? columns['商品'] ?? columns['备注'] ?? columns['说明'];
  // 必需列缺失时返回空，界面提示表头不符。
  if (timeCol == null || ioCol == null || amountCol == null) {
    return const <LedgerCsvRow>[];
  }
  final List<LedgerCsvRow> result = <LedgerCsvRow>[];
  // 逐行转换，最多 maxRows 条，避免超大账单耗尽内存。
  for (int i = header + 1; i < rows.length && result.length < maxRows; i++) {
    final List<String> row = rows[i];
    // 列数不足的行跳过，不猜测缺失列。
    if (row.length <= timeCol || row.length <= ioCol || row.length <= amountCol) {
      continue;
    }
    // 日期解析失败返回 null，由下方跳过该行。
    final String? parsedDate = _parseDate(row[timeCol].trim());
    final int? cents = _parseCents(row[amountCol].trim());
    final String direction = row[ioCol].trim();
    // 只处理明确的「收入/支出」；「不计收支」等行跳过。
    final int? type = switch (direction) {
      '收入' => 1, // 收入方向转为收入类型
      '支出' => 0, // 支出方向转为支出类型
      _ => null, // 其他方向不识别
    };
    // 日期/金额非法或方向不明确的行跳过（不创建带错误的候选，平台账单常有大量页脚行）。
    if (parsedDate == null || cents == null || type == null || cents <= 0) continue;
    final String date = parsedDate;
    final String note = <String>[
      if (typeCol != null && row.length > typeCol) row[typeCol].trim(), // 交易类型列存在才加入备注
      if (noteCol != null && row.length > noteCol) row[noteCol].trim(), // 商品/备注列存在才加入备注
    ].where((String s) => s.isNotEmpty).join(' · ');
    result.add(
      LedgerCsvRow(
        line: i + 1,
        fields: row,
        date: date,
        type: type,
        cents: cents,
        note: note.isEmpty ? '平台账单导入' : note,
      ),
    );
  }
  return result;
}

/// 定位表头行：从前往后找同时含「交易时间」与「金额」的行。
int _headerIndex(List<List<String>> rows, PlatformBillKind kind) {
  // 两种账单表头都含「交易时间」，按此定位即可。
  for (int i = 0; i < rows.length && i < 20; i++) {
    if (rows[i].any((String cell) => cell.trim() == '交易时间')) return i; // 找到交易时间表头即返回行号
  }
  // 找不到表头时返回 -1，由调用方按未知处理。
  return -1;
}

/// 解析平台账单日期为 yyyy-MM-dd；支持 `2026-03-05 12:34:56`、`2026/03/05` 等格式。
String? _parseDate(String raw) {
  if (raw.isEmpty) return null; // 空日期字符串拒绝解析
  final String normalized = raw.replaceAll('/', '-').replaceAll('年', '-').replaceAll('月', '-').replaceAll('日', '');
  final Match? match = RegExp(r'^(\d{4})-(\d{1,2})-(\d{1,2})').firstMatch(normalized);
  // 无法提取年月日时返回 null，不猜测日期。
  if (match == null) return null;
  final int year = int.parse(match.group(1)!);
  final int month = int.parse(match.group(2)!);
  final int day = int.parse(match.group(3)!);
  final DateTime date = DateTime(year, month, day);
  // 归一化核对，拒绝 2 月 30 日这类溢出日期。
  if (date.year != year || date.month != month || date.day != day) return null;
  return ledgerDateKey(date);
}

/// 解析金额文本为整数分；去掉货币符号与千分位，最多两位小数。
int? _parseCents(String raw) {
  // 平台账单金额前的 ¥ 与千分位逗号不影响数值。
  final String clean = raw.replaceAll('¥', '').replaceAll(',', '').trim();
  // 用金额解析规则复用应用的精确两位小数口径。
  final int? cents = parseAmountToCents(clean);
  // 空串或非法格式返回 null，由调用方跳过该行。
  return (cents == null || cents <= 0) ? null : cents;
}

/// 极简 CSV 行解析：支持双引号包裹字段与 `""` 转义，不处理复杂嵌入换行。
List<List<String>> _parseCsv(String source) {
  final List<List<String>> rows = <List<String>>[];
  final StringBuffer field = StringBuffer();
  final List<String> row = <String>[];
  bool inQuotes = false;
  for (int i = 0; i < source.length; i++) { // 逐字符扫描CSV文本
    final String char = source[i];
    if (char == '"') {
      // 双引号内的两个引号是转义，表示一个字面引号。
      if (inQuotes && i + 1 < source.length && source[i + 1] == '"') {
        field.write('"');
        i++;
      } else { // 其他字符写入当前字段
        inQuotes = !inQuotes;
      }
    } else if (char == ',' && !inQuotes) { // 非引号内逗号结束字段
      row.add(field.toString());
      field.clear();
    } else if ((char == '\n' || char == '\r') && !inQuotes) { // 非引号内换行结束一行
      // 统一处理 CRLF：\\r 后紧跟 \\n 时跳过重复换行。
      if (char == '\r' && i + 1 < source.length && source[i + 1] == '\n') i++;
      row.add(field.toString());
      field.clear();
      rows.add(List<String>.from(row));
      row.clear();
    } else { // 普通字符直接写入字段
      field.write(char);
    }
  }
  // 末行没有换行时也要保留。
  if (field.isNotEmpty || row.isNotEmpty) {
    row.add(field.toString());
    rows.add(List<String>.from(row));
  }
  return rows;
}
// #endregion
