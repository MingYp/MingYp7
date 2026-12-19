// ─────────────────────────────────────────────────────────────
// 文件：lib/features/ledger/ledger_csv_export_domain.dart
// 职责：从完整记账快照生成一个自然月的明细 CSV。
// 对外入口：encodeLedgerMonthCsv，返回字节及实际明细条数。
// 取舍：不查询数据库、不读时钟、不接收流水筛选；只导出收支与转账，
//       没有汇总行，不把期初余额、预算或模板当成流水。
// ─────────────────────────────────────────────────────────────

import 'dart:convert';
import 'dart:typed_data';

import 'ledger_domain.dart';

// #region 整月明细与顺序
/// 按记账日期导出所选整月，转账单列类型与两端账户；没有明细时仍保留表头。
({Uint8List bytes, int rowCount}) encodeLedgerMonthCsv(
  LedgerSnapshot snapshot, {
  required String month,
}) => _encodeLedgerCsv(snapshot, month: month);

/// 筛选CSV只导出冻结条件真正匹配的明细，退款保持独立类型与原单关联，不修改原库。
({Uint8List bytes, int rowCount}) encodeLedgerFilteredCsv(
  LedgerSnapshot snapshot,
  LedgerFilter filter,
) => _encodeLedgerCsv(snapshot, filter: filter);

/// 两种导出共用字段、安全转义和稳定排序，避免退款口径在不同入口分叉。
({Uint8List bytes, int rowCount}) _encodeLedgerCsv(
  LedgerSnapshot snapshot, {
  String? month,
  LedgerFilter? filter,
}) {
  // 只接受规范年月键，用日期前缀取整月，不构造月末、下一月或时区边界。
  if (month != null &&
      (month.length != 7 ||
          month.startsWith('0000') ||
          !RegExp(r'^[0-9]{4}-(0[1-9]|1[0-2])$').hasMatch(month))) {
    throw ArgumentError.value(month, 'month', '月份须为有效的 yyyy-MM');
  }
  final String? prefix = month == null ? null : '$month-';
  final entries = filter == null
      ? snapshot.entries
      : filterLedgerEntries(snapshot.entries, filter);
  final transfers = filter == null
      ? snapshot.transfers
      : filterLedgerTransfers(snapshot.transfers, filter);
  final List<_CsvRow> rows = <_CsvRow>[
    // 逐条取完整月明细构造CSV行，退款保留独立类型及原支出关联提示。
    for (final EntryRecord entry in entries)
      // 只导出所选月合法收支与退款投影，其他月份不受当前列表筛选牵连。
      if ((entry.type == 0 || entry.type == 1) &&
          (prefix == null || entry.date.startsWith(prefix)))
        (
          date: entry.date,
          createdAt: entry.createdAt,
          id: entry.id,
          kind: entry.type,
          fields: <String>[
            entry.date,
            entry.isRefund
                ? '退款'
                : entry.isIncome
                ? '收入'
                : '支出',
            centsToDisplay(entry.amountCents.abs()),
            // 沿用快照的联表名称及旧分类回退，不用启用中的档案列表重算历史标签。
            _safeTextCell(entry.category),
            _safeTextCell(
              entry.accountName ??
                  (entry.accountId == null ? '未分配账户' : '账户不存在'),
            ),
            '',
            '',
            _safeTextCell(
              '${entry.isRefund ? '关联原支出#${entry.refundOfId}；' : ''}${entry.note}',
            ),
          ],
        ),
    // 每笔转账只输出一行，不拆成收入、支出，也不借用普通账户或分类栏。
    for (final TransferRecord transfer in transfers)
      // 转账按真实日期进入该月，单独列两端账户而不当作收入或支出。
      if (prefix == null || transfer.date.startsWith(prefix))
        (
          date: transfer.date,
          createdAt: transfer.createdAt,
          id: transfer.id,
          kind: 2,
          fields: <String>[
            transfer.date,
            '转账',
            centsToDisplay(transfer.amountCents),
            '',
            '',
            _safeTextCell(transfer.fromAccountName),
            _safeTextCell(transfer.toAccountName),
            _safeTextCell(transfer.note),
          ],
        ),
  ]..sort(_compareRows);

  // BOM 让 Excel 识别 UTF-8 中文；元文本复用精确整数分格式，不经浮点转换。
  final StringBuffer csv = StringBuffer('\uFEFF');
  _writeRow(csv, const <String>[
    '日期',
    '类型',
    '金额（元）',
    '分类',
    '账户',
    '转出账户',
    '转入账户',
    '备注',
  ]);
  // 按确定的顺序写每行并统一转义，带换行或逗号的备注不会破坏列结构。
  for (final _CsvRow row in rows) {
    _writeRow(csv, row.fields);
  }
  return (bytes: utf8.encode(csv.toString()), rowCount: rows.length);
}

// 顺序与流水一致：按记账日期、创建时刻、ID 倒序；不同表的同号记录再按类型区分。
typedef _CsvRow = ({
  String date,
  int createdAt,
  int id,
  int kind,
  List<String> fields,
});

// 仅排序本次导出的行副本，不会改变快照或原流水顺序。
int _compareRows(_CsvRow a, _CsvRow b) {
  final int dateOrder = b.date.compareTo(a.date);
  if (dateOrder != 0) return dateOrder;
  final int timeOrder = b.createdAt.compareTo(a.createdAt);
  if (timeOrder != 0) return timeOrder;
  final int idOrder = b.id.compareTo(a.id);
  return idOrder != 0 ? idOrder : a.kind.compareTo(b.kind);
}
// #endregion

// #region 单元格安全与 CSV 转义
// 部分表格软件会跳过前置空白、控制符或不可见字符；也识别全角公式起始符。
final RegExp _formulaStart = RegExp(
  r'^[\s\u0000-\u001f\u007f-\u009f\u00ad\u061c\u180e\u200b-\u200f'
  r'\u202a-\u202e\u2060-\u206f\uFEFF]*[=+\-@＝＋－＠\t\r\n]',
);

// CSV 引号不能阻止公式计算；只给可疑的用户文本加单引号，不改日期或数字栏。
String _safeTextCell(String value) =>
    _formulaStart.hasMatch(value) ? "'$value" : value;

// 每个字段统一加引号，双引号加倍；逗号及内嵌换行留在原单元格，记录间使用 CRLF。
void _writeRow(StringBuffer csv, List<String> fields) {
  csv.write(
    fields.map((String field) => '"${field.replaceAll('"', '""')}"').join(','),
  );
  csv.write('\r\n');
}
// #endregion
