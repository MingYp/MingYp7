// 职责：自由表格双向滚动与冻结表头/首列，独立保留滚动控制器。
// 对外入口：TableFrozenGrid；单元格编辑交回父页，不持久化内容。
// 取舍：当前容量最多60×12，以四块同步位移渲染固定区；不引入大型网格依赖。

import 'package:flutter/material.dart';

/// 冻结层和正文复用相同尺寸与构建器，避免滚动后坐标错位。
class TableFrozenGrid extends StatefulWidget {
  /// 表头指第一数据行，首列指第一数据列，坐标轴始终固定。
  const TableFrozenGrid({
    super.key,
    required this.rows,
    required this.widths,
    required this.freezeRow,
    required this.freezeCol,
    required this.cell,
    required this.axis,
    this.seekRevision = 0,
    this.seekRow = 0,
    this.seekCol = 0,
  });
  final int rows;
  final List<double> widths;
  final bool freezeRow;
  final bool freezeCol;
  final Widget Function(int, int) cell;
  final Widget Function(String, int, bool) axis;
  final int seekRevision, seekRow, seekCol;

  /// 滚动控制器只属于本表视图，不被父页每次编辑重建。
  @override
  State<TableFrozenGrid> createState() => _TableFrozenGridState();
}

/// 监听真实滚动偏移驱动冻结层，不产生第二套可冲突的滚动位置。
class _TableFrozenGridState extends State<TableFrozenGrid> {
  final ScrollController _horizontal = ScrollController();
  final ScrollController _vertical = ScrollController();

  /// 只有显式查找定位事件才跳转，普通编辑重绘保留用户手动滚动位置。
  @override
  void didUpdateWidget(covariant TableFrozenGrid oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 结果和尺寸要先完成布局，才能依据真实滚动范围限制目标偏移。
    if (oldWidget.seekRevision != widget.seekRevision) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _seek());
    }
  }

  /// 命中格滚到冻结区域之外；首行/首列自身被冻结时保持其在固定区域可见。
  void _seek() {
    // 路由已结束或视图尚无滚动位置时不访问失效控制器。
    if (!mounted || !_horizontal.hasClients || !_vertical.hasClients) return;
    final col = widget.seekCol.clamp(0, widget.widths.length - 1);
    final row = widget.seekRow.clamp(0, widget.rows - 1);
    final left = widget.widths.take(col).fold<double>(0, (a, b) => a + b);
    final x = left - (widget.freezeCol ? widget.widths.first : 0);
    final y = row * 68.0 - (widget.freezeRow ? 68.0 : 0.0);
    _horizontal.jumpTo(x.clamp(0.0, _horizontal.position.maxScrollExtent));
    _vertical.jumpTo(y.clamp(0.0, _vertical.position.maxScrollExtent));
  }

  /// 滚动位置随组件释放，不影响文档内容或保存状态。
  @override
  void dispose() {
    _horizontal.dispose();
    _vertical.dispose();
    super.dispose();
  }

  /// 生成带边框和不透明背景的格，冻结层不会透出后方重叠文字。
  Widget _box(int row, int col) => SizedBox(
    width: col < 0 ? 44 : widget.widths[col],
    height: row < 0 ? 48 : 68,
    child: DecoratedBox(
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surface,
        border: Border.all(
          color: Theme.of(context).colorScheme.outlineVariant,
          width: 0.5,
        ),
      ),
      child: row < 0
          ? widget.axis(
              col < 0 ? '' : String.fromCharCode(65 + col),
              col,
              false,
            )
          : col < 0
          ? widget.axis('${row + 1}', row, true)
          : widget.cell(row, col),
    ),
  );

  /// 全宽行同时用于主区域和冻结表头，所有列宽只取调用方同一份快照。
  Widget _row(int row) => Row(
    children: <Widget>[
      _box(row, -1),
      // 各区域按同一列顺序和宽度生成，滚动冻结层不会错位。
      for (int col = 0; col < widget.widths.length; col++) _box(row, col),
    ],
  );

  /// 冻结横条只接受自身命中的点击，不拦截条外正文滚动与编辑。
  @override
  Widget build(BuildContext context) {
    final double totalWidth =
        44 + widget.widths.fold<double>(0, (a, b) => a + b);
    final double totalHeight = 48.0 + widget.rows * 68;
    final double fixedHeight = 48 + (widget.freezeRow ? 68 : 0);
    final double fixedWidth = 44 + (widget.freezeCol ? widget.widths.first : 0);
    return ClipRect(
      child: Stack(
        children: <Widget>[
          Positioned.fill(
            child: SingleChildScrollView(
              controller: _horizontal,
              scrollDirection: Axis.horizontal,
              child: SizedBox(
                width: totalWidth,
                child: SingleChildScrollView(
                  controller: _vertical,
                  child: Column(
                    children: <Widget>[
                      _row(-1),
                      // 按真实行数生成，尺寸调整后不会残留已删除行。
                      for (int row = 0; row < widget.rows; row++) _row(row),
                    ],
                  ),
                ),
              ),
            ),
          ),
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            height: fixedHeight,
            child: ClipRect(
              child: AnimatedBuilder(
                animation: _horizontal,
                builder: (context, child) => OverflowBox(
                  alignment: Alignment.topLeft,
                  minWidth: totalWidth,
                  maxWidth: totalWidth,
                  child: Transform.translate(
                    offset: Offset(
                      -(_horizontal.hasClients ? _horizontal.offset : 0.0),
                      0,
                    ),
                    child: Column(
                      children: <Widget>[
                        _row(-1),
                        // 仅用户启用时额外固定第一数据行。
                        if (widget.freezeRow) _row(0),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
          Positioned(
            top: 0,
            left: 0,
            bottom: 0,
            width: fixedWidth,
            child: ClipRect(
              child: AnimatedBuilder(
                animation: _vertical,
                builder: (context, child) => OverflowBox(
                  alignment: Alignment.topLeft,
                  minHeight: totalHeight,
                  maxHeight: totalHeight,
                  child: Transform.translate(
                    offset: Offset(
                      0,
                      -(_vertical.hasClients ? _vertical.offset : 0.0),
                    ),
                    child: Column(
                      children: <Widget>[
                        Row(
                          children: <Widget>[
                            _box(-1, -1),
                            // 启用首列冻结才绘制此列，坐标轴始终保留。
                            if (widget.freezeCol) _box(-1, 0),
                          ],
                        ),
                        // 固定首列使用同样行高，字号变化不靠估算同步。
                        for (int row = 0; row < widget.rows; row++)
                          Row(
                            children: <Widget>[
                              _box(row, -1),
                              // 固定首列逐行使用原单元格构建器，编辑身份仍一致。
                              if (widget.freezeCol) _box(row, 0),
                            ],
                          ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
          Positioned(
            top: 0,
            left: 0,
            width: fixedWidth,
            height: fixedHeight,
            child: Column(
              children: <Widget>[
                Row(
                  children: <Widget>[
                    _box(-1, -1),
                    // 交叉区启用时补首列表头，避免横向滚动露出底层文本。
                    if (widget.freezeCol) _box(-1, 0),
                  ],
                ),
                // 左上交叉区固定在两轴之上，表头/首列不会彼此遮住。
                if (widget.freezeRow)
                  Row(
                    children: <Widget>[
                      _box(0, -1),
                      // 同时冻结时绘制左上数据格，覆盖两条固定带的交叉。
                      if (widget.freezeCol) _box(0, 0),
                    ],
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
