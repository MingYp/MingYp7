// ─────────────────────────────────────────────────────────────
// 文件：lib/features/calc/calc_fields.dart
// 职责：计算工具共用的输入框与结果行小部件，统一数字键盘、标签和行距。
// 对外入口：CalcNumberField、CalcInfoRow、CalcHint。
// 取舍：只抽「长得一样、行为一样」的控件，不做通用表单引擎；
//       数字原文保留并显示校验提示，不通过过滤字符把错误输入变成另一个数。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import 'calc_input_domain.dart';

// #region 数字输入
/// 数字输入框：整数或小数，右侧可带单位后缀。
class CalcNumberField extends StatelessWidget {
  /// 允许页面附加业务错误；没有附加错误时使用共用十进制格式校验。
  const CalcNumberField({
    super.key,
    required this.controller,
    required this.label,
    this.suffix,
    this.helper,
    this.onChanged,
    this.errorText,
  });

  /// 由调用方持有并在销毁时释放。
  final TextEditingController controller;

  /// 输入项名称，例如「贷款金额」。
  final String label;

  /// 单位后缀，例如「元」「%」「年」。
  final String? suffix;

  /// 名称下方的一句说明，可省略。
  final String? helper;

  /// 文本变化回调；页面用它触发重算。
  final ValueChanged<String>? onChanged;

  /// 页面使用同一解析结果传入范围错误，输入框和结果区不会各算一套口径。
  final String? errorText;

  /// 使用带正负号的数字键盘，并在原文旁指出错误以便用户修改。
  @override
  Widget build(BuildContext context) {
    return TextField(
      controller: controller,
      // 键盘只是输入建议；粘贴的原文仍由纯解析器校验，不自动删掉单位或字母。
      keyboardType: const TextInputType.numberWithOptions(
        decimal: true,
        signed: true,
      ),
      onChanged: onChanged,
      decoration: InputDecoration(
        labelText: label,
        helperText: helper,
        errorText: errorText ?? parseCalcNumber(controller.text).error,
        errorMaxLines: 2,
        suffixText: suffix,
        border: const OutlineInputBorder(),
        isDense: true,
      ),
    );
  }
}
// #endregion

// #region 结果展示
/// 一行结果：左侧名称，右侧数值；数值加粗以便扫读。
class CalcInfoRow extends StatelessWidget {
  const CalcInfoRow({
    super.key,
    required this.label,
    required this.value,
    this.emphasize = false,
  });

  /// 结果名称。
  final String label;

  /// 已格式化的数值文本。
  final String value;

  /// 主要结果（如月供）用更大字号强调。
  final bool emphasize;

  /// 结果行：左侧灰色名称、右侧加粗数值，emphasize 时加粗放大。
  ///
  /// 数值用等宽对齐右缘，多行结果上下对齐便于扫读。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Expanded(
            child: Text(
              label,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
          const SizedBox(width: 12),
          // 长税率说明与金额最多占六成行宽并可换行，大字号不会挤出屏幕。
          Flexible(
            flex: 2,
            child: SelectableText(
              value,
              textAlign: TextAlign.right,
              style: emphasize
                  ? theme.textTheme.titleLarge?.copyWith(
                      fontWeight: FontWeight.w700,
                      color: theme.colorScheme.primary,
                    )
                  : theme.textTheme.bodyMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 小字提示：用于口径说明与「估算值」这类必须让用户看到的限制。
class CalcHint extends StatelessWidget {
  const CalcHint(this.text, {super.key});

  /// 提示正文。
  final String text;

  /// 小字提示：口径说明与「估算值」这类必须让用户看到的限制。
  ///
  /// 用次要文字色而不是警告色：它是说明不是错误，不该吓到用户。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Text(
        text,
        style: theme.textTheme.bodySmall?.copyWith(
          color: theme.colorScheme.onSurfaceVariant,
        ),
      ),
    );
  }
}
// #endregion
