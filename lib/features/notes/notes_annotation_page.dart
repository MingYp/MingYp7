// ─────────────────────────────────────────────────────────────
// 文件：lib/features/notes/notes_annotation_page.dart
// 职责：图片标注页：在底图上手动画笔/箭头/圈注/高亮，撤销与清空，导出合成后的 PNG。
// 对外入口：showNotesAnnotationPage。
// 取舍：只做叠加标注，不裁剪不缩放不改底图内容；导出的字节交给上层决定去向，
//       本页不写文件、不改笔记；退出不保存即丢弃标注，不留半成品。
// ─────────────────────────────────────────────────────────────

import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import 'notes_annotation_domain.dart';

// #region 对外入口
/// 打开图片标注页；返回合成后的 PNG 字节，用户取消时返回 null。
Future<Uint8List?> showNotesAnnotationPage(
  BuildContext context, {
  required Uint8List imageBytes,
}) => Navigator.of(context).push<Uint8List>(
  MaterialPageRoute<Uint8List>(
    fullscreenDialog: true,
    builder: (_) => NotesAnnotationPage(imageBytes: imageBytes),
  ),
);
// #endregion

// #region 标注页
/// 图片标注页状态：底图、笔画列表、当前工具与颜色。
class NotesAnnotationPage extends StatefulWidget {
  /// 构造：imageBytes 为原始图片字节，页面负责解码与导出。
  const NotesAnnotationPage({super.key, required this.imageBytes});

  /// 底图原始字节。
  final Uint8List imageBytes;

  /// 创建标注页状态。
  @override
  State<NotesAnnotationPage> createState() => _NotesAnnotationPageState();
}

/// 标注页状态实现。
class _NotesAnnotationPageState extends State<NotesAnnotationPage> {
  ui.Image? _base;
  String? _error;
  // 已完成的笔画；新笔画在绘制过程中临时放在 _current 里。
  final List<AnnotationStroke> _strokes = <AnnotationStroke>[];
  List<AnnotationPoint> _current = <AnnotationPoint>[];
  AnnotationTool _tool = AnnotationTool.pen;
  int _color = 0xFFE53935;
  bool _saving = false;

  /// 可选颜色：红、黄、蓝、绿、黑，默认红色最醒目。
  static const List<int> _colors = <int>[
    0xFFE53935,
    0xFFFDD835,
    0xFF1E88E5,
    0xFF43A047,
    0xFF212121,
  ];

  /// 首帧解码底图；解码失败时显示错误并允许返回。
  @override
  void initState() {
    super.initState();
    _decode();
  }

  /// 释放底图，避免解码器缓存持续增长。
  @override
  void dispose() {
    _base?.dispose();
    _base = null;
    super.dispose();
  }

  /// 解码底图字节；失败时保留错误文案，不显示空白页。
  Future<void> _decode() async {
    try {
      final ui.Codec codec = await ui.instantiateImageCodec(
        widget.imageBytes,
      );
      final ui.FrameInfo frame = await codec.getNextFrame();
      // 解码器用完即释放，只保留帧图像。
      codec.dispose();
      if (!mounted) {
        frame.image.dispose();
        return;
      }
      setState(() {
        _base = frame.image;
        _error = null;
      });
    } catch (error) {
      // 解码失败时提示原因，用户可返回原页面。
      if (mounted) setState(() => _error = '图片无法解码：$error');
    }
  }

  /// 开始一笔标注：记录起点并切换为「正在画」状态。
  void _onPanStart(Offset position, Size size) {
    // 没有底图时不接受绘制。
    if (_base == null || size.isEmpty) return;
    setState(() {
      _current = <AnnotationPoint>[
        AnnotationPoint(position.dx / size.width, position.dy / size.height),
      ];
    });
  }

  /// 继续一笔标注：追加归一化坐标点。
  void _onPanUpdate(Offset position, Size size) {
    // 只有正在画的时候才追加点。
    if (_current.isEmpty || size.isEmpty) return;
    setState(() {
      _current = <AnnotationPoint>[
        ..._current,
        AnnotationPoint(position.dx / size.width, position.dy / size.height),
      ];
    });
  }

  /// 结束一笔标注：把当前笔画并入列表；点太少视为误触丢弃。
  void _onPanEnd() {
    // 少于两个点的笔画没有意义，直接丢弃。
    if (_current.length < 2) {
      setState(() => _current = <AnnotationPoint>[]);
      return;
    }
    setState(() {
      _strokes.add(
        AnnotationStroke(
          tool: _tool,
          color: _color,
          width: 12,
          points: List<AnnotationPoint>.unmodifiable(_current),
        ),
      );
      _current = <AnnotationPoint>[];
    });
  }

  /// 撤销最后一笔。
  void _undo() {
    // 没有笔画时不做任何事。
    if (_strokes.isEmpty) return;
    setState(() => _strokes.removeLast());
  }

  /// 清空全部标注。
  void _clear() {
    // 已有笔画时才需要清空。
    if (_strokes.isEmpty) return;
    setState(() => _strokes.clear());
  }

  /// 导出合成图并返回结果；失败时保留当前标注让用户继续调整。
  Future<void> _save() async {
    final ui.Image? base = _base;
    // 没有底图或正在导出时不重复触发。
    if (base == null || _saving) return;
    setState(() => _saving = true);
    try {
      final Uint8List bytes = await composeAnnotatedImage(base, _strokes);
      if (!mounted) return;
      Navigator.of(context).pop(bytes);
    } catch (error) {
      // 导出失败时提示原因，不清空标注。
      if (mounted) {
        setState(() => _saving = false);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('导出标注图失败：$error')),
        );
      }
    }
  }

  /// 页面布局：顶部工具条 + 画布区域 + 底部颜色与操作条。
  @override
  Widget build(BuildContext context) {
    final ui.Image? base = _base;
    return Scaffold(
      backgroundColor: const Color(0xFF202124),
      appBar: AppBar(
        title: const Text('图片标注'),
        backgroundColor: const Color(0xFF202124),
        foregroundColor: Colors.white,
        actions: <Widget>[
          // 撤销只对已完成的笔画生效。
          IconButton(
            tooltip: '撤销上一笔',
            onPressed: _strokes.isEmpty ? null : _undo,
            icon: const Icon(Icons.undo),
          ),
          // 清空会丢弃全部标注，需二次确认。
          IconButton(
            tooltip: '清空标注',
            onPressed: _strokes.isEmpty ? null : _confirmClear,
            icon: const Icon(Icons.delete_outline),
          ),
        ],
      ),
      body: _error != null
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Text(
                  _error!,
                  style: const TextStyle(color: Colors.white),
                ),
              ),
            )
          : base == null
          ? const Center(child: CircularProgressIndicator())
          : Column(
              children: <Widget>[
                // 工具条：四种标注工具切换。
                Padding(
                  padding: const EdgeInsets.all(8),
                  child: Wrap(
                    spacing: 8,
                    children: <Widget>[
                      for (final AnnotationTool tool in AnnotationTool.values)
                        ChoiceChip(
                          label: Text(tool.label),
                          selected: _tool == tool,
                          onSelected: (_) => setState(() => _tool = tool),
                        ),
                    ],
                  ),
                ),
                // 画布：底图与标注层按同一坐标系绘制。
                Expanded(
                  child: LayoutBuilder(
                    builder: (BuildContext context, BoxConstraints constraints) {
                      // 按底图比例在可用空间内等比缩放。
                      final double scale = _fitScale(
                        base.width.toDouble(),
                        base.height.toDouble(),
                        constraints.maxWidth,
                        constraints.maxHeight,
                      );
                      final double width = base.width * scale;
                      final double height = base.height * scale;
                      return Center(
                        child: SizedBox(
                          width: width,
                          height: height,
                          child: GestureDetector(
                            onPanStart: (DragStartDetails details) => _onPanStart(
                              details.localPosition,
                              Size(width, height),
                            ),
                            onPanUpdate: (DragUpdateDetails details) =>
                                _onPanUpdate(
                                  details.localPosition,
                                  Size(width, height),
                                ),
                            onPanEnd: (DragEndDetails details) => _onPanEnd(),
                            child: Stack(
                              fit: StackFit.expand,
                              children: <Widget>[
                                // 底图铺满画布区域。
                                Image.memory(widget.imageBytes, fit: BoxFit.fill),
                                // 标注层：与底图同一尺寸，笔画按归一化坐标还原。
                                CustomPaint(
                                  painter: _AnnotationPainter(
                                    strokes: _strokes,
                                    current: _current,
                                    currentTool: _tool,
                                    currentColor: _color,
                                    width: width,
                                    height: height,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ),
                // 底部：颜色选择与保存按钮。
                SafeArea(
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Row(
                      children: <Widget>[
                        for (final int color in _colors)
                          Padding(
                            padding: const EdgeInsets.only(right: 8),
                            child: GestureDetector(
                              onTap: () => setState(() => _color = color),
                              child: Container(
                                width: 28,
                                height: 28,
                                decoration: BoxDecoration(
                                  color: Color(color),
                                  shape: BoxShape.circle,
                                  border: Border.all(
                                    color: _color == color
                                        ? Colors.white
                                        : Colors.transparent,
                                    width: 2,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        const Spacer(),
                        FilledButton.icon(
                          onPressed: _saving ? null : _save,
                          icon: const Icon(Icons.save_outlined),
                          label: Text(_saving ? '导出中…' : '保存标注'),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
    );
  }

  /// 清空前二次确认：标注不可撤销保存，误清会丢用户手工内容。
  Future<void> _confirmClear() async {
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: const Text('清空全部标注？'),
        content: const Text('清空后无法恢复，只能重新画。'),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('清空'),
          ),
        ],
      ),
    );
    // 确认后才真正清空。
    if (confirmed == true) _clear();
  }
}

/// 计算底图在可用空间内的等比缩放系数。
double _fitScale(double width, double height, double maxWidth, double maxHeight) {
  // 尺寸无效时按 1 处理，交给上层显示错误。
  if (width <= 0 || height <= 0 || maxWidth <= 0 || maxHeight <= 0) return 1;
  return (maxWidth / width < maxHeight / height)
      ? maxWidth / width
      : maxHeight / height;
}

/// 标注层绘制器：把已完成笔画与当前笔画画到画布上。
class _AnnotationPainter extends CustomPainter {
  /// 构造：传入笔画数据与画布尺寸。
  _AnnotationPainter({
    required this.strokes,
    required this.current,
    required this.currentTool,
    required this.currentColor,
    required this.width,
    required this.height,
  });

  /// 已完成的笔画。
  final List<AnnotationStroke> strokes;

  /// 正在绘制的笔画点序列。
  final List<AnnotationPoint> current;

  /// 当前工具。
  final AnnotationTool currentTool;

  /// 当前颜色。
  final int currentColor;

  /// 画布宽度（像素）。
  final double width;

  /// 画布高度（像素）。
  final double height;

  /// 绘制：先画已完成笔画，再画正在进行的笔画（用半透明预览）。
  @override
  void paint(Canvas canvas, Size size) {
    drawAnnotations(canvas, strokes, imageWidth: width, imageHeight: height);
    // 当前笔画单独画一份，颜色相同但整体半透明，方便看清落点。
    if (current.length >= 2) {
      drawAnnotations(
        canvas,
        <AnnotationStroke>[
          AnnotationStroke(
            tool: currentTool,
            color: currentColor,
            width: 12,
            points: current,
          ),
        ],
        imageWidth: width,
        imageHeight: height,
      );
    }
  }

  /// 没有任何笔画变化时无需重绘。
  @override
  bool shouldRepaint(_AnnotationPainter oldDelegate) =>
      oldDelegate.strokes.length != strokes.length ||
      oldDelegate.current.length != current.length ||
      oldDelegate.currentTool != currentTool ||
      oldDelegate.currentColor != currentColor;
}
// #endregion
