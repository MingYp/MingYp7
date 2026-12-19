// ─────────────────────────────────────────────────────────────
// 职责：倒计时列表与独立大字页的共享读数、大字页的用户操作。
// 对外入口：CountdownReadout、CountdownFocusPage。
// 取舍：界面用同一后台快照读取倒计时，不另起时钟、不写业务库或操控系统窗口；
//       本页局部刷新只重绘绝对截止时刻换算出的读数，返回不影响后台计时。
// ─────────────────────────────────────────────────────────────

import 'dart:async';

import 'package:flutter/material.dart';

import 'timer_client.dart';
import 'timer_domain.dart';

// #region 可读的时间与状态
/// 列表和大字页使用相同状态文案，在窄屏也保持完整时间而不是截断位数。
class CountdownReadout extends StatelessWidget {
  /// 读数时刻由页面注入，避免界面在同一帧用不同时间推导文案。
  const CountdownReadout({
    super.key,
    required this.timer,
    required this.now,
    this.large = false,
  });

  /// 后台发布的只读计时项。
  final RunningTimer timer;

  /// 当前渲染所用时刻，只用于显示，不发送回计时后台。
  final DateTime now;

  /// 大字页使用更大的字号，列表仍为操作按钮留出空间。
  final bool large;

  /// 倒计时读数：状态标签 + 大号剩余时间。
  ///
  /// 三种视觉状态：已暂停（灰）、即将到点（红）、计时中（主色），
  /// 让用户光看颜色就知道计时器现在处于什么状态。
  /// 数字使用等宽数字（tabularFigures），否则逐秒跳动时会左右抖。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme colors = theme.colorScheme;
    final Duration remaining = timer.remainingAt(now);
    // 未暂停且剩余不足 10 秒：进入「即将到点」，文字变红提醒。
    final bool ending =
        !timer.isPaused && remaining <= const Duration(seconds: 10);
    // 状态文案按优先级：暂停 > 到点 > 计时中。
    final String status = timer.isPaused
        ? '已暂停'
        : (remaining <= Duration.zero ? '已到点' : '计时中');
    final Color textColor = ending
        ? colors.error
        : (timer.isPaused ? colors.onSurfaceVariant : colors.primary);
    return Column(
      crossAxisAlignment: large
          ? CrossAxisAlignment.center
          : CrossAxisAlignment.start,
      children: <Widget>[
        // 顶部一行：标签「剩余时间」+ 状态徽章（图标与颜色跟随当前状态）。
        Wrap(
          spacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          alignment: large ? WrapAlignment.center : WrapAlignment.start,
          children: <Widget>[
            Text('剩余时间', style: theme.textTheme.labelLarge),
            // 状态徽章：暂停用暂停图标、否则用计时器图标；底色由状态色驱动。
            Chip(
              visualDensity: VisualDensity.compact,
              side: BorderSide.none,
              avatar: Icon(
                timer.isPaused ? Icons.pause : Icons.timer_outlined,
                size: 16,
                color: textColor,
              ),
              label: Text(status, style: TextStyle(color: textColor)),
            ),
          ],
        ),
        // 大号读数：等宽数字 + FittedBox 缩放，长时长不换行不溢出。
        FittedBox(
          fit: BoxFit.scaleDown,
          alignment: large ? Alignment.center : Alignment.centerLeft,
          child: Text(
            _countdownDigits(remaining),
            style:
                (large
                        ? theme.textTheme.displayLarge
                        : theme.textTheme.displaySmall)
                    ?.copyWith(
                      fontSize: large ? 88 : 42,
                      fontWeight: FontWeight.w700,
                      fontFeatures: const <FontFeature>[
                        FontFeature.tabularFigures(),
                      ],
                      color: textColor,
                    ),
          ),
        ),
        const SizedBox(height: 6),
        // 底部一行：暂停时解释「时间已冻结」，运行时给出结束时刻（跨日带日期）。
        Text(
          timer.isPaused
              ? '时间已冻结，继续后重新计算结束时刻'
              : _deadlineLabel(timer.endsAt, now),
          textAlign: large ? TextAlign.center : TextAlign.start,
        ),
      ],
    );
  }
}

// 沿用原显示精度，仅补齐分钟位使大字数字滚动时更稳定；长时长仍保留完整小时。
String _countdownDigits(Duration remaining) {
  final String time = formatDuration(remaining);
  return time.length == 4 ? '0$time' : time;
}

// 暂停项不调用这里；跨日时补真实日期，避免把明天的 07:00 误看成今天。
String _deadlineLabel(DateTime endsAt, DateTime now) {
  final DateTime local = endsAt.toLocal();
  final DateTime today = now.toLocal();
  String two(int value) => value.toString().padLeft(2, '0');
  final bool sameDay =
      local.year == today.year &&
      local.month == today.month &&
      local.day == today.day;
  final String day = sameDay
      ? '今天 '
      : '${local.year}-${two(local.month)}-${two(local.day)} ';
  return '结束于 $day${two(local.hour)}:${two(local.minute)}:${two(local.second)}';
}
// #endregion

// #region 单条计时的大字页
/// 在普通应用页面中打开指定倒计时，不占用原生悬浮窗或锁屏能力。
class CountdownFocusPage extends StatefulWidget {
  /// 用稳定 ID 跟踪后台同一项，名称快照只用于到点后的空白提示。
  const CountdownFocusPage({
    super.key,
    required this.timerId,
    required this.title,
  });

  /// 由活动列表传入的倒计时 ID。
  final int timerId;

  /// 计时项移除后也能让用户辨认刚刚看的内容。
  final String title;

  /// 创建大字页状态；显示刷新与操作状态都活在下面那个 State 里。
  @override
  State<CountdownFocusPage> createState() => _CountdownFocusPageState();
}

/// 倒计时大字页的状态：200ms 刷新一次读数，并把操作转给后台计时引擎。
///
/// 一个重要原则：**界面不自己改数字**。暂停、继续、加一分钟都发给后台，
/// 等后台确认成功后才刷新——不在本地先切状态，避免界面与引擎读数不一致。
class _CountdownFocusPageState extends State<CountdownFocusPage> {
  // 计时客户端与 200ms 显示刷新计时器。
  final TimerClient _client = TimerClient.instance;
  Timer? _displayTick;
  // 上次显示的数字串，用于「数字没变就不重绘」；以及一条提示与操作状态。
  String? _lastDigits;
  String? _message;
  bool _working = false;
  // 提示是否为警告样式（如提醒安排失败）。
  bool _alert = false;

  /// 按 ID 从客户端状态里取出当前这个倒计时；已被移除则返回 null。
  RunningTimer? get _timer => _client.state.timers
      .where((RunningTimer timer) => timer.id == widget.timerId)
      .firstOrNull;

  /// 首帧前挂上客户端监听，并开启 200ms 的显示刷新。
  ///
  /// 三重门禁让定时器几乎不做事：页面不可见、应用在后台、已暂停、或读数字没变，
  /// 都直接返回，不产生重绘也不读库。
  @override
  void initState() {
    super.initState();
    _client.addListener(_changed);
    // 仅在显示数字变了时刷新；已暂停、被覆盖或退到后台都不做动画或读库。
    _displayTick = Timer.periodic(const Duration(milliseconds: 200), (_) {
      if (!mounted ||
          ModalRoute.of(context)?.isCurrent != true ||
          WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
        return;
      }
      final RunningTimer? timer = _timer;
      if (timer == null || timer.isPaused) return;
      if (_countdownDigits(timer.remainingAt(DateTime.now())) != _lastDigits) {
        setState(() {});
      }
    });
  }

  /// 客户端状态变化时刷新界面。
  void _changed() {
    if (mounted) setState(() {});
  }

  /// 销毁时停掉显示刷新并摘监听。
  @override
  void dispose() {
    _displayTick?.cancel();
    _client.removeListener(_changed);
    super.dispose();
  }

  // 由后台返回成功后才反馈；等待期间使用按钮锁，不在 UI 先加秒或切换暂停。
  Future<void> _operate({required bool addMinute}) async {
    final RunningTimer? current = _timer;
    if (_working ||
        current == null ||
        (!current.isPaused &&
            current.remainingAt(DateTime.now()) <= Duration.zero)) {
      return;
    }
  // 操作前锁住按钮并清掉上次提示，避免连点发出两次命令。
  setState(() {
      _working = true;
      _message = null;
      _alert = false;
    });
    try {
      final TimerViewState state = await _client.command(
        addMinute
            ? addCountdownMinuteCommand
            : (current.isPaused ? 'resume' : 'pause'),
        <String, Object?>{'id': widget.timerId},
      );
      if (!mounted) return;
  // 命令返回后解锁并把警告/成功提示写回界面。
  setState(() {
        _alert = state.warning != null;
        _message = state.warning ?? (addMinute ? '已加 1 分钟' : null);
      });
    } catch (error) {
      if (!mounted) return;
  // 失败时同样要解锁，让用户还能重试或返回。
  setState(() {
        _alert = true;
        _message = '计时操作未完成：$error';
      });
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  /// 大字页布局：大号读数 + 暂停/继续与加一分钟按钮 + 一行提示。
  ///
  /// `canAct` 决定按钮是否可用：操作进行中、计时项已被移除、
  /// 或者已经到点（非暂停状态）时不允许再操作。
  @override
  Widget build(BuildContext context) {
    final RunningTimer? timer = _timer;
    final DateTime now = DateTime.now();
    _lastDigits = timer == null
        ? null
        : _countdownDigits(timer.remainingAt(now));
    final bool canAct =
        !_working &&
        timer != null &&
        (timer.isPaused || timer.remainingAt(now) > Duration.zero);
    return Scaffold(
      appBar: AppBar(title: const Text('倒计时大字模式')),
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            // 整页可滚动：横屏或大字号时按钮不会被截断。
            padding: const EdgeInsets.all(20),
            child: ConstrainedBox(
              // 内容最宽 560：平板/桌面窗口下不会把卡片拉成一条长横条。
              constraints: const BoxConstraints(maxWidth: 560),
              child: SizedBox(
                width: double.infinity,
                child: Card(
                  child: Padding(
                    padding: const EdgeInsets.all(20),
                    child: Column(
                      children: <Widget>[
                        // 标题：计时项还在就用它的当前标题，否则用进入时的快照名。
                        Text(
                          timer?.title ?? widget.title,
                          textAlign: TextAlign.center,
                          style: Theme.of(context).textTheme.headlineSmall,
                        ),
                        const SizedBox(height: 16),
                        // 计时项已被移除：只说明情况，不显示任何操作按钮。
                        if (timer == null)
                          const Text(
                            '这条倒计时已结束或取消。',
                            textAlign: TextAlign.center,
                          )
                        else ...<Widget>[
                          // 计时项还在：大号读数 + 两个操作按钮。
                          CountdownReadout(timer: timer, now: now, large: true),
                          const SizedBox(height: 20),
                          // 操作排：暂停/继续 与 加 1 分钟；都受 canAct 约束。
                          Wrap(
                            spacing: 12,
                            runSpacing: 8,
                            alignment: WrapAlignment.center,
                            children: <Widget>[
                              // 暂停/继续：按当前是否暂停决定图标与文案。
                              FilledButton.icon(
                                onPressed: canAct
                                    ? () =>
                                          unawaited(_operate(addMinute: false))
                                    : null,
                                style: FilledButton.styleFrom(
                                  minimumSize: const Size(124, 56),
                                ),
                                icon: Icon(
                                  timer.isPaused
                                      ? Icons.play_arrow
                                      : Icons.pause,
                                ),
                                label: Text(timer.isPaused ? '继续' : '暂停'),
                              ),
                              // 加 1 分钟：给正在跑的倒计时续时，只在未到点时可点。
                              OutlinedButton.icon(
                                onPressed: canAct
                                    ? () => unawaited(_operate(addMinute: true))
                                    : null,
                                style: OutlinedButton.styleFrom(
                                  minimumSize: const Size(124, 56),
                                ),
                                icon: const Icon(Icons.add),
                                label: const Text('加 1 分钟'),
                              ),
                            ],
                          ),
                        ],
                        // 操作反馈：警告用错误色，并以 liveRegion 告知读屏。
                        if (_message != null) ...<Widget>[
                          const SizedBox(height: 12),
                          Semantics(
                            liveRegion: true,
                            child: Text(
                              _message!,
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                color: _alert
                                    ? Theme.of(context).colorScheme.error
                                    : null,
                              ),
                            ),
                          ),
                        ],
                        const SizedBox(height: 12),
                        // 返回列表：明确告诉用户「返回不会停止计时」。
                        TextButton(
                          onPressed: () => Navigator.of(context).pop(),
                          child: Text(timer == null ? '返回列表' : '返回列表 · 不停止计时'),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
// #endregion
