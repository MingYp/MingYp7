// ─────────────────────────────────────────────────────────────
// 文件：lib/features/timer/timer_domain.dart
// 职责：计时/标记纯值、暂停与加时规则、跨引擎快照解析及时间格式化。
// 对外入口：RunningTimer、TimerMark、TimerViewState、remainingOf、formatDuration、
//       formatStopwatch、countdownWithExtraMinute。时间由调用方传入，不读时钟或数据库。
// 取舍：运行倒计时按绝对 endsAt 算剩余；暂停时按冻结剩余时长显示。
//       秒表的时钟由控制层使用单调 Stopwatch，避免手机校时影响累计值。
//       快照集合不可变，页面与悬浮端只展示同一计时状态，不各自推进业务。
// ─────────────────────────────────────────────────────────────

import 'timer_cycle_domain.dart';

// #region 纯计时对象
/// 倒计时快照；pausedRemaining 为 null 表示运行，其余表示已暂停。
class RunningTimer {
  const RunningTimer({
    required this.id,
    required this.title,
    required this.endsAt,
    this.pausedRemaining,
  });

  /// 持久化身份，同时派生独立通知 id，多个计时不再相互覆盖。
  final int id;

  /// 用户看到的计时名称，不因暂停或悬浮而改变。
  final String title;

  /// 运行状态的绝对结束时刻；暂停时仅保留为兼容记录，不用于扣时。
  final DateTime endsAt;

  /// 冻结的剩余时长，暂停不会继续减少；恢复时生成新的绝对结束时刻。
  final Duration? pausedRemaining;

  /// 区分运行与暂停，不通过已经过期的 endsAt 猜测状态。
  bool get isPaused => pausedRemaining != null;

  /// 返回调用时刻的剩余时间，便于页面、悬浮和到期清理使用一致规则。
  Duration remainingAt(DateTime now) =>
      pausedRemaining ?? remainingOf(endsAt: endsAt, now: now);

  /// 从本模块 SQLite 行恢复，旧版没有 remaining_ms 时自然保持运行状态。
  factory RunningTimer.fromMap(Map<String, Object?> map) => RunningTimer(
    id: map['id'] as int,
    title: (map['title'] as String?) ?? '计时器',
    endsAt: DateTime.fromMillisecondsSinceEpoch(map['ends_at'] as int),
    pausedRemaining: map['remaining_ms'] == null
        ? null
        : Duration(milliseconds: map['remaining_ms'] as int),
  );

  /// 原生通道只转发快照，不解释业务；两套 Flutter 界面用同一字段。
  Map<String, Object?> toMessage() => <String, Object?>{
    'id': id,
    'title': title,
    'endsAt': endsAt.millisecondsSinceEpoch,
    'pausedRemainingMs': pausedRemaining?.inMilliseconds,
  };

  /// 将标准通道解码值转成只读计时快照，不引入平台依赖。
  factory RunningTimer.fromMessage(Map<Object?, Object?> map) => RunningTimer(
    id: map['id'] as int,
    title: map['title'] as String,
    endsAt: DateTime.fromMillisecondsSinceEpoch(map['endsAt'] as int),
    pausedRemaining: map['pausedRemainingMs'] == null
        ? null
        : Duration(milliseconds: map['pausedRemainingMs'] as int),
  );
}

/// 会话内的一个计时读数标记，记录时刻和读数均由控制层明确传入。
/// 保留计时身份与名称快照，倒计时结束后仍能辨认标记属于哪次计时。
class TimerMark {
  const TimerMark({
    required this.id,
    required this.kind,
    required this.title,
    required this.reading,
    required this.recordedAt,
    this.timerId,
  });

  /// 会话内递增身份，列表更新时不因新标记插入而误复用其他条目的元素。
  final int id;

  /// countdown 为剩余读数，stopwatch 为累计读数，展示端不可混淆二者。
  final String kind;

  /// 标记所属倒计时；秒表没有数据库身份，保持 null。
  final int? timerId;

  /// 记录时的计时名称，结束或取消后不再依赖活动记录反查。
  final String title;

  /// 冻结读数，后续暂停、恢复或翻页不会改写已记录的值。
  final Duration reading;

  /// 实际记录的系统时刻，只用于显示，不参与推进秒表或倒计时。
  final DateTime recordedAt;

  /// 以标准通道支持的纯值转发，不把可变控制器传给另一引擎。
  Map<String, Object?> toMessage() => <String, Object?>{
    'id': id,
    'kind': kind,
    'timerId': timerId,
    'title': title,
    'readingMs': reading.inMilliseconds,
    'recordedAt': recordedAt.millisecondsSinceEpoch,
  };

  /// 主界面恢复不可变标记，与小窗显示同一份读数而非再次现算。
  factory TimerMark.fromMessage(Map<Object?, Object?> map) => TimerMark(
    id: map['id'] as int,
    kind: map['kind'] as String,
    timerId: map['timerId'] as int?,
    title: map['title'] as String,
    reading: Duration(milliseconds: map['readingMs'] as int),
    recordedAt: DateTime.fromMillisecondsSinceEpoch(map['recordedAt'] as int),
  );
}

/// 主页面读取的跨引擎快照，计时业务由独立引擎统一持有。
class TimerViewState {
  TimerViewState({
    List<RunningTimer> timers = const <RunningTimer>[],
    List<RunningCycle> cycles = const <RunningCycle>[],
    this.stopwatchElapsed = Duration.zero,
    this.stopwatchRunning = false,
    List<Duration> laps = const <Duration>[],
    List<TimerMark> marks = const <TimerMark>[],
    this.overlayVisible = false,
    this.overlayKind,
    this.overlayTimerId,
    this.warning,
  }) : timers = List<RunningTimer>.unmodifiable(timers),
       cycles = List<RunningCycle>.unmodifiable(cycles),
       laps = List<Duration>.unmodifiable(laps),
       marks = List<TimerMark>.unmodifiable(marks);

  /// 运行与暂停中的倒计时列表，到期的活动条目由控制层清理。
  final List<RunningTimer> timers;

  /// 顺序阶段循环会话；与单次倒计时分开显示，不互相抢占更新。
  final List<RunningCycle> cycles;

  /// 快照生成时的累计值，显示层可在其基础上插值但不修改业务状态。
  final Duration stopwatchElapsed;
  final bool stopwatchRunning;

  /// 倒序排列的累计计次值，沿用现有展示方式。
  final List<Duration> laps;

  /// 当前进程会话内的读数标记，最新在前；不添加数据库记录或永久日志。
  final List<TimerMark> marks;

  /// 真实原生窗口状态，不能仅因请求显示就认为窗口已出现。
  final bool overlayVisible;
  final String? overlayKind;
  final int? overlayTimerId;

  /// 提醒调度等次要错误；计时已经提交时必须如实提示而不误报整体失败。
  final String? warning;

  /// 根据标准 MethodChannel 返回的集合构造快照，保持解析无副作用。
  factory TimerViewState.fromMessage(Map<Object?, Object?> map) {
    final Map<Object?, Object?> stopwatch =
        (map['stopwatch'] as Map?)?.cast<Object?, Object?>() ??
        <Object?, Object?>{};
    final Map<Object?, Object?> overlay =
        (map['overlay'] as Map?)?.cast<Object?, Object?>() ??
        <Object?, Object?>{};
    return TimerViewState(
      timers: (map['timers'] as List? ?? <Object?>[])
          .map(
            (value) => RunningTimer.fromMessage(
              (value as Map).cast<Object?, Object?>(),
            ),
          )
          .toList(),
      // 旧引擎快照没有 cycles 字段时保持空列表，不破坏向后兼容。
      cycles: cycleListFromMessage(
        (map['cycles'] as List? ?? <Object?>[]).cast<Object?>(),
      ),
      stopwatchElapsed: Duration(
        milliseconds: stopwatch['elapsedMs'] as int? ?? 0,
      ),
      stopwatchRunning: stopwatch['running'] == true,
      laps: (stopwatch['lapsMs'] as List? ?? <Object?>[])
          .map((value) => Duration(milliseconds: value as int))
          .toList(),
      marks: (map['marks'] as List? ?? <Object?>[])
          .map(
            (value) =>
                TimerMark.fromMessage((value as Map).cast<Object?, Object?>()),
          )
          .toList(),
      overlayVisible: overlay['visible'] == true,
      overlayKind: overlay['kind'] as String?,
      overlayTimerId: overlay['timerId'] as int?,
      warning: map['warning'] as String?,
    );
  }
}
// #endregion

// #region 纯时间运算
/// 大字页和列表发同一条固定加时命令；后台不接收任意时长或界面计算的剩余时间。
const String addCountdownMinuteCommand = 'addCountdownMinute';

/// 返回同一项倒计时加一分钟后的值。运行时顺延截止，暂停时只改冻结的剩余时长。
/// 在加法之前用任意精度整数校验，结束过的活动记录不能被加时复活。
RunningTimer countdownWithExtraMinute(RunningTimer timer, DateTime now) {
  final BigInt extra = BigInt.from(Duration.microsecondsPerMinute);
  final BigInt maxDuration = BigInt.from(9223372036854775807);
  final BigInt maxDate = BigInt.from(8640000000000000000);
  final BigInt nowMicros = BigInt.from(now.microsecondsSinceEpoch);
  final Duration? frozen = timer.pausedRemaining;
  if (frozen != null) {
    final BigInt newRemaining = BigInt.from(frozen.inMicroseconds) + extra;
    if (newRemaining > maxDuration ||
        newRemaining <= BigInt.zero ||
        (nowMicros + newRemaining).abs() > maxDate) {
      throw StateError('加时后超出倒计时支持范围，未改变原时长');
    }
    return RunningTimer(
      id: timer.id,
      title: timer.title,
      endsAt: timer.endsAt,
      pausedRemaining: Duration(microseconds: newRemaining.toInt()),
    );
  }

  if (!timer.endsAt.isAfter(now)) {
    // 已到点的计时不能再加时，否则会「复活」一个应该结束的倒计时。
    throw StateError('倒计时已到点，不能再加时');
  }
  final BigInt newEnd =
      BigInt.from(timer.endsAt.microsecondsSinceEpoch) + extra;
  if (newEnd.abs() > maxDate || newEnd - nowMicros > maxDuration) {
    // 加时后的结束时刻必须在 DateTime 与计时器可表示范围内，否则拒绝且不改原值。
    throw StateError('加时后超出倒计时支持范围，未改变原结束时间');
  }
  return RunningTimer(
    id: timer.id,
    title: timer.title,
    endsAt: timer.endsAt.add(const Duration(minutes: 1)),
  );
}

/// 剩余时长按明确传入的时刻计算，到期不显示负数。
Duration remainingOf({required DateTime endsAt, required DateTime now}) {
  final Duration value = endsAt.difference(now);
  return value.isNegative ? Duration.zero : value;
}

/// 倒计时保留 m:ss / h:mm:ss 格式；运行时向上取秒，避免还剩半秒就显示零。
String formatDuration(Duration duration) {
  final int milliseconds = duration.isNegative ? 0 : duration.inMilliseconds;
  final int totalSeconds = (milliseconds + 999) ~/ 1000;
  final int hours = totalSeconds ~/ 3600;
  final int minutes = (totalSeconds ~/ 60) % 60;
  final String seconds = (totalSeconds % 60).toString().padLeft(2, '0');
  return hours > 0
      ? '$hours:${minutes.toString().padLeft(2, '0')}:$seconds'
      : '$minutes:$seconds';
}

/// 秒表显示百分秒；只负责格式化，不读取当前时间或操控跑表。
String formatStopwatch(Duration duration) {
  final Duration value = duration.isNegative ? Duration.zero : duration;
  final int minutes = value.inMinutes;
  final String seconds = (value.inSeconds % 60).toString().padLeft(2, '0');
  final String fraction = ((value.inMilliseconds % 1000) ~/ 10)
      .toString()
      .padLeft(2, '0');
  return minutes >= 60
      ? '${minutes ~/ 60}:${(minutes % 60).toString().padLeft(2, '0')}:$seconds.$fraction'
      : '$minutes:$seconds.$fraction';
}
// #endregion
