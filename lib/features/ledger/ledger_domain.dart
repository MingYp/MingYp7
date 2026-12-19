// ─────────────────────────────────────────────────────────────
// 文件：lib/features/ledger/ledger_domain.dart
// 职责：记账/收支模板/月支出环比的不可变值对象、精确金额与纯筛选聚合。
// 对外入口：LedgerSnapshot 与各记录模型；金额、日期、趋势、分类、
//           summarizeEntries、accountBalances、filterLedgerEntries/Transfers，
//           sumLedgerCents、categoryTotalsById、compareLedgerMonthExpenses 提供精确聚合/环比。
// 取舍：这里不读时钟、不碰数据库或界面，也不修改传入的数据；所有日期与
//       快照由调用方提供，方便用户自己写测试。金额始终用整数分，转账是
//       独立模型，不能混入收入、支出或预算。分类/账户以稳定 ID 关联，
//       名称只是快照中的当前显示值；停用不使历史记录失效。模板及无主键草稿
//       与流水身份分离，不存日期、不参与聚合、不读取时钟或 IO。
// ─────────────────────────────────────────────────────────────

// #region 初始分类
/// 新建和迁移时使用的原支出分类；只是初始数据，不限制后续自定义分类。
const List<String> kExpenseCategories = <String>[
  '餐饮',
  '交通',
  '购物',
  '居住',
  '娱乐',
  '医疗',
  '学习',
  '其他',
];

/// 原收入分类与支出分别建档，避免同名「其他」混成一个分类 ID。
const List<String> kIncomeCategories = <String>['工资', '理财', '红包', '其他'];
// #endregion

// #region 不可变数据模型
/// 一条收入或支出；关联名称来自联表，重命名后历史也显示当前名称。
class EntryRecord {
  /// 保留旧构造参数并可选增加关联，使旧纯函数调用仍能构造记录。
  const EntryRecord({
    required this.id,
    required this.type,
    required this.amountCents,
    required this.category,
    required this.note,
    required this.date,
    required this.createdAt,
    this.categoryId,
    this.accountId,
    this.accountName,
    this.aggregateCount = 1,
    this.attachmentCount = 0,
    this.refundOfId,
    this.originalCents,
    this.tags = const <String>[],
    this.excludeStats = false,
    this.bookId = 1,
  });

  /// 持久化主键，用于编辑和删除时定位原记录。
  final int id;

  /// 所属账本 ID；1 表示默认账本，旧记录没有该列时按默认账本处理。
  final int bookId;

  /// 0=支出、1=收入；转账不用这个模型，避免统计口径混淆。
  final int type;

  /// 金额单位为分，不经过浮点数中转。
  final int amountCents;

  /// 分类的当前显示名；旧记录未关联时可保留原文本。
  final String category;

  /// 可空内容的备注，搜索直接匹配该文本。
  final String note;

  /// 记账日期 yyyy-MM-dd；统计以记账日而不是创建时刻为准。
  final String date;

  /// 创建毫秒时间戳；编辑时保留，避免改写原始记录信息。
  final int createdAt;

  /// SQL汇总携带真实笔数；普通流水始终为1，汇总行只用于报表不进入编辑器。
  final int aggregateCount;

  /// 列表只显示附件数量，不把原图字节带入流水汇总或金额计算。
  final int attachmentCount;

  /// 退款投影使用负金额冲减支出，稳定关联原支出；真实entries行始终为正金额。
  final int? refundOfId;

  /// 原价（分，可选）：仅支出可填，优惠金额 = 原价 − 实付金额；旧记录为空。
  final int? originalCents;

  /// 优惠金额（分）；没有记录原价或原价不高于实付时返回 null。
  int? get discountCents {
    final int? original = originalCents;
    // 没有原价或原价不高于实付时不算优惠，避免显示负数优惠。
    if (original == null || original <= amountCents) return null;
    return original - amountCents;
  }

  /// 用户为这笔流水设置的标签（最多 8 个，去重后的可读文本）；汇总投影与退款无标签。
  final List<String> tags;

  /// 是否不计入收支与预算统计：为 true 时只保留流水记录，不进日报表/预算汇总；
  /// 账户余额仍按真实资金变动计入（由快照的 balanceEntries 单独聚合）。
  final bool excludeStats;

  /// 返回附加标签后的副本，用于读取标签后装配快照而不改其他字段。
  EntryRecord withTags(List<String> value) => EntryRecord(
    id: id,
    type: type,
    amountCents: amountCents,
    category: category,
    note: note,
    date: date,
    createdAt: createdAt,
    categoryId: categoryId,
    accountId: accountId,
    accountName: accountName,
    aggregateCount: aggregateCount,
    attachmentCount: attachmentCount,
    refundOfId: refundOfId,
    originalCents: originalCents,
    tags: List<String>.unmodifiable(value),
    excludeStats: excludeStats,
  );

  /// 退款不属于收入，也不能送入普通收支编辑器。
  bool get isRefund => refundOfId != null;

  /// 稳定分类 ID；可空只为兼容旧值对象及未关联的历史数据。
  final int? categoryId;

  /// 可选账户 ID；空表示「未分配账户」，不参与任何账户余额。
  final int? accountId;

  /// 账户的当前显示名；未分配时为空，不伪造一个默认账户。
  final String? accountName;

  /// 收入判断供展示使用，支出判断仍需 type==0 才不会混入其他类型。
  bool get isIncome => type == 1;
}

/// 独立收支模板；主键只属于模板表，不能作为账目主键或进入统计。
class LedgerTemplate {
  /// 所有值由持久化调用方提供；不包含日期，使用时由界面设置当天。
  const LedgerTemplate({
    required this.id,
    required this.type,
    required this.categoryId,
    required this.accountId,
    required this.note,
    required this.amountCents,
  });

  /// 模板稳定主键，删除模板不改变任何流水。
  final int id;

  /// 0=支出、1=收入；模板不接受转账类型。
  final int type;

  /// 分类稳定 ID；档案失效时保留证据，使用前必须由用户重新选择。
  final int categoryId;

  /// 可选账户 ID；null 是明确未分配，不是停用账户的自动替代值。
  final int? accountId;

  /// 预填备注，不从模板自动生成流水。
  final String note;

  /// 可空整数分；空金额要求记账时填写，非空值必须为有效正数。
  final int? amountCents;

  /// 生成无主键的表单草稿，确保使用模板始终是新增而非修改模板同号流水。
  LedgerEntryDraft toDraft() => LedgerEntryDraft(
    type: type,
    categoryId: categoryId,
    accountId: accountId,
    note: note,
    amountCents: amountCents,
  );
}

/// 无持久化身份的收支草稿；只预填表单，不能直接写库或参与流水统计。
class LedgerEntryDraft {
  /// 显式携带关联 ID 以便界面校验停用，不猜测分类、账户或金额。
  const LedgerEntryDraft({
    required this.type,
    required this.categoryId,
    required this.accountId,
    required this.note,
    required this.amountCents,
  });

  /// 预填收支类型，转账由独立表单负责。
  final int type;

  /// 原分类 ID 仅用于检查，失效不自动替换成首个启用分类。
  final int categoryId;

  /// 原账户 ID，失效必须明确选择新账户或未分配。
  final int? accountId;

  /// 预填备注，后续由用户自由修改。
  final String note;

  /// 可空金额（分），记账保存时仍必须满足原正金额规则。
  final int? amountCents;
}

/// 分类档案；停用只限制新选择，稳定 ID 和历史显示始终保留。
class LedgerCategory {
  /// 显式传入类型和名称，模型自身不创建预置数据。
  const LedgerCategory({
    required this.id,
    required this.type,
    required this.name,
    required this.isArchived,
  });

  /// 分类稳定主键，重命名不会改变历史关联。
  final int id;

  /// 0=支出、1=收入；建档后不跨类型修改。
  final int type;

  /// 当前名称，用于联表显示及搜索。
  final String name;

  /// 是否停用；停用的历史及既有预算仍可展示。
  final bool isArchived;
}

/// 用户手动建立的账户；期初余额允许为负，模型不假设初始资金来源。
class LedgerAccount {
  /// 创建信息完全由调用方提供，保持值对象不读当前时间。
  const LedgerAccount({
    required this.id,
    required this.name,
    required this.openingBalanceCents,
    required this.isArchived,
    required this.createdAt,
  });

  /// 稳定账户主键，用于流水与转账关联。
  final int id;

  /// 当前账户名，重命名后统一显示。
  final String name;

  /// 手填期初余额（分）；不是收入，不计入报表或预算。
  final int openingBalanceCents;

  /// 是否停用；历史流水及余额不因停用而被丢弃。
  final bool isArchived;

  /// 建立时间戳，编辑账户不重置。
  final int createdAt;
}

/// 账户之间的转账；不属于收入/支出，手续费由用户另记支出。
class TransferRecord {
  /// 两端名称由联表提供，模型只保存一个不可变显示快照。
  const TransferRecord({
    required this.id,
    required this.fromAccountId,
    required this.toAccountId,
    required this.amountCents,
    required this.fromAccountName,
    required this.toAccountName,
    required this.note,
    required this.date,
    required this.createdAt,
    this.attachmentCount = 0,
  });

  /// 转账表主键，与账目表的主键空间独立。
  final int id;

  /// 转出账户稳定 ID。
  final int fromAccountId;

  /// 转入账户稳定 ID；仓库保证与转出账户不同。
  final int toAccountId;

  /// 转账金额（分），不计入收支汇总。
  final int amountCents;

  /// 转出账户当前名称，用于流水显示及搜索。
  final String fromAccountName;

  /// 转入账户当前名称，用于流水显示及搜索。
  final String toAccountName;

  /// 原图按需读取；计数仅用于提示此转账保留了截图。
  final int attachmentCount;

  /// 用户备注，可为空串。
  final String note;

  /// 转账日期 yyyy-MM-dd，按该日期筛选。
  final String date;

  /// 创建时间戳，编辑时不重置。
  final int createdAt;
}

/// 单个支出分类在某月的预算；所属月份由快照的外层键提供。
class CategoryBudget {
  /// 以分类 ID 为身份，名称只负责当前显示。
  const CategoryBudget({
    required this.categoryId,
    required this.categoryName,
    required this.limitCents,
  });

  /// 对应支出分类的稳定 ID。
  final int categoryId;

  /// 分类的当前显示名，停用或改名不丢预算。
  final String categoryName;

  /// 独立分类预算上限（分），不由总月预算推导。
  final int limitCents;
}

/// 一个账本（生活/工作/旅行）：独立分组记账，流水按 book_id 归属。
class LedgerBook {
  /// 构造：id 为数据库主键，name 为显示名。
  const LedgerBook({
    required this.id,
    required this.name,
    this.isArchived = false,
  });

  /// 稳定主键；1 为「默认账本」，旧流水都归它。
  final int id;

  /// 账本名称，同名不允许重复。
  final String name;

  /// 是否停用：停用后不再出现在新建流水的选项里，历史流水仍保留。
  final bool isArchived;

  /// 从数据库行还原账本。
  factory LedgerBook.fromMap(Map<String, Object?> row) => LedgerBook(
    id: row['id'] as int,
    name: row['name'] as String,
    isArchived: (row['is_archived'] as int) != 0,
  );
}

/// 同一次读取的完整记账快照，集合及嵌套预算集合都不可修改。
class LedgerSnapshot {
  /// 防御性复制每层集合，避免调用方之后修改源列表破坏快照一致性。
  LedgerSnapshot({
    required List<EntryRecord> entries,
    required List<TransferRecord> transfers,
    required List<LedgerCategory> categories,
    required List<LedgerAccount> accounts,
    required Map<String, int> monthBudgets,
    required Map<String, List<CategoryBudget>> categoryBudgets,
    List<LedgerTemplate> templates = const <LedgerTemplate>[],
    List<LedgerBook> books = const <LedgerBook>[],
  List<EntryRecord>? reportEntries,
  // 账户余额用的全量聚合（含不计入统计的流水），为空时与 reportEntries 相同。
  List<EntryRecord>? balanceEntries,
  List<TransferRecord>? balanceTransfers,
  }) : reportEntries = List<EntryRecord>.unmodifiable(reportEntries ?? entries),
  balanceEntries = List<EntryRecord>.unmodifiable(
    balanceEntries ?? reportEntries ?? entries,
  ),
       balanceTransfers = List<TransferRecord>.unmodifiable(
         balanceTransfers ?? transfers,
       ),
       templates = List<LedgerTemplate>.unmodifiable(templates),
       books = List<LedgerBook>.unmodifiable(books),
       entries = List<EntryRecord>.unmodifiable(entries),
       transfers = List<TransferRecord>.unmodifiable(transfers),
       categories = List<LedgerCategory>.unmodifiable(categories),
       accounts = List<LedgerAccount>.unmodifiable(accounts),
       monthBudgets = Map<String, int>.unmodifiable(monthBudgets),
       categoryBudgets = Map<String, List<CategoryBudget>>.unmodifiable(
         categoryBudgets.map(
           (String month, List<CategoryBudget> budgets) =>
               MapEntry<String, List<CategoryBudget>>(
                 month,
                 List<CategoryBudget>.unmodifiable(budgets),
               ),
         ),
       );

  /// 全部收支模板；默认空列表兼容旧构造入口，不参与任何金额汇总。
  final List<LedgerTemplate> templates;

  /// 全部账本；默认账本 id=1 一定在其中，旧数据也能正确显示。
  final List<LedgerBook> books;

  /// 全部收入/支出，筛选和报表复用这份一致数据。
  final List<EntryRecord> entries;

  /// 按月/分类/账户合并的只读统计行，保留原笔数但没有可编辑流水身份。
  final List<EntryRecord> reportEntries;

  /// 账户余额用的全量聚合（包含「不计入统计」的流水）；不为空时 accountBalances 使用它。
  final List<EntryRecord> balanceEntries;

  /// 全历史按转出/转入账户合并，用于完整余额，不依赖当前月份。
  final List<TransferRecord> balanceTransfers;

  /// 全部转账，保持与收入/支出分离。
  final List<TransferRecord> transfers;

  /// 全部分类，包含停用项以便编辑历史。
  final List<LedgerCategory> categories;

  /// 全部账户，包含停用项以便计算完整余额。
  final List<LedgerAccount> accounts;

  /// 所有月份的总预算；缺键明确表示未设置，不自动继承。
  final Map<String, int> monthBudgets;

  /// 各月分类预算；内层列表也只读，避免局部修改形成混合快照。
  final Map<String, List<CategoryBudget>> categoryBudgets;

  /// 读取指定月的独立总预算，未设置时返回 null。
  int? budgetForMonth(String month) => monthBudgets[month];

  /// 读取指定月分类预算，缺月返回只读空列表而不是继承其他月份。
  List<CategoryBudget> categoryBudgetsForMonth(String month) =>
      categoryBudgets[month] ?? const <CategoryBudget>[];
}

/// 收支汇总只承载收入、支出及条数，故不能把转账加进来。
class LedgerSummary {
  /// 聚合函数提供结果，模型不访问或改变原记录。
  const LedgerSummary({
    required this.incomeCents,
    required this.expenseCents,
    required this.count,
  });

  /// 收入合计（分）。
  final int incomeCents;

  /// 支出合计（分）。
  final int expenseCents;

  /// 收入/支出记录数，不包含转账。
  final int count;

  /// 收支结余，不等于账户余额；先用 BigInt 相减，超出整数范围明确报错。
  int get balanceCents => _checkedLedgerCents(
    BigInt.from(incomeCents) - BigInt.from(expenseCents),
    '收支结余',
  );
}

/// 单个账户的余额构成；停用不会改变计算口径。
class AccountBalance {
  /// 明确分开收支与转入转出，便于界面解释余额来源。
  const AccountBalance({
    required this.account,
    required this.incomeCents,
    required this.expenseCents,
    required this.transferredInCents,
    required this.transferredOutCents,
  });

  /// 对应账户，包含用户手填的期初余额。
  final LedgerAccount account;

  /// 分配给该账户的全部收入（分），包括以后补分配的旧流水。
  final int incomeCents;

  /// 分配给该账户的全部支出（分）。
  final int expenseCents;

  /// 全部转入金额（分），不当作收入。
  final int transferredInCents;

  /// 全部转出金额（分），不当作支出。
  final int transferredOutCents;

  /// 期初+收入-支出+转入-转出；允许负数，先精确运算再检查最终可表示范围。
  int get balanceCents => _checkedLedgerCents(
    BigInt.from(account.openingBalanceCents) +
        BigInt.from(incomeCents) -
        BigInt.from(expenseCents) +
        BigInt.from(transferredInCents) -
        BigInt.from(transferredOutCents),
    '账户「${account.name}」余额',
  );
}

/// 流水筛选条件；过滤只产生新列表，不改动快照或预算统计口径。
class LedgerFilter {
  /// 不提供条件即匹配全部；日期上下界均为包含端点的日期键。
  const LedgerFilter({
    this.query = '',
    this.type,
    this.categoryId,
    this.accountId,
    this.unassignedOnly = false,
    this.fromDate,
    this.toDate,
    this.bookId,
  });

  /// 备注、分类与账户名中的不区分大小写文本。
  final String query;

  /// 0=支出、1=收入、2=转账；空表示全部。
  final int? type;

  /// 稳定分类 ID；转账没有分类，指定分类时自然排除转账。
  final int? categoryId;

  /// 账户 ID；转账任一端匹配即可。
  final int? accountId;

  /// 只看未分配账户的收入/支出；转账必有两端账户，不适用该条件。
  final bool unassignedOnly;

  /// 起始日期 yyyy-MM-dd，包含当天。
  final String? fromDate;

  /// 结束日期 yyyy-MM-dd，包含当天。
  final String? toDate;

  /// 账本 ID；为空表示不按账本筛选（全部账本）。
  final int? bookId;
}
// #endregion

// #region 精确金额
// 只采用 SQLite 有符号 64 位 INTEGER 的技术边界，不增加产品层的金额上限。
final BigInt _maximumLedgerCents = BigInt.from(0x7fffffffffffffff);
final BigInt _minimumLedgerCents = -_maximumLedgerCents - BigInt.one;

/// 把元文本解析为整数分；最多两位小数，不合法或超出 SQLite 整数范围返回 null。
/// 用 BigInt 精确检查上限，避免超大 int.parse 抛错及乘 100 后溢出；不经 double。
int? parseAmountToCents(String input) {
  final String text = input.trim();
  if (!RegExp(r'^\d+(\.\d{1,2})?$').hasMatch(text)) {
    return null;
  }
  final List<String> parts = text.split('.');
  final String fraction = parts.length == 1 ? '00' : parts[1].padRight(2, '0');
  final BigInt? cents = BigInt.tryParse('${parts[0]}$fraction');
  if (cents == null || cents > _maximumLedgerCents) {
    // 解析失败或超出可保存范围都视为无效金额，返回 null 让调用方提示重填。
    return null;
  }
  return cents.toInt();
}

/// 精确合计有符号整数分；先完成 BigInt 累加再检查结果，正负抵消不受顺序影响。
/// 超出 64 位技术范围时抛中文异常，不能让普通 int 的静默绕回变成错误余额。
int sumLedgerCents(Iterable<int> amounts, {String label = '金额合计'}) {
  BigInt total = BigInt.zero;
  for (final int amount in amounts) {
    total += BigInt.from(amount);
  }
  return _checkedLedgerCents(total, label);
}

// 所有聚合及差额共用检查，BigInt.toInt 只在确认有损转换不可能时调用。
int _checkedLedgerCents(BigInt cents, String label) {
  if (cents < _minimumLedgerCents || cents > _maximumLedgerCents) {
    throw _LedgerAmountException('$label超出 64 位整数金额范围，请调整金额后重试。');
  }
  return cents.toInt();
}

/// 把整数分展示为两位小数元文本；BigInt.abs 也能正确展示最小负整数。
String centsToDisplay(int cents) {
  final bool negative = cents < 0;
  final BigInt absolute = BigInt.from(cents).abs();
  final BigInt hundred = BigInt.from(100);
  return '${negative ? '-' : ''}${absolute ~/ hundred}.'
      '${(absolute % hundred).toString().padLeft(2, '0')}';
}
// #endregion

// #region 日期与月份键
/// 日期转 yyyy-MM 月键；输入来自调用方，不读取当前时间。
String monthKey(DateTime date) =>
    '${date.year.toString().padLeft(4, '0')}-${date.month.toString().padLeft(2, '0')}';

/// 日期转 yyyy-MM-dd；模块内独立实现，不导入其他功能。
String ledgerDateKey(DateTime date) =>
    '${monthKey(date)}-${date.day.toString().padLeft(2, '0')}';

/// 规范月份键平移 delta 个月，用于切月、手动复制上月和趋势序列。
String shiftMonthKey(String key, int delta) {
  final int year = int.parse(key.substring(0, 4));
  final int month = int.parse(key.substring(5, 7));
  final int total = year * 12 + month - 1 + delta;
  final int monthIndex = total % 12;
  final int shiftedYear = (total - monthIndex) ~/ 12;
  return '${shiftedYear.toString().padLeft(4, '0')}-'
      '${(monthIndex + 1).toString().padLeft(2, '0')}';
}

/// 从规范日期键取月键；持久化边界负责格式校验，聚合时不重复解析。
String monthKeyOfDate(String date) => date.substring(0, 7);
// #endregion

// #region 月支出环比：所选月已记金额与上月整月比较
/// 两个自然月的已记支出快照；无合法上月时不伪造 0000 年或虚假的零基数。
class LedgerMonthExpenseComparison {
  /// 金额与差额仍是整数分，百分比是纯展示文本，不能回流到账目或预算。
  const LedgerMonthExpenseComparison({
    required this.month,
    required this.previousMonth,
    required this.expenseCents,
    required this.previousExpenseCents,
    required this.differenceCents,
    required this.percentageChangeText,
  });

  /// 当前所选月份，不强行替换成系统本月。
  final String month;

  /// 合法的上一自然月；0001-01 没有上月，明确保存 null。
  final String? previousMonth;

  /// 所选月全部已记支出，不按今日截断，也不推算未来或漏记部分。
  final int expenseCents;

  /// 上月整月已记支出；空值只用于没有合法上月，不表示漏记与否。
  final int? previousExpenseCents;

  /// 所选月减上月，正值为多花、负值为少花；无合法上月时为空。
  final int? differenceCents;

  /// 含正负号及百分号的一位小数文本；零基数或无上月时为空，禁止除零。
  final String? percentageChangeText;
}

/// 从同一快照只累计 type=0 的支出；收入、转账及账户期初余额都不进入比较。
/// 输入沿用仓库已校验的正金额/规范日期；采用整月口径，不按同日截断，不读时钟或改流水。
LedgerMonthExpenseComparison compareLedgerMonthExpenses(
  Iterable<EntryRecord> records, {
  required String month,
}) {
  // 入参先严格校验：月份必须是合法的 yyyy-MM，否则后面的运算都不成立。
  if (!RegExp(r'^[0-9]{4}-[0-9]{2}$').hasMatch(month)) {
    throw ArgumentError('比较月份必须为 yyyy-MM');
  }
  final year = int.parse(month.substring(0, 4));
  final monthNumber = int.parse(month.substring(5, 7));
  // 年份 0001~9999、月份 1~12，越界直接报错而不是算出一个不存在的月份。
  if (year < 1 || year > 9999 || monthNumber < 1 || monthNumber > 12) {
    throw ArgumentError('比较月份超出有效范围');
  }
  // 最早一个月没有「上个月」可比，previous 为 null 时后面整个环比都留空。
  final previous = month == '0001-01' ? null : shiftMonthKey(month, -1);
  var currentTotal = BigInt.zero;
  var previousTotal = BigInt.zero;
  // 只累计支出（type == 0）：收入不参与「支出环比」，转账本来就不在 entries 里。
  for (final record in records) {
    if (record.type != 0) continue;
    final key = monthKeyOfDate(record.date);
    if (key == month) {
      currentTotal += BigInt.from(record.amountCents);
    } else if (key == previous) {
      previousTotal += BigInt.from(record.amountCents);
    }
  }
  final currentCents = _checkedLedgerCents(currentTotal, '$month 月支出合计');
  // 没有上个月：环比差值与百分比都置空，而不是当作 0 或 100%。
  if (previous == null) {
    return LedgerMonthExpenseComparison(
      month: month,
      previousMonth: null,
      expenseCents: currentCents,
      previousExpenseCents: null,
      differenceCents: null,
      percentageChangeText: null,
    );
  }
  final previousCents = _checkedLedgerCents(previousTotal, '$previous 月支出合计');
  final difference = currentTotal - previousTotal;
  return LedgerMonthExpenseComparison(
    month: month,
    previousMonth: previous,
    expenseCents: currentCents,
    previousExpenseCents: previousCents,
    differenceCents: _checkedLedgerCents(difference, '月支出环比差额'),
    // 上月支出为 0 时百分比没有意义（除零），显示留空由界面自己处理。
    percentageChangeText: previousTotal <= BigInt.zero
        ? null
        : _expensePercentageText(difference, previousTotal),
  );
}

// 全程用 BigInt 比值取一位小数，避免极小基数和极大金额经 double 后失真或溢出。
// 半入舍入只作用于展示；有符号差额及整数分原值始终保留。
String _expensePercentageText(BigInt difference, BigInt base) {
  final tenths =
      (difference.abs() * BigInt.from(1000) + base ~/ BigInt.from(2)) ~/ base;
  final sign = tenths == BigInt.zero
      ? ''
      : (difference < BigInt.zero ? '-' : '+');
  return '$sign${tenths ~/ BigInt.from(10)}.${tenths % BigInt.from(10)}%';
}
// #endregion

// #region 收支、趋势与账户聚合
/// 只解释用户输入与外部给定账面值；差额用BigInt展示，避免两端合法而相减溢出。
String ledgerReconciliationText(String input, int bookCents) {
  final text = input.trim();
  // 空白不是零实际余额，避免弹窗打开就显示错误差额。
  if (text.isEmpty) return '输入实际余额后显示差额';
  // 实际余额允许负数但限制两位小数，不接受科学计数导致金额口径不明。
  if (!RegExp(r'^-?\d+(\.\d{1,2})?$').hasMatch(text)) return '请输入最多两位小数的金额';
  final parts = text.replaceFirst('-', '').split('.');
  final magnitude = BigInt.parse(
    '${parts.first}${parts.length == 1 ? '00' : parts[1].padRight(2, '0')}',
  );
  final actual = text.startsWith('-') ? -magnitude : magnitude;
  // 真实余额也遵守既有64位金额范围；不把超限输入截断成另一个数。
  if (actual < _minimumLedgerCents || actual > _maximumLedgerCents)
    return '实际余额超出64位金额范围';
  final difference = actual - BigInt.from(bookCents);
  final absolute = difference.abs();
  return '差额 ¥${difference.isNegative ? '-' : (difference == BigInt.zero ? '' : '+')}${absolute ~/ BigInt.from(100)}.${(absolute % BigInt.from(100)).toString().padLeft(2, '0')}';
}

/// 单月趋势点，保留原字段名以兼容既有图表入口。
class MonthPoint {
  /// 趋势函数把缺月补零，模型只保存该月的收支结果。
  const MonthPoint({
    required this.month,
    required this.income,
    required this.expense,
  });

  /// yyyy-MM 月键，供图表横轴使用。
  final String month;

  /// 当月收入合计（分），不含转账及期初余额。
  final int income;

  /// 当月支出合计（分），预算也只统计这个口径。
  final int expense;
}

/// 汇总收入/支出；只认 0/1，并用 BigInt 累计后检查各合计及结余。
LedgerSummary summarizeEntries(Iterable<EntryRecord> records) {
  BigInt income = BigInt.zero;
  BigInt expense = BigInt.zero;
  int count = 0;
  // 逐项累加SQL汇总或真实明细，条数采用原流水计数。
  for (final EntryRecord record in records) {
    // 收入只进入收入合计，不和支出直接抵消。
    if (record.type == 1) {
      income += BigInt.from(record.amountCents);
    } else // 支出独立累计；未知类型不参与账面收支。
    if (record.type == 0) {
      expense += BigInt.from(record.amountCents);
    } else {
      continue;
    }
    count += record.aggregateCount;
  }
  // 返回前把 getter 的差额也检查完，加载阶段可捕获异常而不是延迟到界面构建。
  _checkedLedgerCents(income - expense, '收支结余');
  return LedgerSummary(
    incomeCents: _checkedLedgerCents(income, '收入合计'),
    expenseCents: _checkedLedgerCents(expense, '支出合计'),
    count: count,
  );
}

/// 连续最近 months 个月的收支趋势；缺月补零，范围外记录不计入。
List<MonthPoint> monthlyTrend(
  List<EntryRecord> records, {
  required String currentMonth,
  int months = 6,
}) {
  final List<String> keys = <String>[
    for (int i = months - 1; i >= 0; i--) shiftMonthKey(currentMonth, -i),
  ];
  // 累加器只在本次调用内可变；BigInt 避免单月多笔合法金额相加后绕回。
  final Map<String, List<BigInt>> accumulated = <String, List<BigInt>>{
    for (final String key in keys) key: <BigInt>[BigInt.zero, BigInt.zero],
  };
  for (final EntryRecord record in records) {
    final List<BigInt>? slot = accumulated[monthKeyOfDate(record.date)];
    if (slot == null) {
      continue;
    }
    if (record.type == 1) {
      slot[0] += BigInt.from(record.amountCents);
    } else if (record.type == 0) {
      slot[1] += BigInt.from(record.amountCents);
    }
  }
  return <MonthPoint>[
    for (final String key in keys)
      MonthPoint(
        month: key,
        income: _checkedLedgerCents(accumulated[key]![0], '$key 月收入合计'),
        expense: _checkedLedgerCents(accumulated[key]![1], '$key 月支出合计'),
      ),
  ];
}

/// 按当前分类显示名精确聚合；保留旧接口，月/年范围由调用方先筛选。
Map<String, int> categoryTotals(
  List<EntryRecord> records, {
  required int type,
}) {
  final Map<String, BigInt> totals = <String, BigInt>{};
  if (type != 0 && type != 1) {
    return <String, int>{};
  }
  for (final EntryRecord record in records) {
    if (record.type != type) {
      continue;
    }
    totals[record.category] =
        (totals[record.category] ?? BigInt.zero) +
        BigInt.from(record.amountCents);
  }
  return totals.map(
    (String category, BigInt total) => MapEntry<String, int>(
      category,
      _checkedLedgerCents(total, '分类「$category」金额合计'),
    ),
  );
}

/// 按稳定分类 ID 精确聚合，供分类预算使用；未关联 ID 的旧值对象不计入。
Map<int, int> categoryTotalsById(
  Iterable<EntryRecord> records, {
  required int type,
}) {
  final Map<int, BigInt> totals = <int, BigInt>{};
  if (type != 0 && type != 1) {
    return <int, int>{};
  }
  for (final EntryRecord record in records) {
    final int? id = record.categoryId;
    if (record.type != type || id == null) {
      continue;
    }
    totals[id] = (totals[id] ?? BigInt.zero) + BigInt.from(record.amountCents);
  }
  return totals.map(
    (int id, BigInt total) =>
        MapEntry<int, int>(id, _checkedLedgerCents(total, '分类 #$id 金额合计')),
  );
}

/// 计算全部账户余额；包含停用历史、不建虚构账户，并在返回前检查全部金额范围。
List<AccountBalance> accountBalances(LedgerSnapshot snapshot) {
  // 期初合计和全转账合计同样需要可表示，不能只检查单笔与最终账户差额。
  sumLedgerCents(
    snapshot.accounts.map(
      (LedgerAccount account) => account.openingBalanceCents,
    ),
    label: '期初余额合计',
  );
  sumLedgerCents(
    snapshot.balanceTransfers.map(
      (TransferRecord transfer) => transfer.amountCents,
    ),
    label: '转账金额合计',
  );
  // 每个槽位依次是收入、支出、转入、转出；全部累计先使用 BigInt。
  final Map<int, List<BigInt>> amounts = <int, List<BigInt>>{
    // 每个真实账户单独准备四类金额，未分配流水不能进入虚构账户。
    for (final LedgerAccount account in snapshot.accounts)
      account.id: <BigInt>[BigInt.zero, BigInt.zero, BigInt.zero, BigInt.zero],
  };
  // 收支流水：收入记进 [0]，支出记进 [1]；账户不存在（未分配/已删）的跳过。
  // 账户余额按真实资金变动计算，包含「不计入统计」的流水（单独聚合的 balanceEntries）。
  for (final EntryRecord record in snapshot.balanceEntries) {
    final List<BigInt>? slot = amounts[record.accountId];
    // 未分配账户没有真实档案，不在具体账户余额中重复计算。
    if (slot == null) {
      continue;
    }
    // 账户收入和支出分开累计，便于对账显示来源。
    if (record.type == 1) {
      slot[0] += BigInt.from(record.amountCents);
    } else // 支出减少可用余额，但仍保留正的支出统计。
    if (record.type == 0) {
      slot[1] += BigInt.from(record.amountCents);
    }
  }
  // 转账：从转出方记 [3]、给转入方记 [2]。
  // 两端都只改自己的余额构成，不产生任何收入或支出。
  for (final TransferRecord transfer in snapshot.balanceTransfers) {
    final List<BigInt>? from = amounts[transfer.fromAccountId];
    final List<BigInt>? to = amounts[transfer.toAccountId];
    // 仅存在的转出账户计入流出，避免空关联崩溃。
    if (from != null) {
      from[3] += BigInt.from(transfer.amountCents);
    }
    // 仅存在的转入账户计入流入，不把转账当收入。
    if (to != null) {
      to[2] += BigInt.from(transfer.amountCents);
    }
  }
  // 每个账户装配成不可变结果；每个合计都单独过一遍范围检查。
  final List<AccountBalance> balances = <AccountBalance>[
    // 每个账户的聚合都做范围校验，不能向界面返回溢出余额。
    for (final LedgerAccount account in snapshot.accounts)
      AccountBalance(
        account: account,
        incomeCents: _checkedLedgerCents(
          amounts[account.id]![0],
          '账户「${account.name}」收入合计',
        ),
        expenseCents: _checkedLedgerCents(
          amounts[account.id]![1],
          '账户「${account.name}」支出合计',
        ),
        transferredInCents: _checkedLedgerCents(
          amounts[account.id]![2],
          '账户「${account.name}」转入合计',
        ),
        transferredOutCents: _checkedLedgerCents(
          amounts[account.id]![3],
          '账户「${account.name}」转出合计',
        ),
      ),
  ];
  // 遍历 getter 也检查每个最终余额；总计用 BigInt 避免正负抵消前的中间溢出。
  sumLedgerCents(
    balances.map((AccountBalance balance) => balance.balanceCents),
    label: '全部账户余额合计',
  );
  return balances;
}
// #endregion

// #region 流水纯筛选
/// 筛选收入/支出并保持原顺序；搜索覆盖备注、当前分类和当前账户名。
List<EntryRecord> filterLedgerEntries(
  Iterable<EntryRecord> records,
  LedgerFilter filter,
) {
  final String query = filter.query.trim().toLowerCase();
  return records.where((EntryRecord record) {
    if (record.type != 0 && record.type != 1) return false; // 只接受收入/支出真实记录
    if (filter.type != null && record.type != filter.type) return false; // 类型筛选精确匹配
    if (filter.categoryId != null && record.categoryId != filter.categoryId) {
      // 分类筛选是精确匹配；未分类（null）不与任何具体分类 ID 相等。
      return false;
    }
    if (filter.accountId != null && record.accountId != filter.accountId) {
      // 账户筛选同理，未分配记录不会被具体账户的筛选命中。
      return false;
    }
    if (filter.unassignedOnly && record.accountId != null) return false; // 只选未分配账户
  // 账本筛选按归属精确匹配；未指定账本时保留全部账本的流水。
  if (filter.bookId != null && record.bookId != filter.bookId) return false;
    if (!_matchesDate(record.date, filter)) return false; // 不在日期窗内不保留
    return query.isEmpty ||
        record.note.toLowerCase().contains(query) ||
        record.category.toLowerCase().contains(query) ||
        (record.accountName?.toLowerCase().contains(query) ?? false) ||
        // 标签也参与同一关键词过滤，输入标签文字即可筛出对应流水。
        record.tags.any((String tag) => tag.toLowerCase().contains(query));
  }).toList();
}

/// 筛选转账；指定分类或未分配账户时排除它，账户过滤匹配任一端。
List<TransferRecord> filterLedgerTransfers(
  Iterable<TransferRecord> records,
  LedgerFilter filter,
) {
  if ((filter.type != null && filter.type != 2) ||
      filter.categoryId != null ||
      filter.unassignedOnly) {
    return <TransferRecord>[];
  }
  final String query = filter.query.trim().toLowerCase();
  return records.where((TransferRecord record) {
    if (filter.accountId != null &&
        record.fromAccountId != filter.accountId &&
        record.toAccountId != filter.accountId) {
      return false;
    }
    if (!_matchesDate(record.date, filter)) return false;
    return query.isEmpty ||
        record.note.toLowerCase().contains(query) ||
        record.fromAccountName.toLowerCase().contains(query) ||
        record.toAccountName.toLowerCase().contains(query);
  }).toList();
}

// 规范日期键可按字典序比较，两端均包含，避免午夜时刻或时区参与过滤。
bool _matchesDate(String date, LedgerFilter filter) =>
    (filter.fromDate == null || date.compareTo(filter.fromDate!) >= 0) &&
    (filter.toDate == null || date.compareTo(filter.toDate!) <= 0);
// #endregion

// #region 预算展示状态
/// 预算展示快照；总预算和分类预算都可复用，支出由调用方按自然月聚合。
class BudgetState {
  /// 只保存计算结果，不关联筛选状态或数据库。
  const BudgetState({
    required this.limitCents,
    required this.usedCents,
    required this.remainingCents,
    required this.isOver,
    required this.ratio,
  });

  /// 预算上限（分）。
  final int limitCents;

  /// 自然月内已用支出（分），不含收入或转账。
  final int usedCents;

  /// 剩余预算（分）；负数明确表达超支，不截断成零。
  final int remainingCents;

  /// 是否超支，供界面警示使用。
  final bool isOver;

  /// 仅用于进度展示的 0~1 比例；不作为金额存储或计算中间值。
  final double ratio;
}

/// 计算预算余量及展示比例；无有效上限时比例为零，避免除零。
BudgetState computeBudget({required int limitCents, required int usedCents}) {
  return BudgetState(
    limitCents: limitCents,
    usedCents: usedCents,
    remainingCents: _checkedLedgerCents(
      BigInt.from(limitCents) - BigInt.from(usedCents),
      '预算剩余',
    ),
    isOver: usedCents > limitCents,
    ratio: limitCents <= 0 ? 0 : (usedCents / limitCents).clamp(0.0, 1.0),
  );
}
// #endregion

// 金额范围异常只承载中文解释；纯函数不记录日志，也不改变任何外部状态。
class _LedgerAmountException implements Exception {
  // 外部统一捕获 Exception 即可，不把具体异常类型当作新的业务接口。
  const _LedgerAmountException(this.message);

  // 消息不可变，仓库可原样翻译为界面提示。
  final String message;

  // 避免默认的英文异常前缀掩盖中文说明。
  @override
  String toString() => message;
}
