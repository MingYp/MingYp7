// ─────────────────────────────────────────────────────────────
// 文件：lib/features/calc/calc_rmb_page.dart
// 职责：人民币大写金额工具页，输入元金额并实时展示中文大写。
// 对外入口：CalcRmbPage。
// 取舍：输入框自己校验小数位而不是复用普通数字框，才能对「超过两位小数」给出具体原因。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import 'calc_fields.dart';
import 'calc_rmb_domain.dart';
import 'calc_tool_scaffold.dart';

// #region 页面
/// 人民币大写金额工具页。
class CalcRmbPage extends StatefulWidget {
  /// 构造：本页没有外部参数，示例金额与输入都留在 State 中。
  const CalcRmbPage({super.key});

  /// 创建页面状态，由它持有金额输入控制器。
  @override
  State<CalcRmbPage> createState() => _CalcRmbPageState();
}

/// 人民币大写页的状态：只保存一个金额输入框。
class _CalcRmbPageState extends State<CalcRmbPage> {
  // 默认给一个带角分的金额，打开就能看到大写格式；用户直接改成自己的数字即可。
  final TextEditingController _amount = TextEditingController(text: '1234.56');

  /// 释放金额输入控制器；它由本 State 创建，离开页面时必须自己释放。
  @override
  void dispose() {
    _amount.dispose();
    super.dispose();
  }

  /// 用示例金额替换输入并刷新，方便用户一键观察含零、带分等写法。
  void _useExample(String value) {
    // 先改文本再刷新，保证输入框与下方大写结果来自同一份原文。
    _amount.text = value;
    _amount.selection = TextSelection.collapsed(offset: value.length);
    // 示例文本替换完成后刷新界面，让大写结果立即跟随更新。
    setState(() {});
  }

  /// 页面布局：金额输入卡片 + 大写结果卡片 + 口径说明。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final RmbParseResult parsed = parseRmbAmount(_amount.text);
    // 只有原文有效才生成大写，错误时结果区不沿用上一次的旧金额。
    final String? uppercase = parsed.error == null
        ? rmbUppercase(parsed.fen!)
        : null;
    return CalcToolScaffold(
      title: '人民币大写',
      children: <Widget>[
        CalcSectionCard(
          title: '输入金额',
          children: <Widget>[
            TextField(
              controller: _amount,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              onChanged: (_) => setState(() {}), // 输入变化后立即刷新结果
              decoration: InputDecoration(
                labelText: '金额（元）',
                prefixText: '¥ ',
                helperText: '最多两位小数，最大 9999 亿元',
                errorText: parsed.error,
                errorMaxLines: 2,
                border: const OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              children: <Widget>[
                // 三个示例覆盖整数、带零角和带零分，点一下即可对照大写规则。
                for (final String example in <String>['100', '1005.05', '123456.78'])
                  ActionChip(
                    label: Text(example),
                    onPressed: () => _useExample(example),
                  ),
              ],
            ),
          ],
        ),
        CalcSectionCard(
          title: '大写金额',
          trailing: CalcCopyButton(text: uppercase ?? ''),
          children: <Widget>[
            SelectableText(
              uppercase ?? '填写有效金额后显示大写',
              style: theme.textTheme.titleLarge?.copyWith(
                fontWeight: FontWeight.w700,
                color: theme.colorScheme.primary,
                height: 1.5,
              ),
            ),
          ],
        ),
        const CalcHint(
          '按常见财务口径书写：元后写「整」，有分无角时补「零」，'
          '例如 1005.05 写作「壹仟零伍元零伍分」。结果为文字转换，不替代票据审核。',
        ),
      ],
    );
  }
}
// #endregion
