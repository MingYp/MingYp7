// 职责：把完整自由表或当前周课程表分页绘制为PNG；入口showTableImageExport。
// 取舍：按实际全文高度排版，不截断单元格；逐张生成保存，取消时准确保留已保存张数。
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import 'table_colors.dart';
import 'table_domain.dart';
import 'table_formula_domain.dart';

/// 导出的是调用时的草稿快照，不会隐式保存或改变数据库。
Future<void> showTableImageExport(
  BuildContext context,
  TableDoc doc, {
  List<double>? widths,
}) => showDialog<void>(
  context: context,
  barrierDismissible: false,
  builder: (_) => _TableImageDialog(doc: doc, widths: widths),
);

/// 单张绘制片段带自己的课程颜色，避免多门课被合并后丢掉配色。
class _ImageRun {
  /// painter由布局拥有，画完全部图片或离页后统一释放。
  const _ImageRun(this.painter, this.color);
  final TextPainter painter;
  final Color color;

  /// 上下留白计入高度，长文字不会盖住下一段课程。
  double get height => painter.height + 16;
}

/// 单元格保留横纵对齐，课程按当前周预先过滤。
class _ImageCell {
  /// 布局只引用冻结文档的数据，不读取正在编辑的控制器。
  const _ImageCell(this.runs, this.vertical);
  final List<_ImageRun> runs;
  final TableVAlign vertical;

  /// 多课程顺序与原表一致，空格也保留最小行高。
  double get height =>
      math.max(52, runs.fold<double>(0, (sum, run) => sum + run.height));
}

/// 完整矩阵先计算逻辑高度，再分图绘制，未滚动到的单元格也会导出。
class _TableImageLayout {
  /// 私有构造只接收已排好版的布局，页片段以连续坐标确保不漏正文。
  _TableImageLayout(this.doc, this.widths, this.rows, this.heights, this.pages);
  final TableDoc doc;
  final List<double> widths;
  final List<List<_ImageCell>> rows;
  final List<double> heights;
  final List<({double start, double height})> pages;
  static const double axis = 48, margin = 16, header = 76, maxBody = 1100;

  /// 完整列宽决定画布宽，不按手机视口把最右几列裁掉。
  double get width =>
      widths.fold<double>(axis + margin * 2, (sum, value) => sum + value);

  /// 复用Flutter文本排版及既有配色，无需增加图片或截屏依赖。
  static Future<_TableImageLayout> create(
    TableDoc doc,
    List<double>? requested,
  ) async {
    final widths = List<double>.generate(
      doc.colCount,
      (index) => requested != null && index < requested.length
          ? requested[index].clamp(72.0, 320.0)
          : 144,
    );
    final rows = <List<_ImageCell>>[];
    final heights = <double>[];
    final owned = <TextPainter>[];
    final formulas = TableFormulaEvaluator(doc);
    try {
      // 每行全量量测后才翻页，避免用固定行高裁掉换行文字。
      for (int row = 0; row < doc.rowCount; row++) {
        final cells = <_ImageCell>[];
        // 每列采用它自己的宽度和对齐，窄列不会改变相邻列的位置。
        for (int col = 0; col < doc.colCount; col++) {
          final source = doc.cellAt(row, col);
          final content = <(String, TableColor)>[];
          // 自由表按当前快照输出计算显示值或错误码；原公式仍留在正式备份中。
          if (doc.kind == TableKind.free) {
            content.add((formulas.textAt(row, col), source.color));
          } else {
            // 多门课逐份保留地点、周次和配色，不写入隐藏周的课程。
            for (final course in source.coursesInWeek(doc.currentWeek)) {
              content.add((
                '${course.name}${course.location.isEmpty ? '' : '\n${course.location}'}\n${course.weekSummary}',
                course.color,
              ));
            }
          }
          final runs = <_ImageRun>[];
          // 不设maxLines或省略号，图片完整包含单元格实际文字。
          for (final value in content) {
            final painter = TextPainter(
              text: TextSpan(
                text: value.$1,
                style: TextStyle(
                  color: const Color(0xFF202124),
                  fontSize: source.fontSize.toDouble(),
                  height: 1.4,
                ),
              ),
              textDirection: TextDirection.ltr,
              textAlign: switch (source.align) {
                // 左对齐导出与编辑器同一方向，PNG不重新解释单元格样式。
                TableAlign.start => TextAlign.left,
                // 居中样式原样映射绘图属性，避免导出与屏幕位置不一致。
                TableAlign.center => TextAlign.center,
                // 右对齐保留同一边界，图片导出不改变数字与文本的排版选择。
                TableAlign.end => TextAlign.right,
              },
            )..layout(minWidth: widths[col] - 16, maxWidth: widths[col] - 16);
            owned.add(painter);
            runs.add(
              _ImageRun(
                painter,
                value.$2 == TableColor.none
                    ? Colors.white
                    : tableColorOf(value.$2, Brightness.light).background,
              ),
            );
          }
          cells.add(_ImageCell(runs, source.vAlign));
        }
        rows.add(cells);
        heights.add(
          cells.fold<double>(
            52,
            (height, cell) => math.max(height, cell.height),
          ),
        );
        // 每隔几行让出事件循环，导出准备期间仍能绘制进度。
        if (row % 8 == 0) await Future<void>.delayed(Duration.zero);
      }
      final pages = <({double start, double height})>[];
      double start = 0, pending = 0;
      // 优先整行分页；极长单行连续分段，不能静默丢掉剩余文字。
      for (final height in heights) {
        // 当前页放不下整行时先结束，通常不会把同一格切到两张图。
        if (pending > 0 && pending + height > maxBody) {
          pages.add((start: start, height: pending));
          start += pending;
          pending = 0;
        }
        double remaining = height;
        // 超高单行按连续画布切片，前后片段精确衔接。
        while (remaining > maxBody) {
          // 极长单格也在切片阶段限流，不先堆积无数待渲染页。
          if (pages.length >= 100) throw StateError('内容过长，请拆分表格后导出图片');
          pages.add((start: start, height: maxBody));
          start += maxBody;
          remaining -= maxBody;
        }
        pending += remaining;
        // 极端输入拒绝整份准备，不给出截断的“完整导出”。
        if (pages.length > 100) throw StateError('内容过长，请拆分表格后导出图片');
      }
      // 最后一页即使很短也保留，避免最后几行丢失。
      if (pending > 0) pages.add((start: start, height: pending));
      return _TableImageLayout(doc, widths, rows, heights, pages);
    } // 准备失败回收已量测段落，不把半张布局交给导出入口。
    catch (_) {
      // 准备失败释放已经创建的排版资源，不把半份布局当可导出结果。
      for (final painter in owned) {
        painter.dispose();
      }
      rethrow;
    }
  }

  /// 页标题和坐标标签使用独立短文本，不继承深色主题导致黑底黑字。
  void _label(
    Canvas canvas,
    String text,
    Offset offset,
    double width, {
    double fontSize = 12,
  }) {
    final painter = TextPainter(
      text: TextSpan(
        text: text,
        style: TextStyle(fontSize: fontSize, color: const Color(0xFF202124)),
      ),
      textDirection: TextDirection.ltr,
      maxLines: 2,
      ellipsis: '…',
    )..layout(maxWidth: width);
    painter.paint(canvas, offset);
    painter.dispose();
  }

  /// 仅生成一张PNG，图片和Picture在编码后立即释放，避免同时驻留整套位图。
  Future<Uint8List> render(int index) async {
    final page = pages[index];
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    const ratio = 1.5;
    canvas.scale(ratio);
    canvas.drawRect(
      Rect.fromLTWH(0, 0, width, header + page.height + margin),
      Paint()..color = Colors.white,
    );
    _label(
      canvas,
      '${doc.name}${doc.kind == TableKind.schedule ? ' · 第${doc.currentWeek}周' : ''} · ${index + 1}/${pages.length}',
      const Offset(margin, 10),
      width - margin * 2,
      fontSize: 16,
    );
    _label(canvas, '序号', const Offset(margin + 4, 48), axis - 8);
    double x = margin + axis;
    // 每页重复坐标或星期表头，分图转发后仍知道每列含义。
    for (int col = 0; col < widths.length; col++) {
      _label(
        canvas,
        doc.kind == TableKind.schedule
            ? TableDoc.weekdayLabels[col]
            : String.fromCharCode(65 + col),
        Offset(x + 8, 48),
        widths[col] - 16,
      );
      x += widths[col];
    }
    canvas.save();
    canvas.clipRect(
      Rect.fromLTWH(margin, header, width - margin * 2, page.height),
    );
    double top = 0;
    final border = Paint()
      ..color = const Color(0xFFBFC4C8)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 0.7;
    // 只绘制与当前页相交的行，未显示的行无需重复画像素。
    for (int row = 0; row < rows.length; row++) {
      final height = heights[row];
      // 完全在页外的行只推进坐标，不能改变后续行的原始位置。
      if (top + height <= page.start || top >= page.start + page.height) {
        top += height;
        continue;
      }
      final y = header + top - page.start;
      _label(
        canvas,
        '${row + 1}${top < page.start ? '续' : ''}',
        Offset(margin + 4, math.max(header + 4, y + 8)),
        axis - 8,
      );
      canvas.drawRect(Rect.fromLTWH(margin, y, axis, height), border);
      x = margin + axis;
      // 原字号、对齐和每段底色共同绘制，列宽不因文本变化而漂移。
      for (int col = 0; col < rows[row].length; col++) {
        final cell = rows[row][col];
        final contentHeight = cell.runs.fold<double>(
          0,
          (sum, run) => sum + run.height,
        );
        double runTop = switch (cell.vertical) {
          TableVAlign.top => 0,
          TableVAlign.middle => (height - contentHeight) / 2,
          TableVAlign.bottom => height - contentHeight,
        };
        // 自由表底色覆盖整格，纵向对齐不会留下不一致的白边。
        if (doc.kind == TableKind.free && cell.runs.isNotEmpty)
          canvas.drawRect(
            Rect.fromLTWH(x, y, widths[col], height),
            Paint()..color = cell.runs.first.color,
          );
        // 每门课按实际高度绘制独立色块，完整保留同格多课程。
        for (final run in cell.runs) {
          // 课程色块随内容走，自由表已在上方统一铺底。
          if (doc.kind == TableKind.schedule)
            canvas.drawRect(
              Rect.fromLTWH(x, y + runTop, widths[col], run.height),
              Paint()..color = run.color,
            );
          run.painter.paint(canvas, Offset(x + 8, y + runTop + 8));
          runTop += run.height;
        }
        canvas.drawRect(Rect.fromLTWH(x, y, widths[col], height), border);
        x += widths[col];
      }
      top += height;
    }
    canvas.restore();
    final picture = recorder.endRecording();
    ui.Image? image;
    // 图像编码成功才返回字节，失败仍需释放原生位图和绘图资源。
    try {
      image = await picture.toImage(
        (width * ratio).ceil(),
        ((header + page.height + margin) * ratio).ceil(),
      );
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      // 编码失败不返回空文件或假报导出成功。
      if (bytes == null) throw StateError('PNG编码失败');
      return bytes.buffer.asUint8List(bytes.offsetInBytes, bytes.lengthInBytes);
    } finally {
      image?.dispose();
      picture.dispose();
    }
  }

  /// 导出结束后释放全部文本布局，不把整表文字缓存在全局图片对象里。
  void dispose() {
    // 逐行释放，不能只释放本次预览可见的行。
    for (final row in rows) {
      // 每一列都拥有独立段落资源，空课程列自然没有段落。
      for (final cell in row) {
        // 多门课程分别释放，避免长期导出后累积原生文本对象。
        for (final run in cell.runs) {
          run.painter.dispose();
        }
      }
    }
  }
}

/// 导出准备和文件保存留在独立路由，主编辑器不因导出推进保存基线。
class _TableImageDialog extends StatefulWidget {
  /// doc和列宽均为打开时的冻结快照。
  const _TableImageDialog({required this.doc, this.widths});
  final TableDoc doc;
  final List<double>? widths;

  /// 当前已保存张数只由系统保存器成功返回后推进。
  @override
  State<_TableImageDialog> createState() => _TableImageDialogState();
}

class _TableImageDialogState extends State<_TableImageDialog> {
  _TableImageLayout? _layout;
  Uint8List? _preview;
  bool _busy = true;
  int _saved = 0;
  String? _error;

  /// 首帧后生成首张预览，用户确认前不打开任何保存器。
  @override
  void initState() {
    super.initState();
    _prepare();
  }

  /// 准备失败允许重试；离页后完成的布局立即释放。
  Future<void> _prepare() async {
    try {
      final layout = await _TableImageLayout.create(widget.doc, widget.widths);
      // 弹窗已关闭就释放布局，不能继续分配位图。
      if (!mounted) {
        layout.dispose();
        return;
      }
      _layout = layout;
      final preview = await layout.render(0);
      // 只向当前弹窗发布预览，不触碰编辑器草稿。
      if (mounted) setState(() => _preview = preview);
    } // 渲染失败不开放保存按钮，用户可关闭回到原表继续编辑。
    catch (error) {
      // 准备失败无文件产出，错误保留以便用户知道未导出。
      if (mounted) setState(() => _error = '未生成图片：$error');
    } finally {
      // 无论准备结果如何都开放关闭，不困住原表格页面。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 每张图独立选择保存位置，取消或失败只停在当前张，不重存已完成部分。
  Future<void> _save() async {
    final layout = _layout;
    // 没有完整预览时禁止保存，不能导出半份布局。
    if (_busy || layout == null || _preview == null) return;
    // 整组保存期间冻结返回和按钮，记录准确的已保存张数。
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      // 逐张生成和保存，文件选择取消不被当作整组成功。
      while (_saved < layout.pages.length) {
        final bytes = _saved == 0 ? _preview! : await layout.render(_saved);
        final name = widget.doc.name
            .replaceAll(RegExp(r'[\\/:*?"<>|]'), '_')
            .trim();
        final uri = await FilePicker.saveFile(
          fileName:
              '${name.isEmpty ? '表格' : name}${widget.doc.kind == TableKind.schedule ? '-第${widget.doc.currentWeek}周' : ''}-${_saved + 1}.png',
          mimeType: 'image/png',
          bytes: bytes,
          dialogTitle: '保存第${_saved + 1}/${layout.pages.length}张表格图片',
        );
        // 用户取消保留当前进度，可继续保存剩余图片。
        if (uri == null) break;
        // 系统明确返回成功才累计，失败绝不跳过当前张。
        if (mounted) setState(() => _saved++);
      }
    } // 保存后续失败不能抹掉已经完成的张数，继续从当前张重试。
    catch (error) {
      // 已保存部分是真实产出，不能把整组误报为全部失败或全部成功。
      if (mounted) setState(() => _error = '后续图片未保存：$error');
    } finally {
      // 错误或取消后仍允许关闭与继续保存剩余图片。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 释放布局，首图字节随路由结束释放，不留全局导出缓存。
  @override
  void dispose() {
    _layout?.dispose();
    super.dispose();
  }

  /// 首图预览和实际张数同屏，用户能核对课程周次及导出完成情况。
  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_busy,
    child: AlertDialog(
      title: const Text('导出表格图片'),
      content: SizedBox(
        width: 480,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              // 准备和系统保存期间阻止重复操作，但保持当前张数可见。
              if (_busy) const LinearProgressIndicator(),
              // 只有真实生成的首图才展示，不拿占位图冒充导出内容。
              if (_preview != null)
                Image.memory(_preview!, cacheWidth: 720, fit: BoxFit.contain),
              Text(
                '已保存 $_saved / ${_layout?.pages.length ?? 0} 张${widget.doc.kind == TableKind.schedule ? ' · 第${widget.doc.currentWeek}周' : ''}',
              ),
              // 错误单独显示，已保存张数仍是实际成功结果。
              if (_error != null) Text(_error!),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.pop(context),
          child: const Text('关闭'),
        ),
        FilledButton.icon(
          onPressed:
              _busy || _preview == null || _saved == _layout?.pages.length
              ? null
              : _save,
          icon: const Icon(Icons.save_alt),
          label: Text(
            _saved == _layout?.pages.length
                ? '已全部保存'
                : _saved == 0
                ? '保存图片'
                : '继续保存',
          ),
        ),
      ],
    ),
  );
}
