// 职责：自由表格单元格的独立编辑弹窗，正文优先、排版折叠，支持提交并前往下一格。
// 对外入口：TableCellEditor、TableCellEditResult；弹窗不写库，只返回本格草稿。
// 取舍：控制器随弹窗组件销毁，避免弹窗退场动画尚在访问时被调用页提前释放。

import 'package:flutter/material.dart';

import 'table_colors.dart';
import 'table_domain.dart';
import 'table_formula_assistant.dart';
import 'table_formula_domain.dart';

// #region 返回结果与入口
/// 返回内容和后续意图；下一格只在本格确认后发生，取消不改变草稿。
class TableCellEditResult {
  /// 把本次提交的不可变格子与导航意图一起返回，避免两次异步回调错位。
  const TableCellEditResult(this.cell, {this.next = false});

  /// 已确认的单元格内容与排版，等待调用页写回整表草稿。
  final TableCellData cell;

  /// 用户是否明确选择继续编辑同一表格的下一格。
  final bool next;
}

/// 独立弹窗把输入和展开状态留在当前格，上一格的排版不会误带到下一格。
class TableCellEditor extends StatefulWidget {
  /// 行列仅用于定位提示，不负责从数据库获取其他格子。
  const TableCellEditor({
    super.key,
    required this.cell,
    required this.row,
    required this.col,
    required this.canNext,
    required this.document,
  });

  /// 打开弹窗时的原格快照，只用于初始化本次草稿。
  final TableCellData cell;

  /// 当前行号，与表格列字母一起展示定位，不改变矩阵坐标。
  final int row;

  /// 当前列下标，对应字母列号，不入库为文字内容。
  final int col;

  /// 是否还存在下一格，末格不显示继续按钮。
  final bool canNext;
  final TableDoc document;

  /// 状态拥有临时控制器，取消弹窗由组件自身释放资源。
  @override
  State<TableCellEditor> createState() => _TableCellEditorState();
}
// #endregion

// #region 单格草稿
/// 排版变化只留在弹窗草稿中，按确定才交给整表编辑页。
class _TableCellEditorState extends State<TableCellEditor> {
  late final TextEditingController _text = TextEditingController(
    text: widget.cell.text,
  );
  // 批注控制器：空串表示没有批注，保存时只 trim 首尾空白。
  late final TextEditingController _comment = TextEditingController(
    text: widget.cell.comment,
  );
  // 列下拉选项的校验错误；为空表示当前输入合法或该列没有限制。
  String? _optionError;
  late TableColor _color = widget.cell.color;
  late TableAlign _align = widget.cell.align;
  late TableVAlign _vAlign = widget.cell.vAlign;
  late int _fontSize = widget.cell.fontSize;
  late bool _formula = widget.cell.isFormula;

  /// 助手只修改当前弹窗文字，取消助手或取消单格编辑都不会写入整表。
  Future<void> _assist() async {
    final text = await Navigator.of(context).push<String>(
      MaterialPageRoute(
        builder: (_) => TableFormulaAssistant(
          document: widget.document,
          row: widget.row,
          col: widget.col,
          initialText: _text.text,
        ),
      ),
    );
    // 助手需明确应用才回填，父弹窗销毁后丢弃迟到结果。
    if (!mounted || text == null) return;
    // 助手明确应用才回填单格并开启公式，整表仍等待原确认保存。
    setState(() {
      _text.text = text;
      _formula = true;
    });
  }

  /// 用本次临时单格覆盖副本预览，循环及间接依赖也经过原求值器，不写正式表。
  String get _preview => TableFormulaEvaluator(
    widget.document.withCell(
      widget.row,
      widget.col,
      widget.cell.copyWith(text: _text.text, isFormula: true),
    ),
  ).textAt(widget.row, widget.col);

  /// 弹窗真正卸载后释放输入资源，退场动画不会访问已释放控制器。
  @override
  void dispose() {
    _text.dispose();
    _comment.dispose();
    super.dispose();
  }

  /// 确定或下一格都提交完整格子，颜色、字号与对齐不会因连续录入丢失。
  void _submit({bool next = false, bool clear = false}) {
    final List<String> options =
        widget.document.columnOptions[widget.col] ?? const <String>[];
    final String submittedText = clear ? '' : _text.text.trim();
    // 该列有固定选项时，非空输入必须属于选项列表，否则不提交并提示。
    if (!clear && options.isNotEmpty && submittedText.isNotEmpty && !options.contains(submittedText)) {
      // 展示错误提示并保留弹窗，让用户用下拉或手动改成允许的值。
      setState(() => _optionError = '这一列只能选择：${options.join('、')}');
      return;
    }
    // 只有主动选择公式模式才写公式标记，清空时同时解除，避免普通文字被误解释。
    Navigator.of(context).pop(
      TableCellEditResult(
        TableCellData(
          text: submittedText,
          color: clear ? TableColor.none : _color,
          align: _align,
          vAlign: _vAlign,
          fontSize: _fontSize,
          isFormula: !clear && _formula,
          comment: clear ? '' : _comment.text.trim(),
          hidden: widget.cell.hidden,
        ),
        next: next,
      ),
    );
  }

  /// 正文直接可编辑；排版按需展开，窄屏与键盘出现时允许弹窗内容滚动。
  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(
      '${String.fromCharCode(65 + widget.col)}${widget.row + 1} · 第 ${widget.row + 1} 行 ${widget.col + 1} 列',
    ),
    content: SizedBox(
      width: 420,
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            // 该列配置了固定选项时先给出下拉选择，避免手输错别字导致校验失败。
            if ((widget.document.columnOptions[widget.col] ?? const <String>[]).isNotEmpty) ...<Widget>[
              DropdownButtonFormField<String>(
                initialValue: (widget.document.columnOptions[widget.col] ?? const <String>[]).contains(_text.text.trim())
                    ? _text.text.trim()
                    : null,
                decoration: const InputDecoration(
                  labelText: '从该列固定选项中选择',
                  isDense: true,
                ),
                items: <DropdownMenuItem<String>>[
                  // 每个固定选项一项，选择后同时写入下方文字输入框。
                  for (final String option in widget.document.columnOptions[widget.col] ?? const <String>[])
                    DropdownMenuItem<String>(value: option, child: Text(option)),
                ],
                onChanged: (String? value) {
                  // 下拉框清空回调传入 null 时保持原文字不变。
                  if (value == null) return;
                  // 选中固定值后同步文字并清除之前的选项错误提示。
                  setState(() {
                    _text.text = value;
                    _optionError = null;
                  });
                },
              ),
              // 输入不在选项内时显示明确原因，用户可用下拉修正或清空该格。
              if (_optionError != null)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text(
                    _optionError!,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                ),
              const SizedBox(height: 8),
            ],
            TextField(
              controller: _text,
              onChanged:
                  (_) => // 单格文字改变立即重算临时预览，不将旧结果当作新输入结果。
                      setState(() => _optionError = null),
              autofocus: true,
              maxLines: 4,
              minLines: 1,
              maxLength: 500,
              decoration: InputDecoration(
                labelText: _formula ? '公式（以 = 开头）' : '内容',
              ),
            ),
            TextField(
              controller: _comment,
              maxLength: 500,
              maxLines: 2,
              minLines: 1,
              decoration: const InputDecoration(
                labelText: '单元格批注（可选）',
                hintText: '给这个格子加一句备注，不参与公式与统计',
                prefixIcon: Icon(Icons.sticky_note_2_outlined),
              ),
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('此格作为公式'),
              subtitle: const Text(
                '支持 =A1+B1、=SUM(A1:A5)、=AVERAGE(A1:B3)、=MIN(A1:A5)、=MAX(A1:A5)、=COUNT(A1:A5)、=ROUND(A1,2)。引用始终指向写明坐标，复制/排序不改地址；显示最多8位小数。',
              ),
              value: _formula,
              onChanged: (value) {
                // 只切换本次编辑草稿，未确认前不改变原单元格类型或正文。
                setState(() => _formula = value);
              },
            ),
            // 只在显式公式模式显示预览，不将普通文字自动变为公式。
            if (_formula) ...[
              SelectableText('确认前预览：$_preview'),
              TextButton.icon(
                onPressed: _assist,
                icon: const Icon(Icons.functions),
                label: const Text('公式助手：点选引用/范围'),
              ),
            ],
            ExpansionTile(
              tilePadding: EdgeInsets.zero,
              title: const Text('排版与底色'),
              children: <Widget>[
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: <Widget>[
                    // 每格沿用自己的底色，切到下一格后从下一格数据重新初始化。
                    for (final TableColor color in TableColor.values)
                      Tooltip(
                        message: color.label,
                        child: InkWell(
                          // 颜色选择只改当前单元格草稿，确认保存前不写正式表格。
                          onTap: () => setState(() => _color = color),
                          child: tableColorDot(
                            context,
                            color: color,
                            selected: color == _color,
                          ),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 12),
                // 使用 Wrap 避免大字时两组对齐按钮挤在一条固定宽度的行上。
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: <Widget>[
                    SegmentedButton<TableAlign>(
                      segments: <ButtonSegment<TableAlign>>[
                        // 水平对齐的选项只影响本格内容，不改变整列布局。
                        for (final TableAlign value in TableAlign.values)
                          ButtonSegment(value: value, label: Text(value.label)),
                      ],
                      selected: <TableAlign>{_align},
                      onSelectionChanged: (Set<TableAlign> value) {
                        // 成组刷新选中状态，不将排版提前写入原矩阵。
                        setState(() => _align = value.first);
                      },
                    ),
                    SegmentedButton<TableVAlign>(
                      segments: <ButtonSegment<TableVAlign>>[
                        // 纵向对齐与水平独立保存，清空文字时仍保留排版。
                        for (final TableVAlign value in TableVAlign.values)
                          ButtonSegment(value: value, label: Text(value.label)),
                      ],
                      selected: <TableVAlign>{_vAlign},
                      onSelectionChanged: (Set<TableVAlign> value) {
                        // 纵向对齐也只更新本格草稿，不改同列其他格子的排版。
                        setState(() => _vAlign = value.first);
                      },
                    ),
                  ],
                ),
                // 字号用明确的加减档位，避免滑杆在大字模式下难以精确操作。
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: <Widget>[
                    const Text('字号'),
                    IconButton(
                      tooltip: '减小字号',
                      // 到达模型允许的最小字号后禁用，不把越界值写回草稿。
                      onPressed: _fontSize <= TableCellData.minFontSize
                          ? null
                          // 减小字号只改变弹窗草稿，边界由按钮资格限制以保留可读范围。
                          : () => setState(() => _fontSize--),
                      icon: const Icon(Icons.remove_circle_outline),
                    ),
                    Text('$_fontSize'),
                    IconButton(
                      tooltip: '增大字号',
                      // 到达模型允许的最大字号后禁用，避免显示超出格子高度。
                      onPressed: _fontSize >= TableCellData.maxFontSize
                          ? null
                          // 增大字号同样只改草稿，用户取消弹窗时整笔样式修改不生效。
                          : () => setState(() => _fontSize++),
                      icon: const Icon(Icons.add_circle_outline),
                    ),
                  ],
                ),
              ],
            ),
          ],
        ),
      ),
    ),
    actions: <Widget>[
      // 取消不写回未确认内容；清空和确定共用完整格子快照，保留字号与对齐。
      TextButton(
        onPressed: () => Navigator.of(context).pop(),
        child: const Text('取消'),
      ),
      TextButton(
        onPressed: () => _submit(clear: true),
        child: const Text('清空'),
      ),
      // 最后一格不提供下一格，避免无意间自动扩张行列或绕回覆盖第一格。
      if (widget.canNext)
        OutlinedButton(
          onPressed: () => _submit(next: true),
          child: const Text('确定并到下一格'),
        ),
      FilledButton(onPressed: _submit, child: const Text('确定')),
    ],
  );
}
// #endregion
