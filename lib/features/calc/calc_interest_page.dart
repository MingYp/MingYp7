// ─────────────────────────────────────────────────────────────
// 文件：lib/features/calc/calc_interest_page.dart
// 职责：复利与存款利息工具页：同一组本金、年利率、年限同时算出单利与复利。
// 对外入口：CalcInterestPage。
// 取舍：复利频次用固定下拉选项，不给任意输入，避免每年复利 0 次这类无意义参数；
//       年利率允许负数（如负利率环境），但拒绝小于 -99.99% 的无意义取值。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import 'calc_fields.dart';
import 'calc_input_domain.dart';
import 'calc_interest_domain.dart';
import 'calc_money.dart';
import 'calc_tool_scaffold.dart';

// #region 页面
/// 复利与存款利息工具页。
class CalcInterestPage extends StatefulWidget {
  /// 构造：页面无外部参数，输入与复利频次由本页状态持有。
  const CalcInterestPage({super.key});

  /// 创建利息计算状态，默认填入一组常见存款数字。
  @override
  State<CalcInterestPage> createState() => _CalcInterestPageState();
}

/// 利息计算页的状态：本金、年利率、年限与复利频次。
class _CalcInterestPageState extends State<CalcInterestPage> {
  final TextEditingController _principal = TextEditingController(text: '100000');
  final TextEditingController _rate = TextEditingController(text: '2.5');
  final TextEditingController _years = TextEditingController(text: '3');
  int _periodsPerYear = 12;

  // 复利频次选项：显示名称与实际每年计息次数成对出现，避免只写名称产生歧义。
  static const List<(int, String)> _periodOptions = <(int, String)>[
    (1, '每年'),
    (2, '每半年'),
    (4, '每季度'),
    (12, '每月'),
    (365, '每日'),
  ];

  /// 释放三个输入控制器；它们由本 State 创建，离开页面时必须自己释放。
  @override
  void dispose() {
    _principal.dispose();
    _rate.dispose();
    _years.dispose();
    super.dispose();
  }

  /// 把金额或百分比格式化成可读文本；超出 double 范围时明确写「超出计算范围」。
  String _money(double value) =>
      value.isFinite ? '¥ ${formatYuan(value)}' : '超出计算范围';

  /// 页面布局：输入卡片 + 复利结果卡片 + 单利结果卡片。
  @override
  Widget build(BuildContext context) {
    final CalcNumberInput principal = parseCalcNumber(
      _principal.text,
      min: 0,
      max: 1000000000000000,
    );
    final CalcNumberInput rate = parseCalcNumber(
      _rate.text,
      min: -99.99,
      max: 1000,
    );
    final CalcNumberInput years = parseCalcNumber(_years.text, min: 0, max: 200);
    // 三个输入都有效才计算；任一为空或格式错误时结果区不显示旧数字。
    final bool valid =
        principal.error == null && rate.error == null && years.error == null;
    final InterestResult? simple = valid
        ? simpleInterest(
            principal: principal.value!,
            annualRatePercent: rate.value!,
            years: years.value!,
          )
        : null;
    final InterestResult? compound = valid
        ? compoundInterest(
            principal: principal.value!,
            annualRatePercent: rate.value!,
            years: years.value!,
            periodsPerYear: _periodsPerYear,
          )
        : null;
    return CalcToolScaffold(
      title: '复利与存款利息',
      children: <Widget>[
        CalcSectionCard(
          title: '输入',
          children: <Widget>[
            CalcNumberField(
              controller: _principal,
              label: '本金',
              suffix: '元',
              errorText: principal.error,
              onChanged: (_) => setState(() {}), // 本金变化后立即重算单利与复利
            ),
            const SizedBox(height: 12),
            CalcNumberField(
              controller: _rate,
              label: '年利率',
              suffix: '%',
              errorText: rate.error,
              onChanged: (_) => setState(() {}), // 年利率变化后立即重算
            ),
            const SizedBox(height: 12),
            CalcNumberField(
              controller: _years,
              label: '年限',
              suffix: '年',
              errorText: years.error,
              helper: '可填小数，例如 0.5 表示半年',
              onChanged: (_) => setState(() {}), // 年限变化后立即重算
            ),
          ],
        ),
        CalcSectionCard(
          title: '复利（利滚利）',
          children: <Widget>[
            InputDecorator(
              decoration: const InputDecoration(
                labelText: '每年复利次数',
                border: OutlineInputBorder(),
                isDense: true,
              ),
              child: DropdownButtonHideUnderline(
                child: DropdownButton<int>(
                  isExpanded: true,
                  value: _periodsPerYear,
                  items: <DropdownMenuItem<int>>[
                    // 每个选项带上每年计息次数，用户能直接核对公式里的 n。
                    for (final (int periods, String label) in _periodOptions)
                      DropdownMenuItem<int>(
                        value: periods,
                        child: Text('$label（每年 $periods 次）'),
                      ),
                  ],
                  onChanged: (int? next) {
                    // 下拉框清空回调传入 null，保持原选项不变。
                    if (next == null) return;
                    // 用户选定新的复利频次后刷新，复利结果随之重算。
                    setState(() => _periodsPerYear = next);
                  },
                ),
              ),
            ),
            const Divider(height: 28),
            // 输入无效时给出提示，避免复利结果与单利结果口径不一致。
            if (compound == null)
              const Text('请填写有效的本金、年利率和年限后查看结果。')
            else ...<Widget>[
              CalcInfoRow(
                label: '到期本息合计',
                value: _money(compound.total),
                emphasize: true,
              ),
              CalcInfoRow(label: '利息合计', value: _money(compound.interest)),
              CalcInfoRow(
                label: '实际年化',
                value: compound.effectiveAnnualRate.isFinite
                    ? '${compound.effectiveAnnualRate.toStringAsFixed(2)}%'
                    : '超出计算范围',
              ),
            ],
          ],
        ),
        CalcSectionCard(
          title: '单利（普通定期存款）',
          children: <Widget>[
            // 单利与复利共用同一组输入；无效时同样不显示旧数字。
            if (simple == null)
              const Text('请填写有效的本金、年利率和年限后查看结果。')
            else ...<Widget>[
              CalcInfoRow(
                label: '到期本息合计',
                value: _money(simple.total),
                emphasize: true,
              ),
              CalcInfoRow(label: '利息合计', value: _money(simple.interest)),
            ],
          ],
        ),
        const CalcHint(
          '复利公式：本金 × (1 + 年利率 ÷ 每年复利次数)^(每年复利次数 × 年限)；'
          '单利公式：本金 × 年利率 × 年限。结果不含利息税，实际以银行条款为准。',
        ),
      ],
    );
  }
}
// #endregion
