// ─────────────────────────────────────────────────────────────
// 文件：lib/features/calc/calc_income_tax_view.dart
// 职责：个税分页——月度工资个税估算与年终奖单独计税。
// 对外入口：CalcIncomeTaxView。
// 取舍：只做「月度税率表 + 速算扣除数」的快速估算，并明确标注估算口径；
//       年度汇算、累计预扣、专项附加扣除明细都不在这里出现，避免给出看似权威的错误数字。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import 'calc_fields.dart';
import 'calc_input_domain.dart';
import 'calc_money.dart';
import 'calc_tax_domain.dart';

// #region 页面
/// 个税分页。
class CalcIncomeTaxView extends StatefulWidget {
  /// 构造：个税分页不带业务参数，全部输入由本页自己持有。
  const CalcIncomeTaxView({super.key});

  /// 创建个税视图状态；四个输入控制器都活在下面那个 State 里。
  @override
  State<CalcIncomeTaxView> createState() => _CalcIncomeTaxViewState();
}

/// 个税分页的状态：工资、专项扣除与年终奖的输入，以及实时算出的税额。
class _CalcIncomeTaxViewState extends State<CalcIncomeTaxView> {
  // 默认值给一个常见月薪，打开即可看到算法；用户改成自己的数字即可。
  final TextEditingController _income = TextEditingController(text: '10000');
  final TextEditingController _insurance = TextEditingController(text: '2000');
  final TextEditingController _special = TextEditingController(text: '0');
  final TextEditingController _bonus = TextEditingController(text: '30000');

  /// 释放四个输入控制器；它们由本 State 创建，必须自己释放。
  @override
  void dispose() {
    _income.dispose();
    _insurance.dispose();
    _special.dispose();
    _bonus.dispose();
    super.dispose();
  }

  /// 金额约束与结果展示使用同一解析结果，保留有效零但拒绝无效或溢出的原文。
  CalcNumberInput _input(TextEditingController controller) =>
      parseCalcNumber(controller.text, min: 0, max: 90071992547409);

  /// 个税页布局：月度工资区 + 年终奖区，各自实时算出结果。
  @override
  Widget build(BuildContext context) {
    final CalcNumberInput income = _input(_income);
    final CalcNumberInput insurance = _input(_insurance);
    final CalcNumberInput special = _input(_special);
    final CalcNumberInput bonusInput = _input(_bonus);
    // 工资与年终奖各自校验，某一区尚未填写完整时不影响另一区的有效结果。
    final IncomeTaxResult? monthly =
        income.error == null && insurance.error == null && special.error == null
        ? monthlyIncomeTax(
            income: income.value!,
            insurance: insurance.value!,
            specialAdditional: special.value!,
          )
        : null;
    final BonusTaxResult? bonus = bonusInput.error == null
        ? annualBonusTax(bonusInput.value!)
        : null;

    return ListView(
      padding: const EdgeInsets.all(16),
      children: <Widget>[
        // ── 月度工资 ──
        // 月度工资卡片：三项输入 → 应纳税所得额 / 税率 / 应缴个税 / 到手。
        Card(
          margin: EdgeInsets.zero,
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Text('月度工资', style: Theme.of(context).textTheme.titleMedium),
                const SizedBox(height: 12),
                // 税前月收入：最上面的主输入。
                CalcNumberField(
                  controller: _income,
                  label: '税前月收入',
                  errorText: income.error,
                  suffix: '元',
                  onChanged: (_) => setState(() {}), // 输入变化后立即刷新结果
                ),
                const SizedBox(height: 12),
                // 社保公积金（个人部分）：作为扣除项。
                CalcNumberField(
                  controller: _insurance,
                  label: '社保公积金（个人）',
                  errorText: insurance.error,
                  suffix: '元',
                  helper: '五险一金个人缴纳部分合计',
                  onChanged: (_) => setState(() {}), // 输入变化后立即刷新结果
                ),
                const SizedBox(height: 12),
                // 专项附加扣除：子女教育、房贷利息等月度合计。
                CalcNumberField(
                  controller: _special,
                  label: '专项附加扣除',
                  errorText: special.error,
                  suffix: '元',
                  helper: '子女教育、房贷利息、赡养老人等月度合计',
                  onChanged: (_) => setState(() {}), // 输入变化后立即刷新结果
                ),
                const Divider(height: 28),
                // 缺项或格式错误时不给工资结果，防止把尚未填完的扣除项当成零。
                if (monthly == null)
                  const Text('请填写有效的工资和扣除金额后查看结果。')
                else ...<Widget>[
                  // 结果区：先显示怎么算的（应纳税所得额、档位税率），再给应缴与到手。
                  CalcInfoRow(
                    label: '应纳税所得额',
                    value: '¥ ${formatYuan(monthly.taxable)}',
                  ),
                  // 应缴个税：强调显示，这是用户最关心的数字。
                  CalcInfoRow(
                    label: '适用税率',
                    value:
                        '${monthly.bracket.ratePercent.toStringAsFixed(0)}%'
                        '（速算扣除 ${formatYuan(monthly.bracket.quickDeduction)}）',
                  ),
                  // 到手金额 = 税前 − 社保 − 个税。
                  CalcInfoRow(
                    label: '应缴个税',
                    value: '¥ ${formatYuan(monthly.tax)}',
                    emphasize: true,
                  ),
                  CalcInfoRow(
                    label: '到手金额',
                    value: '¥ ${formatYuan(monthly.afterTax)}',
                  ),
                ],
              ],
            ),
          ),
        ),
        const SizedBox(height: 12),
        // ── 年终奖 ──
        // 年终奖卡片：单独计税（不与月度合并），先按月均摊定档位。
        Card(
          margin: EdgeInsets.zero,
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Text(
                  '年终奖（单独计税）',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                const SizedBox(height: 12),
                // 年终奖金额：唯一输入。
                CalcNumberField(
                  controller: _bonus,
                  label: '年终奖金额',
                  errorText: bonusInput.error,
                  suffix: '元',
                  onChanged: (_) => setState(() {}), // 输入变化后立即刷新结果
                ),
                const Divider(height: 28),
                // 年终奖输入无效时只展示填写说明，不保留上一次的旧税额。
                if (bonus == null)
                  const Text('请填写有效的年终奖金额后查看结果。')
                else ...<Widget>[
                  // 均摊额与档位：说明这笔奖金按哪一档算的。
                  CalcInfoRow(
                    label: '按月均摊',
                    value: '¥ ${formatYuan(bonus.monthlyized)}',
                  ),
                  // 应缴与税后：强调应缴，给出最终到手。
                  CalcInfoRow(
                    label: '适用税率',
                    value:
                        '${bonus.bracket.ratePercent.toStringAsFixed(0)}%'
                        '（速算扣除 ${formatYuan(bonus.bracket.quickDeduction)}）',
                  ),
                  CalcInfoRow(
                    label: '应缴个税',
                    value: '¥ ${formatYuan(bonus.tax)}',
                    emphasize: true,
                  ),
                  CalcInfoRow(
                    label: '税后金额',
                    value: '¥ ${formatYuan(bonus.afterTax)}',
                  ),
                ],
              ],
            ),
          ),
        ),
        // 免责说明：这是估算，不是税务申报口径。
        const CalcHint(
          '估算值：按现行月度税率表（起征点 5000 元）与速算扣除数计算，'
          '不含年度汇算、累计预扣和专项附加扣除的具体项目核定，实际以税务口径为准。',
        ),
      ],
    );
  }
}
// #endregion
