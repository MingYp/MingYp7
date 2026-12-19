// ─────────────────────────────────────────────────────────────
// 文件：lib/features/calc/calc_unit_domain.dart
// 职责：常用单位分类、单位定义与换算；纯函数，不依赖界面与存储。
// 对外入口：UnitCategory、UnitSpec、unitsOf、convertUnit。
// 取舍：线性单位使用基准倍率之比直接换算，避免中间值先溢出；温度是仿射关系（有零点偏移），
//       用独立的换算函数表达，不硬塞进倍率里；油耗中升/100公里与公里/升互为倒数，同样走函数。
//       换算基准与取值口径固定在注释中说明，所有倍率都采用国际单位制或常用市制口径。
// ─────────────────────────────────────────────────────────────

import 'dart:math' as math;

// #region 分类
/// 单位分类；页面按分类切换单位列表。
enum UnitCategory {
  /// 米为基准。
  length,

  /// 平方米为基准。
  area,

  /// 千克为基准。
  mass,

  /// 升为基准。
  volume,

  /// 开尔文为基准，属于仿射换算。
  temperature,

  /// 字节为基准，按 1024 进制（与手机显示一致）。
  storage,

  /// 秒为基准。
  duration,

  /// 米每秒为基准。
  speed,

  /// 焦耳为基准。
  energy,

  /// 瓦特为基准。
  power,

  /// 帕斯卡为基准。
  pressure,

  /// 公里每升为基准；升每百公里与其互为倒数，不能当纯倍率乘除。
  fuel,

  /// 弧度为基准。
  angle,

  /// 牛顿为基准。
  force,

  /// 赫兹为基准。
  frequency,

  /// 比特每秒为基准。
  dataRate,
}

// 分类标签集中成表：枚举新增分类时只需补一项，页面无需改动。
const Map<UnitCategory, String> _unitCategoryLabels = <UnitCategory, String>{
  UnitCategory.length: '长度',
  UnitCategory.area: '面积',
  UnitCategory.mass: '重量',
  UnitCategory.volume: '体积',
  UnitCategory.temperature: '温度',
  UnitCategory.storage: '存储',
  UnitCategory.duration: '时间',
  UnitCategory.speed: '速度',
  UnitCategory.energy: '能量',
  UnitCategory.power: '功率',
  UnitCategory.pressure: '压强',
  UnitCategory.fuel: '油耗',
  UnitCategory.angle: '角度',
  UnitCategory.force: '力',
  UnitCategory.frequency: '频率',
  UnitCategory.dataRate: '数据速率',
};

/// 分类的中文名称，页面直接使用。
extension UnitCategoryLabel on UnitCategory {
  /// 分类名，例如「长度」。
  String get label => _unitCategoryLabels[this] ?? '';
}
// #endregion

// #region 单位定义
/// 一个单位：线性单位只需要倍率；温度这类有偏移的单位给出双向换算函数。
class UnitSpec {
  /// 线性单位：数值乘以 [factor] 即得到基准单位。
  const UnitSpec.linear({required this.label, required this.factor})
    : toBase = null,
      fromBase = null;

  /// 仿射单位：用两个函数显式描述与基准单位的换算，避免错误地当作纯倍率。
  const UnitSpec.affine({
    required this.label,
    required this.toBase,
    required this.fromBase,
  }) : factor = 0;

  /// 显示名称，例如「千米」。
  final String label;

  /// 线性倍率；仿射单位为 0 且不参与计算。
  final double factor;

  /// 换算到基准单位；线性单位为 null。
  final double Function(double value)? toBase;

  /// 从基准单位换回；线性单位为 null。
  final double Function(double value)? fromBase;

  /// 数值换算到基准单位。
  double toBaseValue(double value) => toBase?.call(value) ?? value * factor;

  /// 基准单位换回本单位。
  double fromBaseValue(double base) => fromBase?.call(base) ?? base / factor;
}
// #endregion

// #region 温度换算函数
// 摄氏以 0℃ = 273.15K 为基准，华氏按 (℉−32)×5/9+273.15 折算。
/// 摄氏度换算到开尔文基准：加零点偏移，线性倍率为 1。
double _celsiusToKelvin(double value) => value + 273.15;
/// 开尔文基准换回摄氏度：减去零点偏移，用于结果输出。
double _kelvinToCelsius(double value) => value - 273.15;
// 先合并摄氏倍率，避免可表示的华氏输入在乘 5 的中间步骤溢出。
double _fahrenheitToKelvin(double value) => (value - 32) * (5 / 9) + 273.15;
// 先合并华氏倍率，只有最终超出 double 范围时才交由界面显示超限。
double _kelvinToFahrenheit(double value) => (value - 273.15) * (9 / 5) + 32;

// 油耗两个方向互为倒数：x 升/100公里 等价于 100/x 公里/升。
double _litersPer100KmToBase(double value) => 100 / value;
// #endregion

// #region 单位清单
// 各分类的单位列表，第一个即页面默认选中的单位（多数是常用基准单位）。
const Map<UnitCategory, List<UnitSpec>> _units = <UnitCategory, List<UnitSpec>>{
  UnitCategory.length: <UnitSpec>[
    UnitSpec.linear(label: '米', factor: 1),
    UnitSpec.linear(label: '毫米', factor: 0.001),
    UnitSpec.linear(label: '厘米', factor: 0.01),
    UnitSpec.linear(label: '千米', factor: 1000),
    UnitSpec.linear(label: '英寸', factor: 0.0254),
    UnitSpec.linear(label: '英尺', factor: 0.3048),
    UnitSpec.linear(label: '码', factor: 0.9144),
    UnitSpec.linear(label: '英里', factor: 1609.344),
    UnitSpec.linear(label: '里', factor: 500),
  ],
  UnitCategory.area: <UnitSpec>[
    UnitSpec.linear(label: '平方米', factor: 1),
    UnitSpec.linear(label: '平方厘米', factor: 0.0001),
    UnitSpec.linear(label: '平方千米', factor: 1000000),
    UnitSpec.linear(label: '公顷', factor: 10000),
    // 1 亩 = 666.666… 平方米，按 2000/3 精确表示。
    UnitSpec.linear(label: '亩', factor: 2000 / 3),
    UnitSpec.linear(label: '平方英尺', factor: 0.09290304),
  ],
  UnitCategory.mass: <UnitSpec>[
    UnitSpec.linear(label: '千克', factor: 1),
    UnitSpec.linear(label: '克', factor: 0.001),
    UnitSpec.linear(label: '吨', factor: 1000),
    UnitSpec.linear(label: '斤', factor: 0.5),
    UnitSpec.linear(label: '两', factor: 0.05),
    UnitSpec.linear(label: '磅', factor: 0.45359237),
    UnitSpec.linear(label: '盎司', factor: 0.028349523125),
  ],
  UnitCategory.volume: <UnitSpec>[
    UnitSpec.linear(label: '升', factor: 1),
    UnitSpec.linear(label: '毫升', factor: 0.001),
    UnitSpec.linear(label: '立方米', factor: 1000),
    // 美制加仑；英制加仑不同，这里不混列，避免用户选错。
    UnitSpec.linear(label: '加仑（美）', factor: 3.785411784),
  ],
  UnitCategory.temperature: <UnitSpec>[
    UnitSpec.affine(
      label: '摄氏度',
      toBase: _celsiusToKelvin,
      fromBase: _kelvinToCelsius,
    ),
    UnitSpec.affine(
      label: '华氏度',
      toBase: _fahrenheitToKelvin,
      fromBase: _kelvinToFahrenheit,
    ),
    UnitSpec.affine(label: '开尔文', toBase: _identity, fromBase: _identity),
  ],
  UnitCategory.storage: <UnitSpec>[
    UnitSpec.linear(label: '字节', factor: 1),
    UnitSpec.linear(label: 'KB', factor: 1024),
    UnitSpec.linear(label: 'MB', factor: 1024 * 1024),
    UnitSpec.linear(label: 'GB', factor: 1024 * 1024 * 1024),
    UnitSpec.linear(label: 'TB', factor: 1024 * 1024 * 1024 * 1024),
  ],
  UnitCategory.duration: <UnitSpec>[
    UnitSpec.linear(label: '秒', factor: 1),
    UnitSpec.linear(label: '分钟', factor: 60),
    UnitSpec.linear(label: '小时', factor: 3600),
    UnitSpec.linear(label: '天', factor: 86400),
    UnitSpec.linear(label: '周', factor: 604800),
  ],
  UnitCategory.speed: <UnitSpec>[
    UnitSpec.linear(label: '米/秒', factor: 1),
    UnitSpec.linear(label: '千米/小时', factor: 1 / 3.6),
    UnitSpec.linear(label: '英里/小时', factor: 0.44704),
    UnitSpec.linear(label: '节', factor: 1852 / 3600),
    UnitSpec.linear(label: '米/分钟', factor: 1 / 60),
    UnitSpec.linear(label: '英尺/秒', factor: 0.3048),
    // 马赫随温度和高度变化，这里固定采用海平面标准声速，避免结果随环境漂移。
    UnitSpec.linear(label: '马赫（海平面）', factor: 340.3),
  ],
  UnitCategory.energy: <UnitSpec>[
    UnitSpec.linear(label: '焦耳', factor: 1),
    UnitSpec.linear(label: '千焦', factor: 1000),
    // 营养学常用热化学卡：1 卡 = 4.184 焦耳。
    UnitSpec.linear(label: '卡路里', factor: 4.184),
    UnitSpec.linear(label: '千卡（大卡）', factor: 4184),
    UnitSpec.linear(label: '瓦时', factor: 3600),
    UnitSpec.linear(label: '千瓦时（度）', factor: 3600000),
    UnitSpec.linear(label: '电子伏特', factor: 1.602176634e-19),
    UnitSpec.linear(label: 'BTU', factor: 1055.05585262),
  ],
  UnitCategory.power: <UnitSpec>[
    UnitSpec.linear(label: '瓦', factor: 1),
    UnitSpec.linear(label: '千瓦', factor: 1000),
    UnitSpec.linear(label: '兆瓦', factor: 1000000),
    // 区分公制与英制马力，两者数值不同，不合并成一个含糊选项。
    UnitSpec.linear(label: '公制马力', factor: 735.49875),
    UnitSpec.linear(label: '英制马力', factor: 745.6998715822702),
    UnitSpec.linear(label: '卡/秒', factor: 4.184),
    UnitSpec.linear(label: 'BTU/小时', factor: 0.2930710701722222),
  ],
  UnitCategory.pressure: <UnitSpec>[
    UnitSpec.linear(label: '帕斯卡', factor: 1),
    UnitSpec.linear(label: '千帕', factor: 1000),
    UnitSpec.linear(label: '兆帕', factor: 1000000),
    UnitSpec.linear(label: '巴', factor: 100000),
    UnitSpec.linear(label: '毫巴', factor: 100),
    UnitSpec.linear(label: '标准大气压', factor: 101325),
    UnitSpec.linear(label: '毫米汞柱', factor: 133.322387415),
    UnitSpec.linear(label: '磅/平方英寸', factor: 6894.757293168),
    UnitSpec.linear(label: '公斤力/平方厘米', factor: 98066.5),
  ],
  UnitCategory.fuel: <UnitSpec>[
    // 升/100公里是倒数关系，用双向函数而不是负倍率，0 输入会如实得到无穷。
    UnitSpec.affine(
      label: '升/100公里',
      toBase: _litersPer100KmToBase,
      fromBase: _litersPer100KmToBase,
    ),
    UnitSpec.linear(label: '公里/升', factor: 1),
    // 美制加仑 3.785411784 升、英制加仑 4.54609 升，英里换算为 1.609344 公里。
    UnitSpec.linear(label: '英里/加仑（美）', factor: 1.609344 / 3.785411784),
    UnitSpec.linear(label: '英里/加仑（英）', factor: 1.609344 / 4.54609),
  ],
  UnitCategory.angle: <UnitSpec>[
    UnitSpec.linear(label: '度', factor: math.pi / 180),
    UnitSpec.linear(label: '弧度', factor: 1),
    UnitSpec.linear(label: '角分', factor: math.pi / 10800),
    UnitSpec.linear(label: '角秒', factor: math.pi / 648000),
    UnitSpec.linear(label: '百分度', factor: math.pi / 200),
    UnitSpec.linear(label: '转', factor: math.pi * 2),
  ],
  UnitCategory.force: <UnitSpec>[
    UnitSpec.linear(label: '牛顿', factor: 1),
    UnitSpec.linear(label: '千牛', factor: 1000),
    UnitSpec.linear(label: '千克力', factor: 9.80665),
    UnitSpec.linear(label: '磅力', factor: 4.4482216152605),
    UnitSpec.linear(label: '达因', factor: 0.00001),
  ],
  UnitCategory.frequency: <UnitSpec>[
    UnitSpec.linear(label: '赫兹', factor: 1),
    UnitSpec.linear(label: '千赫', factor: 1000),
    UnitSpec.linear(label: '兆赫', factor: 1000000),
    UnitSpec.linear(label: '吉赫', factor: 1000000000),
    UnitSpec.linear(label: '转/分钟', factor: 1 / 60),
  ],
  UnitCategory.dataRate: <UnitSpec>[
    UnitSpec.linear(label: '比特/秒', factor: 1),
    UnitSpec.linear(label: '千比特/秒', factor: 1000),
    UnitSpec.linear(label: '兆比特/秒', factor: 1000000),
    UnitSpec.linear(label: '吉比特/秒', factor: 1000000000),
    // 网络速率按十进制千字节计，与存储分区的 1024 进制分开标注。
    UnitSpec.linear(label: '千字节/秒', factor: 8000),
    UnitSpec.linear(label: '兆字节/秒', factor: 8000000),
  ],
};

// 开尔文本身就是基准单位，换算函数原样返回。
double _identity(double value) => value;
// #endregion

// #region 对外入口
/// 某个分类下的全部单位，顺序即页面下拉顺序。
List<UnitSpec> unitsOf(UnitCategory category) =>
    _units[category] ?? const <UnitSpec>[];

/// 在分类内把 [value] 从 [from] 换算成 [to]；索引越界时抛 [ArgumentError]。
double convertUnit({
  required UnitCategory category,
  required int from,
  required int to,
  required double value,
}) {
  final List<UnitSpec> units = unitsOf(category);
  // 分类切换后列表会变，过期下标必须拒绝，不能用另一分类的单位参与计算。
  if (from < 0 || from >= units.length || to < 0 || to >= units.length) {
    throw ArgumentError('单位索引越界：$from → $to');
  }
  // 同单位原样返回，避免温度往返舍入或超大数经基准单位溢出后失去原值。
  if (from == to) return value;
  final UnitSpec source = units[from];
  final UnitSpec target = units[to];
  // 线性换算先合并倍率，只让最终结果承受范围限制；例如大数 TB→GB 不必先转字节。
  if (source.toBase == null && target.fromBase == null) {
    return value * (source.factor / target.factor);
  }
  // 温度包含零点偏移，仍经开尔文基准双向换算，不能误用纯倍率公式。
  final double base = source.toBaseValue(value);
  return target.fromBaseValue(base);
}
// #endregion
