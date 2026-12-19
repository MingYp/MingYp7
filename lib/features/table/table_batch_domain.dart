// 职责：自由表格剪贴板文本解析、粘贴影响计算与行列副本，全部为纯数据变换。
// 对外入口：TableTextBlock.parse、TablePastePlan.build、encodeTableClipboard、duplicateTableAxis。
// 取舍：采用电子表格通用的 TSV 文字格式；超出原有 60×12 上限整批拒绝，不截掉用户数据。
//       粘贴只替换文字、保留目标排版；插入副本则保留源格全部排版，不自动写库。

import 'table_domain.dart';

// #region 文本块与解析
/// 剪贴板中的矩形文字块；不持有剪贴板或界面资源。
class TableTextBlock {
  // 只接收完成校验的矩阵，行与外层列表都冻结，保证预览与应用使用相同内容。
  TableTextBlock._(List<List<String>> source)
    : cells = List<List<String>>.unmodifiable(
        source.map((row) => List<String>.unmodifiable(row)),
      );

  /// 既有自由表格的尺寸上限，批量操作也不能绕过。
  static const int maxRows = 60;
  static const int maxCols = 12;

  /// 限制一次文本解析的工作量；超限明确拒绝，原表保持不变。
  static const int maxTextLength = 512 * 1024;

  /// 规范化后的矩形；短行补空格，应用时这些空格也属于替换范围。
  final List<List<String>> cells;

  /// 行列数供预览和边界判断共用，不能由界面另算一份。
  int get rowCount => cells.length;

  /// 所有行已补齐，因此第一行宽度就是整块宽度。
  int get colCount => cells.first.length;

  /// 解析制表符分列、换行分行的文本，兼容引号内换行、制表符及双引号转义。
  factory TableTextBlock.parse(String text) {
    // 在拆分或复制大字符串前限制体积，异常剪贴板不能持续占用内存。
    if (text.length > maxTextLength) {
      throw const FormatException('剪贴板文字超过 512 Ki 字符，请分批复制');
    }
    final String source = (text.startsWith('\uFEFF') ? text.substring(1) : text)
        .replaceAll('\r\n', '\n')
        .replaceAll('\r', '\n');
    // 真正空的剪贴板没有可粘贴范围；空字段组成的有效矩阵仍可用于清空文字。
    if (source.isEmpty) throw const FormatException('剪贴板没有可粘贴的文字');
    final List<List<String>> rows = <List<String>>[];
    List<String> row = <String>[];
    final StringBuffer field = StringBuffer();
    bool quoted = false;
    bool closedQuote = false;
    bool endedRow = false;

    // 一个字段只在边界处提交，保留空字段与原始空白，不擅自 trim 用户文字。
    void finishField() {
      row.add(field.toString());
      field.clear();
      closedQuote = false;
      // 超宽当场拒绝，不能把多余列悄悄裁掉。
      if (row.length > maxCols) {
        throw const FormatException('一次最多粘贴 12 列，请分批复制');
      }
    }

    // 只移除文本末尾分隔符形成的虚拟行，真实空白行仍作为粘贴内容保留。
    void finishRow() {
      finishField();
      rows.add(row);
      row = <String>[];
      // 行数也采用原有上限，超限整批失败而不是部分应用。
      if (rows.length > maxRows) {
        throw const FormatException('一次最多粘贴 60 行，请分批复制');
      }
    }

    // 逐字符区分字段边界与引号内正文，不能简单 split 后破坏多行单元格。
    for (int index = 0; index < source.length; index++) {
      final String char = source[index];
      // 引号范围内的制表符和换行属于同一格，双引号对还原为一个引号。
      if (quoted) {
        // 关闭引号与转义引号含义不同，依据下一字符判断。
        if (char == '"') {
          // 连续双引号是正文，不结束当前格。
          if (index + 1 < source.length && source[index + 1] == '"') {
            field.write('"');
            index++;
          } else {
            // 单个结束引号后只允许字段或行边界，避免容忍损坏的数据格式。
            quoted = false;
            closedQuote = true;
          }
        } else {
          // 引号内的其他字符原样保留，含换行和制表符。
          field.write(char);
        }
        endedRow = false;
        continue;
      }
      // 字段分隔符必须先处理，关闭引号后允许立即进入下一列。
      if (char == '\t') {
        finishField();
        endedRow = false;
      } else if (char == '\n') {
        // 实际换行结束当前行；末尾的一个行分隔符不会额外制造空白行。
        finishRow();
        endedRow = true;
      } else if (closedQuote) {
        // 格式有歧义时保留原表，不能猜测引号后的字符属于哪一格。
        throw const FormatException('单元格结束引号后有多余字符，请重新复制表格区域');
      } else if (char == '"' && field.isEmpty) {
        // 只有字段起点的引号才是包裹符；普通句子中间的引号按正文处理。
        quoted = true;
        endedRow = false;
      } else {
        // 没有分隔含义的字符属于当前格，连同空格一起保留。
        field.write(char);
        endedRow = false;
      }
    }
    // 未闭合引号不能被解释为有效表格，否则会合并或丢失后续行。
    if (quoted) throw const FormatException('剪贴板单元格的引号未闭合，请重新复制');
    // 无结尾换行时补交最后一行；以制表符结尾时也保留末尾空格。
    if (!endedRow) finishRow();
    int width = 1;
    // 短行补空格形成统一范围，使用户看到的预览和实际覆盖范围完全一致。
    for (final List<String> line in rows) {
      // 取最大行宽，不能只用第一行推断整块尺寸。
      if (line.length > width) width = line.length;
    }
    return TableTextBlock._(<List<String>>[
      // 只在已校验的上限内补齐，不扩大任意一行的原始数据。
      for (final List<String> line in rows)
        <String>[...line, ...List<String>.filled(width - line.length, '')],
    ]);
  }
}
// #endregion

// #region 粘贴计划
/// 一次粘贴的结果和覆盖数量；构建计划不修改原表，也不产生持久化副作用。
class TablePastePlan {
  // 结果与提示一并生成，防止确认后再算时使用另一份范围或内容。
  const TablePastePlan._(
    this.result,
    this.overwrittenCells,
    this.row,
    this.col,
  );

  /// 只替换目标文字的新草稿，排版与矩形外内容保持原样。
  final TableDoc result;

  /// 将被改写的非空文字格数量，空文本覆盖也会计入。
  final int overwrittenCells;

  /// 已确认的零基起点，编辑页用它同步可见选中格。
  final int row;
  final int col;

  /// 验证整个目标范围后一次生成草稿，必要时扩张到范围边缘，绝不部分粘贴。
  factory TablePastePlan.build(
    TableDoc doc,
    TableTextBlock block, {
    required int row,
    required int col,
  }) {
    // 课程表含独立课程对象，不接受自由文字批量操作。
    if (doc.kind != TableKind.free) throw ArgumentError('批量粘贴仅适用于自由表格');
    // 起点必须是当前表内的一格，不能因迟到坐标在远处制造空白区域。
    if (row < 0 || col < 0 || row >= doc.rowCount || col >= doc.colCount) {
      throw ArgumentError('粘贴起点不在当前表格内');
    }
    final int endRow = row + block.rowCount;
    final int endCol = col + block.colCount;
    // 超出可保存尺寸时全批拒绝；用户可以改起点或缩小来源范围。
    if (endRow > TableTextBlock.maxRows ||
        endCol > TableTextBlock.maxCols ||
        doc.rowCount > TableTextBlock.maxRows ||
        doc.colCount > TableTextBlock.maxCols) {
      throw const FormatException('粘贴范围超过 60 行或 12 列，请调整起点或分批复制');
    }
    final TableDoc expanded = doc.resized(
      rows: endRow > doc.rowCount ? endRow : doc.rowCount,
      cols: endCol > doc.colCount ? endCol : doc.colCount,
    );
    int overwritten = 0;
    final List<List<TableCellData>> next = <List<TableCellData>>[];
    // 一次遍历构建结果，比对每格反复 withCell 更省整表副本。
    for (int r = 0; r < expanded.rowCount; r++) {
      final List<TableCellData> line = <TableCellData>[];
      // 只有粘贴矩形内的格子改文字，其余格保留原值和排版。
      for (int c = 0; c < expanded.colCount; c++) {
        final TableCellData old = expanded.cellAt(r, c);
        // 空格也属于粘贴内容，不能因为来源为空而残留目标旧文字。
        if (r >= row && r < endRow && c >= col && c < endCol) {
          final String text = block.cells[r - row][c - col];
          // 只提示确实会改变的已有文字，不把同值粘贴误报为覆盖。
          if (old.text.isNotEmpty && old.text != text) overwritten++;
          // 粘贴沿用目标排版但作为普通文字，不能继承目标公式资格而意外执行外来算式。
          line.add(old.copyWith(text: text, isFormula: false));
        } else {
          // 矩形之外与本次操作无关，直接复用不可变格子。
          line.add(old);
        }
      }
      next.add(List<TableCellData>.unmodifiable(line));
    }
    return TablePastePlan._(
      expanded.copyWith(cells: List<List<TableCellData>>.unmodifiable(next)),
      overwritten,
      row,
      col,
    );
  }
}
// #endregion

// #region 行列副本与文本导出
/// 将文字矩阵编码为可回粘的 TSV；含分隔符、换行或引号的字段使用通用引号转义。
String encodeTableClipboard(List<List<String>> rows) {
  // 无行时没有可表示的数据，不能凭空制造一个空单元格。
  if (rows.isEmpty) return '';
  // 每个真实行都带结束符，最后一行即使全空也不会被解析器当成虚拟尾行丢掉。
  return '${rows.map((row) => row.map(_escapeClipboardField).join('\t')).join('\n')}\n';
}

// 必要时包裹字段，保证一个多行格在复制后仍能还原为同一格。
String _escapeClipboardField(String text) {
  // 普通文本无需加引号，方便粘到聊天或笔记中阅读。
  if (!text.contains(RegExp('[\t\r\n"]'))) return text;
  return '"${text.replaceAll('"', '""')}"';
}

/// 在指定行下方或列右侧插入完整副本；复制排版而不挤掉原有行列。
TableDoc duplicateTableAxis(
  TableDoc doc, {
  required int index,
  required bool row,
}) {
  // 课程数据不能被自由表格操作意外改写。
  if (doc.kind != TableKind.free) throw ArgumentError('行列复制仅适用于自由表格');
  final int length = row ? doc.rowCount : doc.colCount;
  final int limit = row ? TableTextBlock.maxRows : TableTextBlock.maxCols;
  // 校验冻结快照的坐标与新尺寸，达到上限时不创建被截断的副本。
  if (index < 0 || index >= length) throw ArgumentError('待复制的行列已不存在');
  // 在上限处拒绝插入，原有末行或末列必须完整保留。
  if (length >= limit) throw const FormatException('已达到表格行列上限，不能再插入副本');
  final int rows = doc.rowCount + (row ? 1 : 0);
  final int cols = doc.colCount + (row ? 0 : 1);
  final List<List<TableCellData>> cells = <List<TableCellData>>[];
  // 新坐标只在插入位置之后偏移；插入位置映射回源行或源列。
  for (int r = 0; r < rows; r++) {
    final int sourceRow = row && r > index ? r - 1 : r;
    final List<TableCellData> line = <TableCellData>[];
    // 完整复用格子的文字和排版，不把行列复制降格为纯文本粘贴。
    for (int c = 0; c < cols; c++) {
      final int sourceCol = !row && c > index ? c - 1 : c;
      line.add(doc.cellAt(sourceRow, sourceCol));
    }
    cells.add(List<TableCellData>.unmodifiable(line));
  }
  return doc.copyWith(
    rowCount: rows,
    colCount: cols,
    cells: List<List<TableCellData>>.unmodifiable(cells),
  );
}
// #endregion
