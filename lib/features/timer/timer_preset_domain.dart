// ─────────────────────────────────────────────────────────────
// 文件：lib/features/timer/timer_preset_domain.dart
// 职责：倒计时定义的纯值对象、时分秒和名称验证，以及 start 的数值边界。
// 对外入口：CountdownDuration、TimerPreset、TimerPresetInput、TimerPresetRules、initialTimerPresets。
// 取舍：定义精确到整数秒；旧整数分钟只在 Dart 中无损换算，启动仍发送整数毫秒。
//       保存不依赖时钟；启动检查的当前时刻由调用方传入，本文件不读时钟或做 IO。
//       名称只 trim，不擅自合并大小写；时长可重复，同名由仓库事务再复核。
// ─────────────────────────────────────────────────────────────

// #region 单次倒计时与预设共用的时长
/// 已验证的整秒时长；不携带开始时刻，也不修改正在进行的计时。
final class CountdownDuration {
  const CountdownDuration._(this.totalSeconds);

  // 不过滤坏字符后再解析，防止粘贴负数或小数却悄悄开始了另一个时长。
  static final RegExp _digits = RegExp(r'^[0-9]+$');
  static final RegExp _leadingZeros = RegExp(r'^0+');

  /// 正整数秒，已检查可安全转为后台需要的毫秒及微秒。
  final int totalSeconds;

  /// 输入留空按 0，分、秒各自限制在 0～59，不把越界字段自动进位。
  factory CountdownDuration.parse({
    required String hoursText,
    required String minutesText,
    required String secondsText,
  }) {
    final BigInt hours = _parsePart(hoursText, '小时');
    final BigInt minutes = _parsePart(
      minutesText,
      '分钟',
      limit: Duration.minutesPerHour,
    );
    final BigInt seconds = _parsePart(
      secondsText,
      '秒',
      limit: Duration.secondsPerMinute,
    );
    // 在任意精度整数内合成，再判断技术范围，超长小时值不会回绕成短倒计时。
    return CountdownDuration._fromBigInt(
      hours * BigInt.from(Duration.secondsPerHour) +
          minutes * BigInt.from(Duration.secondsPerMinute) +
          seconds,
    );
  }

  /// 恢复新版预设的精确秒数；异常值不能被偷偷夹到有效范围内。
  factory CountdownDuration.fromTotalSeconds(int seconds) =>
      CountdownDuration._fromBigInt(BigInt.from(seconds));

  /// 恢复 v4 旧分钟时先检查原上界，整个允许区间均能精确换算。
  factory CountdownDuration.fromLegacyMinutes(int minutes) {
    if (minutes <= 0 || minutes > TimerPresetRules.maxMinutes) {
      throw const TimerPresetValidationException('旧预设分钟数超出现有计时器可用数值范围');
    }
    return CountdownDuration.fromTotalSeconds(
      minutes * Duration.secondsPerMinute,
    );
  }

  // 只有已在微秒上界内的正整数秒才能收窄为 VM int，后台还会检查实际结束时刻。
  factory CountdownDuration._fromBigInt(BigInt seconds) {
    if (seconds <= BigInt.zero) {
      throw const TimerPresetValidationException('倒计时时长必须大于零');
  }
  if (seconds > BigInt.from(TimerPresetRules.maxSeconds)) {
    // 秒数超出计时器上限时无法正确安排提醒，提前拒绝而不是写进预设后到点失效。
    throw const TimerPresetValidationException('倒计时时长超出现有计时器可用数值范围');
    }
    return CountdownDuration._(seconds.toInt());
  }

  // 先在 BigInt 内比较字段范围，极长文本也不会先溢出或变成合法小数值。
  static BigInt _parsePart(String text, String label, {int? limit}) {
    final String value = text.trim();
  if (value.isEmpty) return BigInt.zero;
  if (!_digits.hasMatch(value)) {
    // 输入只允许非负整数；小数与负号在这里就被拒绝，不给后续解析留歧义。
    throw TimerPresetValidationException('$label必须为非负整数');
    }
    // 先去前导零并按可用整数位数拒绝超长粘贴，不对无界数字做昂贵的大整数运算。
    final String significant = value.replaceFirst(_leadingZeros, '');
    if (significant.isEmpty) return BigInt.zero;
  if (significant.length > TimerPresetRules.maxSeconds.toString().length) {
    if (limit != null) {
      // 位数已经超过上限，直接判越界，避免对超长输入做昂贵的大整数解析。
      throw TimerPresetValidationException('$label必须在 0～${limit - 1} 之间');
      }
      throw const TimerPresetValidationException('倒计时时长超出现有计时器可用数值范围');
    }
  final BigInt part = BigInt.parse(significant);
  if (limit != null && part >= BigInt.from(limit)) {
    // 时/分/秒各自有上限（如分钟 < 60），超出后组合出来的时长不会有意义。
    throw TimerPresetValidationException('$label必须在 0～${limit - 1} 之间');
    }
    return part;
  }

  /// 编辑时回填完整小时数，不对旧预设做额外的小时上限或截断。
  int get hours => totalSeconds ~/ Duration.secondsPerHour;

  /// 小时之外的分钟分量，供旧整分钟预设也能精确拆回时分秒。
  int get minutes =>
      (totalSeconds ~/ Duration.secondsPerMinute) % Duration.minutesPerHour;

  /// 分钟之外的秒分量，用于编辑回填和秒级展示。
  int get seconds => totalSeconds % Duration.secondsPerMinute;

  /// 保留既有跨引擎 durationMs 协议；整秒已受更严格的微秒上界约束。
  int get milliseconds => totalSeconds * Duration.millisecondsPerSecond;

  /// 省略零分量，但绝不省略非零秒数；不以此标签替换用户命名的预设。
  String get label => <String>[
    if (hours != 0) '$hours 小时',
    if (minutes != 0) '$minutes 分钟',
    if (seconds != 0) '$seconds 秒',
  ].join(' ');
}
// #endregion

// #region 预设值与输入
/// 可管理的预设快照；稳定 id 同时确定创建顺序，修改不会重排。
class TimerPreset {
  /// 仓库读取后形成独立值，运行倒计时不持有此对象或其数据库外键。
  const TimerPreset({
    required this.id,
    required this.name,
    required this.duration,
  });

  /// SQLite 自增身份，不使用名称或时长作为身份。
  final int id;

  /// 已 trim 的展示名称，允许相同时长但不允许同名。
  final String name;

  /// 不论来自旧整分钟或新整秒，都是同一精确时长，不含运行状态。
  final CountdownDuration duration;

  /// 只有未写入新列的旧记录才回读分钟；异常值不回退成另一段时长。
  factory TimerPreset.fromMap(Map<String, Object?> map) {
    final int? seconds = map['duration_seconds'] as int?;
    return TimerPreset(
      id: map['id'] as int,
      name: TimerPresetRules.validateName(map['name'] as String),
      duration: seconds == null
          ? CountdownDuration.fromLegacyMinutes(map['minutes'] as int)
          : CountdownDuration.fromTotalSeconds(seconds),
    );
  }
}

/// 保存前已验证的不可变输入；仓库仍复核名称，冲突由事务与表约束处理。
class TimerPresetInput {
  const TimerPresetInput._({required this.name, required this.duration});

  /// 去除两端空白后的名称，持久化和唯一约束均使用这一值。
  final String name;

  /// 来自纯数值规则的正时长，不在保存时按当前时钟拒绝预设定义。
  final CountdownDuration duration;

  /// 把已验证时长与名称合为独立定义，避免 UI 或仓库弄出不同的命名规则。
  factory TimerPresetInput.fromValues({
    required String name,
    required CountdownDuration duration,
  }) => TimerPresetInput._(
    name: TimerPresetRules.validateName(name),
    duration: duration,
  );
}

/// 可直接展示的输入错误，不把平台异常或仓库错误混入纯规则。
class TimerPresetValidationException implements Exception {
  /// 保存具体中文原因，预设和单次自定义共用提示语义。
  const TimerPresetValidationException(this.message);

  /// 对用户说明为何不能保存或开始，而不是只显示无意义的异常类型。
  final String message;

  @override
  String toString() => message;
}
// #endregion

// #region 公用数值边界与名称规则
/// 使用现有控制器的数值承载边界；所有时刻显式传入，便于独立审阅。
class TimerPresetRules {
  TimerPresetRules._();

  // Android Dart VM int 为有符号 64 位；Duration 内部单位为微秒。
  static const int _maxDurationMicrosValue = 9223372036854775807;
  static final BigInt _maxDurationMicros = BigInt.from(_maxDurationMicrosValue);
  // DateTime 官方绝对微秒范围；不把这一技术范围误称为业务最大时长。
  static final BigInt _maxDateMicros = BigInt.parse('8640000000000000000');

  /// 保持 v4 预设表的原分钟上界，旧定义的有效范围不因秒输入而缩小。
  static const int maxMinutes =
      _maxDurationMicrosValue ~/ Duration.microsecondsPerMinute;

  /// 新列的正整数秒上界；与后台的 Duration 微秒上界一致。
  static const int maxSeconds =
      _maxDurationMicrosValue ~/ Duration.microsecondsPerSecond;

  /// 名称两端 trim 后必须非空，唯一性由读取数据库的事务负责。
  static String validateName(String text) {
    final String name = text.trim();
    if (name.isEmpty) {
      throw const TimerPresetValidationException('请输入预设名称');
    }
    return name;
  }

  /// UI 启动时复核 DateTime.add 的承载范围；最终检查仍由后台用实际时刻执行。
  /// 保存定义不读时钟，因为真正开始才确定这次运行的结束时刻。
  static void validateStartDuration({
    required int durationMs,
    required DateTime now,
  }) {
    final BigInt micros =
        BigInt.from(durationMs) *
  BigInt.from(Duration.microsecondsPerMillisecond);
  if (micros <= BigInt.zero || micros > _maxDurationMicros) {
    // 时长必须为正且不超可用上限，防止预设保存后在安排时才失败。
    throw const TimerPresetValidationException('倒计时时长超出现有计时器可用数值范围');
    }
  final BigInt endMicros = BigInt.from(now.microsecondsSinceEpoch) + micros;
  if (endMicros.abs() > _maxDateMicros) {
    // DateTime 可表示的时刻有界；结束时刻超界后无法转成合法时间对象。
    throw const TimerPresetValidationException('该时长的结束时刻超出现有计时器支持范围');
    }
  }
}
// #endregion

// #region 仅建表时使用的初始数据
/// 原八项快捷时长按原顺序作为种子；只供建表/迁移调用，不在页面空列表时补种。
const List<(int, String)> initialTimerPresets = <(int, String)>[
  (1, '1 分钟'),
  (3, '3 分钟'),
  (5, '5 分钟'),
  (10, '10 分钟'),
  (15, '15 分钟'),
  (25, '25 分钟（番茄）'),
  (45, '45 分钟'),
  (60, '1 小时'),
];
// #endregion
