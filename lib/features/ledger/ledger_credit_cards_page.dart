// ─────────────────────────────────────────────────────────────
// 文件：lib/features/ledger/ledger_credit_cards_page.dart
// 职责：信用卡管理页：登记卡片、维护账单日/还款日/额度/本期应还、估算免息期并汇总。
// 对外入口：LedgerCreditCardsPage。
// 取舍：只保存用户手动维护的卡信息，不写流水、不自动扣款、不读取银行接口；
//       金额单位分（界面输入元），所有写操作成功后重读数据库，失败保留原列表并提示。
// ─────────────────────────────────────────────────────────────

import 'dart:async';

import 'package:flutter/material.dart';

import 'ledger_credit_card_domain.dart';
import 'ledger_domain.dart';
import 'ledger_extras_repository.dart';

// #region 页面
/// 信用卡管理页。
class LedgerCreditCardsPage extends StatefulWidget {
  /// 构造：无业务参数，数据由本页自行读取。
  const LedgerCreditCardsPage({super.key});

  /// 创建信用卡页状态。
  @override
  State<LedgerCreditCardsPage> createState() => _LedgerCreditCardsPageState();
}

/// 信用卡页状态：卡片列表、加载/忙碌标记与错误提示。
class _LedgerCreditCardsPageState extends State<LedgerCreditCardsPage> {
  List<CreditCard> _cards = <CreditCard>[];
  bool _loading = true;
  bool _busy = false;
  String? _error;

  /// 页面创建后读取全部信用卡。
  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  /// 重读卡片列表；失败保留旧列表并显示原因。
  Future<void> _load() async {
    try { // 读取失败时结束加载并显示错误
      final List<CreditCard> cards = await LedgerExtrasRepository.listCreditCards();
      // 读取期间页面可能已关闭，此时不再更新 State。
      if (!mounted) return;
      setState(() { // 读取成功时发布卡片列表并结束加载
        _cards = cards;
        _loading = false;
        _error = null;
      });
    } catch (error) {
      // 读取失败时结束加载并显示可重试错误。
      if (!mounted) return;
      setState(() { // 读取失败时保留旧列表并显示错误原因
        _loading = false;
        _error = '读取信用卡失败：$error';
      });
    }
  }

  /// 轻提示；页面已销毁时不再使用失效的 context。
  void _message(String text) {
    // 页面未挂载时直接返回。
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  /// 新增或编辑卡片：弹窗返回结果后写库。
  Future<void> _edit([CreditCard? card]) async {
    // 保存/加载中不叠加弹窗。
    if (_busy || _loading) return;
    final _CreditCardDraft? draft = await showDialog<_CreditCardDraft>(
      context: context,
      builder: (_) => _CreditCardDialog(card: card),
    );
    // 用户取消时不修改。
    if (draft == null || !mounted) return;
    setState(() => _busy = true); // 锁定保存按钮避免重复提交
    try { // 保存失败时提示原因并恢复按钮
      await LedgerExtrasRepository.saveCreditCard(
        id: card?.id,
        name: draft.name,
        bank: draft.bank,
        lastFour: draft.lastFour,
        limitCents: draft.limitCents,
        currentDueCents: draft.currentDueCents,
        billingDay: draft.billingDay,
        repaymentDay: draft.repaymentDay,
        note: draft.note,
      );
      await _load();
      _message(card == null ? '已新增信用卡' : '已保存信用卡');
    } catch (error) {
      // 保存失败时提示原因，保留原列表。
      _message('保存信用卡失败：$error');
    } finally {
      // 恢复按钮可用状态。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 删除一张卡片（先确认）。
  Future<void> _delete(CreditCard card) async {
    final int? id = card.id;
    // 未落库或忙碌中不删除。
    if (_busy || id == null) return;
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: const Text('删除这张信用卡？'),
        content: Text('「${card.name}」的登记信息会删除，不影响任何流水或账目。'),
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
    // 用户取消时保留卡片。
    if (confirmed != true || !mounted) return;
    setState(() => _busy = true); // 锁定操作按钮避免重复删除
    try { // 删除失败时提示原因并保留卡片
      await LedgerExtrasRepository.deleteCreditCard(id);
      await _load();
      _message('已删除信用卡');
    } catch (error) {
      // 删除失败时提示原因。
      _message('删除信用卡失败：$error');
    } finally {
      // 恢复按钮可用状态。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 页面布局：汇总卡 + 新增按钮 + 卡片列表 + 口径说明。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final CreditCardSummary summary = summarizeCreditCards(_cards);
    final DateTime now = DateTime.now();
    return Scaffold(
      appBar: AppBar(title: const Text('信用卡')),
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
                  Text('本期应还合计', style: theme.textTheme.bodySmall),
                  const SizedBox(height: 4),
                  Text(
                    '¥${centsToDisplay(summary.totalDueCents)}',
                    style: theme.textTheme.headlineMedium?.copyWith(
                      color: summary.hasDue ? Colors.red.shade700 : Colors.green.shade700,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    '${summary.cardCount} 张卡 · 总额度 ¥${centsToDisplay(summary.totalLimitCents)}',
                    style: theme.textTheme.bodySmall,
                  ),
                ],
              ),
            ),
          ),
          FilledButton.icon(
            onPressed: _busy || _loading ? null : () => _edit(),
            icon: const Icon(Icons.add),
            label: const Text('新增信用卡'),
          ),
          const SizedBox(height: 12),
          // 空列表时给出引导。
          if (!_loading && _cards.isEmpty)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 24),
              child: Text('还没有信用卡。登记后可以集中查看本期应还、账单日与还款日。'),
            ),
          // 每张卡一张卡片：额度、应还、账单日/还款日、估算免息期与进度条。
          for (final CreditCard card in _cards)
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
                            card.name +
                                (card.bank.isEmpty ? '' : ' · ${card.bank}') +
                                (card.lastFour.isEmpty ? '' : '（尾号${card.lastFour}）'),
                            style: theme.textTheme.titleMedium,
                          ),
                        ),
                        IconButton(
                          tooltip: '编辑',
                          onPressed: _busy ? null : () => _edit(card),
                          icon: const Icon(Icons.edit_outlined, size: 20),
                        ),
                        IconButton(
                          tooltip: '删除',
                          onPressed: _busy ? null : () => _delete(card),
                          icon: const Icon(Icons.delete_outline, size: 20),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Text(
                      '本期应还 ¥${centsToDisplay(card.currentDueCents)} / 额度 ¥${centsToDisplay(card.limitCents)}',
                    ),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(4),
                      child: LinearProgressIndicator(
                        value: card.usageRatio,
                        minHeight: 8,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      '账单日 每月 ${card.billingDay} 日 · 还款日 每月 ${card.repaymentDay} 日'
                      ' · 免息期约 ${interestFreeDays(card.billingDay, card.repaymentDay, now)} 天',
                      style: theme.textTheme.bodySmall,
                    ),
                    if (card.note.isNotEmpty) // 备注非空才显示
                      Text(card.note, style: theme.textTheme.bodySmall),
                  ],
                ),
              ),
            ),
          const SizedBox(height: 8),
          Text(
            '口径：额度、本期应还、账单日与还款日都由你手动维护，不会读取银行接口、不自动扣款、不生成流水；'
            '免息期按「账单日到次月还款日」的自然日差估算，短月按当月实际天数计算，具体以银行账单为准。',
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

// #region 卡片编辑弹窗
/// 信用卡编辑弹窗结果：卡片字段（金额单位分）。
class _CreditCardDraft {
  /// 构造：所有字段由弹窗收集并校验。
  const _CreditCardDraft({
    required this.name,
    required this.bank,
    required this.lastFour,
    required this.limitCents,
    required this.currentDueCents,
    required this.billingDay,
    required this.repaymentDay,
    required this.note,
  });

  final String name;
  final String bank;
  final String lastFour;
  final int limitCents;
  final int currentDueCents;
  final int billingDay;
  final int repaymentDay;
  final String note;
}

/// 信用卡编辑弹窗状态：各输入控制器与错误提示。
class _CreditCardDialogState extends State<_CreditCardDialog> {
  late final TextEditingController _name = TextEditingController(text: widget.card?.name ?? '');
  late final TextEditingController _bank = TextEditingController(text: widget.card?.bank ?? '');
  late final TextEditingController _lastFour = TextEditingController(text: widget.card?.lastFour ?? '');
  late final TextEditingController _limit = TextEditingController(
    text: widget.card != null && widget.card!.limitCents > 0
        ? centsToDisplay(widget.card!.limitCents)
        : '',
  );
  late final TextEditingController _due = TextEditingController(
    text: widget.card != null && widget.card!.currentDueCents > 0
        ? centsToDisplay(widget.card!.currentDueCents)
        : '',
  );
  late final TextEditingController _billing = TextEditingController(
    text: '${widget.card?.billingDay ?? 1}',
  );
  late final TextEditingController _repayment = TextEditingController(
    text: '${widget.card?.repaymentDay ?? 10}',
  );
  late final TextEditingController _note = TextEditingController(text: widget.card?.note ?? '');
  String? _error;

  /// 释放全部输入控制器；它们由本 State 创建。
  @override
  void dispose() {
    _name.dispose();
    _bank.dispose();
    _lastFour.dispose();
    _limit.dispose();
    _due.dispose();
    _billing.dispose();
    _repayment.dispose();
    _note.dispose();
    super.dispose();
  }

  /// 校验并返回草稿；非法输入只在弹窗内提示。
  void _submit() {
    final String name = _name.text.trim();
    final int? billing = int.tryParse(_billing.text.trim());
    final int? repayment = int.tryParse(_repayment.text.trim());
    final int? limit = _limit.text.trim().isEmpty ? 0 : parseAmountToCents(_limit.text);
    final int? due = _due.text.trim().isEmpty ? 0 : parseAmountToCents(_due.text);
    // 名称、日期日与金额逐项校验。
    if (name.isEmpty || name.length > 50) {
      setState(() => _error = '卡片名称需为 1 至 50 个字符'); // 名称不合法时提示原因并保留输入
      return;
    }
    if (billing == null || repayment == null || // 账单日或还款日非法时提示
        billing < 1 || billing > 31 || repayment < 1 || repayment > 31) {
      setState(() => _error = '账单日与还款日需在 1～31 之间'); // 日期校验失败时显示原因
      return;
    }
    if (limit == null || due == null || limit < 0 || due < 0) { // 金额格式非法时提示
      setState(() => _error = '额度或应还金额格式无效（最多两位小数）'); // 金额校验失败时显示原因
      return;
    }
    Navigator.of(context).pop(
      _CreditCardDraft(
        name: name,
        bank: _bank.text.trim(),
        lastFour: _lastFour.text.trim(),
        limitCents: limit,
        currentDueCents: due,
        billingDay: billing,
        repaymentDay: repayment,
        note: _note.text.trim(),
      ),
    );
  }

  /// 弹窗布局：名称/银行/尾号、额度/应还、账单日/还款日与备注。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return AlertDialog(
      title: Text(widget.card == null ? '新增信用卡' : '编辑信用卡'),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              TextField(
                controller: _name,
                maxLength: 50,
                decoration: const InputDecoration(labelText: '卡片名称', border: OutlineInputBorder()),
              ),
              const SizedBox(height: 8),
              Row(
                children: <Widget>[
                  Expanded(
                    child: TextField(
                      controller: _bank,
                      decoration: const InputDecoration(labelText: '发卡行（可选）', border: OutlineInputBorder()),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: TextField(
                      controller: _lastFour,
                      keyboardType: TextInputType.number,
                      decoration: const InputDecoration(labelText: '卡号后四位（可选）', border: OutlineInputBorder()),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              TextField(
                controller: _limit,
                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                decoration: const InputDecoration(labelText: '额度（元，可选）', prefixText: '¥ ', border: OutlineInputBorder()),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: _due,
                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                decoration: const InputDecoration(labelText: '本期应还（元）', prefixText: '¥ ', border: OutlineInputBorder()),
              ),
              const SizedBox(height: 8),
              Row(
                children: <Widget>[
                  Expanded(
                    child: TextField(
                      controller: _billing,
                      keyboardType: TextInputType.number,
                      decoration: const InputDecoration(labelText: '账单日(1-31)', border: OutlineInputBorder()),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: TextField(
                      controller: _repayment,
                      keyboardType: TextInputType.number,
                      decoration: const InputDecoration(labelText: '还款日(1-31)', border: OutlineInputBorder()),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              TextField(
                controller: _note,
                maxLength: 200,
                decoration: const InputDecoration(labelText: '备注（可选）', border: OutlineInputBorder()),
              ),
              // 有错误时显示原因并保留全部输入。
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

/// 信用卡编辑弹窗；只包含表单与保存按钮，不接触数据库。
class _CreditCardDialog extends StatefulWidget {
  /// 构造：card 为空表示新增，否则编辑。
  const _CreditCardDialog({this.card});

  /// 正在编辑的卡片；为空表示新增。
  final CreditCard? card;

  /// 创建弹窗状态。
  @override
  State<_CreditCardDialog> createState() => _CreditCardDialogState();
}
// #endregion
