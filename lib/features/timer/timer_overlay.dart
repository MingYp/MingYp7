// ─────────────────────────────────────────────────────────────
// 文件：lib/features/timer/timer_overlay.dart
// 职责：独立引擎启动与 Flutter 悬浮小窗界面；原生只托管透明窗口。
// 对外入口：runTimerService、TimerOverlayApp。主页面不会加载此引擎的第二份业务。
// 取舍：预留顶部28逻辑像素给原生拖动层，其余按钮完全由Flutter处理。
//       关闭只隐藏窗口；暂停、恢复、取消和复位均调用同一计时控制器。
//       小窗不是新的任务，应用与小窗不会各持一只不同步的秒表。
//       悬浮背景不绘制底色，透出桌面或其他应用；保留边框帮助辨认拖动范围，
//       全部文字加浅色轮廓，深浅壁纸都可读；仅影响悬浮小窗，不改变主应用
//       主题、时间读数或控制行为。
//       标记按钮只记录当前读数，小窗给出最近记录反馈，完整列表在主界面查看。
// ─────────────────────────────────────────────────────────────

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'timer_controller.dart';
import 'timer_domain.dart';

// 只给文字与图标加浅色轮廓，不给窗口填底色；深浅混合桌面上仍能看见读数。
const List<Shadow> _kContrastShadows = <Shadow>[
  Shadow(color: Colors.white, blurRadius: 2),
  Shadow(color: Colors.white, blurRadius: 4),
];

// #region 后台引擎入口
/// native 的 timerServiceMain 调用此入口，先安装通道再报告准备完毕。
Future<void> runTimerService() async {
  WidgetsFlutterBinding.ensureInitialized();
  final TimerController controller = TimerController();
  TimerController.platform.setMethodCallHandler((MethodCall call) async {
    switch (call.method) {
      // 计时命令交给同一控制器执行，悬浮窗与主应用共享状态。
      case 'command':
        return controller.command(
          (call.arguments as Map).cast<Object?, Object?>(),
        );
      // 原生通知可见性变化：同步悬浮窗的显示状态，不重排计时。
      case 'overlayChanged':
        await controller.overlayChanged(call.arguments == true);
        return null;
      default:
        throw MissingPluginException('未知后台计时方法：${call.method}');
    }
  });
  await controller.initialize();
  runApp(TimerOverlayApp(controller: controller));
  await TimerController.platform.invokeMethod<void>('ready');
}

/// 窗口内只运行计时小窗，不再次构建整个工具箱或初始化其他功能。
class TimerOverlayApp extends StatelessWidget {
  /// 构造：controller 是悬浮窗与主页共用的同一个计时控制器。
  const TimerOverlayApp({super.key, required this.controller});

  /// 同一引擎的业务控制器，生命周期长于任意窗口挂载。
  final TimerController controller;

  /// 悬浮窗专属的最小应用壳：只配一份主题，不加载工具箱其它模块。
  ///
  /// 两个刻意的设置：
  /// - 文字加轮廓阴影：透明小窗浮在壁纸上，纯色文字在浅色壁纸上会看不清；
  /// - 禁止系统字体缩放：大字号会把小窗的控制按钮挤掉。
  @override
  Widget build(BuildContext context) => MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: ThemeData(
      colorScheme: ColorScheme.fromSeed(seedColor: Colors.teal),
      // 保留按钮颜色，只为文字补轮廓，透明小窗不再因壁纸颜色而难以操作。
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          textStyle: const TextStyle(shadows: _kContrastShadows),
        ),
      ),
    ),
    // 系统大字体不能挤掉小窗控制按钮；主应用本身不禁用用户字体设置。
    builder: (context, child) => MediaQuery(
      data: MediaQuery.of(context).copyWith(textScaler: TextScaler.noScaling),
      child: child!,
    ),
    home: _OverlayBody(controller: controller),
  );
}
// #endregion

// #region 可控制悬浮界面
class _OverlayBody extends StatefulWidget {
  /// 构造：controller 提供计时状态与命令入口。
  const _OverlayBody({required this.controller});

  /// 与悬浮窗共用的计时控制器（生命周期长于窗口）。
  final TimerController controller;

  /// 创建悬浮内容状态；刷新计时器与操作状态都活在下面那个 State 里。
  @override
  State<_OverlayBody> createState() => _OverlayBodyState();
}

/// 悬浮窗内容的状态：定时刷新读数，并转发暂停/继续/停止等命令。
///
/// 刷新是分级限流的：窗口隐藏后完全不做高频重绘；
/// 秒表运行时每 50ms 刷一次（需要百分秒动画），其余情况每 20 拍（约 1 秒）一次。
class _OverlayBodyState extends State<_OverlayBody> {
  // 50ms 刷新计时器与拍数计数。
  Timer? _ticker;
  int _ticks = 0;
  // 操作中标志与错误提示。
  bool _busy = false;
  String? _error;

  /// 首帧前挂上控制器监听并开启刷新计时器。
  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_changed);
    _ticker = Timer.periodic(const Duration(milliseconds: 50), (_) {
      _ticks++;
      // 隐藏窗口后不做高频重绘；只给可见的活动秒表提供百分秒动画。
      if (!mounted || !widget.controller.overlayVisible) return;
      if ((widget.controller.overlayKind == 'stopwatch' &&
              widget.controller.stopwatchRunning) ||
          _ticks % 20 == 0) {
        setState(() {});
      }
    });
  }

  /// 控制器状态变化时刷新界面。
  void _changed() {
    if (mounted) setState(() {});
  }

  // 原生容器操作与业务都防连点；失败留在可见窗口，不默默忽略异常。
  Future<void> _perform(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action();
    } catch (error) {
      if (mounted) setState(() => _error = '操作失败：$error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 向控制器转发一条操作命令（如暂停/继续/停止），可附带计时器 ID。
  ///
  /// 用 map 里的条件键 `'id': ?id`：没有 ID 时不带这个字段，
  /// 避免把 `id: null` 传给一个要求整数的命令。
  Future<void> _command(String operation, [int? id]) => _perform(() async {
    await widget.controller.command(<String, Object?>{
      'op': operation,
      'id': ?id,
    });
  });

  /// 销毁时停掉刷新计时器并摘监听。
  ///
  /// **不销毁控制器**：窗口关了再重新悬浮，仍要看到同一个计时会话的读数。
  @override
  void dispose() {
    _ticker?.cancel();
    widget.controller.removeListener(_changed);
    // 窗口销毁不销毁业务控制器；再次悬浮仍显示同一会话读数。
    super.dispose();
  }

  /// 悬浮窗布局：标题 + 剩余时间/秒表读数 + 一排控制按钮。
  ///
  /// 高度小于 120 时直接不渲染：引擎可以先启动但还没有 FlutterView，
  /// 那时是个零尺寸的窗口，渲染固定高度的控件会溢出。
  @override
  Widget build(BuildContext context) {
    final TimerController controller = widget.controller;
    // 引擎可以先启动但尚无 FlutterView；零尺寸首帧不渲染固定高度控件。
    if (MediaQuery.sizeOf(context).height < 120) return const SizedBox.shrink();
    RunningTimer? selected;
    for (final RunningTimer timer in controller.timers) {
      if (timer.id == controller.overlayTimerId) selected = timer;
    }
    final RunningTimer? countdown = selected;
    final bool stopwatch = controller.overlayKind == 'stopwatch';
    final String title = stopwatch ? '秒表' : (countdown?.title ?? '倒计时已结束或取消');
    final TimerMark? latest = controller.latestMark(
      stopwatch ? 'stopwatch' : 'countdown',
      timerId: stopwatch ? null : controller.overlayTimerId,
    );
    // 显示最近已提交读数作为标记反馈，完整记录仍在主应用查看。
    final String markHint = latest == null
        ? '拖动小窗 · 关闭后计时仍继续'
        : '最近标记：${stopwatch ? formatStopwatch(latest.reading) : formatDuration(latest.reading)} · 拖动顶部移动';
    final String time = stopwatch
        ? formatStopwatch(controller.stopwatchElapsed)
        : formatDuration(
            countdown?.remainingAt(DateTime.now()) ?? Duration.zero,
          );
    return Material(
      color: Colors.transparent,
      child: Container(
        decoration: BoxDecoration(
          // 原生窗口与 Flutter Material 已透明，这里也不填底色才会真正透出背景。
          color: Colors.transparent,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(
            color: Theme.of(context).colorScheme.outlineVariant,
          ),
        ),
        child: Column(
          children: <Widget>[
            // 此区域没有按钮，原生28dp透明触摸层仅在这里拦截拖动，不挡下面的操作。
            SizedBox(
              height: 28,
              // 一行提示：错误（红）优先，其次警告，否则显示标记操作提示。
              child: Center(
                child: Text(
                  _error ??
                      (controller.warning == null
                          ? markHint
                          : '提醒不可用，请在应用中查看原因'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                    color: _error == null
                        ? Theme.of(context).colorScheme.outline
                        : Theme.of(context).colorScheme.error,
                    // 提示压在透明窗口上，补浅色轮廓保证深浅壁纸都可读。
                    shadows: _kContrastShadows,
                  ),
                ),
              ),
            ),
            // 顶栏：标题（可省略）+ 回应用 + 隐藏小窗。
            SizedBox(
              height: 36,
              child: Row(
                children: <Widget>[
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      title,
                      // 标题直接压在透明背景上，同样需要浅色轮廓。
                      style: const TextStyle(shadows: _kContrastShadows),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  // 回应用：通过平台通道把主应用调到前台。
                  IconButton(
                    tooltip: '回到计时页',
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints.tightFor(
                      width: 36,
                      height: 36,
                    ),
                    onPressed: _busy
                        ? null
                        : () => _perform(() async {
                            await TimerController.platform.invokeMethod<void>(
                              'openApp',
                            );
                          }),
                    icon: const Icon(
                      Icons.open_in_new,
                      size: 18,
                      shadows: _kContrastShadows,
                    ),
                  ),
                  // 隐藏小窗：只收窗口，计时继续跑（不是停止）。
                  IconButton(
                    tooltip: '隐藏小窗（计时继续）',
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints.tightFor(
                      width: 36,
                      height: 36,
                    ),
                    onPressed: _busy ? null : () => _command('hideOverlay'),
                    icon: const Icon(
                      Icons.close,
                      size: 20,
                      shadows: _kContrastShadows,
                    ),
                  ),
                  const SizedBox(width: 6),
                ],
              ),
            ),
            // 中间：大号时间读数，等宽数字 + 自适应缩放。
            Expanded(
              child: Center(
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    child: Text(
                      time,
                      style: const TextStyle(
                        fontSize: 32,
                        fontFeatures: <FontFeature>[
                          FontFeature.tabularFigures(),
                        ],
                        // 大号时间是最重要的读数，透明背景上必须有轮廓。
                        shadows: _kContrastShadows,
                      ),
                    ),
                  ),
                ),
              ),
            ),
            SizedBox(
              height: 44,
              // 底部控制行：标记 + 暂停/继续（或启动/复位）+ 取消。
              // 三种情况：秒表、倒计时、计时已停止，各自一组按钮。
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: <Widget>[
                  // 两种计时共享标记入口，提交期间禁用，不能重复插入同一次点击。
                  if (stopwatch || countdown != null)
                    TextButton(
                      onPressed:
                          _busy ||
                              (!stopwatch && countdown == null) ||
                              (stopwatch &&
                                  !controller.stopwatchRunning &&
                                  controller.stopwatchElapsed == Duration.zero)
                          ? null
                          : () => _command(
                              stopwatch ? 'markStopwatch' : 'markCountdown',
                              stopwatch ? null : countdown!.id,
                            ),
                      child: const Text('标记'),
                    ),
                  // 秒表：启动/暂停 与 复位。
                  if (stopwatch) ...<Widget>[
                    TextButton(
                      onPressed: _busy ? null : () => _command('swToggle'),
                      child: Text(controller.stopwatchRunning ? '暂停' : '启动'),
                    ),
                    TextButton(
                      onPressed: _busy ? null : () => _command('swReset'),
                      child: const Text('复位'),
                    ),
                  ] else if (countdown != null) ...<Widget>[
                    // 倒计时：继续/暂停（按当前状态决定文案）与 取消。
                    TextButton(
                      onPressed: _busy
                          ? null
                          : () => _command(
                              countdown.isPaused ? 'resume' : 'pause',
                              countdown.id,
                            ),
                      child: Text(countdown.isPaused ? '继续' : '暂停'),
                    ),
                    TextButton(
                      onPressed: _busy
                          ? null
                          : () => _command('cancel', countdown.id),
                      child: const Text('取消'),
                    ),
                  ] else
                    // 两者都没有：说明已停止，只提示可关闭或回应用。
                    const Text(
                      '计时已停止，可关闭或回到应用',
                      style: TextStyle(shadows: _kContrastShadows),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 4),
          ],
        ),
      ),
    );
  }
}
// #endregion
