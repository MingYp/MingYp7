// ─────────────────────────────────────────────────────────────
// 文件：lib/features/ledger/ledger_aa_page.dart
// 职责：AA 分摊工具页：记录每人垫付金额，按人数均摊并给出尽量少的转账方案。
// 对外入口：LedgerAaPage。
// 取舍：只做一次性计算，不写入账本或任何数据库；清空即丢失，结果可复制转发。
//       参与者按姓名去重，除不尽的 1 分按参与者顺序由前几人多摊 1 分，避免合计对不上。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'ledger_domain.dart';
import 'ledger_tools_domain.dart';

// #region 页面
/// AA 分摊计算页。
class LedgerAaPage extends StatefulWidget {
  /// 构造：无业务参数，参与者与垫付记录由本页状态持有。
  const LedgerAaPage({super.key});

  /// 创建 AA 分摊状态。
  @override
  State<LedgerAaPage> createState() => _LedgerAaPageState();
}

/// AA 分摊页的状态：参与者文本、已记录垫付与当前选中的付款人。
class _LedgerAaPageState extends State<LedgerAaPage> {
  final TextEditingController _participants =
      TextEditingController(text: '我，朋友A，朋友B');
  final TextEditingController _amount = TextEditingController();
  final List<AaExpense> _expenses = <AaExpense>[];
  String? _payer;
  String? _error;

  /// 解析参与者文本：按逗号、顿号、分号或空白分隔，去空去重并保持顺序。
  List<String> _parseParticipants() {
    final List<String> result = <String>[];
    // 多种常见分隔符一并拆分，方便中文输入法下的逗号与顿号。
    for (final String part in _participants.text.split(RegExp(r'[,，、;；\s]+'))) {
      final String name = part.trim();
      // 空片段忽略，重复姓名只保留第一次出现的。
      if (name.isNotEmpty && !result.contains(name)) result.add(name);
    }
    return result;
  }

  /// 释放两个输入控制器；它们由本 State 创建，离开页面时必须自己释放。
  @override
  void dispose() {
    _participants.dispose();
    _amount.dispose();
    super.dispose();
  }

  /// 添加一笔垫付：校验付款人和金额，成功后清空金额输入便于连续录入。
  void _addExpense() {
    final List<String> people = _parseParticipants();
    final String? payer = _payer;
    // 至少两位参与者才需要 AA 分摊，也确保下拉里有可选付款人。
    if (people.length < 2) {
      setState(() => _error = '请先填写至少两位参与者（用逗号或空格分隔）'); // 参与者不足两人时提示并中止添加
      return;
    }
    // 付款人必须仍在当前参与者列表里，名字被改掉时要求重新选择。
    if (payer == null || !people.contains(payer)) {
      setState(() => _error = '请选择这笔垫付是谁付的钱'); // 未选择付款人时提示并中止添加
      return;
    }
    final int? cents = parseAmountToCents(_amount.text);
    // 金额必须是大于 0 的有效金额。
    if (cents == null || cents <= 0) {
      setState(() => _error = '请输入大于 0 的有效金额，最多两位小数'); // 金额非法时提示并中止添加
      return;
    }
    setState(() { // 保存新垫付并清空金额输入，保留付款人与参与者
      _expenses.add(AaExpense(payer: payer, amountCents: cents));
      _amount.clear();
      _error = null;
    });
  }

  /// 删除一条已录入的垫付记录；结算结果随之实时更新。
  void _removeExpense(int index) {
    // 防御越界索引，避免并发删除抛异常。
    if (index < 0 || index >= _expenses.length) return;
    setState(() => _expenses.removeAt(index)); // 删除指定垫付后刷新结算结果
  }

  /// 清空已录入的全部垫付与错误提示，参与者文本保持不变。
  void _clearExpenses() {
    // 没有记录时无需刷新。
    if (_expenses.isEmpty) return;
    setState(() { // 清空全部垫付与错误提示，参与者保持不变
      _expenses.clear();
      _error = null;
    });
  }

  /// 复制结算文本到剪贴板并提示，页面已关闭时不再使用失效的 context。
  Future<void> _copySettlement(String text) async {
    await Clipboard.setData(ClipboardData(text: text));
    // 异步写入期间页面可能已关闭，此时不再提示。
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('已复制结算方案')),
    );
  }

  /// 把净额格式化为「应收 ¥x」或「应付 ¥x」，零净额显示「不欠不收」。
  String _balanceText(int cents) {
    // 净额为正表示别人应给你，为负表示你应付出。
    if (cents > 0) return '应收 ¥${centsToDisplay(cents)}';
    if (cents < 0) return '应付 ¥${centsToDisplay(-cents)}'; // 净额为负表示应付，取绝对值展示
    return '不欠不收';
  }

  /// 页面布局：参与者输入 + 添加垫付 + 已记录列表 + 结算结果。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final List<String> people = _parseParticipants();
    // 付款人选择不在当前参与者列表时按未选择处理。
    final String? payer = _payer != null && people.contains(_payer) ? _payer : null;
    final AaSettlementResult settlement = settleAaExpenses(people, _expenses);
    final String planText = <String>[
      'AA 分摊：共 ¥${centsToDisplay(settlement.totalCents)}，${people.length} 人，人均约 ¥${people.isEmpty ? '0.00' : centsToDisplay(settlement.totalCents ~/ people.length)}',
      for (final AaTransfer transfer in settlement.transfers) // 逐条列出建议转账方案
        '${transfer.from} → ${transfer.to} ¥${centsToDisplay(transfer.amountCents)}',
      if (settlement.transfers.isEmpty) '无需转账', // 大家刚好扯平时明确显示无需转账
    ].join('\n');
    return Scaffold(
      appBar: AppBar(
        title: const Text('AA 分摊'),
        actions: <Widget>[
          IconButton(
            tooltip: '复制结算方案',
            onPressed: settlement.totalCents > 0 ? () => _copySettlement(planText) : null,
            icon: const Icon(Icons.copy_all_outlined),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: <Widget>[
          Card(
            margin: const EdgeInsets.only(bottom: 12),
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Text('参与者', style: theme.textTheme.titleMedium),
                  const SizedBox(height: 6),
                  TextField(
                    controller: _participants,
                    onChanged: (_) => setState(() {
                      // 参与者改动后旧付款人可能已不存在，清掉错误提示让用户重新确认。
                      _error = null;
                    }),
                    decoration: const InputDecoration(
                      hintText: '用逗号、顿号或空格分隔，例如：我，朋友A，朋友B',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 12),
                  Text('添加一笔垫付', style: theme.textTheme.titleMedium),
                  const SizedBox(height: 6),
                  // 付款人用选择片从参与者里选，避免手输姓名与参与者不一致。
                  if (people.isEmpty)
                    const Text('先填写参与者后再选择付款人。')
                  else
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      children: <Widget>[
                        // 每位参与者一个选择片，选中的人就是这笔钱的付款人。
                        for (final String person in people)
                          ChoiceChip(
                            label: Text('$person 付'),
                            selected: payer == person,
                            onSelected: (_) => setState(() { // 选中付款人后刷新选择状态并清掉旧错误
                              _payer = person;
                              _error = null;
                            }),
                          ),
                      ],
                    ),
                  const SizedBox(height: 8),
                  Row(
                    children: <Widget>[
                      Expanded(
                        child: TextField(
                          controller: _amount,
                          keyboardType: const TextInputType.numberWithOptions(decimal: true),
                          decoration: const InputDecoration(
                            labelText: '这笔垫付金额（元）',
                            prefixText: '¥ ',
                            border: OutlineInputBorder(),
                            isDense: true,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      FilledButton.icon(
                        onPressed: _addExpense,
                        icon: const Icon(Icons.add, size: 18),
                        label: const Text('添加'),
                      ),
                    ],
                  ),
                  // 输入校验错误显示在卡片内，不打断用户输入。
                  if (_error != null) ...<Widget>[
                    const SizedBox(height: 6),
                    Text(
                      _error!,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.error,
                      ),
                    ),
                  ],
                  const SizedBox(height: 12),
                  Row(
                    children: <Widget>[
                      Expanded(
                        child: Text(
                          '已记录垫付（${_expenses.length} 笔，合计 ¥${centsToDisplay(settlement.totalCents)}）',
                          style: theme.textTheme.titleSmall,
                        ),
                      ),
                      // 有记录时才显示清空按钮，避免无意义的可点击入口。
                      if (_expenses.isNotEmpty)
                        TextButton(
                          onPressed: _clearExpenses,
                          child: const Text('清空'),
                        ),
                    ],
                  ),
                  // 已录入的垫付逐条显示并支持删除。
                  for (int index = 0; index < _expenses.length; index++)
                    ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      title: Text('${_expenses[index].payer} 垫付'),
                      subtitle: Text('¥${centsToDisplay(_expenses[index].amountCents)}'),
                      trailing: IconButton(
                        tooltip: '删除这笔垫付',
                        onPressed: () => _removeExpense(index),
                        icon: const Icon(Icons.delete_outline, size: 20),
                      ),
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
                  Text('结算结果', style: theme.textTheme.titleMedium),
                  const SizedBox(height: 8),
                  // 没有参与者或没有消费时给出引导，不显示空结果表。
                  if (people.isEmpty || settlement.totalCents <= 0)
                    const Text('填写参与者并添加至少一笔垫付后，这里会列出每人应收/应付与转账方案。')
                  else ...<Widget>[
                    for (final String person in people) // 逐位参与者显示应收或应付净额
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 2),
                        child: Row(
                          children: <Widget>[
                            Expanded(child: Text(person)),
                            Text(
                              _balanceText(settlement.balances[person] ?? 0),
                              style: TextStyle(
                                fontWeight: FontWeight.w600,
                                color: (settlement.balances[person] ?? 0) >= 0
                                    ? Colors.green.shade700
                                    : Colors.red.shade700,
                              ),
                            ),
                          ],
                        ),
                      ),
                    const Divider(height: 20),
                    Text('转账方案（${settlement.transfers.length} 笔）', style: theme.textTheme.titleSmall),
                    const SizedBox(height: 4),
                    // 没有转账需求说明大家刚好扯平。
                    if (settlement.transfers.isEmpty)
                      const Text('每人应付与垫付刚好一致，无需转账。')
                    else
                      // 每条建议转账列出付款方、收款方与金额。
                      for (final AaTransfer transfer in settlement.transfers)
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 2),
                          child: Text(
                            '${transfer.from} → ${transfer.to}：¥${centsToDisplay(transfer.amountCents)}',
                            style: const TextStyle(fontWeight: FontWeight.w600),
                          ),
                        ),
                  ],
                ],
              ),
            ),
          ),
          Text(
            '均摊口径：消费总额 ÷ 参与者人数，除不尽的 1 分按参与者顺序由前几人多摊 1 分；'
            '转账方案用「最大债务人付给最大债权人」贪心计算，尽量少转几次但非数学最优。'
            '所有数据只在当前页面内存中，离开或清空后不保留。',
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
