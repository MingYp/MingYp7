// ─────────────────────────────────────────────────────────────
// 文件：lib/features/calc/calc_bits_page.dart
// 职责：位运算工具页：输入两个 64 位无符号整数与移位位数，展示六种运算结果。
// 对外入口：CalcBitsPage。
// 取舍：操作数输入支持 0x 十六进制，结果同时给出十/十六/二进制便于核对；
//       任一输入无效时不显示旧结果，避免把上一次的数值当成这一次的答案。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'calc_bits_domain.dart';
import 'calc_fields.dart';
import 'calc_tool_scaffold.dart';

// #region 页面
/// 位运算工具页。
class CalcBitsPage extends StatefulWidget {
  /// 构造：页面无外部参数，两个操作数与移位位数由本页状态持有。
  const CalcBitsPage({super.key});

  /// 创建位运算状态，默认填入一组便于观察掩码效果的数字。
  @override
  State<CalcBitsPage> createState() => _CalcBitsPageState();
}

/// 位运算页的状态：A、B 两个操作数与移位位数的输入控制器。
class _CalcBitsPageState extends State<CalcBitsPage> {
  final TextEditingController _a = TextEditingController(text: '0xF0F0');
  final TextEditingController _b = TextEditingController(text: '0x0F0F');
  final TextEditingController _shift = TextEditingController(text: '4');

  /// 释放三个输入控制器；它们由本 State 创建，离开页面时必须自己释放。
  @override
  void dispose() {
    _a.dispose();
    _b.dispose();
    _shift.dispose();
    super.dispose();
  }

  /// 把一段等宽结果文本复制到剪贴板并给出提示，失败时不宣称成功。
  Future<void> _copy(String text) async {
    await Clipboard.setData(ClipboardData(text: text));
    // 异步写入期间页面可能已关闭，此时不再使用失效的 context。
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('已复制到剪贴板')),
    );
  }

  /// 页面布局：操作数输入 + 六种位运算结果。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final BigInt? a = parseBitOperand(_a.text);
    final BigInt? b = parseBitOperand(_b.text);
    final int? shift = parseBitShift(_shift.text);
    // 三个输入都有效才计算；任一为空或越界时整块结果不显示。
    final BitOpsResult? result = a != null && b != null && shift != null
        ? computeBitOps(a: a, b: b, shift: shift)
        : null;
    return CalcToolScaffold(
      title: '位运算',
      children: <Widget>[
        CalcSectionCard(
          title: '输入（64 位无符号整数）',
          children: <Widget>[
            TextField(
              controller: _a,
              onChanged: (_) => setState(() {}), // 输入变化后立即刷新结果
              style: const TextStyle(fontFamily: 'monospace'),
              decoration: InputDecoration(
                labelText: 'A',
                helperText: '十进制或 0x 十六进制，可用下划线分隔',
                errorText: a == null ? '请输入 0～2^64−1 的整数' : null,
                errorMaxLines: 2,
                border: const OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _b,
              onChanged: (_) => setState(() {}), // 输入变化后立即刷新结果
              style: const TextStyle(fontFamily: 'monospace'),
              decoration: InputDecoration(
                labelText: 'B',
                helperText: '十进制或 0x 十六进制，可用下划线分隔',
                errorText: b == null ? '请输入 0～2^64−1 的整数' : null,
                errorMaxLines: 2,
                border: const OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            CalcNumberField(
              controller: _shift,
              label: '移位位数',
              suffix: '位',
              errorText: shift == null ? '请输入 0～63 的整数' : null,
              helper: 'A 左移与右移都使用这个位数',
              onChanged: (_) => setState(() {}), // 输入变化后立即刷新结果
            ),
          ],
        ),
        CalcSectionCard(
          title: '运算结果',
          children: <Widget>[
            // 输入无效时明确提示，不保留上一次的有效结果造成误解。
            if (result == null)
              const Text('请填写有效的 A、B 与移位位数后查看结果。')
            else
              // 六种运算逐个展示：名称、十进制、十六进制、二进制各一行。
              for (final (String label, BitValue value) in result.entries) ...<Widget>[
                Row(
                  children: <Widget>[
                    Expanded(
                      child: Text(label, style: theme.textTheme.titleSmall),
                    ),
                    IconButton(
                      tooltip: '复制十进制结果',
                      visualDensity: VisualDensity.compact,
                      onPressed: () => _copy(value.decimal),
                      icon: const Icon(Icons.copy, size: 16),
                    ),
                  ],
                ),
                SelectableText(
                  '十进制    ${value.decimal}',
                  style: const TextStyle(fontFamily: 'monospace'),
                ),
                SelectableText(
                  '十六进制  ${value.hexadecimal}',
                  style: const TextStyle(fontFamily: 'monospace'),
                ),
                SelectableText(
                  '二进制    ${value.binary}',
                  style: const TextStyle(fontFamily: 'monospace'),
                ),
                const Divider(height: 20),
              ],
          ],
        ),
        const CalcHint(
          '全部运算按 64 位无符号整数进行：结果对 2^64 取模，左移溢出的高位丢弃；'
          '取反是 64 位按位取反；右移为逻辑右移（高位补 0）。'
          '输入范围 0～18446744073709551615（2^64−1），移位位数 0～63。',
        ),
      ],
    );
  }
}
// #endregion
