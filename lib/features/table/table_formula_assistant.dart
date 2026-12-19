// 职责：单表公式函数提示、点选坐标/矩形范围与结果预览；入口TableFormulaAssistant。
// 取舍：只编辑调用方的单格快照，固定坐标不改写；应用后仍需单格确认和整表保存。
import 'package:flutter/material.dart';

import 'table_domain.dart';
import 'table_formula_domain.dart';

/// 同一表的真实坐标可点选，不会跨表访问或创建外部公式连接。
class TableFormulaAssistant extends StatefulWidget {
  /// 文档快照用于依赖求值，当前单格临时内容只覆盖这份副本。
  const TableFormulaAssistant({
    super.key,
    required this.document,
    required this.row,
    required this.col,
    required this.initialText,
  });
  final TableDoc document;
  final int row, col;
  final String initialText;

  /// 输入和范围选择均留在助手路由内，返回取消即丢弃。
  @override
  State<TableFormulaAssistant> createState() => _TableFormulaAssistantState();
}

class _TableFormulaAssistantState extends State<TableFormulaAssistant> {
  late final _input = TextEditingController(
    text: widget.initialText.isEmpty ? '=' : widget.initialText,
  );
  bool _range = false;
  (int, int)? _first;

  /// 坐标由当前矩阵下标转换，最大12列保证字母映射不越界。
  String _address(int row, int col) =>
      '${String.fromCharCode(65 + col)}${row + 1}';

  /// 插入遵守当前文字选区，函数插入后把光标放到括号里方便直接点格子。
  void _insert(String text, {bool function = false}) {
    final selection = _input.selection;
    final start = selection.isValid ? selection.start : _input.text.length;
    final end = selection.isValid ? selection.end : start;
    final next = _input.text.replaceRange(start, end, text);
    // 沿用单格500字符编辑预算，超限整次插入拒绝而非截掉半个坐标。
    if (next.length > 500) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('公式最多500字符，本次未插入')));
      return;
    }
    // 插入和光标位置同时更新，函数光标落入括号后便于继续点选。
    setState(() {
      _input.value = TextEditingValue(
        text: next,
        selection: TextSelection.collapsed(
          offset: start + text.length - (function ? 1 : 0),
        ),
      );
    });
  }

  /// 范围模式的两次点选生成明确矩形，坐标排序只决定本次新插入文本。
  void _pick(int row, int col) {
    // 单格模式每点一次即插入当前地址，不猜测相对偏移或跟随复制位置。
    if (!_range) {
      _insert(_address(row, col));
      return;
    }
    // 范围首次点选只记起点，不先写一半矩形引用。
    if (_first == null) {
      // 起点只属于本次助手选择，取消时不进入单格草稿。
      setState(() => _first = (row, col));
      return;
    }
    final first = _first!;
    final top = row < first.$1 ? row : first.$1,
        left = col < first.$2 ? col : first.$2;
    final bottom = row > first.$1 ? row : first.$1,
        right = col > first.$2 ? col : first.$2;
    _insert('${_address(top, left)}:${_address(bottom, right)}');
    // 一次范围完成即清起点，下一次选择不会隐式延长旧范围。
    setState(() => _first = null);
  }

  /// 仅为显示解析直接地址与矩形，真正合法性和结果仍由原求值器决定。
  Set<String> _references() {
    final result = <String>{};
    final pattern = RegExp(
      r'\b([A-Za-z])([1-9][0-9]*)(?:\s*:\s*([A-Za-z])([1-9][0-9]*))?\b',
    );
    // 范围引用在真实边界内逐格高亮，越界留给预览报错而不夹取错误目标。
    for (final match in pattern.allMatches(_input.text)) {
      final r1 = int.tryParse(match[2]!) ?? 0,
          c1 = match[1]!.toUpperCase().codeUnitAt(0) - 65;
      final r2 = int.tryParse(match[4] ?? match[2]!) ?? 0,
          c2 = (match[3] ?? match[1]!).toUpperCase().codeUnitAt(0) - 65;
      // 越界或反向范围不高亮另一个合法区域，实际错误交原求值器说明。
      if (r1 < 1 ||
          r2 < r1 ||
          r2 > widget.document.rowCount ||
          c1 < 0 ||
          c2 < c1 ||
          c2 >= widget.document.colCount)
        continue;
      // 总量最多720格，引用高亮不会为异常长范围无界分配。
      for (var r = r1 - 1; r < r2; r++) {
        // 真实矩形逐列展开高亮，最多当前表720格，不扩大到表外。
        for (var c = c1; c <= c2; c++) {
          result.add(_address(r, c));
        }
      }
    }
    return result;
  }

  /// 输入由助手持有，关闭后不遗留控制器与未确认公式。
  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  /// 函数说明、完整预览和可滚动坐标网格同页展示，错误仍可应用供稍后修正。
  @override
  Widget build(BuildContext context) {
    final doc = widget.document.withCell(
      widget.row,
      widget.col,
      widget.document
          .cellAt(widget.row, widget.col)
          .copyWith(text: _input.text, isFormula: true),
    );
    final evaluator = TableFormulaEvaluator(doc), references = _references();
    return Scaffold(
      appBar: AppBar(title: Text('${_address(widget.row, widget.col)}公式助手')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          const Text('支持四则与括号；SUM求和、AVERAGE平均、MIN最小、MAX最大、COUNT计数、ROUND四舍五入（第二个参数为保留位数）。固定坐标在复制和排序时不改写。'),
          TextField(
            controller: _input,
            maxLength: 500,
            minLines: 1,
            maxLines: 5,
            onChanged:
                (_) => // 助手输入改变立即刷新依赖高亮和预览，正式表始终不写。
                    setState(() {}),
            decoration: const InputDecoration(labelText: '公式（以 = 开头）'),
          ),
          Wrap(
            spacing: 6,
            children: [
              ActionChip(
                label: const Text('SUM(范围) 求和'),
                onPressed: () => _insert('SUM()', function: true),
              ),
              ActionChip(
                label: const Text('AVERAGE(范围) 平均'),
                onPressed: () => _insert('AVERAGE()', function: true),
              ),
              ActionChip(
                label: const Text('MIN(范围) 最小'),
                onPressed: () => _insert('MIN()', function: true),
              ),
              ActionChip(
                label: const Text('MAX(范围) 最大'),
                onPressed: () => _insert('MAX()', function: true),
              ),
              ActionChip(
                label: const Text('COUNT(范围) 计数'),
                onPressed: () => _insert('COUNT()', function: true),
              ),
              ActionChip(
                label: const Text('ROUND(数值, 位数)'),
                // ROUND 需要两个参数，插入后光标落在括号内便于先点数值再写位数。
                onPressed: () => _insert('ROUND()', function: true),
              ),
              // 操作符明确插入光标，不通过动态执行或字符串替换猜用户算式。
              for (final token in ['+', '-', '*', '/', '(', ')', ','])
                ActionChip(label: Text(token), onPressed: () => _insert(token)),
            ],
          ),
          SelectableText('当前预览：${evaluator.textAt(widget.row, widget.col)}'),
          SwitchListTile(
            title: const Text('两次点选矩形范围'),
            subtitle: Text(
              _first == null
                  ? '单格模式直接插入；范围模式先点起点再点终点'
                  : '已选${_address(_first!.$1, _first!.$2)}，请点另一角',
            ),
            value: _range,
            onChanged:
                (value) => // 切换范围模式清掉旧起点，避免下一次点击意外接上上次选择。
                setState(() {
                  _range = value;
                  _first = null;
                }),
          ),
          const Text('主色框为公式已引用格；当前编辑格单独标明，引用自身会显示循环错误。'),
          SizedBox(
            height: 290,
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: SizedBox(
                width: widget.document.colCount * 96,
                child: ListView.builder(
                  itemCount: widget.document.rowCount,
                  itemBuilder: (context, row) => Row(
                    children: [
                      // 每行按真实列数生成可点单元格，横向可滑动查看全部坐标。
                      for (var col = 0; col < widget.document.colCount; col++)
                        SizedBox(
                          width: 96,
                          height: 72,
                          child: Padding(
                            padding: const EdgeInsets.all(2),
                            child: OutlinedButton(
                              style: OutlinedButton.styleFrom(
                                side: BorderSide(
                                  width: references.contains(_address(row, col))
                                      ? 3
                                      : 1,
                                  color: references.contains(_address(row, col))
                                      ? Theme.of(context).colorScheme.primary
                                      : Theme.of(context).colorScheme.outline,
                                ),
                              ),
                              onPressed: () => _pick(row, col),
                              child: Text(
                                '${_address(row, col)}${row == widget.row && col == widget.col ? '（当前）' : ''}\n${evaluator.textAt(row, col)}',
                                maxLines: 3,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, _input.text),
            child: const Text('应用到单格草稿'),
          ),
          const Text('这里应用后仍需确认单格，再手动保存整表；取消不会改动原表。'),
        ],
      ),
    );
  }
}
