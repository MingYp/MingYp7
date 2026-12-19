// ─────────────────────────────────────────────────────────────
// 文件：lib/features/ledger/ledger_jobs_page.dart
// 职责：求职进度页：记录投递公司/岗位/阶段、面试时间与每轮复盘，汇总各阶段并安排面试提醒。
// 对外入口：LedgerJobsPage。
// 取舍：阶段由用户手动推进，不代表真实招聘系统结果；面试提醒单独开关，只在用户开启时申请权限；
//       复盘与备注不自动发送到任何外部服务，所有写操作成功后重读数据库。
// ─────────────────────────────────────────────────────────────

import 'dart:async';

import 'package:flutter/material.dart';

import 'ledger_extras_repository.dart';
import 'ledger_job_domain.dart';
import 'ledger_job_reminder.dart';

// #region 页面
/// 求职进度页。
class LedgerJobsPage extends StatefulWidget {
  /// 构造：无业务参数，数据由本页自行读取。
  const LedgerJobsPage({super.key});

  /// 创建求职进度状态。
  @override
  State<LedgerJobsPage> createState() => _LedgerJobsPageState();
}

/// 求职进度页状态：记录列表、提醒开关、加载/忙碌标记与错误。
class _LedgerJobsPageState extends State<LedgerJobsPage> {
  List<JobApplication> _jobs = <JobApplication>[];
  bool _reminderEnabled = false;
  bool _loading = true;
  bool _busy = false;
  String? _error;

  /// 页面创建后读取求职记录与提醒开关。
  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  /// 重读求职记录与提醒偏好；读取失败保留旧列表并提示。
  Future<void> _load() async {
    try { // 读取失败时结束加载并显示错误
      final List<JobApplication> jobs = await LedgerExtrasRepository.listJobs();
      final bool enabled = await LedgerJobReminderService.isEnabled();
      // 读取期间页面可能已关闭，此时不再更新 State。
      if (!mounted) return;
      setState(() { // 读取成功时发布记录与提醒开关
        _jobs = jobs;
        _reminderEnabled = enabled;
        _loading = false;
        _error = null;
      });
      // 已开启提醒时按最新面试时间重排未来 90 天通知。
      if (enabled) unawaited(_rescheduleReminders());
    } catch (error) {
      // 读取失败时结束加载并显示原因。
      if (!mounted) return;
      setState(() { // 读取失败时保留旧列表并显示错误
        _loading = false;
        _error = '读取求职进度失败：$error';
      });
    }
  }

  /// 轻提示；页面已销毁时不再使用失效的 context。
  void _message(String text) {
    // 页面未挂载时直接返回。
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  /// 按当前面试记录重排提醒；失败只提示，不影响求职数据。
  Future<void> _rescheduleReminders() async {
    try { // 提醒调度失败只提示不影响记录
      await LedgerJobReminderService.reschedule(jobs: _jobs);
    } catch (error) {
      // 通知调度失败不阻断求职记录管理。
      _message('面试提醒安排失败：$error');
    }
  }

  /// 切换面试提醒开关：开启时申请权限并排程，关闭时取消本模块通知。
  Future<void> _toggleReminder(bool value) async {
    // 忙碌中不切换开关。
    if (_busy) return;
    setState(() => _busy = true); // 锁定开关避免重复切换
    try { // 开关失败时提示原因保持原状态
      final bool granted = value
          ? await LedgerJobReminderService.requestPermissionIfNeeded()
          : true;
      await LedgerJobReminderService.setEnabled(value);
      if (value) { // 开启时已保存偏好并重排提醒
        await _rescheduleReminders();
      } else { // 关闭时取消本模块全部通知
        await LedgerJobReminderService.cancelAll();
      }
      // 偏好写入成功后才更新界面开关。
      if (mounted) setState(() => _reminderEnabled = value);
      _message(
        !value
            ? '已关闭面试提醒'
            : granted
                ? '已开启面试提醒：面试前 1 小时通知（未来 90 天）'
                : '已开启面试提醒，但系统通知权限未开启，可能收不到',
      );
    } catch (error) {
      // 开关保存失败时提示原因，保持原状态。
      _message('切换面试提醒失败：$error');
    } finally {
      // 恢复按钮可用状态。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 新增或编辑求职记录：弹窗返回结果后写库，并按需重排提醒。
  Future<void> _edit([JobApplication? job]) async {
    // 保存/加载中不叠加弹窗。
    if (_busy || _loading) return;
    final _JobDraft? draft = await showDialog<_JobDraft>(
      context: context,
      builder: (_) => _JobDialog(job: job),
    );
    // 用户取消时不修改。
    if (draft == null || !mounted) return;
    setState(() => _busy = true); // 锁定保存按钮避免重复提交
    try { // 保存失败时提示原因并恢复按钮
      await LedgerExtrasRepository.saveJob(
        id: job?.id,
        company: draft.company,
        position: draft.position,
        stage: draft.stage,
        interviewMs: draft.interviewMs,
        review: draft.review,
        note: draft.note,
      );
      await _load();
      _message(job == null ? '已新增求职记录' : '已保存求职记录');
    } catch (error) {
      // 保存失败时提示原因，保留原列表。
      _message('保存求职记录失败：$error');
    } finally {
      // 恢复按钮可用状态。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 快速推进阶段到下一档；已结束/已录用不再推进。
  Future<void> _advance(JobApplication job) async {
    final int? id = job.id;
    // 未落库、已结束/已录用或忙碌中不推进。
    if (_busy || id == null || job.stage == JobStage.closed || job.stage == JobStage.offered) return;
    final JobStage next = switch (job.stage) {
      JobStage.toApply => JobStage.applied, // 待投递推进到已投递
      JobStage.applied => JobStage.interviewing, // 已投递推进到面试中
      JobStage.interviewing => JobStage.offered, // 面试中推进到已录用
      JobStage.offered => JobStage.closed, // 已录用推进到已结束
      JobStage.closed => JobStage.closed, // 已结束保持不变
    };
    setState(() => _busy = true); // 锁定操作按钮避免重复提交
    try { // 推进失败时提示原因保持原阶段
      await LedgerExtrasRepository.saveJob(
        id: id,
        company: job.company,
        position: job.position,
        stage: next,
        interviewMs: job.interviewAt,
        review: job.review,
        note: job.note,
      );
      await _load();
      _message('已推进到「${next.label}」');
    } catch (error) {
      // 推进失败时提示原因，保持原阶段。
      _message('推进阶段失败：$error');
    } finally {
      // 恢复按钮可用状态。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 编辑某条记录的面试复盘；保存后重读并按需重排提醒。
  Future<void> _editReview(JobApplication job) async {
    final int? id = job.id;
    // 未落库或忙碌中不编辑复盘。
    if (_busy || id == null) return;
    final TextEditingController controller = TextEditingController(text: job.review);
    final String? result = await showDialog<String>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: Text('${job.company} · ${job.position} 复盘'),
        content: TextField(
          controller: controller,
          maxLength: 1000,
          maxLines: 8,
          decoration: const InputDecoration(
            labelText: '本轮面试复盘',
            hintText: '问了哪些问题、答得如何、待改进点',
            border: OutlineInputBorder(),
          ),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(controller.text),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    controller.dispose();
    // 用户取消时保持原复盘。
    if (result == null || !mounted) return;
    setState(() => _busy = true); // 锁定操作按钮避免重复保存复盘
    try { // 复盘保存失败时提示原因
      await LedgerExtrasRepository.saveJob(
        id: id,
        company: job.company,
        position: job.position,
        stage: job.stage,
        interviewMs: job.interviewAt,
        review: result,
        note: job.note,
      );
      await _load();
      _message('复盘已保存');
    } catch (error) {
      // 复盘保存失败时提示原因。
      _message('保存复盘失败：$error');
    } finally {
      // 恢复按钮可用状态。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 删除一条求职记录（先确认）。
  Future<void> _delete(JobApplication job) async {
    final int? id = job.id;
    // 未落库或忙碌中不删除。
    if (_busy || id == null) return;
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: const Text('删除这条求职记录？'),
        content: Text('「${job.company} · ${job.position}」的阶段、面试时间与复盘会一起删除，通知也会在下次重排时取消。'),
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
    // 用户取消时保留记录。
    if (confirmed != true || !mounted) return;
    setState(() => _busy = true); // 锁定操作按钮避免重复删除
    try { // 删除失败时提示原因
      await LedgerExtrasRepository.deleteJob(id);
      await _load();
      _message('已删除求职记录');
    } catch (error) {
      // 删除失败时提示原因。
      _message('删除求职记录失败：$error');
    } finally {
      // 恢复按钮可用状态。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 格式化面试时间为「MM-DD HH:mm」；无时间返回空串。
  String _interviewText(int? ms) {
    // 未安排面试时返回空串，卡片不占据额外行。
    if (ms == null) return '';
    final DateTime time = DateTime.fromMillisecondsSinceEpoch(ms);
    return '${time.month.toString().padLeft(2, '0')}-${time.day.toString().padLeft(2, '0')} '
        '${time.hour.toString().padLeft(2, '0')}:${time.minute.toString().padLeft(2, '0')}';
  }

  /// 页面布局：阶段汇总 + 提醒开关 + 新增按钮 + 记录列表 + 口径说明。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final JobProgressSummary summary =
        summarizeJobApplications(_jobs, now: DateTime.now());
    return Scaffold(
      appBar: AppBar(title: const Text('求职进度')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: <Widget>[
          // 读取中显示细进度条。
          if (_loading) const LinearProgressIndicator(minHeight: 2),
          // 读取失败时显示原因与重试。
          if (_error != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Row(
                children: <Widget>[
                  Expanded(child: Text(_error!)),
                  TextButton(onPressed: _loading ? null : _load, child: const Text('重试')),
                ],
              ),
            ),
          Card(
            margin: const EdgeInsets.only(bottom: 12),
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Text('求职进度汇总', style: theme.textTheme.titleMedium),
                  const SizedBox(height: 6),
                  Text(
                    '共 ${summary.total} 条 · 待投递 ${summary.toApplyCount} · 已投递 ${summary.appliedCount} · 面试中 ${summary.interviewingCount} · 已录用 ${summary.offeredCount} · 已结束 ${summary.closedCount}',
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '未来待面试 ${summary.upcomingInterviewCount} 场（面试时间在现在之后、且未结束/录用）',
                    style: theme.textTheme.bodySmall,
                  ),
                  const SizedBox(height: 8),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('面试时间提醒'),
                    subtitle: const Text('开启后按面试前 1 小时安排本地通知（未来 90 天）'),
                    value: _reminderEnabled,
                    onChanged: _busy || _loading ? null : _toggleReminder,
                  ),
                ],
              ),
            ),
          ),
          FilledButton.icon(
            onPressed: _busy || _loading ? null : () => _edit(),
            icon: const Icon(Icons.add),
            label: const Text('新增求职记录'),
          ),
          const SizedBox(height: 12),
          // 空列表时给出引导。
          if (!_loading && _jobs.isEmpty)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 24),
              child: Text('还没有求职记录。可以记下投了哪家公司、岗位、到哪一步，并写每轮面试复盘。'),
            ),
          // 每条记录一张卡片：阶段标签、面试时间、复盘与操作按钮。
          for (final JobApplication job in _jobs)
            Card(
              margin: const EdgeInsets.only(bottom: 8),
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    Row(
                      children: <Widget>[
                        Expanded(
                          child: Text(
                            '${job.company} · ${job.position}',
                            style: theme.textTheme.titleMedium,
                          ),
                        ),
                        // 阶段标签用不同颜色区分进度。
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                          decoration: BoxDecoration(
                            color: _stageColor(job.stage).withValues(alpha: 0.15),
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: Text(
                            job.stage.label,
                            style: TextStyle(
                              color: _stageColor(job.stage),
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    // 面试时间只在安排了时显示。
                    if (job.interviewAt != null)
                      Text(
                        '面试：${_interviewText(job.interviewAt)}',
                        style: theme.textTheme.bodySmall,
                      ),
                    // 复盘已写时显示摘要，完整内容点「复盘」查看。
                    if (job.review.isNotEmpty)
                      Text(
                        '复盘：${job.review.length > 80 ? '${job.review.substring(0, 80)}…' : job.review}',
                        style: theme.textTheme.bodySmall,
                      ),
                    if (job.note.isNotEmpty) // 备注非空才显示
                      Text(job.note, style: theme.textTheme.bodySmall),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      children: <Widget>[
                        // 未结束/录用时可快速推进阶段。
                        if (job.stage != JobStage.closed && job.stage != JobStage.offered)
                          OutlinedButton.icon(
                            onPressed: _busy ? null : () => _advance(job),
                            icon: const Icon(Icons.arrow_forward, size: 16),
                            label: const Text('推进阶段'),
                          ),
                        TextButton.icon(
                          onPressed: _busy ? null : () => _editReview(job),
                          icon: const Icon(Icons.rate_review_outlined, size: 16),
                          label: const Text('复盘'),
                        ),
                        TextButton.icon(
                          onPressed: _busy ? null : () => _edit(job),
                          icon: const Icon(Icons.edit_outlined, size: 16),
                          label: const Text('编辑'),
                        ),
                        TextButton(
                          onPressed: _busy ? null : () => _delete(job),
                          child: const Text('删除'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          const SizedBox(height: 8),
          Text(
            '口径：阶段、面试时间与复盘都由你手动维护，不代表真实招聘系统结果；面试提醒在系统通知开启、应用未被强停时按本地时间发送，可能延迟；所有内容只保存在本机。',
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }

  /// 阶段标签颜色：待投递灰、已投递蓝、面试中橙、已录用绿、已结束灰。
  Color _stageColor(JobStage stage) => switch (stage) {
    JobStage.toApply => Colors.grey.shade700, // 待投递显示灰色标签
    JobStage.applied => Colors.blue.shade700, // 已投递显示蓝色标签
    JobStage.interviewing => Colors.orange.shade800, // 面试中显示橙色标签
    JobStage.offered => Colors.green.shade700, // 已录用显示绿色标签
    JobStage.closed => Colors.grey.shade500, // 已结束显示灰色标签
  };
}
// #endregion

// #region 求职记录编辑弹窗
/// 求职记录弹窗结果：字段（面试时间为毫秒戳）。
class _JobDraft {
  /// 构造：所有字段由弹窗收集并校验。
  const _JobDraft({
    required this.company,
    required this.position,
    required this.stage,
    this.interviewMs,
    required this.review,
    required this.note,
  });

  final String company;
  final String position;
  final JobStage stage;
  final int? interviewMs;
  final String review;
  final String note;
}

/// 求职记录编辑弹窗；表单与保存按钮，不接触数据库。
class _JobDialog extends StatefulWidget {
  /// 构造：job 为空表示新增，否则编辑。
  const _JobDialog({this.job});

  /// 正在编辑的记录；为空表示新增。
  final JobApplication? job;

  /// 创建弹窗状态。
  @override
  State<_JobDialog> createState() => _JobDialogState();
}

/// 求职弹窗状态：公司/岗位/阶段/面试时间/复盘/备注输入。
class _JobDialogState extends State<_JobDialog> {
  late final TextEditingController _company = TextEditingController(text: widget.job?.company ?? '');
  late final TextEditingController _position = TextEditingController(text: widget.job?.position ?? '');
  late JobStage _stage = widget.job?.stage ?? JobStage.toApply;
  late DateTime? _interview = widget.job?.interviewAt == null
      ? null
      : DateTime.fromMillisecondsSinceEpoch(widget.job!.interviewAt!);
  late final TextEditingController _review = TextEditingController(text: widget.job?.review ?? '');
  late final TextEditingController _note = TextEditingController(text: widget.job?.note ?? '');
  String? _error;

  /// 释放全部输入控制器；它们由本 State 创建。
  @override
  void dispose() {
    _company.dispose();
    _position.dispose();
    _review.dispose();
    _note.dispose();
    super.dispose();
  }

  /// 校验并返回草稿；非法输入只在弹窗内提示。
  void _submit() {
    final String company = _company.text.trim();
    final String position = _position.text.trim();
    // 公司与岗位必填且不超过 80 字。
    if (company.isEmpty || position.isEmpty || company.length > 80 || position.length > 80) {
      setState(() => _error = '公司与岗位名称需为 1 至 80 个字符'); // 字段非法时提示原因并保留输入
      return;
    }
    Navigator.of(context).pop(
      _JobDraft(
        company: company,
        position: position,
        stage: _stage,
        interviewMs: _interview?.millisecondsSinceEpoch,
        review: _review.text.trim(),
        note: _note.text.trim(),
      ),
    );
  }

  /// 弹窗布局：公司/岗位/阶段/面试时间/复盘/备注。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return AlertDialog(
      title: Text(widget.job == null ? '新增求职记录' : '编辑求职记录'),
      content: SizedBox(
        width: 440,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              TextField(
                controller: _company,
                maxLength: 80,
                decoration: const InputDecoration(labelText: '公司名称', border: OutlineInputBorder()),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: _position,
                maxLength: 80,
                decoration: const InputDecoration(labelText: '岗位名称', border: OutlineInputBorder()),
              ),
              const SizedBox(height: 8),
              DropdownButtonFormField<JobStage>(
                initialValue: _stage,
                decoration: const InputDecoration(labelText: '当前阶段', border: OutlineInputBorder()),
                items: <DropdownMenuItem<JobStage>>[
                  // 五个阶段各一个选项。
                  for (final JobStage stage in JobStage.values)
                    DropdownMenuItem<JobStage>(value: stage, child: Text(stage.label)),
                ],
                onChanged: (JobStage? value) {
                  // 下拉清空回调传入 null 时保持原阶段。
                  if (value != null) setState(() => _stage = value);
                },
              ),
              const SizedBox(height: 8),
              // 面试时间：选择日期时间，可清除表示未安排。
              Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      _interview == null
                          ? '面试时间：未安排'
                          : '面试：${_interview!.month.toString().padLeft(2, '0')}-${_interview!.day.toString().padLeft(2, '0')} '
                              '${_interview!.hour.toString().padLeft(2, '0')}:${_interview!.minute.toString().padLeft(2, '0')}',
                    ),
                  ),
                  TextButton(
                    onPressed: () async {
                      final DateTime? date = await showDatePicker(
                        context: context,
                        initialDate: _interview ?? DateTime.now(),
                        firstDate: DateTime(2000),
                        lastDate: DateTime(2100),
                      );
                      // 取消日期选择时保持原时间。
                      if (date == null || !mounted) return;
                      final TimeOfDay? time = await showTimePicker(
                        context: context,
                        initialTime: TimeOfDay.fromDateTime(_interview ?? DateTime.now()),
                      );
                      // 取消时间选择时保持原时间。
                      if (time == null || !mounted) return;
                      setState(() { // 选中日期时间后刷新显示
                        _interview = DateTime(
                          date.year,
                          date.month,
                          date.day,
                          time.hour,
                          time.minute,
                        );
                      });
                    },
                    child: const Text('选择'),
                  ),
                  // 已安排面试时提供清除入口。
                  if (_interview != null)
                    TextButton(
                      onPressed: () => setState(() => _interview = null), // 清除面试时间只改本次草稿
                      child: const Text('清除'),
                    ),
                ],
              ),
              const SizedBox(height: 8),
              TextField(
                controller: _review,
                maxLength: 1000,
                maxLines: 4,
                decoration: const InputDecoration(labelText: '面试复盘（可选）', border: OutlineInputBorder()),
              ),
              TextField(
                controller: _note,
                maxLength: 1000,
                maxLines: 2,
                decoration: const InputDecoration(labelText: '备注（薪资期望/投递渠道等，可选）', border: OutlineInputBorder()),
              ),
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
        FilledButton(onPressed: _submit, child: const Text('保存')),
      ],
    );
  }
}
// #endregion
