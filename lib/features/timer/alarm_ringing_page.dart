// ─────────────────────────────────────────────────────────────
// 职责：响铃时的全屏 Flutter 内容，列出全部当前响铃并统一停止/稍后。
// 对外入口：AlarmRingingPage，由根路由 /alarm-ring 与原生锁屏适配承载。
// 取舍：不调用第三方唤醒插件，不实现铃声/振动；这些由原生系统层负责。
//       冷启动等加载后才判断空列表；完整响铃帧与原生保护层握手，返回
//       先检查锁屏，再撤销窗口展示能力，不把其他私密工具暴露在锁屏上。
// ─────────────────────────────────────────────────────────────

import 'dart:async';

import 'package:flutter/material.dart';

import 'alarm_controller.dart';
import 'alarm_domain.dart';
import 'alarm_platform.dart';

// #region 响铃路由生命周期与动作
/// 展示当前响铃集合，停止与稍后 10 分钟都作用于全部当前项。
class AlarmRingingPage extends StatefulWidget {
  /// 创建锁屏内容页；窗口锁屏属性由原生入口负责，不在 Flutter 重复设置。
  const AlarmRingingPage({super.key});

  /// 创建响铃页状态；握手、加载与退出状态都活在下面那个 State 里。
  @override
  State<AlarmRingingPage> createState() => _AlarmRingingPageState();
}

/// 闹钟响铃页的状态：展示正在响的闹钟，并把「完整帧已绘制」告知原生。
///
/// 这个页面最特殊的地方是**与原生锁屏窗口的握手**：
/// 原生先用一层黑色保护层盖住锁屏（避免内容未绘制时露出桌面），
/// 只有等 Flutter 真正画出一帧完整、未被遮挡的界面后，
/// 才通知原生撤掉保护层。所以这里有一整套 ready/可见性状态机。
class _AlarmRingingPageState extends State<AlarmRingingPage>
    with WidgetsBindingObserver {
  // 闹钟业务控制器与每秒刷新剩余时间的计时器。
  final AlarmController _controller = AlarmController.instance;
  Timer? _displayTimer;
  // 加载、动作、退出排队与待重载标记。
  bool _loading = false;
  bool _acting = false;
  bool _exitQueued = false;
  bool _reloadWhenReady = false;
  // 三类错误分开：加载失败、动作失败、窗口握手失败。
  String? _loadError;
  String? _actionError;
  String? _viewError;

  // 返回与响铃动作分锁；只有系统保护撤销后才放行一次真正的 Navigator pop。
  bool _leaving = false;
  bool _allowPop = false;

  // 路由动画和可见性共同决定 ready；配置变化后不能沿用旧帧的原生确认。
  ModalRoute<dynamic>? _route;
  Animation<double>? _routeAnimation;
  Animation<double>? _secondaryAnimation;
  bool _viewReady = false;
  bool _readyQueued = false;
  bool _readyInFlight = false;
  bool _readyFailed = false;
  bool _hiddenRequested = false;
  // 可见性代次与串行队列：保证「隐藏/显示」请求按顺序落地。
  int _visibilityGeneration = 0;
  Future<void> _visibilityTail = Future<void>.value();

  /// 首帧前注册监听与每秒刷新，并立刻加载响铃数据。
  ///
  /// 每秒刷新只重绘「剩余响铃上限」，真实超时由业务/原生层通知，
  /// 页面不自己猜测什么时候该停——否则会与原生状态不一致。
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _controller.addListener(_changed);
    // 每秒只重绘剩余响铃上限；真实超时终止由业务/原生层通知，不在页面猜测。
    _displayTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      // 页面不可见时不刷新，省掉无意义的重绘。
      if (!mounted || ModalRoute.of(context)?.isCurrent != true) return;
      setState(() {});
      _scheduleEmptyExit();
    });
    unawaited(_load(initialize: true));
  }

  /// 依赖变化时重新绑定路由动画监听，并作废旧的就绪状态。
  ///
  /// 配置变化（如旋转、字体缩放）会重建 MediaQuery，
  /// 旧的那一帧已经不能代表新窗口，必须让新完整帧重新告知原生。
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final ModalRoute<dynamic>? route = ModalRoute.of(context);
    // 路由对象变了才重挂监听，避免每次依赖变化都重复添加。
    if (_route != route) {
      _removeRouteListeners();
      _route = route;
      _routeAnimation = route?.animation;
      _secondaryAnimation = route?.secondaryAnimation;
      _routeAnimation?.addStatusListener(_animationChanged);
      _secondaryAnimation?.addStatusListener(_animationChanged);
      _secondaryAnimation?.addListener(_visibilityChanged);
    }
    // MediaQuery/路由依赖更新可能来自配置重建，必须让新完整帧再次告知原生。
    _invalidateViewReady();
    _synchronizeViewVisibility();
  }

  /// 屏幕尺寸/方向变化：作旧就绪状态并重新排一次通知。
  @override
  void didChangeMetrics() {
    if (!mounted) return;
    setState(_invalidateViewReady);
    _scheduleViewReady();
  }

  /// 应用回到前台：Activity 恢复可能重建黑色保护层，所以要重新握手。
  ///
  /// 如果此时还有加载或业务动作在进行，标记「就绪后再重载」，
  /// 而不是并发发起第二次加载。
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed || !mounted) return;
    // Activity 恢复可能重新建立黑色保护层，旧 ready 不能代表新窗口已经绘制。
    setState(_invalidateViewReady);
    _scheduleViewReady();
    if (_loading || _controller.busy) {
      _reloadWhenReady = true;
      return;
    }
    unawaited(_load());
  }

  /// 闹钟业务状态变化：作旧就绪、重新握手，并处理待重载与自动退出。
  void _changed() {
    if (!mounted) return;
    // 原生配置重建后的 ringingChanged 也经过此处；仅业务事件触发新帧握手。
    setState(_invalidateViewReady);
    _scheduleViewReady();
    if (_reloadWhenReady && !_loading && !_controller.busy) {
      _reloadWhenReady = false;
      unawaited(_load());
    }
    _scheduleEmptyExit();
  }

  // #region 完整帧与锁屏窗口握手
  /// 作废当前「已就绪」判定，并递增可见性代次。
  ///
  /// 代次一变，此前排队的通知在真正执行时就会发现自己过期，
  /// 不会用旧的可见性结论去撤保护层。
  void _invalidateViewReady() {
    _viewReady = false;
    _readyFailed = false;
    _visibilityGeneration++;
  }

  /// 路由动画状态变化时重新同步可见性。
  void _animationChanged(AnimationStatus status) =>
      _synchronizeViewVisibility();

  /// 次级动画（被其它路由覆盖）变化时重新同步可见性。
  void _visibilityChanged() => _synchronizeViewVisibility();

  // 只有当前不被覆盖的完整入场页可移除保护层，动画半程仍保留原生黑盖。
  bool get _canShowCompleteFrame =>
      mounted &&
      !_leaving &&
      _route?.isCurrent == true &&
      (_routeAnimation == null ||
          _routeAnimation!.status == AnimationStatus.completed) &&
      (_secondaryAnimation == null ||
          _secondaryAnimation!.status == AnimationStatus.dismissed);

  /// 根据「是否被覆盖」决定请求显示还是隐藏锁屏窗口能力。
  ///
  /// 被别的路由盖住时必须撤销锁屏窗口能力：
  /// 否则用户切到别的私密工具时，它的界面会被当成响铃内容显示在锁屏上。
  void _synchronizeViewVisibility() {
    if (!mounted) return;
    // 当前路由不是最前，或次级动画已经推开，都算「被覆盖」。
    final bool covered =
        _route?.isCurrent != true || (_secondaryAnimation?.value ?? 0) > 0;
    if (covered) {
      // 其他路由盖上来时撤销锁屏窗口能力，不能把私密工具当成响铃内容继续展示。
      if (!_hiddenRequested) {
        unawaited(
          _hideView().catchError((Object error, StackTrace stack) {
            if (mounted) setState(() => _viewError = '锁屏页面隐藏未完成：$error');
            debugPrint('响铃页覆盖时撤销锁屏展示失败：$error');
          }),
        );
      }
      return;
    }
    _scheduleViewReady();
  }

  /// 安排一次「帧后告知原生可以撤保护层」。
  ///
  /// 一堆前置条件都是为了同一个目标：**只在真正完整的入场帧上撤保护层**。
  /// 已被覆盖、已经就绪、已经排队/在途、已经失败，都不该再发。
  /// 帧后还会用代次复核一遍：这一帧期间若又发生配置变化，
  /// 就等更新的那一帧，绝不用旧帧去撤。
  void _scheduleViewReady() {
    // 任一条不满足就直接不发，避免重复或错误的握手。
    if (!_canShowCompleteFrame ||
        _viewReady ||
        _readyQueued ||
        _readyInFlight ||
        _readyFailed) {
      return;
    }
    _readyQueued = true;
    final int generation = _visibilityGeneration;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _readyQueued = false;
      // 帧后重新判断：这一帧画完时页面可能已经不可见或已失败。
      if (!_canShowCompleteFrame || _readyFailed) return;
      // 代次不符说明期间又变了，改排下一次。
      if (generation != _visibilityGeneration) {
        // 当前帧期间又发生配置/状态变化，等待更新后的完整帧而不是交付旧帧。
        _scheduleViewReady();
        return;
      }
      unawaited(_announceViewReady(generation));
    });
    // 主动请求一次视觉更新：没有它，纯状态变化可能不会触发新帧。
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  // 串行发送可见性协议，避免慢 ready 在 hidden/dispose 之后反过来打开锁屏。
  /// 把「显示/隐藏」请求串行化。
  ///
  /// 为什么必须串行：两个请求都是异步的原生调用，
  /// 若「隐藏」先发但「就绪」后到，慢的那个会把保护层又撤掉，
  /// 表现为「锁屏上突然露出内容」。队列保证后发的生效。
  Future<void> _serializeVisibility(Future<void> Function() operation) {
    final Future<void> result = _visibilityTail.then((_) => operation());
    // 队尾吞掉异常，避免一次失败让后续所有请求都卡住。
    _visibilityTail = result.catchError((Object _, StackTrace _) {});
    return result;
  }

  /// 告知原生「这一帧已完整绘制」，可以撤掉锁屏保护层。
  ///
  /// 发送前后都要复核状态：发之前确认仍可显示，
  /// 发之后确认这期间没有被隐藏或换代，才把 `_viewReady` 置真。
  Future<void> _announceViewReady(int generation) async {
    // 已有一次在途或当前不可显示，就不再重复发送。
    if (_readyInFlight || !_canShowCompleteFrame) return;
    _readyInFlight = true;
    _hiddenRequested = false;
    try {
      await _serializeVisibility(() async {
        // 排队期间可能已经隐藏或换代，这时不能再去撤保护层。
        if (!_canShowCompleteFrame || generation != _visibilityGeneration) {
          return;
        }
        await AlarmPlatform.ringingViewReady();
        // 原生确认后仍要复核，期间变了就不能标记为已就绪。
        if (_canShowCompleteFrame && generation == _visibilityGeneration) {
          _viewReady = true;
        }
      });
    } catch (error) {
      // 握手失败要显示出来：用户会看到一层黑盖，需要知道原因并可重试。
      if (mounted) {
        setState(() {
          _readyFailed = true;
          _viewError = '锁屏页面准备未完成：$error';
        });
      }
    } finally {
      _readyInFlight = false;
      // 本次等待期间可能再次重建，仅在成功且仍可见时安排下一份有效帧。
      // 失败则不自动重排，避免对着一个持续失败的原生接口死循环。
      if (mounted && !_readyFailed) _scheduleViewReady();
    }
  }

  /// 请求原生隐藏锁屏展示（页面被别的路由覆盖时调用）。
  ///
  /// 先换代并清掉就绪状态，再排队发送：这样在途的「就绪」请求
  /// 即使后到也会因为代次不符而放弃。
  Future<void> _hideView() {
    _visibilityGeneration++;
    _viewReady = false;
    _hiddenRequested = true;
    return _serializeVisibility(AlarmPlatform.ringingViewHidden);
  }

  /// 摘掉路由动画上的三个监听；路由对象被替换或页面销毁时调用。
  void _removeRouteListeners() {
    _routeAnimation?.removeStatusListener(_animationChanged);
    _secondaryAnimation?.removeStatusListener(_animationChanged);
    _secondaryAnimation?.removeListener(_visibilityChanged);
  }
  // #endregion

  // 根入口也会 initialize；这里幂等调用以支持通知冷启动与失败后的重试。
  /// 加载响铃状态。
  ///
  /// `initialize: true` 表示冷启动要完整初始化（含通道建立）；
  /// 否则只做一次轻量重读，不重复请求通知、精确闹钟或全屏权限。
  /// 两种路径都是幂等的，可以安全地在任何需要的时候调用。
  Future<void> _load({bool initialize = false}) async {
    if (!mounted || _loading) return;
    setState(() {
      _loading = true;
      _loadError = null;
      // 重新读取是一次明确重试，系统能力也按新完整帧重试，旧错误不阻塞恢复。
      _actionError = null;
      _viewError = null;
      _invalidateViewReady();
    });
    try {
      if (initialize || !_controller.loaded) {
        await _controller.initialize();
      } else {
        // 恢复只重读状态和重排，不主动请求通知、精确或全屏权限。
        await _controller.reload();
      }
    } catch (error) {
      if (mounted) setState(() => _loadError = '响铃状态加载失败：$error');
  } finally {
    if (mounted) {
      // 页面还在才结束加载态；期间若有待补的重载且控制器已空闲，就在这里补上。
      setState(() => _loading = false);
        if (_reloadWhenReady && !_controller.busy) {
          _reloadWhenReady = false;
          unawaited(_load());
        }
        _scheduleEmptyExit();
      }
    }
  }

  // 空列表必须已经可靠加载且没有未读错误；异步返回途中也用同一条件复核。
  bool get _emptyStateCanExit =>
      _controller.loaded &&
      !_loading &&
      !_acting &&
      !_controller.busy &&
      _loadError == null &&
      _actionError == null &&
      _viewError == null &&
      _controller.error == null &&
      _controller.warning == null &&
      _controller.ringing.isEmpty;

  // post-frame 二次核对路由；自动退出和手动返回都先完成系统 hidden，不能直接 pop。
  void _scheduleEmptyExit() {
    if (!mounted || _exitQueued || _leaving || !_emptyStateCanExit) return;
    _exitQueued = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _exitQueued = false;
      if (!mounted ||
          _leaving ||
          !_emptyStateCanExit ||
          _route?.isCurrent != true) {
        return;
      }
      if (Navigator.of(context).canPop()) unawaited(_leave(onlyIfEmpty: true));
      // 冷启动若本页就是首路由，仍保留空状态与明确返回按钮，不偷偷建立导航栈。
    });
  }

  // 互斥两种动作，控制器对按下时的全部当前响铃操作，页面不逐项发命令。
  Future<void> _operate({required bool snooze}) async {
    if (_acting ||
        _leaving ||
        _loading ||
        _controller.busy ||
        _controller.ringing.isEmpty) {
      return;
  }
  // 执行停止/稍后前先锁定按钮并清掉旧错误，避免连点产生两次写入。
  setState(() {
    _acting = true;
      _actionError = null;
      // 停止/稍后后重新判断能否退场，旧的锁屏拒绝返回提示不能阻塞空页退出。
      _viewError = null;
    });
    try {
      if (snooze) {
        await _controller.snoozeRinging();
      } else {
        await _controller.stopRinging();
      }
      if (!mounted) return;
      final String? warning = _controller.warning;
      if (warning != null) {
        // 保留系统安排异常让用户读到，不能自动返回后掩盖“稍后”同步失败。
        setState(() => _actionError = warning);
      }
    } catch (error) {
      // 操作失败保留在当前页并显示原因；响铃仍在继续，用户可以重试。
      if (mounted) {
        setState(() => _actionError = '${snooze ? '稍后提醒' : '停止响铃'}未完成：$error');
      }
    } finally {
      // 无论成败都要解锁；空列表时顺带安排自动退场。
      if (mounted) {
        setState(() => _acting = false);
        _scheduleEmptyExit();
      }
    }
  }

  // Back、按钮与空状态共用唯一异步出口；锁屏检查失败绝不展示下层私密工具。
  Future<void> _leave({bool onlyIfEmpty = false}) async {
    if (!mounted || _acting || _leaving || _route?.isCurrent != true) return;
    if (onlyIfEmpty && !_emptyStateCanExit) return;
    // 真正开始离场：锁定退出流程并清掉旧错误，防止重复触发退出握手。
    setState(() {
      _leaving = true;
      _viewError = null;
    });
    bool departed = false;
    try {
      final bool canLeave = await AlarmPlatform.canLeaveRinging();
      if (!mounted || _route?.isCurrent != true) return;
      if (!canLeave) {
        const String message = '锁屏时请先停止/稍后或解锁再返回';
        setState(() => _viewError = message);
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text(message)));
        return;
      }
      if (onlyIfEmpty && !_emptyStateCanExit) return;
      await _hideView();
      if (!mounted || _route?.isCurrent != true) return;
      if (onlyIfEmpty && !_emptyStateCanExit) return;
      // 先撤销原生 showWhenLocked，再放行本页的一次 pop，阻止反复 Back 递归。
      setState(() => _allowPop = true);
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted || _route?.isCurrent != true) return;
      if (onlyIfEmpty && !_emptyStateCanExit) return;
      final NavigatorState navigator = Navigator.of(context);
      if (navigator.canPop()) {
        navigator.pop();
      } else {
        // 通知冷启动没有下层页面时，保护撤销后才能替换为既有 /timer 入口。
        unawaited(navigator.pushReplacementNamed('/timer'));
      }
      departed = true;
    } catch (error) {
      if (mounted) setState(() => _viewError = '返回未完成，已保留响铃页面：$error');
  } finally {
    if (mounted && !departed) {
      // 离场失败且页面还在：撤销离场锁并恢复返回拦截，让用户能重试。
      setState(() {
          _leaving = false;
          _allowPop = false;
        });
        // 自动退出途中若又开始响铃，重新展示完整响铃帧，而不是留着已隐藏状态。
        _scheduleViewReady();
      }
    }
  }

  /// 销毁时停掉刷新计时、摘监听，并撤销锁屏窗口能力。
  ///
  /// 最后一步很关键：页面即使被外部直接移除，也必须让原生撤掉锁屏展示，
  /// 否则用户会看到一个再也退不出去的锁屏界面。等待中的 ready 由串行尾链
  /// 按顺序收束，不会反过来又把保护层撤掉。
  @override
  void dispose() {
    _displayTimer?.cancel();
    _removeRouteListeners();
    WidgetsBinding.instance.removeObserver(this);
    _controller.removeListener(_changed);
    // 外部替换/移除路由也必须撤销锁屏窗口；等待中的 ready 由串行尾链先后收束。
    unawaited(
      _hideView().catchError((Object error, StackTrace stack) {
        debugPrint('响铃页卸载时撤销锁屏展示失败：$error');
      }),
    );
    // 单例继续维护其他页面及系统事件，不随锁屏页销毁。
    super.dispose();
  }
  // #endregion

  // #region 全屏内容与当前集合
  @override
  Widget build(BuildContext context) {
    final List<AlarmRinging> ringing = _controller.ringing;
    final bool canAct =
        _controller.loaded &&
        !_loading &&
        !_acting &&
        !_leaving &&
        !_controller.busy &&
        ringing.isNotEmpty;
    final String? error =
        _loadError ?? _actionError ?? _viewError ?? _controller.error;
    _scheduleViewReady();
    return PopScope<Object?>(
      // 活跃响铃不能直接 Back；先异步检查系统锁屏，再由唯一出口放行。
      canPop: _allowPop,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop && !_leaving) unawaited(_leave());
      },
      child: Scaffold(
        appBar: AppBar(
          title: const Text('闹钟响铃'),
          // 返回键：先检查锁屏再放行；它不停止响铃（要停得点下面的按钮）。
          leading: IconButton(
            tooltip: '解锁后返回（不停止响铃）',
            onPressed: _acting || _leaving ? null : _leave,
            icon: const Icon(Icons.arrow_back),
          ),
        ),
        body: SafeArea(
          child: Column(
            children: <Widget>[
              // 加载、操作或离开中的细进度条。
              if (_loading || _acting || _leaving || _controller.busy)
                const LinearProgressIndicator(),
              Expanded(
                // 主体可滚动：响铃项多时不会把底部两个大按钮挤出屏幕。
                child: ListView(
                  padding: const EdgeInsets.all(24),
                  children: <Widget>[
                    // 顶部大图标：这是响铃页，视觉上要一眼认出来。
                    Icon(
                      Icons.alarm,
                      size: 72,
                      color: Theme.of(context).colorScheme.primary,
                    ),
                    const SizedBox(height: 16),
                    // 标题：未加载 / 没有响铃 / 共几项正在响铃。
                    Text(
                      !_controller.loaded
                          ? '正在读取响铃状态'
                          : ringing.isEmpty
                          ? '没有正在响铃的闹钟'
                          : '当前 ${ringing.length} 项闹钟响铃',
                      textAlign: TextAlign.center,
                      style: Theme.of(context).textTheme.headlineMedium,
                    ),
                    const SizedBox(height: 16),
                    // 响铃口径：系统默认闹铃、多响只播一个声音、每项最多 5 分钟。
                    const Text(
                      '使用系统默认闹铃；按各项设置振动。多个同时响铃只播放一个声音，并显示全部名称。每项最多响 5 分钟。',
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: 16),
                    // 每一项响铃的卡片（名称 + 剩余时长 + 振动状态）。
                    for (final AlarmRinging alarm in ringing)
                      _buildRinging(alarm),
                    // 错误区：原因 + 重试；重试在所有锁都空闲时才可用。
                    if (error != null) ...<Widget>[
                      const SizedBox(height: 12),
                      Text(
                        error,
                        style: TextStyle(
                          color: Theme.of(context).colorScheme.error,
                        ),
                      ),
                      TextButton.icon(
                        onPressed:
                            _loading || _acting || _leaving || _controller.busy
                            ? null
                            : () => _load(),
                        icon: const Icon(Icons.refresh),
                        label: const Text('重新读取状态'),
                      ),
                    ],
                    // 控制器还有别的警告（且不是上面那条错误）时补一条。
                    if (_controller.warning != null &&
                        _controller.warning != error)
                      Padding(
                        padding: const EdgeInsets.only(top: 12),
                        child: Text(
                          _controller.warning!,
                          style: TextStyle(
                            color: Theme.of(context).colorScheme.error,
                          ),
                        ),
                      ),
                    // 已经加载完但没有任何响铃：给一个「返回闹钟」的出口。
                    if (_controller.loaded && ringing.isEmpty)
                      TextButton.icon(
                        onPressed: _acting || _leaving ? null : _leave,
                        icon: const Icon(Icons.arrow_back),
                        label: const Text('返回闹钟'),
                      ),
                  ],
                ),
              ),
              // 底部操作区：两个大按钮统一作用于全部当前响铃。
              Padding(
                padding: const EdgeInsets.fromLTRB(24, 8, 24, 24),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    // 停止全部：停止所有当前响铃。
                    FilledButton.icon(
                      onPressed: canAct ? () => _operate(snooze: false) : null,
                      icon: const Icon(Icons.stop_circle_outlined),
                      label: const Padding(
                        padding: EdgeInsets.all(12),
                        child: Text('停止全部'),
                      ),
                    ),
                    const SizedBox(height: 12),
                    // 全部稍后 10 分钟：统一延后，不逐项设置。
                    FilledButton.tonalIcon(
                      onPressed: canAct ? () => _operate(snooze: true) : null,
                      icon: const Icon(Icons.snooze),
                      label: const Padding(
                        padding: EdgeInsets.all(12),
                        child: Text('全部稍后 10 分钟'),
                      ),
                    ),
                    const SizedBox(height: 8),
                    // 口径说明：操作作用于全部；锁屏要先停/稍后或解锁；返回不停止。
                    const Text(
                      '以上操作统一作用于全部当前响铃。锁屏时请先停止/稍后或系统解锁；解锁后返回不会停止响铃。',
                      textAlign: TextAlign.center,
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  // 倒数只说明本项响铃上限，不在零秒时自行删除，以业务层集合为准。
  Widget _buildRinging(AlarmRinging alarm) {
    final int seconds = alarm.expiresAt
        .difference(DateTime.now().toUtc())
        .inSeconds
        .clamp(0, 300);
    final String left =
        '${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')}';
    final DateTime started = alarm.startedAt.toLocal();
    final String clock =
        '${started.hour.toString().padLeft(2, '0')}:${started.minute.toString().padLeft(2, '0')}';
    return Card(
      key: ValueKey<String>('${alarm.id}:${alarm.generation}'),
      child: ListTile(
        leading: const Icon(Icons.notifications_active_outlined),
        title: Text(alarm.title.isEmpty ? '闹钟' : alarm.title),
        subtitle: Text('当地 $clock 开始 · 最多再响 $left'),
      ),
    );
  }
  // #endregion
}
