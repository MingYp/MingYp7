// ─────────────────────────────────────────────────────────────
// 文件：lib/features/calc/calc_unit_view.dart
// 职责：换算分页——按分类选择原单位与目标单位，并列出同一数值在其他单位下的结果。
// 对外入口：CalcUnitView。
// 取舍：分类切换时把单位选择重置为前两个（多数是「米→毫米」这类常用组合），
//       避免残留上一个分类里并不存在的单位索引。
//       无效输入时不计算或保留旧数字，避免把清空、负号草稿误报成零的换算结果。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import 'calc_expression.dart';
import 'calc_fields.dart';
import 'calc_input_domain.dart';
import 'calc_unit_domain.dart';

// #region 页面
/// 单位换算分页。
class CalcUnitView extends StatefulWidget {
  /// 构造：单位换算分页不带业务参数，选择由本页自己持有。
  const CalcUnitView({super.key});

  /// 创建单位换算状态；数值与两个单位下标都活在下面那个 State 里。
  @override
  State<CalcUnitView> createState() => _CalcUnitViewState();
}

/// 单位换算分页的状态：分类、原单位、目标单位与待换算数值。
class _CalcUnitViewState extends State<CalcUnitView> {
  final TextEditingController _value = TextEditingController(text: '1');
  UnitCategory _category = UnitCategory.length;
  // 原单位与目标单位在分类列表中的下标。
  int _from = 0;
  int _to = 1;

  /// 释放数值输入控制器；它由本 State 创建，必须自己释放。
  @override
  void dispose() {
    _value.dispose();
    super.dispose();
  }

  // 切换分类：单位列表整体换掉，索引必须从 0 重新开始，否则会指向不存在的单位。
  void _selectCategory(UnitCategory category) {
    // 点击已选分类不重复刷新，避免无意义重建与索引重置。
    if (category == _category) return;
    // 切换分类后把两端单位重置为新分类的前两个，保证下标始终有效。
    setState(() {
      _category = category;
      _from = 0;
      _to = unitsOf(category).length > 1 ? 1 : 0;
    });
  }

  /// 交换两个单位但保留输入原数，明确按反方向重新换算，不擅自改写金额。
  void _swapUnits() {
    // 两个下标在同一次刷新内互换，不出现中间两端相同的暂态结果。
    setState(() {
      final int previous = _from;
      _from = _to;
      _to = previous;
    });
  }

  /// 单位换算布局：分类选择 + 数值输入 + 原/目标单位 + 换算结果。
  ///
  /// 分类切换时下标会重置（见 _selectCategory），所以这里每次都按当前分类
  /// 重新取单位列表，不会用到上一个分类留下的越界下标。
  @override
  Widget build(BuildContext context) {
    final List<UnitSpec> units = unitsOf(_category);
    final CalcNumberInput input = parseCalcNumber(_value.text);
    // 只有完整输入才执行换算；null 保持为待填写状态，不能退回零参与公式。
    final double? converted = input.error != null || units.isEmpty
        ? null
        : convertUnit(
            category: _category,
            from: _from,
            to: _to,
            value: input.value!,
          );

    return ListView(
      padding: const EdgeInsets.all(16),
      children: <Widget>[
        // 分类用可换行的小片，七个分类在一行放不下，Wrap 让它自然折行。
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: <Widget>[
            // 每个分类一个可选项；选中项由 _selectCategory 重置两个单位下标。
            for (final UnitCategory category in UnitCategory.values)
              ChoiceChip(
                label: Text(category.label),
                selected: category == _category,
                onSelected: (_) => _selectCategory(category),
              ),
          ],
        ),
        const SizedBox(height: 12),
        // 输入与换算卡片：数值 + 两个单位选择 + 结果。
        Card(
          margin: EdgeInsets.zero,
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                // 待换算数值：改动即重算（onChanged 触发 setState）。
                CalcNumberField(
                  controller: _value,
                  label: '数值',
                  onChanged: (_) => setState(() {}), // 输入变化后立即刷新结果
                ),
                const SizedBox(height: 12),
                // 原单位与目标单位并排：各占一半宽度。
                Row(
                  children: <Widget>[
                    Expanded(
                      // 「从」单位：下标 _from。
                      child: _unitPicker(
                        label: '从',
                        value: _from,
                        units: units,
                        onChanged: (int index) => setState(() => _from = index), // 改选原单位后刷新结果
                      ),
                    ),
                    IconButton(
                      tooltip: '交换两端单位（输入数值不变）',
                      onPressed: _swapUnits,
                      icon: const Icon(Icons.swap_horiz),
                    ),
                    Expanded(
                      // 「到」单位：下标 _to。
                      child: _unitPicker(
                        label: '到',
                        value: _to,
                        units: units,
                        onChanged: (int index) => setState(() => _to = index), // 改选目标单位后刷新结果
                      ),
                    ),
                  ],
                ),
                const Divider(height: 28),
                // 主结果用大字，换算后最常看的就是这一个数。
                SelectableText(
                  converted == null
                      ? '填写有效数值后显示结果'
                      : !converted.isFinite
                      ? '换算结果超出计算范围'
                      : formatCalcNumber(converted),
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.headlineMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                    color: Theme.of(context).colorScheme.primary,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  '${units[_from].label} → ${units[_to].label}',
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 12),
        // 其他单位一览：换算时常常要「顺便看看还有多少」，省得来回切下拉。
        // 输入有效才展示其他单位，避免结果列表沿用清空前的旧数值。
        if (input.error == null)
          Card(
            margin: EdgeInsets.zero,
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Text('其他单位', style: Theme.of(context).textTheme.titleMedium),
                  const SizedBox(height: 8),
                  // 只换算当前分类的单位，输入错误时整个结果区已被上层关闭。
                  for (int index = 0; index < units.length; index++)
                    // 原单位已在输入区显示，不重复列一条相同数值的结果。
                    if (index != _from)
                      CalcInfoRow(
                        label: units[index].label,
                        value: _conversionText(
                          convertUnit(
                            category: _category,
                            from: _from,
                            to: index,
                            value: input.value!,
                          ),
                        ),
                      ),
                ],
              ),
            ),
          ),
        const CalcHint(
          '存储按 1024 进制换算（与系统显示一致）；体积中的加仑为美制。'
          '温度按摄氏、华氏、开尔文三者互换。油耗中升/100公里与公里/升互为倒数，'
          '输入 0 会提示超范围；马赫按海平面标准声速，马力分公制与英制；'
          '数据速率按十进制千字节计。',
        ),
      ],
    );
  }

  /// 极端倍率可能使有限输入溢出，结果行也给明确原因而不是显示无穷。
  String _conversionText(double value) =>
      value.isFinite ? formatCalcNumber(value) : '超出计算范围';

  // 单位下拉：外框用 InputDecorator 保持和其它输入框一样的描边与标签位置。
  Widget _unitPicker({
    required String label,
    required int value,
    required List<UnitSpec> units,
    required ValueChanged<int> onChanged,
  }) {
    return InputDecorator(
      decoration: InputDecoration(
        labelText: label,
        border: const OutlineInputBorder(),
        isDense: true,
      ),
      child: DropdownButtonHideUnderline(
        child: DropdownButton<int>(
          isExpanded: true,
          value: value,
          items: <DropdownMenuItem<int>>[
            // 按分类当前单位列表逐个生成下拉项，下标与列表位置一一对应。
            for (int index = 0; index < units.length; index++)
              DropdownMenuItem<int>(
                value: index,
                child: Text(units[index].label),
              ),
          ],
          onChanged: (int? next) {
            // 下拉框清空回调传入 null 时保持原单位不变。
            if (next != null) onChanged(next);
          },
        ),
      ),
    );
  }
}
// #endregion
