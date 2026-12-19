// ─────────────────────────────────────────────────────────────
// 文件：lib/features/calc/calc_text_codec_page.dart
// 职责：文本编码转换页：Base64、URL 编码、HTML 实体三组编码与解码。
// 对外入口：CalcTextCodecPage。
// 取舍：三组工具共用同一个卡片组件，仅编码函数不同；每组独立保存输入与编码/解码方向，
//       切换方向不会清空输入，方便对照原文与结果。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import 'calc_text_codec_domain.dart';
import 'calc_fields.dart';
import 'calc_tool_scaffold.dart';

// #region 可复用编解码卡片
/// 一组编解码卡片：标题、方向切换、输入框与只读输出区。
class _CodecCard extends StatefulWidget {
  /// 构造：传入标题、示例文本、编码/解码函数与按钮文字。
  const _CodecCard({
    required this.title,
    required this.initialText,
    required this.encodeLabel,
    required this.decodeLabel,
    required this.encode,
    required this.decode,
  });

  /// 卡片标题，例如「Base64」。
  final String title;

  /// 首次打开时填入的示例文本。
  final String initialText;

  /// 编码方向的按钮文字。
  final String encodeLabel;

  /// 解码方向的按钮文字。
  final String decodeLabel;

  /// 编码方向使用的纯函数。
  final TextCodecResult Function(String) encode;

  /// 解码方向使用的纯函数。
  final TextCodecResult Function(String) decode;

  /// 创建卡片状态，输入控制器与方向由它持有。
  @override
  State<_CodecCard> createState() => _CodecCardState();
}

/// 一组编解码卡片的状态：输入原文与当前方向。
class _CodecCardState extends State<_CodecCard> {
  late final TextEditingController _input = TextEditingController(
    text: widget.initialText,
  );
  bool _encode = true;

  /// 释放输入控制器；它由本 State 创建，离开页面时必须自己释放。
  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  /// 构建卡片：方向切换 + 多行输入 + 结果文本 + 复制按钮。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    // 方向决定调用编码还是解码函数；原文始终保留，切换后可立即对照。
    final TextCodecResult result = _encode
        ? widget.encode(_input.text)
        : widget.decode(_input.text);
    return CalcSectionCard(
      title: widget.title,
      trailing: CalcCopyButton(text: result.output ?? ''),
      children: <Widget>[
        SegmentedButton<bool>(
          segments: <ButtonSegment<bool>>[
            ButtonSegment<bool>(value: true, label: Text(widget.encodeLabel)),
            ButtonSegment<bool>(value: false, label: Text(widget.decodeLabel)),
          ],
          selected: <bool>{_encode},
          onSelectionChanged: (Set<bool> selected) {
            // 单选分段按钮只会给出一个值，取第一个即可。
            if (selected.isNotEmpty) setState(() => _encode = selected.first);
          },
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _input,
          maxLines: 4,
          minLines: 2,
          onChanged: (_) => setState(() {}), // 输入变化后立即刷新结果
          decoration: InputDecoration(
            labelText: _encode ? '待编码文本' : '待解码文本',
            alignLabelWithHint: true,
            border: const OutlineInputBorder(),
          ),
        ),
        const SizedBox(height: 12),
        Text('结果', style: theme.textTheme.labelLarge),
        const SizedBox(height: 4),
        // 失败时用错误色说明原因；成功时用等宽字体展示，便于核对字符。
        SelectableText(
          result.output ?? result.error ?? '',
          style: theme.textTheme.bodyMedium?.copyWith(
            fontFamily: result.output == null ? null : 'monospace',
            color: result.output == null ? theme.colorScheme.error : null,
          ),
        ),
      ],
    );
  }
}
// #endregion

// #region 页面
/// 文本编码转换工具页。
class CalcTextCodecPage extends StatelessWidget {
  /// 构造：页面无状态参数，三组编解码各自在自己的卡片里保存输入。
  const CalcTextCodecPage({super.key});

  /// 页面布局：Base64、URL 编码、HTML 实体三张卡片从上到下排列。
  @override
  Widget build(BuildContext context) {
    return const CalcToolScaffold(
      title: '文本编码转换',
      children: <Widget>[
        _CodecCard(
          title: 'Base64（UTF-8）',
          initialText: '你好 MingYp',
          encodeLabel: '编码',
          decodeLabel: '解码',
          encode: encodeBase64Text,
          decode: decodeBase64Text,
        ),
        _CodecCard(
          title: 'URL 编码（组件口径）',
          initialText: '搜索 中文 & 空格',
          encodeLabel: '编码',
          decodeLabel: '解码',
          encode: encodeUrlText,
          decode: decodeUrlText,
        ),
        _CodecCard(
          title: 'HTML 实体',
          initialText: '<p>你好 & "世界"</p>',
          encodeLabel: '转义',
          decodeLabel: '还原',
          encode: encodeHtmlText,
          decode: decodeHtmlText,
        ),
        CalcHint(
          'Base64 按 UTF-8 文本编码，不是加密，任何人都能解码；'
          'URL 编码按查询参数组件口径，空格会编码为 %20；'
          'HTML 只还原常见命名实体与合法数字实体，不认识的实体原样保留。',
        ),
      ],
    );
  }
}
// #endregion
