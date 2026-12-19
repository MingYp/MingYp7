// ─────────────────────────────────────────────────────────────
// 文件：lib/features/table/table_editor_page.dart
// 职责：自由表格编辑页——单格/批量粘贴、行列复制、选区统计/排序、撤销重做与名称尺寸编辑。
// 对外入口：TableEditorPage（列表页按表格类型分发到这里）。
// 取舍：修改先留内存，显式保存才写库；离页确认放弃，提交期间锁定编辑，
//       避免异步保存返回的旧快照覆盖新输入；撤销只作用于本页草稿，不自动改写已保存内容。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'dart:async';
import 'dart:convert';

import 'package:sqflite/sqflite.dart';

import 'table_draft_guard.dart';
import 'table_analysis_page.dart';
import 'table_batch_domain.dart';
import 'table_colors.dart';
import 'table_cell_editor.dart';
import 'table_chart_page.dart';
import 'table_dialogs.dart';
import 'table_domain.dart';
import 'table_edit_domain.dart';
import 'table_paste_dialog.dart';
import 'table_repository.dart';
import 'table_database.dart';
import 'table_grid.dart';
import 'table_find_page.dart';
import 'table_image_export.dart';
import 'table_formula_domain.dart';
import 'table_row_ops_domain.dart';
import 'table_structure_dialogs.dart';

// #region 页面
/// 自由表格编辑页。
class TableEditorPage extends StatefulWidget {
  /// 使用打开时的快照初始化编辑器，未保存修改不回写调用方。
  const TableEditorPage({super.key, required this.doc});

  /// 打开时的表格快照；页面内部持有可修改副本。
  final TableDoc doc;

  /// 创建自由表格编辑页状态；内存副本与保存状态都活在下面那个 State 里。
  @override
  State<TableEditorPage> createState() => _TableEditorPageState();
}

/// 自由表格编辑页的状态：持有一份内存副本，编辑全在内存里，保存时整表写库。
///
/// 所有增删行列、改文字、设底色与对齐都只改内存快照；
/// 只有点保存才落盘，所以取消返回不会留下半截修改。
class _TableEditorPageState extends State<TableEditorPage> {
  // 内存快照：所有编辑先改这里，保存时才写库。
  late TableDoc _doc = widget.doc;
  TableDoc? _formulaSource;
  TableFormulaEvaluator? _formulaEvaluator;

  /// 每份不可变草稿共用依赖缓存，避免绘制每格时重新计算整张表的公式链。
  TableFormulaEvaluator get _formulas {
    // 只有正文对象变化才失效，列宽或冻结切换不重复求值。
    if (!identical(_formulaSource, _doc)) {
      _formulaSource = _doc;
      _formulaEvaluator = TableFormulaEvaluator(_doc);
    }
    return _formulaEvaluator!;
  }

  /// 当前筛选条件：列下标与关键词；关键词为空表示不筛选。
  TableFilterSpec get _filter =>
      TableFilterSpec(column: _doc.filterColumn, keyword: _doc.filterValue);

  /// 当前应显示的行（已排除隐藏行与不满足筛选的行）。
  List<int> get _visibleRows => tableVisibleRows(
    _doc,
    _filter,
    TableFormulaEvaluatorAdapter(_formulas),
  );

  /// 当前应显示的列（已排除隐藏列）。
  List<int> get _visibleCols => tableVisibleCols(_doc);

  /// 查找包含指定格子的合并区；返回左上角坐标与跨度，不在任何合并区时返回 null。
  ({int row, int col, int rowSpan, int colSpan})? _mergeCovering(int row, int col) {
    // 逐项检查合并区是否覆盖目标格，找到即返回，避免叠加判断。
    for (final MapEntry<String, List<int>> entry in _doc.mergedCells.entries) {
      final List<int> origin = entry.key.split(',').map(int.parse).toList();
      final int originRow = origin[0];
      final int originCol = origin[1];
      final int rowSpan = entry.value[0];
      final int colSpan = entry.value[1];
      // 目标格落在左上角起 rowSpan × colSpan 的矩形内即属于该合并区。
      if (row >= originRow &&
          row < originRow + rowSpan &&
          col >= originCol &&
          col < originCol + colSpan) {
        return (
          row: originRow,
          col: originCol,
          rowSpan: rowSpan,
          colSpan: colSpan,
        );
      }
    }
    return null;
  }

  /// 打开结构管理弹窗并应用所选动作；只改内存草稿并记入撤销栈，不自动保存。
  Future<void> _structureActions() => _runEdit('表格结构操作失败', () async {
    final TableStructureAction? action = await showTableStructureDialog(
      context,
      doc: _doc,
      selectedRow: _selectedRow,
      selectedCol: _selectedCol,
    );
    // 用户关闭弹窗或页面已销毁时不做任何修改。
    if (!mounted || action == null) return;
    try {
      // 按动作类型调用对应纯变换函数，结果统一经 _applyDoc 记入一步撤销。
      switch (action) {
        // 在指定位置插入若干空行或空列，原数据与元数据整体平移。
        case InsertAxisAction():
          _applyDoc(
            action.row
                ? insertTableRows(_doc, action.index, count: action.count)
                : insertTableCols(_doc, action.index, count: action.count),
          );
        // 删除指定行或列，同时修正隐藏标记、合并区与筛选列。
        case DeleteAxisAction():
          _applyDoc(
            action.row
                ? deleteTableRows(_doc, action.index)
                : deleteTableCols(_doc, action.index),
          );
        // 隐藏只改标签集合，原格子的内容、批注与公式完全保留。
        case HideAxisAction():
          _applyDoc(
            action.row
                ? _doc.copyWith(
                    hiddenRows: <int>{
                      ..._doc.hiddenRows,
                      // 隐藏时把目标行下标加入隐藏集合。
                      if (action.hidden) action.index,
                    }..removeWhere((int row) => !action.hidden && row == action.index),
                  )
                : _doc.copyWith(
                    hiddenCols: <int>{
                      ..._doc.hiddenCols,
                      // 隐藏时把目标列下标加入隐藏集合。
                      if (action.hidden) action.index,
                    }..removeWhere((int col) => !action.hidden && col == action.index),
                  ),
          );
        // 取消全部隐藏：行与列都恢复显示，内容不变。
        case UnhideAllAction():
          _applyDoc(
            _doc.copyWith(
              hiddenRows: const <int>{},
              hiddenCols: const <int>{},
            ),
          );
        // 合并指定矩形；越界或重叠时会抛出异常，由下方 catch 提示而不改草稿。
        case MergeCellsAction():
          _applyDoc(
            mergeTableCells(
              _doc,
              row: action.row,
              col: action.col,
              rowSpan: action.rowSpan,
              colSpan: action.colSpan,
            ),
          );
        // 取消以该格为左上角的合并区，被覆盖的格子内容重新可见。
        case UnmergeCellsAction():
          _applyDoc(unmergeTableCells(_doc, action.row, action.col));
      }
      _message('已更新表格结构，可撤销；仍需保存');
    } on FormatException catch (error) {
      // 纯变换拒绝的业务原因（重叠、达上限等）直接展示，不改动草稿。
      _message(error.message);
    } on ArgumentError {
      // 参数错误属于无效的坐标或尺寸，提示用户重新选择，不写入草稿。
      _message('无法执行该结构操作，请重新选择位置或尺寸');
    }
  });

  /// 打开筛选弹窗并应用筛选；关键词为空等价于取消筛选。
  Future<void> _filterRows() => _runEdit('筛选失败', () async {
    final TableFilterSpec? spec = await showTableFilterDialog(
      context,
      doc: _doc,
      selectedCol: _selectedCol,
    );
    // 用户取消弹窗时保持当前筛选条件。
    if (!mounted || spec == null) return;
    _applyDoc(
      _doc.copyWith(filterColumn: spec.column, filterValue: spec.keyword),
    );
    _message(
      spec.active
          ? '已按 ${String.fromCharCode(65 + spec.column)} 列筛选，仅显示包含「${spec.keyword}」的行'
          : '已取消筛选',
    );
  });

  /// 打开列下拉选项弹窗并应用所选列的固定值列表；空列表表示取消该列限制。
  Future<void> _editColumnOptions() => _runEdit('列选项设置失败', () async {
    final (int, List<String>)? result = await showTableColumnOptionsDialog(
      context,
      doc: _doc,
      selectedCol: _selectedCol,
      selectedRow: _selectedRow,
    );
    // 用户取消弹窗时保持原有列选项不变。
    if (!mounted || result == null) return;
    final Map<int, List<String>> next = <int, List<String>>{
      ..._doc.columnOptions,
    };
    // 空列表表示取消该列限制：直接移除键，避免存档写入无意义空列表。
    if (result.$2.isEmpty) {
      next.remove(result.$1);
    // 非空选项写入该列，替换该列原有设置。
    } else {
      next[result.$1] = List<String>.unmodifiable(result.$2);
    }
    _applyDoc(_doc.copyWith(columnOptions: next));
    _message(
      result.$2.isEmpty
          ? '已取消 ${String.fromCharCode(65 + result.$1)} 列的下拉限制'
          : '已设置 ${String.fromCharCode(65 + result.$1)} 列下拉选项（${result.$2.length} 项），可撤销；仍需保存',
    );
  });

  /// 清除当前筛选并恢复全部未隐藏的行/列；只改视图条件，不动任何格子内容。
  void _clearFilterAndUnhide() {
    _applyDoc(
      _doc.copyWith(
        filterColumn: -1,
        filterValue: '',
        hiddenRows: const <int>{},
        hiddenCols: const <int>{},
      ),
    );
    _message('已取消筛选并显示全部行列');
  }

  /// 打开单元格批注列表；点击一条批注后打开该格继续编辑。
  Future<void> _openComments() async {
    // 正在保存、离页确认或弹窗操作中时不叠加打开批注列表。
    if (_locked) return;
    final (int, int)? target = await showTableCommentsDialog(context, doc: _doc);
    // 用户关闭列表或选择空列表时不打开编辑弹窗。
    if (!mounted || target == null) return;
    _message('已定位到 ${String.fromCharCode(65 + target.$2)}${target.$1 + 1} 的批注');
    await _editCell(target.$1, target.$2);
  }

  /// 把当前选中格的底色、对齐与字号存入格式刷；再点一次同一按钮可取消。
  void _toggleFormatPainter() {
    // 切换格式刷状态：首次点击复制当前格样式，再点一次取消。
    setState(() {
      _formatClipboard = _formatClipboard == null
          ? _doc.cellAt(_selectedRow, _selectedCol)
          : null;
    });
    _message(
      _formatClipboard == null
          ? '已取消格式刷'
          : '格式刷已就绪：点击目标格子即可套用底色、对齐与字号（用后自动关闭）',
    );
  }

  /// 把格式刷中的排版套用到目标格并关闭格式刷；不改目标格的文字、公式与批注。
  void _paintFormat(int row, int col) {
    final TableCellData? source = _formatClipboard;
    // 没有格式快照时不做任何修改，交给普通编辑流程处理。
    if (source == null) return;
    _applyDoc(
      _doc.withCell(row, col, copyTableCellFormat(source, _doc.cellAt(row, col))),
    );
    // 格式刷用后自动关闭，避免后续正常点击被误当成套用格式。
    setState(() => _formatClipboard = null);
    _message('已套用格式到 ${String.fromCharCode(65 + col)}${row + 1}，可撤销；仍需保存');
  }

  // 已提交内容的比较基线，只有保存成功才推进，用来判断离页是否需确认。
  late String _savedContent = tableContentKey(widget.doc);
  bool _saving = false;
  // 弹窗和剪贴板读取共用锁，冻结预览期间的目标文档，避免异步覆盖新编辑。
  bool _working = false;
  final List<TableDoc> _undo = <TableDoc>[];
  final List<TableDoc> _redo = <TableDoc>[];
  // 会话历史有界，避免长时间编辑积累无上限的整表快照。
  static const int _historyLimit = 50;
  int _selectedRow = 0;
  int _selectedCol = 0;
  bool _freezeRow = false;
  bool _freezeCol = false;
  List<double> _widths = <double>[];
  bool _viewLoading = true;
  bool _viewReady = false;
  int _seekRevision = 0;
  // 格式刷：非空时下一次点击格子只复制排版，不打开编辑弹窗；用后自动关闭。
  TableCellData? _formatClipboard;

  /// 视图偏好与正文独立读取，不因打开表格就改写 cells 或保存基线。
  @override
  void initState() {
    super.initState();
    unawaited(_loadView());
  }

  /// 旧表没有视图偏好时沿用112宽和不冻结，异常只提示不覆盖存档。
  Future<void> _loadView() async {
    // 读取完成前不允许提交视图偏好，防止旧读取覆盖用户刚保存的设置。
    if (mounted) setState(() => _viewLoading = true);
    // 视图偏好独立容错，失败不妨碍正文读取但禁止默认偏好覆盖旧值。
    try {
      final db = await TableDatabase.instance();
      final rows = await db.query(
        'table_view_settings',
        where: 'sheet_id = ?',
        whereArgs: <Object?>[_doc.id],
      );
      // 初次创建没有偏好，原有编辑流程无需等待。
      if (!mounted) return;
      // 空档案也是成功读取，可在默认样式基础上明确设置。
      if (rows.isEmpty) {
        _viewReady = true;
        return;
      }
      final data = (jsonDecode(rows.single['value'] as String) as Map)
          .cast<String, Object?>();
      // 冻结状态与列宽同批应用，布局不会短暂使用两套尺寸。
      setState(() {
        _freezeRow = data['freezeRow'] == true;
        _freezeCol = data['freezeCol'] == true;
        _widths = (data['widths'] as List)
            .map((value) => (value as num).toDouble().clamp(72.0, 320.0))
            .toList();
        _viewReady = true;
      });
    } // 偏好失败只报告视图问题，保留当前文档供用户继续编辑。
    catch (error) {
      // 视图损坏不冒充正文错误，保留完整表格供继续编辑和导出。
      _message('表格视图设置读取失败：$error');
    } finally {
      // 失败可重读，但在成功之前禁止用默认值覆盖原偏好。
      if (mounted) setState(() => _viewLoading = false);
    }
  }

  /// 当前列宽超出已存偏好时使用默认值，新加列不会索引越界。
  List<double> get _columnWidths => List<double>.generate(
    _doc.colCount,
    (index) => index < _widths.length ? _widths[index] : 112,
  );

  /// 视图设置即时保存，明确与正文右上角手动保存区分。
  Future<void> _viewSettings() => _runEdit('视图设置未保存', () async {
    bool row = _freezeRow;
    bool col = _freezeCol;
    final widths = _columnWidths;
    final bool? save = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, update) => AlertDialog(
          title: const Text('冻结与列宽'),
          content: SizedBox(
            width: 480,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  const Text('视图设置点“应用”立即保存，不提交正文草稿；第一数据行作为表头。'),
                  SwitchListTile(
                    title: const Text('冻结第一行表头'),
                    value: row,
                    onChanged: (value) {
                      // 只预改弹窗草稿，取消不改变当前视图。
                      update(() => row = value);
                    },
                  ),
                  SwitchListTile(
                    title: const Text('冻结第一列'),
                    value: col,
                    onChanged: (value) {
                      // 固定首列与表头可独立选择，不影响表格数据。
                      update(() => col = value);
                    },
                  ),
                  // 当前真实列逐项设宽，范围确保小屏仍能至少显示坐标与一个数据格。
                  for (int index = 0; index < widths.length; index++)
                    Column(
                      children: <Widget>[
                        Text(
                          '${String.fromCharCode(65 + index)} 列：${widths[index].round()}',
                        ),
                        Slider(
                          value: widths[index],
                          min: 72,
                          max: 320,
                          divisions: 31,
                          onChanged: (value) {
                            // 宽度只用于布局，不改变原文换行字符或排版字号。
                            update(() => widths[index] = value);
                          },
                        ),
                      ],
                    ),
                ],
              ),
            ),
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('应用'),
            ),
          ],
        ),
      ),
    );
    // 未确认不保存视图，也不改变正文脏标记。
    if (save != true || !mounted) return;
    final db = await TableDatabase.instance();
    await db.insert('table_view_settings', <String, Object?>{
      'sheet_id': _doc.id,
      'value': jsonEncode({
        'freezeRow': row,
        'freezeCol': col,
        'widths': widths,
      }),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    // 写成功才替换当前视图，失败保留原偏好。
    if (mounted)
      // 数据库写入成功后才应用视图，失败保持已保存样式。
      setState(() {
        _freezeRow = row;
        _freezeCol = col;
        _widths = widths;
      });
  });

  /// 查找结果回到编辑页选中命中格；替换结果作为一条可撤销草稿。
  Future<void> _findReplace() => _runEdit('查找替换失败', () async {
    final result = await Navigator.of(context)
        .push<({TableDoc doc, int row, int col})>(
          MaterialPageRoute(builder: (_) => TableFindPage(doc: _doc)),
        );
    // 普通返回不改变草稿，命中定位与替换都只作用于当前文档。
    if (result == null || !mounted) return;
    _applyDoc(result.doc);
    // 定位代次与选中格一起发布，网格布局后才按真实滚动范围跳转。
    setState(() {
      _selectedRow = result.row;
      _selectedCol = result.col;
      _seekRevision++;
    });
    _message(
      '已选中 ${String.fromCharCode(65 + result.col)}${result.row + 1}；替换后仍需保存',
    );
  });

  // 保存、弹窗和剪贴板任务互斥，禁用状态与函数入口统一使用这一个判断。
  bool get _locked => _saving || _working;

  // 用户可见的异常留在编辑页，剪贴板不可用也不能丢掉当前草稿。
  void _message(String text) {
    // 页面结束后不再访问路由所属的提示器。
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  // 每次确认的编辑作为一步历史；相同内容不占撤销名额，也不清空可重做记录。
  void _applyDoc(TableDoc next) {
    // 无变化时保持当前历史分支，避免重复粘贴制造空操作。
    if (tableContentKey(next) == tableContentKey(_doc)) return;
    // 草稿、历史和选中位置一起推进，界面不会短暂指向已删除的行列。
    setState(() {
      _undo.add(_doc);
      // 最旧快照超限才丢弃，最新的 50 步始终可撤销。
      if (_undo.length > _historyLimit) _undo.removeAt(0);
      _redo.clear();
      _doc = next;
      _selectedRow = _selectedRow.clamp(0, _doc.rowCount - 1);
      _selectedCol = _selectedCol.clamp(0, _doc.colCount - 1);
    });
  }

  // 撤销与重做只替换内容，保留当前持久化身份和时间，防止首次保存后再撤销产生副本。
  void _restore({required bool redo}) {
    final List<TableDoc> source = redo ? _redo : _undo;
    final List<TableDoc> target = redo ? _undo : _redo;
    // 没有历史或正在确认/提交时不响应旧按钮回调。
    if (_locked || source.isEmpty) return;
    // 历史切换与坐标收缩是同一步界面更新；已保存基线保持不动。
    setState(() {
      target.add(_doc);
      _doc = source.removeLast().copyWith(
        id: _doc.id,
        updatedAt: _doc.updatedAt,
      );
      _selectedRow = _selectedRow.clamp(0, _doc.rowCount - 1);
      _selectedCol = _selectedCol.clamp(0, _doc.colCount - 1);
    });
  }

  // 弹窗/剪贴板流程从入口持锁至完成，底层草稿在确认期间保持冻结。
  Future<void> _runEdit(String failure, Future<void> Function() action) async {
    // 同步防重入，不依赖按钮下一帧才禁用。
    if (_locked || !mounted) return;
    // 先占锁再等待，系统剪贴板或对话框返回时仍使用同一份目标草稿。
    setState(() => _working = true);
    // 所有平台错误统一反馈，避免菜单的未等待 Future 泄漏异常。
    try {
      await action();
    } catch (error) {
      // 格式错误直接展示中文原因，其他异常保留细节供用户重试或反馈。
      _message('$failure：${error is FormatException ? error.message : error}');
    } finally {
      // 取消、失败与成功都解锁；销毁后不再触碰 State。
      if (mounted) setState(() => _working = false);
    }
  }

  // 名称与内容一起保存；成功后用库返回的快照替换本地，拿到最新更新时间。
  Future<void> _save() async {
    // 同一次提交只接受一次点击；提交内容在异步读库前冻结。
    if (_locked) return;
    final TableDoc draft = _doc;
    // 锁住整页，确保保存结果回来前没有新的单元格或排版改动。
    setState(() => _saving = true);
    // 存储失败与成功分开处理，历史和草稿在失败时均保留。
    try {
      final TableDoc saved = draft.id > 0
          ? await TableRepository.update(draft)
          : await TableRepository.insert(draft);
      // 页面已卸载时不更新界面；写入本身已经由仓库完成。
      if (!mounted) return;
      // 只有提交成功才推进基线；失败后离页仍会提醒保留当前修改。
      setState(() {
        _doc = saved;
        _savedContent = tableContentKey(saved);
        _saving = false;
      });
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('已保存')));
    } catch (error) {
      // 保存失败保留内存草稿，允许用户修改后重试。
      if (!mounted) return;
      // 失败只释放提交锁，草稿内容与已保存基线都不推进。
      setState(() => _saving = false);
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('保存失败：$error')));
    }
  }

  // 改名只改内存快照，随保存一起落库。
  Future<void> _rename() => _runEdit('重命名失败', () async {
    final String? name = await askSheetName(context, initial: _doc.name);
    // 取消或离页不应用迟到结果，名称修改也作为一步可撤销草稿。
    if (name == null || !mounted) return;
    _applyDoc(_doc.copyWith(name: name));
  });

  /// 缩减前冻结目标尺寸并说明受影响的格子，确认期间不修改原矩阵。
  Future<void> _resize({int? rows, int? cols}) => _runEdit('调整表格失败', () async {
    final int nextRows = rows ?? _doc.rowCount;
    final int nextCols = cols ?? _doc.colCount;
    final bool confirmed = await confirmTableResize(
      context,
      _doc,
      rows: nextRows,
      cols: nextCols,
    );
    // 用户取消或页面结束时保留原内容，不能把确认关闭误当成同意。
    if (!mounted || !confirmed) return;
    // 尺寸与被删内容放在同一历史快照中，撤销可以完整找回排版和文字。
    _applyDoc(_doc.resized(rows: nextRows, cols: nextCols));
  });

  /// 单格确认后写回整表草稿；下一格按行优先推进，不自动保存或扩张表格。
  Future<void> _editCell(int row, int col) => _runEdit('编辑单元格失败', () async {
    // 仅用户明确选择下一格才循环；取消和末格确认都会结束本次录入。
    while (mounted) {
      // 选中位置随连续录入移动，为后续粘贴提供可见的默认起点。
      setState(() {
        _selectedRow = row;
        _selectedCol = col;
      });
      final bool canNext = col + 1 < _doc.colCount || row + 1 < _doc.rowCount;
      final TableCellEditResult? result = await showDialog<TableCellEditResult>(
        context: context,
        builder: (_) => TableCellEditor(
          cell: _doc.cellAt(row, col),
          row: row,
          col: col,
          canNext: canNext,
          document: _doc,
        ),
      );
      // 取消只放弃当前格弹窗输入，之前已确认的格子仍留在整表草稿。
      if (!mounted || result == null) return;
      _applyDoc(_doc.withCell(row, col, result.cell));
      // 确定结束编辑，只有明确的下一格意图才继续。
      if (!result.next || !canNext) return;
      col++;
      // 到行末进入下一行第一格，不绕回表首，也不新建空行。
      if (col >= _doc.colCount) {
        row++;
        col = 0;
      }
    }
  });

  // 冻结剪贴板文字后先预览，整块作为一步撤销记录；不自动保存。
  Future<void> _paste({int? row, int? col}) => _runEdit('粘贴失败', () async {
    final ClipboardData? data = await Clipboard.getData(Clipboard.kTextPlain);
    // 页面已结束时不再解析内容或打开预览弹窗。
    if (!mounted) return;
    final TableTextBlock block = TableTextBlock.parse(data?.text ?? '');
    final TablePastePlan? plan = await showTablePasteDialog(
      context,
      doc: _doc,
      block: block,
      row: row ?? _selectedRow,
      col: col ?? _selectedCol,
    );
    // 取消只丢弃本次预览，表格、历史和已保存基线都保持原样。
    if (!mounted || plan == null) return;
    _applyDoc(plan.result);
    // 用户可能在预览中改了起点，确认后高亮实际位置，供下一次操作复用。
    setState(() {
      _selectedRow = plan.row;
      _selectedCol = plan.col;
    });
    _message('已粘贴 ${block.rowCount} 行 × ${block.colCount} 列，可撤销；仍需保存');
  });

  // 点行号或列号选择纯文本复制或插入副本，两个动作的排版语义明确分开。
  Future<void> _axisActions({required int index, required bool row}) =>
      _runEdit('复制失败', () async {
        final String label = row
            ? '第 ${index + 1} 行'
            : '${String.fromCharCode(65 + index)} 列';
        final bool canInsert = row
            ? _doc.rowCount < TableTextBlock.maxRows
            : _doc.colCount < TableTextBlock.maxCols;
        final String? action = await showModalBottomSheet<String>(
          context: context,
          builder: (BuildContext sheetContext) => SafeArea(
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  ListTile(title: Text(label)),
                  ListTile(
                    leading: const Icon(Icons.copy),
                    title: const Text('复制文本'),
                    subtitle: const Text('可粘贴到本表、其他表格或其他应用'),
                    onTap: () => Navigator.of(sheetContext).pop('text'),
                  ),
                  ListTile(
                    leading: const Icon(Icons.copy_all_outlined),
                    title: Text(row ? '在下方插入副本' : '在右侧插入副本'),
                    subtitle: Text(
                      canInsert ? '保留文字、底色、对齐和字号；可撤销' : '已达行列上限，仍可复制文本',
                    ),
                    enabled: canInsert,
                    onTap: () => Navigator.of(sheetContext).pop('insert'),
                  ),
                ],
              ),
            ),
          ),
        );
        // 关闭菜单不改变原表；整个确认流程仍持有编辑锁。
        if (!mounted || action == null) return;
        // 插入副本不覆盖相邻行列，保持原有全部内容。
        if (action == 'insert') {
          _applyDoc(duplicateTableAxis(_doc, index: index, row: row));
          _message('已插入副本，可撤销；仍需保存');
          return;
        }
        final List<List<String>> text = row
            ? <List<String>>[
                // 一行按列顺序输出，包含空格，保证回粘时列对齐。
                <String>[
                  for (int c = 0; c < _doc.colCount; c++)
                    _doc.cellAt(index, c).text,
                ],
              ]
            : <List<String>>[
                // 一列按行输出，不借由格式化后的显示文字改变原值。
                for (int r = 0; r < _doc.rowCount; r++)
                  <String>[_doc.cellAt(r, index).text],
              ];
        await Clipboard.setData(
          ClipboardData(text: encodeTableClipboard(text)),
        );
        _message('已复制：$label（文字）');
      });

  // 在冻结草稿上查看统计和排序预览；只有明确应用才形成一条可撤销修改。
  Future<void> _analyzeRange() => _runEdit('统计或排序失败', () async {
    final TableDoc? sorted = await Navigator.of(context).push<TableDoc>(
      MaterialPageRoute<TableDoc>(
        builder: (_) => TableAnalysisPage(doc: _doc, column: _selectedCol),
      ),
    );
    // 普通返回只关闭预览，不能误写一份默认排序结果。
    if (!mounted || sorted == null) return;
    final bool changed = tableContentKey(sorted) != tableContentKey(_doc);
    _applyDoc(sorted);
    _message(changed ? '已应用整行排序，可撤销；仍需保存' : '行顺序没有变化，未新增撤销记录');
  });

  /// 打开只读图表预览页：基于当前未保存草稿生成柱状/折线/饼图，不回写任何单元格。
  Future<void> _openChart() async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => TableChartPage(doc: _doc),
      ),
    );
  }

  /// 表格编辑页布局：保存与改名、可滚动表格、批量操作及撤销工具条。
  ///
  /// 表格自身可双向滚动：列多、行多时不压缩内容，
  /// 而是让用户滚动查看，保证每格文字都能完整看到。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    // 离页确认与提交锁共用保护层，未保存草稿不会被误认为已经入库。
    return TableDraftGuard(
      document: _doc,
      savedContent: _savedContent,
      onRestore: (document) {
        // 恢复仅替换编辑草稿并清空会话撤销，不改正式存档及其比较基线。
        setState(() {
          _doc = document;
          _undo.clear();
          _redo.clear();
        });
      },
      busy: _locked,
      message: '表格的内容、名称或排版尚未保存。放弃只影响本次修改，已保存的表格保持不变。',
      child: Scaffold(
        appBar: AppBar(
          title: Text(_doc.name),
          // 顶栏保存与离页菜单共用同一保存流程；提交期间图标转圈并禁用。
          actions: <Widget>[
            // 导出冻结当前草稿和列宽，不隐式提交正文或改变撤销历史。
            IconButton(
              tooltip: '导出完整表格图片',
              onPressed: _locked
                  ? null
                  : () => _runEdit(
                      '图片导出失败',
                      () => showTableImageExport(
                        context,
                        _doc,
                        widths: _columnWidths,
                      ),
                    ),
              icon: const Icon(Icons.image_outlined),
            ),
            IconButton(
              tooltip: '重命名',
              onPressed: _locked ? null : _rename,
              icon: const Icon(Icons.drive_file_rename_outline),
            ),
            IconButton(
              tooltip: _saving ? '正在保存' : '保存',
              onPressed: _locked ? null : _save,
              icon: _saving
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.save_outlined),
            ),
          ],
        ),
        // 正文顶部说明草稿状态，双向滚动区域保留完整行列尺寸。
        body: SafeArea(
          child: Column(
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                child: _buildStatusText(theme),
              ),
              // 工作表标签行：一表多页，切换不影响其它工作表内容。
              _buildSheetBar(theme),
              Expanded(
                child: _buildGrid(),
              ),
              _toolbar(theme),
            ],
          ),
        ),
      ),
    );
  }

  /// 顶部状态文案：说明草稿是否已保存，以及当前筛选、隐藏行列的生效情况。
  Widget _buildStatusText(ThemeData theme) {
    final bool dirty = tableContentKey(_doc) != _savedContent;
    final bool filtered = _filter.active;
    final bool hiddenAny = _doc.hiddenRows.isNotEmpty || _doc.hiddenCols.isNotEmpty;
    final String base = dirty
        ? '有未保存的修改 · 点右上角保存。\n长按格子粘贴；点行号或列号复制。'
        : '点格子编辑，长按粘贴；点行号或列号复制。';
    // 筛选与隐藏生效时追加一行状态说明，避免用户误以为行列或数据丢失。
    if (filtered || hiddenAny) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            base,
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 2),
          Text(
            '${filtered ? '筛选中：${String.fromCharCode(65 + _doc.filterColumn)} 列包含「${_doc.filterValue}」' : ''}'
            '${filtered && hiddenAny ? ' · ' : ''}'
            '${hiddenAny ? '已隐藏 ${_doc.hiddenRows.length} 行 / ${_doc.hiddenCols.length} 列（内容保留）' : ''}',
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.primary,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      );
    }
    return Text(
      base,
      style: theme.textTheme.bodySmall?.copyWith(
        color: theme.colorScheme.onSurfaceVariant,
      ),
    );
  }

  /// 工作表标签行：横向列出各工作表，可切换、新建、重命名与删除。
  Widget _buildSheetBar(ThemeData theme) {
    final List<TableSheet> sheets = _doc.effectiveSheets;
    final String active = _doc.activeSheetName.isEmpty
        ? sheets.first.name
        : _doc.activeSheetName;
    return SizedBox(
      height: 44,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 12),
        children: <Widget>[
          // 每个工作表一个标签：点击切换，右边两个小按钮分别重命名与删除。
          for (final TableSheet sheet in sheets)
            Padding(
              padding: const EdgeInsets.only(right: 6),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  InputChip(
                    label: Text(sheet.name),
                    selected: sheet.name == active,
                    onPressed: _locked
                        ? null
                        : () => _applyDoc(_doc.switchSheet(sheet.name)),
                    onDeleted: _locked ? null : () => _removeSheet(sheet.name),
                    deleteIcon: const Icon(Icons.delete_outline, size: 16),
                  ),
                  IconButton(
                    tooltip: '重命名工作表',
                    onPressed: _locked ? null : () => _renameSheet(sheet.name),
                    icon: const Icon(Icons.drive_file_rename_outline, size: 18),
                  ),
                ],
              ),
            ),
          // 新建工作表：名称用默认序号，已有同名时提示。
          IconButton(
            tooltip: '新建工作表',
            onPressed: _locked ? null : _addSheet,
            icon: const Icon(Icons.add),
          ),
        ],
      ),
    );
  }

  /// 新建工作表：按「工作表N」默认名创建并切换过去。
  Future<void> _addSheet() async {
    if (_locked) return; // 锁定期间不新建工作表
    final List<TableSheet> sheets = _doc.effectiveSheets;
    // 生成不与现有重名的默认名。
    String name = '工作表${sheets.length + 1}';
    int index = sheets.length + 1;
    while (sheets.any((TableSheet sheet) => sheet.name == name)) { // 默认名冲突时继续加序号
      index++;
      name = '工作表$index';
    }
    _applyDoc(_doc.addSheet(name));
    _message('已新建工作表「$name」；仍需保存');
  }

  /// 重命名工作表：弹窗输入新名称，冲突时提示并保持原名。
  Future<void> _renameSheet(String oldName) async {
    if (_locked) return; // 锁定期间不重命名工作表
    final String? name = await askSheetName(context, initial: oldName);
    // 取消命名时不修改任何工作表。
    if (name == null || !mounted) return;
    final TableDoc next = _doc.renameSheet(oldName, name);
    // 名称冲突或非法时保持原文档，并明确告知用户。
    if (next.effectiveSheets.any(
      (TableSheet sheet) => sheet.name == name.trim(),
    ) && name.trim() != oldName) {
      _message('已存在同名工作表，请换一个名字');
      return;
    }
    _applyDoc(next);
    _message('已重命名工作表；仍需保存');
  }

  /// 删除工作表：先确认，删除后停留在当前工作表。
  Future<void> _removeSheet(String name) async {
    if (_locked) return;
    // 只剩一张时不允许删除。
    if (_doc.effectiveSheets.length <= 1) {
      _message('至少保留一张工作表');
      return;
    }
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: Text('删除工作表「$name」？'),
        content: const Text('该工作表的内容会一起删除，不可恢复；其它工作表不受影响。'),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    // 取消删除时保持原样。
    if (confirmed != true || !mounted) return;
    _applyDoc(_doc.removeSheet(name));
    _message('已删除工作表「$name」；仍需保存');
  }

  /// 构建可见行列网格：隐藏行列与筛选不满足的行不显示，但文档内容原样保留。
  Widget _buildGrid() {
    final List<int> rows = _visibleRows;
    final List<int> cols = _visibleCols;
    // 列全部被隐藏时无法渲染任何格子，给出提示而不是空白或崩溃。
    if (cols.isEmpty) {
      return const Center(
        child: Padding(
          padding: EdgeInsets.all(24),
          child: Text('所有列都已隐藏，请在「结构与行列」里取消隐藏。'),
        ),
      );
    }
    // 筛选或隐藏后没有可显示行时给出说明，保留原表数据等待恢复。
    if (rows.isEmpty) {
      return const Center(
        child: Padding(
          padding: EdgeInsets.all(24),
          child: Text('当前筛选没有匹配的行（或所有行已隐藏）。可在「筛选」中清空关键词，或在「结构与行列」里取消隐藏。'),
        ),
      );
    }
    return TableFrozenGrid(
      rows: rows.length,
      // 只传可见列的宽度，隐藏列不占网格宽度。
      widths: <double>[for (final int col in cols) _columnWidths[col]],
      freezeRow: _freezeRow,
      freezeCol: _freezeCol,
      seekRevision: _seekRevision,
      // 定位用可见下标；选中格被筛选隐藏时下标回落 0，由网格自行夹取。
      seekRow: rows.contains(_selectedRow) ? rows.indexOf(_selectedRow) : 0,
      seekCol: cols.contains(_selectedCol) ? cols.indexOf(_selectedCol) : 0,
      cell: (int visibleRow, int visibleCol) =>
          _cell(rows[visibleRow], cols[visibleCol]),
      axis: (label, index, row) => _axisLabel(
        // 左上角的空角标下标是 -1，没有对应的行或列，只显示空标签。
        index < 0
            ? ''
            : row
            ? '${rows[index] + 1}'
            : String.fromCharCode(65 + cols[index]),
        height: row ? 68 : 48,
        // 行号与列号显示真实坐标，复制/插入/删除都作用于真实下标。
        onTap: index < 0
            ? null
            : () => _axisActions(
                index: row ? rows[index] : cols[index],
                row: row,
              ),
      ),
    );
  }

  /// 行列标识兼作复制入口，不混进可保存的格子内容；空角标没有动作。
  Widget _axisLabel(String label, {double height = 48, VoidCallback? onTap}) =>
      InkWell(
        onTap: _locked ? null : onTap,
        child: Container(
          height: height,
          alignment: Alignment.center,
          color: Theme.of(context).colorScheme.surfaceContainerHigh,
          child: Text(label, style: Theme.of(context).textTheme.labelMedium),
        ),
      );

  /// 构造单个单元格：文字、底色、对齐与字号都跟格子数据走。
  ///
  /// 底色与前景色成对计算（tint），避免浅底配浅字导致看不清。
  Widget _cell(int row, int col) {
    final TableCellData cell = _doc.cellAt(row, col);
    final display = _formulas.textAt(row, col);
    final ColorScheme colors = Theme.of(context).colorScheme;
    final ({int row, int col, int rowSpan, int colSpan})? merge =
        _mergeCovering(row, col);
    final bool isMergeOrigin =
        merge != null && merge.row == row && merge.col == col;
    final bool isCovered =
        merge != null && (merge.row != row || merge.col != col);
    // 被合并区覆盖的非左上角格子不显示内容也不可单独编辑，取消合并后恢复。
    if (isCovered) {
      return Container(
        height: 68,
        decoration: BoxDecoration(
          color: colors.surfaceContainerHigh.withValues(alpha: 0.55),
          border: Border.all(color: colors.outlineVariant, width: 0.5),
        ),
      );
    }
    final ({Color background, Color foreground})? tint =
        cell.color == TableColor.none
        ? null
        : tableColorOf(cell.color, colors.brightness);
    // 行数随字号收放：字越大允许的行越少，避免文字超出格子高度。
    final int lines = cell.fontSize <= 13
        ? 3
        : cell.fontSize <= 18
        ? 2
        : 1;
    return InkWell(
      onTap: _locked
          ? null
          : () {
              // 格式刷激活时点击格子只复制排版，不打开编辑弹窗，用后自动关闭。
              if (_formatClipboard != null) {
                _paintFormat(row, col);
              // 未启用格式刷时按原流程打开单格编辑弹窗。
              } else {
                _editCell(row, col);
              }
            },
      onLongPress: _locked ? null : () => _paste(row: row, col: col),
      child: Container(
        height: 68,
        padding: const EdgeInsets.all(6),
        // 高亮只表达当前操作起点，不改变已保存的单元格底色。
        decoration: BoxDecoration(
          color: tint?.background,
          border: row == _selectedRow && col == _selectedCol
              ? Border.all(color: colors.primary, width: 2)
              : null,
        ),
        // 纵向对齐交给容器；横向仍由文字自身的 textAlign 控制，二者互不干扰。
        alignment: Alignment(0, _vFactor(cell.vAlign)),
        child: Stack(
          children: <Widget>[
            Positioned.fill(
              child: display.isEmpty
                  ? Icon(
                      Icons.add,
                      size: 16,
                      color: colors.onSurfaceVariant.withValues(alpha: 0.4),
                    )
                  : Align(
                      alignment: Alignment(0, _vFactor(cell.vAlign)),
                      child: SizedBox(
                        width: double.infinity,
                        child: Text(
                          display,
                          maxLines: lines,
                          overflow: TextOverflow.ellipsis,
                          textAlign: switch (cell.align) {
                            // 左对齐适合普通正文，与模型的 start 定义保持一致。
                            TableAlign.start => TextAlign.left,
                            // 居中用于标题或短标签，不改变实际单元格宽度。
                            TableAlign.center => TextAlign.center,
                            // 右对齐便于数字比较，只改变显示而不改正文。
                            TableAlign.end => TextAlign.right,
                          },
                          style: TextStyle(
                            fontSize: cell.fontSize.toDouble(),
                            color: tint?.foreground ?? colors.onSurface,
                          ),
                        ),
                      ),
                    ),
            ),
            // 合并区左上角显示跨度标记；只改变网格显示，合并区内的数据仍全部保留。
            if (isMergeOrigin)
              Positioned(
                left: 0,
                bottom: 0,
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                  decoration: BoxDecoration(
                    color: colors.tertiaryContainer,
                    borderRadius: BorderRadius.circular(4),
                  ),
                  child: Text(
                    '合并 ${merge.rowSpan}×${merge.colSpan}',
                    style: TextStyle(
                      fontSize: 9,
                      color: colors.onTertiaryContainer,
                    ),
                  ),
                ),
              ),
            // 有批注的格子右上角显示便签图标，长按或进入编辑可查看备注。
            if (cell.comment.isNotEmpty)
              Positioned(
                top: -2,
                right: -2,
                child: Icon(
                  Icons.sticky_note_2_outlined,
                  size: 13,
                  color: colors.primary,
                ),
              ),
          ],
        ),
      ),
    );
  }

  // 纵向对齐换算成 -1/0/1 的 Alignment 系数。
  double _vFactor(TableVAlign vAlign) => switch (vAlign) {
    TableVAlign.top => -1,
    TableVAlign.middle => 0,
    TableVAlign.bottom => 1,
  };

  // 工具条横向滚动，大字短屏也不因按钮换成多行而挤掉表格正文。
  Widget _toolbar(ThemeData theme) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        border: Border(
          top: BorderSide(color: theme.colorScheme.outlineVariant),
        ),
      ),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          spacing: 8,
          children: <Widget>[
            OutlinedButton.icon(
              onPressed: _locked ? null : _findReplace,
              icon: const Icon(Icons.find_replace),
              label: const Text('查找／替换'),
            ),
            // 结构与行列：插入/删除行列、隐藏行列、合并与取消合并。
            OutlinedButton.icon(
              onPressed: _locked ? null : _structureActions,
              icon: const Icon(Icons.view_week_outlined),
              label: const Text('结构与行列'),
            ),
            // 筛选：只看指定列包含关键词的行，不改动任何数据。
            OutlinedButton.icon(
              onPressed: _locked ? null : _filterRows,
              icon: Icon(
                _filter.active ? Icons.filter_alt : Icons.filter_alt_outlined,
              ),
              label: Text(_filter.active ? '筛选中…' : '筛选'),
            ),
            // 格式刷：复制选中格排版，再点目标格套用；只改样式不改内容。
            OutlinedButton.icon(
              onPressed: _locked ? null : _toggleFormatPainter,
              icon: Icon(
                _formatClipboard == null
                    ? Icons.format_paint_outlined
                    : Icons.format_paint,
              ),
              label: Text(_formatClipboard == null ? '格式刷' : '取消格式刷'),
            ),
            // 列下拉选项：给一列限定几个固定值，方便状态、完成度这类字段直接选择。
            OutlinedButton.icon(
              onPressed: _locked ? null : _editColumnOptions,
              icon: const Icon(Icons.arrow_drop_down_circle_outlined),
              label: const Text('列选项'),
            ),
            // 批注：列出全部带批注的格子，点击定位后继续编辑。
            OutlinedButton.icon(
              onPressed: _locked ? null : _openComments,
              icon: const Icon(Icons.sticky_note_2_outlined),
              label: const Text('批注'),
            ),
            // 只有筛选或隐藏生效时才显示恢复按钮，避免占用工具栏空间。
            if (_filter.active ||
                _doc.hiddenRows.isNotEmpty ||
                _doc.hiddenCols.isNotEmpty)
              TextButton.icon(
                onPressed: _locked ? null : _clearFilterAndUnhide,
                icon: const Icon(Icons.filter_alt_off_outlined),
                label: const Text('取消筛选／显示全部'),
              ),
            OutlinedButton.icon(
              onPressed: _locked || _viewLoading
                  ? null
                  : (_viewReady ? _viewSettings : _loadView),
              icon: const Icon(Icons.view_column_outlined),
              label: Text(_viewReady ? '冻结／列宽' : '重试读取视图'),
            ),
            // 历史只保留本次编辑会话，明确步数上限，不能让用户误以为可跨重开恢复。
            IconButton(
              tooltip: '撤销（本次编辑最近 50 步）',
              onPressed: _locked || _undo.isEmpty
                  ? null
                  : () => _restore(redo: false),
              icon: const Icon(Icons.undo),
            ),
            // 新编辑会清空重做分支，按钮始终反映当前可用历史。
            IconButton(
              tooltip: '重做',
              onPressed: _locked || _redo.isEmpty
                  ? null
                  : () => _restore(redo: true),
              icon: const Icon(Icons.redo),
            ),
            // 粘贴按钮显示起点，长按单元格和本按钮共用同一确认流程。
            FilledButton.tonalIcon(
              onPressed: _locked ? null : () => _paste(),
              icon: const Icon(Icons.content_paste),
              label: Text(
                '粘贴到 ${String.fromCharCode(65 + _selectedCol)}${_selectedRow + 1}',
              ),
            ),
            // 统计只读当前草稿，排序应用才生成撤销快照，两个入口共用范围选择。
            OutlinedButton.icon(
              onPressed: _locked ? null : _analyzeRange,
              icon: const Icon(Icons.analytics_outlined),
              label: const Text('统计／排序'),
            ),
            // 图表预览只读当前草稿，不修改单元格；关闭页面后不保留图表设置。
            OutlinedButton.icon(
              onPressed: _locked ? null : _openChart,
              icon: const Icon(Icons.insert_chart_outlined),
              label: const Text('图表'),
            ),
            // 加行：在末尾追加一行，内容为空。
            OutlinedButton.icon(
              onPressed: _locked || _doc.rowCount >= TableTextBlock.maxRows
                  ? null
                  : () => _resize(rows: _doc.rowCount + 1),
              icon: const Icon(Icons.add, size: 18),
              label: const Text('加行'),
            ),
            // 减行：只剩 1 行时禁用，保证表至少有一行。
            OutlinedButton.icon(
              onPressed: _locked || _doc.rowCount <= 1
                  ? null
                  : () => _resize(rows: _doc.rowCount - 1),
              icon: const Icon(Icons.remove, size: 18),
              label: const Text('减行'),
            ),
            // 加列：在末尾追加一列，内容为空。
            OutlinedButton.icon(
              onPressed: _locked || _doc.colCount >= TableTextBlock.maxCols
                  ? null
                  : () => _resize(cols: _doc.colCount + 1),
              icon: const Icon(Icons.add, size: 18),
              label: const Text('加列'),
            ),
            // 减列：只剩 1 列时禁用，保证表至少有一列。
            OutlinedButton.icon(
              onPressed: _locked || _doc.colCount <= 1
                  ? null
                  : () => _resize(cols: _doc.colCount - 1),
              icon: const Icon(Icons.remove, size: 18),
              label: const Text('减列'),
            ),
          ],
        ),
      ),
    );
  }
}
// #endregion
