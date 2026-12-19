// 职责：数值目标日/周周期与执行日编辑；入口NumericPlanFields、showNumericPlanEditor。
// 取舍：已有目标只排定下周版本，旧记录/已生效历史不重算，保存失败保持输入。
import 'package:flutter/material.dart';

import 'checkin_goal_domain.dart';
import 'checkin_repository.dart';

/// 新建与修改复用同一周期选择，执行日不限制用户在休息日记录。
class NumericPlanFields extends StatelessWidget {
  /// 输入由父表单持有，组件只产生明确用户选择。
  const NumericPlanFields({
    super.key,
    required this.weekly,
    required this.mask,
    required this.enabled,
    required this.onChanged,
  });
  final bool weekly, enabled;
  final int mask;
  final void Function(bool weekly, int mask) onChanged;

  /// 日模式休息日不打断连续，周模式休息日同样计入周累计。
  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      SegmentedButton<bool>(
        segments: const [
          ButtonSegment(value: false, label: Text('按日达标')),
          ButtonSegment(value: true, label: Text('按周累计')),
        ],
        selected: {weekly},
        onSelectionChanged: enabled
            ? (values) => onChanged(values.single, mask)
            : null,
      ),
      const Text('选择执行日；未选为休息日。至少选择一天，休息日仍可记录。'),
      Wrap(
        spacing: 4,
        children: [
          // 掩码周一最低位，与原打卡星期规则相同，不以本地文字作为存储身份。
          for (var index = 0; index < 7; index++)
            FilterChip(
              label: Text('周${['一', '二', '三', '四', '五', '六', '日'][index]}'),
              selected: mask & (1 << index) != 0,
              onSelected: enabled
                  ? (selected) => onChanged(
                      weekly,
                      selected ? mask | (1 << index) : mask & ~(1 << index),
                    )
                  : null,
            ),
        ],
      ),
      Text(
        weekly
            ? '自然周一至周日累计；休息日的记录也计入周量，连续统计按周。新建首周不折算。'
            : '仅执行日要求达到日目标；休息日不记达标次数，也不打断连续执行日。',
      ),
    ],
  );
}

/// 按下周待生效计划初始化，重复编辑不误把当前周值覆盖到已经排定的下周版本。
Future<bool?> showNumericPlanEditor(BuildContext context, NumericGoal goal) =>
    showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _PlanDialog(goal: goal),
    );

class _PlanDialog extends StatefulWidget {
  /// 目标稳定身份仅用于原仓库写入，名称/记录不在该表单修改。
  const _PlanDialog({required this.goal});
  final NumericGoal goal;

  /// 控制器归弹窗路由，保存成功前不释放。
  @override
  State<_PlanDialog> createState() => _PlanDialogState();
}

class _PlanDialogState extends State<_PlanDialog> {
  late final _effective = nextNumericPlanMonday(DateTime.now());
  late final _original = widget.goal.planAt(_effective);
  late final _target = TextEditingController(
    text: formatNumericAmount(_original.target),
  );
  late bool _weekly = _original.weekly;
  late int _mask = _original.weekdayMask;
  bool _busy = false;
  String? _error;

  /// 量值/周期/执行日一并提交，任何失败都保留待修正的完整表单。
  Future<void> _save() async {
    // 计划正在提交时忽略重复点击，不在同一生效日写入多次冲突版本。
    if (_busy) return;
    // 冻结整份计划并清旧错，保存失败仍保留原量值和执行日。
    setState(() {
      _busy = true;
      _error = null;
    });
    // 解析、校验和持久提交共用错误边界，错误留在当前表单。
    try {
      final target = parseNumericAmount(_target.text);
      // 量值必须为正且执行日非空，不能保存永远无法解释的计划。
      if (target == null || target <= 0 || _mask == 0)
        throw const FormatException('请填写0.001至十亿的目标量，最多3位小数，并选择执行日');
      // 跨周后不能悄悄将用户看到的生效日改成更晚一周，要求重开确认。
      if (nextNumericPlanMonday(DateTime.now()) != _effective)
        throw StateError('已跨周，请关闭表单后重新打开核对生效日期');
      await CheckinRepository.updateGoalPlan(
        widget.goal.id,
        target: target,
        weekly: _weekly,
        weekdayMask: _mask,
      );
      // 真实写入完成且路由仍在才返回成功，取消不生成计划版本。
      if (mounted) Navigator.pop(context, true);
    } catch (error) {
      // 校验与存储异常就地显示，不回退为每日默认规则。
      if (mounted) setState(() => _error = '$error');
    } finally {
      // 用户可在失败后修正或取消，不会丢掉已填目标量。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 路由真正卸载后释放控制器。
  @override
  void dispose() {
    _target.dispose();
    super.dispose();
  }

  /// 单滚动区可完整查看计划规则，保存按钮明确标出生效日期。
  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_busy,
    child: AlertDialog(
      title: const Text('修改目标计划'),
      content: SizedBox(
        width: 440,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text('从$_effective（下周一）生效；本周与历史仍沿用当时规则。'),
              TextField(
                controller: _target,
                enabled: !_busy,
                keyboardType: const TextInputType.numberWithOptions(
                  decimal: true,
                ),
                decoration: InputDecoration(
                  labelText:
                      '${_weekly ? '每周累计目标' : '执行日目标'}（${widget.goal.unit}）',
                ),
              ),
              NumericPlanFields(
                weekly: _weekly,
                mask: _mask,
                enabled: !_busy,
                onChanged:
                    (weekly, mask) => // 用户切换周期与执行日只改弹窗草稿，提交前历史保持原样。
                    setState(() {
                      _weekly = weekly;
                      _mask = mask;
                    }),
              ),
              // 仅发生失败时显示原因，正常填写不夹带占位错误。
              if (_error != null) Text(_error!),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: _busy ? null : _save,
          child: const Text('保存下周计划'),
        ),
      ],
    ),
  );
}
