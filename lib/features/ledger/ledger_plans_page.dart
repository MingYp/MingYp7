// ─────────────────────────────────────────────────────────────
// 文件：lib/features/ledger/ledger_plans_page.dart
// 职责：存钱计划与分期还款管理页：新建、编辑、删除、存入进度与记一期已还。
// 对外入口：LedgerPlansPage。
// 取舍：两套计划独立存表，不写入流水、预算或账户余额；页面所有写操作成功后都重新读取数据库，
//       失败保留输入并提示，不用内存加减冒充保存成功。
// ─────────────────────────────────────────────────────────────

import 'dart:async';

import 'package:flutter/material.dart';

import 'ledger_domain.dart';
import 'ledger_tools_domain.dart';
import 'ledger_tools_repository.dart';

// #region 页面骨架
/// 记账计划页：两个标签页切换存钱计划与分期还款。
class LedgerPlansPage extends StatelessWidget {
  /// 构造：无业务参数，两个标签页各自持有列表状态。
  const LedgerPlansPage({super.key});

  /// 页面布局：顶栏 + 两个标签页。
  @override
  Widget build(BuildContext context) => DefaultTabController(
    length: 2,
    child: Scaffold(
      appBar: AppBar(
        title: const Text('存钱与分期'),
        bottom: const TabBar(
          tabs: <Widget>[
            Tab(text: '存钱计划'),
            Tab(text: '分期还款'),
          ],
        ),
      ),
      body: const TabBarView(
        children: <Widget>[
          _SavingsPlansTab(),
          _InstallmentPlansTab(),
        ],
      ),
    ),
  );
}
// #endregion

// #region 存钱计划标签
/// 存钱计划列表标签页。
class _SavingsPlansTab extends StatefulWidget {
  /// 构造：无业务参数，列表由状态自行读取。
  const _SavingsPlansTab();

  /// 创建存钱计划列表状态。
  @override
  State<_SavingsPlansTab> createState() => _SavingsPlansTabState();
}

/// 存钱计划列表状态：计划列表、加载/错误/保存标记。
class _SavingsPlansTabState extends State<_SavingsPlansTab> {
  List<SavingsPlan> _plans = <SavingsPlan>[];
  bool _loading = true;
  bool _busy = false;
  String? _error;

  /// 页面创建后读取全部存钱计划。
  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  /// 从数据库重读存钱计划；失败保留旧列表并提示。
  Future<void> _load() async {
    try { // 读取失败时结束加载并显示原因
      final List<SavingsPlan> plans = await LedgerToolsRepository.listSavingsPlans();
      // 读取期间页面可能已关闭，此时不再更新 State。
      if (!mounted) return;
      setState(() { // 读取成功后更新计划列表并结束加载
        _plans = plans;
        _loading = false;
        _error = null;
      });
    } catch (error) {
      // 读取失败时结束加载并显示错误，用户可手动刷新。
      if (!mounted) return;
      setState(() { // 读取失败时结束加载并显示错误
        _loading = false;
        _error = '读取存钱计划失败：$error';
      });
    }
  }

  /// 新增或编辑一份存钱计划；弹窗返回结果后才写入数据库。
  Future<void> _edit([SavingsPlan? plan]) async {
    // 保存进行中不叠加弹窗，避免重复创建。
    if (_busy) return;
    final ({String name, int targetCents, int savedCents})? draft =
        await showDialog<({String name, int targetCents, int savedCents})>(
      context: context,
      builder: (_) => _SavingsPlanDialog(plan: plan),
    );
    // 用户取消弹窗时不做修改。
    if (draft == null || !mounted) return;
    setState(() => _busy = true); // 锁定操作按钮，避免重复保存
    try { // 保存失败时提示原因并恢复按钮
      await LedgerToolsRepository.saveSavingsPlan(
        id: plan?.id,
        name: draft.name,
        targetCents: draft.targetCents,
        savedCents: draft.savedCents,
      );
      await _load();
      // 保存期间页面可能已关闭，此时不再使用失效的 context。
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(plan == null ? '已新建存钱计划' : '已保存存钱计划')),
      );
    } catch (error) {
      // 保存失败时恢复按钮并提示具体原因。
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('保存存钱计划失败：$error')),
      );
    } finally {
      // 无论成功失败都恢复操作按钮可用状态。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 给计划存入一笔金额；空金额、非法金额或非正数不提交。
  Future<void> _addMoney(SavingsPlan plan, {required bool deposit}) async {
    final int? id = plan.id;
    // 未落库的计划不能存钱，正在保存时也不叠加操作。
    if (_busy || id == null) return;
    final TextEditingController amount = TextEditingController();
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: Text(deposit ? '存入「${plan.name}」' : '取出「${plan.name}」'),
        content: TextField(
          controller: amount,
          autofocus: true,
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          decoration: InputDecoration(
            labelText: deposit ? '存入金额（元）' : '取出金额（元）',
            prefixText: '¥ ',
            border: const OutlineInputBorder(),
          ),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('确定'),
          ),
        ],
      ),
    );
    final String raw = amount.text;
    amount.dispose();
    // 用户取消时不写库。
    if (confirmed != true || !mounted) return;
    final int? cents = parseAmountToCents(raw);
    // 金额必须为正的有效金额，非法输入不写库。
    if (cents == null || cents <= 0) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('请输入大于 0 的有效金额，最多两位小数')),
      );
      return;
    }
    setState(() => _busy = true); // 锁定操作按钮，避免重复提交存取
    try { // 存取失败时恢复按钮并提示原因
      await LedgerToolsRepository.addToSavingsPlan(id, deposit ? cents : -cents);
      await _load();
      // 保存期间页面可能已关闭，此时不再使用失效的 context。
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(deposit ? '已存入 ¥${centsToDisplay(cents)}' : '已取出 ¥${centsToDisplay(cents)}')),
      );
    } catch (error) {
      // 存入/取出失败时保留原金额并提示。
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('操作失败：$error')),
      );
    } finally {
      // 恢复按钮可用状态。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 删除一份存钱计划；先经确认，避免误删进度。
  Future<void> _delete(SavingsPlan plan) async {
    final int? id = plan.id;
    // 未落库或正在保存时无需也不能删除。
    if (_busy || id == null) return;
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: const Text('删除这份存钱计划？'),
        content: Text('「${plan.name}」的存钱进度会一起删除，不可恢复。'),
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
    setState(() => _busy = true); // 锁定操作按钮，避免重复删除
    try { // 删除失败时恢复按钮并提示原因
      await LedgerToolsRepository.deleteSavingsPlan(id);
      await _load();
      // 删除期间页面可能已关闭，此时不再使用失效的 context。
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('已删除存钱计划')),
      );
    } catch (error) {
      // 删除失败时保留原列表并提示。
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('删除失败：$error')),
      );
    } finally {
      // 恢复按钮可用状态。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 存钱计划标签布局：新增按钮 + 列表 + 口径说明。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return ListView(
      padding: const EdgeInsets.all(16),
      children: <Widget>[
        // 读取中显示细进度条。
        if (_loading) const LinearProgressIndicator(minHeight: 2),
        // 读取失败时显示原因与重试按钮。
        if (_error != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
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
                TextButton(onPressed: _load, child: const Text('重试')),
              ],
            ),
          ),
        FilledButton.icon(
          onPressed: _busy ? null : () => _edit(),
          icon: const Icon(Icons.add),
          label: const Text('新建存钱计划'),
        ),
        const SizedBox(height: 12),
        // 空列表提示，避免空白页像加载失败。
        if (!_loading && _plans.isEmpty)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 24),
            child: Text('还没有存钱计划，设一个目标开始攒钱吧。'),
          ),
        for (final SavingsPlan plan in _plans) // 逐项展示存钱计划卡片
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
                        child: Text(plan.name, style: theme.textTheme.titleMedium),
                      ),
                      PopupMenuButton<String>(
                        tooltip: '计划操作',
                        enabled: !_busy,
                        onSelected: (String action) {
                          // 菜单只分派编辑或删除，删除还要经过确认。
                          if (action == 'edit') {
                            unawaited(_edit(plan));
                          } else if (action == 'delete') { // 选择删除时走确认流程，避免误删
                            unawaited(_delete(plan));
                          }
                        },
                        itemBuilder: (_) => const <PopupMenuEntry<String>>[
                          PopupMenuItem<String>(value: 'edit', child: Text('编辑')),
                          PopupMenuItem<String>(value: 'delete', child: Text('删除')),
                        ],
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(4),
                    child: LinearProgressIndicator(value: plan.progress, minHeight: 8),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    '已存 ¥${centsToDisplay(plan.savedCents)} / 目标 ¥${centsToDisplay(plan.targetCents)}（${(plan.progress * 100).toStringAsFixed(1)}%）',
                  ),
                  Text(
                    plan.isCompleted
                        ? '已达成目标！'
                        : '还差 ¥${centsToDisplay(plan.remainingCents)}',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: plan.isCompleted ? Colors.green.shade700 : theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 8,
                    children: <Widget>[
                      OutlinedButton.icon(
                        onPressed: _busy ? null : () => _addMoney(plan, deposit: true),
                        icon: const Icon(Icons.add, size: 18),
                        label: const Text('存入'),
                      ),
                      TextButton(
                        onPressed: _busy || plan.savedCents <= 0
                            ? null
                            : () => _addMoney(plan, deposit: false),
                        child: const Text('取出'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        const SizedBox(height: 8),
        Text(
          '存钱计划独立保存在本机，不写入流水、预算或账户余额；进度 = 已存 ÷ 目标。',
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
      ],
    );
  }
}
// #endregion

// #region 存钱计划编辑弹窗
/// 存钱计划编辑弹窗：收集名称、目标金额与初始已存金额，校验后返回结果。
class _SavingsPlanDialog extends StatefulWidget {
  /// 构造：传入已存在计划进入编辑，否则为新建。
  const _SavingsPlanDialog({this.plan});

  /// 正在编辑的计划；为空表示新建。
  final SavingsPlan? plan;

  /// 创建弹窗状态。
  @override
  State<_SavingsPlanDialog> createState() => _SavingsPlanDialogState();
}

/// 存钱计划弹窗的状态：三个输入控制器与错误提示。
class _SavingsPlanDialogState extends State<_SavingsPlanDialog> {
  late final TextEditingController _name = TextEditingController(
    text: widget.plan?.name ?? '',
  );
  late final TextEditingController _target = TextEditingController(
    text: widget.plan == null ? '' : centsToDisplay(widget.plan!.targetCents),
  );
  late final TextEditingController _saved = TextEditingController(
    text: centsToDisplay(widget.plan?.savedCents ?? 0),
  );
  String? _error;

  /// 释放三个输入控制器；它们由本 State 创建，关闭弹窗时必须自己释放。
  @override
  void dispose() {
    _name.dispose();
    _target.dispose();
    _saved.dispose();
    super.dispose();
  }

  /// 校验输入并返回结果；不合法时只在弹窗内提示。
  void _submit() {
    final String name = _name.text.trim();
    final int? target = parseAmountToCents(_target.text);
    final String savedText = _saved.text.trim();
    final int? saved = savedText.isEmpty ? 0 : parseAmountToCents(savedText);
    // 名称必填，目标金额必须为正，已存金额可空但填了必须有效。
    if (name.isEmpty || name.length > 50) {
      setState(() => _error = '计划名称需为 1 至 50 个字符'); // 名称不合法时在弹窗内提示
      return;
    }
    if (target == null || target <= 0) { // 目标金额缺失或非正时提示原因
      setState(() => _error = '目标金额需为大于 0 的有效金额（最多两位小数）'); // 校验失败时显示原因并保留输入
      return;
    }
    if (saved == null) { // 已存金额格式非法时提示原因
      setState(() => _error = '已存金额格式无效，请填写有效金额或留空'); // 校验失败时显示原因并保留输入
      return;
    }
    Navigator.of(context).pop((name: name, targetCents: target, savedCents: saved));
  }

  /// 弹窗布局：名称、目标金额与已存金额输入 + 错误提示。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return AlertDialog(
      title: Text(widget.plan == null ? '新建存钱计划' : '编辑存钱计划'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            TextField(
              controller: _name,
              maxLength: 50,
              decoration: const InputDecoration(
                labelText: '计划名称',
                hintText: '例如：旅行基金',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _target,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              decoration: const InputDecoration(
                labelText: '目标金额（元）',
                prefixText: '¥ ',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _saved,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              decoration: const InputDecoration(
                labelText: '已存金额（元，可留空为 0）',
                prefixText: '¥ ',
                border: OutlineInputBorder(),
              ),
            ),
            // 有错误时才显示提示文字。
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

// #region 分期还款标签
/// 分期还款计划列表标签页。
class _InstallmentPlansTab extends StatefulWidget {
  /// 构造：无业务参数，列表由状态自行读取。
  const _InstallmentPlansTab();

  /// 创建分期计划列表状态。
  @override
  State<_InstallmentPlansTab> createState() => _InstallmentPlansTabState();
}

/// 分期计划列表状态：计划列表、加载/错误/保存标记。
class _InstallmentPlansTabState extends State<_InstallmentPlansTab> {
  List<InstallmentPlan> _plans = <InstallmentPlan>[];
  bool _loading = true;
  bool _busy = false;
  String? _error;

  /// 页面创建后读取全部分期计划。
  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  /// 从数据库重读分期计划；失败保留旧列表并提示。
  Future<void> _load() async {
    try { // 读取分期计划失败时结束加载并显示原因
      final List<InstallmentPlan> plans =
          await LedgerToolsRepository.listInstallmentPlans();
      // 读取期间页面可能已关闭，此时不再更新 State。
      if (!mounted) return;
      setState(() { // 读取成功后更新计划列表并结束加载
        _plans = plans;
        _loading = false;
        _error = null;
      });
    } catch (error) {
      // 读取失败时结束加载并显示错误。
      if (!mounted) return;
      setState(() { // 读取失败时结束加载并显示错误
        _loading = false;
        _error = '读取分期计划失败：$error';
      });
    }
  }

  /// 新增或编辑分期计划；弹窗返回结果后才写入数据库。
  Future<void> _edit([InstallmentPlan? plan]) async {
    // 保存进行中不叠加弹窗。
    if (_busy) return;
    final ({String name, int totalCents, int periods, int paidPeriods})? draft =
        await showDialog<({String name, int totalCents, int periods, int paidPeriods})>(
      context: context,
      builder: (_) => _InstallmentDialog(plan: plan),
    );
    // 用户取消弹窗时不做修改。
    if (draft == null || !mounted) return;
    setState(() => _busy = true); // 锁定操作按钮，避免重复保存
    try { // 保存失败时提示原因并恢复按钮
      await LedgerToolsRepository.saveInstallmentPlan(
        id: plan?.id,
        name: draft.name,
        totalCents: draft.totalCents,
        periods: draft.periods,
        paidPeriods: draft.paidPeriods,
      );
      await _load();
      // 保存期间页面可能已关闭，此时不再使用失效的 context。
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(plan == null ? '已新建分期计划' : '已保存分期计划')),
      );
    } catch (error) {
      // 保存失败时恢复按钮并提示具体原因。
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('保存分期计划失败：$error')),
      );
    } finally {
      // 无论成功失败都恢复操作按钮可用状态。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 标记一期已还：已还清或正在保存时不操作。
  Future<void> _payOne(InstallmentPlan plan) async {
    final int? id = plan.id;
    // 未落库、已还清或正在保存时不能记一期。
    if (_busy || id == null || plan.isCompleted) return;
    setState(() => _busy = true); // 锁定操作按钮，避免重复记还款
    try { // 记还款失败时恢复按钮并提示原因
      await LedgerToolsRepository.markInstallmentPaid(id);
      await _load();
      // 保存期间页面可能已关闭，此时不再使用失效的 context。
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已记一期：${plan.name}（${plan.paidPeriods + 1}/${plan.periods}）')),
      );
    } catch (error) {
      // 写入失败时提示并保留原计划。
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('记录还款失败：$error')),
      );
    } finally {
      // 恢复按钮可用状态。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 删除一份分期计划；先经确认。
  Future<void> _delete(InstallmentPlan plan) async {
    final int? id = plan.id;
    // 未落库或正在保存时无需也不能删除。
    if (_busy || id == null) return;
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: const Text('删除这份分期计划？'),
        content: Text('「${plan.name}」的还款进度会一起删除，不可恢复。'),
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
    // 用户取消时不修改任何数据。
    if (confirmed != true || !mounted) return;
    setState(() => _busy = true); // 锁定操作按钮，避免重复删除
    try { // 删除失败时恢复按钮并提示原因
      await LedgerToolsRepository.deleteInstallmentPlan(id);
      await _load();
      // 删除期间页面可能已关闭，此时不再使用失效的 context。
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('已删除分期计划')),
      );
    } catch (error) {
      // 删除失败时保留原列表并提示。
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('删除失败：$error')),
      );
    } finally {
      // 恢复按钮可用状态。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 分期还款标签布局：新增按钮 + 计划列表 + 口径说明。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return ListView(
      padding: const EdgeInsets.all(16),
      children: <Widget>[
        // 读取中显示细进度条。
        if (_loading) const LinearProgressIndicator(minHeight: 2),
        // 读取失败时显示原因与重试按钮。
        if (_error != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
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
                TextButton(onPressed: _load, child: const Text('重试')),
              ],
            ),
          ),
        FilledButton.icon(
          onPressed: _busy ? null : () => _edit(),
          icon: const Icon(Icons.add),
          label: const Text('新建分期计划'),
        ),
        const SizedBox(height: 12),
        // 空列表提示，避免空白页像加载失败。
        if (!_loading && _plans.isEmpty)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 24),
            child: Text('还没有分期还款计划，例如信用卡账单分期或商品分期。'),
          ),
        for (final InstallmentPlan plan in _plans) // 逐项展示分期计划卡片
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
                        child: Text(plan.name, style: theme.textTheme.titleMedium),
                      ),
                      PopupMenuButton<String>(
                        tooltip: '计划操作',
                        enabled: !_busy,
                        onSelected: (String action) {
                          // 菜单只分派编辑或删除，删除需要确认。
                          if (action == 'edit') {
                            unawaited(_edit(plan));
                          } else if (action == 'delete') { // 选择删除时走确认流程，避免误删
                            unawaited(_delete(plan));
                          }
                        },
                        itemBuilder: (_) => const <PopupMenuEntry<String>>[
                          PopupMenuItem<String>(value: 'edit', child: Text('编辑')),
                          PopupMenuItem<String>(value: 'delete', child: Text('删除')),
                        ],
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(4),
                    child: LinearProgressIndicator(
                      value: plan.periods <= 0 ? 0 : plan.paidPeriods / plan.periods,
                      minHeight: 8,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    '总金额 ¥${centsToDisplay(plan.totalCents)} · 每期约 ¥${centsToDisplay(plan.monthlyCents)} × ${plan.periods} 期',
                  ),
                  Text(
                    '已还 ${plan.paidPeriods}/${plan.periods} 期 · 剩余应还 ¥${centsToDisplay(plan.remainingCents)}${plan.isCompleted ? ' · 已还清' : ''}',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: plan.isCompleted ? Colors.green.shade700 : theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: OutlinedButton.icon(
                      onPressed: _busy || plan.isCompleted ? null : () => _payOne(plan),
                      icon: const Icon(Icons.check_circle_outline, size: 18),
                      label: Text(plan.isCompleted ? '已还清' : '记一期已还'),
                    ),
                  ),
                ],
              ),
            ),
          ),
        const SizedBox(height: 8),
        Text(
          '分期计划独立保存，不写入流水或账户余额；每期金额按总金额 ÷ 期数向上取整到分，最后一期可能少几分；实际以银行或商家账单为准。',
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
      ],
    );
  }
}
// #endregion

// #region 分期计划编辑弹窗
/// 分期计划编辑弹窗：收集名称、总金额、期数与已还期数。
class _InstallmentDialog extends StatefulWidget {
  /// 构造：传入已存在计划进入编辑，否则为新建。
  const _InstallmentDialog({this.plan});

  /// 正在编辑的计划；为空表示新建。
  final InstallmentPlan? plan;

  /// 创建弹窗状态。
  @override
  State<_InstallmentDialog> createState() => _InstallmentDialogState();
}

/// 分期弹窗的状态：四个输入控制器与错误提示。
class _InstallmentDialogState extends State<_InstallmentDialog> {
  late final TextEditingController _name = TextEditingController(
    text: widget.plan?.name ?? '',
  );
  late final TextEditingController _total = TextEditingController(
    text: widget.plan == null ? '' : centsToDisplay(widget.plan!.totalCents),
  );
  late final TextEditingController _periods = TextEditingController(
    text: widget.plan == null ? '12' : '${widget.plan!.periods}',
  );
  late final TextEditingController _paid = TextEditingController(
    text: '${widget.plan?.paidPeriods ?? 0}',
  );
  String? _error;

  /// 释放四个输入控制器；它们由本 State 创建，关闭弹窗时必须自己释放。
  @override
  void dispose() {
    _name.dispose();
    _total.dispose();
    _periods.dispose();
    _paid.dispose();
    super.dispose();
  }

  /// 校验输入并返回结果；不合法时只在弹窗内提示。
  void _submit() {
    final String name = _name.text.trim();
    final int? total = parseAmountToCents(_total.text);
    final int? periods = int.tryParse(_periods.text.trim());
    final int? paid = int.tryParse(_paid.text.trim());
    // 逐项校验：名称、总金额、期数与已还期数。
    if (name.isEmpty || name.length > 50) {
      setState(() => _error = '分期名称需为 1 至 50 个字符'); // 分期名称不合法时在弹窗内提示
      return;
    }
    if (total == null || total <= 0) { // 总金额缺失或非正时提示原因
      setState(() => _error = '总金额需为大于 0 的有效金额（最多两位小数）'); // 校验失败时显示原因并保留输入
      return;
    }
    if (periods == null || periods <= 0 || periods > 360) { // 期数越界时提示有效范围
      setState(() => _error = '期数需为 1 至 360 的整数'); // 校验失败时显示原因并保留输入
      return;
    }
    if (paid == null || paid < 0 || paid > periods) { // 已还期数不在允许范围内时提示
      setState(() => _error = '已还期数需在 0 至 $periods 之间'); // 校验失败时显示原因并保留输入
      return;
    }
    Navigator.of(context).pop((
      name: name,
      totalCents: total,
      periods: periods,
      paidPeriods: paid,
    ));
  }

  /// 弹窗布局：名称、总金额、期数、已还期数输入 + 错误提示。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return AlertDialog(
      title: Text(widget.plan == null ? '新建分期计划' : '编辑分期计划'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            TextField(
              controller: _name,
              maxLength: 50,
              decoration: const InputDecoration(
                labelText: '分期名称',
                hintText: '例如：手机分期 / 信用卡账单分期',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _total,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              decoration: const InputDecoration(
                labelText: '总金额（元）',
                prefixText: '¥ ',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 8),
            Row(
              children: <Widget>[
                Expanded(
                  child: TextField(
                    controller: _periods,
                    keyboardType: TextInputType.number,
                    decoration: const InputDecoration(
                      labelText: '总期数',
                      border: OutlineInputBorder(),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: TextField(
                    controller: _paid,
                    keyboardType: TextInputType.number,
                    decoration: const InputDecoration(
                      labelText: '已还期数',
                      border: OutlineInputBorder(),
                    ),
                  ),
                ),
              ],
            ),
            // 有错误时才显示提示文字。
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
