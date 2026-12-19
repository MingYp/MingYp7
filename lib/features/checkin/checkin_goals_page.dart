// ─────────────────────────────────────────────────────────────
// 职责：记忆数值目标列表、同日多次记录、补记、今日进度、自然周趋势与记录明细入口。
// 对外入口：CheckinGoalsPage；数据只经 CheckinRepository，进度由纯 domain 计算。
// 取舍：同日多次记录累加、补记计入当天、当日累计达标；周从周一开始。
//       页面只展示快照，不自动改原打卡项目的唯一日记录。
// ─────────────────────────────────────────────────────────────

import 'dart:async';

import 'package:flutter/material.dart';

import 'checkin_domain.dart';
import 'checkin_goal_domain.dart';
import 'checkin_goal_records_page.dart';
import 'checkin_repository.dart';
import 'checkin_quick_actions.dart';
import 'checkin_numeric_plan_editor.dart';

/// 打开数值目标页；关闭时返回是否有写入，供调用方刷新概览。
Future<bool?> showCheckinGoalsPage(BuildContext context) => Navigator.of(
  context,
).push<bool>(MaterialPageRoute<bool>(builder: (_) => const CheckinGoalsPage()));

/// 日历和记忆共用新增目标表单，提交成功才关闭，不自动生成任何数值记录。
Future<bool?> showNewNumericGoal(BuildContext context) => showDialog<bool>(
  context: context,
  barrierDismissible: false,
  builder: (_) => _GoalEditor(
    onSave: (values) => CheckinRepository.addGoal(
      name: values['name'] as String,
      unit: values['unit'] as String,
      target: values['target'] as int,
      weekly: values['weekly'] as bool,
      weekdayMask: values['weekdayMask'] as int,
    ),
  ),
);

/// 数值目标页；与原打卡项目并列，不共用记录和唯一约束。
class CheckinGoalsPage extends StatefulWidget {
  /// 不接收外部参数，所有数据从本模块仓库读取。
  const CheckinGoalsPage({super.key, this.initialRecordGoalId});
  final int? initialRecordGoalId;

  /// 创建页面状态。
  @override
  State<CheckinGoalsPage> createState() => _CheckinGoalsPageState();
}

// 数值目标页状态：目标与记录快照、读取/写入锁和错误提示。
class _CheckinGoalsPageState extends State<CheckinGoalsPage>
    with WidgetsBindingObserver {
  List<NumericGoal> _goals = const <NumericGoal>[];
  List<NumericRecord> _records = const <NumericRecord>[];
  bool _loading = true;
  bool _busy = false;
  String? _error;
  DateTime _trendDate = DateTime.now();
  bool _monthly = false;
  Timer? _dayTick;
  String _shownDay = dateKey(DateTime.now());
  bool _shortcutConsumed = false;

  /// 首帧后读取目标与全部数值记录。
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _dayTick = Timer.periodic(const Duration(minutes: 1), (_) {
      final today = dateKey(DateTime.now());
      // 仅当前可见页跨天时刷新今日累计，后台不做无用重绘。
      if (mounted &&
          !_busy &&
          ModalRoute.of(context)?.isCurrent == true &&
          WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed &&
          today != _shownDay) {
        // 历史趋势仍保留用户锚点，只推进今天的展示日期。
        setState(() => _shownDay = today);
      }
    });
    unawaited(_load());
  }

  /// 后台隔夜返回时重读记录，表单提交期间由原操作负责刷新。
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 避免权限弹窗或正在提交时并发覆盖旧快照。
    if (state == AppLifecycleState.resumed && !_busy && !_loading)
      unawaited(_load());
  }

  /// 页面结束即摘监听和日期检查，不遗留后台界面刷新。
  @override
  void dispose() {
    _dayTick?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  /// 读取数值数据；失败保留旧快照并禁用写入口。
  Future<void> _load() async {
    // 离页后不启动读取或调用setState，生命周期回调不能复活旧页面。
    if (!mounted) return;
    // 重新读取先清错并锁住旧快照写入口，避免读取期间依据过期目标记数。
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      // 目标定义与记录分别读取，聚合交给不读库的纯函数完成。
      final List<NumericGoal> goals = await CheckinRepository.listGoals();
      final List<NumericRecord> records =
          await CheckinRepository.listGoalRecords();
      // 异步读取完成后复核挂载状态，已离开页面就丢弃旧结果。
      if (!mounted) return;
      // 目标与记录同批发布，避免列表出现新旧混合的统计结果。
      setState(() {
        _goals = goals;
        _records = records;
        _loading = false;
      });
      // 首页快捷动作只在首次完整读出后消费，刷新不会重复弹记录表单。
      if (!_shortcutConsumed && widget.initialRecordGoalId != null) {
        _shortcutConsumed = true;
        final goal = goals
            .where(
              (goal) =>
                  goal.id == widget.initialRecordGoalId && !goal.isArchived,
            )
            .firstOrNull;
        // 失效目标不自动选择其他目标，防止误记到同名记录。
        if (goal == null) {
          _message('快捷目标已删除或归档，请重新设置快捷项');
        } else {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            // 页面仍为当前且可写才打开用户明确选中的目标表单。
            if (mounted &&
                _canAct &&
                (ModalRoute.of(context)?.isCurrent ?? false))
              unawaited(_addRecord(goal));
          });
        }
      }
    } catch (error) {
      // 失败不清空列表，避免把读取错误误显示为“没有目标”。
      if (mounted)
        // 读取失败保留已有内容并标出错误，不能让未完成读取继续开放写入。
        setState(() {
          _loading = false;
          _error = '数值目标读取失败：$error';
        });
    }
  }

  /// 当前是否可写：有快照、未加载、未忙且无错误。
  bool get _canAct => mounted && !_loading && !_busy && _error == null;

  /// 简短反馈，离开页面后静默丢弃。
  void _message(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  /// 统一写入包壳：锁按钮、显示错误、成功后重新读取快照。
  Future<void> _act(Future<void> Function() action, String success) async {
    if (!_canAct) return;
    setState(() => _busy = true);
    try {
      await action();
      // 成功后返回时由调用方统一刷新概览，不依赖页面回传标记。
      if (mounted) _message(success);
      await _load();
    } catch (error) {
      // 失败保留原输入和列表，明确告知未提交。
      if (mounted) _message('操作未完成：$error');
    } finally {
      // 无论结果如何都解锁，便于重试。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 新增目标弹窗；校验由仓库与纯规则共同完成。
  Future<void> _addGoal() async {
    // 表单期间锁父页，避免重复压入窗口或生命周期重读抢占。
    if (!_canAct) return;
    // 从打开表单开始互斥，取消后仍释放。
    setState(() => _busy = true);
    try {
      final saved = await showNewNumericGoal(context);
      // 新建成功才刷新，取消不产生空目标或记录。
      if (mounted && saved == true) {
        _message('数值目标已创建');
        await _load();
      }
    } finally {
      // 表单关闭后恢复原页操作资格。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 新增记录：同日再次记录会追加，不会覆盖已有记录。
  Future<void> _addRecord(NumericGoal goal) async {
    final Map<String, Object?>? values = await showDialog<Map<String, Object?>>(
      context: context,
      builder: (_) => _RecordEditor(goal: goal),
    );
    if (!mounted || values == null) return;
    await _act(
      () => CheckinRepository.addGoalRecord(
        goalId: goal.id,
        date: values['date'] as String,
        amount: values['amount'] as int,
        isMakeup: values['isMakeup'] as bool,
        note: values['note'] as String,
      ),
      values['isMakeup'] == true ? '补记已计入当天' : '记录已累加',
    );
  }

  /// 删除目标前明确会永久删除它的全部数值记录，原打卡项目不受影响。
  Future<void> _deleteGoal(NumericGoal goal) async {
    // 快照失效或已有操作时不允许发起删除，避免对过期目标执行。
    if (!_canAct) return;
    final int count = _records
        .where((NumericRecord record) => record.goalId == goal.id)
        .length;
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: const Text('删除数值目标？'),
        content: Text(
          '将永久删除“${goal.name}”及其 $count 条数值记录，删除后不可恢复；'
          '原打卡项目不受影响。',
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    // 用户取消或页面离开时保留目标和记录。
    if (!mounted || confirmed != true) return;
    // 仓库事务删除成功后才刷新快照，失败时原列表保持不变。
    await _act(() => CheckinRepository.deleteGoal(goal.id), '数值目标及其数值记录已删除');
  }

  /// 冻结本目标记录后打开明细；返回统一重读累计，避免单条纠错后沿用旧统计。
  Future<void> _showRecords(NumericGoal goal, {String? date}) async {
    // 父页已有写入、读取失败或正在打开明细时，不再压入第二个路由。
    if (!_canAct) return;
    final List<NumericRecord> records = _records
        .where((NumericRecord record) => record.goalId == goal.id)
        .toList(growable: false);
    // 路由期间锁住父页，防止弹出层下方的旧操作修改同一份快照。
    setState(() => _busy = true);
    try {
      await Navigator.of(context).push<void>(
        MaterialPageRoute<void>(
          builder: (_) => CheckinGoalRecordsPage(
            goal: goal,
            records: records,
            initialDate: date,
          ),
        ),
      );
    } catch (error) {
      // 路由打开失败只反馈入口错误，明细页的删除异常由它自己处理。
      _message('记录明细未能打开：$error');
    } finally {
      // 离开明细后统一重读，删除、取消或无操作都不会留下旧的累计值。
      if (mounted) {
        await _load();
        // 读取等待期间也可能离页，仍在时才释放状态锁。
        if (mounted) setState(() => _busy = false);
      }
    }
  }

  /// 页面布局：目标卡片 + 今日进度 + 自然周趋势。
  @override
  Widget build(BuildContext context) {
    // 今天由页面注入，所有纯计算复用同一天，避免跨零点时数字不一致。
    final DateTime now = DateTime.now();
    final String today = dateKey(now);
    return PopScope<bool>(
      canPop: !_busy,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('数值目标'),
          actions: <Widget>[
            IconButton(
              tooltip: '刷新',
              onPressed: _canAct ? _load : null,
              icon: const Icon(Icons.refresh),
            ),
          ],
        ),
        floatingActionButton: FloatingActionButton.extended(
          heroTag: 'checkin-goal-add',
          onPressed: _canAct ? _addGoal : null,
          icon: const Icon(Icons.add),
          label: const Text('新建目标'),
        ),
        body: ListView(
          padding: const EdgeInsets.all(12),
          children: <Widget>[
            // 规则说明与用户已确认的口径写在同一处，便于核对。
            const Card(
              child: Padding(
                padding: EdgeInsets.all(12),
                child: Text(
                  '规则：记录按归属日期累加；日模式仅执行日要求达标，休息日不打断连续。'
                  '周模式按周一至周日累计，休息日记录也计入；已有计划修改下周生效，历史按当时规则。',
                ),
              ),
            ),
            // 读取错误单独展示，不能把失败快照当成没有目标。
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Row(
                  children: <Widget>[
                    Expanded(child: Text(_error!)),
                    TextButton(
                      onPressed: _canAct ? null : _load,
                      child: const Text('重试'),
                    ),
                  ],
                ),
              ),
            // 刷新期间给出进度，旧卡片暂不可修改。
            if (_loading) const LinearProgressIndicator(),
            const SizedBox(height: 8),
            // 周/月共用选定锚点，切换只查看历史，不生成或修改任何记录。
            Wrap(
              spacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: <Widget>[
                TextButton(
                  onPressed: _canAct ? () => _shiftTrend(-1) : null,
                  child: Text(_monthly ? '上月' : '上周'),
                ),
                Text(
                  '${_trendDate.year}-${_trendDate.month.toString().padLeft(2, '0')}-${_trendDate.day.toString().padLeft(2, '0')}',
                ),
                TextButton(
                  onPressed: _canAct ? () => _shiftTrend(1) : null,
                  child: Text(_monthly ? '下月' : '下周'),
                ),
                TextButton(
                  onPressed: _canAct
                      ? () {
                          // 回到本期只改查看范围，今天累计仍由真实系统日期决定。
                          setState(() => _trendDate = DateTime.now());
                        }
                      : null,
                  child: const Text('本期'),
                ),
                FilterChip(
                  label: const Text('月趋势'),
                  selected: _monthly,
                  onSelected: _canAct
                      ? (value) {
                          // 保留锚点方便在同一月份和自然周之间切换。
                          setState(() => _monthly = value);
                        }
                      : null,
                ),
              ],
            ),
            // 可靠空列表才展示新建提示，加载途中不闪现空状态。
            if (_goals.isEmpty && !_loading)
              const Padding(
                padding: EdgeInsets.all(16),
                child: Text('暂无数值目标。可新建喝水、运动或做题目标。'),
              ),
            // 目标卡片按创建顺序展示，归档目标排在后面仍可查看历史。
            for (final NumericGoal goal in _goals)
              _buildGoalCard(goal, today, now),
          ],
        ),
      ),
    );
  }

  /// 日历周按 UTC 日历加七天，月份按月初推进，避免夏令时和月末溢出。
  void _shiftTrend(int direction) {
    // 页面正处于操作时不接收迟到的切期回调。
    if (!_canAct) return;
    final DateTime next = _monthly
        ? DateTime.utc(_trendDate.year, _trendDate.month + direction, 1)
        : DateTime.utc(
            _trendDate.year,
            _trendDate.month,
            _trendDate.day + direction * 7,
          );
    // 记录日期使用四位年份，切期不能跳到持久化范围之外。
    if (next.year < 1 || next.year > 9999) return;
    // 整体更新查看锚点，不改变今天的真实日期或任何记录归属。
    setState(() {
      _trendDate = next;
    });
  }

  /// 修改日/周计划只排定下周，弹窗明确显示生效日并独立持有失败输入。
  Future<void> _editTarget(NumericGoal goal) async {
    // 没有可靠当前快照时不打开计划修改，避免依据过期身份写入。
    if (!_canAct) return;
    // 父页导航互斥，避免多个计划表单用旧快照相互覆盖。
    setState(() => _busy = true);
    try {
      final saved = await showNumericPlanEditor(context, goal);
      // 只有真实保存才刷新并提示，取消保留当前列表和计划。
      if (saved == true && mounted) {
        await _load();
        _message('下周计划已保存，本周与历史保持原规则');
      }
    } finally {
      // 输入资源由弹窗释放，父页只恢复导航资格。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 单个目标卡片汇总今日与周进度，并允许按天进入明细纠错。
  Widget _buildGoalCard(NumericGoal goal, String today, DateTime now) {
    // 今日进度与周趋势共用同一批只读记录，纯函数不改动原始集合。
    final int target = goal.targetAt(today);
    final period = numericPeriodProgress(goal, today, _records);
    final streak = numericGoalStreak(goal, today, _records);
    final currentPlan = goal.planAt(today);
    final futurePlans = goal.plans
        .where((plan) => plan.effectiveDate.compareTo(today) > 0)
        .toList();
    final List<NumericDayTrend> trend = _monthly
        ? List<NumericDayTrend>.generate(
            DateTime.utc(_trendDate.year, _trendDate.month + 1, 0).day,
            (index) {
              final String day = dateKey(
                DateTime.utc(_trendDate.year, _trendDate.month, index + 1),
              );
              final progress = computeGoalProgress(goal, day, _records);
              return NumericDayTrend(
                date: day,
                total: progress.total,
                achieved: progress.achieved,
              );
            },
          )
        : weeklyGoalTrend(goal, _trendDate, _records);
    final int percent = target == 0
        ? 0
        : (period.total * 100 ~/ target).clamp(0, 100);
    return Card(
      key: ValueKey<int>(goal.id),
      margin: const EdgeInsets.only(bottom: 8),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            // 目标名称与归档标记同行，归档只停止新记录。
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: <Widget>[
                Expanded(
                  child: Text(
                    goal.name,
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                ),
                // 归档仅停止新增，仍提示状态并保留历史查看与纠错入口。
                if (goal.isArchived)
                  const Chip(
                    visualDensity: VisualDensity.compact,
                    label: Text('已归档'),
                  ),
              ],
            ),
            // 累计值可以超过目标，不截断；百分比只用于进度条显示。
            Text(
              '${period.weekly ? '本周累计' : '今日'} ${formatNumericAmount(period.total)}${goal.unit} / 目标 ${formatNumericAmount(target)}${goal.unit}',
            ),
            Text(
              '${period.count} 条记录 · 其中补记 ${period.makeup} 条 · ${period.rest
                  ? '今日休息'
                  : period.achieved
                  ? '已达标'
                  : '未达标'}',
            ),
            Text(
              '连续达标：$streak${period.weekly ? '周' : '个执行日'}；当前未完成周期暂不打断已完成序列',
            ),
            Text(
              '执行日：${[
                // 逐位展开本计划的执行日，星期显示不依赖设备当前日期。
                for (var n = 0; n < 7; n++)
                  // 仅显示选中的执行日，未选日保持休息日而非缺失计划。
                  if (currentPlan.weekdayMask & (1 << n) != 0) '周${['一', '二', '三', '四', '五', '六', '日'][n]}',
              ].join('、')}',
            ),
            // 待生效版本单独说明，不提前替换当前目标或进度条。
            for (final plan in futurePlans)
              Text(
                '${plan.effectiveDate}起：${plan.weekly ? '周累计' : '按日'}${formatNumericAmount(plan.target)}${goal.unit}，执行日已排定',
              ),
            LinearProgressIndicator(value: percent / 100),
            const SizedBox(height: 8),
            // 快捷值由用户逐目标设定；归档卡片仍保持不可新增的原边界。
            if (!goal.isArchived)
              CheckinQuickActions(
                key: ValueKey('quick-${goal.id}'),
                goal: goal,
                enabled: _canAct,
                onRecorded: _load,
              ),
            // 周趋势逐天可点，零记录日期也能进入明确空态而不制造记录。
            Text(
              _monthly ? '所选月每日趋势' : '所选自然周趋势（周一起）',
              style: Theme.of(context).textTheme.labelLarge,
            ),
            const Text('点日期查看当天每笔记录'),
            // 周计划用独立整周值展示，避免每日趋势把同一周累计重复画成七份。
            for (final week
                in trend.map((day) => numericWeekStart(day.date)).toSet())
              // 只有周累计计划展示整周合计，每日趋势不重复冒充七份周量。
              if (goal
                  .planAt(
                    numericWeekStart(today) == week
                        ? today
                        : dateKey(
                            DateTime.parse('${week}T00:00:00Z')
                                .add(const Duration(days: 6)),
                          ),
                  )
                  .weekly)
                Builder(
                  builder: (_) {
                    final probe = numericWeekStart(today) == week
                        ? today
                        : dateKey(
                            DateTime.parse('${week}T00:00:00Z')
                                .add(const Duration(days: 6)),
                          );
                    final weekProgress = numericPeriodProgress(
                      goal,
                      probe,
                      _records,
                    );
                    return Text(
                      '$week起整周：${formatNumericAmount(weekProgress.total)} / ${formatNumericAmount(weekProgress.target)}${goal.unit} ${weekProgress.achieved ? '✓' : ''}',
                    );
                  },
                ),
            // 周和月逐日展示真实日期，点击后仍进入同一记录纠错入口。
            for (final NumericDayTrend day in trend)
              InkWell(
                onTap: _canAct
                    ? () => _showRecords(goal, date: day.date)
                    : null,
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 10),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: <Widget>[
                      Text(day.date.substring(5)),
                      Text(
                        '${formatNumericAmount(day.total)}${goal.unit}${goal.planAt(day.date).weekly
                            ? '（周累计项）'
                            : !goal.planAt(day.date).due(day.date)
                            ? '（休息）'
                            : day.achieved
                            ? ' ✓'
                            : ''}',
                      ),
                    ],
                  ),
                ),
              ),
            const SizedBox(height: 8),
            // 归档目标不提供新增记录但仍可取消归档或永久删除；运行目标可记一次、归档、删除。
            Wrap(
              spacing: 8,
              runSpacing: 4,
              children: <Widget>[
                TextButton.icon(
                  onPressed: _canAct ? () => _editTarget(goal) : null,
                  icon: const Icon(Icons.edit_outlined),
                  label: const Text('修改下周计划'),
                ),
                // 不限定本周的入口可查看历史补记，归档目标同样开放。
                TextButton.icon(
                  onPressed: _canAct ? () => _showRecords(goal) : null,
                  icon: const Icon(Icons.receipt_long_outlined),
                  label: const Text('全部记录'),
                ),
                // 活跃目标允许新增，归档目标只提供恢复与历史纠错。
                if (!goal.isArchived) ...<Widget>[
                  FilledButton.tonalIcon(
                    onPressed: _canAct ? () => _addRecord(goal) : null,
                    icon: const Icon(Icons.add),
                    label: const Text('记一次'),
                  ),
                  TextButton(
                    onPressed: _canAct
                        ? () => _act(
                            () => CheckinRepository.setGoalArchived(
                              goal.id,
                              true,
                            ),
                            '目标已归档',
                          )
                        : null,
                    child: const Text('归档'),
                  ),
                ] else
                  // 恢复不改变历史记录，之后才允许继续新增。
                  TextButton.icon(
                    onPressed: _canAct
                        ? () => _act(
                            () => CheckinRepository.setGoalArchived(
                              goal.id,
                              false,
                            ),
                            '已取消归档，目标可继续记录',
                          )
                        : null,
                    icon: const Icon(Icons.unarchive_outlined),
                    label: const Text('取消归档'),
                  ),
                // 删除对运行、归档目标都可用，避免归档后无法清理。
                TextButton.icon(
                  onPressed: _canAct ? () => _deleteGoal(goal) : null,
                  icon: const Icon(Icons.delete_outline),
                  label: const Text('删除'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

// #region 弹窗
/// 新建数值目标弹窗；只收集名称与最多3位小数的正目标，确认后由仓库保存。
class _GoalEditor extends StatefulWidget {
  /// 不接收旧目标，新建独立定义。
  const _GoalEditor({required this.onSave});
  final Future<void> Function(Map<String, Object?> values) onSave;

  /// 创建编辑状态。
  @override
  State<_GoalEditor> createState() => _GoalEditorState();
}

// 目标编辑状态：名称、单位与目标值输入，提交前统一校验。
class _GoalEditorState extends State<_GoalEditor> {
  // 三个输入控制器随弹窗释放。
  final TextEditingController _name = TextEditingController();
  final TextEditingController _unit = TextEditingController();
  final TextEditingController _target = TextEditingController();
  String? _error;
  bool _saving = false;
  bool _weekly = false;
  int _weekdayMask = 127;

  /// 释放输入控制器。
  @override
  void dispose() {
    _name.dispose();
    _unit.dispose();
    _target.dispose();
    super.dispose();
  }

  // 校验后返回已解析的目标值，非法输入留在弹窗。
  Future<void> _submit() async {
    // 表单提交期间不接受连点，避免同一目标被新建两次。
    if (_saving) return;
    final int? target = parseNumericAmount(_target.text);
    // 名称缺失留在原表单，不关闭后重新填写。
    if (_name.text.trim().isEmpty) {
      // 缺少名称只更新校验提示，保留其他已填字段。
      setState(() => _error = '请填写目标名称');
      return;
    }
    // 目标按千分之一精确解析，不把超过3位的小数截断后保存。
    if (target == null ||
        target <= 0 ||
        target > maxNumericAmount ||
        _weekdayMask == 0) {
      // 非法目标不关闭表单，用户可直接修正。
      setState(() => _error = '目标需为0.001至十亿，最多3位小数，并至少选择一个执行日');
      return;
    }
    // 输入快照在写入期间固定，错误不丢掉原表单。
    setState(() => _saving = true);
    // 共享保存回调必须完整成功，日历和记忆入口才返回新建成功。
    try {
      await widget.onSave({
        'name': _name.text.trim(),
        'unit': _unit.text.trim(),
        'target': target,
        'weekly': _weekly,
        'weekdayMask': _weekdayMask,
      });
      // 只有仓库成功才关闭，对话框取消不代表已新建。
      if (mounted) Navigator.of(context).pop(true);
    } // 保存异常留在表单，不制造已保存的空壳目标。
    catch (error) {
      // 失败保留名称、单位和目标值，用户可修正后重试。
      if (mounted) setState(() => _error = '未保存：$error');
    } finally {
      // 提交异常也必须恢复编辑和取消入口。
      if (mounted) setState(() => _saving = false);
    }
  }

  /// 编辑布局。
  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_saving,
    child: AlertDialog(
      title: const Text('新建数值目标'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            TextField(
              controller: _name,
              enabled: !_saving,
              decoration: const InputDecoration(labelText: '名称，如喝水'),
            ),
            TextField(
              controller: _unit,
              enabled: !_saving,
              decoration: const InputDecoration(labelText: '单位，如毫升'),
            ),
            NumericPlanFields(
              weekly: _weekly,
              mask: _weekdayMask,
              enabled: !_saving,
              onChanged:
                  (weekly, mask) => // 周期和执行日作为一组草稿更新，确认前不改变既有目标定义。
                  setState(() {
                    _weekly = weekly;
                    _weekdayMask = mask;
                  }),
            ),
            TextField(
              controller: _target,
              enabled: !_saving,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
              ),
              decoration: InputDecoration(
                labelText: _weekly ? '每周累计目标' : '执行日目标',
              ),
            ),
            // 错误与输入同屏，避免用户退出重填整份目标。
            if (_error != null)
              Text(
                _error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
          ],
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: _saving ? null : () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: _saving ? null : _submit,
          child: const Text('保存'),
        ),
      ],
    ),
  );
}

/// 数值记录弹窗；补记用日期选择，普通记录固定今天。
class _RecordEditor extends StatefulWidget {
  /// 传入要记录的目标，单位为展示文本。
  const _RecordEditor({required this.goal});

  /// 目标快照。
  final NumericGoal goal;

  /// 创建记录状态。
  @override
  State<_RecordEditor> createState() => _RecordEditorState();
}

// 数值记录状态：今天只取一次，补记日期与数量在提交时一起冻结。
class _RecordEditorState extends State<_RecordEditor> {
  // 今天只取一次，用户确认期间不会跨日变化。
  final DateTime _today = DateTime.now();
  late String _date = dateKey(_today);
  final TextEditingController _amount = TextEditingController();
  final TextEditingController _note = TextEditingController();
  bool _makeup = false;
  String? _error;

  /// 释放输入控制器。
  @override
  void dispose() {
    _amount.dispose();
    _note.dispose();
    super.dispose();
  }

  // 选择补记日期时限制在今天及以前，未来记录不参与统计。
  Future<void> _pickDate() async {
    final DateTime? picked = await showDatePicker(
      context: context,
      initialDate: _today,
      firstDate: DateTime(_today.year - 5),
      lastDate: _today,
    );
    // 取消保持原日期。
    if (picked == null) return;
    setState(() => _date = dateKey(picked));
  }

  // 校验后返回追加记录，补记标记随日期一起提交。
  void _submit() {
    final int? amount = parseNumericAmount(_amount.text);
    // 记录和目标共用精确千分单位，非法输入保留在表单内供修正。
    if (amount == null || amount <= 0 || amount > maxNumericAmount) {
      // 非法小数留在原表单并说明范围，不截断成另一个数值提交。
      setState(() => _error = '数值需为0.001至十亿，最多3位小数');
      return;
    }
    Navigator.of(context).pop(<String, Object?>{
      'date': _date,
      'amount': amount,
      'isMakeup': _makeup,
      'note': _note.text.trim(),
    });
  }

  /// 记录布局。
  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text('记录 ${widget.goal.name}'),
    content: SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          TextField(
            controller: _amount,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            decoration: InputDecoration(labelText: '本次增加（${widget.goal.unit}）'),
          ),
          SwitchListTile.adaptive(
            value: _makeup,
            title: const Text('这是补记'),
            subtitle: Text('所选日期：$_date'),
            // 补记开关只改变当前草稿，确认前不会改写已保存记录的口径。
            onChanged: (bool value) => setState(() => _makeup = value),
          ),
          // 只有补记才需要改日期；普通记录固定今天。
          if (_makeup)
            OutlinedButton.icon(
              onPressed: _pickDate,
              icon: const Icon(Icons.calendar_today),
              label: const Text('选择补记日期'),
            ),
          TextField(
            controller: _note,
            decoration: const InputDecoration(labelText: '备注（可选）'),
          ),
          // 校验或提交错误保持可见，用户可在同一表单修正数值后再提交。
          if (_error != null)
            Text(
              _error!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
        ],
      ),
    ),
    actions: <Widget>[
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(onPressed: _submit, child: const Text('保存记录')),
    ],
  );
}
// #endregion
