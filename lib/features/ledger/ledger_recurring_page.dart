// ─────────────────────────────────────────────────────────────
// 职责：固定收支规则管理与月度待确认清单；只有用户确认才写入流水。
// 对外入口：LedgerRecurringPage，返回是否有账目变化供主页面刷新。
// 取舍：进入页面按规则生成当月待确认项，生成不会写入 entries；
//       已确认/跳过项只读，修改仅作用于待确认快照；报表天然不包含未确认项。
// ─────────────────────────────────────────────────────────────

import 'dart:async';

import 'package:flutter/material.dart';

import 'ledger_domain.dart';
import 'ledger_recurring_domain.dart';
import 'ledger_recurring_reminder.dart';
import 'ledger_repository.dart';

/// 打开固定收支待确认页；返回 true 表示有账目提交，调用方应刷新主快照。
Future<bool?> showLedgerRecurringPage(
  BuildContext context, {
  required String month,
}) => Navigator.of(context).push<bool>(
  MaterialPageRoute<bool>(
    builder: (_) => LedgerRecurringPage(initialMonth: month),
  ),
);

/// 固定收支管理页；月份从主页面带入，返回时告知是否产生新账目。
class LedgerRecurringPage extends StatefulWidget {
  /// 使用当前查看月份，不自行读取系统日期，保持与主页面一致。
  const LedgerRecurringPage({super.key, required this.initialMonth});

  /// 主页面当前月份 yyyy-MM。
  final String initialMonth;

  /// 创建页面状态；规则、待确认清单和分类账户快照都活在下面那个 State 里。
  @override
  State<LedgerRecurringPage> createState() => _LedgerRecurringPageState();
}

// 固定收支页状态：月份、分类账户快照、规则与待确认清单，以及操作锁。
class _LedgerRecurringPageState extends State<LedgerRecurringPage> {
  LedgerSnapshot? _snapshot;
  List<RecurringRule> _rules = const <RecurringRule>[];
  List<RecurringPending> _pendings = const <RecurringPending>[];
  late String _month = widget.initialMonth;
  bool _loading = true;
  bool _busy = false;
  // 固定账单/订阅到期提醒开关：只在用户主动开启时申请权限并排程未来 90 天。
  bool _reminderEnabled = false;
  String? _error;

  /// 首帧后加载分类/账户与规则，并按规则生成当月待确认项。
  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  /// 读取整份快照与规则，再生成/读取当月待确认项。
  Future<void> _load() async {
    if (!mounted) return; // 页面已销毁时不再更新状态
    // 进入加载态并清除旧错误，避免重试时仍显示上次失败。
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      // 分类/账户用主快照，规则与待确认在独立表中，不混入 entries 聚合。
      final LedgerSnapshot snapshot = await LedgerRepository.loadSnapshot();
      final List<RecurringRule> rules =
          await LedgerRepository.listRecurringRules();
      // 生成只写入 recurring_pending，未确认项不会被任何报表读取。
      await LedgerRepository.generateRecurringPending(_month);
      final List<RecurringPending> pendings =
          await LedgerRepository.listRecurringPending(_month);
      final bool reminderEnabled = await LedgerRecurringReminderService.isEnabled();
      if (!mounted) return;
      // 四类数据全部读取成功才一次性发布；避免界面短暂显示新旧混合的列表。
      setState(() {
        _snapshot = snapshot;
        _rules = rules;
        _pendings = pendings;
        _reminderEnabled = reminderEnabled;
        _loading = false;
      });
      // 已开启提醒时按最新规则重排未来 90 天；失败只提示，不影响规则与待确认读取。
      if (reminderEnabled) unawaited(_rescheduleReminders());
    } catch (error) {
      // 读取失败保留旧列表并禁用操作，不让用户基于过期分类确认入账。
      if (mounted) // 仍挂载才结束加载并显示错误
        setState(() {
          _loading = false;
          _error = '固定收支加载失败：$error';
        });
    }
  }

  /// 按当前规则重排固定账单提醒（吞掉通知错误，不把提醒失败混同于账目失败）。
  Future<void> _rescheduleReminders() async {
    try { // 通知调度失败只被吞掉，不阻断规则管理
      await LedgerRecurringReminderService.reschedule(rules: _rules);
    } catch (_) {
      // 通知调度失败不阻断规则管理，用户可在开关处重试。
    }
  }

  /// 切换固定账单/订阅提醒：开启时申请权限并排程，关闭时取消本模块全部通知。
  Future<void> _toggleReminder(bool value) async {
    // 已有保存/确认操作时不允许并发切换。
    if (_busy) return;
    setState(() => _busy = true); // 锁定页面并禁用其他保存操作
    try { // 失败时保持原开关状态并提示原因
      final bool granted = value
          ? await LedgerRecurringReminderService.requestPermissionIfNeeded()
          : true;
      await LedgerRecurringReminderService.setEnabled(value);
      if (value) { // 开启：申请权限、保存偏好并重排未来 90 天通知
        final int days = await LedgerRecurringReminderService.reschedule(rules: _rules);
        // 提醒开关状态只在写入成功后更新，避免界面与实际偏好不一致。
        if (mounted) setState(() => _reminderEnabled = true);
        // 通知权限被拒绝时明确说明可能收不到，不假装已送达。
        _message(
          !granted
              ? '提醒已开启，但系统通知权限未开启，可能收不到（已排程 $days 条）'
              : '已开启固定收支提醒：未来 90 天排程 $days 条（到期前 1 天与当天 09:00，系统可能延迟）',
        );
      } else { // 关闭：保存偏好并取消本模块全部通知
        await LedgerRecurringReminderService.cancelAll();
        if (mounted) setState(() => _reminderEnabled = false); // 只在仍挂载时复位开关
        _message('已关闭固定收支提醒');
      }
    } catch (error) {
      // 开关保存或通知调度失败时提示，原开关状态保持不变。
      _message('切换固定收支提醒失败：$error');
    } finally {
      // 无论成功失败都释放操作锁。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 只有一个操作在执行，避免确认弹窗与列表刷新交错。
  bool get _canAct =>
      mounted && !_loading && !_busy && _error == null && _snapshot != null;

  /// 页面内反馈；已销毁时静默丢弃。
  void _message(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  /// 统一执行写操作：锁按钮、显示错误、成功后重新读取快照。
  Future<void> _act(Future<void> Function() action, String success) async {
    if (!_canAct) return;
    setState(() => _busy = true);
    try {
      await action();
      // 成功写入后给出反馈；主页面返回时统一刷新，避免依赖弹窗结果。
      if (mounted) _message(success);
      await _load();
    } catch (error) {
      // 失败保留原列表与原输入状态，明确告知用户没有提交。
      if (mounted) _message('操作未完成：$error');
    } finally {
      // 无论成功失败都解除操作锁，用户可重试或取消。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 切换月份只改待确认清单范围，不改规则定义。
  Future<void> _pickMonth() async {
    final String? month = await showDialog<String>(
      context: context,
      builder: (_) => _MonthDialog(initial: _month),
    );
    // 取消保持原月；确认后重新生成并读取该月待确认。
    if (!mounted || month == null || month == _month) return;
    setState(() => _month = month);
    await _load();
  }

  /// 解析用户输入的元为整数分；不使用 double 中转，避免金额精度问题。
  int? _parseCents(String text) {
    final String value = text.trim();
    // 只接受非负整数元或最多两位小数，空值/负号/多余小数都拒绝。
    final RegExp pattern = RegExp(r'^\d+(\.\d{1,2})?$');
    if (!pattern.hasMatch(value)) return null;
    final List<String> parts = value.split('.');
    final BigInt yuan = BigInt.parse(parts.first);
    final BigInt cents = parts.length == 1
        ? BigInt.zero
        : BigInt.parse(parts.last.padRight(2, '0'));
    final BigInt total = yuan * BigInt.from(100) + cents;
    // 上限沿用 SQLite int64，超出范围明确拒绝，不静默截断。
    if (total <= BigInt.zero || total > BigInt.from(0x7fffffffffffffff))
      return null;
    return total.toInt();
  }

  /// 金额显示把整数分还原为两位小数元，不丢失精度。
  String _yuan(int cents) =>
      '${cents ~/ 100}.${(cents % 100).toString().padLeft(2, '0')}';

  /// 打开待确认编辑；保存后只修改待确认快照，不立即入账。
  Future<void> _editPending(RecurringPending item) async {
    final LedgerSnapshot snapshot = _snapshot!;
    final Map<String, Object?>? values = await showDialog<Map<String, Object?>>(
      context: context,
      builder: (_) => _PendingEditor(
        item: item,
        snapshot: snapshot,
        parseCents: _parseCents,
      ),
    );
    // 取消或页面销毁时不写库；返回值已由弹窗完成金额与日期校验。
    if (!mounted || values == null) return;
    await _act(
      () => LedgerRepository.updateRecurringPending(
        id: item.id,
        amountCents: values['amountCents'] as int,
        categoryId: values['categoryId'] as int,
        accountId: values['accountId'] as int?,
        note: values['note'] as String,
        dateKey: values['dateKey'] as String,
      ),
      '待确认事项已修改；确认前不会计入流水',
    );
  }

  /// 确认后写流水；确认本身就是一次明确的用户提交。
  Future<void> _confirm(RecurringPending item) async {
    // 只允许确认仍待处理的事项，已确认项没有二次入账入口。
    if (!item.isPending) return;
    await _act(() async {
      await LedgerRepository.confirmRecurringPending(item.id);
    }, '已确认并入账；流水与报表已更新');
  }

  /// 跳过仅改待确认状态，不生成任何账目。
  Future<void> _skip(RecurringPending item) async {
    if (!item.isPending) return;
    await _act(
      () => LedgerRepository.skipRecurringPending(item.id),
      '已跳过；未生成账目',
    );
  }

  /// 打开规则编辑；新增使用 id=null，编辑传原规则。
  Future<void> _editRule(RecurringRule? rule) async {
    final LedgerSnapshot snapshot = _snapshot!;
    final Map<String, Object?>? values = await showDialog<Map<String, Object?>>(
      context: context,
      builder: (_) =>
          _RuleEditor(rule: rule, snapshot: snapshot, parseCents: _parseCents),
    );
    if (!mounted || values == null) return;
    await _act(
      () => LedgerRepository.saveRecurringRule(
        id: rule?.id,
        title: values['title'] as String,
        type: values['type'] as int,
        amountCents: values['amountCents'] as int,
        categoryId: values['categoryId'] as int,
        accountId: values['accountId'] as int?,
        note: values['note'] as String,
        dayOfMonth: values['dayOfMonth'] as int,
      ),
      rule == null ? '固定规则已创建' : '固定规则已更新',
    );
  }

  /// 规则操作菜单分派：编辑、归档/恢复、删除都需要明确入口。
  Future<void> _ruleAction(RecurringRule rule, String action) async {
    // 删除前明确说明只删规则，已生成待确认不受影响。
    if (action == 'delete') {
      final bool? yes = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('删除固定规则？'),
          content: const Text('仅删除规则定义；已生成的待确认事项保留，已入账流水不受影响。'),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('删除'),
            ),
          ],
        ),
      );
      if (!mounted || yes != true) return;
      await _act(
        () => LedgerRepository.deleteRecurringRule(rule.id),
        '固定规则已删除',
      );
      return;
    }
    // 归档/恢复只影响未来生成，不改已生成项。
    await _act(
      () =>
          LedgerRepository.setRecurringRuleArchived(rule.id, !rule.isArchived),
      rule.isArchived ? '规则已恢复' : '规则已归档，不再生成新事项',
    );
  }

  /// 固定收支管理页面布局；主页面返回后总是刷新整份快照。
  @override
  Widget build(BuildContext context) => PopScope<bool>(
    canPop: !_busy,
    child: Scaffold(
      appBar: AppBar(
        title: const Text('固定收支待确认'),
        actions: <Widget>[
          // 月份决定待确认清单范围；规则定义按月复用，不因切月改变。
          IconButton(
            tooltip: '切换月份',
            onPressed: _canAct ? _pickMonth : null,
            icon: const Icon(Icons.calendar_month_outlined),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(12),
        children: <Widget>[
          // 规则说明与生成边界固定展示，避免用户把待确认当成已记账。
          Card(
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Text(
                '当前月份 $_month。系统按规则生成待确认事项，但不会自动记账；'
                '只有点“确认入账”才写入流水与报表。未确认项可修改金额、日期和分类后确认，也可跳过。',
              ),
            ),
          ),
          // 固定账单/订阅到期提醒：每月计划日当天 09:00 一条本地通知，不自动入账。
          Card(
            child: SwitchListTile(
              title: const Text('固定账单/订阅到期提醒'),
              subtitle: Text(
                '开启后在未来 90 天的每月计划日「到期前 1 天」与「当天」09:00 各提醒一次（含固定收入）；'
                '归档规则不提醒；仅在打开此页时重排未来窗口；不会自动记账。'
                '每月固定支出合计 ¥${centsToDisplay(recurringMonthlyTotal(_rules, type: 0))}，'
                '固定收入合计 ¥${centsToDisplay(recurringMonthlyTotal(_rules, type: 1))}（未归档 ${_rules.where((RecurringRule r) => !r.isArchived).length} 条）。',
              ),
              value: _reminderEnabled,
              onChanged: _busy || _loading ? null : _toggleReminder,
            ),
          ),
          // 读取失败保留旧数据但禁用所有操作，避免基于过期分类入账。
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
          if (_loading) const LinearProgressIndicator(), // 加载中显示细进度条
          const SizedBox(height: 8),
          // 待确认区置顶，用户进来先处理当月事项，再管理规则。
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: <Widget>[
              Text(
                '待确认 · ${_pendings.length} 项',
                style: Theme.of(context).textTheme.titleLarge,
              ),
              FilledButton.tonalIcon(
                onPressed: _canAct ? () => _editRule(null) : null,
                icon: const Icon(Icons.add),
                label: const Text('新增规则'),
              ),
            ],
          ),
          const SizedBox(height: 8),
          // 无待确认项时给出明确空态，规则列表仍可滚动查看。
          if (_pendings.isEmpty && !_loading)
            const Padding(
              padding: EdgeInsets.all(16),
              child: Text('本月暂无待确认事项。可新增固定规则或切换月份。'),
            ),
          // 每项独立卡片，已处理项只读，不提供二次操作。
          for (final RecurringPending item in _pendings)
            _buildPendingCard(item),
          const SizedBox(height: 16),
          Text(
            '固定规则 · ${_rules.length} 项',
            style: Theme.of(context).textTheme.titleLarge,
          ),
          const SizedBox(height: 8),
          if (_rules.isEmpty && !_loading) // 无规则时给出说明，不显示空白区域
            const Padding(
              padding: EdgeInsets.all(16),
              child: Text('暂无固定规则。房租、订阅费、工资等可设置为每月固定收支。'),
            ),
          // 规则列表懒构建，归档项也显示以便恢复。
          for (final RecurringRule rule in _rules) _buildRuleCard(rule),
        ],
      ),
    ),
  );

  /// 单条待确认卡片：显示当前可修改快照与确认状态。
  Widget _buildPendingCard(RecurringPending item) {
    // 已处理项不再显示确认/跳过，避免重复操作的误解。
    final String status = switch (item.status) {
      1 => '已确认入账',
      2 => '已跳过',
      _ => '待确认',
    };
    return Card(
      key: ValueKey<int>(item.id),
      margin: const EdgeInsets.only(bottom: 8),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            // 类型与状态同行，金额用等宽数字避免逐位跳动。
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: <Widget>[
                Text(
                  item.type == 1 ? '收入' : '支出',
                  style: Theme.of(context).textTheme.labelLarge,
                ),
                Chip(visualDensity: VisualDensity.compact, label: Text(status)),
              ],
            ),
            Text(
              '¥${_yuan(item.amountCents)}',
              style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
              ),
            ),
            Text(
              '日期 ${item.date}　分类 ${_categoryName(item.categoryId)}　账户 ${_accountName(item.accountId)}',
            ),
            // 备注可空；空串时不显示多余空白行。
            if (item.note.isNotEmpty) Text('备注：${item.note}'),
            const SizedBox(height: 8),
            // 未确认项提供编辑、确认和跳过；已处理项只读展示。
            if (item.isPending)
              Wrap(
                spacing: 8,
                children: <Widget>[
                  TextButton.icon(
                    onPressed: _canAct ? () => _editPending(item) : null,
                    icon: const Icon(Icons.edit_outlined),
                    label: const Text('修改'),
                  ),
                  FilledButton.icon(
                    onPressed: _canAct ? () => _confirm(item) : null,
                    icon: const Icon(Icons.check),
                    label: const Text('确认入账'),
                  ),
                  TextButton(
                    onPressed: _canAct ? () => _skip(item) : null,
                    child: const Text('跳过'),
                  ),
                ],
              ),
          ],
        ),
      ),
    );
  }

  /// 单条规则卡片：显示默认金额、每月日期与管理菜单。
  Widget _buildRuleCard(RecurringRule rule) => Card(
    key: ValueKey<int>(rule.id),
    margin: const EdgeInsets.only(bottom: 8),
    child: ListTile(
      title: Text(recurringPendingTitle(rule)),
      subtitle: Text(
        '${rule.type == 1 ? '收入' : '支出'} ¥${_yuan(rule.amountCents)} · 每月 ${rule.dayOfMonth} 日'
        '${rule.isArchived ? ' · 已归档' : ''}',
      ),
      // 操作锁覆盖弹窗到写库，避免连点修改同一规则。
      trailing: PopupMenuButton<String>(
        enabled: _canAct,
        onSelected: (String action) {
          // 编辑与删除/归档共用入口，动作字符串逐项分派。
          if (action == 'edit')
            unawaited(_editRule(rule));
          else
            unawaited(_ruleAction(rule, action));
        },
        itemBuilder: (_) => <PopupMenuEntry<String>>[
          const PopupMenuItem<String>(value: 'edit', child: Text('编辑规则')),
          PopupMenuItem<String>(
            value: 'archive',
            child: Text(rule.isArchived ? '恢复规则' : '归档规则'),
          ),
          const PopupMenuItem<String>(value: 'delete', child: Text('删除规则')),
        ],
      ),
    ),
  );

  /// 分类名从主快照读取，历史/停用分类也能显示原名。
  String _categoryName(int id) =>
      _snapshot!.categories
          .where((LedgerCategory item) => item.id == id)
          .map((LedgerCategory item) => item.name)
          .firstOrNull ??
      '分类已失效';

  /// 未分配账户明确显示，不伪造一个默认账户名。
  String _accountName(int? id) {
    // null 是明确的未分配，不是失效账户。
    if (id == null) return '未分配';
    return _snapshot!.accounts
            .where((LedgerAccount item) => item.id == id)
            .map((LedgerAccount item) => item.name)
            .firstOrNull ??
        '账户已失效';
  }
}

// #region 弹窗
/// 简单月份输入弹窗；主页面的月份选择器不依赖本模块，这里只做格式校验。
class _MonthDialog extends StatefulWidget {
  /// 预填当前月份，用户可直接改。
  const _MonthDialog({required this.initial});

  /// 初始 yyyy-MM 文本。
  final String initial;

  /// 创建月份输入状态。
  @override
  State<_MonthDialog> createState() => _MonthDialogState();
}

// 月份输入弹窗状态：保存输入文本与格式错误，校验后才返回月份。
class _MonthDialogState extends State<_MonthDialog> {
  // 月份输入控制器随弹窗生命周期释放。
  final TextEditingController _controller = TextEditingController();
  String? _error;

  /// 首帧填入初始月份。
  @override
  void initState() {
    super.initState();
    _controller.text = widget.initial;
  }

  /// 释放输入控制器。
  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  // 严格校验 yyyy-MM，避免非法月份生成跨月待确认项。
  void _submit() {
    final String value = _controller.text.trim();
    final bool valid =
        RegExp(r'^\d{4}-(0[1-9]|1[0-2])$').hasMatch(value) &&
        int.parse(value.substring(0, 4)) > 0;
    // 格式错误留在弹窗内修正，不返回坏月份给调用方。
    if (!valid) {
      setState(() => _error = '请输入有效月份，格式 yyyy-MM');
      return;
    }
    Navigator.of(context).pop(value);
  }

  /// 月份输入布局。
  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('选择月份'),
    content: TextField(
      controller: _controller,
      decoration: InputDecoration(labelText: '月份 yyyy-MM', errorText: _error),
    ),
    actions: <Widget>[
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(onPressed: _submit, child: const Text('确定')),
    ],
  );
}

/// 待确认事项编辑弹窗；只改待确认快照，不触碰 entries。
class _PendingEditor extends StatefulWidget {
  /// 传入原事项、分类账户快照与金额解析器。
  const _PendingEditor({
    required this.item,
    required this.snapshot,
    required this.parseCents,
  });

  /// 正在编辑的待确认项。
  final RecurringPending item;

  /// 分类与账户来源。
  final LedgerSnapshot snapshot;

  /// 页面提供的精确金额解析函数。
  final int? Function(String) parseCents;

  /// 创建编辑状态。
  @override
  State<_PendingEditor> createState() => _PendingEditorState();
}

// 待确认编辑状态：金额/日期/备注输入与分类账户选择，确认前不写库。
class _PendingEditorState extends State<_PendingEditor> {
  // 金额、日期、备注控制器随弹窗释放。
  late final TextEditingController _amount = TextEditingController(
    text:
        '${widget.item.amountCents ~/ 100}.${(widget.item.amountCents % 100).toString().padLeft(2, '0')}',
  );
  late final TextEditingController _date = TextEditingController(
    text: widget.item.date,
  );
  late final TextEditingController _note = TextEditingController(
    text: widget.item.note,
  );
  late int _categoryId;
  late int? _accountId;
  String? _error;

  /// 失效分类在首次构建时改为同类型首项，避免不改下拉就提交失效关联。
  @override
  void initState() {
    super.initState();
    final int original = widget.item.categoryId;
    final List<LedgerCategory> choices = widget.snapshot.categories
        .where(
          (LedgerCategory item) =>
              item.type == widget.item.type && !item.isArchived,
        )
        .toList();
    _categoryId = choices.any((LedgerCategory item) => item.id == original)
        ? original
        : choices.firstOrNull?.id ?? 0;
    _accountId = widget.item.accountId;
  }

  /// 释放全部输入控制器。
  @override
  void dispose() {
    _amount.dispose();
    _date.dispose();
    _note.dispose();
    super.dispose();
  }

  // 校验后返回完整表单值；金额用整数分，日期必须仍在原月份。
  void _submit() {
    final int? cents = widget.parseCents(_amount.text);
    final String date = _date.text.trim();
    // 金额与日期都合法才提交，错误在弹窗内展示。
    if (cents == null) {
      setState(() => _error = '金额需为正数，最多两位小数');
      return;
    }
    if (!date.startsWith('${widget.item.month}-')) {
      setState(() => _error = '日期必须仍在 ${widget.item.month} 内');
      return;
    }
    Navigator.of(context).pop(<String, Object?>{
      'amountCents': cents,
      'dateKey': date,
      'categoryId': _categoryId,
      'accountId': _accountId,
      'note': _note.text.trim(),
    });
  }

  /// 编辑表单布局。
  @override
  Widget build(BuildContext context) {
    // 分类下拉只列同类型且未停用的项；失效的原分类需要用户重新选择。
    final List<LedgerCategory> categories = widget.snapshot.categories
        .where(
          (LedgerCategory item) =>
              item.type == widget.item.type && !item.isArchived,
        )
        .toList();
    // 账户下拉排除停用项；未分配用特殊值 null 表示，不伪造账户。
    final List<LedgerAccount> accounts = widget.snapshot.accounts
        .where((LedgerAccount item) => !item.isArchived)
        .toList();
    return AlertDialog(
      title: const Text('修改待确认事项'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            TextField(
              controller: _amount,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(labelText: '金额（元）'),
            ),
            TextField(
              controller: _date,
              decoration: InputDecoration(
                labelText: '日期（${widget.item.month}-dd）',
              ),
            ),
            // 失效的原分类不在下拉中，用户必须明确重选。
            DropdownButton<int>(
              value: categories.any((item) => item.id == _categoryId)
                  ? _categoryId
                  : categories.firstOrNull?.id,
              isExpanded: true,
              items: <DropdownMenuItem<int>>[
                for (final LedgerCategory item in categories)
                  DropdownMenuItem<int>(value: item.id, child: Text(item.name)),
              ],
              onChanged: (int? value) {
                // 只在仍有可选分类时更新，不把 null 写进必填分类。
                if (value != null) setState(() => _categoryId = value);
              },
            ),
            DropdownButton<int?>(
              value: _accountId,
              isExpanded: true,
              hint: const Text('未分配账户'),
              items: <DropdownMenuItem<int?>>[
                const DropdownMenuItem<int?>(value: null, child: Text('未分配')),
                for (final LedgerAccount item in accounts)
                  DropdownMenuItem<int?>(
                    value: item.id,
                    child: Text(item.name),
                  ),
              ],
              onChanged: (int? value) => setState(() => _accountId = value),
            ),
            TextField(
              controller: _note,
              decoration: const InputDecoration(labelText: '备注'),
            ),
            // 校验失败后用户可直接修正，弹窗不关闭。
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
        FilledButton(onPressed: _submit, child: const Text('保存待确认')),
      ],
    );
  }
}

/// 固定规则编辑弹窗；新增与编辑共用同一表单。
class _RuleEditor extends StatefulWidget {
  /// 规则为空表示新增，非空表示编辑。
  const _RuleEditor({
    required this.rule,
    required this.snapshot,
    required this.parseCents,
  });

  /// 原规则或 null。
  final RecurringRule? rule;

  /// 分类与账户来源。
  final LedgerSnapshot snapshot;

  /// 金额解析器。
  final int? Function(String) parseCents;

  /// 创建规则编辑状态。
  @override
  State<_RuleEditor> createState() => _RuleEditorState();
}

// 规则编辑状态：名称、金额、日期、类型与关联选择，统一校验后返回。
class _RuleEditorState extends State<_RuleEditor> {
  // 文本控制器随弹窗释放。
  late final TextEditingController _title = TextEditingController(
    text: widget.rule?.title ?? '',
  );
  late final TextEditingController _amount = TextEditingController(
    text: widget.rule == null
        ? '0'
        : '${widget.rule!.amountCents ~/ 100}.${(widget.rule!.amountCents % 100).toString().padLeft(2, '0')}',
  );
  late final TextEditingController _day = TextEditingController(
    text: (widget.rule?.dayOfMonth ?? 1).toString(),
  );
  late final TextEditingController _note = TextEditingController(
    text: widget.rule?.note ?? '',
  );
  late int _type = widget.rule?.type ?? 0;
  late int _categoryId;
  late int? _accountId;
  String? _error;

  /// 首次构建时把原分类规范到当前同类型启用分类，避免未改动下拉就提交空分类。
  @override
  void initState() {
    super.initState();
    final int original = widget.rule?.categoryId ?? 0;
    // 原分类仍可选时保留，失效时退回同类型首项，用户可再修改。
    final List<LedgerCategory> choices = widget.snapshot.categories
        .where((LedgerCategory item) => item.type == _type && !item.isArchived)
        .toList();
    _categoryId = choices.any((LedgerCategory item) => item.id == original)
        ? original
        : choices.firstOrNull?.id ?? 0;
    _accountId = widget.rule?.accountId;
  }

  /// 释放全部输入控制器。
  @override
  void dispose() {
    _title.dispose();
    _amount.dispose();
    _day.dispose();
    _note.dispose();
    super.dispose();
  }

  // 提交前完成金额、日期与必选分类校验，不把坏值交给仓库。
  void _submit() {
    final int? cents = widget.parseCents(_amount.text);
    final int? day = int.tryParse(_day.text.trim());
    // 金额必须为正，日期 1～31，分类必须已选，否则留在弹窗内修正。
    if (cents == null) {
      setState(() => _error = '金额需为正数，最多两位小数');
      return;
    }
    if (day == null || day < 1 || day > 31) {
      setState(() => _error = '每月日期需在 1～31 之间');
      return;
    }
    if (_categoryId <= 0) {
      setState(() => _error = '请选择分类');
      return;
    }
    Navigator.of(context).pop(<String, Object?>{
      'title': _title.text.trim(),
      'type': _type,
      'amountCents': cents,
      'categoryId': _categoryId,
      'accountId': _accountId,
      'note': _note.text.trim(),
      'dayOfMonth': day,
    });
  }

  /// 规则表单布局。
  @override
  Widget build(BuildContext context) {
    // 类型变化后旧分类可能不适用，重置为同类型首个启用分类。
    final List<LedgerCategory> categories = widget.snapshot.categories
        .where((LedgerCategory item) => item.type == _type && !item.isArchived)
        .toList();
    final int? effectiveCategory =
        categories.any((item) => item.id == _categoryId)
        ? _categoryId
        : categories.firstOrNull?.id;
    final List<LedgerAccount> accounts = widget.snapshot.accounts
        .where((LedgerAccount item) => !item.isArchived)
        .toList();
    return AlertDialog(
      title: Text(widget.rule == null ? '新增固定规则' : '编辑固定规则'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            TextField(
              controller: _title,
              decoration: const InputDecoration(labelText: '名称（如房租、订阅费）'),
            ),
            // 规则只支持收入或支出，转账不是固定规则。
            SegmentedButton<int>(
              segments: const <ButtonSegment<int>>[
                ButtonSegment<int>(value: 0, label: Text('支出')),
                ButtonSegment<int>(value: 1, label: Text('收入')),
              ],
              selected: <int>{_type},
              onSelectionChanged: (Set<int> selected) {
                // 切换类型时同步清空分类选择，避免跨类型误关联。
                if (selected.isEmpty) return;
                setState(() {
                  _type = selected.first;
                  _categoryId = 0;
                });
              },
            ),
            TextField(
              controller: _amount,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(labelText: '默认金额（元）'),
            ),
            TextField(
              controller: _day,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(labelText: '每月第几天（1～31）'),
            ),
            DropdownButton<int?>(
              value: effectiveCategory,
              isExpanded: true,
              hint: const Text('请选择分类'),
              items: <DropdownMenuItem<int?>>[
                for (final LedgerCategory item in categories)
                  DropdownMenuItem<int?>(
                    value: item.id,
                    child: Text(item.name),
                  ),
              ],
              onChanged: (int? value) {
                // 分类为空时不更新，提交时给出明确提示。
                if (value != null) setState(() => _categoryId = value);
              },
            ),
            DropdownButton<int?>(
              value: _accountId,
              isExpanded: true,
              hint: const Text('未分配账户'),
              items: <DropdownMenuItem<int?>>[
                const DropdownMenuItem<int?>(value: null, child: Text('未分配')),
                for (final LedgerAccount item in accounts)
                  DropdownMenuItem<int?>(
                    value: item.id,
                    child: Text(item.name),
                  ),
              ],
              onChanged: (int? value) => setState(() => _accountId = value),
            ),
            TextField(
              controller: _note,
              decoration: const InputDecoration(labelText: '默认备注'),
            ),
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
        FilledButton(onPressed: _submit, child: const Text('保存规则')),
      ],
    );
  }
}
// #endregion
