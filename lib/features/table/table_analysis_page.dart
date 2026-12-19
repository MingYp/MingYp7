// 职责：自由表格选区统计、结果复制与整行排序预览；只返回已确认草稿，不写数据库。
// 对外入口：TableAnalysisPage，编辑器以冻结快照打开，应用排序后返回 TableDoc。
// 取舍：统计范围与排序行范围明确展示，排序总是移动整行以保留字段关联；用户选择表头规则。

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'table_analysis_domain.dart';
import 'table_domain.dart';

// #region 页面与状态
/// 在独立可滚动页面选择范围，短屏和大字也能查看全部选项与确认按钮。
class TableAnalysisPage extends StatefulWidget {
  /// 只读取调用方冻结的文档；默认统计当前列的全部行，用户可以修改四个端点。
  const TableAnalysisPage({super.key, required this.doc, required this.column});
  final TableDoc doc;
  final int column;

  /// 页面只持有范围和排序偏好，原表内容不在预览期间修改。
  @override
  State<TableAnalysisPage> createState() => _TableAnalysisPageState();
}

/// 范围每次变化立即重算统计与预览，任何错误都禁止应用排序。
class _TableAnalysisPageState extends State<TableAnalysisPage> {
  int _firstRow = 0;
  late int _lastRow = widget.doc.rowCount - 1;
  late int _firstCol = widget.column;
  late int _lastCol = widget.column;
  late int _sortCol = widget.column;
  bool _numeric = true;
  bool _descending = false;
  bool _header = false;
  bool _copying = false;
  bool _closing = false;

  // 根据当前四个端点生成不可变范围，统计和排序必须使用同一份坐标。
  TableRange get _range => TableRange(
    firstRow: _firstRow,
    lastRow: _lastRow,
    firstCol: _firstCol,
    lastCol: _lastCol,
  );

  // 统计与排序错误分别展示，数字排序失败不影响文字格数等统计的查看。
  (TableRangeSummary?, String?, TableDoc?, String?) _preview() {
    TableRangeSummary? summary;
    String? summaryError;
    TableDoc? sorted;
    String? sortError;
    // 统计失败不修改快照，错误原因留在统计卡片内。
    try {
      summary = summarizeTableRange(widget.doc, _range);
    } on FormatException catch (error) {
      // 无效范围或极长数字明确提示，不显示部分结果。
      summaryError = error.message;
    }
    // 排序独立校验键值、范围和表头，不因统计忽略文字而悄悄混排。
    try {
      sorted = sortTableRows(
        widget.doc,
        _range,
        column: _sortCol,
        numeric: _numeric,
        descending: _descending,
        keepFirstRow: _header,
      );
    } on FormatException catch (error) {
      // 用户可调整范围、表头或选择文本模式后再预览。
      sortError = error.message;
    }
    return (summary, summaryError, sorted, sortError);
  }

  // 复制的是当前统计文本；平台失败只提示，不关闭页面或丢弃范围选择。
  Future<void> _copySummary(TableRangeSummary summary) async {
    // 防止连续点击同时写剪贴板，退场后也不能接受旧回调。
    if (_copying || _closing) return;
    // 同步禁用复制按钮，直到平台写入返回。
    setState(() => _copying = true);
    // 剪贴板是平台边界，异常不能泄漏为未处理 Future。
    try {
      await Clipboard.setData(
        ClipboardData(
          text: <String>[
            '范围：${_range.label}',
            '总格数：${summary.total}',
            '非空格数：${summary.nonEmpty}',
            '数字格数：${summary.numbers}',
            '求和：${summary.sum ?? '无数字'}',
            '平均值：${summary.average ?? '无数字'}',
            '平均值四舍五入至最多 8 位小数；公式使用当前显示值。',
          ].join('\n'),
        ),
      );
      // 离页后不将成功提示显示到另一页面。
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('已复制当前选区统计')));
      }
    } catch (error) {
      // 失败保留统计结果，用户可以重试或直接选中文本复制。
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('复制失败：$error')));
      }
    } finally {
      // 页面仍存在才释放按钮状态，避免已销毁 State 被回调更新。
      if (mounted) setState(() => _copying = false);
    }
  }

  // 应用只返回预览过的完整草稿，真正的撤销历史与手动保存仍归编辑器负责。
  void _apply(TableDoc sorted) {
    // 路由退场动画仍可能收到第二次点击，必须只返回一次。
    if (_closing || _copying) return;
    // 先禁用全部确认入口，再交出冻结结果，防止多 pop 关闭编辑页。
    setState(() => _closing = true);
    Navigator.of(context).pop(sorted);
  }
  // #endregion

  // #region 范围与结果布局
  // 下拉统一展示行号或列字母；每次选中只更新对应端点。
  Widget _picker(
    String label,
    int value,
    int count,
    bool column,
    ValueChanged<int> change,
  ) => DropdownButtonFormField<int>(
    initialValue: value,
    decoration: InputDecoration(labelText: label),
    items: <DropdownMenuItem<int>>[
      // 选项来自冻结文档的实际尺寸，坐标不会指向未保存的虚构行列。
      for (int index = 0; index < count; index++)
        DropdownMenuItem(
          value: index,
          child: Text(
            column ? String.fromCharCode(65 + index) : '第 ${index + 1} 行',
          ),
        ),
    ],
    onChanged: _closing || _copying
        ? null
        : (int? selected) {
            // 取消选择不改变当前范围；有效值先同步到同一个页面状态。
            if (selected != null) setState(() => change(selected));
          },
  );

  // 四个端点单列排列保证窄屏可用，反向范围显示错误而不偷偷交换用户选择。
  Widget _rangeControls() => Column(
    children: <Widget>[
      _picker(
        '起始行',
        _firstRow,
        widget.doc.rowCount,
        false,
        (value) => _firstRow = value,
      ),
      const SizedBox(height: 12),
      _picker(
        '结束行',
        _lastRow,
        widget.doc.rowCount,
        false,
        (value) => _lastRow = value,
      ),
      const SizedBox(height: 12),
      _picker(
        '起始列',
        _firstCol,
        widget.doc.colCount,
        true,
        (value) => _firstCol = value,
      ),
      const SizedBox(height: 12),
      _picker(
        '结束列',
        _lastCol,
        widget.doc.colCount,
        true,
        (value) => _lastCol = value,
      ),
    ],
  );

  // 统计只展示，不写回任何格子，复制后也不产生一条撤销记录。
  Widget _summaryCard(TableRangeSummary? summary, String? error) => Card(
    margin: EdgeInsets.zero,
    child: Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Text(
            '选区统计 · ${_range.label}',
            style: Theme.of(context).textTheme.titleMedium,
          ),
          const SizedBox(height: 8),
          // 计算不完整时不给出部分总和，避免错误数字被复制到其他地方。
          if (error != null)
            Text(
              error,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          // 没有数字用明确空状态，计数仍能说明范围里实际有多少内容。
          if (summary != null) ...<Widget>[
            SelectableText(
              '总格数 ${summary.total} · 非空 ${summary.nonEmpty} · 数字 ${summary.numbers}',
            ),
            const SizedBox(height: 8),
            SelectableText('求和：${summary.sum ?? '无数字'}'),
            SelectableText('平均值：${summary.average ?? '无数字'}'),
            const SizedBox(height: 8),
            OutlinedButton.icon(
              onPressed: _copying || _closing
                  ? null
                  : () => _copySummary(summary),
              icon: const Icon(Icons.copy),
              label: const Text('复制统计'),
            ),
          ],
          const Text(
            '普通十进制数字及公式显示值参与统计；单位、千分位、科学计数法不参与。公式错误不按零计入，平均值四舍五入到最多 8 位小数。',
          ),
        ],
      ),
    ),
  );

  // 排序模式由用户明确选择，不能猜测表头或把混合文本当成零参与数值排序。
  Widget _sortControls(TableDoc? sorted, String? error) {
    final int start = _firstRow + (_header ? 1 : 0);
    final int dataRows = _lastRow - start + 1;
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Text('按列排序', style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 12),
            _picker(
              '排序依据列（须在选区内）',
              _sortCol,
              widget.doc.colCount,
              true,
              (value) => _sortCol = value,
            ),
            const SizedBox(height: 12),
            DropdownButtonFormField<bool>(
              initialValue: _numeric,
              decoration: const InputDecoration(labelText: '比较方式'),
              items: const <DropdownMenuItem<bool>>[
                DropdownMenuItem(value: true, child: Text('数字大小')),
                DropdownMenuItem(value: false, child: Text('文本字符顺序')),
              ],
              onChanged: _closing || _copying
                  ? null
                  : (value) {
                      // 只有明确选中才切换口径，错误键值交由新预览重新校验。
                      if (value != null) setState(() => _numeric = value);
                    },
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('降序'),
              subtitle: Text(_descending ? '大 → 小／后 → 前' : '小 → 大／前 → 后'),
              value: _descending,
              onChanged: _closing || _copying
                  ? null
                  : (value) => setState(() => _descending = value),
            ),
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('保留范围首行作为表头'),
              value: _header,
              onChanged: _closing || _copying
                  ? null
                  : (value) {
                      // 不自动判断首行；用户主动勾选才把它排除在移动范围之外。
                      if (value != null) setState(() => _header = value);
                    },
            ),
            const Text(
              '排序会移动起止行之间的整行，包含选区以外的列和排版；空值始终在末尾，同值保持原顺序。文本按字符顺序比较，不按拼音。',
            ),
            const SizedBox(height: 8),
            // 错误时禁止应用，保留原表供用户调整模式或范围后重试。
            if (error != null)
              Text(
                error,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            // 预览只展示排序键，明确整行移动范围及表头处理，减少误排序关联数据。
            if (sorted != null && dataRows > 0) ...<Widget>[
              Text(
                '将排序第 ${start + 1}—${_lastRow + 1} 行的全部 ${widget.doc.colCount} 列，共 $dataRows 行。',
              ),
              const SizedBox(height: 8),
              const Text('排序后该列前 5 项：'),
              // 展示新顺序而不修改任何原始内容；长字段只在预览省略显示。
              for (
                int index = start;
                index <= _lastRow && index < start + 5;
                index++
              )
                Text(
                  '${index + 1}. ${sorted.cellAt(index, _sortCol).text.trim().isEmpty ? '（空）' : sorted.cellAt(index, _sortCol).text}',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
            ],
            // 少于两条数据没有排序意义，表头占满范围时提示改选区。
            if (dataRows < 2) const Text('至少选择两行待排序数据（表头不计入）。'),
            const SizedBox(height: 12),
            FilledButton.icon(
              onPressed: sorted == null || dataRows < 2 || _closing || _copying
                  ? null
                  : () => _apply(sorted),
              icon: const Icon(Icons.sort),
              label: const Text('应用整行排序（可撤销）'),
            ),
            const Text('返回后仍需在表格编辑页手动保存。'),
          ],
        ),
      ),
    );
  }

  // 页面只读冻结文档；直接返回视为取消排序，复制统计不会修改任何表格内容。
  @override
  Widget build(BuildContext context) {
    final (
      TableRangeSummary? summary,
      String? summaryError,
      TableDoc? sorted,
      String? sortError,
    ) = _preview();
    return Scaffold(
      appBar: AppBar(title: const Text('选区统计与排序')),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: <Widget>[
            _rangeControls(),
            const SizedBox(height: 16),
            _summaryCard(summary, summaryError),
            const SizedBox(height: 16),
            _sortControls(sorted, sortError),
          ],
        ),
      ),
    );
  }
  // #endregion
}
