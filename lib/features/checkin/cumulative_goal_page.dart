// ─────────────────────────────────────────────────────────────
// 文件：lib/features/checkin/cumulative_goal_page.dart
// 职责：累计目标列表与详情页：新建目标、每次增加进度、查看完成百分比与预计完成日。
// 对外入口：CumulativeGoalPage。
// 取舍：列表页一次读取全部目标及各自记录用于进度概览；详情页独立重新读取并负责增删改，
//       每次写操作成功后都以数据库为准刷新，不用本地加减假装保存成功。
// ─────────────────────────────────────────────────────────────

import 'dart:async';

import 'package:flutter/material.dart';

import 'checkin_domain.dart';
import 'cumulative_goal_domain.dart';
import 'cumulative_goal_repository.dart';

// #region 草稿与提示
/// 目标编辑弹窗返回的草稿：已通过校验的名称、单位与总量。
class _GoalDraft {
  /// 构造：三个字段都已在弹窗内校验通过。
  const _GoalDraft({required this.name, required this.unit, required this.target});

  /// 目标名称。
  final String name;

  /// 计量单位。
  final String unit;

  /// 目标总量。
  final int target;
}

/// 生成目标卡片的进度提示文案：已达成、可估算日期或需要更多记录。
String _progressHint(CumulativeGoal goal, CumulativeProgress progress) {
  // 已达成时不再估算日期，直接显示达成提示。
  if (progress.remaining == 0) return '已达成目标，继续保持！';
  final DateTime? finish = progress.estimatedFinishDate;
  // 没有足够记录时说明为什么暂时无法估算，而不是显示一个虚假的日期。
  if (finish == null) return '添加记录后按平均进度估算完成日期';
  return '预计 ${dateKey(finish)} 完成（按日均 ${progress.averagePerDay.toStringAsFixed(1)} ${goal.unit} 估算）';
}
// #endregion

// #region 列表页
/// 累计目标列表页。
class CumulativeGoalPage extends StatefulWidget {
  /// 构造：页面无外部参数，目标列表与记录概览由本页持有。
  const CumulativeGoalPage({super.key});

  /// 创建列表状态，打开后异步读取本机目标与记录。
  @override
  State<CumulativeGoalPage> createState() => _CumulativeGoalPageState();
}

/// 列表页的状态：目标、按目标分组的记录、加载与保存互斥标记。
class _CumulativeGoalPageState extends State<CumulativeGoalPage> {
  List<CumulativeGoal> _goals = <CumulativeGoal>[];
  Map<int, List<CumulativeRecord>> _recordsByGoal = <int, List<CumulativeRecord>>{};
  bool _loading = true;
  bool _busy = false;

  /// 页面创建后读取全部目标及其累计记录。
  @override
  void initState() {
    super.initState();
    _load();
  }

  /// 从数据库重新读取全部目标，并逐个读取其记录用于计算进度。
  Future<void> _load() async {
    // 读库失败时结束加载并提示，不把错误显示成没有目标。
    try {
      final List<CumulativeGoal> goals = await CumulativeGoalRepository.listGoals();
      final Map<int, List<CumulativeRecord>> records =
          <int, List<CumulativeRecord>>{};
      // 逐个目标读取记录；目标数量通常很少，串行读取逻辑简单且不会并发争用连接。
      for (final CumulativeGoal goal in goals) {
        final int? id = goal.id;
        // 没有主键的异常行无法读取记录，跳过即可。
        if (id != null) {
          records[id] = await CumulativeGoalRepository.listRecords(id);
        }
      }
      // 读取期间页面可能已关闭，此时不再更新 State。
      if (!mounted) return;
      // 读取成功后保存目标与记录，并结束加载提示。
      setState(() {
        _goals = goals;
        _recordsByGoal = records;
        _loading = false;
      });
    } catch (_) {
      // 读取失败时结束加载并提示，不把错误显示成没有目标。
      if (!mounted) return;
      // 结束加载提示，用户可稍后重试读取。
      setState(() => _loading = false);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('累计目标读取失败，请稍后重试')),
      );
    }
  }

  /// 新建一个累计目标：弹窗返回有效草稿后才写入数据库。
  Future<void> _addGoal() async {
    // 保存进行中不叠加弹窗，避免重复创建同一目标。
    if (_busy) return;
    final _GoalDraft? draft = await showDialog<_GoalDraft>(
      context: context,
      builder: (_) => const _CumulativeGoalEditorDialog(),
    );
    // 用户取消弹窗时不做任何修改。
    if (draft == null || !mounted) return;
    // 标记正在保存，禁用新建按钮避免重复提交。
    setState(() => _busy = true);
    // 写入失败时保持列表原样，恢复按钮并提示用户重试。
    try {
      await CumulativeGoalRepository.addGoal(
        name: draft.name,
        unit: draft.unit,
        target: draft.target,
      );
      await _load();
      // 写入期间页面可能已关闭，此时不再使用失效的 context。
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('已新建累计目标')),
      );
    } catch (_) {
      // 写入失败时保持列表原样，恢复按钮并提示用户重试。
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('新建累计目标失败，请稍后重试')),
      );
    } finally {
      // 成功或失败都恢复操作按钮可用状态。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 打开某个目标的详情页；返回后重新读取，因为详情页可能增删了记录或目标。
  Future<void> _open(CumulativeGoal goal) async {
    final int? id = goal.id;
    // 未落库或正在保存时不能打开详情页。
    if (_busy || id == null) return;
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => _CumulativeGoalDetailPage(goalId: id),
      ),
    );
    // 详情页可能修改了目标或记录，返回后以数据库为准刷新概览。
    if (mounted) await _load();
  }

  /// 构建一张目标卡片：名称、进度条、累计数量与预计完成提示。
  Widget _goalCard(BuildContext context, CumulativeGoal goal) {
    final ThemeData theme = Theme.of(context);
    final CumulativeProgress progress = cumulativeProgress(
      goal: goal,
      records: _recordsByGoal[goal.id] ?? const <CumulativeRecord>[],
      today: DateTime.now(),
    );
    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      child: InkWell(
        onTap: () => _open(goal),
        borderRadius: BorderRadius.circular(12),
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Expanded(
                    child: Text(goal.name, style: theme.textTheme.titleMedium),
                  ),
                  // 归档目标仍可查看记录，用小标签提示其已收起。
                  if (goal.isArchived) const Chip(label: Text('已归档')),
                  const Icon(Icons.chevron_right),
                ],
              ),
              const SizedBox(height: 8),
              ClipRRect(
                borderRadius: BorderRadius.circular(4),
                child: LinearProgressIndicator(
                  value: progress.percent / 100,
                  minHeight: 8,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                '已累计 ${progress.total} / ${goal.target} ${goal.unit} · ${progress.percent.toStringAsFixed(1)}%',
              ),
              const SizedBox(height: 4),
              Text(
                _progressHint(goal, progress),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 页面布局：新建按钮 + 目标卡片列表 + 口径说明。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(
        title: const Text('累计目标'),
        actions: <Widget>[
          IconButton(
            tooltip: '新建累计目标',
            onPressed: _busy ? null : _addGoal,
            icon: const Icon(Icons.add),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: <Widget>[
          // 读取本机数据期间显示细进度条，不阻塞页面框架展示。
          if (_loading) const LinearProgressIndicator(),
          // 没有目标时给出示例引导，避免空白页面像加载失败。
          if (!_loading && _goals.isEmpty)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 24),
              child: Text('还没有累计目标。点右上角加号，设定一个总量，例如「看完 100 集教程」「刷完 300 道题」。'),
            )
          else
            // 每个目标一张卡片，点击进入详情页添加进度与查看记录。
            for (final CumulativeGoal goal in _goals) _goalCard(context, goal),
          const SizedBox(height: 12),
          Text(
            '进度由每次记录累加得出，完成百分比不会超过 100%；预计完成日按首条记录到今天的日均进度估算，仅供参考。',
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

// #region 详情页
/// 单个累计目标的详情页：进度、添加记录、记录列表与目标管理。
class _CumulativeGoalDetailPage extends StatefulWidget {
  /// 构造：只传目标主键，页面自己按身份重读目标与记录。
  const _CumulativeGoalDetailPage({required this.goalId});

  /// 目标主键；已删除时详情页显示失效提示。
  final int goalId;

  /// 创建详情页状态，打开后按主键读取目标。
  @override
  State<_CumulativeGoalDetailPage> createState() => _CumulativeGoalDetailPageState();
}

/// 详情页的状态：目标、记录、新增表单与加载/保存标记。
class _CumulativeGoalDetailPageState extends State<_CumulativeGoalDetailPage> {
  CumulativeGoal? _goal;
  List<CumulativeRecord> _records = <CumulativeRecord>[];
  bool _loading = true;
  bool _busy = false;
  bool _missing = false;
  final TextEditingController _amount = TextEditingController();
  final TextEditingController _note = TextEditingController();
  DateTime _date = _today();

  /// 取本地日期的年月日零点，作为新增记录默认日期。
  static DateTime _today() {
    final DateTime now = DateTime.now();
    return DateTime(now.year, now.month, now.day);
  }

  /// 页面创建后读取目标与它的累计记录。
  @override
  void initState() {
    super.initState();
    _load();
  }

  /// 释放新增表单的两个控制器；它们由本 State 创建，离开页面时必须自己释放。
  @override
  void dispose() {
    _amount.dispose();
    _note.dispose();
    super.dispose();
  }

  /// 按主键重读目标与记录；目标已删除时进入失效提示状态。
  Future<void> _load() async {
    // 读库失败时结束加载并提示，保留已显示内容不清空。
    try {
      final CumulativeGoal? goal = await CumulativeGoalRepository.getGoal(
        widget.goalId,
      );
      // 读取期间页面可能已关闭，此时不再更新 State。
      if (!mounted) return;
      // 目标已被删除时标记失效，界面给出返回列表的提示。
      if (goal == null) {
        // 目标已删除：标记失效并停止加载，页面给出返回提示。
        setState(() {
          _goal = null;
          _records = <CumulativeRecord>[];
          _missing = true;
          _loading = false;
        });
        return;
      }
      final List<CumulativeRecord> records =
          await CumulativeGoalRepository.listRecords(widget.goalId);
      // 第二次读取期间页面可能已关闭，同样先确认挂载。
      if (!mounted) return;
      // 目标与记录读取成功：写入状态并结束加载提示。
      setState(() {
        _goal = goal;
        _records = records;
        _missing = false;
        _loading = false;
      });
    } catch (_) {
      // 读取失败时结束加载并提示，保留当前界面不清空已显示的内容。
      if (!mounted) return;
      // 结束加载提示，用户可稍后重试读取。
      setState(() => _loading = false);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('累计目标读取失败，请稍后重试')),
      );
    }
  }

  /// 选择这条记录的日期；默认今天，允许补记过去的日期。
  Future<void> _pickDate() async {
    final DateTime? picked = await showDatePicker(
      context: context,
      initialDate: _date,
      firstDate: DateTime(2000),
      lastDate: DateTime(2100),
    );
    // 用户取消选择时保留原日期，不把取消当成选了今天。
    if (picked == null) return;
    // 只保留年月日，避免时分秒影响日期键。
    setState(() => _date = DateTime(picked.year, picked.month, picked.day));
  }

  /// 校验数量并给当前目标追加一条记录；成功后清空输入并刷新进度。
  Future<void> _addRecord() async {
    // 保存进行中或目标不存在时不能追加记录。
    if (_busy || _goal == null) return;
    final int? amount = int.tryParse(_amount.text.trim());
    // 数量必须是 1～10 亿的整数，非法输入不写入数据库。
    if (amount == null || amount <= 0 || amount > 1000000000) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('请填写 1 至 1000000000 的正整数数量')),
      );
      return;
    }
    final String unit = _goal!.unit;
    // 标记正在保存，禁用添加与删除按钮防止重复提交。
    setState(() => _busy = true);
    // 写入失败时保留表单内容，恢复按钮并提示用户稍后重试。
    try {
      await CumulativeGoalRepository.addRecord(
        goalId: widget.goalId,
        amount: amount,
        note: _note.text,
        date: _date,
      );
      _amount.clear();
      _note.clear();
      await _load();
      // 写入期间页面可能已关闭，此时不再使用失效的 context。
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已添加 $amount $unit')),
      );
    } catch (_) {
      // 写入失败时保留表单内容，恢复按钮并提示用户稍后重试。
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('添加进度失败，请稍后重试')),
      );
    } finally {
      // 成功或失败都恢复按钮可用状态。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 删除一条累计记录；先经确认，避免误删当天的进度。
  Future<void> _deleteRecord(CumulativeRecord record) async {
    final int? id = record.id;
    // 没有主键或正在保存时无需也不能删除。
    if (_busy || id == null) return;
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: const Text('删除这条累计记录？'),
        content: Text('${record.date} · +${record.amount}${record.note.isEmpty ? '' : ' · ${record.note}'}'),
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
    // 用户取消或返回时不做任何修改。
    if (confirmed != true || !mounted) return;
    // 确认删除后锁定操作，避免重复点击多次删除。
    setState(() => _busy = true);
    // 删除失败时保留原列表，恢复按钮并提示用户稍后重试。
    try {
      await CumulativeGoalRepository.deleteRecord(id);
      await _load();
      // 删除期间页面可能已关闭，此时不再使用失效的 context。
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('已删除这条累计记录')),
      );
    } catch (_) {
      // 删除失败时保留原列表，恢复按钮并提示用户稍后重试。
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('删除失败，请稍后重试')),
      );
    } finally {
      // 成功或失败都恢复按钮可用状态。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 编辑目标名称、单位与总量；已有累计记录保持不变。
  Future<void> _editGoal() async {
    final CumulativeGoal? goal = _goal;
    // 目标不存在或正在保存时不能编辑。
    if (_busy || goal == null || goal.id == null) return;
    final _GoalDraft? draft = await showDialog<_GoalDraft>(
      context: context,
      builder: (_) => _CumulativeGoalEditorDialog(initial: goal),
    );
    // 用户取消弹窗时不做任何修改。
    if (draft == null || !mounted) return;
    // 标记正在保存，防止编辑弹窗与详情刷新并发。
    setState(() => _busy = true);
    // 写入失败时保留原目标，恢复按钮并提示用户重试。
    try {
      await CumulativeGoalRepository.updateGoal(
        id: goal.id!,
        name: draft.name,
        unit: draft.unit,
        target: draft.target,
      );
      await _load();
      // 写入期间页面可能已关闭，此时不再使用失效的 context。
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('已保存目标修改')),
      );
    } catch (_) {
      // 写入失败时保留原目标，恢复按钮并提示用户重试。
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('保存目标修改失败，请稍后重试')),
      );
    } finally {
      // 成功或失败都恢复按钮可用状态。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 在归档与取消归档之间切换；只改展示状态，不删除记录。
  Future<void> _toggleArchive() async {
    final CumulativeGoal? goal = _goal;
    // 目标不存在或正在保存时不能切换归档状态。
    if (_busy || goal == null || goal.id == null) return;
    final bool next = !goal.isArchived;
    // 切换归档前锁定操作，避免重复点击。
    setState(() => _busy = true);
    // 写入失败时保持原状态，恢复按钮并提示用户重试。
    try {
      await CumulativeGoalRepository.setArchived(goal.id!, next);
      await _load();
      // 写入期间页面可能已关闭，此时不再使用失效的 context。
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(next ? '已归档该目标' : '已取消归档')),
      );
    } catch (_) {
      // 写入失败时保持原状态，恢复按钮并提示用户重试。
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('归档操作失败，请稍后重试')),
      );
    } finally {
      // 成功或失败都恢复按钮可用状态。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 删除整个目标及其全部累计记录；必须经过确认，成功后返回列表。
  Future<void> _deleteGoal() async {
    final CumulativeGoal? goal = _goal;
    // 目标不存在或正在保存时不能删除。
    if (_busy || goal == null || goal.id == null) return;
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: const Text('删除这个累计目标？'),
        content: Text('将删除「${goal.name}」及其全部 ${_records.length} 条累计记录，删除后不可恢复。'),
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
    // 用户取消或返回时不做任何修改。
    if (confirmed != true || !mounted) return;
    // 确认后锁定操作并禁用按钮，避免重复提交。
    setState(() => _busy = true);
    // 删除失败时留在详情页，恢复按钮并提示用户重试。
    try {
      await CumulativeGoalRepository.deleteGoal(goal.id!);
      // 删除成功后返回列表页，由列表页重新读取数据库。
      if (!mounted) return;
      Navigator.of(context).pop();
    } catch (_) {
      // 删除失败时留在详情页，恢复按钮并提示用户重试。
      if (!mounted) return;
      // 恢复操作按钮可用状态，允许用户稍后重试。
      setState(() => _busy = false);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('删除目标失败，请稍后重试')),
      );
    }
  }

  /// 构建一行「标签 + 值」的结果展示。
  Widget _infoRow(BuildContext context, String label, String value) {
    final ThemeData theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Expanded(
            child: Text(
              label,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
          const SizedBox(width: 12),
          Flexible(
            flex: 2,
            child: Text(
              value,
              textAlign: TextAlign.right,
              style: theme.textTheme.bodyMedium?.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 页面布局：进度卡片 + 添加进度卡片 + 累计记录列表。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final CumulativeGoal? goal = _goal;
    final CumulativeProgress? progress = goal == null
        ? null
        : cumulativeProgress(
            goal: goal,
            records: _records,
            today: DateTime.now(),
          );
    return Scaffold(
      appBar: AppBar(
        title: Text(goal?.name ?? '累计目标'),
        actions: <Widget>[
          // 目标存在时才提供编辑、归档与删除菜单。
          if (goal != null)
            PopupMenuButton<String>(
              enabled: !_busy,
              tooltip: '目标管理',
              onSelected: (String action) {
                // 菜单只分派动作，所有写入仍由对应方法确认后执行。
                switch (action) {
                  // 编辑名称、单位与目标总量。
                  case 'edit':
                    unawaited(_editGoal());
                  // 归档或取消归档，只影响展示状态。
                  case 'archive':
                    unawaited(_toggleArchive());
                  // 删除整个目标与全部记录，需二次确认。
                  case 'delete':
                    unawaited(_deleteGoal());
                }
              },
              itemBuilder: (_) => <PopupMenuEntry<String>>[
                const PopupMenuItem<String>(value: 'edit', child: Text('编辑目标')),
                PopupMenuItem<String>(
                  value: 'archive',
                  child: Text(goal.isArchived ? '取消归档' : '归档目标'),
                ),
                const PopupMenuItem<String>(value: 'delete', child: Text('删除目标')),
              ],
            ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: <Widget>[
          // 读取本机数据期间显示细进度条，不阻塞页面框架展示。
          if (_loading) const LinearProgressIndicator(),
          // 目标已被删除时给出明确提示，并允许返回列表重新读取。
          if (_missing)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 24),
              child: Column(
                children: <Widget>[
                  const Text('这个累计目标已不存在，可能已被删除。'),
                  const SizedBox(height: 12),
                  OutlinedButton(
                    onPressed: () => Navigator.of(context).pop(),
                    child: const Text('返回列表'),
                  ),
                ],
              ),
            )
          // 目标与进度都有效时才显示后续内容。
          else if (goal != null && progress != null) ...<Widget>[
            Card(
              margin: const EdgeInsets.only(bottom: 12),
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    ClipRRect(
                      borderRadius: BorderRadius.circular(4),
                      child: LinearProgressIndicator(
                        value: progress.percent / 100,
                        minHeight: 10,
                      ),
                    ),
                    const SizedBox(height: 12),
                    _infoRow(
                      context,
                      '完成进度',
                      '${progress.percent.toStringAsFixed(1)}%（已累计 ${progress.total} / ${goal.target} ${goal.unit}）',
                    ),
                    _infoRow(context, '还差', '${progress.remaining} ${goal.unit}'),
                    _infoRow(
                      context,
                      '日均进度',
                      progress.averagePerDay > 0
                          ? '${progress.averagePerDay.toStringAsFixed(1)} ${goal.unit}/天'
                          : '暂无（还没有记录）',
                    ),
                    _infoRow(
                      context,
                      '预计完成',
                      progress.remaining == 0
                          ? '已达成目标'
                          : progress.estimatedFinishDate == null
                          ? '记录后按日均进度估算'
                          : dateKey(progress.estimatedFinishDate!),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      _progressHint(goal, progress),
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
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
                    Text('添加进度', style: theme.textTheme.titleMedium),
                    const SizedBox(height: 8),
                    Row(
                      children: <Widget>[
                        Expanded(child: Text('记录日期：${dateKey(_date)}')),
                        TextButton.icon(
                          onPressed: _busy ? null : _pickDate,
                          icon: const Icon(Icons.calendar_today_outlined, size: 18),
                          label: const Text('选择日期'),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    TextField(
                      controller: _amount,
                      enabled: !_busy,
                      keyboardType: const TextInputType.numberWithOptions(decimal: false),
                      decoration: InputDecoration(
                        labelText: '这次增加了多少（${goal.unit}）',
                        helperText: '填写正整数，例如 1 集、10 道题',
                        border: const OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: _note,
                      enabled: !_busy,
                      maxLength: 200,
                      decoration: const InputDecoration(
                        labelText: '备注（可选）',
                        hintText: '例如：第 1～10 集',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 8),
                    FilledButton.icon(
                      // 保存进行中禁用按钮，防止同一条进度被重复添加。
                      onPressed: _busy ? null : _addRecord,
                      icon: const Icon(Icons.add),
                      label: const Text('添加这条进度'),
                    ),
                  ],
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Text(
                '累计记录（${_records.length} 条）',
                style: theme.textTheme.titleMedium,
              ),
            ),
            // 没有记录时给出提示，避免空白区域像加载失败。
            if (_records.isEmpty)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 12),
                child: Text('还没有记录，添加第一次进度吧。'),
              )
            else
              // 最新的记录排在最上面，便于查看刚添加的进度。
              for (final CumulativeRecord record in _records.reversed)
                Card(
                  margin: const EdgeInsets.only(bottom: 8),
                  child: ListTile(
                    title: Text('+${record.amount} ${goal.unit}'),
                    subtitle: Text(
                      '${record.date}${record.note.isEmpty ? '' : ' · ${record.note}'}',
                    ),
                    trailing: IconButton(
                      tooltip: '删除这条记录',
                      onPressed: _busy ? null : () => _deleteRecord(record),
                      icon: const Icon(Icons.delete_outline),
                    ),
                  ),
                ),
            const SizedBox(height: 12),
            Text(
              '预计完成日 = 今天 + 剩余量 ÷ 首条记录到今天的日均增量（向上取整）；只作参考，不保证实际进度。',
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ],
      ),
    );
  }
}
// #endregion

// #region 编辑弹窗
/// 累计目标编辑弹窗：收集名称、单位与目标总量，校验后返回草稿。
class _CumulativeGoalEditorDialog extends StatefulWidget {
  /// 构造：传入已保存目标时进入编辑，否则为新建。
  const _CumulativeGoalEditorDialog({this.initial});

  /// 编辑时的原目标；为空表示新建。
  final CumulativeGoal? initial;

  /// 创建弹窗状态，由它持有三个输入控制器。
  @override
  State<_CumulativeGoalEditorDialog> createState() =>
      _CumulativeGoalEditorDialogState();
}

/// 累计目标编辑弹窗的状态：名称、单位、总量输入与校验错误。
class _CumulativeGoalEditorDialogState
    extends State<_CumulativeGoalEditorDialog> {
  late final TextEditingController _name = TextEditingController(
    text: widget.initial?.name ?? '',
  );
  late final TextEditingController _unit = TextEditingController(
    text: widget.initial?.unit ?? '',
  );
  late final TextEditingController _target = TextEditingController(
    text: widget.initial == null ? '' : '${widget.initial!.target}',
  );
  String? _error;

  /// 释放三个输入控制器；它们由本 State 创建，关闭弹窗时必须自己释放。
  @override
  void dispose() {
    _name.dispose();
    _unit.dispose();
    _target.dispose();
    super.dispose();
  }

  /// 校验输入并返回草稿；不合法时只在弹窗内提示，不关闭弹窗。
  void _submit() {
    final String name = _name.text.trim();
    final String unit = _unit.text.trim();
    final int? target = int.tryParse(_target.text.trim());
    // 名称必填且不超过 100 字，超出时提示用户缩短。
    if (name.isEmpty || name.length > 100) {
      // 名称不合法时在弹窗内提示，不关闭弹窗也不写入数据库。
      setState(() => _error = '目标名称需为 1 至 100 个字符');
      return;
    }
    // 单位必填且不超过 20 字，避免进度数字缺少含义。
    if (unit.isEmpty || unit.length > 20) {
      // 单位不合法时在弹窗内提示，保留用户已输入的其他字段。
      setState(() => _error = '请填写单位，最多 20 个字符，例如 集、道、页');
      return;
    }
    // 总量必须为 1～10 亿的整数，拒绝零、负数与小数。
    if (target == null || target <= 0 || target > 1000000000) {
      // 总量不合法时在弹窗内提示，保留输入让用户修正。
      setState(() => _error = '目标总量需为 1 至 1000000000 的整数');
      return;
    }
    Navigator.of(context).pop(_GoalDraft(name: name, unit: unit, target: target));
  }

  /// 弹窗布局：名称、单位、目标总量三个输入框与错误提示。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return AlertDialog(
      title: Text(widget.initial == null ? '新建累计目标' : '编辑累计目标'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            TextField(
              controller: _name,
              maxLength: 100,
              onChanged: (_) => setState(() {}), // 名称输入变化时刷新字数计数
              decoration: const InputDecoration(
                labelText: '目标名称',
                hintText: '例如：看完 Python 教程',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _unit,
              maxLength: 20,
              onChanged: (_) => setState(() {}), // 单位输入变化时刷新字数计数
              decoration: const InputDecoration(
                labelText: '单位',
                hintText: '例如：集、道、页、小时',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _target,
              keyboardType: const TextInputType.numberWithOptions(decimal: false),
              onChanged: (_) => setState(() {}), // 总量输入变化时刷新字数计数
              decoration: const InputDecoration(
                labelText: '目标总量',
                hintText: '例如：100',
                border: OutlineInputBorder(),
              ),
            ),
            // 有校验错误时才显示提示，正常输入不占额外高度。
            if (_error != null) ...<Widget>[
              const SizedBox(height: 8),
              Text(
                _error!,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.error,
                ),
              ),
            ],
          ],
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(onPressed: _submit, child: const Text('保存')),
      ],
    );
  }
}
// #endregion
