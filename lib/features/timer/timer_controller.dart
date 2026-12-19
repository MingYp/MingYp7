// ─────────────────────────────────────────────────────────────
// 文件：lib/features/timer/timer_controller.dart
// 职责：独立 Flutter 引擎中的倒计时、顺序阶段循环、串行命令、通知与悬浮桥接。
// 对外入口：TimerController；主界面通过 TimerClient 发命令，小窗直接使用它。
// 取舍：页面退出不销毁本控制器，倒计时暂停落库，秒表由单调 Stopwatch
//       计时且仍只保存在本进程会话。原生不重复实现业务；到期和用户操作
//       排进同一队列，避免周期回调重入导致重复移除或覆盖刚启动的计时。
//       两端标记命令也进同一队列，冻结当时读数并统一发布；标记不落盘，
//       倒计时结束/取消仍保留会话内读数，秒表复位仅清空自己的标记。
//       start 在最终控制入口复核数值承载范围，避免绕过页面或跨引擎等待后溢出。
//       循环会话与倒计时共用队列：阶段到点在同一队列内推进，休眠跨多阶段时逐段跳过。
//       导出 snapshot 也排队，但只读取会话值，不顺带清到期项或触发通知/发布。
// ─────────────────────────────────────────────────────────────

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'timer_domain.dart'
    show TimerMark, addCountdownMinuteCommand, countdownWithExtraMinute;
import 'timer_cycle_domain.dart';
import 'timer_notifications.dart';
import 'timer_repository.dart';
import 'timer_history_repository.dart';

// #region 独立引擎控制器
/// 所有计时与悬浮操作共用此控制器，悬浮和主页面不各自创建秒表。
class TimerController extends ChangeNotifier {
  TimerController();

  /// 后台引擎专用通道，原生只负责容器、窗口权限和跨引擎转发。
  static const MethodChannel platform = MethodChannel(
    'com.love.mingyp/timer_backend',
  );

  List<RunningTimer> _timers = <RunningTimer>[];
  // 循环会话与倒计时分开保存，阶段到点只推进对应会话，不碰其他倒计时。
  List<RunningCycle> _cycles = <RunningCycle>[];
  final Stopwatch _stopwatch = Stopwatch();
  DateTime? _stopwatchStartedAt, _stopwatchSegmentStart;
  int? _stopwatchHistorySource;
  final List<Duration> _laps = <Duration>[];
  // 标记只在独立引擎会话内保存，不迁移数据库；旧倒计时结束不删历史读数。
  final List<TimerMark> _marks = <TimerMark>[];
  int _nextMarkId = 0;
  Future<void> _tail = Future<void>.value();
  Timer? _expiryTicker;
  bool _expiryQueued = false;
  String? _loadFailure;
  String? _warning;
  bool _overlayVisible = false;
  String? _overlayKind;
  int? _overlayTimerId;

  /// 供小窗读取，不向外暴露可修改列表。
  List<RunningTimer> get timers => List<RunningTimer>.unmodifiable(_timers);

  /// 供小窗/主页面读取循环快照，不暴露可变列表。
  List<RunningCycle> get cycles => List<RunningCycle>.unmodifiable(_cycles);
  Duration get stopwatchElapsed => _stopwatch.elapsed;
  bool get stopwatchRunning => _stopwatch.isRunning;
  bool get overlayVisible => _overlayVisible;
  String? get overlayKind => _overlayKind;
  int? get overlayTimerId => _overlayTimerId;
  String? get warning => _warning;

  /// 查找指定计时最近一次标记，小窗据此提示成功，不自行生成第二份记录。
  TimerMark? latestMark(String kind, {int? timerId}) {
    for (final TimerMark mark in _marks) {
      if (mark.kind == kind && mark.timerId == timerId) return mark;
    }
    return null;
  }

  /// 为主引擎生成快照；秒表值只在快照时读取，前端仅负责显示插值。
  Map<String, Object?> snapshot() => <String, Object?>{
    'timers': _timers.map((timer) => timer.toMessage()).toList(),
    'cycles': _cycles.map((cycle) => cycle.toMessage()).toList(),
    'marks': _marks.map((mark) => mark.toMessage()).toList(),
    'stopwatch': <String, Object?>{
      'elapsedMs': _stopwatch.elapsedMilliseconds,
      'running': _stopwatch.isRunning,
      'lapsMs': _laps.map((lap) => lap.inMilliseconds).toList(),
    },
    'overlay': <String, Object?>{
      'visible': _overlayVisible,
      'kind': _overlayKind,
      'timerId': _overlayTimerId,
    },
    'warning': _warning,
  };

  /// 初次读取失败也保留引擎与通道，主页面的重试可以再次打开数据库。
  Future<void> initialize() async {
    try {
      _timers = await TimerRepository.listRunning();
      _cycles = await TimerRepository.listCycles();
      _loadFailure = null;
      await _expire();
      try {
        await TimerNotifications.cancelLegacySchedule();
        for (final RunningTimer timer in _timers) {
          if (!timer.isPaused) await _schedule(timer);
        }
        for (final RunningCycle cycle in _cycles) {
          // 只恢复未暂停循环当前阶段的截止提醒，已完成会话已由 _expire 清理。
          if (!cycle.isPaused) await _scheduleCycle(cycle);
        }
      } catch (error) {
        _warning = '计时已恢复，但提醒初始化失败：$error';
      }
    } catch (error) {
      _loadFailure = '计时数据读取失败：$error';
      _warning = _loadFailure;
    }
    // 有活动到期记录才进队列；不以高频数据库读写驱动时间显示。
    _expiryTicker ??= Timer.periodic(const Duration(seconds: 1), (_) {
      if (_expiryQueued || !_hasExpired()) return;
      _expiryQueued = true;
      unawaited(
        _serialize(() async {
              await _expire();
              await _publish();
            })
            .catchError((Object error) {
              debugPrint('倒计时到期清理失败，下次节拍重试：$error');
            })
            .whenComplete(() => _expiryQueued = false),
      );
    });
  }

  // 每个异步操作只进入一次队列；失败不妨碍后续暂停、恢复或刷新。
  Future<T> _serialize<T>(Future<T> Function() action) {
    final Future<T> result = _tail.then((_) => action());
    _tail = result.then<void>(
      (_) {},
      onError: (Object error, StackTrace stack) {},
    );
    return result;
  }

  /// 接收主界面或小窗命令；只读快照也串行，保存、暂停、恢复及到期互不重入。
  Future<Map<String, Object?>> command(Map<Object?, Object?> message) =>
      _serialize(() async {
        final String? operation = message['op'] as String?;
        // 导出必须等待此前两端命令完成，但读取不能重载库、清到期项或改秒表状态。
        if (operation == 'snapshot') return snapshot();
        // 此前初始化失败才尝试重读，普通命令不反复重建数据库和通知。
        if (_loadFailure != null) {
          await initialize();
          // 重试仍失败就停止命令，避免空快照覆盖真实运行记录。
          if (_loadFailure != null) throw StateError(_loadFailure!);
        }
        // 明确操作前清除旧警告，让本次错误独立反馈，只读刷新仍保留原因。
        if (operation != 'state') _warning = null;
        await _expire();
        switch (operation) {
          // 只读状态命令复用当前快照，不新增计时会话或修改秒表。
          case 'state':
            break;
          // 启动先复核时长与结束时间可表示范围，再同事务创建活动记录和历史。
          case 'start':
            final int durationMs = message['durationMs'] as int;
            final DateTime now = DateTime.now();
            // 控制器是所有启动入口的最终兜底，不能依赖页面校验或它更早读到的时刻。
            // BigInt 先精确换算/相加，确认 Duration 与 DateTime 都可承载才构造并落库。
            final BigInt durationMicros =
                BigInt.from(durationMs) *
                BigInt.from(Duration.microsecondsPerMillisecond);
            if (durationMicros <= BigInt.zero) {
              // 零或负时长没有倒计时意义，直接拒绝而不是立即触发。
              throw ArgumentError('倒计时时长必须大于零');
            }
            if (durationMicros > BigInt.parse('9223372036854775807')) {
              // 微秒数要存进 int64，超限会在写库时溢出，提前拦住。
              throw ArgumentError('倒计时时长超出现有计时器可用数值范围');
            }
            final BigInt endMicros =
                BigInt.from(now.microsecondsSinceEpoch) + durationMicros;
            if (endMicros.abs() > BigInt.parse('8640000000000000000')) {
              // DateTime 能表示的时刻有上限；结束时刻超出后无法转成合法时间对象。
              throw ArgumentError('该时长的结束时刻超出现有计时器支持范围');
            }
            final RunningTimer timer = await TimerRepository.addRunning(
              (message['title'] as String).trim(),
              now.add(Duration(milliseconds: durationMs)),
            );
            _timers.add(timer);
            await _schedule(timer);
          // 暂停先撤当前提醒再保存剩余时长与实际片段，失败恢复原通知。
          case 'pause':
            final RunningTimer timer = _find(message['id'] as int);
            if (!timer.isPaused) {
              // 暂停：保留剩余时长并撤掉系统提醒，避免暂停后仍到点响铃。
              final RunningTimer paused = RunningTimer(
                id: timer.id,
                title: timer.title,
                endsAt: timer.endsAt,
                pausedRemaining: timer.remainingAt(DateTime.now()),
              );
              // 先取消这项提醒；取消失败时不伪装已暂停，以免暂停后仍响铃。
              await TimerNotifications.cancel(timerId: timer.id);
              // 活动暂停与历史同事务提交，任何写入失败都保留原运行状态。
              try {
                await TimerRepository.update(paused);
              } catch (_) {
                // 暂停未提交时补回原提醒并上抛，不能呈现已暂停却仍按原截止运行的假状态。
                await _schedule(timer);
                rethrow;
              }
              _replace(paused);
            }
          // 恢复按当前时刻重建结束时间，新片段起点不含中间暂停等待。
          case 'resume':
            final RunningTimer timer = _find(message['id'] as int);
            if (timer.isPaused) {
              // 继续：用「当前时刻 + 暂停时剩余」重算结束时刻，不沿用旧的结束时刻。
              final RunningTimer resumed = RunningTimer(
                id: timer.id,
                title: timer.title,
                endsAt: DateTime.now().add(timer.pausedRemaining!),
              );
              await TimerRepository.update(resumed);
              _replace(resumed);
              await _schedule(resumed);
            }
          // 加时复用原串行入口，不能在到期回调并发时误加另一项计时。
          case addCountdownMinuteCommand:
            // 加时与到期、暂停和悬浮端命令共用队列，不能依据主页面的旧读数直接改库。
            await _addCountdownMinute(message['id'] as int);
          // 取消先撤提醒再收尾历史，删除失败不能把活动从内存静默移除。
          case 'cancel':
            final RunningTimer timer = _find(message['id'] as int);
            await TimerNotifications.cancel(timerId: timer.id);
            try {
              // 先撤提醒再删记录；删库失败时把提醒补回去，避免「记录还在却不响」。
              await TimerRepository.removeRunning(timer.id);
            } catch (_) {
              // 取消写入失败保持原会话，并按原暂停状态决定是否补回提醒。
              // 原来确实运行才恢复通知，暂停项不应因取消失败突然开始响铃。
              if (!timer.isPaused) await _schedule(timer);
              rethrow;
            }
            _timers.removeWhere((item) => item.id == timer.id);
          // 循环启动交统一计划校验，界面不能直接构造未验证的运行阶段。
          case 'cycleStart':
            await _startCycle(message);
          // 循环暂停复用当前阶段和原提醒协议，历史只收真实已运行区间。
          case 'cyclePause':
            await _pauseCycle(message['id'] as int);
          // 循环恢复从当前时刻继续剩余时长，不把暂停期补入历史。
          case 'cycleResume':
            await _resumeCycle(message['id'] as int);
          // 跳过进入下一阶段并标记跳过次数，未运行的剩余时长不补满。
          case 'cycleSkip':
            await _skipCycle(message['id'] as int);
          // 循环取消保留已运行历史，完成与取消保持不同结果口径。
          case 'cycleCancel':
            await _cancelCycle(message['id'] as int);
          // 秒表切换使用单调累计读数，暂停保存与恢复起点都在同一命令队列内。
          case 'swToggle':
            // 暂停时保存单调读数增量，恢复只开始新区间，不把暂停时间加到统计。
            if (_stopwatch.isRunning) {
              _stopwatch.stop();
              // 暂停事实已经发生，历史写入失败仍要发布停止读数，不能让前端继续插值。
              try {
                await _recordStopwatch(finished: false);
              } catch (_) {
                // 原区间与单调读数保留，下一次恢复或复位必须先重试，不丢未保存片段。
                _warning = '秒表已暂停，但历史尚未保存；恢复或复位时会先重试，请勿强停应用';
              }
            } else {
              // 上次暂停落库失败时，先用原区间重试；成功后才允许覆盖区间起点。
              await _recordStopwatch(finished: false);
              // 首次运行分配本次引擎会话身份，旧秒表强停不会被自动复活。
              _stopwatchStartedAt ??= DateTime.now();
              _stopwatchHistorySource ??=
                  _stopwatchStartedAt!.microsecondsSinceEpoch;
              _stopwatchSegmentStart = DateTime.now();
              _stopwatch.start();
            }
          // 复位必须先存下历史再清空本次读数，写入失败保留可重试会话。
          case 'swReset':
            _stopwatch.stop();
            // 归档失败只暂停并反馈，不能清零唯一尚存的读数和日期区间。
            try {
              await _recordStopwatch(finished: true);
            } catch (_) {
              // 继续走统一发布，让两端都看见真实暂停状态，用户可重试复位。
              _warning = '秒表已暂停，历史归档未完成，读数已保留；请重试复位';
              break;
            }
            _stopwatch.reset();
            _stopwatchStartedAt = null;
            _stopwatchSegmentStart = null;
            _stopwatchHistorySource = null;
            _laps.clear();
            // 复位沿用原计次的清空语义，但不能删掉其他倒计时的标记。
            _marks.removeWhere((mark) => mark.kind == 'stopwatch');
          // 兼容旧计次命令但仅在运行时标记，暂停读数不制造重复计次。
          case 'swLap':
            // 兼容原计次命令，读数只取一次，计次与标记不会产生两个不同值。
            if (_stopwatch.isRunning) _markStopwatch();
          // 显式秒表标记复用原读数入口，主界面和悬浮窗不各记一份。
          case 'markStopwatch':
            _markStopwatch();
          // 倒计时标记冻结当时剩余量与身份，之后加时不回写历史标记。
          case 'markCountdown':
            final RunningTimer timer = _find(message['id'] as int);
            final DateTime now = DateTime.now();
            _marks.insert(
              0,
              TimerMark(
                id: ++_nextMarkId,
                kind: 'countdown',
                timerId: timer.id,
                title: timer.title,
                reading: timer.remainingAt(now),
                recordedAt: now,
              ),
            );
          // 悬浮倒计时仍按真实活动身份打开，不能用旧下标指向另一会话。
          case 'floatCountdown':
            final RunningTimer timer = _find(message['id'] as int);
            await _showOverlay(kind: 'countdown', timerId: timer.id);
          // 秒表悬浮继续使用唯一后台秒表，不创建第二个计时来源。
          case 'floatStopwatch':
            await _showOverlay(kind: 'stopwatch');
          // 隐藏悬浮窗只收起窗口，计时继续；窗口生命周期由原生侧管理。
          case 'hideOverlay':
            await platform.invokeMethod<void>('hideOverlay');
          // 未知命令明确拒绝，防止拼写错误被当作空操作成功返回。
          default:
            throw ArgumentError('未知计时操作：$operation');
        }
        _timers.sort((a, b) => a.endsAt.compareTo(b.endsAt));
        // 循环会话也按截止排序，界面顺序与到期检查保持一致。
        _cycles.sort((a, b) => a.endsAt.compareTo(b.endsAt));
        await _publish();
        return snapshot();
      });

  // 运行中先撤同一个通知，防止改了结束时间还提前提醒；写库失败则尝试恢复原调度。
  Future<void> _addCountdownMinute(int id) async {
    final RunningTimer original = _find(id);
    final RunningTimer updated = countdownWithExtraMinute(
      original,
      DateTime.now(),
    );
    if (original.isPaused) {
      // 暂停项没有待安排的通知，保持冻结，不因按钮操作自动恢复。
      await TimerRepository.update(updated);
      _replace(updated);
      return;
    }
    await TimerNotifications.cancel(timerId: id);
    try {
      await TimerRepository.update(updated);
    } catch (_) {
      // 数据没变；若仍未到期，按原截止时刻恢复这条提醒，不影响其他倒计时。
      if (original.endsAt.isAfter(DateTime.now())) await _schedule(original);
      rethrow;
    }
    _replace(updated);
    // 保存后即使系统拒绝重新调度，也应展示新时长和真实提醒错误，而非误报加时失败。
    await _schedule(updated, committedMessage: '已加 1 分钟');
  }

  /// 秒表用单调累计值去重入库；失败保留未清零读数，不能丢弃用户这一段历史。
  Future<void> _recordStopwatch({required bool finished}) async {
    // 从未启动或零读数不制造空历史，普通复位仍能正常清空界面。
    if (_stopwatchHistorySource == null || _stopwatch.elapsedMilliseconds <= 0)
      return;
    await TimerHistoryRepository.stopwatch(
      sourceId: _stopwatchHistorySource!,
      startedAt: _stopwatchStartedAt!,
      segmentStart: _stopwatchSegmentStart!,
      totalMs: _stopwatch.elapsedMilliseconds,
      finished: finished,
    );
  }

  // 循环会话的启动只在后台复核计划与结束时刻；界面传来的字符串不直接落库。
  Future<void> _startCycle(Map<Object?, Object?> message) async {
    final List<Object?> rawStages = message['stages'] as List<Object?>;
    final List<(String, int)> stages = rawStages.map((Object? row) {
      final Map<String, Object?> stage = (row as Map).cast<String, Object?>();
      return (stage['name'] as String, stage['seconds'] as int);
    }).toList();
    final CyclePlan plan = CyclePlan.fromInput(
      title: message['title'] as String,
      stages: stages,
      rounds: message['rounds'] as int,
    );
    final DateTime now = DateTime.now();
    final BigInt endMicros =
        BigInt.from(now.microsecondsSinceEpoch) +
        BigInt.from(plan.stages.first.seconds) *
            BigInt.from(Duration.microsecondsPerSecond);
    // 与单次倒计时一致，结束时刻必须能被 DateTime 表示。
    if (endMicros.abs() > BigInt.parse('8640000000000000000')) {
      throw ArgumentError('循环第一阶段结束时刻超出现有计时器支持范围');
    }
    final RunningCycle created = await TimerRepository.addCycle(
      RunningCycle(
        id: 0,
        plan: plan,
        currentRound: 1,
        currentStageIndex: 0,
        endsAt: now.add(Duration(seconds: plan.stages.first.seconds)),
      ),
    );
    _cycles.add(created);
    await _scheduleCycle(created);
  }

  // 暂停循环时撤销当前阶段提醒；失败保持原阶段继续，不掩盖未提交状态。
  Future<void> _pauseCycle(int id) async {
    final RunningCycle original = _findCycle(id);
    if (original.isPaused) return;
    final RunningCycle paused = original.pauseAt(DateTime.now());
    await TimerNotifications.cancelCycle(cycleId: id);
    // 写库失败时把原阶段的提醒补回去，避免用户以为还在计时却不会响铃。
    try {
      await TimerRepository.updateCycle(paused);
    } catch (_) {
      await _scheduleCycle(original);
      rethrow;
    }
    _replaceCycle(paused);
  }

  // 恢复用当前时刻重算截止，写库成功才恢复阶段提醒。
  Future<void> _resumeCycle(int id) async {
    final RunningCycle original = _findCycle(id);
    if (!original.isPaused) return;
    final RunningCycle resumed = original.resumeAt(DateTime.now());
    await TimerRepository.updateCycle(resumed);
    _replaceCycle(resumed);
    await _scheduleCycle(resumed);
  }

  // 手动跳过当前阶段：不等待到点，立即进入下一个阶段并重置提醒。
  Future<void> _skipCycle(int id) async {
    final RunningCycle original = _findCycle(id);
    final DateTime now = DateTime.now();
    // 暂停项的“下一阶段”也按当前时刻重建截止，但不自动恢复播放状态。
    final RunningCycle base = original.isPaused
        ? original.resumeAt(now)
        : original;
    final RunningCycle? next = base.advanceAt(now);
    await TimerNotifications.cancelCycle(cycleId: id);
    // 最后阶段被跳过时按跳过结束收尾，不能当作自然完成或补满剩余时长。
    if (next == null) {
      await _finishCycle(base, skipped: true);
      return;
    }
    final RunningCycle target = original.isPaused ? next.pauseAt(now) : next;
    // 阶段切换失败保持原阶段，运行项要恢复提醒；暂停项本就没有待响铃。
    try {
      await TimerRepository.updateCycle(target, skipped: true);
    } catch (_) {
      // 阶段推进失败保留原会话，必要时恢复原提醒供用户重试。
      // 原阶段运行才补回提醒，已暂停阶段继续保持静默。
      if (!original.isPaused) await _scheduleCycle(original);
      rethrow;
    }
    _replaceCycle(target);
    // 新阶段仅在原会话未暂停时安排通知，跳过不自动恢复暂停状态。
    if (!target.isPaused) await _scheduleCycle(target);
  }

  // 取消循环只删除本会话，不触碰普通倒计时或其他循环。
  Future<void> _cancelCycle(int id) async {
    _findCycle(id);
    await TimerNotifications.cancelCycle(cycleId: id);
    await TimerRepository.removeCycle(id);
    _cycles.removeWhere((cycle) => cycle.id == id);
  }

  // 完成全部轮次：发一次完成提醒后删除持久记录。
  Future<void> _finishCycle(RunningCycle cycle, {bool skipped = false}) async {
    await TimerNotifications.cancelCycle(cycleId: cycle.id);
    // 完成提醒与历史收尾分开反馈，系统拒绝提醒不否认实际运行片段已经结束。
    try {
      await TimerNotifications.showCycleNotice(
        cycleId: cycle.id,
        title: skipped ? '循环已结束' : '循环完成',
        body: skipped
            ? '${cycle.plan.title} · 已跳过最后阶段，按实际运行时长记录'
            : '${cycle.plan.title} · ${cycle.plan.rounds} 轮已全部完成',
      );
    } catch (error) {
      // 通知失败不改变已完成的事实，只保留警告告知用户。
      _warning = '循环已结束，但结束提醒发送失败：$error';
    }
    await TimerRepository.removeCycle(
      cycle.id,
      completed: !skipped,
      skipped: skipped,
    );
    _cycles.removeWhere((item) => item.id == cycle.id);
  }

  // 按 id 找循环会话，找不到时抛错，避免静默跳过一次明确操作。
  RunningCycle _findCycle(int id) => _cycles.firstWhere(
    (cycle) => cycle.id == id,
    orElse: () => throw StateError('循环计时已结束或取消'),
  );

  // 用新快照替换同身份循环；不存在时抛错，不假装推进成功。
  void _replaceCycle(RunningCycle cycle) {
    final int index = _cycles.indexWhere((item) => item.id == cycle.id);
    if (index < 0) throw StateError('循环计时已不存在');
    _cycles[index] = cycle;
  }

  // 为当前阶段安排唯一提醒；权限或系统失败不回滚已提交的循环状态。
  Future<void> _scheduleCycle(
    RunningCycle cycle, {
    String committedMessage = '循环计时已开始',
  }) async {
    try {
      if (!await TimerNotifications.notificationsAllowed()) {
        _warning = '未授予通知权限，循环仍继续，但阶段到点不会弹出提醒';
        return;
      }
      await TimerNotifications.scheduleCycleAt(
        cycle.endsAt,
        '${cycle.plan.title} · ${cycle.currentStageName}',
        cycleId: cycle.id,
      );
    } catch (error) {
      _warning = '$committedMessage，但阶段提醒调度失败：$error';
    }
  }

  // 已暂停的秒表也可标记有效读数；零读数未启动时不制造无意义空记录。
  void _markStopwatch() {
    final Duration reading = _stopwatch.elapsed;
    if (!_stopwatch.isRunning && reading == Duration.zero) {
      throw StateError('请先启动秒表再记录标记');
    }
    _laps.insert(0, reading);
    _marks.insert(
      0,
      TimerMark(
        id: ++_nextMarkId,
        kind: 'stopwatch',
        title: '秒表',
        reading: reading,
        recordedAt: DateTime.now(),
      ),
    );
  }

  // 切换显示对象后挂载；失败恢复旧目标，已有窗口不因一次失败跳到空白。
  Future<void> _showOverlay({required String kind, int? timerId}) async {
    final String? oldKind = _overlayKind;
    final int? oldId = _overlayTimerId;
    _overlayKind = kind;
    _overlayTimerId = timerId;
    notifyListeners();
    try {
      await platform.invokeMethod<void>('showOverlay');
    } catch (_) {
      _overlayKind = oldKind;
      _overlayTimerId = oldId;
      notifyListeners();
      rethrow;
    }
  }

  /// 原生窗口实际挂载、隐藏或被系统移除时回报；不根据意图猜可见状态。
  Future<void> overlayChanged(bool visible) async {
    _overlayVisible = visible;
    await _publish();
  }

  // 中继失败只影响界面同步，不能把已经落库的计时误报为未创建。
  Future<void> _publish() async {
    notifyListeners();
    try {
      await platform.invokeMethod<void>('publish', snapshot());
    } catch (error) {
      debugPrint('计时状态发布失败，主界面可刷新重读：$error');
    }
  }

  /// 按 ID 查找倒计时；找不到时抛出错，而不是返回 null 让调用方忽略。
  ///
  /// 这里用抛错是因为所有调用点都发生在「刚读到过这个计时器」之后，
  /// 找不到说明状态已经不一致，静默跳过会掩盖真问题。
  RunningTimer _find(int id) => _timers.firstWhere(
    (timer) => timer.id == id,
    orElse: () => throw StateError('倒计时已结束或被取消'),
  );

  /// 用新状态替换同 ID 的倒计时；不存在时抛错。
  void _replace(RunningTimer timer) {
    final int index = _timers.indexWhere((item) => item.id == timer.id);
    if (index < 0) throw StateError('倒计时已不存在');
    _timers[index] = timer;
  }

  /// 是否有任意一个未暂停且已经到点的倒计时或循环阶段。
  ///
  /// 用 `!now.isBefore(endsAt)` 精确到「等于也算到点」，
  /// 避免正好在那一毫秒上被判成还没到。
  bool _hasExpired() {
    final DateTime now = DateTime.now();
    final bool timerExpired = _timers.any(
      (timer) => !timer.isPaused && !now.isBefore(timer.endsAt),
    );
    // 暂停的循环不会自然到点，不因冻结的旧截止反复触发推进。
    if (timerExpired) return true;
    return _cycles.any(
      (cycle) => !cycle.isPaused && !now.isBefore(cycle.endsAt),
    );
  }

  // 到期只清普通记录，循环则逐阶段推进；保留已送达提醒，暂停项不参与判断。
  Future<void> _expire() async {
    final DateTime now = DateTime.now();
    final List<RunningTimer> expired = _timers
        .where((timer) => !timer.isPaused && !now.isBefore(timer.endsAt))
        .toList();
    // 到点项逐个移除，一项失败不挡住其它项；内存与库同步清理。
    for (final RunningTimer timer in expired) {
      await TimerRepository.removeRunning(timer.id, completed: true);
      _timers.removeWhere((item) => item.id == timer.id);
    }
    // 循环阶段可能跨过多个已过去的区间（如息屏很久），逐段推进直到追上当前时刻。
    for (final RunningCycle cycle in List<RunningCycle>.of(_cycles)) {
      // 暂停项由用户手动继续，不自动跳转阶段。
      if (cycle.isPaused || cycle.endsAt.isAfter(now)) continue;
      await _advanceExpiredCycle(cycle, now);
    }
  }

  // 单个循环会话的阶段追赶：先撤当前阶段提醒，再循环推进到未过期的阶段。
  Future<void> _advanceExpiredCycle(RunningCycle original, DateTime now) async {
    await TimerNotifications.cancelCycle(cycleId: original.id);
    RunningCycle current = original;
    // 每次推进都以传入的同一 now 为基准，避免循环内重复读时钟导致位置漂移。
    while (!current.isPaused && !current.endsAt.isAfter(now)) {
      final RunningCycle? next = current.advanceAt(now);
      if (next == null) {
        // 所有轮次完成，删除会话并发出一次完成提醒。
        await _finishCycle(current);
        return;
      }
      current = next;
    }
    // 追上当前时刻后落库并重新安排当前阶段的提醒。
    await TimerRepository.updateCycle(current);
    _replaceCycle(current);
    await _scheduleCycle(current, committedMessage: '阶段已切换');
    // 阶段结束只提示一次，不随追赶过的每一段重复响铃。
    try {
      await TimerNotifications.showCycleNotice(
        cycleId: current.id,
        title: '阶段结束',
        body:
            '${current.plan.title} · 进入第 ${current.currentRound} 轮 ${current.currentStageName}',
      );
    } catch (error) {
      // 通知失败不改变已经推进的阶段状态，只记录警告供界面展示。
      _warning = '阶段已切换，但提醒发送失败：$error';
    }
  }

  // 通知不可用不回滚已提交倒计时；两端展示明确警告，不声称一定会响铃。
  Future<void> _schedule(
    RunningTimer timer, {
    String committedMessage = '计时已开始',
  }) async {
    try {
      if (!await TimerNotifications.notificationsAllowed()) {
        _warning = '未授予通知权限，计时仍继续，但到点不会弹出提醒';
        return;
      }
      await TimerNotifications.scheduleAt(
        timer.endsAt,
        timer.title,
        timerId: timer.id,
      );
    } catch (error) {
      _warning = '$committedMessage，但到点提醒调度失败：$error';
    }
  }

  /// 销毁时停掉到期检查计时器。
  ///
  /// **只在引擎结束时调用**：主页离开不会走到这里，
  /// 计时器由独立后台引擎持有，不随页面销毁而停止。
  @override
  void dispose() {
    // 仅引擎结束时释放；主页面离开不会调用这里。
    _expiryTicker?.cancel();
    super.dispose();
  }
}
// #endregion
