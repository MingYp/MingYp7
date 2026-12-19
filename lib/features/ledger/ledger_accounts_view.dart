// ─────────────────────────────────────────────────────────────
// 文件职责：展示账户账面余额及组成，提供手动建账、编辑期初余额、停用与恢复。
// 对外入口：LedgerAccountsView(snapshot, onChanged, onTransfer, enabled = true)。
// 意图与取舍：所有金额仍用整数分；余额含历史与停用账户，不把未分配流水
// 偷算入资产。转账编辑由主页面负责，本页只在启用账户足够时调用入口。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import 'ledger_domain.dart';
import 'ledger_repository.dart';
import 'ledger_reconciliation_dialog.dart';

// #region 账户视图与写入协调
/// 账户管理页签；父页面统一提供快照和刷新入口，避免局部列表与流水不同步。
class LedgerAccountsView extends StatefulWidget {
  /// 使用约定入口与可选写权限，不在视图内擅自创建默认账户。
  const LedgerAccountsView({
    super.key,
    required this.snapshot,
    required this.onChanged,
    required this.onTransfer,
    this.enabled = true,
  });

  /// 全量不可变快照，余额不能受流水页的筛选条件影响。
  final LedgerSnapshot snapshot;

  /// 每次成功写入后等待父页面重新读取，失败时明确标记当前数据仍为旧快照。
  final Future<void> Function() onChanged;

  /// 把转账交回主页面的统一编辑器，不在本文件复制转账表单。
  final VoidCallback onTransfer;

  /// 父页面加载或读取失败时禁止写入旧快照，但保留明细浏览。
  final bool enabled;

  /// 独立保存操作锁，让弹窗、停用和刷新不能重复提交。
  @override
  State<LedgerAccountsView> createState() => _LedgerAccountsViewState();
}

/// 账户页的状态：列出账户与余额，并支持新建、编辑、停用与转账入口。
///
/// 「写入 + 随后刷新」算作一次操作：整个过程中锁住入口，
/// 避免用户在还没更新的旧快照上连续改第二笔。
class _LedgerAccountsViewState extends State<LedgerAccountsView> {
  // 写入与随后刷新视作一次操作，避免用户在旧快照上继续重复修改。
  bool _busy = false;
  String? _refreshError;

  /// 外部成功刷新也能解除旧快照提示，切换页签后不残留过期错误。
  @override
  void didUpdateWidget(covariant LedgerAccountsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.snapshot, widget.snapshot)) {
      _refreshError = null;
    }
  }

  // 保存前同时检查父权限与本地旧快照状态，弹窗也复用这一实时条件。
  bool get _canWrite => mounted && widget.enabled && _refreshError == null;

  // 读取失败时先恢复快照再开放写入；失败不是账户保存失败，不应再次建账。
  Future<void> _refresh() async {
    if (_busy) return;
    final Future<void> Function() refresh = widget.onChanged;
    setState(() => _busy = true);
    try {
      await refresh();
      if (!mounted) return;
      setState(() => _refreshError = null);
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _refreshError = '读取账户失败，仍显示上次快照：${_accountError(error)}';
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  // 区分写入失败与写入后的刷新失败，防止刷新异常引导用户重复保存。
  Future<void> _change(
    Future<bool> Function() action, {
    required String successText,
  }) async {
    if (_busy || !_canWrite) return;
    final Future<void> Function() refresh = widget.onChanged;
    bool committed = false;
    setState(() => _busy = true);
    try {
      committed = await action();
      if (!committed) return;
      await refresh();
      if (!mounted) return;
      setState(() => _refreshError = null);
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(successText)));
    } catch (error) {
      if (!mounted) return;
      if (committed) {
        setState(() {
          _refreshError =
              '账户修改已保存，但刷新失败，请重新加载：'
              '${_accountError(error)}';
        });
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('账户修改失败：${_accountError(error)}')),
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  // 表单自己持有控制器并在提交失败时保留输入；仅写入成功才返回 true。
  Future<void> _editAccount([LedgerAccount? account]) => _change(() async {
    final bool? saved = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (BuildContext context) =>
          _LedgerAccountEditor(account: account, canWrite: () => _canWrite),
    );
    return saved == true;
  }, successText: account == null ? '账户已建立' : '账户已保存');

  // 停用不删除历史也不扣除余额；确认文案说明这是新录入资格而非清账。
  Future<void> _setArchived(LedgerAccount account) => _change(() async {
    final bool archived = !account.isArchived;
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: Text('${archived ? '停用' : '恢复'}账户“${account.name}”？'),
        content: Text(
          archived
              ? '停用后不能用于新的流水或转账。历史流水与余额保持不变，'
                    '编辑历史时可保留原账户，之后可随时恢复。'
              : '恢复后可重新用于新的流水与转账，历史金额不会改变。',
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(archived ? '停用' : '恢复'),
          ),
        ],
      ),
    );
    if (confirmed != true || !_canWrite) return false;
    await LedgerRepository.setAccountArchived(account.id, archived);
    return true;
  }, successText: account.isArchived ? '账户已恢复' : '账户已停用，历史保留');
  // #endregion

  // #region 余额明细与页面布局
  /// 在完整快照上计算余额；展示所有组成项，负余额也是合法账面结果。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final List<AccountBalance> balances =
        accountBalances(widget.snapshot).toList()
          ..sort((AccountBalance a, AccountBalance b) {
            // 启用账户排在前面，停用账户保留历史对账入口。
            if (a.account.isArchived != b.account.isArchived) {
              return a.account.isArchived ? 1 : -1;
            }
            return a.account.id.compareTo(b.account.id);
          });
    final int enabledCount = widget.snapshot.accounts
        .where((LedgerAccount account) => !account.isArchived)
        .length;
    // 聚合复用 domain 的精确求和边界，避免极大总额在原生 int 上回绕。
    final int totalBalance = sumLedgerCents(
      balances.map((AccountBalance balance) => balance.balanceCents),
      label: '账户总账面余额',
    );
    final int totalOpening = sumLedgerCents(
      balances.map(
        (AccountBalance balance) => balance.account.openingBalanceCents,
      ),
      label: '期初余额合计',
    );
    final int income = sumLedgerCents(
      balances.map((AccountBalance balance) => balance.incomeCents),
      label: '账户收入合计',
    );
    final int expense = sumLedgerCents(
      balances.map((AccountBalance balance) => balance.expenseCents),
      label: '账户支出合计',
    );
    final int transferredIn = sumLedgerCents(
      balances.map((AccountBalance balance) => balance.transferredInCents),
      label: '账户转入合计',
    );
    final int transferredOut = sumLedgerCents(
      balances.map((AccountBalance balance) => balance.transferredOutCents),
      label: '账户转出合计',
    );
    final LedgerSummary unassigned = summarizeEntries(
      widget.snapshot.reportEntries.where(
        (EntryRecord entry) => entry.accountId == null,
      ),
    );
    final bool editable = !_busy && _canWrite;

    // 下拉刷新列表；写入期间 editable 为假，各操作入口都会禁用。
    return RefreshIndicator(
      onRefresh: _refresh,
      child: ListView(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 28),
        physics: const AlwaysScrollableScrollPhysics(),
        children: <Widget>[
          // 忙碌时顶部细进度条。
          if (_busy) const LinearProgressIndicator(),
          // 操作进度与正文留开间距，避免按钮锁定时误认为没有响应。
          if (_busy) const SizedBox(height: 12),
          // 刷新失败横幅：保留旧数据，明确提示并可重试。
          if (_refreshError != null)
            Card(
              color: theme.colorScheme.errorContainer,
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(_refreshError!),
                    TextButton.icon(
                      onPressed: _busy ? null : _refresh,
                      icon: const Icon(Icons.refresh),
                      label: const Text('重新加载'),
                    ),
                  ],
                ),
              ),
            ),
          Card(
            // 不带外边距：与页面标题、说明文字的左缘对齐。
            margin: EdgeInsets.zero,
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  // 总账面余额：所有账户余额之和（含已停用）。
                  Text('账户总账面余额', style: theme.textTheme.titleMedium),
                  const SizedBox(height: 8),
                  Text(
                    '¥${centsToDisplay(totalBalance)}',
                    style: theme.textTheme.headlineMedium,
                  ),
                  const SizedBox(height: 8),
                  const Text('期初余额 + 收入 − 支出 + 转入 − 转出'),
                  const SizedBox(height: 12),
                  // 五项构成：期初、收入、支出、转入、转出，展开后能对上上面那个总数。
                  Wrap(
                    spacing: 20,
                    runSpacing: 12,
                    children: <Widget>[
                      _moneyMetric(context, '期初余额合计', totalOpening),
                      _moneyMetric(context, '账户收入', income),
                      _moneyMetric(context, '账户支出', expense),
                      _moneyMetric(context, '转入', transferredIn),
                      _moneyMetric(context, '转出', transferredOut),
                    ],
                  ),
                  const SizedBox(height: 12),
                  // 口径说明：含停用账户、转账互相抵消、余额可以为负。
                  Text(
                    '包含停用账户；所有账户之间的转账互相抵消。'
                    '余额允许为负，不代表保存失败。',
                    style: theme.textTheme.bodySmall,
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
          // 未分配流水单独列出：它们不进任何账户余额，但会影响收支统计。
          Text(
            '未分配账户流水 ${unassigned.count} 笔：收入 '
            '¥${centsToDisplay(unassigned.incomeCents)}，支出 '
            '¥${centsToDisplay(unassigned.expenseCents)}。'
            '这些流水不进入账户余额，以后分配账户才计入。',
          ),
          const SizedBox(height: 8),
          // 转账不计入收支或预算；手续费要另记一笔。
          const Text('转账不计收支或预算，手续费请另记一笔支出。'),
          const SizedBox(height: 16),
          Wrap(
            spacing: 12,
            runSpacing: 8,
            children: <Widget>[
              // 手动建账户：应用不会自动建，由用户按自己的期初余额决定。
              FilledButton.icon(
                onPressed: editable ? () => _editAccount() : null,
                icon: const Icon(Icons.add),
                label: const Text('手动建立账户'),
              ),
              // 转账需要至少两个启用账户，不足时禁用并在下面说明原因。
              FilledButton.tonalIcon(
                onPressed: editable && enabledCount >= 2
                    ? widget.onTransfer
                    : null,
                icon: const Icon(Icons.swap_horiz),
                label: const Text('账户转账'),
              ),
            ],
          ),
          // 不足两个账户时说明转账条件，不自动建立占位账户。
          if (enabledCount < 2) ...<Widget>[
            const SizedBox(height: 8),
            const Text('转账需要至少两个启用账户，请手动新建或恢复账户。'),
          ],
          const SizedBox(height: 16),
          // 空态说明：告诉用户可以直接记未分配流水，之后再来分配。
          if (balances.isEmpty)
            const Card(
              // 不带外边距：与页面标题、说明文字的左缘对齐。
              margin: EdgeInsets.zero,
              child: Padding(
                padding: EdgeInsets.all(20),
                child: Text(
                  '尚未建立账户。不会自动创建账户；'
                  '可以先记未分配流水，再按自己的期初余额手动建账。',
                ),
              ),
            ),
          // 按同一余额快照生成账户卡片，避免每张卡重复读取账本。
          for (final AccountBalance balance in balances)
            // 每个账户一张卡片：余额 + 五项明细 + 编辑/停用/删除入口。
            _accountCard(context, balance, editable: editable),
        ],
      ),
    );
  }

  // 明细逐项列出，用户可分辨修改期初余额与历史收支分别怎样影响当前余额。
  Widget _accountCard(
    BuildContext context,
    AccountBalance balance, {
    required bool editable,
  }) {
    final LedgerAccount account = balance.account;
    final ThemeData theme = Theme.of(context);
    return Card(
      // 不带外边距：与页面标题、说明文字的左缘对齐。
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            // 第一行：图标 + 账户名；停用账户追加一个标记，便于区分。
            Row(
              children: <Widget>[
                const Icon(Icons.account_balance_wallet_outlined),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(account.name, style: theme.textTheme.titleMedium),
                ),
                // 停用状态明确可见，历史余额仍可核对。
                if (account.isArchived) const Chip(label: Text('已停用')),
              ],
            ),
            const SizedBox(height: 10),
            // 当前余额：最大的数字，用户第一眼要看的就是它。
            Text(
              '余额 ¥${centsToDisplay(balance.balanceCents)}',
              style: theme.textTheme.titleLarge,
            ),
            const SizedBox(height: 12),
            // 五项明细：把余额的来源拆开，用户能对上「为什么是这个数」。
            Wrap(
              spacing: 20,
              runSpacing: 10,
              children: <Widget>[
                _moneyMetric(context, '期初余额', account.openingBalanceCents),
                _moneyMetric(context, '收入', balance.incomeCents),
                _moneyMetric(context, '支出', balance.expenseCents),
                _moneyMetric(context, '转入', balance.transferredInCents),
                _moneyMetric(context, '转出', balance.transferredOutCents),
              ],
            ),
            const SizedBox(height: 12),
            // 编辑入口：名称与期初余额一起改；停用后仍可在此恢复。
            Wrap(
              spacing: 8,
              children: <Widget>[
                // 对账只看完整快照下的差额，读失败或正在写入时禁用旧基准。
                TextButton.icon(
                  onPressed: editable
                      ? () => showLedgerReconciliation(context, balance)
                      : null,
                  icon: const Icon(Icons.fact_check_outlined),
                  label: const Text('核对实际余额'),
                ),
                // 编辑账户名或期初余额（已有流水时改期初会改变当前余额）。
                TextButton.icon(
                  onPressed: editable ? () => _editAccount(account) : null,
                  icon: const Icon(Icons.edit_outlined),
                  label: const Text('编辑账户 / 期初余额'),
                ),
                // 停用 / 恢复：停用后不再出现在新记账的账户选择里。
                TextButton.icon(
                  onPressed: editable ? () => _setArchived(account) : null,
                  icon: Icon(
                    account.isArchived
                        ? Icons.restore
                        : Icons.pause_circle_outline,
                  ),
                  label: Text(account.isArchived ? '恢复' : '停用'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  // 用可换行的金额块替代固定表格，小屏与长金额不会挤占账户名称。
  Widget _moneyMetric(BuildContext context, String label, int cents) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.start,
    children: <Widget>[
      Text(label, style: Theme.of(context).textTheme.bodySmall),
      Text('¥${centsToDisplay(cents)}'),
    ],
  );
  // #endregion
}

// #region 账户表单：负期初余额、错误保留与生命周期
// 独立 StatefulWidget 管理弹窗生命周期，避免外部提前释放控制器或关闭失败表单。
class _LedgerAccountEditor extends StatefulWidget {
  const _LedgerAccountEditor({required this.canWrite, this.account});

  // 有账户时只编辑名称与期初余额，不改变 ID 或停用状态。
  final LedgerAccount? account;

  // 弹窗打开后父页面也可能开始刷新，提交时必须复核最新写权限。
  final bool Function() canWrite;

  /// 创建账户编辑弹窗状态；名称、初始余额与错误提示都活在下面那个 State 里。
  @override
  State<_LedgerAccountEditor> createState() => _LedgerAccountEditorState();
}

/// 账户编辑表单的状态：名称、期初余额与保存状态。
///
/// 期初余额只在新建时可填：账户一旦有了流水，改期初会让历史对账全部错位，
/// 所以编辑已有账户时这个字段是只读展示。
class _LedgerAccountEditorState extends State<_LedgerAccountEditor> {
  final GlobalKey<FormState> _formKey = GlobalKey<FormState>();
  late final TextEditingController _nameController;
  late final TextEditingController _openingController;
  bool _saving = false;
  String? _error;

  // 默认零余额只是表单初值，不创建任何账户；用户可明确输入负值。
  @override
  void initState() {
    super.initState();
    _nameController = TextEditingController(text: widget.account?.name ?? '');
    _openingController = TextEditingController(
      text: centsToDisplay(widget.account?.openingBalanceCents ?? 0),
    );
  }

  // 控制器与弹窗同生共死，取消和成功保存两条路径都释放资源。
  @override
  void dispose() {
    _nameController.dispose();
    _openingController.dispose();
    super.dispose();
  }

  // 校验和写入均在弹窗内部完成；异步期间锁住返回与提交，失败不丢输入。
  Future<void> _save() async {
    if (_saving) return;
    if (!widget.canWrite()) {
      setState(() => _error = '当前快照不可写，请等待重新加载后再保存。');
      return;
    }
    if (!(_formKey.currentState?.validate() ?? false)) return;
    final int cents = _parseOpeningBalance(_openingController.text)!;
    // 表单校验通过后锁住保存并清掉旧错误，避免连点重复写入。
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await LedgerRepository.saveAccount(
        id: widget.account?.id,
        name: _nameController.text.trim(),
        openingBalanceCents: cents,
      );
    } catch (error) {
      if (!mounted) return;
      // 保存失败：解锁并回显可读原因，弹窗留开让用户改或取消。
      setState(() {
        _saving = false;
        _error = '保存失败：${_accountError(error)}';
      });
      return;
    }
    if (!mounted) return;
    // 写入成功后先解除返回锁，再关闭弹窗；失败路径仍保留原输入。
    setState(() => _saving = false);
    Navigator.of(context).pop(true);
  }

  // 不过滤掉错误字符，让错误说明与原始输入一起保留，用户可以就地修正。
  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_saving,
    child: AlertDialog(
      title: Text(widget.account == null ? '手动建立账户' : '编辑账户'),
      content: SingleChildScrollView(
        child: Form(
          key: _formKey,
          autovalidateMode: AutovalidateMode.onUserInteraction,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              // 账户名称：必填，去空白后不能为空。
              TextFormField(
                controller: _nameController,
                enabled: !_saving && widget.canWrite(),
                autofocus: true,
                textInputAction: TextInputAction.next,
                decoration: const InputDecoration(labelText: '账户名称'),
                validator: (String? value) =>
                    value == null || value.trim().isEmpty ? '请输入账户名称' : null,
              ),
              const SizedBox(height: 12),
              // 期初余额：允许负数（信用卡之类可以是欠款），最多两位小数。
              TextFormField(
                controller: _openingController,
                enabled: !_saving && widget.canWrite(),
                keyboardType: const TextInputType.numberWithOptions(
                  decimal: true,
                  signed: true,
                ),
                textInputAction: TextInputAction.done,
                onFieldSubmitted: (_) => _save(),
                decoration: const InputDecoration(
                  labelText: '期初余额（元）',
                  hintText: '例如 100.00 或 -50.00',
                  prefixText: '¥ ',
                ),
                validator: (String? value) =>
                    _parseOpeningBalance(value ?? '') == null
                    ? '请输入有效金额，允许负数，最多两位小数'
                    : null,
              ),
              const SizedBox(height: 12),
              // 口径说明：改期初只调整当前账面余额，不改历史流水。
              const Text(
                '当前余额 = 期初余额 + 全部关联历史收支与转账。'
                '编辑期初余额会调整当前账面余额，不改历史流水；允许负余额。',
              ),
              if (_error != null) ...<Widget>[
                const SizedBox(height: 12),
                Text(
                  _error!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ],
              // 保存中的进度条。
              if (_saving) ...<Widget>[
                const SizedBox(height: 12),
                const LinearProgressIndicator(),
              ],
            ],
          ),
        ),
      ),
      actions: <Widget>[
        // 保存期间禁用取消，避免写到一半把弹窗关掉。
        TextButton(
          onPressed: _saving ? null : () => Navigator.of(context).pop(false),
          child: const Text('取消'),
        ),
        // 不可写或正在保存时禁用保存。
        FilledButton(
          onPressed: !_saving && widget.canWrite() ? _save : null,
          child: const Text('保存'),
        ),
      ],
    ),
  );
}

// 期初余额含负号，直接按整数分解析；最小负 int64 的绝对值比正上限多一分，
// 因此不先走非负流水解析再取负，避免拒绝已存的极限负余额，也不用 double。
int? _parseOpeningBalance(String input) {
  final String text = input.trim();
  if (!RegExp(r'^-?\d+(\.\d{1,2})?$').hasMatch(text)) return null;
  final bool negative = text.startsWith('-');
  final List<String> parts = (negative ? text.substring(1) : text).split('.');
  final String fraction = parts.length == 1 ? '00' : parts[1].padRight(2, '0');
  final BigInt? cents = BigInt.tryParse(
    '${negative ? '-' : ''}${parts[0]}$fraction',
  );
  final BigInt maximum = BigInt.from(0x7fffffffffffffff);
  final BigInt minimum = -maximum - BigInt.one;
  if (cents == null || cents < minimum || cents > maximum) return null;
  return cents.toInt();
}

// 去除通用异常前缀，只保留仓库提供的中文原因供用户修正。
String _accountError(Object error) => error.toString().replaceFirst(
  RegExp(r'^(Exception|Bad state|Invalid argument\(s\)):\s*'),
  '',
);
// #endregion
