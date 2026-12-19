// 职责：日历汇总记忆数据，并通过记忆共享表单就地新增/修改日期事件。
// 入口CheckinCalendarSection；只存一份记忆数据，不把新建定义误当作打卡记录。
import 'dart:async';

import 'package:flutter/material.dart';

import 'checkin_domain.dart';
import 'checkin_repository.dart';
import 'checkin_page.dart';
import 'checkin_goal_records_page.dart';
import 'checkin_goal_domain.dart';
import 'day_memory_domain.dart';
import 'day_memory_repository.dart';
import 'day_memories_page.dart';
import 'checkin_create_memory.dart';

/// 与闹钟快照独立容错，记忆读取失败不让时间日历整页失效。
class CheckinCalendarSection extends StatefulWidget {
  /// 日期由时间日历传入，仅投影公历日，不保存第二份业务数据。
  const CheckinCalendarSection({
    super.key,
    required this.date,
    required this.active,
    this.onChanged,
  });
  final DateTime date;
  final bool active;
  final VoidCallback? onChanged;

  /// 当前查询和跳转锁由本区域管理，避免重复打开记忆路由。
  @override
  State<CheckinCalendarSection> createState() => _CheckinCalendarSectionState();
}

class _CheckinCalendarSectionState extends State<CheckinCalendarSection>
    with WidgetsBindingObserver {
  List<Map<String, Object?>> _records = [];
  List<DayMemory> _days = [];
  String? _error;
  bool _loading = true, _opening = false;
  int _revision = 0;

  /// 首次挂载时只读所选日，不初始化提醒或后台计时引擎。
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // 邻近标签的预构建不读取记忆库，首次切到日历再读取。
    if (widget.active) unawaited(_load());
  }

  /// 切选日即作废旧请求，晚返回结果不能混到另一天。
  @override
  void didUpdateWidget(covariant CheckinCalendarSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 同一天的20秒显示刷新不必重读记忆，选日变化才刷新。
    if (dateKey(oldWidget.date) != dateKey(widget.date) ||
        widget.active && !oldWidget.active)
      unawaited(_load());
  }

  /// 返回前台重读可见日期，记忆在其他入口修改后不会长期显示旧记录。
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 表单进行中不让权限弹窗的前台回调覆盖流程，关闭表单会统一重读。
    if (state == AppLifecycleState.resumed && widget.active && !_opening)
      unawaited(_load());
  }

  /// 离页移除观察者并让在途查询失效，不能向已卸载区域发布结果。
  @override
  void dispose() {
    _revision++;
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  /// 同一代次一起展示记录和日期事件，读取失败不冒充没有打卡。
  Future<void> _load() async {
    final revision = ++_revision;
    final date = dateKey(widget.date);
    // 新日期读取时清楚标记等待，不显示上一天可点击的记录。
    setState(() {
      _loading = true;
      _error = null;
    });
    // 记录和日期定义均读成功才发布完整投影，错误不伪装空数据。
    try {
      final records = await CheckinRepository.calendarRecords(date);
      final days = await DayMemoryRepository.list();
      // 查询代次和日期都仍有效才发布，避免快速切月后错认记录归属。
      if (!mounted || revision != _revision) return;
      // 仅应用本次所选日投影，不把只读展示写回记忆数据库。
      setState(() {
        _records = records;
        _days = days;
      });
    } // 读取失败只保留明确错误，不影响外层闹钟计划。
    catch (_) {
      // 失败只影响记忆区域，日历和闹钟计划继续可用。
      if (mounted && revision == _revision) setState(() => _error = '记忆数据读取失败');
    } finally {
      // 旧查询不能提前结束新日期的加载条。
      if (mounted && revision == _revision) setState(() => _loading = false);
    }
  }

  /// 所有修改入口都进入记忆页面，返回后重新读取真实记录。
  Future<void> _open({Map<String, Object?>? row, int? dayId}) async {
    // 导航期间不重复压路由，也不对加载中的旧记录执行操作。
    if (_opening || _loading || _error != null) return;
    final date = widget.date;
    // 锁从路由准备到返回，查询等待期间不会打开另一条记录。
    setState(() => _opening = true);
    try {
      Widget page;
      // 日期事件由记忆的唯一管理页编辑，不在时间侧弹出设定窗口。
      if (row == null) {
        page = DayMemoriesPage(focusId: dayId);
      } // 已打卡记录用原记忆详情，保留归档只读与纠错规则。
      else if (row['kind'] == 'sign') {
        // 传稳定项目身份和选中月份，归档记录仍按原页面只读规则显示。
        page = CheckinPage(
          initialItemId: row['owner_id'] as int,
          initialDate: date,
          archivedOnly: row['is_archived'] == 1,
        );
      } else {
        // 数值纠错复用记忆明细，先重读目标，避免打开已经被删除的身份。
        final goals = await CheckinRepository.listGoals();
        final goal = goals
            .where((item) => item.id == row['owner_id'])
            .firstOrNull;
        // 过期记录不能退回随便一个目标，必须明确刷新。
        if (goal == null) throw StateError('目标已变化，请刷新');
        final records = await CheckinRepository.listGoalRecords();
        page = CheckinGoalRecordsPage(
          goal: goal,
          records: records,
          initialDate: dateKey(date),
        );
      }
      // 读取完成后宿主仍在才导航，不用已经释放的context。
      if (!mounted) return;
      await Navigator.of(context)
          .push<void>(MaterialPageRoute(builder: (_) => page));
    } // 目标可能在路由准备时被删除，失败只提示重读，不创建替代项。
    catch (_) {
      // 打开失败不声称修改过记录，原数据始终留在记忆里。
      if (mounted)
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('记忆项目未能打开，请刷新后重试')));
    } finally {
      // 返回时间日历后刷新投影，纠错结果会立即反映到所选日。
      if (mounted) {
        // 先释放导航占用，再读取实际提交结果。
        setState(() => _opening = false);
        await _load();
        // 纠错可能增加或删除当日记录，通知月历重读同一数据源。
        if (mounted) widget.onChanged?.call();
      }
    }
  }

  /// 日历就地打开记忆共享表单，保存后留在所选日期更新结果。
  Future<void> _create() async {
    // 与记录导航共用入口锁，避免两个弹窗同时改变同一份投影。
    if (_opening || _loading) return;
    // 从类型选择起互斥，用户取消也统一释放。
    setState(() => _opening = true);
    // 类型选择、共享表单和取消统一兜底，关闭后仍留在本日历。
    try {
      await showCreateMemory(context, widget.date);
    } // 表单准备失败不能猜测为已经新增，后续重读以存储为准。
    catch (_) {
      // 准备表单失败没有记录写入，保留当前日历供用户重试。
      if (mounted)
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('新建入口暂不可用，请重试')));
    } finally {
      // 只刷新当前投影，不把用户送回记忆首页再返回。
      if (mounted) {
        // 解除新建锁后统一重读，不切换所选日期。
        setState(() => _opening = false);
        await _load();
        // 新定义或日期事件落库后，同步月历标记但不改变所选日期。
        if (mounted) widget.onChanged?.call();
      }
    }
  }

  /// 日历中的日期事件直接复用记忆编辑表单，保存后原地更新。
  Future<void> _editDay(DayMemory event) async {
    // 导航或读取期间不叠加另一个编辑窗口。
    if (_opening || _loading) return;
    // 锁覆盖编辑到回读，旧卡片无法同时启动第二次修改。
    setState(() => _opening = true);
    // 表单的写入错误留在表单，路由错误只影响此区域。
    try {
      await showDayMemoryEditor(context, item: event);
    } // 路由准备失败与表单保存失败分开，原定义不会因此被清空。
    catch (_) {
      // 不猜测路由异常代表保存成功，保留明确提示并重读。
      if (mounted)
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('纪念日表单未能打开，请重试')));
    } finally {
      // 宿主仍在才刷新同一所选日期，离页不产生迟到状态。
      if (mounted) {
        // 先释放路由锁，重新读取唯一的记忆定义。
        setState(() => _opening = false);
        await _load();
        // 修改日期或周年规则后月历必须重新投影，不能沿用旧事件标记。
        if (mounted) widget.onChanged?.call();
      }
    }
  }

  /// 分组显示当日事实与倒数日期，新建和修改复用记忆自己的表单。
  @override
  Widget build(BuildContext context) {
    final events = _days.where((day) => day.occursOn(widget.date)).toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                '${dateKey(widget.date)} · 记忆',
                style: Theme.of(context).textTheme.titleMedium,
              ),
            ),
            IconButton(
              tooltip: '刷新记忆记录',
              onPressed: _loading || _opening
                  ? null
                  : () async {
                      await _load();
                      // 显式刷新同时复核月历计数，其他入口修改后无需反复切月。
                      if (mounted) widget.onChanged?.call();
                    },
              icon: const Icon(Icons.refresh),
            ),
          ],
        ),
        Align(
          alignment: Alignment.centerLeft,
          child: FilledButton.tonalIcon(
            onPressed: _loading || _opening ? null : _create,
            icon: const Icon(Icons.add),
            label: const Text('新建记忆'),
          ),
        ),
        // 读取途中隐藏旧日期内容，失败显示重试而不是空态。
        if (_loading)
          const LinearProgressIndicator()
        // 记忆读取失败允许原地重试，不影响日期选择和其他工具。
        else if (_error != null)
          TextButton(
            onPressed: _openDisabled ? null : _load,
            child: Text('$_error，重试'),
          )
        else ...[
          // 当天没有事实记录时明确空态，未来倒数在下方另列。
          if (events.isEmpty && _records.isEmpty)
            const Padding(
              padding: EdgeInsets.all(12),
              child: Text('当天暂无记忆记录或纪念日'),
            ),
          // 当天日期事件优先展示，点击直接编辑而不是跨模块往返。
          for (final event in events)
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.event_outlined),
              title: Text(event.name),
              subtitle: Text(
                event.annual ? '每年纪念日 · ${event.date}' : '纪念日 · ${event.date}',
              ),
              trailing: const Icon(Icons.chevron_right),
              onTap: _opening ? null : () => _editDay(event),
            ),
          // 倒数日列表可直接看距离今天的天数，不必为了查看又切回记忆。
          for (final event in _days.where((item) => !events.contains(item)))
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.event_note_outlined),
              title: Text(event.name),
              subtitle: Text('${event.label(DateTime.now())} · ${event.date}'),
              trailing: IconButton(
                tooltip: '修改此纪念日',
                icon: const Icon(Icons.edit_outlined),
                onPressed: _opening ? null : () => _editDay(event),
              ),
            ),
          // 每笔数值仍逐条展示，避免把同日多次记录误合并为一笔。
          for (final row in _records)
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: Icon(
                row['kind'] == 'sign'
                    ? Icons.check_circle_outline
                    : Icons.add_chart,
              ),
              title: Text(row['name'] as String),
              subtitle: Text(
                '${row['kind'] == 'sign' ? '已打卡' : '+${formatNumericAmount(row['amount'] as int)}${row['unit']}'}${row['is_makeup'] == 1 ? ' · 补记' : ''}${(row['note'] as String).isEmpty ? '' : '\n${row['note']}'}',
              ),
              trailing: const Icon(Icons.chevron_right),
              onTap: _opening ? null : () => _open(row: row),
            ),
          // 全部倒数仍由记忆管理入口打开，时间不增加第二套设定。
          TextButton.icon(
            onPressed: _opening ? null : () => _open(),
            icon: const Icon(Icons.event_note_outlined),
            label: const Text('到记忆查看全部倒数日 / 纪念日'),
          ),
        ],
      ],
    );
  }

  /// 读取错误仍允许重试，仅导航占用时暂时禁用。
  bool get _openDisabled => _opening;
}
