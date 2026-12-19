// ─────────────────────────────────────────────────────────────
// 文件：lib/features/calc/calc_piecework_domain.dart
// 职责：计件工资记录的纯模型与日/月合计，不依赖界面、数据库或系统时钟。
// 对外入口：PieceworkEntry、pieceworkDateKey、pieceworkDayTotalFen、pieceworkMonthTotalFen。
// 取舍：数量按千分之一单位整数保存，单价按分保存，合计时才换算成整数分，
//       避免 0.1 件 × 单价这类浮点误差；日期用 yyyy-MM-dd 文本便于按前缀汇总。
// ─────────────────────────────────────────────────────────────

// #region 记录模型
/// 一条计件记录：某天做了哪种产品或工序、多少数量、单价多少。
class PieceworkEntry {
  /// 构造：数量与单价都已是整数单位，[id] 为空表示尚未保存。
  const PieceworkEntry({
    this.id,
    required this.date,
    required this.item,
    required this.quantityMilli,
    required this.unitPriceFen,
  });

  /// 数据库主键；为空表示尚未落库。
  final int? id;

  /// 所属日期，格式固定为 yyyy-MM-dd。
  final String date;

  /// 产品或工序名称。
  final String item;

  /// 数量 × 1000 的整数，支持最多三位小数。
  final int quantityMilli;

  /// 单价（分），整数避免分以下浮点误差。
  final int unitPriceFen;

  /// 本条记录的计件工资（分）：数量 × 单价，四舍五入到分。
  int get totalFen => (quantityMilli * unitPriceFen / 1000).round();

  /// 复制并替换主键：新增成功后用于把临时记录变成已保存身份。
  PieceworkEntry withId(int? value) => PieceworkEntry(
    id: value,
    date: date,
    item: item,
    quantityMilli: quantityMilli,
    unitPriceFen: unitPriceFen,
  );
}
// #endregion

// #region 日期与合计
/// 把日期格式化为 yyyy-MM-dd 文本，作为记录与按月汇总的统一键。
String pieceworkDateKey(DateTime date) {
  final String month = date.month.toString().padLeft(2, '0');
  final String day = date.day.toString().padLeft(2, '0');
  return '${date.year.toString().padLeft(4, '0')}-$month-$day';
}

/// 统计指定日期（yyyy-MM-dd）的计件工资合计（分）。
int pieceworkDayTotalFen(Iterable<PieceworkEntry> entries, String date) {
  int total = 0;
  // 逐条累加同一天的记录；其他日期跳过，不做跨日补贴。
  for (final PieceworkEntry entry in entries) {
    // 只累计日期完全相同的记录，其他日期不属于当天合计。
    if (entry.date == date) total += entry.totalFen;
  }
  return total;
}

/// 统计指定年份月份的计件工资合计（分），月份为 1～12。
int pieceworkMonthTotalFen(
  Iterable<PieceworkEntry> entries, {
  required int year,
  required int month,
}) {
  final String prefix =
      '${year.toString().padLeft(4, '0')}-${month.toString().padLeft(2, '0')}-';
  int total = 0;
  // 日期文本固定补零，因此同一月份的前缀可以精确匹配，不会把 1 月和 10 月混淆。
  for (final PieceworkEntry entry in entries) {
    // 前缀命中即属于该月，逐条累加其计件工资分。
    if (entry.date.startsWith(prefix)) total += entry.totalFen;
  }
  return total;
}
// #endregion
