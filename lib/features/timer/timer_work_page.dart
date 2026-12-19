// ─────────────────────────────────────────────────────────────
// 文件：lib/features/timer/timer_work_page.dart
// 职责：排班日历（81/83）与上下班打卡记工时（82）、月度工时报表导出 Excel（84）。
// 对外入口：TimerWorkPage。
// 取舍：排班周期、每日覆盖与工时会话都只保存在 timer.db v11 的独立表，不改倒计时/闹钟/历史；
//       工时只在用户点「下班打卡」后结算；午休自动扣除仅对毛时长 ≥5 小时的会话扣 60 分钟；
//       导出采用最小 OOXML .xlsx（已有 archive 包手写，无新依赖），只读已结算会话。
// ─────────────────────────────────────────────────────────────

import 'dart:async';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import 'timer_work_domain.dart';
import 'timer_prefs.dart';
import 'timer_work_report.dart';
import 'timer_work_repository.dart';
import 'timer_work_reminder.dart';

// #region 页面骨架
/// 排班与工时页：三个标签页共用页面状态，任何写入都重新读取数据库。
class TimerWorkPage extends StatefulWidget {
  /// 构造：无业务参数，状态由页面自行加载。
  const TimerWorkPage({super.key});

  /// 创建排班与工时状态。
  @override
  State<TimerWorkPage> createState() => _TimerWorkPageState();
}

/// 排班与工时页状态：排班周期、覆盖、会话、当前月份与忙碌标记。
class _TimerWorkPageState extends State<TimerWorkPage> {
  ShiftPattern? _pattern;
  Map<String, ShiftOverride> _overrides = <String, ShiftOverride>{};
  List<WorkSession> _sessions = <WorkSession>[];
  bool _loading = true;
  bool _busy = false;
  String? _error;
  // 排班日历与工时报表各自显示月份，互不改写对方的选择。
  late DateTime _calendarMonth = DateTime(DateTime.now().year, DateTime.now().month);
  late String _month = workDateKey(DateTime.now()).substring(0, 7);
  // 上班提醒时间（本地 HH:mm）：null 表示未开启；按上班日提前提醒，不自动修改排班。
  TimeOfDay? _reminderTime;
  Timer? _ticker;

  /// 页面创建后读取排班、覆盖与全部工时记录。
  @override
  void initState() {
    super.initState();
    unawaited(_load());
    // 只有存在未下班会话时才需要定时刷新已上班时长；没有则不做无谓重建。
    _ticker = Timer.periodic(const Duration(seconds: 20), (_) {
      // 页面已销毁或没有未下班会话时跳过刷新。
      if (!mounted || !_sessions.any((WorkSession s) => s.isOpen)) return;
      setState(() {});
    });
  }

  /// 释放定时器并释放可能存在的输入资源。
  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }

  /// 从数据库重读排班、覆盖与会话；读取失败保留界面并给出错误原因。
  Future<void> _load() async {
    try {
      final List<Object?> values = await Future.wait<Object?>(<Future<Object?>>[
        TimerWorkRepository.loadPattern(),
        TimerWorkRepository.loadOverrides(),
        TimerWorkRepository.listSessions(),
        TimerPrefsRepository.read('work_reminder_time'),
      ]);
      // 读取期间页面可能已关闭，此时不再更新 State。
      if (!mounted) return;
      setState(() {
        _pattern = values[0] as ShiftPattern?;
        _overrides = values[1] as Map<String, ShiftOverride>;
        _sessions = values[2] as List<WorkSession>;
        _reminderTime = decodeWorkReminderTime(values[3] as String?);
        _loading = false;
        _error = null;
      });
    } catch (error) {
      // 读取失败时结束加载并显示可重试提示。
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '读取排班/工时失败：$error';
      });
    }
  }

  /// 统一写操作锁：执行一次写入并刷新；错误显示在界面上而不假装成功。
  Future<void> _run(String failure, Future<void> Function() action) async {
    // 正在保存/导出时忽略重复入口，避免两次并发写入。
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action();
      await _load();
    } catch (error) {
      // 写入失败只提示并恢复按钮，保留原排班/会话数据。
      if (mounted) setState(() => _error = '$failure：$error');
    } finally {
      // 无论成功失败都释放操作锁。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 按当前排班、覆盖与提醒时间重排未来 14 天的上班提醒；未开启时取消本模块通知。
  Future<void> _syncReminder() async {
    final TimeOfDay? time = _reminderTime;
    try {
      // 未设置提醒时间时只取消本模块之前的通知，不改排班数据。
      if (time == null) {
        await TimerWorkReminderService.cancelAll();
        return;
      }
      final int count = await TimerWorkReminderService.reschedule(
        pattern: _pattern,
        overrides: _overrides,
        reminderTime: time,
      );
      // 异步调度期间页面可能已关闭，此时不再提示。
      if (mounted) {
        _showMessage(count > 0 ? '已安排未来 14 天中 $count 个上班日的提醒' : '未来 14 天没有上班日需要提醒');
      }
    } catch (error) {
      // 通知插件或时区失败只提示，排班与工时数据仍已保存。
      if (mounted) _showMessage('上班提醒安排失败：$error');
    }
  }

  /// 选择上班提醒时间并保存到 timer_prefs，随后申请权限并重排提醒。
  Future<void> _editReminder() async {
    // 保存/加载中不叠加时间选择器。
    if (_busy || _loading) return;
    final TimeOfDay? picked = await showTimePicker(
      context: context,
      initialTime: _reminderTime ?? const TimeOfDay(hour: 7, minute: 30),
    );
    // 用户取消时间选择时保持原提醒设置。
    if (picked == null || !mounted) return;
    setState(() => _busy = true);
    try {
      final bool granted = await TimerWorkReminderService.requestPermissionIfNeeded();
      await TimerPrefsRepository.write('work_reminder_time', encodeWorkReminderTime(picked));
      // 页面已关闭时仍写入设置，但不更新状态或提示。
      if (!mounted) return;
      setState(() => _reminderTime = picked);
      // 权限被拒绝时明确说明提醒可能不送达，不假装已经送达。
      if (!granted) _showMessage('系统通知权限未开启，上班提醒可能不会送达');
    } catch (error) {
      // 保存偏好失败时提示原因并恢复按钮。
      if (mounted) _showMessage('保存上班提醒失败：$error');
      return;
    } finally {
      // 保存过程结束后先释放按钮，再重排通知。
      if (mounted) setState(() => _busy = false);
    }
    await _syncReminder();
  }

  /// 关闭上班提醒：删除偏好并取消本模块全部待触发通知，排班保持不变。
  Future<void> _clearReminder() async {
    // 忙碌中不叠加写入。
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await TimerPrefsRepository.remove('work_reminder_time');
      if (mounted) setState(() => _reminderTime = null);
      await TimerWorkReminderService.cancelAll();
      if (mounted) _showMessage('已关闭上班提醒');
    } catch (error) {
      // 取消失败时提示，原设置仍在偏好中可再次关闭。
      if (mounted) _showMessage('关闭上班提醒失败：$error');
    } finally {
      // 无论成功失败都释放按钮。
      if (mounted) setState(() => _busy = false);
    }
  }
// #endregion

  // #region 排班日历
  /// 打开排班周期设置弹窗：编辑起始日期、周期天数与每天班次标签。
  Future<void> _editPattern() async {
    // 保存/加载中不叠加弹窗。
    if (_busy || _loading) return;
    final ShiftPattern? result = await showDialog<ShiftPattern>(
      context: context,
      builder: (_) => _ShiftPatternDialog(initial: _pattern),
    );
    // 用户取消时保持原排班不变。
    if (result == null || !mounted) return;
    await _run('保存排班失败', () => TimerWorkRepository.savePattern(result));
    // 保存期间页面可能已关闭，此时不再提示。
    if (mounted && _error == null) _showMessage('排班已保存');
    // 排班变化后按新周期重排未来 14 天的上班提醒（未开启提醒时为空操作）。
    if (mounted) await _syncReminder();
  }

  /// 打开某天的手工覆盖面板：请假/调休/休息或清除恢复原排班。
  Future<void> _editDay(DateTime date) async {
    // 保存中不叠加弹层。
    if (_busy) return;
    final String key = workDateKey(date);
    final ShiftOverride? existing = _overrides[key];
    final List<String> scheduled = _pattern == null
        ? const <String>[]
        : shiftLabelsOnDate(_pattern!, date);
    final _DayOverrideResult? result = await showModalBottomSheet<_DayOverrideResult>(
      context: context,
      isScrollControlled: true,
      builder: (_) => _ShiftDaySheet(
        dateKey: key,
        scheduled: scheduled,
        existing: existing,
      ),
    );
    // 用户取消面板时不做任何修改。
    if (result == null || !mounted) return;
    await _run('保存覆盖失败', () async {
      // kind 为空表示清除当天的手工覆盖，恢复按排班周期显示。
      if (result.kind == null) {
        await TimerWorkRepository.deleteOverride(key);
      } else {
        await TimerWorkRepository.setOverride(
          date: key,
          kind: result.kind!,
          note: result.note,
        );
      }
    });
    // 请假/调休/休息会改变哪些天需要提醒，保存后同步重排。
    if (mounted) await _syncReminder();
  }

  /// 返回包含 [month] 的月历周列表：周一为首列，空格为 null。
  List<List<int?>> _monthWeeks(DateTime month) {
    final int days = DateTime(month.year, month.month + 1, 0).day;
    final int firstWeekday = DateTime(month.year, month.month, 1).weekday;
    final List<List<int?>> weeks = <List<int?>>[];
    List<int?> week = List<int?>.filled(7, null);
    int column = firstWeekday - 1;
    // 从 1 号排到月末，每排满七格收成一周。
    for (int day = 1; day <= days; day++) {
      week[column] = day;
      column++;
      // 列走到末尾说明本周排满，开启下一周。
      if (column == 7) {
        weeks.add(week);
        week = List<int?>.filled(7, null);
        column = 0;
      }
    }
    // 最后一行未满也保留，空位显示为空白。
    if (column != 0) weeks.add(week);
    return weeks;
  }

  /// 排班日历标签页：月份导航 + 本月统计 + 月历网格 + 设置入口。
  Widget _buildSchedule(ThemeData theme) {
    final ShiftPattern? pattern = _pattern;
    final int days = DateTime(_calendarMonth.year, _calendarMonth.month + 1, 0).day;
    int workDays = 0;
    int restDays = 0;
    int leaveDays = 0;
    int compDays = 0;
    int nightDays = 0;
    // 统计本月每天的最终班次归属：上班/休息/请假/调休。
    for (int d = 1; d <= days; d++) {
      final DateTime date = DateTime(_calendarMonth.year, _calendarMonth.month, d);
      final ShiftOverride? override = _overrides[workDateKey(date)];
      final List<String> dayLabels = pattern == null
          ? const <String>[]
          : effectiveShiftLabels(pattern, _overrides, date);
      // 当天最终班次含「夜」字即计一个夜班日（请假/调休/休息覆盖后不再算夜班）。
      if (dayLabels.any((String label) => label.contains('夜'))) nightDays++;
      // 有覆盖时按类型计数，不再按原排班算上班。
      if (override != null) {
        if (override.kind == ShiftOverrideKind.leave) {
          leaveDays++;
        } else if (override.kind == ShiftOverrideKind.compensatory) {
          compDays++;
        } else {
          restDays++;
        }
        continue;
      }
      // 无覆盖时看排班周期是否有非休息班次。
      if (pattern == null) {
        restDays++;
      } else if (isWorkDay(pattern, _overrides, date)) {
        workDays++;
      } else {
        restDays++;
      }
    }
    final List<List<int?>> weeks = _monthWeeks(_calendarMonth);
    return ListView(
      padding: const EdgeInsets.all(16),
      children: <Widget>[
        // 天气/排版提示：没有排班周期时先引导设置，不显示空白日历。
        if (pattern == null)
          Card(
            margin: const EdgeInsets.only(bottom: 12),
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  const Text('还没有排班周期。先设置周期起始日期和每天班次，日历会按周期自动循环。'),
                  const SizedBox(height: 12),
                  FilledButton.icon(
                    onPressed: _busy ? null : _editPattern,
                    icon: const Icon(Icons.edit_calendar_outlined),
                    label: const Text('设置排班周期'),
                  ),
                ],
              ),
            ),
          ),
        Card(
          margin: const EdgeInsets.only(bottom: 12),
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    IconButton(
                      tooltip: '上个月',
                      onPressed: () => setState(() {
                        _calendarMonth = DateTime(_calendarMonth.year, _calendarMonth.month - 1);
                      }),
                      icon: const Icon(Icons.chevron_left),
                    ),
                    Expanded(
                      child: Text(
                        '${_calendarMonth.year} 年 ${_calendarMonth.month} 月',
                        textAlign: TextAlign.center,
                        style: theme.textTheme.titleLarge,
                      ),
                    ),
                    IconButton(
                      tooltip: '下个月',
                      onPressed: () => setState(() {
                        _calendarMonth = DateTime(_calendarMonth.year, _calendarMonth.month + 1);
                      }),
                      icon: const Icon(Icons.chevron_right),
                    ),
                  ],
                ),
                Text(
                  '本月：上班 $workDays 天 · 夜班 $nightDays 天 · 休息 $restDays 天 · 请假 $leaveDays 天 · 调休 $compDays 天',
                  style: theme.textTheme.bodySmall,
                ),
                if (pattern != null) ...<Widget>[
                  const SizedBox(height: 4),
                  Text(
                    '周期：${pattern.startDate} 起 ${pattern.cycle.length} 天循环'
                    '${pattern.cycle.asMap().entries.map((MapEntry<int, List<String>> e) => ' 第${e.key + 1}天 ${e.value.isEmpty ? '休' : e.value.join('/')}').join()}',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
                const SizedBox(height: 6),
                Align(
                  alignment: Alignment.centerRight,
                  child: OutlinedButton.icon(
                    onPressed: _busy || _loading ? null : _editPattern,
                    icon: const Icon(Icons.edit_calendar_outlined, size: 18),
                    label: Text(pattern == null ? '设置排班周期' : '修改排班周期'),
                  ),
                ),
                const SizedBox(height: 4),
                // 上班提醒：设置后只在上班日到点发本地通知，请假/调休/休息不提醒。
                if (_reminderTime == null)
                  Align(
                    alignment: Alignment.centerLeft,
                    child: OutlinedButton.icon(
                      onPressed: _busy || _loading ? null : _editReminder,
                      icon: const Icon(Icons.alarm_add_outlined, size: 18),
                      label: const Text('设置上班提醒（仅上班日）'),
                    ),
                  )
                else
                  Row(
                    children: <Widget>[
                      Expanded(
                        child: Text(
                          '上班提醒：每天 ${_reminderTime!.hour.toString().padLeft(2, '0')}:${_reminderTime!.minute.toString().padLeft(2, '0')}（仅上班日，提前 14 天排程）',
                          style: theme.textTheme.bodySmall,
                        ),
                      ),
                      TextButton(
                        onPressed: _busy ? null : _editReminder,
                        child: const Text('修改'),
                      ),
                      TextButton(
                        onPressed: _busy ? null : _clearReminder,
                        child: const Text('关闭'),
                      ),
                    ],
                  ),
                const SizedBox(height: 8),
                Row(
                  children: <Widget>[
                    // 星期表头与下方七列网格一一对齐。
                    for (final String label in <String>['一', '二', '三', '四', '五', '六', '日'])
                      Expanded(
                        child: Center(
                          child: Text(
                            label,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 4),
                // 逐周渲染日期格。
                for (final List<int?> week in weeks)
                  Row(
                    children: <Widget>[
                      // 一周七格，空位占位保持列宽。
                      for (final int? day in week)
                        Expanded(
                          child: day == null
                              ? const SizedBox(height: 68)
                              : _dayCell(theme, day, pattern),
                        ),
                    ],
                  ),
              ],
            ),
          ),
        ),
        Text(
          '点任意一天可记录「请假 / 调休 / 休息」或清除覆盖（手工覆盖优先于排班周期）；'
          '排班只按本地日期循环，起止日期之外不显示班次；所有记录只保存在本机。',
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
      ],
    );
  }

  /// 构建月历中的一天：显示日号与最终班次（或覆盖标签），点击打开当天覆盖面板。
  Widget _dayCell(ThemeData theme, int day, ShiftPattern? pattern) {
    final DateTime date = DateTime(_calendarMonth.year, _calendarMonth.month, day);
    final String key = workDateKey(date);
    final ShiftOverride? override = _overrides[key];
    final List<String> labels = pattern == null
        ? const <String>[]
        : effectiveShiftLabels(pattern, _overrides, date);
    final bool isToday = key == workDateKey(DateTime.now());
    // 背景色按覆盖类型或上班日区分，便于一眼看出上不上班。
    final Color? background = override != null
        ? override.kind == ShiftOverrideKind.leave
            ? Colors.orange.shade100
            : override.kind == ShiftOverrideKind.compensatory
                ? Colors.blue.shade100
                : Colors.grey.shade200
        : (pattern != null && isWorkDay(pattern, _overrides, date)
            ? theme.colorScheme.primaryContainer.withValues(alpha: 0.45)
            : null);
    return InkWell(
      borderRadius: BorderRadius.circular(6),
      onTap: _busy ? null : () => _editDay(date),
      child: Container(
        height: 68,
        margin: const EdgeInsets.all(1),
        padding: const EdgeInsets.all(3),
        decoration: BoxDecoration(
          color: background,
          borderRadius: BorderRadius.circular(6),
          border: isToday ? Border.all(color: theme.colorScheme.primary, width: 1.5) : null,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(
              '$day',
              style: theme.textTheme.bodySmall?.copyWith(
                fontWeight: isToday ? FontWeight.w700 : FontWeight.w600,
              ),
            ),
            // 班次标签可能多个，用小号字换行/裁切显示，避免撑出格子。
            Expanded(
              child: Text(
                labels.isEmpty ? '' : labels.join('/'),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.labelSmall?.copyWith(
                  color: override != null
                      ? (override.kind == ShiftOverrideKind.leave
                          ? Colors.deepOrange.shade800
                          : override.kind == ShiftOverrideKind.compensatory
                              ? Colors.blue.shade800
                              : Colors.black54)
                      : theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
  // #endregion

  // #region 上下班打卡
  /// 显示一条简短提示；页面已关闭时不使用失效的 context。
  void _showMessage(String text) {
    // 没有挂载时不再提示，避免异步回调访问失效的 ScaffoldMessenger。
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(text), duration: const Duration(seconds: 2)),
    );
  }

  /// 上班打卡：成功后刷新会话并提示，失败返回错误原因。
  Future<void> _clockIn() async {
    await _run('上班打卡失败', () async {
      await TimerWorkRepository.clockIn();
    });
    // 只在没有错误时提示成功，避免把失败说成已打卡。
    if (mounted && _error == null) _showMessage('已上班打卡');
  }

  /// 下班打卡：弹窗确认可填写备注后结算当前会话并自动扣除午休。
  Future<void> _clockOut(WorkSession open) async {
    // 保存中不叠加弹窗。
    if (_busy) return;
    final TextEditingController note = TextEditingController();
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: const Text('下班打卡'),
        content: TextField(
          controller: note,
          maxLength: 200,
          decoration: const InputDecoration(
            labelText: '备注（可选）',
            border: OutlineInputBorder(),
          ),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('确认下班'),
          ),
        ],
      ),
    );
    final String noteText = note.text.trim();
    note.dispose();
    // 用户取消时保持上班状态，不写任何数据。
    if (confirmed != true || !mounted) return;
    setState(() => _busy = true);
    try {
      final WorkSession done = await TimerWorkRepository.clockOut(note: noteText);
      await _load();
      // 保存期间页面可能已关闭，此时不再提示。
      if (mounted) {
        _showMessage(
          '已下班：净工时 ${formatWorkDuration(done.netMinutes)}（毛时长 ${formatWorkDuration(done.grossMinutes ?? 0)}，午休扣除 ${done.breakMinutes} 分钟）',
        );
      }
    } catch (error) {
      // 下班结算失败时提示原因，保留未下班会话。
      if (mounted) setState(() => _error = '下班打卡失败：$error');
    } finally {
      // 无论成功失败都恢复按钮可用状态。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 删除一条工时会话（先确认）；未下班会话删除等同放弃本次打卡。
  Future<void> _deleteSession(WorkSession session) async {
    final int? id = session.id;
    // 未落库或忙碌中的会话不能删除。
    if (_busy || id == null) return;
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: Text(session.isOpen ? '放弃本次上班打卡？' : '删除这条工时记录？'),
        content: Text(session.isOpen
            ? '这条还未下班的打卡记录会被删除，之后需要重新上班打卡。'
            : '${workDateKey(session.start)} ${formatWorkClock(session.startMs)} 的工时记录会被删除，不可恢复。'),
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
    // 用户取消时保持原记录。
    if (confirmed != true || !mounted) return;
    setState(() => _busy = true);
    try {
      await TimerWorkRepository.deleteSession(id);
      await _load();
    } catch (error) {
      // 删除失败显示原因并保留记录。
      if (mounted) setState(() => _error = '删除工时记录失败：$error');
    } finally {
      // 恢复按钮可用状态。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 编辑一条已结算会话的备注；只改备注不改上下班时间或午休扣除。
  Future<void> _editNote(WorkSession session) async {
    final int? id = session.id;
    // 未落库或忙碌时不能编辑备注。
    if (_busy || id == null) return;
    final TextEditingController note = TextEditingController(text: session.note);
    final String? result = await showDialog<String>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: const Text('编辑工时备注'),
        content: TextField(
          controller: note,
          maxLength: 200,
          decoration: const InputDecoration(labelText: '备注', border: OutlineInputBorder()),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(note.text),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    note.dispose();
    // 用户取消时保持原备注不变。
    if (result == null || !mounted) return;
    setState(() => _busy = true);
    try {
      await TimerWorkRepository.updateNote(id, result);
      await _load();
    } catch (error) {
      // 备注保存失败时只提示，不修改原记录。
      if (mounted) setState(() => _error = '保存备注失败：$error');
    } finally {
      // 恢复按钮可用状态。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 上下班打卡标签页：当前打卡状态 + 本月汇总 + 已结算会话列表。
  Widget _buildClock(ThemeData theme) {
    final WorkSession? open = _sessions.where((WorkSession s) => s.isOpen).firstOrNull;
    final WorkMonthSummary summary = buildWorkMonthSummary(_sessions, _month);
    final DateTime start = DateTime(_month == '' ? DateTime.now().year : int.parse(_month.substring(0, 4)), int.parse(_month.substring(5, 7)));
    // 今日班次提示来自排班与覆盖；没有排班时显示未设置。
    final List<String> todayLabels = _pattern == null
        ? const <String>[]
        : effectiveShiftLabels(_pattern!, _overrides, DateTime.now());
    final int elapsedMinutes = open == null
        ? 0
        : ((DateTime.now().millisecondsSinceEpoch - open.startMs) ~/ 60000).clamp(0, 1000000);
    return ListView(
      padding: const EdgeInsets.all(16),
      children: <Widget>[
        Card(
          margin: const EdgeInsets.only(bottom: 12),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Text('上下班打卡', style: theme.textTheme.titleLarge),
                const SizedBox(height: 8),
                Text(
                  todayLabels.isEmpty
                      ? '今日班次：未设置排班或今天休息'
                      : '今日班次：${todayLabels.join(' / ')}',
                  style: theme.textTheme.bodySmall,
                ),
                const SizedBox(height: 12),
                // 当前未下班时显示已上班起止与实时时长，否则提示尚未上班。
                if (open == null)
                  const Text('当前未上班。点击下方按钮记录上班时间；下班后再点下班结算工时。')
                else ...<Widget>[
                  Text('已上班：${formatWorkClock(open.startMs)} 起'),
                  const SizedBox(height: 4),
                  Text(
                    '已过 ${formatWorkDuration(elapsedMinutes)}（按手机当前时间估算）',
                    style: theme.textTheme.titleMedium?.copyWith(color: theme.colorScheme.primary),
                  ),
                  const SizedBox(height: 4),
                  const Text('下班打卡时会按毛时长自动扣除午休：毛时长 ≥5 小时扣 60 分钟，不足 5 小时不扣。'),
                ],
                const SizedBox(height: 12),
                FilledButton.icon(
                  onPressed: _busy ? null : (open == null ? _clockIn : () => _clockOut(open)),
                  icon: Icon(open == null ? Icons.play_arrow : Icons.stop),
                  label: Text(open == null ? '上班打卡' : '下班打卡'),
                ),
              ],
            ),
          ),
        ),
        Card(
          margin: const EdgeInsets.only(bottom: 12),
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    IconButton(
                      tooltip: '上个月',
                      onPressed: () => setState(() => _month = _shiftMonth(_month, -1)),
                      icon: const Icon(Icons.chevron_left),
                    ),
                    Expanded(
                      child: Text(
                        '$_month 工时',
                        textAlign: TextAlign.center,
                        style: theme.textTheme.titleMedium,
                      ),
                    ),
                    IconButton(
                      tooltip: '下个月',
                      onPressed: () => setState(() => _month = _shiftMonth(_month, 1)),
                      icon: const Icon(Icons.chevron_right),
                    ),
                  ],
                ),
                Text(
                  '已出勤 ${summary.workedDays} 天 · 净工时 ${formatWorkDuration(summary.totalNetMinutes)}（${(summary.totalNetMinutes / 60).toStringAsFixed(2)} 小时）',
                  style: theme.textTheme.bodyMedium,
                ),
                const SizedBox(height: 4),
                Text(
                  '毛时长 ${formatWorkDuration(summary.totalGrossMinutes)} · 午休扣除 ${summary.totalBreakMinutes} 分钟 · 已结算 ${summary.closedSessions.length} 条',
                  style: theme.textTheme.bodySmall,
                ),
                const SizedBox(height: 6),
                Text(
                  '按上班打卡的本地日期归属月份；未下班会话不计入汇总。今天日期 ${workDateKey(DateTime.now())}，当前月起始 ${workDateKey(start)}。',
                  style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                ),
              ],
            ),
          ),
        ),
        // 本月已结算会话明细；无记录时明确提示。
        if (summary.closedSessions.isEmpty)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 16),
            child: Text('这个月还没有已结算的上下班记录。'),
          )
        else
          // 每条会话显示日期、起止、净工时与午休扣除，菜单可编辑备注或删除。
          for (final WorkSession session in summary.closedSessions)
            Card(
              margin: const EdgeInsets.only(bottom: 6),
              child: ListTile(
                title: Text(
                  '${workDateKey(session.start)} ${weekdayLabel(session.start)}'
                  '${session.crossesMidnight ? '（跨日）' : ''}',
                ),
                subtitle: Text(
                  '${formatWorkClock(session.startMs)} - ${session.end == null ? '未下班' : formatWorkClock(session.endMs!)}'
                  ' · 净工时 ${formatWorkDuration(session.netMinutes)}'
                  ' · 午休扣除 ${session.breakMinutes} 分'
                  '${session.note.isEmpty ? '' : '\n${session.note}'}',
                ),
                isThreeLine: session.note.isNotEmpty,
                trailing: PopupMenuButton<String>(
                  tooltip: '工时记录操作',
                  enabled: !_busy,
                  onSelected: (String action) {
                    // 菜单只分派编辑备注与删除，删除仍走确认。
                    if (action == 'note') {
                      unawaited(_editNote(session));
                    } else if (action == 'delete') {
                      unawaited(_deleteSession(session));
                    }
                  },
                  itemBuilder: (_) => const <PopupMenuEntry<String>>[
                    PopupMenuItem<String>(value: 'note', child: Text('编辑备注')),
                    PopupMenuItem<String>(value: 'delete', child: Text('删除')),
                  ],
                ),
              ),
            ),
        // 未下班会话不进入月度汇总，单独列出并给出删除入口以便纠正误打卡。
        if (open != null)
          Card(
            margin: const EdgeInsets.only(top: 8),
            child: ListTile(
              leading: const Icon(Icons.hourglass_bottom),
              title: Text('未下班：${workDateKey(open.start)} ${formatWorkClock(open.startMs)} 上班'),
              subtitle: const Text('这条记录尚未结算，不计入月度汇总'),
              trailing: IconButton(
                tooltip: '放弃本次打卡',
                onPressed: _busy ? null : () => _deleteSession(open),
                icon: const Icon(Icons.delete_outline),
              ),
            ),
          ),
      ],
    );
  }

  /// 按自然月加减月份键 yyyy-MM；用年份/月份构造保证跨年正确。
  String _shiftMonth(String month, int delta) {
    final int year = int.parse(month.substring(0, 4));
    final int m = int.parse(month.substring(5, 7));
    final DateTime shifted = DateTime(year, m + delta);
    return '${shifted.year.toString().padLeft(4, '0')}-${shifted.month.toString().padLeft(2, '0')}';
  }
  // #endregion

  // #region 工时报表与导出
  /// 导出当前月份工时报表为 .xlsx 并交给系统保存器；取消或失败不改动任何数据。
  Future<void> _exportMonth() async {
    // 正在保存时不允许重复导出，避免叠加系统保存器。
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final List<int> bytes = encodeWorkReportXlsx(_sessions, _month);
      final Uri? saved = await FilePicker.saveFile(
        fileName: workReportFileName(_month),
        bytes: Uint8List.fromList(bytes),
        mimeType: 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
        dialogTitle: '保存 $_month 工时报表 Excel',
      );
      // 保存器取消时提示用户未导出，不把取消说成已保存。
      if (mounted) _showMessage(saved == null ? '已取消导出工时报表' : '已保存 $_month 工时报表 Excel');
    } catch (error) {
      // 生成或保存失败时提示原因，工时记录保持不变。
      if (mounted) setState(() => _error = '导出工时报表失败：$error');
    } finally {
      // 无论成功取消都释放操作锁。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 工时报表标签页：月度摘要 + 每日净工时条形 + Excel 导出按钮 + 口径说明。
  Widget _buildReport(ThemeData theme) {
    final WorkMonthSummary summary = buildWorkMonthSummary(_sessions, _month);
    // 按上班日期归集每天净工时，用于下方简单条形对比。
    final Map<String, int> perDay = <String, int>{};
    // 逐条已结算会话累加到上班日期。
    for (final WorkSession session in summary.closedSessions) {
      final String key = workDateKey(session.start);
      perDay[key] = (perDay[key] ?? 0) + session.netMinutes;
    }
    final List<MapEntry<String, int>> days = perDay.entries.toList()
      ..sort((MapEntry<String, int> a, MapEntry<String, int> b) => a.key.compareTo(b.key));
    final int maxDay = days.isEmpty ? 0 : days.map((MapEntry<String, int> e) => e.value).reduce((int a, int b) => a > b ? a : b);
    return ListView(
      padding: const EdgeInsets.all(16),
      children: <Widget>[
        Card(
          margin: const EdgeInsets.only(bottom: 12),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Text('$_month 工时报表', style: theme.textTheme.titleLarge),
                const SizedBox(height: 8),
                Text(
                  '净工时 ${formatWorkDuration(summary.totalNetMinutes)} · ${(summary.totalNetMinutes / 60).toStringAsFixed(2)} 小时',
                  style: theme.textTheme.titleMedium?.copyWith(color: theme.colorScheme.primary),
                ),
                const SizedBox(height: 4),
                Text('出勤 ${summary.workedDays} 天 · 毛时长 ${formatWorkDuration(summary.totalGrossMinutes)} · 午休扣除 ${summary.totalBreakMinutes} 分钟'),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: <Widget>[
                    OutlinedButton.icon(
                      onPressed: () => setState(() => _month = _shiftMonth(_month, -1)),
                      icon: const Icon(Icons.chevron_left, size: 18),
                      label: const Text('上个月'),
                    ),
                    OutlinedButton.icon(
                      onPressed: () => setState(() => _month = _shiftMonth(_month, 1)),
                      icon: const Icon(Icons.chevron_right, size: 18),
                      label: const Text('下个月'),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                FilledButton.icon(
                  onPressed: _busy ? null : _exportMonth,
                  icon: const Icon(Icons.table_view_outlined),
                  label: const Text('导出 Excel（.xlsx）'),
                ),
              ],
            ),
          ),
        ),
        if (days.isEmpty)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 16),
            child: Text('这个月没有已结算工时，导出的 Excel 只有表头与合计行。'),
          )
        else
          Card(
            margin: const EdgeInsets.only(bottom: 12),
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  const Text('每日净工时'),
                  const SizedBox(height: 8),
                  // 每天一行：日期 + 条形 + 净工时文本，条形最大宽度按本月最大日归一。
                  for (final MapEntry<String, int> day in days)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 3),
                      child: Row(
                        children: <Widget>[
                          SizedBox(width: 46, child: Text(shortWorkDate(day.key), style: theme.textTheme.bodySmall)),
                          Expanded(
                            child: ClipRRect(
                              borderRadius: BorderRadius.circular(3),
                              child: LinearProgressIndicator(
                                value: maxDay <= 0 ? 0 : day.value / maxDay,
                                minHeight: 8,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          SizedBox(
                            width: 84,
                            child: Text(formatWorkDuration(day.value), textAlign: TextAlign.right, style: theme.textTheme.bodySmall),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
          ),
        Text(
          '口径：只汇总已打下班卡的会话，按上班打卡的本地日期归属月份；未下班会话不计入。'
          '毛时长 = 下班时间 − 上班时间（分钟取整）；毛时长 ≥5 小时自动扣 60 分钟午休，不足 5 小时不扣；'
          '导出的 xlsx 包含全部已结算明细与合计行，数值可直接在 Excel/WPS 中求和；不包含未下班会话、工资或加班倍率。',
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
      ],
    );
  }
  // #endregion

  /// 页面布局：三标签（排班日历 / 上下班打卡 / 工时报表）+ 读取状态。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return DefaultTabController(
      length: 3,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('排班与工时'),
          bottom: const TabBar(
            tabs: <Widget>[
              Tab(text: '排班日历'),
              Tab(text: '上下班打卡'),
              Tab(text: '工时报表'),
            ],
          ),
        ),
        body: SafeArea(
          child: Column(
            children: <Widget>[
              // 首次加载显示进度条，不阻塞标签框架。
              if (_loading) const LinearProgressIndicator(minHeight: 2),
              // 有错误时显示原因与重试按钮，保留已加载数据。
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 6, 12, 0),
                  child: Row(
                    children: <Widget>[
                      Expanded(
                        child: Text(
                          _error!,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.error,
                          ),
                        ),
                      ),
                      TextButton(onPressed: _loading || _busy ? null : _load, child: const Text('重试')),
                    ],
                  ),
                ),
              Expanded(
                child: _loading
                    ? const Center(child: CircularProgressIndicator())
                    : TabBarView(
                        children: <Widget>[
                          _buildSchedule(theme),
                          _buildClock(theme),
                          _buildReport(theme),
                        ],
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// #region 排班周期设置弹窗
/// 排班周期设置弹窗：起始日期、周期天数与每天班次标签（逗号分隔）。
class _ShiftPatternDialog extends StatefulWidget {
  /// 构造：initial 为已有排班，新建时预填默认日期与 4 天周期。
  const _ShiftPatternDialog({this.initial});

  /// 已有排班；为空表示首次设置。
  final ShiftPattern? initial;

  /// 创建弹窗状态。
  @override
  State<_ShiftPatternDialog> createState() => _ShiftPatternDialogState();
}

/// 排班弹窗的状态：名称、起始日期、周期天数与每天班次输入控制器。
class _ShiftPatternDialogState extends State<_ShiftPatternDialog> {
  late final TextEditingController _name = TextEditingController(
    text: widget.initial?.name ?? '我的排班',
  );
  late DateTime _start = parseWorkDateKey(widget.initial?.startDate ?? '') ??
      DateTime(DateTime.now().year, DateTime.now().month, DateTime.now().day);
  late final TextEditingController _days = TextEditingController(
    text: '${widget.initial?.cycle.length ?? 4}',
  );
  final List<TextEditingController> _labels = <TextEditingController>[];
  String? _error;

  /// 首帧前按已有周期的天数建立每天的班次输入控制器。
  @override
  void initState() {
    super.initState();
    final int count = int.tryParse(_days.text) ?? 4;
    // 为周期每一天创建输入控制器，已有标签用逗号连接回填。
    for (int i = 0; i < count.clamp(1, 28); i++) {
      final List<String> existing = widget.initial == null ? const <String>[] : widget.initial!.cycleDay(i);
      _labels.add(TextEditingController(text: existing.join('，')));
    }
  }

  /// 释放名称、天数与全部班次输入控制器；它们由本 State 创建。
  @override
  void dispose() {
    _name.dispose();
    _days.dispose();
    // 逐个释放每天的班次输入控制器。
    for (final TextEditingController controller in _labels) {
      controller.dispose();
    }
    super.dispose();
  }

  /// 周期天数输入变化时调整每天输入框数量，保留已填内容。
  void _resizeDays(int count) {
    final int next = count.clamp(1, 28);
    setState(() {
      // 天数增加时给新的一天补空控制器。
      while (_labels.length < next) {
        _labels.add(TextEditingController());
      }
      // 天数减少时移除并释放多余控制器。
      while (_labels.length > next) {
        _labels.removeLast().dispose();
      }
    });
  }

  /// 校验并返回排班；不合法时只在弹窗内提示。
  void _submit() {
    final int? days = int.tryParse(_days.text.trim());
    // 周期天数必须是 1..28 的整数。
    if (days == null || days < 1 || days > 28) {
      setState(() => _error = '周期天数需为 1 至 28 的整数');
      return;
    }
    try {
      final ShiftPattern pattern = ShiftPattern(
        name: _name.text.trim(),
        startDate: workDateKey(_start),
        cycle: <List<String>>[
          // 每天输入框按中文逗号、英文逗号、顿号或分号拆成标签列表。
          for (int i = 0; i < days; i++)
            _labels[i].text
                .split(RegExp(r'[,，、;；]+'))
                .map((String s) => s.trim())
                .where((String s) => s.isNotEmpty)
                .toList(growable: false),
        ],
      ).normalized();
      Navigator.of(context).pop(pattern);
    } catch (error) {
      // 规范化校验失败时显示具体原因并保留输入。
      setState(() => _error = '$error');
    }
  }

  /// 弹窗布局：名称、起始日期、周期天数与每天班次输入。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return AlertDialog(
      title: const Text('排班周期设置'),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              TextField(
                controller: _name,
                decoration: const InputDecoration(labelText: '排班名称', border: OutlineInputBorder()),
              ),
              const SizedBox(height: 12),
              // 起始日期：一个日期按钮，点开系统日期选择器。
              OutlinedButton.icon(
                onPressed: () async {
                  final DateTime? picked = await showDatePicker(
                    context: context,
                    initialDate: _start,
                    firstDate: DateTime(2000),
                    lastDate: DateTime(2100),
                  );
                  // 用户取消日期选择时保持原日期。
                  if (picked != null && mounted) {
                    setState(() => _start = DateTime(picked.year, picked.month, picked.day));
                  }
                },
                icon: const Icon(Icons.date_range),
                label: Text('周期第 1 天：${workDateKey(_start)}'),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _days,
                keyboardType: TextInputType.number,
                onChanged: (String value) {
                  final int? days = int.tryParse(value.trim());
                  // 输入可解析时才调整输入框数量，非法中间状态等保存时再提示。
                  if (days != null && days >= 1 && days <= 28) _resizeDays(days);
                },
                decoration: const InputDecoration(
                  labelText: '周期天数（1～28）',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 12),
              // 逐天填写班次标签，多个班次用逗号分隔，留空表示休息日。
              for (int i = 0; i < _labels.length; i++) ...<Widget>[
                TextField(
                  controller: _labels[i],
                  decoration: InputDecoration(
                    labelText: '第 ${i + 1} 天班次（逗号分隔，留空=休息）',
                    hintText: '例如：早班，加班 或 留空',
                    border: const OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
                const SizedBox(height: 8),
              ],
              // 有错误时显示原因并保留输入。
              if (_error != null)
                Text(
                  _error!,
                  style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.error),
                ),
            ],
          ),
        ),
      ),
      actions: <Widget>[
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('取消')),
        FilledButton(onPressed: _submit, child: const Text('保存排班')),
      ],
    );
  }
}
// #endregion

// #region 某天覆盖面板
/// 每天覆盖面板结果：kind 为空表示清除覆盖；note 为备注。
class _DayOverrideResult {
  /// 构造：kind 为 null 表示清除该天手工覆盖。
  const _DayOverrideResult({required this.kind, this.note = ''});

  /// 覆盖类型；null 表示清除覆盖。
  final ShiftOverrideKind? kind;

  /// 备注文本。
  final String note;
}

/// 某天请假/调休/休息覆盖面板。
class _ShiftDaySheet extends StatefulWidget {
  /// 构造：dateKey 为日期，scheduled 为原排班班次，existing 为已有覆盖。
  const _ShiftDaySheet({
    required this.dateKey,
    required this.scheduled,
    this.existing,
  });

  /// 要覆盖的本地日期键 yyyy-MM-dd。
  final String dateKey;

  /// 该天原排班班次（仅用于说明）。
  final List<String> scheduled;

  /// 已有覆盖；为空说明当天还没有手工覆盖。
  final ShiftOverride? existing;

  /// 创建覆盖面板状态。
  @override
  State<_ShiftDaySheet> createState() => _ShiftDaySheetState();
}

/// 覆盖面板状态：备注输入与忙碌标记。
class _ShiftDaySheetState extends State<_ShiftDaySheet> {
  late final TextEditingController _note = TextEditingController(
    text: widget.existing?.note ?? '',
  );

  /// 释放备注输入控制器；它由本 State 创建，关闭面板时必须释放。
  @override
  void dispose() {
    _note.dispose();
    super.dispose();
  }

  /// 选择一种覆盖并返回结果。
  void _choose(ShiftOverrideKind kind) {
    Navigator.of(context).pop(_DayOverrideResult(kind: kind, note: _note.text.trim()));
  }

  /// 清除当天手工覆盖（恢复按排班周期显示）。
  void _clear() {
    Navigator.of(context).pop(const _DayOverrideResult(kind: null));
  }

  /// 面板布局：日期与原班次说明 + 三种覆盖按钮 + 清除按钮 + 备注输入。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Padding(
      padding: EdgeInsets.fromLTRB(16, 16, 16, 16 + MediaQuery.viewInsetsOf(context).bottom),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Text('${widget.dateKey} · 记录请假/调休/休息', style: theme.textTheme.titleMedium),
            const SizedBox(height: 4),
            Text(
              '原排班：${widget.scheduled.isEmpty ? '休息（无班次）' : widget.scheduled.join(' / ')}'
              '${widget.existing == null ? '' : ' · 当前已标记：${widget.existing!.kind.label}'}',
              style: theme.textTheme.bodySmall,
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _note,
              maxLength: 100,
              decoration: const InputDecoration(
                labelText: '备注（可选）',
                hintText: '例如：事假半天 / 家里有事',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: <Widget>[
                // 三种覆盖各一个按钮，点选即保存该类型。
                for (final ShiftOverrideKind kind in ShiftOverrideKind.values)
                  FilledButton.tonalIcon(
                    onPressed: () => _choose(kind),
                    icon: Icon(
                      kind == ShiftOverrideKind.leave
                          ? Icons.event_busy
                          : kind == ShiftOverrideKind.compensatory
                              ? Icons.swap_calls
                              : Icons.weekend_outlined,
                    ),
                    label: Text(kind.label),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            // 已有覆盖时才显示清除按钮，避免无意义入口。
            if (widget.existing != null)
              OutlinedButton.icon(
                onPressed: _clear,
                icon: const Icon(Icons.restart_alt),
                label: const Text('清除覆盖，恢复排班周期'),
              ),
            const SizedBox(height: 8),
            Text(
              '手工覆盖优先于排班周期：请假/调休/休息当天都不计上班天数；清除后恢复按周期显示。',
              style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }
}
// #endregion
