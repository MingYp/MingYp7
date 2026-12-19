// ─────────────────────────────────────────────────────────────
// 文件：lib/features/calc/calc_exchange_domain.dart
// 职责：离线汇率换算的纯规则与默认货币清单，不联网、不读存储。
// 对外入口：CurrencySpec、defaultCurrencies、convertCurrency、normalizeRates。
// 取舍：汇率统一用「1 单位外币 = 多少人民币」表示，换任意两种货币只需乘除；
//       默认汇率只是示例值，页面必须提示用户按实际填写，避免给出过时汇率。
// ─────────────────────────────────────────────────────────────

// #region 货币定义
/// 一种可选货币：代码、中文名称与示例汇率（1 单位该货币折合人民币）。
class CurrencySpec {
  /// 构造：默认汇率仅用于首次打开时填充，用户修改后以保存值为准。
  const CurrencySpec({
    required this.code,
    required this.name,
    required this.defaultRate,
  });

  /// ISO 4217 货币代码，同时作为汇率表的键。
  final String code;

  /// 中文名称，例如「美元」。
  final String name;

  /// 示例汇率：1 单位该货币 = defaultRate 元人民币。
  final double defaultRate;
}
// #endregion

// #region 默认清单
/// 默认货币清单：顺序即页面展示顺序，人民币固定在首位且汇率为 1。
const List<CurrencySpec> defaultCurrencies = <CurrencySpec>[
  CurrencySpec(code: 'CNY', name: '人民币', defaultRate: 1),
  CurrencySpec(code: 'USD', name: '美元', defaultRate: 7.10),
  CurrencySpec(code: 'EUR', name: '欧元', defaultRate: 7.75),
  CurrencySpec(code: 'JPY', name: '日元', defaultRate: 0.046),
  CurrencySpec(code: 'HKD', name: '港币', defaultRate: 0.91),
  CurrencySpec(code: 'GBP', name: '英镑', defaultRate: 9.10),
  CurrencySpec(code: 'KRW', name: '韩元', defaultRate: 0.0052),
  CurrencySpec(code: 'AUD', name: '澳元', defaultRate: 4.70),
  CurrencySpec(code: 'CAD', name: '加元', defaultRate: 5.20),
  CurrencySpec(code: 'SGD', name: '新加坡元', defaultRate: 5.30),
  CurrencySpec(code: 'TWD', name: '新台币', defaultRate: 0.225),
  CurrencySpec(code: 'THB', name: '泰铢', defaultRate: 0.20),
  CurrencySpec(code: 'MYR', name: '马来西亚林吉特', defaultRate: 1.60),
  CurrencySpec(code: 'RUB', name: '卢布', defaultRate: 0.075),
  CurrencySpec(code: 'INR', name: '印度卢比', defaultRate: 0.085),
  CurrencySpec(code: 'CHF', name: '瑞士法郎', defaultRate: 8.00),
  CurrencySpec(code: 'NZD', name: '新西兰元', defaultRate: 4.30),
  CurrencySpec(code: 'VND', name: '越南盾', defaultRate: 0.00028),
];
// #endregion

// #region 换算
/// 把 [amount] 从 [fromCode] 换算成 [toCode]；汇率缺失或非正数时返回 null。
double? convertCurrency({
  required double amount,
  required String fromCode,
  required String toCode,
  required Map<String, double> ratesToCny,
}) {
  // 非有限金额没有换算意义，先拒绝以免返回 NaN 或无穷。
  if (!amount.isFinite) return null;
  final double? fromRate = ratesToCny[fromCode];
  final double? toRate = ratesToCny[toCode];
  // 缺少任一货币的汇率、或汇率不是正数时不能继续算，否则会得到零或负数结果。
  if (fromRate == null ||
      toRate == null ||
      !fromRate.isFinite ||
      !toRate.isFinite ||
      fromRate <= 0 ||
      toRate <= 0) {
    return null;
  }
  final double converted = amount * fromRate / toRate;
  // 极端汇率相乘可能溢出，此时返回 null 让页面提示超范围。
  return converted.isFinite ? converted : null;
}

/// 把已保存的汇率表与默认清单合并：只接受正有限数，缺失或非法项回退默认值。
Map<String, double> normalizeRates(Map<String, double> saved) {
  final Map<String, double> result = <String, double>{};
  // 逐种货币核对保存值；非法项不采用，确保页面显示的始终是可用汇率。
  for (final CurrencySpec currency in defaultCurrencies) {
    final double? value = saved[currency.code];
    result[currency.code] = value != null && value.isFinite && value > 0
        ? value
        : currency.defaultRate;
  }
  // 人民币按定义恒为 1，不允许保存值把它改成其他数，否则所有换算都会失真。
  result['CNY'] = 1;
  return result;
}
// #endregion
