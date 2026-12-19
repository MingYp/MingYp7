// 职责：批量粘贴的起点选择、文字预览及覆盖确认，不读剪贴板也不写数据库。
// 对外入口：showTablePasteDialog；返回用户确认过的 TablePastePlan，取消返回 null。
// 取舍：预览只显示前几行列，完整尺寸与覆盖数始终展示；空字段也会替换目标文字。

import 'package:flutter/material.dart';

import 'table_batch_domain.dart';
import 'table_domain.dart';

/// 冻结原表与文本块后预览，确认时直接返回同一份结果，不二次读取剪贴板。
Future<TablePastePlan?> showTablePasteDialog(
  BuildContext context, {
  required TableDoc doc,
  required TableTextBlock block,
  required int row,
  required int col,
}) => showDialog<TablePastePlan>(
  context: context,
  barrierDismissible: false,
  builder: (_) => _TablePasteDialog(doc: doc, block: block, row: row, col: col),
);

/// 临时坐标只属于这次确认，取消不会更改编辑页草稿。
class _TablePasteDialog extends StatefulWidget {
  // 数据已由页面冻结，避免系统剪贴板在预览期间变化影响本次应用。
  const _TablePasteDialog({
    required this.doc,
    required this.block,
    required this.row,
    required this.col,
  });

  final TableDoc doc;
  final TableTextBlock block;
  final int row;
  final int col;

  // 状态只管理起点，真实变换仍交纯 domain 生成。
  @override
  State<_TablePasteDialog> createState() => _TablePasteDialogState();
}

/// 每次改起点都同步重算范围和覆盖数，禁用无法完整落入表格上限的方案。
class _TablePasteDialogState extends State<_TablePasteDialog> {
  late int _row = widget.row;
  late int _col = widget.col;
  // 路由退场动画期间仍可能收到第二次点击，只允许一次关闭结果。
  bool _closing = false;

  // 确认和取消使用同一退场锁，避免连点穿透后多关闭一层路由。
  void _close([TablePastePlan? plan]) {
    // 首次关闭已经派发时忽略旧控件回调，不能重复 pop 到编辑页之外。
    if (_closing) return;
    // 锁与按钮禁用一起更新，视觉反馈和防重入保持一致。
    setState(() => _closing = true);
    Navigator.of(context).pop(plan);
  }

  // 不同起点可能超限，错误以文案展示，不能让弹窗构建抛异常。
  (TablePastePlan?, String?) _preview() {
    // 只捕获可解释的输入边界错误；原草稿在整个预览阶段都不变。
    try {
      return (
        TablePastePlan.build(widget.doc, widget.block, row: _row, col: _col),
        null,
      );
    } on FormatException catch (error) {
      // 范围超限时让用户改起点，不把前半块作为成功预览。
      return (null, error.message);
    }
  }

  // 预览限制为 5×4 个格子，宽屏横向可滚，短屏和键盘区域纵向可滚。
  Widget _textPreview() {
    final TableTextBlock block = widget.block;
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Table(
        defaultColumnWidth: const FixedColumnWidth(100),
        border: TableBorder.all(
          color: Theme.of(context).colorScheme.outlineVariant,
        ),
        children: <TableRow>[
          // 仅截取展示，不截取应用数据；完整范围由上方尺寸说明。
          for (final List<String> line in block.cells.take(5))
            TableRow(
              children: <Widget>[
                // 内容按源矩阵顺序显示，空文本明确显示为空格提示。
                for (final String text in line.take(4))
                  Padding(
                    padding: const EdgeInsets.all(6),
                    child: Text(
                      text.isEmpty ? '（空）' : text,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
              ],
            ),
        ],
      ),
    );
  }

  // 所有覆盖在明确确认后一次应用，保留目标底色、对齐和字号。
  @override
  Widget build(BuildContext context) {
    final (TablePastePlan? plan, String? error) = _preview();
    final TableTextBlock block = widget.block;
    final String start = '${String.fromCharCode(65 + _col)}${_row + 1}';
    final String end =
        '${String.fromCharCode(65 + _col + block.colCount - 1)}${_row + block.rowCount}';
    return AlertDialog(
      title: const Text('预览批量粘贴'),
      content: SizedBox(
        width: 440,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Text('来源：${block.rowCount} 行 × ${block.colCount} 列'),
              const SizedBox(height: 12),
              DropdownButtonFormField<int>(
                initialValue: _row,
                decoration: const InputDecoration(labelText: '起始行'),
                items: <DropdownMenuItem<int>>[
                  // 起点限定当前表内，允许粘贴向下扩张但不允许在远处制造空洞。
                  for (int row = 0; row < widget.doc.rowCount; row++)
                    DropdownMenuItem(value: row, child: Text('第 ${row + 1} 行')),
                ],
                onChanged: (int? value) {
                  // 下拉取消不改变坐标，真正选中才重算覆盖计划。
                  if (value != null) setState(() => _row = value);
                },
              ),
              const SizedBox(height: 12),
              DropdownButtonFormField<int>(
                initialValue: _col,
                decoration: const InputDecoration(labelText: '起始列'),
                items: <DropdownMenuItem<int>>[
                  // 列字母与编辑页一致，选择后能直接核对起止地址。
                  for (int col = 0; col < widget.doc.colCount; col++)
                    DropdownMenuItem(
                      value: col,
                      child: Text('${String.fromCharCode(65 + col)} 列'),
                    ),
                ],
                onChanged: (int? value) {
                  // 与行选择分开刷新，改一端不会重置另一端。
                  if (value != null) setState(() => _col = value);
                },
              ),
              const SizedBox(height: 12),
              Text('目标范围：$start → $end'),
              // 超限时只显示错误，不能继续确认或误报会保存一部分。
              if (error != null)
                Text(
                  error,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              // 有效方案明确展示覆盖数和扩张结果，确认按钮就是本次覆盖授权。
              if (plan != null) ...<Widget>[
                Text('将改写 ${plan.overwrittenCells} 格已有文字。'),
                // 自动扩张只补足来源范围，保留原表已有行列。
                if (plan.result.rowCount != widget.doc.rowCount ||
                    plan.result.colCount != widget.doc.colCount)
                  Text(
                    '表格扩展为 ${plan.result.rowCount} 行 × ${plan.result.colCount} 列。',
                  ),
              ],
              const SizedBox(height: 8),
              const Text('只替换文字，保留目标排版；来源空格也会清除对应旧文字。粘贴后仍需保存。'),
              const SizedBox(height: 12),
              _textPreview(),
              // 大文本块不铺满弹窗，避免把确认按钮推到屏幕之外。
              if (block.rowCount > 5 || block.colCount > 4)
                const Text('仅预览前 5 行、4 列，确认后粘贴完整范围。'),
            ],
          ),
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: _closing ? null : () => _close(),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: plan == null || _closing ? null : () => _close(plan),
          child: Text(
            plan != null && plan.overwrittenCells > 0
                ? '覆盖 ${plan.overwrittenCells} 格并粘贴'
                : '确认粘贴',
          ),
        ),
      ],
    );
  }
}
