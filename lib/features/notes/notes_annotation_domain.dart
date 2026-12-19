// ─────────────────────────────────────────────────────────────
// 文件：lib/features/notes/notes_annotation_domain.dart
// 职责：图片标注的纯模型：标注工具、笔画数据与把底图+笔画合成为新 PNG 的绘制规则。
// 对外入口：AnnotationTool、AnnotationStroke、AnnotationPoint、drawAnnotations、
//           composeAnnotatedImage。
// 取舍：笔画只记录归一化坐标（相对底图宽高，0~1），因此同一份笔画可按任意显示尺寸预览、
//       再按底图原始像素导出，不需要保存屏幕坐标；不解析原图像素内容，只做叠加绘制。
// ─────────────────────────────────────────────────────────────

import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

// #region 标注模型
/// 标注工具类型。
enum AnnotationTool {
  /// 画笔：随手画线，用于圈出重点或补画箭头。
  pen('画笔'),

  /// 直线箭头：从起点指向终点，用于指示位置。
  arrow('箭头'),

  /// 椭圆圈注：画出包围首尾点的椭圆，用于圈出一块区域。
  ellipse('圈注'),

  /// 半透明高亮：在底图上盖一层粗线，用于标注文字段落。
  highlight('高亮');

  const AnnotationTool(this.label);

  /// 界面显示的中文名。
  final String label;
}

/// 归一化坐标点：x、y 为相对底图宽高的比例值（0~1）。
class AnnotationPoint {
  /// 构造：只保存比例，不依赖显示尺寸。
  const AnnotationPoint(this.x, this.y);

  /// 横向比例。
  final double x;

  /// 纵向比例。
  final double y;

  /// 按底图尺寸换算成像素坐标。
  (double, double) toPixels(double width, double height) => (x * width, y * height);
}

/// 一笔标注：工具、颜色、粗细与归一化坐标点序列。
class AnnotationStroke {
  /// 构造：points 为相对底图宽高的归一化坐标点序列。
  const AnnotationStroke({
    required this.tool,
    required this.color,
    required this.width,
    required this.points,
  });

  /// 使用的工具。
  final AnnotationTool tool;

  /// 笔画颜色（ARGB 整数值）。
  final int color;

  /// 笔画粗细，单位为底图宽度的千分比（避免与显示尺寸耦合）。
  final int width;

  /// 归一化坐标点序列；至少两个点才有意义。
  final List<AnnotationPoint> points;

  /// 按工具换算成实际绘制线宽（像素）。
  double widthInPixels(double imageWidth) =>
      (width / 1000.0) * imageWidth * (tool == AnnotationTool.highlight ? 3 : 1);
}
// #endregion

// #region 绘制与合成
/// 在画布上绘制全部笔画；底图由调用方先绘制好。
void drawAnnotations(
  ui.Canvas canvas,
  List<AnnotationStroke> strokes, {
  required double imageWidth,
  required double imageHeight,
}) {
  // 逐笔绘制：每笔独立成路径，互不影响，便于撤销。
  for (final AnnotationStroke stroke in strokes) {
    // 少于两个点的笔画没有意义，直接跳过。
    if (stroke.points.length < 2) continue;
    final ui.Paint paint = ui.Paint()
      ..style = ui.PaintingStyle.stroke
      ..strokeCap = ui.StrokeCap.round
      ..strokeJoin = ui.StrokeJoin.round
      ..strokeWidth = stroke.widthInPixels(imageWidth)
      ..color = ui.Color(stroke.color);
    // 高亮工具用半透明色，避免完全遮住底图内容。
    if (stroke.tool == AnnotationTool.highlight) {
      paint.color = paint.color.withValues(alpha: 0.35);
    }
    final (double, double) start = stroke.points.first.toPixels(
      imageWidth,
      imageHeight,
    );
    final (double, double) end = stroke.points.last.toPixels(
      imageWidth,
      imageHeight,
    );
    // 椭圆用包围首尾点的矩形构造，不画折线。
    if (stroke.tool == AnnotationTool.ellipse) {
      final ui.Rect rect = ui.Rect.fromPoints(
        ui.Offset(start.$1, start.$2),
        ui.Offset(end.$1, end.$2),
      );
      canvas.drawOval(rect, paint);
      continue;
    }
    // 其余工具画折线：画笔与高亮经过全部中间点，箭头只用首尾两点。
    final ui.Path path = ui.Path()..moveTo(start.$1, start.$2);
    if (stroke.tool == AnnotationTool.pen ||
        stroke.tool == AnnotationTool.highlight) {
      for (final AnnotationPoint point in stroke.points.skip(1)) {
        final (double, double) pixel = point.toPixels(imageWidth, imageHeight);
        path.lineTo(pixel.$1, pixel.$2);
      }
    } else {
      path.lineTo(end.$1, end.$2);
    }
    canvas.drawPath(path, paint);
    // 箭头头部：两条短线组成，夹角固定。
    if (stroke.tool == AnnotationTool.arrow) {
      final double angle = math.atan2(end.$2 - start.$2, end.$1 - start.$1);
      final double head = (stroke.widthInPixels(imageWidth) * 3).clamp(8, 60);
      const double spread = 0.52;
      // 上下各画一条短线，形成箭头尖。
      for (final double sign in const <double>[1, -1]) {
        final double a = angle + spread * sign;
        canvas.drawLine(
          ui.Offset(end.$1, end.$2),
          ui.Offset(
            end.$1 + head * math.cos(a),
            end.$2 + head * math.sin(a),
          ),
          paint,
        );
      }
    }
  }
}

/// 把底图与全部笔画合成为新的 PNG 字节。
///
/// 底图按原始像素尺寸绘制，笔画按归一化坐标还原，因此导出结果与预览一致。
Future<Uint8List> composeAnnotatedImage(
  ui.Image base,
  List<AnnotationStroke> strokes,
) async {
  final ui.PictureRecorder recorder = ui.PictureRecorder();
  final ui.Canvas canvas = ui.Canvas(recorder);
  final double width = base.width.toDouble();
  final double height = base.height.toDouble();
  // 先画底图，铺满整张画布。
  canvas.drawImageRect(
    base,
    ui.Rect.fromLTWH(0, 0, width, height),
    ui.Rect.fromLTWH(0, 0, width, height),
    ui.Paint(),
  );
  // 再叠加全部笔画。
  drawAnnotations(canvas, strokes, imageWidth: width, imageHeight: height);
  final ui.Picture picture = recorder.endRecording();
  final ui.Image output = await picture.toImage(
    base.width.clamp(1, 8192),
    base.height.clamp(1, 8192),
  );
  try {
    final ByteData? data = await output.toByteData(
      format: ui.ImageByteFormat.png,
    );
    // 编码失败时明确报错，不返回空字节冒充成功。
    if (data == null) throw StateError('标注图片编码失败');
    return data.buffer.asUint8List();
  } finally {
    // 释放合成图与绘图记录，避免解码器缓存持续增长。
    output.dispose();
    picture.dispose();
  }
}
// #endregion
