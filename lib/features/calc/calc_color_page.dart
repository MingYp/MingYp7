// ─────────────────────────────────────────────────────────────
// 文件：lib/features/calc/calc_color_page.dart
// 职责：颜色转换工具页：HEX、RGB、HSL 三组输入互转，并显示实时色块预览。
// 对外入口：CalcColorPage。
// 取舍：三组输入都可以编辑；任意一组改动合法时更新色块并回填另外两组，
//       但不会覆盖用户正在输入的那一组，避免光标乱跳或半截输入被改掉。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import 'calc_color_domain.dart';
import 'calc_fields.dart';
import 'calc_input_domain.dart';
import 'calc_tool_scaffold.dart';

// #region 页面
/// 颜色转换工具页。
class CalcColorPage extends StatefulWidget {
  /// 构造：页面无外部参数，颜色与各组输入由本页状态持有。
  const CalcColorPage({super.key});

  /// 创建颜色转换状态，默认颜色为 #3F51B5。
  @override
  State<CalcColorPage> createState() => _CalcColorPageState();
}

/// 颜色转换页的状态：当前颜色与 HEX/RGB/HSL 三组输入控制器。
class _CalcColorPageState extends State<CalcColorPage> {
  // 初始颜色为靛蓝 #3F51B5，三组输入与它保持一致。
  static const RgbColor _initialColor = RgbColor(63, 81, 181);
  RgbColor _color = _initialColor;
  final TextEditingController _hex = TextEditingController(text: '#3F51B5');
  final TextEditingController _red = TextEditingController(text: '63');
  final TextEditingController _green = TextEditingController(text: '81');
  final TextEditingController _blue = TextEditingController(text: '181');
  late final TextEditingController _hue = TextEditingController(
    text: rgbToHsl(_initialColor).hue.toStringAsFixed(0),
  );
  late final TextEditingController _saturation = TextEditingController(
    text: rgbToHsl(_initialColor).saturation.toStringAsFixed(0),
  );
  late final TextEditingController _lightness = TextEditingController(
    text: rgbToHsl(_initialColor).lightness.toStringAsFixed(0),
  );

  /// 释放三组共七个输入控制器；它们由本 State 创建，必须自己释放。
  @override
  void dispose() {
    _hex.dispose();
    _red.dispose();
    _green.dispose();
    _blue.dispose();
    _hue.dispose();
    _saturation.dispose();
    _lightness.dispose();
    super.dispose();
  }

  /// 把当前颜色回填到除 [source] 之外的输入组；正在输入的一组保持用户原文。
  void _syncFromColor(String source) {
    final HslColor hsl = rgbToHsl(_color);
    // 只回填其他两组：例如编辑 HEX 时更新 RGB 与 HSL，不重写 HEX 原文。
    if (source != 'hex') _hex.text = _color.hex;
    // 用户正在改 RGB 时保留其原文，只在 HEX/HSL 变化时回填三个分量。
    if (source != 'rgb') {
      _red.text = _color.red.toString();
      _green.text = _color.green.toString();
      _blue.text = _color.blue.toString();
    }
    // 用户正在改 HSL 时保留其原文，避免把「240」这类半截角度改写掉。
    if (source != 'hsl') {
      _hue.text = hsl.hue.toStringAsFixed(0);
      _saturation.text = hsl.saturation.toStringAsFixed(0);
      _lightness.text = hsl.lightness.toStringAsFixed(0);
    }
  }

  /// HEX 输入变化：合法时更新颜色并同步其他组，非法时保留旧颜色并显示错误。
  void _onHexChanged(String text) {
    final RgbColor? parsed = parseHexColor(text);
    setState(() {
      // 只有完整合法的 HEX 才更新颜色，半截输入不改变色块。
      if (parsed != null) {
        _color = parsed;
        _syncFromColor('hex');
      }
    });
  }

  /// RGB 输入变化：三个分量都是 0～255 整数时才更新颜色并同步其他组。
  void _onRgbChanged() {
    final CalcNumberInput red = parseCalcNumber(_red.text, whole: true, min: 0, max: 255);
    final CalcNumberInput green = parseCalcNumber(_green.text, whole: true, min: 0, max: 255);
    final CalcNumberInput blue = parseCalcNumber(_blue.text, whole: true, min: 0, max: 255);
    setState(() {
      // 三项全部有效才更新颜色；有一项为空或越界时保留上一次有效颜色。
      if (red.error == null && green.error == null && blue.error == null) {
        _color = RgbColor(red.value!.toInt(), green.value!.toInt(), blue.value!.toInt());
        _syncFromColor('rgb');
      }
    });
  }

  /// HSL 输入变化：色相 0～360、饱和度与亮度 0～100 都合法时才更新颜色。
  void _onHslChanged() {
    final CalcNumberInput hue = parseCalcNumber(_hue.text, min: 0, max: 360);
    final CalcNumberInput saturation = parseCalcNumber(_saturation.text, min: 0, max: 100);
    final CalcNumberInput lightness = parseCalcNumber(_lightness.text, min: 0, max: 100);
    setState(() {
      // 三项全部有效才换算成 RGB；非法输入不覆盖当前颜色与预览。
      if (hue.error == null && saturation.error == null && lightness.error == null) {
        _color = hslToRgb(
          HslColor(hue.value!, saturation.value!, lightness.value!),
        );
        _syncFromColor('hsl');
      }
    });
  }

  /// 构建一个带标签与错误的紧凑输入框，供 RGB 与 HSL 分量复用。
  Widget _componentField({
    required TextEditingController controller,
    required String label,
    required String? error,
    required VoidCallback onChanged,
  }) {
    return Expanded(
      child: TextField(
        controller: controller,
        keyboardType: const TextInputType.numberWithOptions(decimal: true),
        onChanged: (_) => onChanged(),
        decoration: InputDecoration(
          labelText: label,
          errorText: error,
          errorMaxLines: 2,
          isDense: true,
          border: const OutlineInputBorder(),
        ),
      ),
    );
  }

  /// 页面布局：色块预览 + 结果 + HEX/RGB/HSL 三组输入。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final RgbColor? hexColor = parseHexColor(_hex.text);
    final CalcNumberInput red = parseCalcNumber(_red.text, whole: true, min: 0, max: 255);
    final CalcNumberInput green = parseCalcNumber(_green.text, whole: true, min: 0, max: 255);
    final CalcNumberInput blue = parseCalcNumber(_blue.text, whole: true, min: 0, max: 255);
    final CalcNumberInput hue = parseCalcNumber(_hue.text, min: 0, max: 360);
    final CalcNumberInput saturation = parseCalcNumber(_saturation.text, min: 0, max: 100);
    final CalcNumberInput lightness = parseCalcNumber(_lightness.text, min: 0, max: 100);
    final HslColor hsl = rgbToHsl(_color);
    return CalcToolScaffold(
      title: '颜色转换',
      children: <Widget>[
        Card(
          margin: const EdgeInsets.only(bottom: 12),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                // 色块只展示当前有效颜色，编辑中的非法输入不会改变它。
                Container(
                  height: 88,
                  decoration: BoxDecoration(
                    color: Color(0xFF000000 | _color.value),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: theme.colorScheme.outlineVariant),
                  ),
                ),
                const SizedBox(height: 12),
                CalcInfoRow(label: 'HEX', value: _color.hex, emphasize: true),
                CalcInfoRow(label: 'RGB', value: _color.rgbText),
                CalcInfoRow(label: 'HSL', value: hsl.text),
              ],
            ),
          ),
        ),
        CalcSectionCard(
          title: 'HEX 输入',
          trailing: CalcCopyButton(text: _color.hex),
          children: <Widget>[
            TextField(
              controller: _hex,
              onChanged: _onHexChanged,
              style: const TextStyle(fontFamily: 'monospace'),
              decoration: InputDecoration(
                labelText: '十六进制颜色',
                helperText: '支持 #RGB 与 #RRGGBB，例如 #3F51B5 或 #F0A',
                errorText: hexColor == null ? '请输入 3 位或 6 位十六进制颜色' : null,
                errorMaxLines: 2,
                border: const OutlineInputBorder(),
              ),
            ),
          ],
        ),
        CalcSectionCard(
          title: 'RGB 输入（0～255）',
          children: <Widget>[
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                _componentField(controller: _red, label: 'R', error: red.error, onChanged: _onRgbChanged),
                const SizedBox(width: 8),
                _componentField(controller: _green, label: 'G', error: green.error, onChanged: _onRgbChanged),
                const SizedBox(width: 8),
                _componentField(controller: _blue, label: 'B', error: blue.error, onChanged: _onRgbChanged),
              ],
            ),
          ],
        ),
        CalcSectionCard(
          title: 'HSL 输入',
          children: <Widget>[
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                _componentField(controller: _hue, label: 'H（0～360）', error: hue.error, onChanged: _onHslChanged),
                const SizedBox(width: 8),
                _componentField(controller: _saturation, label: 'S（%）', error: saturation.error, onChanged: _onHslChanged),
                const SizedBox(width: 8),
                _componentField(controller: _lightness, label: 'L（%）', error: lightness.error, onChanged: _onHslChanged),
              ],
            ),
          ],
        ),
        const CalcHint(
          '三组输入实时互转：改动 HEX、RGB 或 HSL 中任意一组，其他两组会自动回填。'
          'HSL 的 H 为 0～360 度，S/L 为 0～100 百分数；回填时按整数显示，'
          '因此来回转换可能有 ±1 的舍入差异。',
        ),
      ],
    );
  }
}
// #endregion
