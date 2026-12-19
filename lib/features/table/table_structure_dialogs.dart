// ─────────────────────────────────────────────────────────────
// 文件：lib/features/table/table_structure_dialogs.dart
// 职责：表格结构管理弹窗：按位置插入/删除行列、合并/取消合并、隐藏/取消隐藏行列、筛选与批注列表。
// 对外入口：showTableStructureDialog、showTableFilterDialog、showTableCommentsDialog。
// 取舍：弹窗只收集用户选择并返回结果，真正的文档变换由纯函数完成、由编辑页统一应用与记入撤销栈。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import 'table_domain.dart';
import 'table_row_ops_domain.dart';

// #region 结构管理弹窗
/// 结构管理动作：由弹窗返回给编辑页执行。
sealed class TableStructureAction {
  /// 常量构造：子类只用 final 字段描述动作参数。
  const TableStructureAction();
}

/// 在指定位置插入行列：index 为 0 基插入点，count 为数量。
class InsertAxisAction extends TableStructureAction {
  /// 构造：row 为 true 表示行，否则为列。
  const InsertAxisAction({
    required this.row,
    required this.index,
    required this.count,
  });

  /// 是否为行操作。
  final bool row;

  /// 插入点下标。
  final int index;

  /// 插入数量。
  final int count;
}

/// 删除指定位置的行或列。
class DeleteAxisAction extends TableStructureAction {
  /// 构造：row 为 true 表示行，否则为列。
  const DeleteAxisAction({required this.row, required this.index});

  /// 是否为行操作。
  final bool row;

  /// 要删除的下标。
  final int index;
}

/// 隐藏或显示指定的行或列。
class HideAxisAction extends TableStructureAction {
  /// 构造：hidden 为 true 表示隐藏，否则取消隐藏。
  const HideAxisAction({required this.row, required this.index, required this.hidden});

  /// 是否为行操作。
  final bool row;

  /// 目标下标。
  final int index;

  /// 是否隐藏。
  final bool hidden;
}

/// 取消全部隐藏行列。
class UnhideAllAction extends TableStructureAction {
  /// 构造：无参数，固定清除全部隐藏标记。
  const UnhideAllAction();
}

/// 合并以 (row, col) 为左上角的矩形区域。
class MergeCellsAction extends TableStructureAction {
  /// 构造：传入起点与行列跨度。
  const MergeCellsAction({
    required this.row,
    required this.col,
    required this.rowSpan,
    required this.colSpan,
  });

  /// 左上角行下标。
  final int row;

  /// 左上角列下标。
  final int col;

  /// 合并行数。
  final int rowSpan;

  /// 合并列数。
  final int colSpan;
}

/// 取消以 (row, col) 为左上角的合并区。
class UnmergeCellsAction extends TableStructureAction {
  /// 构造：只需合并区左上角坐标。
  const UnmergeCellsAction({required this.row, required this.col});

  /// 左上角行下标。
  final int row;

  /// 左上角列下标。
  final int col;
}

/// 结构管理弹窗：列出插入/删除行列、隐藏行列与合并操作，返回用户选中的动作。
Future<TableStructureAction?> showTableStructureDialog(
  BuildContext context, {
  required TableDoc doc,
  required int selectedRow,
  required int selectedCol,
}) => showDialog<TableStructureAction>(
  context: context,
  builder: (BuildContext dialogContext) => _TableStructureDialog(
    doc: doc,
    selectedRow: selectedRow,
    selectedCol: selectedCol,
  ),
);

/// 结构管理弹窗的状态：插入数量与合并跨度输入。
class _TableStructureDialog extends StatefulWidget {
  /// 构造：传入当前文档与选中格，用于提示默认插入/删除位置。
  const _TableStructureDialog({
    required this.doc,
    required this.selectedRow,
    required this.selectedCol,
  });

  /// 当前表格文档快照，只读用于判断上限与已有合并区。
  final TableDoc doc;

  /// 当前选中行，作为删除/隐藏/插入的默认目标。
  final int selectedRow;

  /// 当前选中列。
  final int selectedCol;

  /// 创建弹窗状态，默认插入数量为 1、合并跨度为 2×2。
  @override
  State<_TableStructureDialog> createState() => _TableStructureDialogState();
}

/// 结构弹窗的状态：插入数量、合并行数与列数。
class _TableStructureDialogState extends State<_TableStructureDialog> {
  int _insertCount = 1;
  int _mergeRows = 2;
  int _mergeCols = 2;

  /// 关闭弹窗并把动作交回编辑页；没有动作时传 null。
  void _finish(TableStructureAction? action) => Navigator.of(context).pop(action);

  /// 构建一个小节标题。
  Widget _sectionTitle(BuildContext context, String text) => Padding(
    padding: const EdgeInsets.only(top: 12, bottom: 6),
    child: Text(text, style: Theme.of(context).textTheme.titleSmall),
  );

  /// 弹窗布局：插入行列、删除行列、隐藏行列、合并与取消合并。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final TableDoc doc = widget.doc;
    final int row = widget.selectedRow;
    final int col = widget.selectedCol;
    // 当前选中格是否正好是某个合并区的左上角。
    final bool selectedIsMergeOrigin =
        doc.mergedCells.containsKey('$row,$col');
    return AlertDialog(
      title: const Text('表格结构与行列'),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Text(
                '当前选中：第 ${row + 1} 行，${String.fromCharCode(65 + col)} 列',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
              _sectionTitle(context, '插入（数量：$_insertCount）'),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: <Widget>[
                  // 插入数量加减档位，避免手输非法数字。
                  OutlinedButton(
                    onPressed: _insertCount > 1
                        // 数量大于 1 才允许减少，避免出现零或负的插入数量。
                        ? () => setState(() => _insertCount--)
                        : null,
                    child: const Text('数量 -'),
                  ),
                  OutlinedButton(
                    onPressed: _insertCount < 10
                        // 数量小于 10 才允许增加，把一次插入限制在合理范围。
                        ? () => setState(() => _insertCount++)
                        : null,
                    child: const Text('数量 +'),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: <Widget>[
                  // 在选中行上方插入：插入点就是选中行下标。
                  OutlinedButton(
                    onPressed: row > 0
                        ? () => _finish(
                            InsertAxisAction(row: true, index: row, count: _insertCount),
                          )
                        : null,
                    child: const Text('在选中行上方插入'),
                  ),
                  // 在选中行下方插入：插入点是选中行下标 +1。
                  OutlinedButton(
                    onPressed: () => _finish(
                      InsertAxisAction(row: true, index: row + 1, count: _insertCount),
                    ),
                    child: const Text('在选中行下方插入'),
                  ),
                  OutlinedButton(
                    onPressed: col > 0
                        ? () => _finish(
                            InsertAxisAction(row: false, index: col, count: _insertCount),
                          )
                        : null,
                    child: const Text('在选中列左侧插入'),
                  ),
                  OutlinedButton(
                    onPressed: () => _finish(
                      InsertAxisAction(row: false, index: col + 1, count: _insertCount),
                    ),
                    child: const Text('在选中列右侧插入'),
                  ),
                ],
              ),
              _sectionTitle(context, '删除'),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: <Widget>[
                  // 至少保留一行一列，删除后不足时按钮禁用。
                  OutlinedButton(
                    onPressed: doc.rowCount > 1
                        ? () => _finish(DeleteAxisAction(row: true, index: row))
                        : null,
                    child: const Text('删除选中行'),
                  ),
                  OutlinedButton(
                    onPressed: doc.colCount > 1
                        ? () => _finish(DeleteAxisAction(row: false, index: col))
                        : null,
                    child: const Text('删除选中列'),
                  ),
                ],
              ),
              _sectionTitle(context, '隐藏与显示'),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: <Widget>[
                  OutlinedButton(
                    onPressed: () => _finish(HideAxisAction(row: true, index: row, hidden: true)),
                    child: const Text('隐藏选中行'),
                  ),
                  OutlinedButton(
                    onPressed: () => _finish(HideAxisAction(row: false, index: col, hidden: true)),
                    child: const Text('隐藏选中列'),
                  ),
                  // 没有隐藏行列时「全部取消隐藏」没有意义，禁用即可。
                  OutlinedButton(
                    onPressed: doc.hiddenRows.isEmpty && doc.hiddenCols.isEmpty
                        ? null
                        : () => _finish(const UnhideAllAction()),
                    child: Text(
                      '全部取消隐藏（行 ${doc.hiddenRows.length} / 列 ${doc.hiddenCols.length}）',
                    ),
                  ),
                ],
              ),
              _sectionTitle(context, '合并单元格'),
              Row(
                children: <Widget>[
                  Expanded(
                    child: DropdownButtonFormField<int>(
                      initialValue: _mergeRows,
                      decoration: const InputDecoration(labelText: '合并行数', isDense: true),
                      items: <DropdownMenuItem<int>>[
                        // 可选行跨度 1～剩余行数，超出表格范围的选择不提供。
                        for (int span = 1; span <= doc.rowCount - row; span++)
                          DropdownMenuItem<int>(value: span, child: Text('$span 行')),
                      ],
                      onChanged: (int? value) {
                        // 下拉框清空回调传入 null 时保持原值。
                        if (value != null) setState(() => _mergeRows = value);
                      },
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: DropdownButtonFormField<int>(
                      initialValue: _mergeCols,
                      decoration: const InputDecoration(labelText: '合并列数', isDense: true),
                      items: <DropdownMenuItem<int>>[
                        // 可选列跨度 1～剩余列数。
                        for (int span = 1; span <= doc.colCount - col; span++)
                          DropdownMenuItem<int>(value: span, child: Text('$span 列')),
                      ],
                      onChanged: (int? value) {
                        // 下拉框清空回调传入 null 时保持原值。
                        if (value != null) setState(() => _mergeCols = value);
                      },
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: <Widget>[
                  FilledButton.tonal(
                    // 至少 2×2 才叫合并，1×1 没有合并意义。
                    onPressed: _mergeRows * _mergeCols > 1
                        ? () => _finish(
                            MergeCellsAction(
                              row: row,
                              col: col,
                              rowSpan: _mergeRows,
                              colSpan: _mergeCols,
                            ),
                          )
                        : null,
                    child: Text('合并 $_mergeRows × $_mergeCols'),
                  ),
                  OutlinedButton(
                    onPressed: selectedIsMergeOrigin
                        ? () => _finish(UnmergeCellsAction(row: row, col: col))
                        : null,
                    child: const Text('取消选中格合并'),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Text(
                '合并后只显示左上角格子的内容；被合并覆盖的格子内容仍保留在文档里，取消合并即可重新看到。',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      ),
      actions: <Widget>[
        TextButton(onPressed: () => _finish(null), child: const Text('关闭')),
      ],
    );
  }
}
// #endregion

// #region 筛选弹窗
/// 筛选条件弹窗：选择列并输入关键词，返回新的筛选规格；取消返回 null。
Future<TableFilterSpec?> showTableFilterDialog(
  BuildContext context, {
  required TableDoc doc,
  required int selectedCol,
}) => showDialog<TableFilterSpec>(
  context: context,
  builder: (_) => _TableFilterDialog(doc: doc, selectedCol: selectedCol),
);

/// 筛选弹窗的状态：列下拉选择与关键词输入。
class _TableFilterDialog extends StatefulWidget {
  /// 构造：传入当前文档与选中列作为默认筛选列。
  const _TableFilterDialog({required this.doc, required this.selectedCol});

  /// 当前表格文档，用于列出列名。
  final TableDoc doc;

  /// 当前选中列下标。
  final int selectedCol;

  /// 创建筛选弹窗状态。
  @override
  State<_TableFilterDialog> createState() => _TableFilterDialogState();
}

/// 筛选弹窗的状态：选中的列与关键词原文。
class _TableFilterDialogState extends State<_TableFilterDialog> {
  late int _column = widget.selectedCol;
  late final TextEditingController _keyword = TextEditingController(
    text: widget.doc.filterValue,
  );

  /// 释放关键词输入控制器；它由本 State 创建，关闭弹窗时必须自己释放。
  @override
  void dispose() {
    _keyword.dispose();
    super.dispose();
  }

  /// 应用筛选：关键词为空等价于取消筛选，传 -1 与空串。
  void _apply() {
    final String keyword = _keyword.text.trim();
    Navigator.of(context).pop(
      keyword.isEmpty
          ? const TableFilterSpec(column: -1, keyword: '')
          : TableFilterSpec(column: _column, keyword: keyword),
    );
  }

  /// 弹窗布局：列选择、关键词输入与「只看符合条件的行」说明。
  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('筛选行'),
      content: SizedBox(
        width: 380,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            DropdownButtonFormField<int>(
              initialValue: _column,
              decoration: const InputDecoration(labelText: '按哪一列筛选'),
              items: <DropdownMenuItem<int>>[
                // 每列一项，显示列字母与首个数据行的表头文字（如有）。
                for (int col = 0; col < widget.doc.colCount; col++)
                  DropdownMenuItem<int>(
                    value: col,
                    child: Text(
                      '${String.fromCharCode(65 + col)} 列${widget.doc.cellAt(0, col).text.trim().isEmpty ? '' : '（${widget.doc.cellAt(0, col).text.trim()}）'}',
                    ),
                  ),
              ],
              onChanged: (int? value) {
                // 下拉框清空回调传入 null 时保持原列。
                if (value != null) setState(() => _column = value);
              },
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _keyword,
              autofocus: true,
              decoration: const InputDecoration(
                labelText: '只显示该列包含此文字的行',
                helperText: '不区分大小写；留空并应用即取消筛选',
                border: OutlineInputBorder(),
              ),
            ),
          ],
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(onPressed: _apply, child: const Text('应用筛选')),
      ],
    );
  }
}
// #endregion

// #region 批注列表弹窗
/// 批注列表弹窗：列出所有带批注的格子，点击一项后由调用方定位或编辑该格。
Future<(int, int)?> showTableCommentsDialog(
  BuildContext context, {
  required TableDoc doc,
}) => showDialog<(int, int)>(
  context: context,
  builder: (BuildContext dialogContext) {
    final List<(int, int)> entries = <(int, int)>[];
    // 按行列顺序收集有批注的格子，供用户从列表直接定位。
    for (int r = 0; r < doc.rowCount; r++) {
      // 逐列检查该行每一格是否有批注。
      for (int c = 0; c < doc.colCount; c++) {
        // 批注非空才加入列表，空串不算有批注。
        if (doc.cellAt(r, c).comment.isNotEmpty) entries.add((r, c));
      }
    }
    return AlertDialog(
      title: Text('单元格批注（${entries.length}）'),
      content: SizedBox(
        width: 380,
        child: entries.isEmpty
            ? const Text('还没有批注。点任意格子，在编辑弹窗里填写「单元格批注」。')
            : ListView(
                shrinkWrap: true,
                children: <Widget>[
                  // 每条批注显示格子地址与内容，点击后返回坐标由编辑页打开该格。
                  for (final (int row, int col) in entries)
                    ListTile(
                      dense: true,
                      title: Text(
                        '${String.fromCharCode(65 + col)}${row + 1}：${doc.cellAt(row, col).comment}',
                      ),
                      subtitle: Text(
                        '${doc.cellAt(row, col).text.trim().isEmpty ? '（空白格）' : doc.cellAt(row, col).text.trim()}',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      onTap: () => Navigator.of(dialogContext).pop((row, col)),
                    ),
                ],
              ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(),
          child: const Text('关闭'),
        ),
      ],
    );
  },
);
// #endregion

// #region 列下拉选项弹窗
/// 列下拉选项弹窗：选择一列并编辑该列固定可选文本（每行一个或用逗号分隔）。
///
/// 返回 (列下标, 选项列表)；选项列表为空表示取消该列的下拉限制。
Future<(int, List<String>)?> showTableColumnOptionsDialog(
  BuildContext context, {
  required TableDoc doc,
  required int selectedCol,
  required int selectedRow,
}) => showDialog<(int, List<String>)>(
  context: context,
  builder: (_) => _TableColumnOptionsDialog(
    doc: doc,
    selectedCol: selectedCol,
    selectedRow: selectedRow,
  ),
);

/// 列下拉选项弹窗的状态：选中列与选项原文输入框。
class _TableColumnOptionsDialog extends StatefulWidget {
  /// 构造：传入当前文档、默认列与用于显示表头的行号。
  const _TableColumnOptionsDialog({
    required this.doc,
    required this.selectedCol,
    required this.selectedRow,
  });

  /// 当前表格文档，用于显示每列的示例表头与已有选项。
  final TableDoc doc;

  /// 默认选中的列下标。
  final int selectedCol;

  /// 取哪一行的文字作为列名提示（通常是表头行 0）。
  final int selectedRow;

  /// 创建弹窗状态，由它持有选项输入控制器。
  @override
  State<_TableColumnOptionsDialog> createState() =>
      _TableColumnOptionsDialogState();
}

/// 列下拉选项弹窗的状态：选中列与选项原文。
class _TableColumnOptionsDialogState extends State<_TableColumnOptionsDialog> {
  late int _column = widget.selectedCol;
  late final TextEditingController _options = TextEditingController(
    text: (widget.doc.columnOptions[widget.selectedCol] ?? const <String>[]).join('\n'),
  );

  /// 释放选项输入控制器；它由本 State 创建，关闭弹窗时必须自己释放。
  @override
  void dispose() {
    _options.dispose();
    super.dispose();
  }

  /// 解析选项文本：按换行、逗号、顿号或分号分隔，去空白并去重。
  List<String> _parseOptions() {
    final List<String> result = <String>[];
    // 多种常见分隔符一起拆分，方便用户直接粘贴一列状态值。
    for (final String part in _options.text.split(RegExp(r'[\n\r,，、;；]+'))) {
      final String clean = part.trim();
      // 空片段忽略；重复选项只保留第一次出现的。
      if (clean.isNotEmpty && !result.contains(clean)) result.add(clean);
    }
    return result;
  }

  /// 切换列时把该列已有选项回填输入框，便于在已有设置上修改。
  void _selectColumn(int? value) {
    // 下拉框清空回调传入 null 时保持原列。
    if (value == null) return;
    setState(() {
      _column = value;
      _options.text = (widget.doc.columnOptions[value] ?? const <String>[]).join('\n');
    });
  }

  /// 保存并返回列下标与解析后的选项；空列表表示移除该列限制。
  void _save() {
    Navigator.of(context).pop((_column, _parseOptions()));
  }

  /// 弹窗布局：列选择 + 多行选项输入 + 说明。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return AlertDialog(
      title: const Text('列下拉选项'),
      content: SizedBox(
        width: 380,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            DropdownButtonFormField<int>(
              initialValue: _column,
              decoration: const InputDecoration(labelText: '选择列', isDense: true),
              items: <DropdownMenuItem<int>>[
                // 每列一项，显示列字母与该列首行文字作为表头提示。
                for (int col = 0; col < widget.doc.colCount; col++)
                  DropdownMenuItem<int>(
                    value: col,
                    child: Text(
                      '${String.fromCharCode(65 + col)} 列${widget.doc.cellAt(widget.selectedRow, col).text.trim().isEmpty ? '' : '（${widget.doc.cellAt(widget.selectedRow, col).text.trim()}）'}',
                    ),
                  ),
              ],
              onChanged: _selectColumn,
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _options,
              minLines: 3,
              maxLines: 6,
              decoration: const InputDecoration(
                labelText: '可选值（每行一个，或用逗号分隔）',
                hintText: '例如：\n未做\n做过\n已掌握',
                alignLabelWithHint: true,
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 8),
            Text(
              '保存后，该列单元格只能用这些值（留空单元格仍可填写）。清空选项并保存即取消该列限制。',
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(onPressed: _save, child: const Text('保存')),
      ],
    );
  }
}
// #endregion
