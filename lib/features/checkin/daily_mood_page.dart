// ─────────────────────────────────────────────────────────────
// 文件：lib/features/checkin/daily_mood_page.dart
// 职责：每日心情页：选择日期与表情、写一句话，并在月历上回看本月心情。
// 对外入口：DailyMoodPage。
// 取舍：编辑区与月历共用一份月度缓存，选中日期即回填已保存内容；保存只在用户点击按钮时发生，
//       切换日期或月份不会偷偷提交草稿，未保存的输入会被新日期的内容覆盖。
// ─────────────────────────────────────────────────────────────

import 'dart:async';

import 'package:flutter/material.dart';

import 'checkin_domain.dart';
import 'mood_domain.dart';
import 'mood_repository.dart';

// #region 页面
/// 每日心情工具页。
class DailyMoodPage extends StatefulWidget {
  /// 构造：页面无外部参数，月份、选中日期与草稿由本页状态持有。
  const DailyMoodPage({super.key});

  /// 创建每日心情状态，默认定位今天所在月份并读取本机记录。
  @override
  State<DailyMoodPage> createState() => _DailyMoodPageState();
}

/// 每日心情页的状态：当前月份、选中日期、月度心情缓存与编辑草稿。
class _DailyMoodPageState extends State<DailyMoodPage> {
  DateTime _month = _monthOf(DateTime.now());
  DateTime _selected = _today();
  final TextEditingController _note = TextEditingController();
  Map<String, DailyMood> _moods = <String, DailyMood>{};
  int _mood = 0;
  bool _loading = true;
  bool _busy = false;

  /// 取本地日期的年月日零点；只保留日期部分便于与日期键比较。
  static DateTime _today() {
    final DateTime now = DateTime.now();
    return DateTime(now.year, now.month, now.day);
  }

  /// 取某个日期所在月份的第一天，作为月历与查询的月份键。
  static DateTime _monthOf(DateTime date) => DateTime(date.year, date.month, 1);

  /// 把 weekday（1=周一）转成中文星期名。
  static String _weekdayName(DateTime date) {
    const List<String> labels = <String>['周一', '周二', '周三', '周四', '周五', '周六', '周日'];
    return labels[date.weekday - 1];
  }

  /// 释放备注输入控制器；它由本 State 创建，离开页面时必须自己释放。
  @override
  void dispose() {
    _note.dispose();
    super.dispose();
  }

  /// 页面创建后读取当前月份的心情记录。
  @override
  void initState() {
    super.initState();
    _loadMonth();
  }

  /// 把已保存的记录回填到编辑区；必须在 setState 内调用以同步刷新界面。
  void _fillEditor() {
    final DailyMood? current = _moods[dateKey(_selected)];
    _mood = current?.mood ?? 0;
    _note.text = current?.note ?? '';
  }

  /// 读取当前月份的记录并重建月历缓存；读取失败时给出提示而不是显示空月。
  Future<void> _loadMonth() async {
    // 读取失败时结束加载并提示用户，不把错误当成没有记录。
    try {
      final List<DailyMood> list = await MoodRepository.listMonth(
        _month.year,
        _month.month,
      );
      // 读取期间页面可能已关闭，此时不再更新 State。
      if (!mounted) return;
      // 读取成功后重建月度缓存，并按选中日期回填编辑区。
      setState(() {
        _moods = <String, DailyMood>{
          // 以日期为键建立查找表，月历与编辑区都按日期取当天记录。
          for (final DailyMood mood in list) mood.date: mood,
        };
        _loading = false;
        _fillEditor();
      });
    } catch (_) {
      // 读取失败时结束加载提示，保留当前界面并提示用户稍后重试。
      if (!mounted) return;
      // 结束加载提示，用户可切换月份或稍后重试。
      setState(() => _loading = false);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('心情记录读取失败，请稍后重试')),
      );
    }
  }

  /// 选中月历中的某一天，并把那天已保存的心情回填到编辑区。
  void _selectDay(int day) {
    final DateTime next = DateTime(_month.year, _month.month, day);
    // 同一次刷新里更新选中日期与编辑草稿，避免短暂显示错位。
    setState(() {
      _selected = next;
      _fillEditor();
    });
  }

  /// 切换月份：选中日期回到新月份第一天并重新读取该月记录。
  void _changeMonth(int delta) {
    final DateTime next = DateTime(_month.year, _month.month + delta, 1);
    // 先清空旧月缓存与编辑草稿并显示加载提示，再异步读取新月份。
    setState(() {
      _month = next;
      _selected = next;
      _moods = <String, DailyMood>{};
      _loading = true;
      _fillEditor();
    });
    unawaited(_loadMonth());
  }

  /// 保存当前选中日期的心情与备注；必须已选表情，失败时保留输入并提示。
  Future<void> _save() async {
    // 保存进行中不重复提交，避免同一天被并发覆盖。
    if (_busy) return;
    // 没有选择表情时不能保存，提示用户先点一个表情。
    if (_mood < 1 || _mood > 5) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('请先选择一个心情表情')),
      );
      return;
    }
    // 标记正在保存，禁用保存与清除按钮防止同一天被并发覆盖。
    setState(() => _busy = true);
    // 保存失败时保留当前草稿与表情，恢复按钮并提示用户重试。
    try {
      await MoodRepository.save(
        date: dateKey(_selected),
        mood: _mood,
        note: _note.text,
      );
      await _loadMonth();
      // 保存期间页面可能已关闭，此时不再使用失效的 context。
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已记录 ${dateKey(_selected)} 的心情')),
      );
    } catch (_) {
      // 保存失败时保留当前草稿与表情，提示用户稍后重试。
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('心情保存失败，请稍后重试')),
      );
    } finally {
      // 无论成功失败都恢复保存按钮可用状态。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 清除选中日期的心情记录；先经确认，避免误删当天写下的内容。
  Future<void> _clear() async {
    final String key = dateKey(_selected);
    // 没有记录或正在保存时不需要清除。
    if (_busy || !_moods.containsKey(key)) return;
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: const Text('清除这天的心情？'),
        content: Text('将删除 $key 的心情与备注，清除后不可恢复。'),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('清除'),
          ),
        ],
      ),
    );
    // 用户取消或返回时不做任何修改。
    if (confirmed != true) return;
    // 对话框关闭后页面可能已离开，先确认仍挂载再继续。
    if (!mounted) return;
    // 确认清除后锁定操作，避免重复点击多次删除。
    setState(() => _busy = true);
    // 清除失败时保留原记录与草稿，恢复按钮并提示用户重试。
    try {
      await MoodRepository.delete(key);
      await _loadMonth();
      // 清除期间页面可能已关闭，此时不再使用失效的 context。
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已清除 $key 的心情记录')),
      );
    } catch (_) {
      // 清除失败时保留原记录与草稿，提示用户稍后重试。
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('清除失败，请稍后重试')),
      );
    } finally {
      // 无论成功失败都恢复按钮可用状态。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 月历中的一个日期格：显示日号与当天心情表情，可点击选中。
  Widget _dayCell(BuildContext context, int day, String todayKey) {
    final ThemeData theme = Theme.of(context);
    final DateTime date = DateTime(_month.year, _month.month, day);
    final String key = dateKey(date);
    final DailyMood? mood = _moods[key];
    final bool selected = key == dateKey(_selected);
    final bool isToday = key == todayKey;
    final MoodOption? option = mood == null ? null : moodOptionOf(mood.mood);
    return InkWell(
      onTap: _busy ? null : () => _selectDay(day),
      borderRadius: BorderRadius.circular(8),
      child: Container(
        height: 56,
        decoration: BoxDecoration(
          color: selected ? theme.colorScheme.primaryContainer : null,
          borderRadius: BorderRadius.circular(8),
          border: isToday
              ? Border.all(color: theme.colorScheme.primary, width: 1.5)
              : null,
        ),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: <Widget>[
            Text(
              '$day',
              style: theme.textTheme.bodySmall?.copyWith(
                fontWeight: selected || isToday ? FontWeight.w700 : null,
              ),
            ),
            Text(
              option?.emoji ?? '',
              style: const TextStyle(fontSize: 16, height: 1.2),
            ),
          ],
        ),
      ),
    );
  }

  /// 页面布局：心情编辑卡片 + 月历卡片 + 月度小结卡片。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final String todayKey = dateKey(_today());
    final List<List<int?>> weeks = moodMonthWeeks(_month.year, _month.month);
    final MoodMonthSummary summary = summarizeMoods(
      _moods.values,
      year: _month.year,
      month: _month.month,
    );
    final DailyMood? current = _moods[dateKey(_selected)];
    return Scaffold(
      appBar: AppBar(title: const Text('每日心情')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: <Widget>[
          // 读取本机记录期间显示细进度条，不阻塞页面框架展示。
          if (_loading) const LinearProgressIndicator(),
          Card(
            margin: const EdgeInsets.only(bottom: 12),
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Text('记录心情', style: theme.textTheme.titleMedium),
                  const SizedBox(height: 4),
                  Text(
                    '${dateKey(_selected)} ${_weekdayName(_selected)}${dateKey(_selected) == todayKey ? ' · 今天' : ''}',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: <Widget>[
                      // 五个心情表情各一个选择片，点选只改草稿，保存才落库。
                      for (final MoodOption option in moodOptions)
                        ChoiceChip(
                          label: Text('${option.emoji} ${option.label}'),
                          selected: _mood == option.value,
                          onSelected: _busy
                              ? null
                              : (bool selected) {
                                  // 选中后更新草稿分值并刷新高亮，不自动保存。
                                  setState(() => _mood = option.value);
                                },
                        ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: _note,
                    enabled: !_busy,
                    maxLength: 200,
                    maxLines: 2,
                    minLines: 1,
                    decoration: const InputDecoration(
                      labelText: '一句话（可选）',
                      hintText: '今天发生了什么，或者此刻的心情',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: <Widget>[
                      Expanded(
                        child: FilledButton.icon(
                          // 保存进行中禁用按钮，防止同一天被并发覆盖。
                          onPressed: _busy ? null : _save,
                          icon: const Icon(Icons.save_outlined),
                          label: const Text('保存这天的状态'),
                        ),
                      ),
                      const SizedBox(width: 8),
                      TextButton(
                        // 只有当天已有记录时清除按钮才可用，避免无意义点击。
                        onPressed: _busy || current == null ? null : _clear,
                        child: const Text('清除'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
          Card(
            margin: const EdgeInsets.only(bottom: 12),
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Row(
                    children: <Widget>[
                      IconButton(
                        tooltip: '上个月',
                        onPressed: _busy ? null : () => _changeMonth(-1),
                        icon: const Icon(Icons.chevron_left),
                      ),
                      Expanded(
                        child: Text(
                          '${_month.year} 年 ${_month.month} 月',
                          textAlign: TextAlign.center,
                          style: theme.textTheme.titleMedium,
                        ),
                      ),
                      IconButton(
                        tooltip: '下个月',
                        onPressed: _busy ? null : () => _changeMonth(1),
                        icon: const Icon(Icons.chevron_right),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Row(
                    children: <Widget>[
                      // 周一放在第一列，与月历网格的排列口径一致。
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
                  // 按周逐行渲染日期格，不属于本月的空格保持空白占位。
                  for (final List<int?> week in weeks)
                    Row(
                      children: <Widget>[
                        // 一周七格与表头一一对应，null 格用空白占位保持列对齐。
                        for (final int? day in week)
                          Expanded(
                            child: day == null
                                ? const SizedBox(height: 56)
                                : Padding(
                                    padding: const EdgeInsets.all(2),
                                    child: _dayCell(context, day, todayKey),
                                  ),
                          ),
                      ],
                    ),
                ],
              ),
            ),
          ),
          Card(
            margin: const EdgeInsets.only(bottom: 12),
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text('${_month.month} 月心情小结', style: theme.textTheme.titleMedium),
                  const SizedBox(height: 8),
                  // 本月没有记录时给出引导，不把平均值显示成 0 分。
                  if (summary.days == 0)
                    const Text('本月还没有记录，点上面月历中的任意一天开始记录。')
                  else ...<Widget>[
                    Text(
                      '已记录 ${summary.days} 天 · 平均 ${summary.average.toStringAsFixed(1)} 分（${moodOptionOf(summary.average.round())?.label ?? ''}）',
                      style: theme.textTheme.bodyLarge,
                    ),
                  ],
                ],
              ),
            ),
          ),
          Text(
            '心情记录保存在本机 checkin.db，随完整备份一起备份；只作个人记录，不是医学评估。',
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}
// #endregion
