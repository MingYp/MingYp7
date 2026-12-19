// ─────────────────────────────────────────────────────────────
// 文件：lib/features/calc/calc_char_page.dart
// 职责：字符编码查询页：字符 → 码点/UTF-8 字节，码点 → 字符，UTF-8 字节 → 字符。
// 对外入口：CalcCharPage。
// 取舍：三个方向共用一页但各自独立输入、独立报错，用户无需来回切换模式；
//       全部结果实时计算，空输入或无效输入不保留旧结果。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import 'calc_char_domain.dart';
import 'calc_fields.dart';
import 'calc_tool_scaffold.dart';

// #region 页面
/// 字符编码查询工具页。
class CalcCharPage extends StatefulWidget {
  /// 构造：页面无外部参数，三个方向的输入由本页状态持有。
  const CalcCharPage({super.key});

  /// 创建字符编码状态，默认填入「中」与对应的码点、UTF-8 字节。
  @override
  State<CalcCharPage> createState() => _CalcCharPageState();
}

/// 字符编码页的状态：字符、码点与 UTF-8 字节三段输入。
class _CalcCharPageState extends State<CalcCharPage> {
  final TextEditingController _character = TextEditingController(text: '中');
  final TextEditingController _codePoint = TextEditingController(text: '4E2D');
  final TextEditingController _utf8Hex = TextEditingController(text: 'E4 B8 AD');

  /// 释放三个输入控制器；它们由本 State 创建，离开页面时必须自己释放。
  @override
  void dispose() {
    _character.dispose();
    _codePoint.dispose();
    _utf8Hex.dispose();
    super.dispose();
  }

  /// 页面布局：字符 → 编码、码点 → 字符、UTF-8 字节 → 字符三张卡片。
  @override
  Widget build(BuildContext context) {
    final CharEncodingInfo? info = describeFirstCharacter(_character.text);
    final int? codePoint = parseCodePointInput(_codePoint.text);
    final String? decoded = decodeUtf8Hex(_utf8Hex.text);
    return CalcToolScaffold(
      title: '字符编码查询',
      children: <Widget>[
        CalcSectionCard(
          title: '字符 → ASCII / Unicode / UTF-8',
          children: <Widget>[
            TextField(
              controller: _character,
              onChanged: (_) => setState(() {}), // 输入变化后立即刷新结果
              decoration: const InputDecoration(
                labelText: '输入字符（只取第一个）',
                helperText: '可输入汉字、字母、emoji 等任意 Unicode 字符',
                border: OutlineInputBorder(),
              ),
            ),
            const Divider(height: 28),
            // 空输入时不显示旧字符的编码，避免复制到错误结果。
            if (info == null)
              const Text('请输入至少一个字符。')
            else ...<Widget>[
              CalcInfoRow(label: '字符', value: info.character),
              CalcInfoRow(label: 'Unicode 码点', value: formatCodePoint(info.codePoint), emphasize: true),
              CalcInfoRow(label: '十进制码点', value: info.codePoint.toString()),
              CalcInfoRow(label: 'UTF-8 字节', value: formatUtf8Hex(info.utf8Bytes)),
              CalcInfoRow(label: 'UTF-8 字节数', value: '${info.utf8Bytes.length} 字节'),
              CalcInfoRow(
                label: 'ASCII',
                value: info.ascii == null ? '非 ASCII 字符' : info.ascii.toString(),
              ),
            ],
          ],
        ),
        CalcSectionCard(
          title: '码点 → 字符',
          children: <Widget>[
            TextField(
              controller: _codePoint,
              onChanged: (_) => setState(() {}), // 输入变化后立即刷新结果
              decoration: const InputDecoration(
                labelText: 'Unicode 码点',
                helperText: '支持 U+4E2D、0x4E2D、十六进制 4E2D 或十进制 20013',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            // 码点无效（格式错、超范围或代理项）时明确提示，不显示替换字符。
            if (codePoint == null)
              const Text('码点无效：请输入 0～0x10FFFF 之间的有效 Unicode 码点（不含代理项）。')
            else ...<Widget>[
              CalcInfoRow(
                label: '对应字符',
                value: String.fromCharCode(codePoint),
                emphasize: true,
              ),
              CalcInfoRow(
                label: 'UTF-8 字节',
                value: formatUtf8Hex(describeFirstCharacter(String.fromCharCode(codePoint))?.utf8Bytes ?? const <int>[]),
              ),
            ],
          ],
        ),
        CalcSectionCard(
          title: 'UTF-8 字节 → 字符',
          children: <Widget>[
            TextField(
              controller: _utf8Hex,
              onChanged: (_) => setState(() {}), // 输入变化后立即刷新结果
              decoration: const InputDecoration(
                labelText: 'UTF-8 十六进制字节',
                helperText: '空格分隔，例如 E4 B8 AD；也可粘贴 0xE4 0xB8 0xAD',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            // 字节串格式错误或不是合法 UTF-8 时提示，不展示乱码。
            if (decoded == null)
              const Text('无法解码：请检查是否为偶数个十六进制数字，且组成合法的 UTF-8 字节序列。')
            else ...<Widget>[
              CalcInfoRow(label: '解码结果', value: decoded, emphasize: true),
              CalcInfoRow(label: '字符个数', value: '${decoded.runes.length} 个'),
            ],
          ],
        ),
        const CalcHint(
          'UTF-8 汉字通常占 3 个字节，ASCII 字符占 1 个字节，emoji 等扩展字符占 4 个字节。'
          '查询按 Unicode 标量值进行；代理项码点（0xD800～0xDFFF）不能单独成字，已拒绝。',
        ),
      ],
    );
  }
}
// #endregion
