// ─────────────────────────────────────────────────────────────
// 文件：lib/features/calc/calc_bmi_page.dart
// 职责：BMI 工具页：输入身高体重，显示指数、分级与健康体重范围。
// 对外入口：CalcBmiPage。
// 取舍：只在结果里说明适用中国成人，不给出医疗建议；输入非法时整块结果不显示。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import 'calc_bmi_domain.dart';
import 'calc_fields.dart';
import 'calc_input_domain.dart';
import 'calc_tool_scaffold.dart';

// #region 页面
/// BMI 工具页。
class CalcBmiPage extends StatefulWidget {
  /// 构造：页面无外部参数，身高体重由本页状态持有。
  const CalcBmiPage({super.key});

  /// 创建 BMI 计算状态，默认填入常见成人数据便于直接查看结果。
  @override
  State<CalcBmiPage> createState() => _CalcBmiPageState();
}

/// BMI 页的状态：身高（厘米）与体重（千克）两个输入框。
class _CalcBmiPageState extends State<CalcBmiPage> {
  final TextEditingController _height = TextEditingController(text: '170');
  final TextEditingController _weight = TextEditingController(text: '65');

  /// 释放两个输入控制器；它们由本 State 创建，离开页面时必须自己释放。
  @override
  void dispose() {
    _height.dispose();
    _weight.dispose();
    super.dispose();
  }

  /// 页面布局：输入卡片 + 结果卡片 + 适用口径说明。
  @override
  Widget build(BuildContext context) {
    final CalcNumberInput height = parseCalcNumber(
      _height.text,
      min: 50,
      max: 280,
    );
    final CalcNumberInput weight = parseCalcNumber(
      _weight.text,
      min: 2,
      max: 500,
    );
    // 两个输入都有效才计算；否则结果区给出提示，不显示旧指数。
    final BmiResult? result =
        height.error == null && weight.error == null
        ? calculateBmi(heightCm: height.value!, weightKg: weight.value!)
        : null;
    return CalcToolScaffold(
      title: 'BMI 计算',
      children: <Widget>[
        CalcSectionCard(
          title: '输入',
          children: <Widget>[
            CalcNumberField(
              controller: _height,
              label: '身高',
              suffix: '厘米',
              errorText: height.error,
              onChanged: (_) => setState(() {}), // 输入变化后立即刷新结果
            ),
            const SizedBox(height: 12),
            CalcNumberField(
              controller: _weight,
              label: '体重',
              suffix: '千克',
              errorText: weight.error,
              onChanged: (_) => setState(() {}), // 输入变化后立即刷新结果
            ),
          ],
        ),
        CalcSectionCard(
          title: '结果',
          children: <Widget>[
            // 输入无效或数值超出可计算范围时，用提示替代结果行。
            if (result == null)
              const Text('请填写有效的身高（50～280 厘米）与体重（2～500 千克）。')
            else ...<Widget>[
              CalcInfoRow(
                label: 'BMI 指数',
                value: result.bmi.toStringAsFixed(1),
                emphasize: true,
              ),
              CalcInfoRow(label: '分级', value: result.category),
              CalcInfoRow(
                label: '该身高的正常体重范围',
                value:
                    '${result.healthyMinKg.toStringAsFixed(1)}～${result.healthyMaxKg.toStringAsFixed(1)} 千克',
              ),
            ],
          ],
        ),
        const CalcHint(
          'BMI = 体重(kg) ÷ 身高(m)²。分级采用中国成人标准：'
          '低于 18.5 偏瘦，18.5～23.9 正常，24～27.9 超重，28 及以上肥胖。'
          '不适用于儿童、孕妇、运动员及肌肉量很高的人群，结果不构成医疗建议。',
        ),
      ],
    );
  }
}
// #endregion
