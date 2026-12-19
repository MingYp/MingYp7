// ─────────────────────────────────────────────────────────────
// 文件：lib/features/ledger/ledger_tools_domain.dart
// 职责：记账独立小工具的纯模型与计算：存钱计划进度、分期还款计划、AA 分摊结算。
// 对外入口：SavingsPlan、InstallmentPlan、AaExpense、AaTransfer、AaSettlementResult、settleAaExpenses。
// 取舍：所有金额均为整数分，不使用浮点累加；AA 分摊余下的分按参与者顺序逐人加 1 分，
//       结算使用常见的「最大债权人对最大债务人」贪心法，尽量少转账但不保证数学最优。
// ─────────────────────────────────────────────────────────────

// #region 存钱计划
/// 一个存钱计划：名称、目标金额与已存金额（分）。
class SavingsPlan {
  /// 构造：目标金额必须为正，已存金额非负；id 为空表示尚未落库。
  const SavingsPlan({
    this.id,
    required this.name,
    required this.targetCents,
    required this.savedCents,
    this.createdAt = 0,
    this.updatedAt = 0,
  });

  /// 数据库主键；为空表示尚未保存。
  final int? id;

  /// 计划名称，例如「旅行基金」。
  final String name;

  /// 目标金额（分）。
  final int targetCents;

  /// 已存金额（分），可以为 0，不能为负。
  final int savedCents;

  /// 创建时间毫秒时间戳。
  final int createdAt;

  /// 最近更新时间毫秒时间戳。
  final int updatedAt;

  /// 距离目标还差多少（分）；已达成时为 0。
  int get remainingCents => targetCents - savedCents < 0 ? 0 : targetCents - savedCents;

  /// 完成进度 0..1（已存金额达到目标后固定为 1）。
  double get progress => targetCents <= 0 ? 0 : (savedCents / targetCents).clamp(0.0, 1.0);

  /// 是否已达成目标。
  bool get isCompleted => savedCents >= targetCents;

  /// 复制并只替换显式给出的字段，保持未改字段不变。
  SavingsPlan copyWith({
    int? id,
    String? name,
    int? targetCents,
    int? savedCents,
    int? updatedAt,
  }) => SavingsPlan(
    id: id ?? this.id,
    name: name ?? this.name,
    targetCents: targetCents ?? this.targetCents,
    savedCents: savedCents ?? this.savedCents,
    createdAt: createdAt,
    updatedAt: updatedAt ?? this.updatedAt,
  );
}
// #endregion

// #region 分期还款
/// 一个分期还款计划：名称、总金额（分）、总期数与已还期数。
class InstallmentPlan {
  /// 构造：总金额与期数必须为正，已还期数在 0..periods 之间；id 为空表示未保存。
  const InstallmentPlan({
    this.id,
    required this.name,
    required this.totalCents,
    required this.periods,
    required this.paidPeriods,
    this.createdAt = 0,
    this.updatedAt = 0,
  });

  /// 数据库主键；为空表示尚未保存。
  final int? id;

  /// 计划名称，例如「手机分期」。
  final String name;

  /// 总金额（分）。
  final int totalCents;

  /// 总期数（正整数）。
  final int periods;

  /// 已还期数（0..periods）。
  final int paidPeriods;

  /// 创建时间毫秒时间戳。
  final int createdAt;

  /// 最近更新时间毫秒时间戳。
  final int updatedAt;

  /// 每期应还（分）：向上取整，最后一期可能少几分。
  int get monthlyCents => periods <= 0 ? 0 : (totalCents / periods).ceil();

  /// 剩余应还（分）：总金额减去已按期数乘以每期金额，最低 0。
  int get remainingCents {
    final int paid = paidPeriods * monthlyCents;
    return paid >= totalCents ? 0 : totalCents - paid;
  }

  /// 是否已还清全部期数。
  bool get isCompleted => paidPeriods >= periods;

  /// 剩余期数。
  int get remainingPeriods => periods - paidPeriods < 0 ? 0 : periods - paidPeriods;
}
// #endregion

// #region AA 分摊
/// 一笔已垫付的消费：付款人与金额（分）。
class AaExpense {
  /// 构造：付款人与金额由界面校验后传入。
  const AaExpense({required this.payer, required this.amountCents});

  /// 垫付人姓名（同时作为参与者标识）。
  final String payer;

  /// 垫付金额（分，正数）。
  final int amountCents;
}

/// 一条结算转账：从 [from] 转给 [to] 金额 [amountCents]（分）。
class AaTransfer {
  /// 构造：由结算算法生成的一条建议转账。
  const AaTransfer({
    required this.from,
    required this.to,
    required this.amountCents,
  });

  /// 付款方（欠钱的人）。
  final String from;

  /// 收款方（垫付较多的人）。
  final String to;

  /// 转账金额（分）。
  final int amountCents;
}

/// AA 分摊结果：每人净额（正为应收、负为应付）、建议转账与消费总额。
class AaSettlementResult {
  /// 构造：净额与转账由同一组输入一次算出。
  const AaSettlementResult({
    required this.balances,
    required this.transfers,
    required this.totalCents,
  });

  /// 每人净额（分）：正数表示别人应给你，负数表示你应付出。
  final Map<String, int> balances;

  /// 建议转账列表，已按金额从大到小贪心结算。
  final List<AaTransfer> transfers;

  /// 消费总额（分）。
  final int totalCents;
}

/// 按参与者人数均摊全部消费并结算：返回每人净额与最少步骤的转账建议。
///
/// [participants] 是参与均摊的人（按姓名去重）；每笔消费的付款人也必须出现在其中。
AaSettlementResult settleAaExpenses(
  List<String> participants,
  List<AaExpense> expenses,
) {
  // 参与者去重并保持原顺序，空名称忽略；至少需要一人才能分摊。
  final List<String> people = <String>[];
  for (final String raw in participants) { // 逐位参与者去重并保持原顺序
    final String name = raw.trim();
    // 空名字或已存在的人不重复加入，避免同一人出现两个净额。
    if (name.isNotEmpty && !people.contains(name)) people.add(name);
  }
  // 消费总额由全部正金额累加，非法金额不参与分摊。
  int total = 0;
  for (final AaExpense expense in expenses) {
    // 只有正金额且付款人是参与者时才计入总额。
    if (expense.amountCents > 0 && people.contains(expense.payer.trim())) {
      total += expense.amountCents;
    }
  }
  final Map<String, int> balances = <String, int>{
    for (final String person in people) person: 0, // 初始化每位参与者的净额为 0
  };
  // 先计入每人垫付的金额（应收回的部分）。
  for (final AaExpense expense in expenses) {
    final String payer = expense.payer.trim();
    // 付款人不在参与者中或金额非正时跳过，避免把钱算到不存在的人头上。
    if (expense.amountCents <= 0 || !people.contains(payer)) continue;
    balances[payer] = balances[payer]! + expense.amountCents;
  }
  // 再减去每人应均摊的份额：总额除以人数，余下的分按顺序前几人多出 1 分。
  final int count = people.length;
  if (count > 0) { // 至少有一名参与者才能均摊，否则跳过分配
    final int base = total ~/ count;
    final int remainder = total % count;
    for (int index = 0; index < count; index++) { // 逐人减去应均摊份额，余下的分由前几人多摊 1 分
      final int share = base + (index < remainder ? 1 : 0);
      balances[people[index]] = balances[people[index]]! - share;
    }
  }
  // 构造债权人与债务人列表，按金额从大到小排序便于贪心配对。
  final List<MapEntry<String, int>> creditors = balances.entries
      .where((MapEntry<String, int> e) => e.value > 0)
      .toList()
    ..sort((a, b) => b.value.compareTo(a.value));
  final List<MapEntry<String, int>> debtors = balances.entries
      .where((MapEntry<String, int> e) => e.value < 0)
      .toList()
    ..sort((a, b) => a.value.compareTo(b.value));
  final List<AaTransfer> transfers = <AaTransfer>[];
  int creditor = 0;
  int debtor = 0;
  // 每次让最大债务人向最大债权人转账两者较小值，直到一方结清。
  while (creditor < creditors.length && debtor < debtors.length) {
    final String creditorName = creditors[creditor].key;
    int credit = creditors[creditor].value;
    final String debtorName = debtors[debtor].key;
    int debt = -debtors[debtor].value;
    final int amount = credit < debt ? credit : debt;
    // 金额为正才记录一条转账，零金额没有意义。
    if (amount > 0) {
      transfers.add(
        AaTransfer(from: debtorName, to: creditorName, amountCents: amount),
      );
    }
    credit -= amount;
    debt -= amount;
    // 债权人已收齐就移到下一位，否则更新剩余应收。
    if (credit <= 0) {
      creditor++;
    } else { // 债权人未收齐时更新剩余应收，继续配对
      creditors[creditor] = MapEntry<String, int>(creditorName, credit);
    }
    // 债务人已付清就移到下一位，否则更新剩余应付。
    if (debt <= 0) {
      debtor++;
    } else { // 债务人未付清时更新剩余应付，继续配对
      debtors[debtor] = MapEntry<String, int>(debtorName, -debt);
    }
  }
  return AaSettlementResult(
    balances: Map<String, int>.unmodifiable(balances),
    transfers: List<AaTransfer>.unmodifiable(transfers),
    totalCents: total,
  );
}
// #endregion
