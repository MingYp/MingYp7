// ─────────────────────────────────────────────────────────────
// 职责：顺序阶段循环计时的纯值模型、阶段推进、总剩余计算与通道快照。
// 对外入口：CycleStage、CyclePlan、RunningCycle、cycleListFromMessage。
// 取舍：阶段时长只用整数秒，轮次与阶段数限制在可持久化范围；
//       推进只返回新不可变对象，不读时钟、数据库或平台，到期时刻由控制层传入；
//       总剩余按「本阶段剩余 + 本轮后段 + 后续整轮」精确累加，不做显示插值。
// ─────────────────────────────────────────────────────────────

import 'dart:convert';

// #region 阶段与计划
/// 一个阶段的不可变定义；名称仅用于展示，时长为已校验的正整数秒。
class CycleStage {
  /// 名称与秒数必须已由计划工厂校验，不允许单独构造未验证阶段。
  const CycleStage._(this.name, this.seconds);

  /// 阶段名称，trim 后非空，显示时不改写。
  final String name;

  /// 本阶段时长（秒），大于零且不超过计划允许上限。
  final int seconds;

  /// JSON 往返只用于持久化与通道快照，不绕过工厂的校验。
  Map<String, Object?> toJson() => <String, Object?>{
    'name': name,
    'seconds': seconds,
  };
}

/// 一份循环计划：若干阶段按顺序执行，完成一轮后再从第一阶段开始。
final class CyclePlan {
  const CyclePlan._(this.title, this.stages, this.rounds);

  /// 展示名称；工厂统一 trim，空名给稳定默认值。
  final String title;

  /// 正向有序阶段，至少一项且不可外部修改。
  final List<CycleStage> stages;

  /// 重复轮数，大于零。
  final int rounds;

  /// 单阶段最大允许秒数（10 天，不超出现有计时器整秒上限）。
  static const int maxStageSeconds = 10 * 24 * 60 * 60;

  /// 轮数上限，避免超大计划压垮展示与存储。
  static const int maxRounds = 999;

  /// 阶段数上限，防止一次循环塞入过多阶段。
  static const int maxStages = 12;

  /// 一轮总秒数，用 BigInt 逐项累加，避免多阶段长时长回绕。
  BigInt get roundSecondsBig => roundSecondsBigFor(stages);

  /// 整份计划总秒数，供展示计划规模，不代表实时剩余。
  BigInt get totalSecondsBig => roundSecondsBig * BigInt.from(rounds);

  /// 从原始输入构造已校验计划；坏输入明确抛错，不静默截断或补默认。
  factory CyclePlan.fromInput({
    required String title,
    required List<(String, int)> stages,
    required int rounds,
  }) {
    final String trimmed = title.trim();
    // 空名称用稳定默认文案，避免卡片上出现无法辨认的空白标题。
    final String finalName = trimmed.isEmpty ? '循环计时' : trimmed;
    // 阶段数必须在允许范围，既不能空也不能把编辑界面拉得过长。
    if (stages.isEmpty || stages.length > maxStages) {
      throw ArgumentError('阶段数需在 1～$maxStages 之间');
    }
    // 轮数上限同时保护存储与通知调度，不接受零或负数。
    if (rounds <= 0 || rounds > maxRounds) {
      throw ArgumentError('轮数需在 1～$maxRounds 之间');
    }
    final List<CycleStage> validated = <CycleStage>[];
    // 逐项校验，一项失败整份计划都不创建，不留下半份配置。
    for (final (String stageName, int seconds) in stages) {
      final String name = stageName.trim();
      if (name.isEmpty) throw ArgumentError('阶段名称不能为空');
      // 单段时长必须大于零且在本模块上限内，不允许负数或超长秒数进入计划。
      if (seconds <= 0 || seconds > maxStageSeconds) {
        throw ArgumentError('阶段“$name”的时长需在 1～$maxStageSeconds 秒之间');
      }
      validated.add(CycleStage._(name, seconds));
    }
    // 总秒数上限必须落在 Duration 可安全承载的范围，避免启动后无法安排结束时刻。
    final BigInt total = roundSecondsBigFor(validated) * BigInt.from(rounds);
    if (total >
        BigInt.from(maxStageSeconds) *
            BigInt.from(maxStages) *
            BigInt.from(maxRounds)) {
      throw ArgumentError('循环总时长超出可用范围');
    }
    return CyclePlan._(
      finalName,
      List<CycleStage>.unmodifiable(validated),
      rounds,
    );
  }

  /// 从通道/数据库 JSON 恢复，复用同一校验规则，坏记录不被静默夹取。
  factory CyclePlan.fromJson(Map<String, Object?> map) {
    final List<Object?> raw = map['stages'] as List<Object?>;
    return CyclePlan.fromInput(
      title: map['title'] as String,
      rounds: map['rounds'] as int,
      stages: raw.map((Object? row) {
        final Map<String, Object?> stage = (row as Map).cast<String, Object?>();
        return (stage['name'] as String, stage['seconds'] as int);
      }).toList(),
    );
  }

  /// 持久化与跨引擎传输共用形状，不含运行状态。
  Map<String, Object?> toJson() => <String, Object?>{
    'title': title,
    'rounds': rounds,
    'stages': stages.map((stage) => stage.toJson()).toList(),
  };
}

// 工厂校验用的阶段累加；不暴露给业务直接调用，避免绕过范围检查。
BigInt roundSecondsBigFor(List<CycleStage> stages) => stages.fold<BigInt>(
  BigInt.zero,
  (sum, stage) => sum + BigInt.from(stage.seconds),
);
// #endregion

// #region 运行中的循环会话
/// 一个正在运行或暂停的循环会话；只保存当前阶段位置与当前阶段截止时刻。
class RunningCycle {
  /// 构造只在已校验的计划与合法位置上进行，越界位置由解析工厂拒绝。
  const RunningCycle({
    required this.id,
    required this.plan,
    required this.currentRound,
    required this.currentStageIndex,
    required this.endsAt,
    this.pausedRemaining,
  });

  /// 数据库自增身份，也派生独立通知 id。
  final int id;

  /// 用户定义的阶段与轮次，不随运行过程改变。
  final CyclePlan plan;

  /// 当前第几轮，从 1 开始。
  final int currentRound;

  /// 当前轮中的第几个阶段，从 0 开始。
  final int currentStageIndex;

  /// 当前阶段的绝对结束时刻；暂停时保留为兼容记录，不用于扣时。
  final DateTime endsAt;

  /// 冻结的当前阶段剩余时长，非 null 表示暂停。
  final Duration? pausedRemaining;

  /// 是否暂停，不用过期截止时刻猜测状态。
  bool get isPaused => pausedRemaining != null;

  /// 当前阶段名称，位置越界时由解析工厂提前拒绝。
  String get currentStageName => plan.stages[currentStageIndex].name;

  /// 剩余轮数，包含当前正在进行的这一轮。
  int get remainingRounds => plan.rounds - currentRound + 1;

  /// 当前阶段剩余，暂停时为冻结值，运行按传入时刻计算且不为负。
  Duration remainingAt(DateTime now) {
    if (pausedRemaining != null) return pausedRemaining!;
    final Duration left = endsAt.difference(now);
    return left.isNegative ? Duration.zero : left;
  }

  /// 总剩余 = 当前阶段剩余 + 本轮后续阶段 + 后续整轮，不含已过去的阶段。
  Duration totalRemainingAt(DateTime now) {
    // 本轮尚未开始的阶段时长，逐项以秒累加。
    int seconds = 0;
    for (
      int index = currentStageIndex + 1;
      index < plan.stages.length;
      index++
    ) {
      seconds += plan.stages[index].seconds;
    }
    // 后续整轮按完整计划时长计算，BigInt 先算再收窄避免回绕。
    final BigInt laterRounds =
        plan.roundSecondsBig * BigInt.from(plan.rounds - currentRound);
    final BigInt totalMicros =
        BigInt.from(seconds) * BigInt.from(Duration.microsecondsPerSecond) +
        laterRounds * BigInt.from(Duration.microsecondsPerSecond) +
        BigInt.from(remainingAt(now).inMicroseconds);
    // 超出 int64 时不返回一个已经回绕的时长给界面。
    if (totalMicros > BigInt.parse('9223372036854775807')) {
      throw StateError('循环剩余时长超出现有计时器可用范围');
    }
    return Duration(microseconds: totalMicros.toInt());
  }

  /// 阶段到点后推进到下一阶段；最后一轮最后阶段完成返回 null。
  ///
  /// `now` 由控制层传入，下一阶段从这一刻开始，不沿用已过去的旧截止。
  RunningCycle? advanceAt(DateTime now) {
    // 暂停项不会自然到点，禁止推进。
    if (pausedRemaining != null) return null;
    final int nextStage = currentStageIndex + 1;
    // 本轮还有阶段：推进到同轮下一阶段。
    if (nextStage < plan.stages.length) {
      return RunningCycle(
        id: id,
        plan: plan,
        currentRound: currentRound,
        currentStageIndex: nextStage,
        endsAt: now.add(Duration(seconds: plan.stages[nextStage].seconds)),
      );
    }
    // 本轮结束但仍有轮次：重新从第一阶段开始新一轮。
    if (currentRound < plan.rounds) {
      return RunningCycle(
        id: id,
        plan: plan,
        currentRound: currentRound + 1,
        currentStageIndex: 0,
        endsAt: now.add(Duration(seconds: plan.stages.first.seconds)),
      );
    }
    // 所有轮次完成，由控制层删除会话并发完成提醒。
    return null;
  }

  /// 暂停当前阶段并冻结剩余；已到点的运行项不能被暂停复活。
  RunningCycle pauseAt(DateTime now) {
    if (!isPaused && !endsAt.isAfter(now)) {
      throw StateError('当前阶段已到点，不能暂停');
    }
    return RunningCycle(
      id: id,
      plan: plan,
      currentRound: currentRound,
      currentStageIndex: currentStageIndex,
      endsAt: endsAt,
      pausedRemaining: remainingAt(now),
    );
  }

  /// 从暂停处继续，以当前时刻加冻结剩余重建截止，不沿用旧截止。
  RunningCycle resumeAt(DateTime now) {
    final Duration? frozen = pausedRemaining;
    // 运行项不是继续命令的目标，原样返回不改变状态。
    if (frozen == null) return this;
    return RunningCycle(
      id: id,
      plan: plan,
      currentRound: currentRound,
      currentStageIndex: currentStageIndex,
      endsAt: now.add(frozen),
    );
  }

  /// 标准通道快照；原生只转发，不解释阶段或轮次业务。
  Map<String, Object?> toMessage() => <String, Object?>{
    'id': id,
    'plan': plan.toJson(),
    'currentRound': currentRound,
    'currentStageIndex': currentStageIndex,
    'endsAt': endsAt.millisecondsSinceEpoch,
    'pausedRemainingMs': pausedRemaining?.inMilliseconds,
  };

  /// 从通道快照恢复；计划字段必须是已解码 Map，损坏时明确失败。
  factory RunningCycle.fromMap(Map<String, Object?> map) {
    final Object? rawPlan = map['plan'];
    // 通道传结构化 plan，不传 JSON 字符串，避免同一字段两种解释。
    if (rawPlan is! Map) throw const FormatException('循环计划字段无效');
    return RunningCycle._fromPlan(
      map,
      CyclePlan.fromJson(rawPlan.cast<String, Object?>()),
    );
  }

  /// 从数据库行恢复；plan_json 由本模块写入，解码后复用同一位置校验。
  factory RunningCycle.fromDbRow(Map<String, Object?> row) {
    final Object? decoded = jsonDecode(row['plan_json'] as String);
    // 结构损坏时抛错，不把坏记录伪装成一个可运行的循环会话。
    if (decoded is! Map) throw const FormatException('循环计划记录无效');
    return RunningCycle._fromPlan(<String, Object?>{
      'id': row['id'],
      'currentRound': row['current_round'],
      'currentStageIndex': row['current_stage'],
      'endsAt': row['ends_at'],
      'pausedRemainingMs': row['remaining_ms'],
    }, CyclePlan.fromJson(decoded.cast<String, Object?>()));
  }

  // 计划与位置合并的共用构造，越界阶段会让界面指向不存在的名称。
  factory RunningCycle._fromPlan(Map<String, Object?> map, CyclePlan plan) {
    final int round = map['currentRound'] as int;
    final int stage = map['currentStageIndex'] as int;
    if (round <= 0 ||
        round > plan.rounds ||
        stage < 0 ||
        stage >= plan.stages.length) {
      throw const FormatException('循环阶段位置无效');
    }
    return RunningCycle(
      id: map['id'] as int,
      plan: plan,
      currentRound: round,
      currentStageIndex: stage,
      endsAt: DateTime.fromMillisecondsSinceEpoch(map['endsAt'] as int),
      pausedRemaining: map['pausedRemainingMs'] == null
          ? null
          : Duration(milliseconds: map['pausedRemainingMs'] as int),
    );
  }
}
// #endregion

// #region 消息解码
/// 从 MethodChannel 快照解析循环会话列表；坏数据不静默变成空列表。
List<RunningCycle> cycleListFromMessage(List<Object?> values) => values
    .map(
      (Object? row) =>
          RunningCycle.fromMap((row as Map).cast<String, Object?>()),
    )
    .toList(growable: false);
// #endregion
