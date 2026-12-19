// ─────────────────────────────────────────────────────────────
// 文件：lib/features/table/table_row_ops_domain.dart
// 职责：自由表格的筛选、隐藏行列、合并单元格与按位置插入/删除行列的纯变换。
// 对外入口：TableFilterSpec、tableVisibleRows、tableRowMatchesFilter、insertTableRows、deleteTableRows、insertTableCols、deleteTableCols、mergeTableCells、unmergeTableCells。
// 取舍：所有操作都返回新的不可变 TableDoc，不修改原表；插入/删除同时平移批注、合并区、隐藏行列与筛选列下标，
//       让这些元数据始终指向原来的格子，避免删行后批注错位。
// ─────────────────────────────────────────────────────────────

import 'table_batch_domain.dart';
import 'table_domain.dart';
import 'table_formula_domain.dart';

// #region 筛选
/// 筛选条件：列下标（0 基）与关键词；关键词为空表示不过滤。
class TableFilterSpec {
  /// 构造：column 越界或 keyword 为空都视为不筛选。
  const TableFilterSpec({required this.column, required this.keyword});

  /// 要匹配的列下标，从 0 开始。
  final int column;

  /// 关键词：该列显示文本包含它（忽略大小写）的行才显示。
  final String keyword;

  /// 是否实际启用了筛选。
  bool get active => column >= 0 && keyword.isNotEmpty;
}

/// 判断一行是否满足筛选条件：取该行指定列的公式显示值做不区分大小写的包含匹配。
bool tableRowMatchesFilter({
  required TableDoc doc,
  required TableFormulaEvaluatorLike evaluator,
  required int row,
  required TableFilterSpec filter,
}) {
  // 未启用筛选或列越界时所有行都显示，不能把坏条件当作全部隐藏。
  if (!filter.active || filter.column >= doc.colCount) return true;
  final String value = evaluator.textAt(row, filter.column).toLowerCase();
  return value.contains(filter.keyword.toLowerCase());
}

/// 计算当前应显示的行下标：按筛选条件过滤，并排除被隐藏的行。
List<int> tableVisibleRows(
  TableDoc doc,
  TableFilterSpec filter,
  TableFormulaEvaluatorLike evaluator,
) {
  final List<int> rows = <int>[];
  // 逐行判断：隐藏行永远不显示，其余行再按筛选条件决定。
  for (int row = 0; row < doc.rowCount; row++) {
    // 被隐藏的行直接跳过，内容仍保留在表里可恢复。
    if (doc.hiddenRows.contains(row)) continue;
    // 不满足筛选条件的行不显示，但仍保留在文档中。
    if (!tableRowMatchesFilter(
      doc: doc,
      evaluator: evaluator,
      row: row,
      filter: filter,
    )) {
      continue;
    }
    rows.add(row);
  }
  return rows;
}

/// 计算当前应显示的列下标：排除被隐藏的列；课程表固定七列不参与隐藏。
List<int> tableVisibleCols(TableDoc doc) {
  final List<int> cols = <int>[];
  // 逐列判断是否被隐藏，保留原始下标供引用与编辑使用。
  for (int col = 0; col < doc.colCount; col++) {
    // 隐藏列不显示在网格里，内容仍保留。
    if (doc.hiddenCols.contains(col)) continue;
    cols.add(col);
  }
  return cols;
}
// #endregion

// #region 筛选求值接口
/// 求值器的只读文本接口：筛选只需要显示文本，不关心公式内部细节。
abstract interface class TableFormulaEvaluatorLike {
  /// 返回指定格子的显示文本（公式为求值结果或错误码）。
  String textAt(int row, int col);
}

/// 格式刷：把来源格的底色、对齐与字号复制到目标格，保留目标格的文字、公式与批注。
TableCellData copyTableCellFormat(TableCellData source, TableCellData target) =>
    target.copyWith(
      color: source.color,
      align: source.align,
      vAlign: source.vAlign,
      fontSize: source.fontSize,
    );

/// 把真实求值器适配成只读接口，筛选逻辑因此不依赖公式实现细节。
class TableFormulaEvaluatorAdapter implements TableFormulaEvaluatorLike {
  /// 构造：持有调用方传入的求值器，不自行读取文档。
  const TableFormulaEvaluatorAdapter(this._inner);

  /// 被适配的真实求值器。
  final TableFormulaEvaluator _inner;

  /// 直接转发显示文本请求，保持与网格显示同一口径。
  @override
  String textAt(int row, int col) => _inner.textAt(row, col);
}
// #endregion

// #region 行列插入与删除
/// 在指定行下标处插入 [count] 个空行；原行及其批注、合并区、隐藏标记整体下移。
TableDoc insertTableRows(TableDoc doc, int index, {int count = 1}) {
  // 课程表的节次结构不适用自由表格插行；只接受合法插入位置与正数数量。
  if (doc.kind != TableKind.free) throw ArgumentError('仅自由表格支持插入行');
  // 插入下标允许落在首尾之间（含末尾），越界或数量非正则拒绝。
  if (index < 0 || index > doc.rowCount || count < 1) {
    throw ArgumentError('插入位置或数量无效');
  }
  // 插入后超过上限时整次拒绝，不截断用户数据。
  if (doc.rowCount + count > TableTextBlock.maxRows) {
    throw const FormatException('已达到表格行数上限，不能再插入');
  }
  final List<List<TableCellData>> cells = <List<TableCellData>>[
    // 原行逐行复制，在 index 处插入 count 个空行。
    for (int r = 0; r < doc.rowCount + count; r++)
      r >= index && r < index + count
          ? List<TableCellData>.filled(doc.colCount, const TableCellData())
          : List<TableCellData>.from(doc.cells[r < index ? r : r - count]),
  ];
  return doc
      .copyWith(
        rowCount: doc.rowCount + count,
        cells: cells,
        hiddenRows: <int>{
          // 插入点及之后的行下标整体后移。
          for (final int row in doc.hiddenRows)
            row >= index ? row + count : row,
        },
        mergedCells: _shiftMerged(doc.mergedCells, rowIndex: index, rowDelta: count),
      );
}

/// 删除指定下标起的一行；同时平移隐藏标记、合并区与批注。
TableDoc deleteTableRows(TableDoc doc, int index) {
  // 只处理自由表格，且至少保留一行。
  if (doc.kind != TableKind.free) throw ArgumentError('仅自由表格支持删除行');
  // 删除下标必须指向真实行，且至少保留一行避免空表。
  if (index < 0 || index >= doc.rowCount || doc.rowCount <= 1) {
    throw ArgumentError('删除位置无效或只剩一行');
  }
  final List<List<TableCellData>> cells = <List<TableCellData>>[
    // 跳过被删除的行，其余行原样保留。
    for (int r = 0; r < doc.rowCount; r++)
      // 只保留不等于删除下标的行，其余行按原顺序保留内容与排版。
      if (r != index) List<TableCellData>.from(doc.cells[r]),
  ];
  return doc
      .copyWith(
        rowCount: doc.rowCount - 1,
        cells: cells,
        hiddenRows: <int>{
          // 删除点之后的行下标整体前移，被删除行的标记一并丢弃。
          for (final int row in doc.hiddenRows)
            // 跳过被删行的隐藏标记；其后的下标减一，之前的保持不变。
            if (row != index) row > index ? row - 1 : row,
        },
        mergedCells: _deleteMergedRow(doc.mergedCells, index),
      );
}

/// 在指定列下标处插入 [count] 个空列；原列及其批注、合并区、隐藏标记整体右移。
TableDoc insertTableCols(TableDoc doc, int index, {int count = 1}) {
  // 只支持自由表格，列上限与批量粘贴一致。
  if (doc.kind != TableKind.free) throw ArgumentError('仅自由表格支持插入列');
  // 插入下标允许落在首尾之间（含末尾），越界或数量非正则拒绝。
  if (index < 0 || index > doc.colCount || count < 1) {
    throw ArgumentError('插入位置或数量无效');
  }
  // 超过列上限时整次拒绝，不截断原列数据。
  if (doc.colCount + count > TableTextBlock.maxCols) {
    throw const FormatException('已达到表格列数上限，不能再插入');
  }
  final List<List<TableCellData>> cells = <List<TableCellData>>[
    // 每行在 index 处插入 count 个空格，原格子的文字、样式与批注保持不变。
    for (final List<TableCellData> row in doc.cells)
      <TableCellData>[
        // 逐列生成：插入点范围内给空格，其余列按去掉插入数量后的原下标取格子。
        for (int c = 0; c < doc.colCount + count; c++)
          c >= index && c < index + count
              ? const TableCellData()
              : row[c < index ? c : c - count],
      ],
  ];
  return doc
      .copyWith(
        colCount: doc.colCount + count,
        cells: cells,
        hiddenCols: <int>{
          // 插入点及之后的列下标整体后移。
          for (final int col in doc.hiddenCols)
            col >= index ? col + count : col,
        },
        mergedCells: _shiftMerged(doc.mergedCells, colIndex: index, colDelta: count),
        filterColumn: doc.filterColumn >= index
            ? doc.filterColumn + count
            : doc.filterColumn,
        // 列下拉选项随列右移：插入点及之后的列下标加 count。
        columnOptions: <int, List<String>>{
          for (final MapEntry<int, List<String>> entry
              in doc.columnOptions.entries)
            // 插入点之后（含插入点）的列整体后移，之前的保持不变。
            (entry.key >= index ? entry.key + count : entry.key): entry.value,
        },
      );
}

/// 删除指定列下标起的一列；同时平移隐藏标记、合并区与筛选列。
TableDoc deleteTableCols(TableDoc doc, int index) {
  // 只支持自由表格，且至少保留一列。
  if (doc.kind != TableKind.free) throw ArgumentError('仅自由表格支持删除列');
  // 删除下标必须指向真实列，且至少保留一列避免空表。
  if (index < 0 || index >= doc.colCount || doc.colCount <= 1) {
    throw ArgumentError('删除位置无效或只剩一列');
  }
  final List<List<TableCellData>> cells = <List<TableCellData>>[
    // 每行去掉被删除的列，其余列保持原顺序。
    for (final List<TableCellData> row in doc.cells)
      <TableCellData>[
        // 逐列保留不等于删除下标的列，其余列按原顺序保留内容与排版。
        for (int c = 0; c < doc.colCount; c++)
          // 只收集未被删除的列的单元格。
          if (c != index) row[c],
      ],
  ];
  return doc
      .copyWith(
        colCount: doc.colCount - 1,
        cells: cells,
        hiddenCols: <int>{
          // 删除点之后的列下标整体前移，被删除列的标记一并丢弃。
          for (final int col in doc.hiddenCols)
            // 跳过被删列的隐藏标记；其后的下标减一，之前的保持不变。
            if (col != index) col > index ? col - 1 : col,
        },
        mergedCells: _deleteMergedCol(doc.mergedCells, index),
        filterColumn: doc.filterColumn == index
            ? -1
            : (doc.filterColumn > index ? doc.filterColumn - 1 : doc.filterColumn),
        filterValue: doc.filterColumn == index ? '' : doc.filterValue,
        // 列下拉选项随列左移：删除列自身的选项丢弃，其后列下标减一。
        columnOptions: <int, List<String>>{
          for (final MapEntry<int, List<String>> entry
              in doc.columnOptions.entries)
            // 被删列的选项不再有意义，其余列之后的下标前移。
            if (entry.key != index)
              (entry.key > index ? entry.key - 1 : entry.key): entry.value,
        },
      );
}
// #endregion

// #region 合并单元格
/// 合并以 (row, col) 为左上角、高 [rowSpan] 宽 [colSpan] 的矩形；越界或重叠时抛出异常。
TableDoc mergeTableCells(
  TableDoc doc, {
  required int row,
  required int col,
  required int rowSpan,
  required int colSpan,
}) {
  // 只支持自由表格，合并区至少 1×1 且必须在表格范围内。
  if (doc.kind != TableKind.free) throw ArgumentError('仅自由表格支持合并单元格');
  // 起点不能为负，行列跨度至少为 1，否则不是有意义的矩形。
  if (row < 0 || col < 0 || rowSpan < 1 || colSpan < 1) {
    throw ArgumentError('合并区域无效');
  }
  // 合并区右下角超出当前表格范围时拒绝，不自动扩大表格。
  if (row + rowSpan > doc.rowCount || col + colSpan > doc.colCount) {
    throw ArgumentError('合并区域超出表格范围');
  }
  // 目标矩形与已有合并区重叠时拒绝，避免产生无法解释的嵌套合并。
  for (final MapEntry<String, List<int>> entry in doc.mergedCells.entries) {
    final List<int> origin = entry.key.split(',').map(int.parse).toList();
    final int otherRow = origin[0];
    final int otherCol = origin[1];
    final int otherRowEnd = otherRow + entry.value[0];
    final int otherColEnd = otherCol + entry.value[1];
    // 两个矩形相交即视为重叠，包括完全相同的重复合并。
    if (row < otherRowEnd &&
        otherRow < row + rowSpan &&
        col < otherColEnd &&
        otherCol < col + colSpan) {
      throw const FormatException('该区域与已有合并单元格重叠');
    }
  }
  final Map<String, List<int>> merged = <String, List<int>>{
    ...doc.mergedCells,
    '$row,$col': <int>[rowSpan, colSpan],
  };
  return doc.copyWith(mergedCells: merged);
}

/// 取消以 (row, col) 为左上角的合并区；不存在时原样返回。
TableDoc unmergeTableCells(TableDoc doc, int row, int col) {
  final String key = '$row,$col';
  // 没有对应合并区时无需生成新文档。
  if (!doc.mergedCells.containsKey(key)) return doc;
  final Map<String, List<int>> merged = <String, List<int>>{
    ...doc.mergedCells,
  }..remove(key);
  return doc.copyWith(mergedCells: merged);
}
// #endregion

// #region 元数据平移
/// 把合并区的行列下标按插入位置平移；插入点落在区域内部时跨度同步增大。
Map<String, List<int>> _shiftMerged(
  Map<String, List<int>> merged, {
  int? rowIndex,
  int rowDelta = 0,
  int? colIndex,
  int colDelta = 0,
}) {
  final Map<String, List<int>> result = <String, List<int>>{};
  // 逐项处理：先平移左上角，再按插入点是否在区域内调整跨度。
  for (final MapEntry<String, List<int>> entry in merged.entries) {
    final List<int> origin = entry.key.split(',').map(int.parse).toList();
    int row = origin[0];
    int col = origin[1];
    int rowSpan = entry.value[0];
    int colSpan = entry.value[1];
    // 行插入：起点在插入点之后整体后移；插入点落在区域内时跨度增大。
    if (rowIndex != null && rowDelta != 0) {
      // 起点位于插入点之后（含插入点）时整体后移。
      if (row >= rowIndex) {
        row += rowDelta;
      // 起点在插入点之前但区域跨过插入点时，把新增行计入合并跨度。
      } else if (row + rowSpan > rowIndex) {
        rowSpan += rowDelta;
      }
    }
    // 列插入同理：起点右移或区域内跨度增大。
    if (colIndex != null && colDelta != 0) {
      // 起点位于插入点之后（含插入点）时整体右移。
      if (col >= colIndex) {
        col += colDelta;
      // 起点在插入点之前但区域跨过插入点时，把新增列计入合并跨度。
      } else if (col + colSpan > colIndex) {
        colSpan += colDelta;
      }
    }
    result['$row,$col'] = <int>[rowSpan, colSpan];
  }
  return result;
}

/// 删除一行后修正合并区：区域从左上角开始收缩，起点在被删行之后的整体上移。
Map<String, List<int>> _deleteMergedRow(
  Map<String, List<int>> merged,
  int index,
) {
  final Map<String, List<int>> result = <String, List<int>>{};
  // 逐项调整：被删行在起点之前时上移，在区域内时跨度减一，跨度只剩一行时拆掉合并。
  for (final MapEntry<String, List<int>> entry in merged.entries) {
    final List<int> origin = entry.key.split(',').map(int.parse).toList();
    int row = origin[0];
    int rowSpan = entry.value[0];
    // 被删行位于合并区起点之后时起点上移一行。
    if (row > index) row -= 1;
    // 被删行落在合并区内部时跨度减一。
    if (index >= row && index < row + rowSpan) rowSpan -= 1;
    // 合并区已退化为一格或更小时取消合并，避免保留无意义的合并记录。
    if (rowSpan < 1 || (rowSpan == 1 && entry.value[1] == 1)) continue;
    result['$row,${origin[1]}'] = <int>[rowSpan, entry.value[1]];
  }
  return result;
}

/// 删除一列后修正合并区：规则与删行对称。
Map<String, List<int>> _deleteMergedCol(
  Map<String, List<int>> merged,
  int index,
) {
  final Map<String, List<int>> result = <String, List<int>>{};
  // 逐项调整：起点在删除列之后时左移，删除列在区域内时跨度减一。
  for (final MapEntry<String, List<int>> entry in merged.entries) {
    final List<int> origin = entry.key.split(',').map(int.parse).toList();
    int col = origin[1];
    int colSpan = entry.value[1];
    // 被删列位于合并区起点之后时起点左移一列。
    if (col > index) col -= 1;
    // 被删列落在合并区内部时跨度减一。
    if (index >= col && index < col + colSpan) colSpan -= 1;
    // 合并区已退化为一格或更小时取消合并。
    if (colSpan < 1 || (colSpan == 1 && entry.value[0] == 1)) continue;
    result['${origin[0]},$col'] = <int>[entry.value[0], colSpan];
  }
  return result;
}
// #endregion
