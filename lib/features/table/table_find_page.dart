// 职责：在冻结表格草稿上查找文字、预览命中坐标并确认替换全部。
// 对外入口：TableFindPage；结果交回编辑器成为一步撤销，不写数据库。
// 取舍：字面且区分大小写，空查询禁止替换；文字替换保留每格排版。

import 'package:flutter/material.dart';

import 'table_domain.dart';

/// 查找与替换独立页面，防止弹窗逻辑持续扩充主编辑器。
class TableFindPage extends StatefulWidget {
  /// 接收固定草稿，取消不更改主页面。
  const TableFindPage({super.key, required this.doc});
  final TableDoc doc;

  /// 本页只持有查询和替换文本。
  @override
  State<TableFindPage> createState() => _TableFindPageState();
}

/// 命中列表可定位单格，替换全部需明确确认受影响格数。
class _TableFindPageState extends State<TableFindPage> {
  String _query = '';
  String _replacement = '';
  bool _confirming = false;

  /// 纯查询不改变矩阵，按行优先稳定返回命中坐标。
  List<(int, int)> get _hits => [
    // 空查询不视为所有格命中，避免误替换整张表。
    if (_query.isNotEmpty)
      // 按行优先扫描真实矩阵，结果坐标可直接返回编辑器定位。
      for (int row = 0; row < widget.doc.rowCount; row++)
        // 每行只扫描真实列数，不搜索未建立的空格。
        for (int col = 0; col < widget.doc.colCount; col++)
          // 只返回包含字面关键词的格子，空查询由外层直接排除。
          if (widget.doc.cellAt(row, col).text.contains(_query)) (row, col),
  ];

  /// 确认后生成完整新矩阵，不在预览阶段修改原草稿。
  Future<void> _replace() async {
    // 确认弹窗互斥，空查询或相同替换不创建无意义撤销步骤。
    if (_confirming || _hits.isEmpty || _query == _replacement) return;
    // 确认替换期间冻结查找条件，预览计数与实际替换保持一致。
    setState(() => _confirming = true);
    // 替换在内存完整生成，取消或异常均不提交文档。
    try {
      final bool? yes = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('替换全部命中？'),
          content: Text(
            '将在 ${_hits.length} 个格中把“$_query”替换成“$_replacement”。可在编辑页撤销，仍需手动保存。',
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('替换全部'),
            ),
          ],
        ),
      );
      // 未确认不产生任何草稿修改。
      if (yes != true || !mounted) return;
      final cells = <List<TableCellData>>[
        // 拷贝文字所在单元格，保留颜色、字号、横纵对齐等所有排版。
        for (final row in widget.doc.cells)
          [
            // 仅替换文字并复制其他排版字段，底色和对齐不丢失。
            for (final cell in row)
              cell.copyWith(text: cell.text.replaceAll(_query, _replacement)),
          ],
      ];
      Navigator.pop(context, (
        doc: widget.doc.copyWith(cells: cells),
        row: _hits.first.$1,
        col: _hits.first.$2,
      ));
    } finally {
      // 取消后仍可继续改查询或替换词。
      if (mounted) setState(() => _confirming = false);
    }
  }

  /// 命中卡片显示坐标和原文，点开仅定位，不执行替换。
  @override
  Widget build(BuildContext context) {
    final hits = _hits;
    return PopScope<Object?>(
      canPop: !_confirming,
      child: Scaffold(
        appBar: AppBar(title: const Text('表格查找与替换')),
        body: Column(
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                children: <Widget>[
                  TextField(
                    decoration: const InputDecoration(
                      labelText: '查找（字面、区分大小写）',
                    ),
                    onChanged: (value) {
                      // 输入只更新本页过滤，不改变主表草稿。
                      setState(() => _query = value);
                    },
                  ),
                  TextField(
                    decoration: const InputDecoration(labelText: '替换为（可留空）'),
                    onChanged: (value) {
                      // 空替换由用户显式填写，表示删除命中文字而非删除整个单元格。
                      setState(() => _replacement = value);
                    },
                  ),
                  FilledButton(
                    onPressed:
                        _confirming || hits.isEmpty || _query == _replacement
                        ? null
                        : _replace,
                    child: Text('替换全部（${hits.length}格）'),
                  ),
                ],
              ),
            ),
            Expanded(
              child: ListView.builder(
                itemCount: hits.length,
                itemBuilder: (context, index) {
                  final (row, col) = hits[index];
                  return ListTile(
                    title: Text('${String.fromCharCode(65 + col)}${row + 1}'),
                    subtitle: Text(
                      widget.doc.cellAt(row, col).text,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                    ),
                    onTap: _confirming
                        ? null
                        : () => Navigator.pop(context, (
                            doc: widget.doc,
                            row: row,
                            col: col,
                          )),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}
