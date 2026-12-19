// ─────────────────────────────────────────────────────────────
// 文件：lib/features/timer/timer_client.dart
// 职责：主 Flutter 界面到独立计时引擎的命令与只读状态订阅。
// 对外入口：TimerClient.instance；仅主应用引擎使用，不直接写计时数据库。
// 取舍：原生通道中继到同一个计时控制器；主页面显示按快照插值，不
//       以页面 Timer 累加秒数。切回应用重新取快照，权限设置回来不自动
//       启动窗口，用户需要再次点悬浮。启动、保存或权限失败传给页面提示。
//       秒表导出另请求后台只读 snapshot 并冻结，绝不输出本地显示插值。
// ─────────────────────────────────────────────────────────────

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'stopwatch_export_domain.dart';
import 'timer_domain.dart';

// #region 主引擎桥接
/// 主界面共享客户端，生命周期不依附某一次计时页导航。
class TimerClient extends ChangeNotifier with WidgetsBindingObserver {
  TimerClient._();
  static final TimerClient instance = TimerClient._();
  static const MethodChannel _platform = MethodChannel(
    'com.love.mingyp/timer_ui',
  );

  TimerViewState _state = TimerViewState();
  final Stopwatch _sinceSnapshot = Stopwatch();
  Future<void>? _attaching;
  bool _observing = false;

  /// 只读状态，控制权在独立后台引擎。
  TimerViewState get state => _state;

  /// 主页面时钟插值，单调计时不受手机日期调整影响。
  Duration get stopwatchElapsed =>
      _state.stopwatchElapsed +
      (_state.stopwatchRunning ? _sinceSnapshot.elapsed : Duration.zero);

  /// 由根导航处理回到计时页，小窗不持有主页面的 BuildContext。
  VoidCallback? onOpenTimer;
  bool _pendingOpen = false;

  /// 根页面注册通道而不启动后台引擎；第一次计时命令才按需创建引擎。
  Future<void> attach() =>
      _attaching ??= _attach().catchError((Object error, StackTrace stack) {
        _attaching = null;
        Error.throwWithStackTrace(error, stack);
      });

  /// 建立与计时引擎的通道，并登记状态变化回调。
  ///
  /// 只连接、不创建引擎：是否启动计时由用户操作决定，
  /// 仅仅打开页面不该拉起一个后台计时服务。
  Future<void> _attach() async {
    _platform.setMethodCallHandler((MethodCall call) async {
      switch (call.method) {
        case 'stateChanged':
          _accept((call.arguments as Map).cast<Object?, Object?>());
        case 'openTimer':
          _pendingOpen = true;
          deliverPendingNavigation();
      }
    });
    if (!_observing) {
      WidgetsBinding.instance.addObserver(this);
      _observing = true;
    }
    final Map<Object?, Object?>? response = await _platform
        .invokeMapMethod<Object?, Object?>('attach');
    if (response?['openTimer'] == true) _pendingOpen = true;
    deliverPendingNavigation();
  }

  /// 根 Navigator 首帧挂载后再导航，处理冷启动时小窗打开主应用的竞态。
  void deliverPendingNavigation() {
    if (!_pendingOpen || onOpenTimer == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_pendingOpen || onOpenTimer == null) return;
      _pendingOpen = false;
      onOpenTimer!();
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  /// 采纳一份来自引擎的计时状态快照。
  ///
  /// 刷新计时时钟后通知监听者：时钟用于判断「这份快照有多新」，
  /// 界面据此决定是否需要重新拉取。
  void _accept(Map<Object?, Object?> value) {
    _state = TimerViewState.fromMessage(value);
    _sinceSnapshot.reset();
    _sinceSnapshot.start();
    notifyListeners();
  }

  /// 任意操作都等真实后台应答；不会为追求立即反馈提前修改页面计时值。
  Future<TimerViewState> command(
    String operation, [
    Map<String, Object?> fields = const <String, Object?>{},
  ]) async {
    await attach();
    final Map<Object?, Object?>? result = await _platform
        .invokeMapMethod<Object?, Object?>('command', <String, Object?>{
          'op': operation,
          ...fields,
        });
    if (result == null) throw StateError('计时引擎未返回状态，请重试');
    _accept(result);
    return _state;
  }

  /// 导出前请求后台串行只读快照；复核真实暂停状态，不使用当前页面缓存或插值。
  Future<StopwatchExportSnapshot> snapshotForStopwatchExport() async {
    final TimerViewState snapshot = await command('snapshot');
    // 即便之后小窗继续/复位，此处返回的值也只代表此次应答时已暂停的会话。
    return StopwatchExportSnapshot.fromState(snapshot);
  }

  /// 没有系统悬浮权限时只打开授权页，返回 false；不绕过用户选择。
  Future<bool> ensureOverlayPermission() async {
    await attach();
    final bool permitted =
        await _platform.invokeMethod<bool>('canOverlay') ?? false;
    if (permitted) return true;
    await _platform.invokeMethod<void>('requestOverlayPermission');
    return false;
  }

  @override
  /// 回到前台时刷新一次状态，但只在确实有计时任务时才做。
  ///
  /// 判断条件是「有倒计时、秒表在跑、或悬浮窗可见」：
  /// 一个空页面回到前台不该为此创建后台引擎。
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 已经使用过计时才刷新；不因应用恢复就创建没有任务的后台引擎。
    if (state == AppLifecycleState.resumed &&
        (_state.timers.isNotEmpty ||
            _state.cycles.isNotEmpty ||
            _state.stopwatchRunning ||
            _state.overlayVisible)) {
      unawaited(
        command('state').catchError((Object error) {
          debugPrint('返回应用后计时同步失败，计时页可重试：$error');
          return _state;
        }),
      );
    }
  }
}
// #endregion
