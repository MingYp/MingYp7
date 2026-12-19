// ─────────────────────────────────────────────────────────────
// 文件：lib/features/calc/calc_tax_view.dart
// 职责：税率分页——已知不含税金额或含税金额时反算税额与另一半金额。
// 对外入口：CalcTaxView。
// 取舍：只做通用「金额 × 税率」口径；个税有单独的「个税」分页，
//       不在这一页混入起征点与扣除项，避免用户误以为通用税率也含个税规则。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import 'calc_fields.dart';
import 'calc_input_domain.dart';
import 'calc_money.dart';
import 'calc_tax_domain.dart';

// #region 页面
/// 输入的是含税价还是不含税价；两种方向共用同一组税率。
enum _TaxMode { fromNet, fromGross }

/// 税率分页。
class CalcTaxView extends StatefulWidget {
  /// 构造：税率分页不带业务参数，输入由本页自己持有。
  const CalcTaxView({super.key});

  /// 创建税率视图状态；金额、税率与计算方向都活在下面那个 State 里。
  @override
  State<CalcTaxView> createState() => _CalcTaxViewState();
}

/// 税率分页的状态：在「已知不含税金额」与「已知含税金额」之间互算。
class _CalcTaxViewState extends State<CalcTaxView> {
  final TextEditingController _amount = TextEditingController(text: '1000');
  final TextEditingController _rate = TextEditingController(text: '13');
  _TaxMode _mode = _TaxMode.fromNet;

  /// 释放两个输入控制器；它们由本 State 创建，必须自己释放。
  @override
  void dispose() {
    _amount.dispose();
    _rate.dispose();
    super.dispose();
  }

  /// 税率页布局：金额、税率与方向选择 + 含税/不含税/税额三项结果。
  ///
  /// 输入尚未填完或税率不合法时暂停计算，不把无效内容替换成零。
  @override
  Widget build(BuildContext context) {
    final CalcNumberInput amount = parseCalcNumber(_amount.text);
    final CalcNumberInput rate = parseCalcNumber(_rate.text);
    // 税率必须大于 -100%：否则「含税 = 不含税 × (1 + r)」会得到零或负数，结果没有意义。
    final String? inputError =
        amount.error ??
        rate.error ??
        (rate.value! <= -100 ? '税率必须大于 -100%。' : null);
    final TaxPair? pair = inputError == null
        ? (_mode == _TaxMode.fromNet
              ? taxFromAmount(amount.value!, rate.value!)
              : taxFromGross(amount.value!, rate.value!))
        : null;
    // 金额显示会转成整数分；超出安全整数范围时不把截断值显示成有效税额。
    final bool resultValid =
        pair != null &&
        <double>[pair.netAmount, pair.taxAmount, pair.grossAmount].every(
          (double value) => value.isFinite && value.abs() <= 90071992547409,
        );

    return ListView(
      padding: const EdgeInsets.all(16),
      children: <Widget>[
        // 输入卡片：方向切换 + 金额 + 税率。
        Card(
          margin: EdgeInsets.zero,
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                // 计算方向：由不含税推含税，或反过来。
                SegmentedButton<_TaxMode>(
                  segments: const <ButtonSegment<_TaxMode>>[
                    ButtonSegment<_TaxMode>(
                      value: _TaxMode.fromNet,
                      label: Text('不含税 → 含税'),
                    ),
                    ButtonSegment<_TaxMode>(
                      value: _TaxMode.fromGross,
                      label: Text('含税 → 不含税'),
                    ),
                  ],
                  selected: <_TaxMode>{_mode},
                  onSelectionChanged: (Set<_TaxMode> selection) =>
                      setState(() => _mode = selection.first),
                ),
                const SizedBox(height: 12),
                // 金额：标签随方向变化（不含税金额 / 含税金额）。
                CalcNumberField(
                  controller: _amount,
                  label: _mode == _TaxMode.fromNet ? '不含税金额' : '含税金额',
                  suffix: '元',
                  onChanged: (_) => setState(() {}), // 输入变化后立即刷新结果
                ),
                const SizedBox(height: 12),
                // 税率输入：直接填百分数（13 表示 13%）。
                CalcNumberField(
                  controller: _rate,
                  label: '税率',
                  suffix: '%',
                  helper: '例如增值税 13% 填 13',
                  errorText:
                      rate.error ??
                      (rate.value! <= -100 ? '税率必须大于 -100%' : null),
                  onChanged: (_) => setState(() {}), // 输入变化后立即刷新结果
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 12),
        // 结果卡片：税率非法时只显示一句错误；合法时列出税额与两个金额。
        Card(
          margin: EdgeInsets.zero,
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                // 非法税率：显示错误文案，不给任何计算数字。
                if (!resultValid)
                  Text(
                    inputError ?? '结果超出金额计算范围，请缩小输入后重试。',
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  )
                else ...<Widget>[
                  // 三个结果：税额（强调）、不含税金额、含税金额。
                  CalcInfoRow(
                    label: '税额',
                    value: '¥ ${formatYuan(pair.taxAmount)}',
                    emphasize: true,
                  ),
                  CalcInfoRow(
                    label: '不含税金额',
                    value: '¥ ${formatYuan(pair.netAmount)}',
                  ),
                  CalcInfoRow(
                    label: '含税金额',
                    value: '¥ ${formatYuan(pair.grossAmount)}',
                  ),
                ],
                // 口径提示：这里算的是通用税率，个税请去「个税」分页。
                const CalcHint(
                  '通用税率口径：税额 = 不含税金额 × 税率。工资个税请到「个税」分页，'
                  '那里才包含起征点与速算扣除数。',
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}
// #endregion
