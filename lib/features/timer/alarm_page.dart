// ─────────────────────────────────────────────────────────────
// 职责：闹钟列表、下一次提醒总览、复制/启停/删除入口与前台权限刷新。
// 对外入口：AlarmPage，可直接作为 TimerPage 的第一个 tab，无嵌套 AppBar。
// 取舍：只订阅 AlarmController，不读数据库或操作原生；刷新不偷偷授权。
//       当地时刻只用于显示，下一次/稍后绝对时刻及重排由业务层负责。
// ─────────────────────────────────────────────────────────────

import 'dart:async';

import 'package:flutter/material.dart';

import 'alarm_controller.dart';
import 'alarm_domain.dart';
import 'alarm_editor.dart';

// #region 生命周期与受控操作
/// 独立的闹钟标签内容，不依赖旧倒计时后台引擎是否初始化成功。
class AlarmPage extends StatefulWidget {
  /// 创建可嵌入的闹钟页，保留外层页面的标题与悬浮操作。
  const AlarmPage({super.key});

  /// 创建闹钟页状态；列表快照与加载/操作状态都活在下面那个 State 里。
  @override
  State<AlarmPage> createState() => _AlarmPageState();
}

/// 闹钟页的状态：列表、启停、删除与从响铃页返回后的刷新。
///
/// 刷新策略刻意分两层：
/// - 每分钟只重绘「当地日期文本」，**不读库**；
/// - 只有回到前台时才真正重读权限与系统状态。
/// 这样既不会让日期显示过期，也不用每分钟查一次数据库。
class _AlarmPageState extends State<AlarmPage> with WidgetsBindingObserver {
  // 闹钟业务控制器与每分钟刷新日期的计时器。
  final AlarmController _controller = AlarmController.instance;
  Timer? _displayTimer;
  // 加载/操作状态，以及「等空闲后再重载」的标记。
  bool _loading = false;
  bool _busy = false;
  bool _reloadWhenReady = false;
  String? _loadError;

  /// 首帧前挂上监听与分钟计时器，并初始化一次闹钟。
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _controller.addListener(_changed);
    // 只重绘当地日期文本，不周期性读库；前台恢复才重新读取权限和系统状态。
    _displayTimer = Timer.periodic(const Duration(minutes: 1), (_) {
      if (mounted && ModalRoute.of(context)?.isCurrent == true) setState(() {});
    });
    unawaited(_load(initialize: true));
  }

  /// 回到前台时重新读取闹钟与权限状态。
  ///
  /// 用户可能刚从系统设置里授权回来，或刚在响铃页操作完；
  /// 如果此时控制器正忙，先标记「待重载」，等空闲后由 `_changed` 补上，
  /// 避免与正在进行的保存/授权重叠。
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) return;
    if (_loading || _controller.busy) {
      // 系统设置返回可能与保存/授权重叠，等控制器空闲再恢复读取。
      _reloadWhenReady = true;
      return;
    }
    unawaited(_load());
  }

  /// 控制器状态变化：刷新界面，并在空闲时补做待重载。
  void _changed() {
    if (!mounted) return;
    setState(() {});
    if (_reloadWhenReady && !_loading && !_controller.busy) {
      _reloadWhenReady = false;
      unawaited(_load());
    }
  }

  // 初始化可重试，已加载的刷新失败只展示错误，不抹掉仍可查看的旧列表。
  /// 加载闹钟：`initialize: true` 走完整初始化，否则只做轻量重读。
  ///
  /// 刷新失败时保留旧列表可继续查看，只额外显示错误——
  /// 直接清空列表会让用户以为闹钟全没了。
  Future<void> _load({bool initialize = false}) async {
    if (!mounted || _loading) return;
    setState(() {
      _loading = true;
      _loadError = null;
    });
    try {
      if (initialize || !_controller.loaded) {
        await _controller.initialize();
      } else {
        await _controller.reload();
      }
    } catch (error) {
      if (mounted) setState(() => _loadError = '闹钟加载失败：$error');
    } finally {
      // 页面还在才结束加载态；期间有待补的重载且控制器空闲时在这里补做。
      if (mounted) {
        setState(() => _loading = false);
        if (_reloadWhenReady && !_controller.busy) {
          _reloadWhenReady = false;
          unawaited(_load());
        }
      }
    }
  }

  /// 页面内提示；已销毁时静默丢弃。
  void _showMessage(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  // 保存后 warning 仍表示数据已经提交，不能把系统同步异常说成保存失败。
  void _showSavedResult(String success) {
    final String? warning = _controller.warning;
    _showMessage(
      warning == null || warning.trim().isEmpty
          ? success
          : warning.startsWith('数据已保存，提醒安排失败')
          ? warning
          : '$success；$warning',
    );
  }

  // 页面和控制器两层互斥，避免快速连点产生重复保存或同时打开多个操作路由。
  bool get _canOperate =>
      _controller.loaded && !_loading && !_busy && !_controller.busy;

  /// 打开响铃页（用于预览当前正在响的闹钟）。
  ///
  /// 上锁避免连点打开多个响铃页；无论成败都解锁。
  Future<void> _openRinging() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await Navigator.of(context).pushNamed('/alarm-ring');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  // 复制不走编辑原项的保存路径；关闭草稿也不改变当前列表和任何调度。
  Future<void> _edit({AlarmEntry? alarm, AlarmEntry? copyFrom}) async {
    if (!_canOperate) return;
    setState(() => _busy = true);
    try {
      final bool? saved = await showAlarmEditor(
        context: context,
        alarm: alarm,
        copyFrom: copyFrom,
      );
      if (saved == true) {
        _showSavedResult(copyFrom == null ? '闹钟已保存' : '闹钟已新增，原闹钟不变');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  // 删除与关闭都明确撤销该项稍后；即使单次自动关闭，也允许菜单再次关闭以撤销稍后。
  Future<bool> _confirm({
    required String title,
    required String message,
    required String action,
  }) async {
    final bool? result = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: Text(message),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(action),
          ),
        ],
      ),
    );
    return result == true && mounted;
  }

  /// 启用或停用一个闹钟。
  ///
  /// 启用会触发系统提醒安排，可能因权限不足而失败；
  /// 这类失败要单独说明，不能说成「保存失败」。
  Future<void> _setEnabled(AlarmEntry alarm, bool enabled) async {
    if (!_canOperate) return;
    setState(() => _busy = true);
    try {
      if (!enabled &&
          !await _confirm(
            title: '关闭“${alarm.label}”？',
            message: '关闭后不再安排这项提醒，并取消这项当前响铃和稍后提醒。',
            action: '关闭并取消稍后',
          )) {
        return;
      }
      if (enabled && !await _controller.ensureSchedulePermissions()) {
        _showMessage('尚未取得通知和精确闹钟权限，闹钟未启用。若已打开系统设置，请授权后返回，再次打开开关。');
        return;
      }
      if (!mounted) return;
      await _controller.setEnabled(alarm.id, enabled);
      _showSavedResult(enabled ? '闹钟已启用' : '闹钟已关闭，稍后提醒已取消');
    } catch (error) {
      _showMessage('闹钟启停未完成：$error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 删除一个闹钟（需确认）。
  ///
  /// 确认文案要写明「当前响铃和稍后提醒都会取消」：
  /// 用户最关心的是删掉之后还会不会响。
  Future<void> _delete(AlarmEntry alarm) async {
    if (!_canOperate) return;
    setState(() => _busy = true);
    try {
      if (!await _confirm(
        title: '删除“${alarm.label}”？',
        message: '这项闹钟将被删除，其当前响铃和稍后提醒都会取消，无法撤销。',
        action: '删除',
      )) {
        // 用户取消：不解锁也不提示，由 finally 统一解锁。
        return;
      }
      await _controller.delete(alarm.id);
      _showSavedResult('闹钟已删除，稍后提醒已取消');
    } catch (error) {
      _showMessage('闹钟删除未完成：$error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  // 全屏授权只在此按钮触发；返回时由生命周期刷新，不把打开设置误当授权成功。
  Future<void> _openFullScreenSettings() async {
    if (!_canOperate) return;
    setState(() => _busy = true);
    try {
      await _controller.openFullScreenSettings();
      _showMessage('请按需允许锁屏全屏提醒；从系统设置返回后会重新读取授权状态。');
    } catch (error) {
      _showMessage('锁屏设置未能打开：$error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 销毁时停掉分钟计时器并摘掉监听。
  ///
  /// **不能 dispose 控制器**：它是单例，响铃路由与启动恢复也在用，
  /// 页面离开只是不再关心变化，不是它的生命周期终点。
  @override
  void dispose() {
    _displayTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    _controller.removeListener(_changed);
    // 单例也供响铃路由与启动恢复使用，页面离开不得 dispose 它。
    super.dispose();
  }
  // #endregion

  // #region 列表与权限分区
  @override
  Widget build(BuildContext context) {
    // 错误合并两个来源：本页加载失败，或控制器的错误。
    final String? error = _loadError ?? _controller.error;
    final DateTime now = DateTime.now();
    // 最近一次计划提醒：由控制器给出的闹钟列表现场算出。
    final PlannedAlarmReminder? next = nextPlannedReminder(
      _controller.alarms,
      now,
    );
    return Column(
      children: <Widget>[
        // 标题行：我的闹钟 + 刷新按钮 + 新建按钮。
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 8, 4),
          child: Row(
            children: <Widget>[
              // 标题占满剩余宽度。
              Expanded(
                child: Text(
                  '我的闹钟',
                  style: Theme.of(context).textTheme.titleLarge,
                ),
              ),
              // 刷新只重读状态与权限，不主动申请授权（授权要用户点）。
              IconButton(
                tooltip: '重新读取状态和权限，不申请授权',
                onPressed: _loading || _busy || _controller.busy
                    ? null
                    : () => _load(),
                icon: const Icon(Icons.refresh),
              ),
              // 新建：可操作时才可用（加载完、不忙、控制器空闲）。
              FilledButton.icon(
                onPressed: _canOperate ? () => _edit() : null,
                icon: const Icon(Icons.add),
                label: const Text('新建'),
              ),
            ],
          ),
        ),
        // 加载或操作中的细进度条。
        if (_loading || _busy || _controller.busy)
          const LinearProgressIndicator(),
        Expanded(
          // 三种正文：首次加载中（整页转圈）/ 从未成功加载（错误页 + 重试）/ 正常列表。
          child: !_controller.loaded && _loading
              ? const Center(child: CircularProgressIndicator())
              : !_controller.loaded
              ? _buildLoadFailure(error)
              : RefreshIndicator(
                  onRefresh: () => _load(),
                  // 正常列表：响铃入口 → 最近计划 → 错误/警告 → 权限 → 闹钟列表。
                  child: ListView(
                    physics: const AlwaysScrollableScrollPhysics(),
                    padding: const EdgeInsets.fromLTRB(12, 8, 12, 24),
                    children: <Widget>[
                      // 响铃入口优先；未来计划不必先滚过权限说明。
                      if (_controller.ringing.isNotEmpty)
                        Card(
                          child: ListTile(
                            leading: const Icon(Icons.alarm_on),
                            title: Text(
                              '${_controller.ringing.length} 项闹钟正在响铃',
                            ),
                            subtitle: const Text('停止和稍后 10 分钟统一作用于全部当前响铃'),
                            trailing: const Icon(Icons.chevron_right),
                            onTap: _busy ? null : _openRinging,
                          ),
                        ),
                      // 最近一次计划提醒（带「可能不准」的条件说明）。
                      _buildNextReminder(next, now, loadError: error),
                      // 错误横幅（可重试）与控制器的警告各占一条。
                      if (error != null)
                        _buildNotice(error, error: true, retry: true),
                      if (_controller.warning != null)
                        _buildNotice(_controller.warning!, error: true),
                      // 权限区：通知、精确闹钟、全屏等授权状态与入口。
                      _buildPermissions(),
                      // 还没有闹钟时的空态引导。
                      if (_controller.alarms.isEmpty)
                        const Padding(
                          padding: EdgeInsets.symmetric(vertical: 32),
                          child: Center(child: Text('还没有闹钟，点击“新建”添加。')),
                        ),
                      // 每个闹钟一张卡片。
                      for (final AlarmEntry alarm in _controller.alarms)
                        _buildAlarm(alarm),
                      // 底部说明：重启只恢复未来提醒、错过不补响、关机不保证。
                      const Padding(
                        padding: EdgeInsets.only(top: 12),
                        child: Text(
                          '重启只恢复未来提醒，错过的时刻不补响；校时和时区变化按当地时刻重排。不能保证关机或强行停止应用后仍提醒。',
                        ),
                      ),
                    ],
                  ),
                ),
        ),
      ],
    );
  }

  // 用系统下发时刻展示最近计划；权限或同步异常时，卡片不保证真的会响。
  Widget _buildNextReminder(
    PlannedAlarmReminder? reminder,
    DateTime now, {
    required String? loadError,
  }) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme colors = theme.colorScheme;
    final Color foreground = colors.onPrimaryContainer;
    final DateTime? local = reminder?.at.toLocal();
    final bool needsCheck =
        _loading ||
        !_controller.permissions.canSchedule ||
        _controller.warning != null ||
        loadError != null;
    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      color: colors.primaryContainer,
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        // 点卡片直接编辑这项闹钟；没有计划或不可操作时整卡不可点。
        onTap: reminder == null || !_canOperate
            ? null
            : () => unawaited(_edit(alarm: reminder.alarm)),
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              // 标题行：闹钟图标 + 「下一次响铃」，稍后提醒时追加一个标记。
              Wrap(
                spacing: 8,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: <Widget>[
                  Icon(Icons.alarm, color: foreground, size: 20),
                  Text(
                    '下一次响铃',
                    style: theme.textTheme.titleMedium?.copyWith(
                      color: foreground,
                    ),
                  ),
                  if (reminder?.snoozed == true)
                    // 稍后提醒：这是 snooze 而非常规下一次，明确标出来。
                    Chip(
                      visualDensity: VisualDensity.compact,
                      label: const Text('稍后提醒'),
                      backgroundColor: colors.surface,
                    ),
                ],
              ),
              const SizedBox(height: 8),
              if (reminder != null && local != null) ...<Widget>[
                // 响铃时刻：大号数字 + 等宽数字，避免逐分钟跳动时左右抖。
                FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerLeft,
                  child: Text(
                    _clockLabel(local),
                    style: theme.textTheme.displaySmall?.copyWith(
                      fontWeight: FontWeight.w700,
                      color: foreground,
                      fontFeatures: const <FontFeature>[
                        FontFeature.tabularFigures(),
                      ],
                    ),
                  ),
                ),
                // 日期归属（今天/明天/具体日期）+ 闹钟名称。
                Text(
                  '${_reminderDay(local, now.toLocal())} · ${reminder.alarm.label}',
                  style: theme.textTheme.titleMedium?.copyWith(
                    color: foreground,
                  ),
                ),
                // 距现在还有多久（约数，说明里带「约」）。
                Text(
                  _timeUntilReminder(reminder.at.difference(now)),
                  style: TextStyle(color: foreground),
                ),
                // 权限或同步有异常时提醒用户：这只是记录里的计划，不保证会响。
                if (needsCheck)
                  const Padding(
                    padding: EdgeInsets.only(top: 6),
                    child: Text('这是记录中的计划；请核对下方的权限或同步提示。'),
                ),
                // 可操作时提示「点卡片能编辑」，让入口可见。
                if (_canOperate)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Text(
                      '点卡片查看或编辑这项闹钟 ›',
                      style: TextStyle(color: foreground),
                    ),
                  ),
              ] else
                // 没有已安排的提醒：加载中给等待文案，否则引导启用闹钟。
                Text(
                  _loading ? '正在更新提醒计划…' : '暂无已安排的提醒。启用闹钟并保存后将在这里显示。',
                  style: TextStyle(color: foreground),
                ),
            ],
          ),
        ),
      ),
    );
  }

  // 用当地日历比较今天与明天，不把夏令时的一天固定按 24 小时处理。
  String _reminderDay(DateTime local, DateTime now) {
    final DateTime day = DateTime.utc(local.year, local.month, local.day);
    final DateTime today = DateTime.utc(now.year, now.month, now.day);
    final int offset = day.difference(today).inDays;
    return switch (offset) {
      0 => '今天',
      1 => '明天',
      _ =>
        '${local.year == now.year ? '' : '${local.year} 年 '}${local.month} 月 ${local.day} 日',
    };
  }

  // 保留原来按分钟重绘的节奏，不为此定期重排闹钟；文案明确为大约的等待时间。
  String _timeUntilReminder(Duration remaining) {
    final int minutes = remaining.inMinutes;
    if (minutes < 1) return '不到 1 分钟';
    final String parts = <String>[
      if (minutes >= 1440) '${minutes ~/ 1440} 天',
      if ((minutes ~/ 60) % 24 > 0) '${(minutes ~/ 60) % 24} 小时',
      if (minutes % 60 > 0) '${minutes % 60} 分钟',
    ].join(' ');
    return '约 $parts 后';
  }

  // 初次失败独立于计时 tab，允许幂等 initialize 再试，不依赖外层计时客户端。
  Widget _buildLoadFailure(String? error) => Center(
    child: Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Text(error ?? '闹钟尚未加载，请重新读取。', textAlign: TextAlign.center),
          const SizedBox(height: 12),
          FilledButton.icon(
            onPressed: _loading ? null : () => _load(initialize: true),
            icon: const Icon(Icons.refresh),
            label: const Text('重试闹钟加载'),
          ),
        ],
      ),
    ),
  );

  /// 页面内的提示横幅：`error` 决定是否用错误底色，`retry` 决定是否给重试按钮。
  Widget _buildNotice(
    String message, {
    bool error = false,
    bool retry = false,
  }) => Card(
    color: error ? Theme.of(context).colorScheme.errorContainer : null,
    child: Padding(
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(message),
          // 只有需要重试的提示才显示按钮（普通警告没有可重试的动作）。
          if (retry)
            TextButton.icon(
              onPressed: _loading || _controller.busy ? null : () => _load(),
              icon: const Icon(Icons.refresh),
              label: const Text('重新读取'),
            ),
        ],
      ),
    ),
  );

  // 通知和精确闹钟是调度前提，全屏只影响锁屏页面，三者不可混为“已授权”。
  Widget _buildPermissions() {
    final AlarmPermissions permissions = _controller.permissions;
    final bool canSchedule =
        permissions.notifications && permissions.exactAlarms;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(
              canSchedule ? '提醒调度权限已具备' : '启用提醒需通知与精确闹钟权限',
              style: Theme.of(context).textTheme.titleSmall,
            ),
            const SizedBox(height: 4),
            Text(
              '通知：${permissions.notifications ? '已允许' : '未允许'} · 精确闹钟：${permissions.exactAlarms ? '已允许' : '未允许'}',
            ),
            if (!canSchedule)
              const Text('新建保存启用项或打开开关时才申请权限；打开系统设置后，请授权并返回再次操作。'),
            const SizedBox(height: 8),
            Text('锁屏全屏页面：${permissions.fullScreen ? '已允许' : '未允许'}'),
            const Text('全屏不是启用闹钟必需项。未授权只能通知提醒和响铃，无法保证显示锁屏界面。'),
            if (permissions.warning != null) Text(permissions.warning!),
            TextButton.icon(
              onPressed: _canOperate ? _openFullScreenSettings : null,
              icon: const Icon(Icons.settings_outlined),
              label: const Text('设置锁屏全屏权限'),
            ),
          ],
        ),
      ),
    );
  }

  // 稍后不是 enabled 的同义状态；单次已自动关闭时仍明确展示本次待提醒。
  Widget _buildAlarm(AlarmEntry alarm) {
    final DateTime? next = alarm.nextAt;
    final DateTime? snooze = alarm.snoozeAt;
    return Card(
      key: ValueKey<int>(alarm.id),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            // 顶行：时间（大号等宽数字）+ 启停开关 + 管理菜单。
            Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    alarm.timeLabel,
                    style: Theme.of(context).textTheme.headlineMedium?.copyWith(
                      fontFeatures: const <FontFeature>[
                        FontFeature.tabularFigures(),
                      ],
                    ),
                  ),
                ),
                // 启停开关：不可操作时禁用（与页面级锁一致）。
                Switch.adaptive(
                  value: alarm.enabled,
                  onChanged: _canOperate
                      ? (value) => _setEnabled(alarm, value)
                      : null,
                ),
                  PopupMenuButton<String>(
                  enabled: _canOperate,
                  tooltip: '管理闹钟',
                  onSelected: (action) {
                    // 四个动作：编辑、复制、取消稍后（有稍后时才出现）、删除。
                    if (action == 'edit') unawaited(_edit(alarm: alarm));
                    if (action == 'copy') unawaited(_edit(copyFrom: alarm));
                    if (action == 'delete') unawaited(_delete(alarm));
                    if (action == 'cancelSnooze') {
                      unawaited(_setEnabled(alarm, false));
                    }
                  },
                  itemBuilder: (context) => <PopupMenuEntry<String>>[
                    // 编辑 / 复制 / 删除是固定项；「关闭并取消稍后」只在有稍后时出现。
                    const PopupMenuItem<String>(
                      value: 'edit',
                      child: Text('编辑'),
                    ),
                    const PopupMenuItem<String>(
                      value: 'copy',
                      child: Text('复制到新闹钟'),
                    ),
                    if (snooze != null)
                      const PopupMenuItem<String>(
                        value: 'cancelSnooze',
                        child: Text('关闭并取消稍后'),
                      ),
                    const PopupMenuItem<String>(
                      value: 'delete',
                      child: Text('删除'),
                    ),
                  ],
                ),
              ],
            ),
            // 名称：留空时显示默认「闹钟」。
            Text(
              alarm.label.isEmpty ? '闹钟' : alarm.label,
              style: Theme.of(context).textTheme.titleMedium,
            ),
            // 重复规则与是否振动：用一句话概括。
            Text('${alarm.repeatLabel} · ${alarm.vibrate ? '响铃并振动' : '仅响铃'}'),
            // 状态行四种组合：启用且有下次 / 启用但没排上 / 关闭 / 关闭但仍有稍后。
            if (alarm.enabled && next != null) Text('下一次：${_localLabel(next)}'),
            if (alarm.enabled && next == null)
              const Text('下一次提醒尚未安排，请查看权限或错误说明。'),
            if (!alarm.enabled) Text(snooze == null ? '已关闭' : '已关闭，稍后仍待提醒'),
            // 稍后提醒单独用主色显示：它可能存在于已关闭的闹钟上。
            if (snooze != null)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  '稍后提醒：${_localLabel(snooze)}；关闭或删除可取消。',
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.primary,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  // 将业务提供的绝对 UTC 时刻转为当地显示，始终带日期以免跨日歧义。
  String _localLabel(DateTime time) {
    final DateTime local = time.toLocal();
    final String date =
        '${local.year}-${local.month.toString().padLeft(2, '0')}-${local.day.toString().padLeft(2, '0')}';
    return '$date ${_clockLabel(local)}（当地）';
  }

  // 卡片和原列表均保留 24 小时时分，稍后同样从实际时刻取值。
  String _clockLabel(DateTime local) =>
      '${local.hour.toString().padLeft(2, '0')}:${local.minute.toString().padLeft(2, '0')}';
  // #endregion
}
