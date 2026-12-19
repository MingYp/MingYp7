// ─────────────────────────────────────────────────────────────
// 文件：lib/features/calc/calc_wage_domain.dart
// 职责：月薪、时薪、日薪三种计薪方式的工资估算，以及可保存的多份工作模型。
// 对外入口：WagePayMode、WageJob、WageResult、calculateWage。
// 取舍：加班基数按通行口径：月薪 ÷ 21.75 天 ÷ 8 小时，时薪直接作为小时基数，
//       日薪 ÷ 8 小时；所有倍率与补贴由用户填写，结果只是估算，不是法定结算依据。
// ─────────────────────────────────────────────────────────────

// #region 计薪方式
/// 计薪方式：决定基本工资怎么算以及加班小时基数从哪里来。
enum WagePayMode {
  /// 月薪制：底薪为月工资金额。
  monthly,

  /// 时薪制：按正常出勤小时数乘时薪。
  hourly,

  /// 日薪制：按出勤天数乘日薪。
  daily,
}

// 计薪方式的中文标签集中成表，避免在界面里散落同义的 switch 分支。
const Map<WagePayMode, String> _wagePayModeLabels = <WagePayMode, String>{
  WagePayMode.monthly: '月薪',
  WagePayMode.hourly: '时薪',
  WagePayMode.daily: '日薪',
};

/// 计薪方式的中文标签，页面下拉框直接使用。
extension WagePayModeLabel on WagePayMode {
  /// 返回「月薪 / 时薪 / 日薪」。
  String get label => _wagePayModeLabels[this] ?? '';
}
// #endregion

// #region 工作模型
// 月计薪天数 21.75 与日标准工时 8 是常用折算口径，集中定义避免各处硬编码不一致。
const double _paidDaysPerMonth = 21.75;
const double _hoursPerDay = 8;

/// 一份可保存的工作：工资输入全部按数值保存，界面再转成输入框文本。
class WageJob {
  /// 构造：所有输入项必填；[id] 为空表示尚未保存的新工作。
  const WageJob({
    this.id,
    required this.name,
    required this.mode,
    required this.baseAmount,
    required this.normalUnits,
    required this.weekdayOvertimeHours,
    required this.weekendOvertimeHours,
    required this.holidayOvertimeHours,
    required this.weekdayRate,
    required this.weekendRate,
    required this.holidayRate,
    required this.nightShifts,
    required this.nightAllowancePerShift,
    required this.fullAttendanceBonus,
    required this.fullAttendance,
    required this.insurance,
    required this.otherDeduction,
  });

  /// 数据库主键；为空表示这份工作尚未保存。
  final int? id;

  /// 工作名称，例如「工厂白班」，用于在列表中区分多份工作。
  final String name;

  /// 计薪方式。
  final WagePayMode mode;

  /// 底薪（月薪制）、时薪（时薪制）或日薪（日薪制）的金额，单位元。
  final double baseAmount;

  /// 正常出勤量：时薪制为正常出勤小时数，日薪制为出勤天数，月薪制忽略。
  final double normalUnits;

  /// 平时（工作日）加班小时数。
  final double weekdayOvertimeHours;

  /// 周末加班小时数。
  final double weekendOvertimeHours;

  /// 法定节假日加班小时数。
  final double holidayOvertimeHours;

  /// 平时加班倍率，默认 1.5。
  final double weekdayRate;

  /// 周末加班倍率，默认 2。
  final double weekendRate;

  /// 节假日加班倍率，默认 3。
  final double holidayRate;

  /// 夜班次数（或夜班天数），与每次补贴相乘。
  final double nightShifts;

  /// 每次夜班的补贴金额（元）。
  final double nightAllowancePerShift;

  /// 全勤奖金额（元）；未拿到全勤时不计入。
  final double fullAttendanceBonus;

  /// 是否拿到全勤奖。
  final bool fullAttendance;

  /// 五险一金个人缴纳部分（元），作为扣款。
  final double insurance;

  /// 其他扣款（元），如餐费、住宿费、迟到扣款。
  final double otherDeduction;

  /// 转成可写入 JSON 的映射；字段名与 [fromJson] 一一对应。
  Map<String, Object?> toJson() => <String, Object?>{
    'name': name,
    'mode': mode.name,
    'baseAmount': baseAmount,
    'normalUnits': normalUnits,
    'weekdayOvertimeHours': weekdayOvertimeHours,
    'weekendOvertimeHours': weekendOvertimeHours,
    'holidayOvertimeHours': holidayOvertimeHours,
    'weekdayRate': weekdayRate,
    'weekendRate': weekendRate,
    'holidayRate': holidayRate,
    'nightShifts': nightShifts,
    'nightAllowancePerShift': nightAllowancePerShift,
    'fullAttendanceBonus': fullAttendanceBonus,
    'fullAttendance': fullAttendance,
    'insurance': insurance,
    'otherDeduction': otherDeduction,
  };

  /// 从保存的 JSON 还原工作；字段缺失或类型不对时返回 null，不让坏数据变成零工资。
  static WageJob? fromJson(Object? source, {int? id}) {
    // 只有 JSON 对象才能按下标取值，其他类型一律视为损坏记录。
    if (source is! Map<String, Object?>) return null;
    final Object? nameValue = source['name'];
    final Object? modeValue = source['mode'];
    // 名称必须是非空字符串，否则无法在列表中辨认这份工作。
    if (nameValue is! String || nameValue.trim().isEmpty) return null;
    WagePayMode? mode;
    // 枚举按 name 匹配，不信任保存文件里的任意字符串。
    for (final WagePayMode candidate in WagePayMode.values) {
      // 找到同名枚举值就记下，保存值不在枚举中时保持 null。
      if (candidate.name == modeValue) mode = candidate;
    }
    // 无法识别的计薪方式说明记录损坏，整份拒绝而不是猜一个月薪制。
    if (mode == null) return null;
    final double? baseAmount = _readNumber(source['baseAmount']);
    final double? normalUnits = _readNumber(source['normalUnits']);
    final double? weekdayOvertimeHours = _readNumber(source['weekdayOvertimeHours']);
    final double? weekendOvertimeHours = _readNumber(source['weekendOvertimeHours']);
    final double? holidayOvertimeHours = _readNumber(source['holidayOvertimeHours']);
    final double? weekdayRate = _readNumber(source['weekdayRate']);
    final double? weekendRate = _readNumber(source['weekendRate']);
    final double? holidayRate = _readNumber(source['holidayRate']);
    final double? nightShifts = _readNumber(source['nightShifts']);
    final double? nightAllowancePerShift = _readNumber(source['nightAllowancePerShift']);
    final double? fullAttendanceBonus = _readNumber(source['fullAttendanceBonus']);
    final double? insurance = _readNumber(source['insurance']);
    final double? otherDeduction = _readNumber(source['otherDeduction']);
    final Object? fullAttendanceValue = source['fullAttendance'];
    // 所有数值字段缺一不可；任何一项缺失都说明记录不完整，整份拒绝。
    if (baseAmount == null ||
        normalUnits == null ||
        weekdayOvertimeHours == null ||
        weekendOvertimeHours == null ||
        holidayOvertimeHours == null ||
        weekdayRate == null ||
        weekendRate == null ||
        holidayRate == null ||
        nightShifts == null ||
        nightAllowancePerShift == null ||
        fullAttendanceBonus == null ||
        insurance == null ||
        otherDeduction == null) {
      return null;
    }
    return WageJob(
      id: id,
      name: nameValue.trim(),
      mode: mode,
      baseAmount: baseAmount,
      normalUnits: normalUnits,
      weekdayOvertimeHours: weekdayOvertimeHours,
      weekendOvertimeHours: weekendOvertimeHours,
      holidayOvertimeHours: holidayOvertimeHours,
      weekdayRate: weekdayRate,
      weekendRate: weekendRate,
      holidayRate: holidayRate,
      nightShifts: nightShifts,
      nightAllowancePerShift: nightAllowancePerShift,
      fullAttendanceBonus: fullAttendanceBonus,
      fullAttendance: fullAttendanceValue == true,
      insurance: insurance,
      otherDeduction: otherDeduction,
    );
  }

  /// 读出一个数值字段；只接受有限数字，其他类型返回 null 由调用方判损坏。
  static double? _readNumber(Object? value) {
    // int 与 double 都是合法 JSON 数字，转成 double 后还要排除 NaN/无穷。
    if (value is num && value.isFinite) return value.toDouble();
    return null;
  }

  /// 复制并替换主键：新增成功后用于把临时对象变成已保存身份。
  WageJob withId(int? value) => WageJob(
    id: value,
    name: name,
    mode: mode,
    baseAmount: baseAmount,
    normalUnits: normalUnits,
    weekdayOvertimeHours: weekdayOvertimeHours,
    weekendOvertimeHours: weekendOvertimeHours,
    holidayOvertimeHours: holidayOvertimeHours,
    weekdayRate: weekdayRate,
    weekendRate: weekendRate,
    holidayRate: holidayRate,
    nightShifts: nightShifts,
    nightAllowancePerShift: nightAllowancePerShift,
    fullAttendanceBonus: fullAttendanceBonus,
    fullAttendance: fullAttendance,
    insurance: insurance,
    otherDeduction: otherDeduction,
  );
}
// #endregion

// #region 计算结果
/// 工资估算结果：各分项与应发、扣除、实发。
class WageResult {
  /// 构造：所有分项在 [calculateWage] 内一次算出，页面只负责展示。
  const WageResult({
    required this.hourlyBase,
    required this.basePay,
    required this.weekdayOvertimePay,
    required this.weekendOvertimePay,
    required this.holidayOvertimePay,
    required this.nightAllowance,
    required this.attendanceBonus,
    required this.grossPay,
    required this.deductions,
    required this.netPay,
  });

  /// 加班小时基数（元/小时），月薪制按 21.75 天、每天 8 小时折算。
  final double hourlyBase;

  /// 基本工资（不含加班与补贴）。
  final double basePay;

  /// 平时加班费。
  final double weekdayOvertimePay;

  /// 周末加班费。
  final double weekendOvertimePay;

  /// 节假日加班费。
  final double holidayOvertimePay;

  /// 夜班补贴合计。
  final double nightAllowance;

  /// 全勤奖；未拿全勤时为 0。
  final double attendanceBonus;

  /// 应发合计 = 基本工资 + 三类加班费 + 夜班补贴 + 全勤奖。
  final double grossPay;

  /// 扣除合计 = 五险一金个人部分 + 其他扣款。
  final double deductions;

  /// 实发估算 = 应发合计 − 扣除合计，可能为负数。
  final double netPay;
}
// #endregion

// #region 计算
/// 按一份工作的全部输入估算当月工资，纯函数不读写任何存储。
WageResult calculateWage(WageJob job) {
  double hourlyBase;
  double basePay;
  // 三种计薪方式的基本工资与小时基数口径不同，分开算避免互相串用。
  switch (job.mode) {
    case WagePayMode.monthly:
      // 月薪制：底薪就是基本工资，加班基数按 21.75 天 × 8 小时折算。
      hourlyBase = job.baseAmount / _paidDaysPerMonth / _hoursPerDay;
      basePay = job.baseAmount;
    case WagePayMode.hourly:
      // 时薪制：基本工资 = 时薪 × 正常出勤小时数，时薪本身就是加班基数。
      hourlyBase = job.baseAmount;
      basePay = job.baseAmount * job.normalUnits;
    case WagePayMode.daily:
      // 日薪制：基本工资 = 日薪 × 出勤天数，小时基数按每天 8 小时折算。
      hourlyBase = job.baseAmount / _hoursPerDay;
      basePay = job.baseAmount * job.normalUnits;
  }
  final double weekdayOvertimePay =
      job.weekdayOvertimeHours * hourlyBase * job.weekdayRate;
  final double weekendOvertimePay =
      job.weekendOvertimeHours * hourlyBase * job.weekendRate;
  final double holidayOvertimePay =
      job.holidayOvertimeHours * hourlyBase * job.holidayRate;
  final double nightAllowance = job.nightShifts * job.nightAllowancePerShift;
  // 全勤奖只在用户确认拿到全勤时才计入，未勾选不发放。
  final double attendanceBonus = job.fullAttendance ? job.fullAttendanceBonus : 0;
  final double grossPay =
      basePay +
      weekdayOvertimePay +
      weekendOvertimePay +
      holidayOvertimePay +
      nightAllowance +
      attendanceBonus;
  final double deductions = job.insurance + job.otherDeduction;
  return WageResult(
    hourlyBase: hourlyBase,
    basePay: basePay,
    weekdayOvertimePay: weekdayOvertimePay,
    weekendOvertimePay: weekendOvertimePay,
    holidayOvertimePay: holidayOvertimePay,
    nightAllowance: nightAllowance,
    attendanceBonus: attendanceBonus,
    grossPay: grossPay,
    deductions: deductions,
    netPay: grossPay - deductions,
  );
}
// #endregion
