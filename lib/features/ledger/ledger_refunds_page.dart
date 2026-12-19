// 职责：原支出的退款关联、累计/实际支出查看和逐笔删除纠错；入口LedgerRefundsPage。
// 取舍：退款明确记录到账日与账户，到账月冲减支出/预算，不作为收入，不改写原消费。
import 'dart:async';

import 'package:flutter/material.dart';

import 'ledger_domain.dart';
import 'ledger_repository.dart';

/// 按原支出身份独立管理，跨月退款不依赖主页当前日期窗口。
class LedgerRefundsPage extends StatefulWidget {
  /// 真实entry主键来自原消费或退款投影，不能用列表下标代替。
  const LedgerRefundsPage({super.key, required this.entryId});
  final int entryId;

  /// 读取、添加与删除互斥，失败保留表单和已有退款。
  @override
  State<LedgerRefundsPage> createState() => _LedgerRefundsPageState();
}

class _LedgerRefundsPageState extends State<LedgerRefundsPage> {
  final _amount = TextEditingController(), _note = TextEditingController();
  EntryRecord? _entry;
  List<Map<String, Object?>> _refunds = const [];
  List<LedgerAccount> _accounts = const [];
  String _date = ledgerDateKey(DateTime.now());
  int? _account;
  bool _busy = false, _ready = false, _initial = true;
  String? _error, _notice;

  /// 挂载后才读原消费和退款，避免用主页旧快照核对已退上限。
  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  /// 释放本次新退款草稿，未确认内容不写入任何流水。
  @override
  void dispose() {
    _amount.dispose();
    _note.dispose();
    super.dispose();
  }

  /// 完整只读快照成功才开放写入口，失败不让默认账户覆盖真实选择。
  Future<void> _load() async {
    // 刷新与写入不能并发，读取失败可再次调用。
    if (_busy) return;
    // 读取时禁写并清错，未完成的原消费快照不能用于计算退款上限。
    setState(() {
      _busy = true;
      _error = null;
      _ready = false;
    });
    try {
      final data = await LedgerRepository.refundDetails(widget.entryId);
      // 路由销毁时不再发布旧消费数据。
      if (!mounted) return;
      // 原消费、已退清单和账户整批发布，首次默认账户只在完整读取后采用。
      setState(() {
        _entry = data.entry;
        _refunds = data.refunds;
        _accounts = data.accounts;
        // 默认仅预选原支付账户，表单仍明确展示可改，未分配继续为合法空身份。
        if (_initial) {
          _account = data.entry.accountId;
          _initial = false;
        }
        _ready = true;
      });
    } catch (error) {
      // 错误留在原页面，已有输入与旧快照保持可查看但禁写。
      if (mounted) setState(() => _error = '退款读取未完成：$error');
    } finally {
      // 成功和失败都允许用户主动刷新，写入口仍由_ready控制。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 确认金额/到账日/账户后写入，数据库事务再次校验原消费及新退款合计。
  Future<void> _save() async {
    // 只有本次完整读取成功才允许提交，空值不按零退款处理。
    if (!_ready || _busy) return;
    final amount = parseAmountToCents(_amount.text);
    // 金额精确到分，非法输入保留在当前表单修正。
    if (amount == null || amount <= 0) {
      // 无效金额留在当前表单，清楚说明精度而不按零退款提交。
      setState(() => _notice = '请输入有效正金额，最多两位小数');
      return;
    }
    // 确认与提交共用写锁，避免用户在确认后改变本次金额和账户。
    setState(() {
      _busy = true;
      _notice = null;
    });
    // 先等用户核对再写事务，异常保留输入，不能把打开确认框当作已记入。
    try {
      final yes = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('确认退款到账？'),
          content: Text(
            '金额 ¥${centsToDisplay(amount)}\n到账日 $_date\n按到账月冲减原分类的支出及预算，增加所选到账账户余额。原消费保持原金额和日期。',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('继续修改'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('确认记入退款'),
            ),
          ],
        ),
      );
      // 取消确认不保存，也不清空用户刚填写的金额和备注。
      if (yes != true || !mounted) return;
      await LedgerRepository.addRefund(
        entryId: widget.entryId,
        amountCents: amount,
        date: _date,
        accountId: _account,
        note: _note.text,
      );
      // 只有事务提交后才清空新记录字段并反馈，失败保留全部输入。
      if (mounted) {
        _amount.clear();
        _note.clear();
        // 事务真正提交后才提示保存事实，刷新错误另行说明，避免用户重复记退款。
        setState(() => _notice = '退款已保存，到账月支出/预算/余额已按规则计入');
      }
    } catch (error) {
      // 未提交的金额/日期错误原样可修正，不误报退款已记入。
      if (mounted) setState(() => _notice = '退款未保存：$error');
    } finally {
      // 提交成功或失败后刷新上限，避免继续按旧已退合计记录。
      if (mounted) {
        // 重新读取前先释放写锁，新的快照再决定后续退款是否可提交。
        setState(() => _busy = false);
        await _load();
      }
    }
  }

  /// 逐笔确认后撤销退款，原消费和其他退款保持不变。
  Future<void> _delete(Map<String, Object?> row) async {
    // 读取失败或已有请求时不根据旧行执行删除。
    if (!_ready || _busy) return;
    // 删除从确认起锁住列表，避免同一笔退款被重复处理。
    setState(() => _busy = true);
    // 用户确认后才撤销此退款，失败保留原行，最终重新读取真实余额影响。
    try {
      final yes = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('删除这笔退款？'),
          content: Text(
            '${row['date']} · ¥${centsToDisplay(row['amount_cents'] as int)}\n会撤销此退款对到账月支出、预算和账户余额的影响，原消费保留。',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('保留'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('删除退款'),
            ),
          ],
        ),
      );
      // 系统返回和取消保持原退款，不代替用户确认。
      if (yes != true || !mounted) return;
      await LedgerRepository.deleteRefund(row['id'] as int);
      // 删除事实先单独反馈，后续刷新错误不能诱导重复删除。
      if (mounted) setState(() => _notice = '所选退款已删除');
    } catch (error) {
      // 删除失败保留旧行，用户刷新后重新核对真实状态。
      if (mounted) setState(() => _notice = '退款删除未完成：$error');
    } finally {
      // 每次完成都重新读原上限与退款清单。
      if (mounted) {
        // 解除删除锁后刷新上限，避免沿用已删除前的累计退款继续记账。
        setState(() => _busy = false);
        await _load();
      }
    }
  }

  /// 到账日限定到今天和原消费之后，最终仓库仍重新校验。
  Future<void> _pickDate() async {
    final entry = _entry;
    // 无原消费或提交期间不改变确认上下文。
    if (entry == null || _busy) return;
    final first = DateTime.parse(entry.date), last = DateTime.now();
    // 未来消费无法记录已到账退款，界面明确保留原日期供用户核对。
    if (first.isAfter(last)) {
      // 未来消费不能产生已到账退款，先提示核对原日期而不擅改消费时间。
      setState(() => _notice = '原消费在未来，尚不能记录已到账退款');
      return;
    }
    final picked = await showDatePicker(
      context: context,
      initialDate: DateTime.parse(_date).isBefore(first)
          ? first
          : DateTime.parse(_date),
      firstDate: first,
      lastDate: last,
    );
    // 只有用户明确选择才替换日期，不因关闭选择器改为今天。
    if (picked != null && mounted)
      // 用户选择新日期后仅修改退款草稿，最终保存仍由仓库再次校验。
      setState(() => _date = ledgerDateKey(picked));
  }

  /// 原金额、累计退款和净支出同时列出，跨月影响口径持续可见。
  @override
  Widget build(BuildContext context) {
    final refunded = sumLedgerCents(
      _refunds.map((row) => row['amount_cents'] as int),
    );
    final accounts = _accounts
        .where(
          (account) => !account.isArchived || account.id == _entry?.accountId,
        )
        .toList();
    return PopScope(
      canPop: !_busy,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('关联退款'),
          actions: [
            IconButton(
              onPressed: _busy ? null : _load,
              tooltip: '刷新',
              icon: const Icon(Icons.refresh),
            ),
          ],
        ),
        body: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            const Text(
              '退款按实际到账月冲减原支出分类与预算，不算收入。跨月可出现负净支出；原消费和原日期保持。退款不含原截图，完整备份保留关联。',
            ),
            // 读取或提交中显示进度，禁用所有依赖当前退款快照的写入口。
            if (_busy) const LinearProgressIndicator(),
            // 读取错误持续显示，已有输入仍保留供用户稍后重试。
            if (_error != null) Text(_error!),
            // 保存与删除结果单独展示，不能因刷新提示变化而吞掉已提交事实。
            if (_notice != null) Text(_notice!),
            // 原金额、已退及净支出一起展示，跨月退款也能核对完整消费关系。
            if (_entry != null)
              Text(
                '原消费 ${_entry!.date} · ${_entry!.category}\n原金额 ¥${centsToDisplay(_entry!.amountCents)}\n累计退款 ¥${centsToDisplay(refunded)}\n实际支出 ¥${centsToDisplay(_entry!.amountCents - refunded)}',
              ),
            TextField(
              controller: _amount,
              enabled: !_busy && _ready,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
              ),
              decoration: const InputDecoration(labelText: '本次退款金额（元）'),
            ),
            DropdownButtonFormField<int>(
              // 异步读出原账户或用户改选时重建字段，避免初始空账户继续显示为已选。
              key: ValueKey(_account),
              initialValue: _account ?? 0,
              decoration: const InputDecoration(labelText: '到账账户'),
              items: [
                const DropdownMenuItem(value: 0, child: Text('未分配账户')),
                // 仅列合法可选账户，原停用账户保留明确标签以便旧消费退款。
                for (final account in accounts)
                  DropdownMenuItem(
                    value: account.id,
                    child: Text(
                      '${account.name}${account.isArchived ? '（原停用账户）' : ''}',
                    ),
                  ),
              ],
              onChanged: _busy || !_ready
                  ? null
                  : (value) {
                      // 选择只改退款草稿，确认提交后才影响该账户余额。
                      setState(() => _account = value == 0 ? null : value);
                    },
            ),
            TextButton.icon(
              onPressed: _busy || !_ready ? null : _pickDate,
              icon: const Icon(Icons.event),
              label: Text('到账日：$_date'),
            ),
            TextField(
              controller: _note,
              enabled: !_busy && _ready,
              decoration: const InputDecoration(labelText: '退款备注（可选）'),
            ),
            FilledButton(
              onPressed: _busy || !_ready ? null : _save,
              child: const Text('确认记入这笔退款'),
            ),
            const Divider(),
            // 每笔退款以真实身份独立展示和删除，不能按合计值代替实际记录。
            for (final row in _refunds)
              ListTile(
                title: Text(
                  '${row['date']} · ¥${centsToDisplay(row['amount_cents'] as int)}',
                ),
                subtitle: Text(
                  '${row['account_name'] ?? '未分配账户'}\n${row['note']}',
                ),
                trailing: IconButton(
                  onPressed: _busy || !_ready ? null : () => _delete(row),
                  tooltip: '删除此退款',
                  icon: const Icon(Icons.delete_outline),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
