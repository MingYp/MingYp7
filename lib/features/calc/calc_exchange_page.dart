// ─────────────────────────────────────────────────────────────
// 文件：lib/features/calc/calc_exchange_page.dart
// 职责：离线汇率换算页：用户自填汇率、任选两种货币换算，并把汇率保存到本机。
// 对外入口：CalcExchangePage。
// 取舍：不联网取汇率，默认值只是示例；每个外币单独一个输入框，改动后立即参与换算，
//       点「保存汇率」才写入 calc.db，失败时保留输入并提示原因。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import 'calc_exchange_domain.dart';
import 'calc_expression.dart';
import 'calc_extras_repository.dart';
import 'calc_fields.dart';
import 'calc_input_domain.dart';
import 'calc_tool_scaffold.dart';

// #region 页面
/// 离线汇率换算页。
class CalcExchangePage extends StatefulWidget {
  /// 构造：页面无外部参数，汇率与选择由本页状态持有。
  const CalcExchangePage({super.key});

  /// 创建汇率换算状态，先用默认示例汇率占位，再异步读取本机保存值。
  @override
  State<CalcExchangePage> createState() => _CalcExchangePageState();
}

/// 汇率换算页的状态：金额、两种货币、汇率文本输入与加载/保存状态。
class _CalcExchangePageState extends State<CalcExchangePage> {
  final TextEditingController _amount = TextEditingController(text: '100');
  String _fromCode = 'USD';
  String _toCode = 'CNY';
  // 当前参与换算的汇率表，只保存通过校验的正数；文本输入另有控制器保存原文。
  Map<String, double> _rates = <String, double>{
    // 用默认清单初始化每种货币的示例汇率，首屏立即可用。
    for (final CurrencySpec currency in defaultCurrencies)
      currency.code: currency.defaultRate,
  };
  // 每个非人民币货币一个控制器：直接由用户修改，不通过中间对话框。
  final Map<String, TextEditingController> _rateControllers =
      <String, TextEditingController>{
        // 每种非人民币货币配一个独立控制器，人民币固定为 1 不需要输入框。
        for (final CurrencySpec currency in defaultCurrencies)
          // 跳过人民币，避免生成一个永远不能改的汇率输入框。
          if (currency.code != 'CNY')
            currency.code: TextEditingController(
              text: _trimNumber(currency.defaultRate),
            ),
      };
  bool _loading = true;
  bool _saving = false;

  /// 把默认汇率写成紧凑数字文本；去掉多余的尾零，输入框更干净。
  static String _trimNumber(double value) {
    // 整数直接显示整数，避免「7.0」这类不必要的尾零干扰阅读。
    if (value == value.roundToDouble()) return value.toStringAsFixed(0);
    String text = value.toString();
    // 极小的汇率可能被 toString 写成科学计数法，此时保留原样交给解析器处理。
    if (text.contains('e') || text.contains('E')) return text;
    // 循环去掉尾零，同时保留至少一位小数前的数字。
    while (text.contains('.') && (text.endsWith('0') || text.endsWith('.'))) {
      text = text.substring(0, text.length - 1);
    }
    return text;
  }

  /// 页面创建后读取本机保存的汇率；失败时保留默认示例并提示，不阻塞使用。
  @override
  void initState() {
    super.initState();
    _loadRates();
  }

  /// 释放金额与各汇率输入控制器；它们由本 State 创建，必须自己释放。
  @override
  void dispose() {
    _amount.dispose();
    // 逐个释放汇率输入控制器；它们由本 State 创建，不释放会泄漏内存。
    for (final TextEditingController controller in _rateControllers.values) {
      controller.dispose();
    }
    super.dispose();
  }

  /// 异步读取保存的汇率并回填输入框；读库失败不抛异常，继续用默认值换算。
  Future<void> _loadRates() async {
    // 读库失败时保留默认示例汇率，不阻止用户继续使用离线换算。
    try {
      final Map<String, double> saved = await CalcExtrasRepository.readExchangeRates();
      // 读取期间页面可能已关闭，此时不再更新已释放的 State。
      if (!mounted) return;
      // 读取成功才回填输入框，并结束加载状态让用户知道看到的是本机值。
      setState(() {
        _rates = saved;
        // 遍历默认清单回填输入框，清单以外的保存值不会被展示或使用。
        for (final CurrencySpec currency in defaultCurrencies) {
          final TextEditingController? controller = _rateControllers[currency.code];
          // 人民币固定为 1 且不提供输入框，只回填其他货币。
          if (controller != null) {
            controller.text = _trimNumber(saved[currency.code] ?? currency.defaultRate);
          }
        }
        _loading = false;
      });
    } catch (_) {
      // 数据库暂不可用时不阻止离线换算，保留默认示例并结束加载提示。
      if (!mounted) return;
      // 结束加载状态，页面仍可用默认示例汇率继续换算。
      setState(() => _loading = false);
    }
  }

  /// 用户改动某个汇率文本时更新参与换算的数值；非法输入不覆盖上一次有效值。
  void _onRateChanged(String code, String text) {
    final CalcNumberInput input = parseCalcNumber(
      text,
      min: 0.000000001,
      max: 1000000,
    );
    // 只有校验通过的原文才进入换算表；错误提示由输入框自己展示。
    if (input.error == null) {
      setState(() => _rates[code] = input.value!);
    // 原文非法时仍刷新界面，让输入框的错误提示立刻出现。
    } else {
      // 不覆盖上一次有效汇率，只刷新界面显示错误提示。
      setState(() {});
    }
  }

  /// 校验全部汇率并保存到本机；有错误时指出具体货币，不保存半份汇率表。
  Future<void> _saveRates() async {
    final Map<String, double> collected = <String, double>{'CNY': 1};
    // 逐个核对输入框：任何一项非法都中止保存，保留用户当前文本方便修改。
    for (final CurrencySpec currency in defaultCurrencies) {
      // 人民币汇率按定义固定为 1，不读取输入框。
      if (currency.code == 'CNY') continue;
      final TextEditingController? controller = _rateControllers[currency.code];
      final CalcNumberInput input = parseCalcNumber(
        controller?.text ?? '',
        min: 0.000000001,
        max: 1000000,
      );
      // 发现非法汇率立即提示具体货币与原因，不写入部分数据。
      if (input.error != null) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('${currency.name}（${currency.code}）汇率无效：${input.error}')),
        );
        return;
      }
      collected[currency.code] = input.value!;
    }
    // 标记正在保存，防止重复点击触发多次写入。
    setState(() => _saving = true);
    // 写入失败要恢复按钮并保留用户输入，因此单独捕获并提示。
    try {
      await CalcExtrasRepository.writeExchangeRates(collected);
      // 写入期间页面可能已关闭，此时不再使用失效的 context 或 State。
      if (!mounted) return;
      // 保存成功后用规范化后的汇率刷新换算表，并提示用户已落盘。
      setState(() {
        _rates = normalizeRates(collected);
        _saving = false;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('汇率已保存到本机，离线可用')),
      );
    } catch (_) {
      // 写入失败时恢复按钮并保留输入，提示用户稍后重试。
      if (!mounted) return;
      // 恢复保存按钮可用状态，用户修正后可以再次点击保存。
      setState(() => _saving = false);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('汇率保存失败，请稍后重试')),
      );
    }
  }

  /// 按当前汇率算出「1 单位来源货币等于多少目标货币」，用于结果下方说明。
  double? _unitRate() => convertCurrency(
    amount: 1,
    fromCode: _fromCode,
    toCode: _toCode,
    ratesToCny: _rates,
  );

  /// 页面布局：换算卡片 + 可编辑汇率表 + 保存按钮。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final CalcNumberInput amount = parseCalcNumber(_amount.text, min: 0);
    final double? converted = amount.error == null
        ? convertCurrency(
            amount: amount.value!,
            fromCode: _fromCode,
            toCode: _toCode,
            ratesToCny: _rates,
          )
        : null;
    final double? unitRate = _unitRate();
    return CalcToolScaffold(
      title: '汇率换算',
      children: <Widget>[
        CalcSectionCard(
          title: '换算',
          children: <Widget>[
            CalcNumberField(
              controller: _amount,
              label: '金额',
              errorText: amount.error,
              onChanged: (_) => setState(() {}), // 输入变化后立即刷新结果
            ),
            const SizedBox(height: 12),
            Row(
              children: <Widget>[
                Expanded(
                  child: _currencyPicker(
                    label: '从',
                    value: _fromCode,
                    onChanged: (String code) => setState(() => _fromCode = code), // 选择来源货币后刷新换算结果
                  ),
                ),
                IconButton(
                  tooltip: '交换两种货币（金额不变）',
                  onPressed: () {
                    // 两个代码在同一次刷新内互换，不出现中间两端相同的暂态。
                    setState(() {
                      final String previous = _fromCode;
                      _fromCode = _toCode;
                      _toCode = previous;
                    });
                  },
                  icon: const Icon(Icons.swap_horiz),
                ),
                Expanded(
                  child: _currencyPicker(
                    label: '到',
                    value: _toCode,
                    onChanged: (String code) => setState(() => _toCode = code), // 选择目标货币后刷新换算结果
                  ),
                ),
              ],
            ),
            const Divider(height: 28),
            SelectableText(
              converted == null ? '填写有效金额后显示结果' : '${formatCalcNumber(converted)} $_toCode',
              textAlign: TextAlign.center,
              style: theme.textTheme.headlineSmall?.copyWith(
                fontWeight: FontWeight.w700,
                color: theme.colorScheme.primary,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              unitRate == null
                  ? '汇率无效，无法换算'
                  : '1 $_fromCode = ${formatCalcNumber(unitRate)} $_toCode',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
        CalcSectionCard(
          title: '汇率设置（1 外币 = 多少人民币）',
          children: <Widget>[
            // 读取本机汇率期间给出轻量进度提示，不阻塞用户先看页面。
            if (_loading) const LinearProgressIndicator(),
            // 每种非人民币货币一行：左侧代码与中文名，右侧可编辑汇率。
            for (final CurrencySpec currency in defaultCurrencies)
              // 人民币固定为 1，跳过这一行不显示输入框。
              if (currency.code != 'CNY')
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  child: Row(
                    children: <Widget>[
                      SizedBox(
                        width: 130,
                        child: Text('${currency.code} ${currency.name}'),
                      ),
                      Expanded(
                        child: TextField(
                          controller: _rateControllers[currency.code],
                          keyboardType: const TextInputType.numberWithOptions(
                            decimal: true,
                          ),
                          onChanged: (String text) => _onRateChanged(currency.code, text),
                          decoration: const InputDecoration(
                            isDense: true,
                            border: OutlineInputBorder(),
                            suffixText: 'CNY',
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
            const SizedBox(height: 12),
            FilledButton.icon(
              // 保存中禁用按钮，避免重复写入同一份汇率表。
              onPressed: _saving ? null : _saveRates,
              icon: _saving
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.save_outlined),
              label: Text(_saving ? '保存中…' : '保存汇率到本机'),
            ),
          ],
        ),
        const CalcHint(
          '默认汇率为示例值，不是实时行情，请按银行或实际成交价修改后点「保存汇率到本机」。'
          '人民币固定为 1；换算结果为 金额 × 来源汇率 ÷ 目标汇率，全程离线。',
        ),
      ],
    );
  }

  /// 货币下拉选择器：显示代码与中文名，选中后回调对应代码。
  Widget _currencyPicker({
    required String label,
    required String value,
    required ValueChanged<String> onChanged,
  }) {
    return InputDecorator(
      decoration: InputDecoration(
        labelText: label,
        border: const OutlineInputBorder(),
        isDense: true,
      ),
      child: DropdownButtonHideUnderline(
        child: DropdownButton<String>(
          isExpanded: true,
          value: value,
          items: <DropdownMenuItem<String>>[
            // 下拉项与默认清单同序，包含人民币与所有示例外币。
            for (final CurrencySpec currency in defaultCurrencies)
              DropdownMenuItem<String>(
                value: currency.code,
                child: Text('${currency.code} ${currency.name}'),
              ),
          ],
          onChanged: (String? next) {
            // 下拉框清空回调传入 null，保持原货币不变。
            if (next != null) onChanged(next);
          },
        ),
      ),
    );
  }
}
// #endregion
