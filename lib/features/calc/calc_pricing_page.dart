// ─────────────────────────────────────────────────────────────
// 文件：lib/features/calc/calc_pricing_page.dart
// 职责：毛利、倒推售价、打折与满减工具页。
// 对外入口：CalcPricingPage。
// 取舍：四个小工具共用一页但各自独立校验：毛利区用成本+售价，倒推区用成本+目标毛利率，
//       打折与满减共用「商品原价」输入，任一区输入无效只影响本区结果。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import 'calc_fields.dart';
import 'calc_input_domain.dart';
import 'calc_money.dart';
import 'calc_pricing_domain.dart';
import 'calc_tool_scaffold.dart';

// #region 页面
/// 毛利与折扣工具页。
class CalcPricingPage extends StatefulWidget {
  /// 构造：页面无外部参数，各工具的输入由本页状态持有。
  const CalcPricingPage({super.key});

  /// 创建定价工具状态，默认填入一组常见数字便于直接查看。
  @override
  State<CalcPricingPage> createState() => _CalcPricingPageState();
}

/// 定价工具页的状态：成本、售价、目标毛利率、原价、折扣、满减门槛与减免。
class _CalcPricingPageState extends State<CalcPricingPage> {
  final TextEditingController _costForPrice = TextEditingController(text: '60');
  final TextEditingController _price = TextEditingController(text: '100');
  final TextEditingController _costForMargin = TextEditingController(text: '60');
  final TextEditingController _targetMargin = TextEditingController(text: '40');
  final TextEditingController _originalPrice = TextEditingController(text: '100');
  final TextEditingController _discount = TextEditingController(text: '8.5');
  final TextEditingController _threshold = TextEditingController(text: '100');
  final TextEditingController _reduction = TextEditingController(text: '10');

  /// 释放八个输入控制器；它们由本 State 创建，离开页面时必须自己释放。
  @override
  void dispose() {
    _costForPrice.dispose();
    _price.dispose();
    _costForMargin.dispose();
    _targetMargin.dispose();
    _originalPrice.dispose();
    _discount.dispose();
    _threshold.dispose();
    _reduction.dispose();
    super.dispose();
  }

  /// 把金额格式化为带千分位的两位小数；非有限值明确提示超出范围。
  String _money(double value) =>
      value.isFinite ? '¥ ${formatYuan(value)}' : '超出计算范围';

  /// 页面布局：毛利与倒推售价卡片 + 原价卡片 + 打折卡片 + 满减卡片。
  @override
  Widget build(BuildContext context) {
    final CalcNumberInput costForPrice = parseCalcNumber(
      _costForPrice.text,
      min: 0,
      max: 1000000000000,
    );
    final CalcNumberInput price = parseCalcNumber(
      _price.text,
      min: 0,
      max: 1000000000000,
    );
    final MarginResult? margin = costForPrice.error == null && price.error == null
        ? marginFromPrice(cost: costForPrice.value!, price: price.value!)
        : null;
    final CalcNumberInput costForMargin = parseCalcNumber(
      _costForMargin.text,
      min: 0,
      max: 1000000000000,
    );
    final CalcNumberInput targetMargin = parseCalcNumber(
      _targetMargin.text,
      min: 0,
      max: 99.99,
    );
    final MarginResult? reverse =
        costForMargin.error == null && targetMargin.error == null
        ? priceFromMargin(
            cost: costForMargin.value!,
            targetMarginPercent: targetMargin.value!,
          )
        : null;
    final CalcNumberInput originalPrice = parseCalcNumber(
      _originalPrice.text,
      min: 0,
      max: 1000000000000,
    );
    final CalcNumberInput discount = parseCalcNumber(
      _discount.text,
      min: 0,
      max: 10,
    );
    final DiscountResult? discounted =
        originalPrice.error == null && discount.error == null
        ? discountPrice(
            originalPrice: originalPrice.value!,
            discount: discount.value!,
          )
        : null;
    final CalcNumberInput threshold = parseCalcNumber(
      _threshold.text,
      min: 0,
      max: 1000000000000,
    );
    final CalcNumberInput reduction = parseCalcNumber(
      _reduction.text,
      min: 0,
      max: 1000000000000,
    );
    final FullReductionResult? reduced =
        originalPrice.error == null &&
            threshold.error == null &&
            reduction.error == null
        ? fullReductionPrice(
            originalPrice: originalPrice.value!,
            threshold: threshold.value!,
            reduction: reduction.value!,
          )
        : null;
    return CalcToolScaffold(
      title: '毛利与折扣',
      children: <Widget>[
        CalcSectionCard(
          title: '毛利与毛利率（成本 → 售价）',
          children: <Widget>[
            CalcNumberField(
              controller: _costForPrice,
              label: '成本',
              suffix: '元',
              errorText: costForPrice.error,
              onChanged: (_) => setState(() {}), // 输入变化后立即刷新结果
            ),
            const SizedBox(height: 12),
            CalcNumberField(
              controller: _price,
              label: '售价',
              suffix: '元',
              errorText: price.error,
              onChanged: (_) => setState(() {}), // 输入变化后立即刷新结果
            ),
            const Divider(height: 28),
            // 输入不完整或售价为 0 时不展示结果，避免出现无意义的百分比。
            if (margin == null)
              const Text('请填写有效的成本与售价后查看结果。')
            else ...<Widget>[
              CalcInfoRow(
                label: '毛利率',
                value: '${margin.marginPercent.toStringAsFixed(2)}%',
                emphasize: true,
              ),
              CalcInfoRow(label: '毛利额', value: _money(margin.grossProfit)),
            ],
          ],
        ),
        CalcSectionCard(
          title: '倒推售价（成本 + 目标毛利率 → 售价）',
          children: <Widget>[
            CalcNumberField(
              controller: _costForMargin,
              label: '成本',
              suffix: '元',
              errorText: costForMargin.error,
              onChanged: (_) => setState(() {}), // 输入变化后立即刷新结果
            ),
            const SizedBox(height: 12),
            CalcNumberField(
              controller: _targetMargin,
              label: '目标毛利率',
              suffix: '%',
              errorText: targetMargin.error,
              helper: '必须小于 100%，例如 40 表示售价的 40% 是毛利',
              onChanged: (_) => setState(() {}), // 输入变化后立即刷新结果
            ),
            const Divider(height: 28),
            // 目标毛利率非法或超出范围时不给建议售价，避免除以零。
            if (reverse == null)
              const Text('请填写有效成本与 0～99.99 的目标毛利率后查看建议售价。')
            else ...<Widget>[
              CalcInfoRow(
                label: '建议售价',
                value: _money(reverse.price),
                emphasize: true,
              ),
              CalcInfoRow(label: '预计毛利额', value: _money(reverse.grossProfit)),
            ],
          ],
        ),
        CalcSectionCard(
          title: '商品原价（打折与满减共用）',
          children: <Widget>[
            CalcNumberField(
              controller: _originalPrice,
              label: '原价',
              suffix: '元',
              errorText: originalPrice.error,
              onChanged: (_) => setState(() {}), // 输入变化后立即刷新结果
            ),
          ],
        ),
        CalcSectionCard(
          title: '打折',
          children: <Widget>[
            CalcNumberField(
              controller: _discount,
              label: '折扣',
              suffix: '折',
              errorText: discount.error,
              helper: '打几折就填几，例如 8.5 折填 8.5，9 折填 9',
              onChanged: (_) => setState(() {}), // 输入变化后立即刷新结果
            ),
            const Divider(height: 28),
            // 原价或折扣无效时不展示结果，避免把旧价格当新结果。
            if (discounted == null)
              const Text('请填写有效原价与 0～10 的折扣后查看结果。')
            else ...<Widget>[
              CalcInfoRow(
                label: '折后实付',
                value: _money(discounted.finalPrice),
                emphasize: true,
              ),
              CalcInfoRow(label: '共节省', value: _money(discounted.saved)),
            ],
          ],
        ),
        CalcSectionCard(
          title: '满减',
          children: <Widget>[
            CalcNumberField(
              controller: _threshold,
              label: '满多少可用',
              suffix: '元',
              errorText: threshold.error,
              helper: '填 0 表示无门槛，直接减',
              onChanged: (_) => setState(() {}), // 输入变化后立即刷新结果
            ),
            const SizedBox(height: 12),
            CalcNumberField(
              controller: _reduction,
              label: '减多少',
              suffix: '元',
              errorText: reduction.error,
              onChanged: (_) => setState(() {}), // 输入变化后立即刷新结果
            ),
            const Divider(height: 28),
            // 原价、门槛、减免都有效才计算，未达门槛时明确显示不享受优惠。
            if (reduced == null)
              const Text('请填写有效的原价、满减门槛与减免金额后查看结果。')
            else ...<Widget>[
              CalcInfoRow(
                label: '满减后实付',
                value: _money(reduced.finalPrice),
                emphasize: true,
              ),
              CalcInfoRow(label: '共节省', value: _money(reduced.saved)),
              CalcInfoRow(label: '是否满足门槛', value: reduced.applied ? '已满足，已减免' : '未达到门槛'),
            ],
          ],
        ),
        const CalcHint(
          '毛利率按销售口径 = (售价 − 成本) ÷ 售价 × 100%；倒推售价 = 成本 ÷ (1 − 目标毛利率)。'
          '打折与满减分别独立计算，不自动叠加；结果不含税费与平台佣金。',
        ),
      ],
    );
  }
}
// #endregion
