// ─────────────────────────────────────────────────────────────
// 文件：lib/features/calc/calc_json_page.dart
// 职责：JSON 格式化工具页：粘贴 JSON 实时排版或压缩，出错时显示行号与列号。
// 对外入口：CalcJsonPage。
// 取舍：输入即校验并实时输出，不另设「解析」按钮；输入很大时仍由 dart:convert 处理，
//       错误只给第一处语法错误的位置，方便用户改完再看下一处。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import 'calc_json_domain.dart';
import 'calc_fields.dart';
import 'calc_tool_scaffold.dart';

// #region 页面
/// JSON 格式化工具页。
class CalcJsonPage extends StatefulWidget {
  /// 构造：页面无外部参数，JSON 原文与排版方向由本页状态持有。
  const CalcJsonPage({super.key});

  /// 创建 JSON 工具状态，默认填入一段待排版的示例。
  @override
  State<CalcJsonPage> createState() => _CalcJsonPageState();
}

/// JSON 工具页的状态：JSON 输入控制器与是否格式化的开关。
class _CalcJsonPageState extends State<CalcJsonPage> {
  final TextEditingController _input = TextEditingController(
    text: '{"name":"MingYp","items":[1,2,3],"ok":true}',
  );
  bool _pretty = true;

  /// 释放 JSON 输入控制器；它由本 State 创建，离开页面时必须自己释放。
  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  /// 页面布局：输入与方向切换 + 输出或错误位置。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final JsonFormatResult result = transformJson(_input.text, pretty: _pretty);
    return CalcToolScaffold(
      title: 'JSON 格式化',
      children: <Widget>[
        CalcSectionCard(
          title: '输入 JSON',
          trailing: CalcCopyButton(text: result.formatted ?? ''),
          children: <Widget>[
            SegmentedButton<bool>(
              segments: const <ButtonSegment<bool>>[
                ButtonSegment<bool>(value: true, label: Text('格式化')),
                ButtonSegment<bool>(value: false, label: Text('压缩为一行')),
              ],
              selected: <bool>{_pretty},
              onSelectionChanged: (Set<bool> selected) {
                // 单选分段按钮只会给出一个值，取第一个即可。
                if (selected.isNotEmpty) setState(() => _pretty = selected.first);
              },
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _input,
              maxLines: 12,
              minLines: 5,
              style: const TextStyle(fontFamily: 'monospace'),
              onChanged: (_) => setState(() {}), // 输入变化后立即刷新结果
              decoration: const InputDecoration(
                labelText: '粘贴或输入 JSON',
                alignLabelWithHint: true,
                helperText: '实时校验；格式化缩进两个空格，压缩去掉所有多余空白',
                border: OutlineInputBorder(),
              ),
            ),
          ],
        ),
        CalcSectionCard(
          title: '结果',
          children: <Widget>[
            // 解析失败时用错误色显示原因与行列，不展示上一次的旧输出。
            if (result.formatted == null) ...<Widget>[
              Text(
                result.error ?? 'JSON 解析失败',
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.error,
                ),
              ),
              const SizedBox(height: 8),
              // 能定位到偏移时显示行列；dart:convert 通常都会提供偏移。
              if (result.line != null && result.column != null)
                Text(
                  '出错位置：第 ${result.line} 行，第 ${result.column} 列（从 1 开始计数）',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
            ] else
              SelectableText(
                result.formatted!,
                style: theme.textTheme.bodyMedium?.copyWith(
                  fontFamily: 'monospace',
                  height: 1.4,
                ),
              ),
          ],
        ),
        const CalcHint(
          '只做语法检查与排版，不校验业务字段；JSON 字符串、数字、布尔值按标准解析，'
          '重复键保留最后一个。错误信息中的英文来自 Dart 解析器，行列位置按原始输入计算。',
        ),
      ],
    );
  }
}
// #endregion
