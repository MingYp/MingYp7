// ─────────────────────────────────────────────────────────────
// 文件：lib/features/ledger/ledger_debts_page.dart
// 职责：借入借出/报销登记页：新增、编辑、删除、标记结清/恢复，以及应收/应付/待报销合计。
// 对外入口：LedgerDebtsPage。
// 取舍：只登记借出/借入/报销，不写流水、账户或预算；未结清借出与报销计入应收，未结清借入计入应付；
//       结清只改状态不删记录；所有写操作成功后重读数据库，失败保留原列表并提示。
// ─────────────────────────────────────────────────────────────

import 'dart:async';

import 'package:flutter/material.dart';

import 'ledger_debt_domain.dart';
import 'ledger_debt_repository.dart';
import 'ledger_domain.dart';

// #region 页面
/// 借入借出/报销登记页。
class LedgerDebtsPage extends StatefulWidget {
  /// 构造：无业务参数，状态由页面自行读取。
  const LedgerDebtsPage({super.key});

  /// 创建登记页状态。
  @override
  State<LedgerDebtsPage> createState() => _LedgerDebtsPageState();
}

/// 借入借出/报销页的状态：列表、加载/忙碌标记与错误。
class _LedgerDebtsPageState extends State<LedgerDebtsPage> {
  List<DebtRecord> _records = <DebtRecord>[];
  bool _loading = true;
  bool _busy = false;
  String? _error;

  /// 页面创建后读取全部登记。
  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  /// 重读登记列表；失败保留旧列表并显示原因。
  Future<void> _load() async {
    try { // 读取失败时结束加载并显示错误
      final List<DebtRecord> records = await LedgerDebtRepository.listDebts();
      // 读取期间页面可能已关闭，此时不再更新 State。
      if (!mounted) return;
      setState(() { // 读取成功时发布登记列表并结束加载
        _records = records;
        _loading = false;
        _error = null;
      });
    } catch (error) {
      // 读取失败时结束加载并显示可重试错误。
      if (!mounted) return;
      setState(() { // 读取失败时保留旧列表并显示错误原因
        _loading = false;
        _error = '读取借入借出登记失败：$error';
      });
    }
  }

  /// 轻提示；页面已销毁时不再使用失效的 context。
  void _message(String text) {
    // 页面未挂载时直接返回。
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  /// 新增或编辑登记：弹窗返回方向/名称/金额/日期/备注/状态后写库。
  Future<void> _edit([DebtRecord? record]) async {
    // 保存/加载中不叠加弹窗。
    if (_busy || _loading) return;
    final ({DebtDirection direction, String counterparty, int amountCents, String date, bool done, String note})? draft =
        await showDialog<({DebtDirection direction, String counterparty, int amountCents, String date, bool done, String note})>(
      context: context,
      builder: (_) => _DebtDialog(record: record),
    );
    // 用户取消时不做修改。
    if (draft == null || !mounted) return;
    setState(() => _busy = true); // 锁定保存按钮，避免重复提交登记
    try { // 保存失败时提示原因并恢复按钮
      await LedgerDebtRepository.saveDebt(
        id: record?.id,
        direction: draft.direction,
        counterparty: draft.counterparty,
        amountCents: draft.amountCents,
        date: draft.date,
        done: draft.done,
        note: draft.note,
      );
      await _load();
      _message(record == null ? '已新增登记' : '已保存登记');
    } catch (error) {
      // 保存失败时提示原因，保留原列表。
      _message('保存登记失败：$error');
    } finally {
      // 恢复按钮可用状态。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 切换结清/未结清状态；报销即标记已到账/待报销。
  Future<void> _toggleDone(DebtRecord record) async {
    final int? id = record.id;
    // 未落库或忙碌中不操作。
    if (_busy || id == null) return;
    setState(() => _busy = true); // 锁定操作按钮，避免重复切换状态
    try { // 更新失败时提示原因并保持原状态
      await LedgerDebtRepository.setDone(id, !record.done);
      await _load();
      _message(record.done ? '已恢复为未结清' : '已标记结清/到账');
    } catch (error) {
      // 写入失败时提示原因并保持原状态。
      _message('更新结清状态失败：$error');
    } finally {
      // 恢复按钮可用状态。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 删除一条登记（先确认）。
  Future<void> _delete(DebtRecord record) async {
    final int? id = record.id;
    // 未落库或忙碌中不删除。
    if (_busy || id == null) return;
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: const Text('删除这条登记？'),
        content: Text('「${record.direction.shortLabel} · ${record.counterparty}」的登记会被删除，不可恢复；不影响流水与账户。'),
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
    setState(() => _busy = true); // 锁定操作按钮，避免重复删除
    try { // 删除失败时提示原因并保留记录
      await LedgerDebtRepository.deleteDebt(id);
      await _load();
      _message('已删除登记');
    } catch (error) {
      // 删除失败时提示原因。
      _message('删除登记失败：$error');
    } finally {
      // 恢复按钮可用状态。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 页面布局：汇总卡 + 新增按钮 + 登记列表 + 口径说明。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final DebtSummary summary = summarizeDebts(_records);
    return Scaffold(
      appBar: AppBar(title: const Text('借入借出 / 报销')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: <Widget>[
          // 读取中显示细进度条。
          if (_loading) const LinearProgressIndicator(minHeight: 2),
          // 读取失败时显示原因与重试入口。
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
                  Text('未结清汇总', style: theme.textTheme.titleMedium),
                  const SizedBox(height: 8),
                  Row(
                    children: <Widget>[
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Text('别人欠我 / 待报销', style: theme.textTheme.bodySmall),
                            FittedBox(
                              fit: BoxFit.scaleDown,
                              alignment: Alignment.centerLeft,
                              child: Text(
                                '¥${centsToDisplay(summary.receivableCents)}',
                                style: theme.textTheme.headlineSmall?.copyWith(
                                  color: Colors.green.shade700,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Text('我欠别人', style: theme.textTheme.bodySmall),
                            FittedBox(
                              fit: BoxFit.scaleDown,
                              alignment: Alignment.centerLeft,
                              child: Text(
                                '¥${centsToDisplay(summary.payableCents)}',
                                style: theme.textTheme.headlineSmall?.copyWith(
                                  color: Colors.red.shade700,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Text(
                    '未结清 ${summary.openCount} 条 · 已结清 ${summary.doneCount} 条',
                    style: theme.textTheme.bodySmall,
                  ),
                ],
              ),
            ),
          ),
          FilledButton.icon(
            onPressed: _busy || _loading ? null : () => _edit(),
            icon: const Icon(Icons.add),
            label: const Text('新增借入/借出/报销'),
          ),
          const SizedBox(height: 12),
          // 空列表时给出引导，不显示空白区域。
          if (!_loading && _records.isEmpty)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 24),
              child: Text('还没有登记。借给朋友的钱、向别人借的钱、垫付待报销都可以单独记在这里。'),
            ),
          // 每条登记一张卡片：方向、对方/事项、金额、日期、备注与结清状态。
          for (final DebtRecord record in _records)
            Card(
              margin: const EdgeInsets.only(bottom: 8),
              child: ListTile(
                leading: Icon(
                  record.direction == DebtDirection.borrow
                      ? Icons.south_west
                      : record.direction == DebtDirection.reimburse
                          ? Icons.receipt_long_outlined
                          : Icons.north_east,
                  color: record.done ? theme.colorScheme.outline : theme.colorScheme.primary,
                ),
                title: Text(
                  '${record.direction.shortLabel} · ${record.counterparty}'
                  '${record.done ? '（已结清）' : ''}',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                subtitle: Text(
                  '¥${centsToDisplay(record.amountCents)} · ${record.date}'
                  '${record.note.isEmpty ? '' : '\n${record.note}'}',
                ),
                isThreeLine: record.note.isNotEmpty,
                trailing: PopupMenuButton<String>(
                  tooltip: '登记操作',
                  enabled: !_busy,
                  onSelected: (String action) {
                    // 菜单只分派结清切换、编辑与删除；删除仍需确认。
                    if (action == 'done') {
                      unawaited(_toggleDone(record));
                    } else if (action == 'edit') { // 选择编辑时打开登记弹窗
                      unawaited(_edit(record));
                    } else if (action == 'delete') { // 选择删除时走确认流程，避免误删
                      unawaited(_delete(record));
                    }
                  },
                  itemBuilder: (_) => <PopupMenuEntry<String>>[
                    PopupMenuItem<String>(
                      value: 'done',
                      child: Text(record.done ? '恢复未结清' : '标记已结清/到账'),
                    ),
                    const PopupMenuItem<String>(value: 'edit', child: Text('编辑')),
                    const PopupMenuItem<String>(value: 'delete', child: Text('删除')),
                  ],
                ),
              ),
            ),
          const SizedBox(height: 8),
          Text(
            '口径：借出与未到账报销计入「别人欠我 / 待报销」，借入计入「我欠别人」；结清/到账后从合计中移除但保留记录。'
            '本页只做登记，不写入流水、账户余额、预算或报表，也不自动计息；需要把垫付/借出的实际资金流动记账时，请另在记账页记录（可把该笔设为「不计入收支和预算统计」）。',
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

// #region 登记编辑弹窗
/// 借入借出/报销登记弹窗：方向、对方/事项、金额、日期、备注与结清状态。
class _DebtDialog extends StatefulWidget {
  /// 构造：record 为空表示新增，否则为编辑。
  const _DebtDialog({this.record});

  /// 正在编辑的登记；为空表示新增。
  final DebtRecord? record;

  /// 创建弹窗状态。
  @override
  State<_DebtDialog> createState() => _DebtDialogState();
}

/// 弹窗状态：方向/名称/金额/日期/备注输入、结清开关与错误提示。
class _DebtDialogState extends State<_DebtDialog> {
  late DebtDirection _direction = widget.record?.direction ?? DebtDirection.lend;
  late final TextEditingController _name = TextEditingController(
    text: widget.record?.counterparty ?? '',
  );
  late final TextEditingController _amount = TextEditingController(
    text: widget.record == null ? '' : centsToDisplay(widget.record!.amountCents),
  );
  late DateTime _date = DateTime.tryParse(widget.record?.date ?? '') ??
      DateTime.now();
  late final TextEditingController _note = TextEditingController(
    text: widget.record?.note ?? '',
  );
  bool _done = false;
  String? _error;

  /// 首帧前按记录初始化结清状态。
  @override
  void initState() {
    super.initState();
    _done = widget.record?.done ?? false;
  }

  /// 释放三个输入控制器；它们由本 State 创建，关闭弹窗时必须释放。
  @override
  void dispose() {
    _name.dispose();
    _amount.dispose();
    _note.dispose();
    super.dispose();
  }

  /// 校验输入并返回结果；不合法时只在弹窗内提示。
  void _submit() {
    final String name = _name.text.trim();
    final int? cents = parseAmountToCents(_amount.text);
    final String note = _note.text.trim();
    // 名称、金额与备注逐项校验，非法输入不返回。
    if (name.isEmpty || name.length > 50) {
      setState(() => _error = '对方或事项名称需为 1 至 50 个字符'); // 名称不合法时提示原因并保留输入
      return;
    }
    if (cents == null || cents <= 0) { // 金额缺失或非正时提示原因
      setState(() => _error = '金额需为大于 0 的有效金额（最多两位小数）'); // 金额校验失败时显示原因并保留输入
      return;
    }
    if (note.length > 200) { // 备注超长时提示原因
      setState(() => _error = '备注不能超过 200 个字符'); // 备注校验失败时显示原因并保留输入
      return;
    }
    Navigator.of(context).pop((
      direction: _direction,
      counterparty: name,
      amountCents: cents,
      date: ledgerDateKey(_date),
      done: _done,
      note: note,
    ));
  }

  /// 弹窗布局：方向、名称、金额、日期、备注与结清开关。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return AlertDialog(
      title: Text(widget.record == null ? '新增登记' : '编辑登记'),
      content: SizedBox(
        width: 400,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              DropdownButtonFormField<DebtDirection>(
                initialValue: _direction,
                isExpanded: true,
                decoration: const InputDecoration(labelText: '方向', border: OutlineInputBorder()),
                items: <DropdownMenuItem<DebtDirection>>[
                  // 三种方向各一个选项，显示完整中文说明。
                  for (final DebtDirection item in DebtDirection.values)
                    DropdownMenuItem<DebtDirection>(
                      value: item,
                      child: Text(item.label, overflow: TextOverflow.ellipsis),
                    ),
                ],
                onChanged: (DebtDirection? value) {
                  // 下拉清空回调传入 null 时保持原方向。
                  if (value != null) setState(() => _direction = value);
                },
              ),
              const SizedBox(height: 10),
              TextField(
                controller: _name,
                maxLength: 50,
                decoration: InputDecoration(
                  labelText: _direction == DebtDirection.reimburse ? '报销事项' : '对方名称',
                  hintText: _direction == DebtDirection.reimburse ? '例如：差旅报销' : '例如：张三',
                  border: const OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: _amount,
                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                decoration: const InputDecoration(
                  labelText: '金额（元）',
                  prefixText: '¥ ',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 10),
              // 日期按钮：点开系统日期选择器，范围覆盖较宽历史与未来。
              OutlinedButton.icon(
                onPressed: () async {
                  final DateTime? picked = await showDatePicker(
                    context: context,
                    initialDate: _date,
                    firstDate: DateTime(2000),
                    lastDate: DateTime(2100),
                  );
                  // 取消日期选择时保持原日期。
                  if (picked != null && mounted) {
                    setState(() => _date = DateTime(picked.year, picked.month, picked.day)); // 选中日期后刷新显示日期
                  }
                },
                icon: const Icon(Icons.date_range),
                label: Text('日期：${ledgerDateKey(_date)}'),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: _note,
                maxLength: 200,
                maxLines: 2,
                decoration: const InputDecoration(labelText: '备注（可选）', border: OutlineInputBorder()),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(_direction == DebtDirection.reimburse ? '已报销到账' : '已结清'),
                value: _done,
                onChanged: (bool value) => setState(() => _done = value), // 切换结清开关只改本次草稿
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
