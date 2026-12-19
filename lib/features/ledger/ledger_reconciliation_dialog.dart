// 职责：临时录入实际余额并显示与账面余额的差额；不提交调整流水。
// 对外入口：showLedgerReconciliation；离开弹窗即丢弃本次输入。
import 'package:flutter/material.dart';

import 'ledger_domain.dart';

/// 冻结当前账面金额供用户核对，弹窗内没有任何仓库写入口。
Future<void> showLedgerReconciliation(
  BuildContext context,
  AccountBalance balance,
) => showDialog<void>(
  context: context,
  builder: (_) => _ReconciliationDialog(balance: balance),
);

class _ReconciliationDialog extends StatefulWidget {
  /// 账户名和金额取同一快照，避免核对过程中悄悄切换计算基准。
  const _ReconciliationDialog({required this.balance});
  final AccountBalance balance;

  /// 控制器随弹窗释放，不把私人余额留在主页面状态中。
  @override
  State<_ReconciliationDialog> createState() => _ReconciliationDialogState();
}

class _ReconciliationDialogState extends State<_ReconciliationDialog> {
  final TextEditingController _actual = TextEditingController();

  /// 路由销毁后释放输入句柄，保留的只有原账本记录。
  @override
  void dispose() {
    _actual.dispose();
    super.dispose();
  }

  /// 差额用纯函数计算，文字变化只触发局部重绘，不改期初或任何流水。
  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text('核对“${widget.balance.account.name}”'),
    content: SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text('账面余额 ¥${centsToDisplay(widget.balance.balanceCents)}'),
          const SizedBox(height: 12),
          TextField(
            controller: _actual,
            keyboardType: const TextInputType.numberWithOptions(
              decimal: true,
              signed: true,
            ),
            decoration: const InputDecoration(labelText: '实际余额（元，可负）'),
            // 输入只刷新临时差额，不自动记为一笔收入或支出。
            onChanged: (_) => setState(() {}),
          ),
          const SizedBox(height: 12),
          Text(
            ledgerReconciliationText(_actual.text, widget.balance.balanceCents),
          ),
          const Text('差额 = 实际余额 − 账面余额。此窗口仅显示差额，不保存对账记录，也不生成调整流水。'),
        ],
      ),
    ),
    actions: <Widget>[
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('关闭'),
      ),
    ],
  );
}
