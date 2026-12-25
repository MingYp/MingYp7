// ─────────────────────────────────────────────────────────────
// 文件：lib/features/timer/timer_page.dart
// 职责：「时间」入口、日历、天气与闹钟标签，以及倒计时、顺序阶段循环、秒表与悬浮操作。
// 对外入口：TimerPage；真正计时由独立引擎持有，预设定义由主引擎独立读写。
// 取舍：预设定义由主引擎独立仓库管理，开始仍只发送名称/时长快照；
//       管理入口不依赖后台计时状态，修改/删除不影响已启动倒计时。
//       循环计划只显示后台快照，阶段到点由独立引擎推进；页面不自行切换阶段。
//       单次自定义和预设都支持时分秒，保留多倒计时、秒表计次、暂停/恢复与单窗
//       选择。保存、权限和悬浮操作防重入，失败有明确提示。主页面退出
//       不取消计时，不重置秒表；高频刷新仅用于可见秒表显示。
//       标记在两端统一记录，只存当前进程；倒计时已结束的读数仍可回看，
//       秒表复位仅清空自己的记录，界面明确区分剩余时间与累计时间。
//       CSV 仅导出后台已暂停的冻结快照；保存/取消/失败都不发送计时修改命令。
// ─────────────────────────────────────────────────────────────

import 'dart:async';

import 'package:flutter/material.dart';

import 'alarm_page.dart';
import 'bedtime_reminder_page.dart';
import 'countdown_duration_fields.dart';
import 'countdown_focus_page.dart';
import 'stopwatch_export_domain.dart';
import 'stopwatch_export_service.dart';
import 'time_calendar_page.dart';
import 'weather_page.dart';
import '../../platform/home_widget_sync.dart';
import 'timer_client.dart';
import 'timer_cycle_domain.dart';
import 'timer_cycle_editor.dart';
import 'timer_cycle_presets_page.dart';
import 'timer_domain.dart';
import 'timer_notifications.dart';
import 'timer_preset_domain.dart';
import 'timer_preset_page.dart';
import 'timer_preset_repository.dart';
import 'timer_history_page.dart';
import 'world_clock_page.dart';
import 'timer_work_page.dart';
import 'focus_sound_page.dart';
import '../../pages/tool_switcher.dart';
import '../../toolbox/menu_visibility_store.dart';
import '../../toolbox/menu_visibility_sheet.dart';

// 时间主页更多菜单可隐藏的项目；底部固定设置入口不在清单内。
const List<MenuVisibilityOption> _timerMenuVisibilityOptions =
    <MenuVisibilityOption>[
      MenuVisibilityOption(key: 'world_clock', label: '世界时钟'),
      MenuVisibilityOption(key: 'bedtime', label: '就寝提醒'),
      MenuVisibilityOption(key: 'focus_sound', label: '专注背景音（白噪音）'),
      MenuVisibilityOption(key: 'work', label: '排班 / 工时打卡'),
      MenuVisibilityOption(key: 'switch', label: '切换工具'),
    ];

// #region 入口与生命周期
/// 时间工具的五个标签，首页选日历，天气位于日历与闹钟之间，旧系统入口仍可进入原闹钟标签。
enum TimeToolTab {
  calendar('日历', Icons.calendar_month_outlined),
  weather('天气', Icons.wb_sunny_outlined),
  alarm('闹钟', Icons.alarm_outlined),
  countdown('倒计时', Icons.timer_outlined),
  stopwatch('秒表', Icons.swipe_up_alt_outlined);

  /// 枚举构造：把显示文案与图标绑到每个标签上。
  const TimeToolTab(this.label, this.icon);

  /// 标签文字与工具身份分离，切换中文名不影响原计时状态。
  final String label;

  /// 每个标签使用自己的动作图标，避免日历与设置闹钟混淆。
  final IconData icon;
}

/// 五标签工具页；日历与天气只负责查看，其他标签继续使用既有引擎。
class TimerPage extends StatefulWidget {
  /// 保留原 /timer 入口及默认闹钟页，首页可单独指定先看日历。
  const TimerPage({
    super.key,
    this.initialTab = TimeToolTab.alarm,
    this.initialCountdownSeconds = 0,
    this.initialCyclePlan,
  });

  /// 根据入口决定首屏，不影响之后的手动切换。
  final TimeToolTab initialTab;

  /// 首页快捷动作带入的倒计时秒数；0 表示没有预填请求。
  final int initialCountdownSeconds;
  final CyclePlan? initialCyclePlan;

  /// 创建时间工具页状态；标签控制器与计时客户端订阅都活在下面那个 State 里。
  @override
  State<TimerPage> createState() => _TimerPageState();
}

// 外层持有计时客户端、独立预设列表与标签状态，闹钟仍只订阅自己的控制器。
/// 时间工具页的状态：五个标签（日历/天气/闹钟/倒计时/秒表）共用一页。
///
/// 关键的懒加载设计：首页只是「看看日历」时**不启动计时引擎**。
/// 只有真正进入倒计时/秒表标签、或悬浮窗已在运行时才加载，
/// 避免为了显示一个日历就拉起一个后台计时服务。
class _TimerPageState extends State<TimerPage>
    with SingleTickerProviderStateMixin {
  // 计时引擎客户端、标签控制器与 50ms 刷新计时器。
  final TimerClient _client = TimerClient.instance;
  late final TabController _tabs = TabController(
    length: TimeToolTab.values.length,
    initialIndex: widget.initialTab.index,
    vsync: this,
  );
  TimeToolTab get _activeTab => TimeToolTab.values[_tabs.index];
  // 是否已经请求过计时引擎；确保只加载一次。
  bool _timerRequested = false;
  Timer? _ticker;
  // 三种状态仅约束倒计时/秒表，不因旧引擎失败阻塞闹钟标签。
  bool _loading = true;
  bool _busy = false;
  String? _error;
  int _ticks = 0;
  // 预设读取不借用 TimerClient，定义损坏/读失败也不阻塞单次自定义和已有计时。
  List<TimerPreset> _presets = const <TimerPreset>[];
  bool _presetsLoading = true;
  bool _presetPageOpen = false;
  // 挡住自定义按钮连点，不让连续打开的草稿弹窗各启动一次。
  bool _customDurationOpen = false;
  // 循环编辑器只开一个，防止连续点击压入多个草稿弹窗。
  bool _cycleEditorOpen = false;
  bool _cycleShortcutConsumed = false;
  // 快捷倒计时只预填一次，刷新或切标签不会反复弹窗打扰用户。
  bool _shortcutConsumed = false;
  // 大字页是一个观看入口，不为同一个计时重复压入页面。
  bool _focusOpen = false;
  // 确认与命令锁分开，弹窗不会假装已经暂停或取消后台计时。
  bool _confirmingDestructive = false;
  String? _presetError;

  /// 首帧前挂上客户端与标签监听，并按初始标签决定要不要启动计时引擎。
  @override
  void initState() {
    super.initState();
    _client.addListener(_changed);
    _tabs.addListener(_tabChanged);
    unawaited(_loadMenuVisibility());
    // 首屏只看日历或天气、且悬浮窗未运行时，不启动计时引擎。
    if ((widget.initialTab != TimeToolTab.calendar &&
            widget.initialTab != TimeToolTab.weather) ||
        _client.state.overlayVisible) {
      _ensureTimerReady();
    }
    // 快捷倒计时在首帧后弹预填框；用户确认前不会启动任何计时。
    if (widget.initialCountdownSeconds > 0) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_shortcutCountdown());
      });
    }
  }

  // 首页只查看日历时不为它启动计时引擎；原系统入口、悬浮和两个计时标签仍按需加载。
  /// 按需启动计时引擎与预设加载，并开启 50ms 的界面刷新计时器。
  ///
  /// 刷新策略是分级限流的：
  /// - 秒表运行中：每 50ms 刷新一次（需要毫秒级跳动）；
  /// - 倒计时/秒表但没在跑：每 20 拍（约 1 秒）刷新一次即可；
  /// - 其余情况不刷新。
  /// 并且页面在后台或被覆盖时直接跳过，省掉无意义的帧。
  void _ensureTimerReady() {
    if (!mounted || _timerRequested) return;
    _timerRequested = true;
    unawaited(_load());
    unawaited(_loadPresets());
    _ticker = Timer.periodic(const Duration(milliseconds: 50), (_) {
      _ticks++;
      if (!mounted ||
          WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed ||
          ModalRoute.of(context)?.isCurrent != true)
        return;
      final TimeToolTab tab = _activeTab;
      // 用身份而非旧索引识别秒表，日历加入后不会把 50ms 刷新误绑给倒计时。
      if ((tab == TimeToolTab.stopwatch && _client.state.stopwatchRunning) ||
          ((tab == TimeToolTab.countdown || tab == TimeToolTab.stopwatch) &&
              _ticks % 20 == 0)) {
        setState(() {});
      }
    });
  }

  /// 切换标签：进入倒计时/秒表时才确保引擎就绪，然后刷新一次界面。
  void _tabChanged() {
    if (_activeTab == TimeToolTab.countdown ||
        _activeTab == TimeToolTab.stopwatch) {
      _ensureTimerReady();
    }
    _changed();
  }

  /// 计时客户端状态变化：悬浮窗出现时补启动引擎，并刷新界面。
  void _changed() {
    // 页面已销毁就不再响应状态变化，避免离页后仍触发界面写入。
    if (!mounted) return;
    // 悬浮窗出现说明计时引擎已在运行，此时补一次就绪请求。
    if (_client.state.overlayVisible) _ensureTimerReady();
    setState(() {});
    // 计时状态变了，同步刷新桌面小组件上的倒计时文案。
    unawaited(HomeWidgetSync.refresh());
  }

  /// 向计时引擎请求一次当前状态。
  ///
  /// 失败只把错误显示在倒计时/秒表区域，
  /// 不影响闹钟标签继续使用它自己的控制器。
  Future<void> _load() async {
    // 页面已销毁就不再向后台请求状态，避免离页后仍触发界面写入。
    if (!mounted) return;
    // 重读前统一进入加载态并清除旧错误，快捷预填等待可信状态再开放。
    setState(() {
      _loading = true;
      _error = null;
    });
    // 后台引擎读取失败保持明确错误，加载结束不能被误当作计时已运行。
    try {
      await _client.command('state');
    } catch (error) {
      // 跨引擎读取错误留在当前页面，用户可以主动重试连接。
      // 仅挂载页面接收错误状态，离页后的迟到响应不更新旧State。
      // 错误文本与失败状态同帧发布，避免显示一份似乎可操作的空快照。
      if (mounted) setState(() => _error = '计时状态加载失败：$error');
    } finally {
      // 无论读取成败都结束本次进度，失败继续由错误状态限制入口。
      // 加载锁只在宿主仍在时释放，不对已销毁State调用setState。
      if (mounted) setState(() => _loading = false);
    }
    // 引擎完整就绪后只预填一次用户选中的计划，明确开始才创建运行会话。
    if (mounted &&
        _error == null &&
        !_cycleShortcutConsumed &&
        widget.initialCyclePlan != null) {
      _cycleShortcutConsumed = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        // 不抢占闹钟或其他覆盖路由，下一次用户仍可从保存计划列表手动复用。
        if (mounted && (ModalRoute.of(context)?.isCurrent ?? false))
          unawaited(_openCycleEditor(initialPlan: widget.initialCyclePlan));
      });
    }
  }

  // 仅主引擎读取预设，不通过 state 命令为预设管理创建后台计时引擎。
  /// 读取倒计时预设列表。
  ///
  /// 刻意不借用 TimerClient：预设只是数据库里的一份定义，
  /// 读它不该顺带把后台计时引擎拉起来。
  Future<void> _loadPresets() async {
    if (!mounted) return;
    setState(() {
      _presetsLoading = true;
      _presetError = null;
    });
    try {
      final List<TimerPreset> presets = await TimerPresetRepository.list();
      if (mounted) setState(() => _presets = presets);
    } catch (error) {
      if (mounted) setState(() => _presetError = '预设读取失败：$error');
    } finally {
      if (mounted) setState(() => _presetsLoading = false);
    }
  }

  // 管理页退出后重读定义；运行状态仍由原客户端持有，二者不互相改写。
  /// 打开预设管理页；返回后重读定义。
  ///
  /// 只重读「定义」，不碰「运行状态」：正在跑的计时由客户端持有，
  /// 管理预设不应该打断它。
  Future<void> _openPresetManager() async {
    if (_presetPageOpen || _presetsLoading || _busy) return;
    setState(() => _presetPageOpen = true);
    try {
      await Navigator.of(context).push<void>(
        MaterialPageRoute<void>(builder: (_) => const TimerPresetPage()),
      );
      if (mounted) await _loadPresets();
    } catch (error) {
      _showMessage('预设管理未完成：$error');
    } finally {
      if (mounted) setState(() => _presetPageOpen = false);
    }
  }

  /// 页面内提示；已销毁时静默丢弃。
  void _showMessage(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  // UI 只发命令，不在这里偷偷开始第二只秒表或修改计时数据库。
  Future<void> _operate(
    String operation, {
    Map<String, Object?> fields = const <String, Object?>{},
    bool overlay = false,
    bool askNotifications = false,
  }) async {
    if (_busy || _loading || _error != null) return;
    setState(() => _busy = true);
    try {
      if (overlay && !await _client.ensureOverlayPermission()) {
        _showMessage('请允许“显示在其他应用上层”，返回后再点击悬浮');
        return;
      }
      if (askNotifications || overlay) {
        // 通知权限拒绝不拦住计时或已授权的悬浮；后台仍需创建前台服务通知。
        try {
          await TimerNotifications.requestPermissionIfNeeded();
        } catch (error) {
          _showMessage('通知权限请求失败，计时仍可继续：$error');
        }
      }
      if (!mounted) return;
      if (operation == 'start') {
        // 权限弹窗可能等待很久，发送前按此刻再复核，避免微秒或结束时刻溢出。
        TimerPresetRules.validateStartDuration(
          durationMs: fields['durationMs'] as int,
          now: DateTime.now(),
        );
      }
      final TimerViewState state = await _client.command(operation, fields);
      if (state.warning != null) {
        // 命令虽执行但有警告（如提醒安排失败），优先把警告显示给用户。
        _showMessage(state.warning!);
      } else if (operation == addCountdownMinuteCommand) {
        _showMessage('已加 1 分钟');
      }
    } catch (error) {
      _showMessage('计时操作未完成：$error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  // 导出独立于操作命令，只锁本页按钮；小窗仍由唯一后台控制器接收用户显式操作。
  Future<void> _exportStopwatch() async {
    if (_busy || _loading || _error != null) return;
    if (_client.state.stopwatchRunning ||
        _client.state.stopwatchElapsed <= Duration.zero) {
      _showMessage('请先启动秒表并暂停后再导出');
      return;
    }
    setState(() => _busy = true);
    bool saving = false;
    try {
      // 缓存只控制入口可用性；真正输出须再次请求权威快照，运行中会拒绝而非自动暂停。
      final StopwatchExportSnapshot snapshot = await _client
          .snapshotForStopwatchExport();
      if (!mounted) return;
      // 从此只保存这个不可变值，系统保存器期间收到的继续/复位/新标记不混入文件。
      saving = true;
      final Uri? savedUri = await StopwatchExportService.save(snapshot);
      if (savedUri == null) {
        _showMessage('已取消导出；导出未改变秒表或标记');
      } else {
        _showMessage('已保存本次暂停快照 CSV（${snapshot.marks.length} 个标记）');
      }
    } catch (error) {
      _showMessage(
        '秒表导出未完成：$error\n'
        '${saving ? '所选位置可能留下不完整文件，请自行检查。' : '尚未打开系统保存器。'}'
        '导出未改变秒表或标记。',
      );
    } finally {
      // 只释放界面防重入，不恢复/暂停/复位后台，也不清空本次标记。
      if (mounted) setState(() => _busy = false);
    }
  }

  // 自定义和预设共用时分秒校验，取消不触发权限提示或向后台发送命令。
  Future<void> _customDuration() async {
    if (_busy || _loading || _error != null || _customDurationOpen) return;
    _customDurationOpen = true;
    try {
      final CountdownDuration? duration = await showCountdownDurationDialog(
        context,
      );
      if (!mounted || duration == null) return;
      await _start(duration, duration.label);
    } finally {
      _customDurationOpen = false;
    }
  }

  /// 首页“指定倒计时”快捷动作：预填时长弹窗，仍由用户确认后开始。
  Future<void> _shortcutCountdown() async {
    if (_shortcutConsumed || widget.initialCountdownSeconds <= 0) return;
    _shortcutConsumed = true;
    // 先切到倒计时页，用户确认后不会落在别的标签上。
    // 直接切到倒计时标签，确认时长后落在用户期望的页面。
    _tabs.animateTo(TimeToolTab.countdown.index);
    final CountdownDuration initial;
    try {
      initial = CountdownDuration.fromTotalSeconds(
        widget.initialCountdownSeconds,
      );
    } on TimerPresetValidationException catch (error) {
      // 非法快捷参数只提示，不阻塞整个时间页。
      _showMessage('快捷倒计时时长无效：$error');
      return;
    }
    final CountdownDuration? duration = await showCountdownDurationDialog(
      context,
      initial: initial,
    );
    // 取消不启动后台；确认后才走原有的权限与 start 校验流程。
    if (!mounted || duration == null) return;
    await _start(duration, duration.label);
  }

  // 循环编辑器只产出已校验快照，真正开始仍走统一的引擎命令与权限流程。
  Future<void> _openCycleEditor({CyclePlan? initialPlan}) async {
    // 加载失败或已有流程时不重复打开编辑器。
    if (_busy || _loading || _error != null || _cycleEditorOpen) return;
    // 先上锁再弹窗，动画期间的第二次点击不会启动第二个会话。
    _cycleEditorOpen = true;
    // 循环编辑完成后仍走统一启动编排，取消不产生后台会话。
    try {
      final Map<String, Object?>? plan = await showTimerCycleEditor(
        context,
        initialPlan: initialPlan,
      );
      // 取消或页面已销毁时不向后台发送任何命令。
      if (!mounted || plan == null) return;
      // 阶段列表是纯值快照，后台会再次校验，不依赖本页面的解析结果。
      await _operate('cycleStart', fields: plan, askNotifications: true);
    } finally {
      // 无论取消、失败还是成功都释放编辑入口，用户可重试。
      _cycleEditorOpen = false;
    }
  }

  /// 管理计划只访问本地库，选择复用之后再打开已有启动确认弹窗。
  Future<void> _openCyclePresets() async {
    // 与新建循环共用入口锁，避免两个计划弹窗交叉返回。
    if (_busy || _loading || _cycleEditorOpen) return;
    _cycleEditorOpen = true;
    CyclePlan? selected;
    // 计划库选择只返回定义，关闭后再通过编辑器确认开始。
    try {
      selected = await Navigator.of(context).push<CyclePlan>(
        MaterialPageRoute<CyclePlan>(
          builder: (_) => const TimerCyclePresetsPage(),
        ),
      );
    } // 计划库未打开只提示原因，已有计时保持原状态。
    catch (error) {
      // 打开失败不发送后台命令，保留现有运行会话。
      if (mounted) _showMessage('计划库未能打开：$error');
    } finally {
      // 返回后先释放路由锁，再允许进入启动编辑器。
      _cycleEditorOpen = false;
    }
    // 用户明确选择复用才继续；关闭计划库不会启动计时。
    if (mounted && selected != null)
      await _openCycleEditor(initialPlan: selected);
  }

  // 开始时只发送名称和精确毫秒快照，既不让预设改写运行中的倒计时，也不改旧协议。
  Future<void> _start(CountdownDuration duration, String title) => _operate(
    'start',
    fields: <String, Object?>{
      'title': title,
      'durationMs': duration.milliseconds,
    },
    askNotifications: true,
  );

  // 仅打开一个观察页面。沿用计时工具路由身份，悬浮窗返回时不会再叠一个计时页。
  Future<void> _openCountdownFocus(RunningTimer timer) async {
    if (_focusOpen || _busy || !mounted) return;
    _focusOpen = true;
    try {
      await Navigator.of(context).push<void>(
        MaterialPageRoute<void>(
          settings: const RouteSettings(name: '/timer'),
          builder: (_) =>
              CountdownFocusPage(timerId: timer.id, title: timer.title),
        ),
      );
    } finally {
      _focusOpen = false;
    }
  }

  /// 销毁时停掉刷新计时器、摘监听并释放标签控制器。
  ///
  /// **不 dispose 计时客户端**：真正的计时引擎不依附页面生命周期，
  /// 用户返回首页后倒计时与秒表仍要继续跑。
  @override
  void dispose() {
    _ticker?.cancel();
    _client.removeListener(_changed);
    _tabs.removeListener(_tabChanged);
    _tabs.dispose();
    // 客户端和真正计时引擎不依附页面生命周期，返回首页仍继续计时。
    super.dispose();
  }
  // #endregion

  // #region 主页面
  /// 预读共享菜单隐藏配置，完成后刷新页面以便菜单使用最新值。
  Future<void> _loadMenuVisibility() async {
    await MenuVisibilityStore.instance.ensureLoaded();
    if (mounted) setState(() {});
  }

  /// 打开时间主页菜单显示设置并保存；不影响计时、闹钟或排班状态。
  Future<void> _openMenuVisibility() async {
    await MenuVisibilityStore.instance.ensureLoaded();
    if (!mounted) return;
    final List<String>? hidden = await showMenuVisibilitySheet(
      context,
      title: '时间菜单显示设置',
      options: _timerMenuVisibilityOptions,
      hiddenKeys: MenuVisibilityStore.instance.hiddenFor('timer').toList(),
    );
    if (hidden == null || !mounted) return;
    try {
      await MenuVisibilityStore.instance.saveScope('timer', hidden);
      if (!mounted) return;
      setState(() {});
      _showMessage('菜单显示设置已保存');
    } catch (error) {
      if (mounted) _showMessage('保存菜单显示设置失败：$error');
    }
  }

  @override
  Widget build(BuildContext context) {
    final TimerViewState state = _client.state;
    // 五个标签在窄屏与大字号下可横向浏览，避免文字挤压溢出。
    final bool scrollTabs =
        MediaQuery.sizeOf(context).width < 400 ||
        MediaQuery.textScalerOf(context).scale(14) > 18;
    return Scaffold(
      appBar: AppBar(
        title: const Text('时间'),
        actions: <Widget>[
          // 独立小工具的入口集中到菜单，避免标题栏在窄屏上挤满图标。
          PopupMenuButton<String>(
            tooltip: '更多时间工具',
            onSelected: (String action) {
              // 菜单只负责打开独立页面，不改变当前计时、闹钟或标签状态。
              switch (action) {
                // 世界时钟：只读时间展示，不读写计时数据。
                case 'world_clock':
                  unawaited(
                    Navigator.of(context).push<void>(
                      MaterialPageRoute<void>(
                        builder: (_) => const WorldClockPage(),
                      ),
                    ),
                  );
                // 就寝提醒：独立设置页，只安排自己的本地通知。
                case 'bedtime':
                  unawaited(
                    Navigator.of(context).push<void>(
                      MaterialPageRoute<void>(
                        builder: (_) => const BedtimeReminderPage(),
                      ),
                    ),
                  );
                // 工具间直接切换：打开其他工具根页，返回时仍保留当前时间标签与计时现场。
                case 'switch':
                  unawaited(showToolSwitcher(context, 'timer'));
                // 排班与工时：独立页面，不改变当前计时或闹钟状态。
                case 'work':
                  unawaited(
                    Navigator.of(context).push<void>(
                      MaterialPageRoute<void>(
                        builder: (_) => const TimerWorkPage(),
                      ),
                    ),
                  );
                // 专注背景音：原生实时合成，离开页面自动停止。
                case 'focus_sound':
                  unawaited(
                    Navigator.of(context).push<void>(
                      MaterialPageRoute<void>(
                        builder: (_) => const FocusSoundPage(),
                      ),
                    ),
                  );
                // 固定菜单显示设置入口，不受隐藏配置影响。
                case 'menuVisibility':
                  unawaited(_openMenuVisibility());
              }
            },
            itemBuilder: (_) => buildConfigurableMenuItems<String>(
              hiddenKeys: MenuVisibilityStore.instance.hiddenFor('timer'),
              keyOf: (String value) => value,
              settingsValue: 'menuVisibility',
              entries: const <PopupMenuEntry<String>>[
                PopupMenuItem<String>(
                  value: 'world_clock',
                  child: ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(Icons.public),
                    title: Text('世界时钟'),
                  ),
                ),
                PopupMenuItem<String>(
                  value: 'bedtime',
                  child: ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(Icons.bedtime_outlined),
                    title: Text('就寝提醒'),
                  ),
                ),
                PopupMenuItem<String>(
                  value: 'focus_sound',
                  child: ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(Icons.graphic_eq),
                    title: Text('专注背景音（白噪音）'),
                  ),
                ),
                PopupMenuItem<String>(
                  value: 'work',
                  child: ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(Icons.work_history_outlined),
                    title: Text('排班 / 工时打卡'),
                  ),
                ),
                PopupMenuItem<String>(
                  value: 'switch',
                  child: ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(Icons.swap_horiz),
                    title: Text('切换工具'),
                  ),
                ),
              ],
            ),
          ),
          // 忙碌时标题栏显示一个小转圈。
          if (_busy)
            const Padding(
              padding: EdgeInsets.all(16),
              child: SizedBox(
                width: 20,
                height: 20,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
            ),
          if (state.overlayVisible)
            // 悬浮窗可见时给「隐藏」入口：隐藏只收起窗口，计时继续跑。
            IconButton(
              tooltip: '隐藏悬浮窗（计时继续）',
              onPressed: _busy ? null : () => _operate('hideOverlay'),
              icon: const Icon(Icons.picture_in_picture_alt),
            ),
        ],
        bottom: TabBar(
          controller: _tabs,
          // 窄屏或大字号下标签改为可横向滚动，不把第四个标签挤出去。
          isScrollable: scrollTabs,
          tabAlignment: scrollTabs ? TabAlignment.start : TabAlignment.fill,
          tabs: <Widget>[
            // 五个标签按枚举顺序：日历、天气、闹钟、倒计时、秒表。
            for (final TimeToolTab tab in TimeToolTab.values)
              Tab(icon: Icon(tab.icon), text: tab.label),
          ],
        ),
      ),
      body: SafeArea(
        child: TabBarView(
          controller: _tabs,
          children: <Widget>[
            // 日历：只在处于该标签时读计划，切走即停。
            TimeCalendarPage(
              active: _activeTab == TimeToolTab.calendar,
              onOpenAlarms: () => _tabs.animateTo(TimeToolTab.alarm.index),
            ),
            // 天气：独立预报页，位于日历与闹钟之间，不依赖计时引擎。
            WeatherPage(active: _activeTab == TimeToolTab.weather),
            // 闹钟：自带控制器与列表，不依赖计时引擎。
            const AlarmPage(),
            // 倒计时：引擎未就绪时仍先显示预设管理入口，其余给加载/错误区。
            if (_loading || _error != null)
              Column(
                children: <Widget>[
                  // 即使后台未就绪，预设管理仍独立可用。
                  _buildPresetHeader(),
                  Expanded(
                    child: _buildTimerSection(() => const SizedBox.shrink()),
                  ),
                ],
              )
            else
              _buildCountdowns(state),
            // 秒表：内容由 _buildTimerSection 统一处理加载/错误。
            _buildTimerSection(() => _buildStopwatch(state)),
          ],
        ),
      ),
    );
  }

  // 各计时标签单独承接加载/错误；TabBarView 始终存在，闹钟可独立使用。
  Widget _buildTimerSection(Widget Function() content) {
    if (_loading) return const Center(child: CircularProgressIndicator());
    if (_error == null) return content();
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Text(_error!, textAlign: TextAlign.center),
            const SizedBox(height: 12),
            FilledButton.icon(
              onPressed: _load,
              icon: const Icon(Icons.refresh),
              label: const Text('重新加载计时状态'),
            ),
          ],
        ),
      ),
    );
  }

  /// 取消倒计时或复位秒表前说明损失，确认期间后台计时继续由唯一引擎管理。
  Future<void> _confirmDestructive({RunningTimer? timer}) async {
    // 防止连续点击叠确认框，提交中也不发起另一个破坏性操作。
    if (_busy || _confirmingDestructive) return;
    _confirmingDestructive = true;
    try {
      final bool? yes = await showDialog<bool>(
        context: context,
        builder: (BuildContext dialogContext) => AlertDialog(
          title: Text(timer == null ? '复位秒表？' : '取消这个倒计时？'),
          content: Text(
            timer == null
                ? '本次累计时间和秒表标记将清空，无法恢复。确认期间秒表保持原运行状态。'
                : '将取消「${timer.title}」及其后续到点提醒，其他倒计时不受影响。',
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('保留'),
            ),
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: Text(timer == null ? '确认复位' : '确认取消'),
            ),
          ],
        ),
      );
      // 取消或离页不发送命令，确认后只操作原本选择的稳定身份。
      if (!mounted || yes != true) return;
      if (timer == null) {
        // 秒表仍由原命令复位，避免在界面额外清一份不同步的记录。
        await _operate('swReset');
      } else {
        // 确认期间可能自然到点，已不存在的计时不再发送重复取消。
        if (_client.state.timers.any(
          (RunningTimer item) => item.id == timer.id,
        )) {
          await _operate('cancel', fields: <String, Object?>{'id': timer.id});
        }
      }
    } finally {
      // 不改计时状态，只释放下一次确认的入口。
      _confirmingDestructive = false;
    }
  }

  /// 倒计时低频动作按稳定 ID 分派，辅助入口收进一个带文字的菜单。
  void _timerMenuAction(String action, RunningTimer timer) {
    // 页面忙碌时不接受菜单迟到的选择。
    if (_busy) return;
    switch (action) {
      case 'focus':
        // 大字页只是观看同一个计时，不创建新计时。
        unawaited(_openCountdownFocus(timer));
      case 'mark':
        // 标记记录瞬时读数，不暂停后台。
        unawaited(
          _operate('markCountdown', fields: <String, Object?>{'id': timer.id}),
        );
      case 'float':
        // 悬浮仍经过原权限链路，关闭窗口不取消计时。
        unawaited(
          _operate(
            'floatCountdown',
            fields: <String, Object?>{'id': timer.id},
            overlay: true,
          ),
        );
      case 'cancel':
        // 取消需要明确确认，不能由一次误触立即清掉运行项。
        unawaited(_confirmDestructive(timer: timer));
    }
  }

  // 明显入口放在倒计时标签顶部，即使后台计时读取失败仍可独立管理预设。
  Widget _buildPresetHeader() => Padding(
    padding: const EdgeInsets.fromLTRB(16, 8, 12, 0),
    child: Row(
      children: <Widget>[
        Expanded(
          child: Text('快捷预设', style: Theme.of(context).textTheme.titleMedium),
        ),
        TextButton.icon(
          onPressed: _presetPageOpen || _presetsLoading || _busy
              ? null
              : _openPresetManager,
          icon: const Icon(Icons.settings_outlined),
          label: const Text('管理预设'),
        ),
      ],
    ),
  );

  // 预设加载/错误只影响快捷项；不隐藏原自定义入口或进行中的倒计时卡片。
  Widget _buildPresetChoices() => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: <Widget>[
      // 三种预设状态：加载中 / 读取失败（可重试）/ 空列表引导。
      if (_presetsLoading)
        const Padding(
          padding: EdgeInsets.only(bottom: 8),
          child: Row(
            children: <Widget>[
              SizedBox(
                width: 18,
                height: 18,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
              SizedBox(width: 8),
              Text('预设加载中'),
            ],
          ),
        )
      else if (_presetError != null) ...<Widget>[
        Text(
          _presetError!,
          style: TextStyle(color: Theme.of(context).colorScheme.error),
        ),
        TextButton.icon(
          onPressed: _presetPageOpen ? null : _loadPresets,
          icon: const Icon(Icons.refresh),
          label: const Text('重试读取预设'),
        ),
      ] else if (_presets.isEmpty)
        const Padding(
          padding: EdgeInsets.only(bottom: 8),
          child: Text('暂无预设，可在“管理预设”中新增'),
        ),
      Wrap(
        spacing: 8,
        runSpacing: 8,
        children: <Widget>[
          // 预设快捷片：只有加载成功且无错误时才渲染；提示里显示时长。
          if (!_presetsLoading && _presetError == null)
            for (final TimerPreset preset in _presets)
              Tooltip(
                message: preset.duration.label,
                child: ActionChip(
                  label: Text(preset.name),
                  onPressed: _busy
                      ? null
                      : () => _start(preset.duration, preset.name),
                ),
              ),
          // 「自定义」入口永远存在（不受预设读取失败影响）。
          ActionChip(
            avatar: const Icon(Icons.tune, size: 18),
            label: const Text('自定义'),
            onPressed: _busy ? null : _customDuration,
          ),
        ],
      ),
    ],
  );

  /// 倒计时标签内容：当前倒计时、循环阶段会话、预设快捷入口与新建入口。
  ///
  /// 列表顶部会显示引擎返回的警告（如提醒安排失败），
  /// 但警告不影响用户继续新建或操作已有倒计时。
  Widget _buildCountdowns(TimerViewState state) {
    final DateTime now = DateTime.now();
    return ListView(
      padding: const EdgeInsets.all(12),
      children: <Widget>[
        // 历史查询独立于计时引擎快照，不发送启动、暂停或恢复命令。
        Align(
          alignment: Alignment.centerRight,
          child: TextButton.icon(
            onPressed: () => Navigator.of(context).push<void>(
              MaterialPageRoute(builder: (_) => const TimerHistoryPage()),
            ),
            icon: const Icon(Icons.history),
            label: const Text('计时历史 / 周月统计'),
          ),
        ),
        // 引擎返回的警告（如提醒安排失败）：显示但不阻断新建与操作。
        if (state.warning != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(
              state.warning!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ),
        // 已有计时放到预设前面，进来先看剩多少，不用滚过长预设列表。
        Text(
          '当前倒计时 · ${state.timers.length} 项',
          style: Theme.of(context).textTheme.titleLarge,
        ),
        const SizedBox(height: 8),
        // 没有单次计时才展示预设引导，不把循环误当单次计时。
        if (state.timers.isEmpty)
          const Card(
            child: Padding(
              padding: EdgeInsets.all(16),
              child: Text('暂无计时。点下面的快捷预设或“自定义”开始。'),
            ),
          ),
        // 每条运行计时使用同一时钟快照，显示不会逐条跨秒漂移。
        for (final RunningTimer timer in state.timers)
          _buildRunningCard(timer, state, now),
        // 循环会话与普通倒计时分区展示，阶段推进不会改变单次计时列表。
        const SizedBox(height: 12),
        Text(
          '循环阶段计时 · ${state.cycles.length} 项',
          style: Theme.of(context).textTheme.titleLarge,
        ),
        const SizedBox(height: 8),
        // 新建入口常驻，读取或后台失败时由 _operate 统一提示。
        Align(
          alignment: Alignment.centerLeft,
          child: FilledButton.tonalIcon(
            onPressed: _busy || _loading || _error != null
                ? null
                : _openCycleEditor,
            icon: const Icon(Icons.loop),
            label: const Text('新建循环计时'),
          ),
        ),
        const SizedBox(height: 8),
        // 没有会话时给出明确空态，避免把循环功能藏起来。
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            onPressed: _busy || _loading ? null : _openCyclePresets,
            icon: const Icon(Icons.bookmarks_outlined),
            label: const Text('保存的循环计划'),
          ),
        ),
        // 无循环时展示模板提示，不自动创建默认运行会话。
        if (state.cycles.isEmpty)
          const Card(
            child: Padding(
              padding: EdgeInsets.all(16),
              child: Text('暂无循环。可用“专注／休息”或“运动间歇”模板开始。'),
            ),
          ),
        // 运行循环独立展示当前阶段，保存计划不会改这里的快照。
        for (final RunningCycle cycle in state.cycles)
          _buildCycleCard(cycle, now),
        _buildPresetHeader(),
        _buildPresetChoices(),
        const SizedBox(height: 12),
        const Text('点卡片上的“悬浮”，切到其他应用也能查看和控制；关闭小窗不停止计时。'),
        // 记录展示与活动卡片分开，计时结束或取消后仍可回看本次进程的标记。
        if (state.marks.any((mark) => mark.kind == 'countdown')) ...<Widget>[
          const SizedBox(height: 12),
          Text('倒计时标记（仅本次会话）', style: Theme.of(context).textTheme.titleMedium),
          // 只显示倒计时标记，秒表标记仍归其独立分区。
          for (final TimerMark mark in state.marks.where(
            (mark) => mark.kind == 'countdown',
          ))
            _buildMarkTile(mark),
        ],
      ],
    );
  }

  Widget _buildRunningCard(
    RunningTimer timer,
    TimerViewState state,
    DateTime now,
  ) {
    // 到点但仍在等待后台扫尾时，不把已经为零的运行项当成可加时项。
    final bool canChange =
        !_busy && (timer.isPaused || timer.endsAt.isAfter(now));
    final bool selected =
        state.overlayVisible &&
        state.overlayKind == 'countdown' &&
        state.overlayTimerId == timer.id;
    return Card(
      key: ValueKey<int>(timer.id),
      margin: const EdgeInsets.only(bottom: 8),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(timer.title, style: Theme.of(context).textTheme.titleLarge),
            CountdownReadout(timer: timer, now: now),
            const SizedBox(height: 12),
            // 把常用操作提升为带文字的主按钮，不要求记住图标或长按手势。
            Wrap(
              spacing: 8,
              runSpacing: 4,
              children: <Widget>[
                FilledButton.tonalIcon(
                  onPressed: canChange
                      ? () => _operate(
                          timer.isPaused ? 'resume' : 'pause',
                          fields: <String, Object?>{'id': timer.id},
                        )
                      : null,
                  icon: Icon(timer.isPaused ? Icons.play_arrow : Icons.pause),
                  label: Text(timer.isPaused ? '继续' : '暂停'),
                ),
                OutlinedButton.icon(
                  onPressed: canChange
                      ? () => _operate(
                          addCountdownMinuteCommand,
                          fields: <String, Object?>{'id': timer.id},
                        )
                      : null,
                  icon: const Icon(Icons.add),
                  label: const Text('加 1 分钟'),
                ),
                // 辅助操作收在同一菜单，暂停和加时始终保持直接可点。
                PopupMenuButton<String>(
                  tooltip: '倒计时更多操作',
                  enabled: !_busy,
                  onSelected: (String action) =>
                      _timerMenuAction(action, timer),
                  itemBuilder: (_) => <PopupMenuEntry<String>>[
                    const PopupMenuItem(value: 'focus', child: Text('大字模式')),
                    const PopupMenuItem(value: 'mark', child: Text('标记当前读数')),
                    PopupMenuItem(
                      value: 'float',
                      child: Text(selected ? '正在悬浮' : '悬浮查看'),
                    ),
                    const PopupMenuDivider(),
                    const PopupMenuItem(value: 'cancel', child: Text('取消倒计时…')),
                  ],
                  child: const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 12, vertical: 12),
                    child: Text('更多'),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  // 循环卡片只显示后台快照，按钮统一走 _operate，不在页面推进阶段。
  Widget _buildCycleCard(RunningCycle cycle, DateTime now) {
    // 阶段剩余与总剩余共用同一渲染时刻，避免两处数字来自不同瞬间。
    final Duration stageLeft = cycle.remainingAt(now);
    final Duration totalLeft = cycle.totalRemainingAt(now);
    // 已到点仍等待后台扫尾时不提供操作，不让用户暂停一个已经结束的阶段。
    final bool canChange =
        !_busy && (cycle.isPaused || cycle.endsAt.isAfter(now));
    return Card(
      key: ValueKey<int>(cycle.id),
      margin: const EdgeInsets.only(bottom: 8),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            // 标题与当前阶段分两行，长名字也不会把数字挤出屏幕。
            Text(
              cycle.plan.title,
              style: Theme.of(context).textTheme.titleLarge,
            ),
            const SizedBox(height: 4),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: <Widget>[
                // 阶段与轮数都用后台真实位置，不从界面缓存推算。
                Chip(
                  visualDensity: VisualDensity.compact,
                  label: Text('第 ${cycle.currentRound}/${cycle.plan.rounds} 轮'),
                ),
                Chip(
                  visualDensity: VisualDensity.compact,
                  label: Text('剩余 ${cycle.remainingRounds} 轮'),
                ),
                Chip(
                  visualDensity: VisualDensity.compact,
                  label: Text(
                    '阶段 ${cycle.currentStageIndex + 1}/${cycle.plan.stages.length}',
                  ),
                ),
                // 暂停态单独标明，不靠数字是否变化让用户猜。
                if (cycle.isPaused)
                  const Chip(
                    visualDensity: VisualDensity.compact,
                    label: Text('已暂停'),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            // 当前阶段名称与大字剩余：等宽数字避免逐秒跳动时左右晃。
            Text(
              '当前阶段：${cycle.currentStageName}',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              child: Text(
                formatDuration(stageLeft),
                style: Theme.of(context).textTheme.displaySmall?.copyWith(
                  fontFeatures: const <FontFeature>[
                    FontFeature.tabularFigures(),
                  ],
                ),
              ),
            ),
            // 总剩余按所有未完成阶段精确累加，不是界面估算的近似值。
            Text(
              '总剩余：${formatDuration(totalLeft)} · 共 ${cycle.plan.rounds} 轮',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              children: <Widget>[
                // 暂停/继续按后台状态切换，操作期间按钮统一禁用。
                FilledButton.tonalIcon(
                  onPressed: canChange
                      ? () => _operate(
                          cycle.isPaused ? 'cycleResume' : 'cyclePause',
                          fields: <String, Object?>{'id': cycle.id},
                        )
                      : null,
                  icon: Icon(cycle.isPaused ? Icons.play_arrow : Icons.pause),
                  label: Text(cycle.isPaused ? '继续' : '暂停'),
                ),
                // 下一阶段是显式操作，跳过当前段并重新安排提醒。
                OutlinedButton.icon(
                  onPressed: canChange
                      ? () => _operate(
                          'cycleSkip',
                          fields: <String, Object?>{'id': cycle.id},
                        )
                      : null,
                  icon: const Icon(Icons.skip_next),
                  label: const Text('下一阶段'),
                ),
                // 取消要删除整个循环会话，必须让用户明确确认。
                TextButton.icon(
                  onPressed: _busy ? null : () => _confirmCycleCancel(cycle),
                  icon: const Icon(Icons.delete_outline),
                  label: const Text('取消循环'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  // 取消循环前明确告知会删除整份会话，已完成的其他计时不受影响。
  Future<void> _confirmCycleCancel(RunningCycle cycle) async {
    // 已有确认弹窗或正在执行操作时不再叠第二个确认。
    if (_confirmingDestructive) return;
    setState(() => _confirmingDestructive = true);
    bool confirmed = false;
    try {
      confirmed =
          await showDialog<bool>(
            context: context,
            builder: (BuildContext dialogContext) => AlertDialog(
              title: const Text('取消循环计时？'),
              content: Text(
                '将停止“${cycle.plan.title}”的全部 ${cycle.plan.rounds} 轮，已完成的阶段不会退回。',
              ),
              actions: <Widget>[
                TextButton(
                  onPressed: () => Navigator.of(dialogContext).pop(false),
                  child: const Text('保留'),
                ),
                FilledButton(
                  onPressed: () => Navigator.of(dialogContext).pop(true),
                  child: const Text('取消循环'),
                ),
              ],
            ),
          ) ??
          false;
    } finally {
      // 无论取消或确认都先释放确认锁，页面销毁时不再发命令。
      if (mounted) setState(() => _confirmingDestructive = false);
    }
    // 用户保留、页面已销毁或状态变化时不执行删除。
    if (!confirmed || !mounted) return;
    await _operate('cycleCancel', fields: <String, Object?>{'id': cycle.id});
  }

  /// 秒表标签内容：大字计时 + 控制按钮 + 计次列表。
  ///
  /// 秒表状态只存在当前会话里，不落库也不恢复：
  /// 离开应用后秒表就该结束，而不是恢复成一个「隔了一夜还在走」的计时。
  Widget _buildStopwatch(TimerViewState state) => LayoutBuilder(
    builder: (BuildContext context, BoxConstraints limits) => Column(
      children: <Widget>[
        // 读数与控制区最多占七成高度，超出时可滚动，给标记列表保留空间。
        ConstrainedBox(
          constraints: BoxConstraints(maxHeight: limits.maxHeight * 0.7),
          child: SingleChildScrollView(
            child: Column(
              children: <Widget>[
                const SizedBox(height: 8),
                // 大字读数：等宽数字 + 自适应缩放，长时长也不会溢出。
                FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: Text(
                      formatStopwatch(_client.stopwatchElapsed),
                      style: Theme.of(context).textTheme.displayLarge?.copyWith(
                        fontFeatures: const <FontFeature>[
                          FontFeature.tabularFigures(),
                        ],
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                // 控制排：标记 / 启动暂停 / 复位。
                Wrap(
                  spacing: 12,
                  runSpacing: 8,
                  alignment: WrapAlignment.center,
                  children: <Widget>[
                    // 标记：未启动且时长为零时禁用（没有可标记的段）。
                    FilledButton.tonal(
                      onPressed:
                          _busy ||
                              (!state.stopwatchRunning &&
                                  state.stopwatchElapsed == Duration.zero)
                          ? null
                          : () => _operate('markStopwatch'),
                      child: const Text('标记'),
                    ),
                    // 启动/暂停切换：按当前是否在跑决定文案与命令。
                    FilledButton(
                      onPressed: _busy ? null : () => _operate('swToggle'),
                      child: Text(state.stopwatchRunning ? '暂停' : '启动'),
                    ),
                    // 复位：清零并清空本次的秒表标记。
                    FilledButton.tonal(
                      onPressed:
                          _busy ||
                              (state.stopwatchElapsed <= Duration.zero &&
                                  !state.stopwatchRunning &&
                                  !state.marks.any(
                                    (TimerMark mark) =>
                                        mark.kind == 'stopwatch',
                                  ))
                          ? null
                          : () => _confirmDestructive(),
                      child: const Text('复位'),
                    ),
                  ],
                ),
                // 辅助入口排：悬浮秒表、导出 CSV。
                Wrap(
                  spacing: 12,
                  alignment: WrapAlignment.center,
                  children: <Widget>[
                    // 悬浮秒表：小窗与主页面共享同一个引擎状态。
                    TextButton.icon(
                      onPressed: _busy
                          ? null
                          : () => _operate('floatStopwatch', overlay: true),
                      icon: const Icon(Icons.picture_in_picture_alt),
                      label: const Text('悬浮秒表'),
                    ),
                    // 运行中禁用入口；客户端还会按后台应答复核，防止小窗与主页面的状态竞态。
                    TextButton.icon(
                      onPressed:
                          _busy ||
                              state.stopwatchRunning ||
                              state.stopwatchElapsed <= Duration.zero
                          ? null
                          : _exportStopwatch,
                      icon: const Icon(Icons.file_download_outlined),
                      label: const Text('导出 CSV'),
                    ),
                  ],
                ),
                // 导出口径说明：只在暂停后导出，单位毫秒，不新增历史记录。
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: Text(
                    '仅暂停后导出本次总时长、累计标记及各段耗时（含末段），单位毫秒；不新增历史记录。',
                    textAlign: TextAlign.center,
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
              ],
            ),
          ),
        ),
        Expanded(
          // 标记是静态读数；使用懒构建，不为每帧重新计算所有记录的时间。
          child: _buildStopwatchMarks(state),
        ),
      ],
    ),
  );
  // 秒表标记最新在前；复位清空自身记录，倒计时标记不会因此被删除。
  Widget _buildStopwatchMarks(TimerViewState state) {
    final List<TimerMark> marks = state.marks
        .where((mark) => mark.kind == 'stopwatch')
        .toList();
    if (marks.isEmpty) return const Center(child: Text('暂无标记，点“标记”记录当前读数'));
    return ListView.builder(
      itemCount: marks.length,
      itemBuilder: (context, index) => _buildMarkTile(marks[index]),
    );
  }

  // 名称与实际记录时刻一起展示，剩余时长与累计时长明确区分。
  Widget _buildMarkTile(TimerMark mark) {
    final bool countdown = mark.kind == 'countdown';
    final String reading = countdown
        ? formatDuration(mark.reading)
        : formatStopwatch(mark.reading);
    final DateTime local = mark.recordedAt.toLocal();
    final String recorded =
        '${local.hour.toString().padLeft(2, '0')}:${local.minute.toString().padLeft(2, '0')}:${local.second.toString().padLeft(2, '0')}';
    return ListTile(
      key: ValueKey<int>(mark.id),
      dense: true,
      leading: const Icon(Icons.flag_outlined),
      title: Text('${mark.title} · ${countdown ? '剩余' : '累计'} $reading'),
      subtitle: Text('标记于 $recorded'),
    );
  }
  // #endregion
}
