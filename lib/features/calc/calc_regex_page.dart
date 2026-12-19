// ─────────────────────────────────────────────────────────────
// 文件：lib/features/calc/calc_regex_page.dart
// 职责：正则测试工具页：输入表达式与文本，显示匹配数量、位置、文本与分组。
// 对外入口：CalcRegexPage。
// 取舍：三个常用选项（忽略大小写、多行、点匹配换行）直接做开关，不提供完整标志位语法；
//       每次修改表达式、文本或选项都实时重新匹配，匹配数超上限时明确提示截断。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import 'calc_regex_domain.dart';
import 'calc_fields.dart';
import 'calc_tool_scaffold.dart';

// #region 页面
/// 正则测试工具页。
class CalcRegexPage extends StatefulWidget {
  /// 构造：页面无外部参数，表达式、文本与选项由本页状态持有。
  const CalcRegexPage({super.key});

  /// 创建正则测试状态，默认填入一个能匹配邮箱的示例表达式。
  @override
  State<CalcRegexPage> createState() => _CalcRegexPageState();
}

/// 正则测试页的状态：表达式、测试文本与三个匹配选项。
class _CalcRegexPageState extends State<CalcRegexPage> {
  final TextEditingController _pattern = TextEditingController(
    text: r'[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}',
  );
  final TextEditingController _text = TextEditingController(
    text: '联系邮箱：alice@example.com，订单号 123456，备用 bob@test.org',
  );
  bool _ignoreCase = false;
  bool _multiLine = false;
  bool _dotAll = false;

  /// 释放表达式与文本控制器；它们由本 State 创建，离开页面时必须自己释放。
  @override
  void dispose() {
    _pattern.dispose();
    _text.dispose();
    super.dispose();
  }

  /// 页面布局：表达式与选项卡片 + 测试文本卡片 + 匹配结果卡片。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final RegexTestResult result = testRegex(
      pattern: _pattern.text,
      text: _text.text,
      caseSensitive: !_ignoreCase,
      multiLine: _multiLine,
      dotAll: _dotAll,
    );
    return CalcToolScaffold(
      title: '正则测试',
      children: <Widget>[
        CalcSectionCard(
          title: '表达式与选项',
          children: <Widget>[
            TextField(
              controller: _pattern,
              style: const TextStyle(fontFamily: 'monospace'),
              onChanged: (_) => setState(() {}), // 输入变化后立即刷新结果
              decoration: const InputDecoration(
                labelText: '正则表达式',
                helperText: '使用 Dart RegExp 语法，例如 \\d+ 或 [a-z]+@[a-z]+\\.com',
                border: OutlineInputBorder(),
              ),
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('忽略大小写'),
              subtitle: const Text('关闭时 A 与 a 视为不同字符'),
              // 开关只影响本次匹配的 RegExp 参数，不保存到任何位置。
              value: _ignoreCase,
              onChanged: (bool value) => setState(() => _ignoreCase = value), // 切换忽略大小写后重新匹配
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('多行模式'),
              subtitle: const Text('^ 与 \$ 分别匹配每一行的开头和结尾'),
              // 多行模式适合逐行检查日志或文本清单。
              value: _multiLine,
              onChanged: (bool value) => setState(() => _multiLine = value), // 切换多行模式后重新匹配
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('点匹配换行'),
              subtitle: const Text('. 也匹配换行符（默认不匹配）'),
              // 开启后 .* 可以跨行，匹配范围会变大，需要用户明确选择。
              value: _dotAll,
              onChanged: (bool value) => setState(() => _dotAll = value), // 切换点匹配换行后重新匹配
            ),
          ],
        ),
        CalcSectionCard(
          title: '测试文本',
          children: <Widget>[
            TextField(
              controller: _text,
              maxLines: 8,
              minLines: 4,
              style: const TextStyle(fontFamily: 'monospace'),
              onChanged: (_) => setState(() {}), // 输入变化后立即刷新结果
              decoration: const InputDecoration(
                labelText: '在这里输入或粘贴要匹配的文字',
                alignLabelWithHint: true,
                helperText: '最多 50000 个字符',
                border: OutlineInputBorder(),
              ),
            ),
          ],
        ),
        CalcSectionCard(
          title: '匹配结果',
          children: <Widget>[
            // 表达式不合法时用错误色说明原因，不展示上一次的匹配结果。
            if (result.error != null)
              Text(
                result.error!,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.error,
                ),
              )
            else ...<Widget>[
              Text(
                result.matches.isEmpty
                    ? '没有找到匹配'
                    : '共找到 ${result.matches.length} 处匹配${result.truncated ? '（已达到 200 条上限，只展示前 200 条）' : ''}',
                style: theme.textTheme.titleSmall,
              ),
              const SizedBox(height: 8),
              // 逐条展示：序号、起止位置、匹配文本，以及可选的捕获分组。
              for (int index = 0; index < result.matches.length; index++)
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: <Widget>[
                      Text(
                        '第 ${index + 1} 处 · 位置 ${result.matches[index].start}～${result.matches[index].end}',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                      SelectableText(
                        result.matches[index].text.isEmpty
                            ? '（空匹配，匹配位置为 ${result.matches[index].start}）'
                            : result.matches[index].text,
                        style: const TextStyle(
                          fontFamily: 'monospace',
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      // 只有表达式带捕获分组时才列出分组内容，避免每条都多占一行。
                      for (int group = 0; group < result.matches[index].groups.length; group++)
                        Text(
                          '分组 ${group + 1}：${result.matches[index].groups[group] ?? '（未参与匹配）'}',
                          style: const TextStyle(fontFamily: 'monospace'),
                        ),
                    ],
                  ),
                ),
            ],
          ],
        ),
        const CalcHint(
          '使用 Dart 正则语法（与 JavaScript 接近）：\\d 数字、\\w 单词字符、'
          '^ 行首、\$ 行尾、* + ? 量词、(...) 捕获分组。最多展示前 200 条匹配，'
          '测试文本最多 50000 字符；复杂表达式可能很慢，建议先用小段文字测试。',
        ),
      ],
    );
  }
}
// #endregion
