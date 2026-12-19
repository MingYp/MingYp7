// ─────────────────────────────────────────────────────────────
// 文件：lib/features/calc/calc_base_page.dart
// 职责：进制转换工具页：选择输入进制并同时展示四种进制结果。
// 对外入口：CalcBasePage。
// 取舍：输入框保留用户原文，只在纯函数里校验，避免输入过程中被自动改写；
//       每种结果单独提供复制按钮，长二进制串也能整段拿走。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'calc_base_domain.dart';
import 'calc_fields.dart';
import 'calc_tool_scaffold.dart';

// #region 页面
/// 进制转换工具页。
class CalcBasePage extends StatefulWidget {
  /// 构造：页面无外部参数，输入进制与数字由本页状态持有。
  const CalcBasePage({super.key});

  /// 创建进制转换状态，默认按十进制输入。
  @override
  State<CalcBasePage> createState() => _CalcBasePageState();
}

/// 进制转换页的状态：输入进制与待转换原文。
class _CalcBasePageState extends State<CalcBasePage> {
  final TextEditingController _input = TextEditingController(text: '255');
  int _fromBase = 10;

  /// 释放输入控制器；它由本 State 创建，离开页面时必须自己释放。
  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  /// 把一段结果写入剪贴板；失败时不提示成功，避免用户误以为已复制。
  Future<void> _copy(String text) async {
    await Clipboard.setData(ClipboardData(text: text));
    // 异步写入期间页面可能已关闭，此时不再使用失效的 context。
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('已复制到剪贴板')),
    );
  }

  /// 进制切换：只改解析进制，不自动改写输入原文，便于用户对照检查。
  void _selectBase(int base) {
    // 同一进制重复点击不需要刷新，直接忽略可减少无意义的界面重建。
    if (base == _fromBase) return;
    // 切换解析进制后刷新结果，输入原文保持不变便于对照。
    setState(() => _fromBase = base);
  }

  /// 页面布局：进制选择 + 数字输入 + 四种进制结果。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final BaseConversionResult result = convertBaseNumber(_input.text, _fromBase);
    // 结果行按固定顺序展示，四种进制都来自同一次解析，不会彼此矛盾。
    final List<(String, String)> rows = <(String, String)>[
      ('二进制', result.binary ?? ''),
      ('八进制', result.octal ?? ''),
      ('十进制', result.decimal ?? ''),
      ('十六进制', result.hexadecimal ?? ''),
    ];
    return CalcToolScaffold(
      title: '进制转换',
      children: <Widget>[
        CalcSectionCard(
          title: '输入',
          children: <Widget>[
            Wrap(
              spacing: 8,
              children: <Widget>[
                // 四个进制用 ChoiceChip 平铺，窄屏自动换行，不必点下拉菜单。
                for (final (int base, String label) in <(int, String)>[
                  (2, '二进制'),
                  (8, '八进制'),
                  (10, '十进制'),
                  (16, '十六进制'),
                ])
                  ChoiceChip(
                    label: Text('$label（$base）'),
                    selected: _fromBase == base,
                    onSelected: (_) => _selectBase(base),
                  ),
              ],
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _input,
              onChanged: (_) => setState(() {}), // 输入变化后立即刷新结果
              style: const TextStyle(fontFamily: 'monospace'),
              decoration: InputDecoration(
                labelText: '$_fromBase 进制整数',
                helperText: '支持正负号与 0b/0o/0x 前缀；可用下划线分隔便于阅读',
                errorText: result.error,
                errorMaxLines: 2,
                border: const OutlineInputBorder(),
              ),
            ),
          ],
        ),
        CalcSectionCard(
          title: '转换结果',
          children: <Widget>[
            // 输入无效时整区给出提示，不保留上一次的有效数字造成误解。
            if (result.error != null)
              const Text('修正输入后显示转换结果。')
            else
              // 每种进制一行：名称、可选中文本、单独的复制按钮。
              for (final (String label, String value) in rows)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      SizedBox(
                        width: 72,
                        child: Padding(
                          padding: const EdgeInsets.only(top: 4),
                          child: Text(
                            label,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                      ),
                      Expanded(
                        child: SelectableText(
                          value,
                          style: theme.textTheme.bodyMedium?.copyWith(
                            fontFamily: 'monospace',
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      IconButton(
                        tooltip: '复制$label结果',
                        visualDensity: VisualDensity.compact,
                        onPressed: () => _copy(value),
                        icon: const Icon(Icons.copy, size: 18),
                      ),
                    ],
                  ),
                ),
          ],
        ),
        const CalcHint('使用 BigInt 精确转换，不受 64 位整数范围限制；整数最长 256 位。'),
      ],
    );
  }
}
// #endregion
