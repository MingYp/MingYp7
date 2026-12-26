// ─────────────────────────────────────────────────────────────
// 文件：lib/features/leisure/builtin/leisure_game_art.dart
// 职责：内置两款联机小游戏的插画与配色——五子棋的木纹棋盘、立体棋子、封面；
//       斗地主的绿绒牌桌与扇形摊牌封面。封面在休闲列表卡片与联机大厅顶部共用。
// 对外入口：GomokuArt、GomokuCoverPainter、DoudizhuFelt、DoudizhuCoverPainter。
// 取舍：全部用 CustomPainter 画，不引入图片资源；木纹、绒面颗粒用固定种子生成，
//       每次重绘结果一致不会闪动。棋盘与牌桌的颜色固定不随主题翻转（它们是「实物」），
//       只有页面背景会按明暗模式取不同的纸色。
// ─────────────────────────────────────────────────────────────

import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'doudizhu_domain.dart';
import 'playing_card.dart';

/// 五子棋绘制素材：木纹底板、棋子、棋盘线颜色。
abstract final class GomokuArt {
  /// 棋盘线与星位的颜色。
  static const Color lineColor = Color(0xFF4A2E12);

  /// 最后一手的标记色（朱红）。
  static const Color markColor = Color(0xFFE8563F);

  /// 胜利连线与棋子金环的颜色。
  static const Color goldColor = Color(0xFFF5B942);

  /// 画一块木纹棋盘底板：对角渐变的木色、十余条低透明度横向木纹、内外两圈细边。
  static void paintWood(Canvas canvas, Rect rect, bool dark, {double radius = 0}) {
    final RRect rrect = RRect.fromRectAndRadius(rect, Radius.circular(radius));
    canvas.drawRRect(
      rrect,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: dark
              ? const <Color>[Color(0xFFD8B072), Color(0xFFB7874A)]
              : const <Color>[Color(0xFFF4D6A0), Color(0xFFDFAD62)],
        ).createShader(rect),
    );
    // 木纹裁在底板内，不会画到圆角外。
    canvas.save();
    canvas.clipRRect(rrect);
    final Paint grain = Paint()
      ..color = const Color(0xFF7A4A1E)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1;
    const int lines = 16;
    final double step = rect.height / lines;
    for (int i = 0; i < lines; i++) {
      final double y = rect.top + step * (i + 0.5);
      final Path path = Path()..moveTo(rect.left, y);
      // 每条木纹用很小的正弦起伏模拟木头的波纹，透明度按行号错开，避免看上去像条纹。
      for (double x = rect.left; x <= rect.right; x += rect.width / 6) {
        path.lineTo(x, y + math.sin(x / rect.width * 6 + i) * step * 0.18);
      }
      grain.color = const Color(
        0xFF7A4A1E,
      ).withValues(alpha: 0.05 + 0.02 * ((i * 7) % 3));
      canvas.drawPath(path, grain);
    }
    canvas.restore();
    // 内侧一圈细边让棋盘有厚度感，外圈再压一道极淡的暗边收口。
    canvas.drawRRect(
      rrect.deflate(5),
      Paint()
        ..color = const Color(0xFF7A4A1E).withValues(alpha: 0.28)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1,
    );
    canvas.drawRRect(
      rrect,
      Paint()
        ..color = Colors.black.withValues(alpha: 0.16)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1,
    );
  }

  /// 在 [center] 画一颗带高光与质感的棋子；[stone] 为 1 黑 2 白，[alpha] 用于整体变暗（非胜利棋子）。
  static void paintStone(
    Canvas canvas,
    Offset center,
    double radius,
    int stone, {
    double alpha = 1,
  }) {
    final Rect oval = Rect.fromCircle(center: center, radius: radius);
    final Paint body = Paint()..color = Colors.white.withValues(alpha: alpha);
    if (stone == 1) {
      // 黑子：左上受光的径向渐变加一小团模糊高光。
      body.shader = const RadialGradient(
        center: Alignment(-0.38, -0.42),
        radius: 1.25,
        colors: <Color>[Color(0xFF777773), Color(0xFF1C1C1A), Color(0xFF070706)],
        stops: <double>[0, 0.55, 1],
      ).createShader(oval);
      canvas.drawCircle(center, radius, body);
      canvas.drawCircle(
        center + Offset(-radius * 0.35, -radius * 0.42),
        radius * 0.24,
        Paint()
          ..color = Colors.white.withValues(alpha: 0.22 * alpha)
          ..maskFilter = MaskFilter.blur(BlurStyle.normal, radius * 0.18),
      );
      return;
    }
    // 白子：象牙白的径向渐变加一圈极细的灰边，避免白子在浅色木纹上「化掉」。
    body.shader = const RadialGradient(
      center: Alignment(-0.38, -0.42),
      radius: 1.3,
      colors: <Color>[Color(0xFFFFFFFF), Color(0xFFF1F0EA), Color(0xFFC9C8BE)],
      stops: <double>[0, 0.6, 1],
    ).createShader(oval);
    canvas.drawCircle(center, radius, body);
    canvas.drawCircle(
      center,
      radius - 0.4,
      Paint()
        ..color = const Color(0xFFABA99E).withValues(alpha: 0.55 * alpha)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 0.8,
    );
  }

  /// 画一颗棋子的投影（与棋子分离，便于把所有投影合成一次模糊绘制）。
  static void addStoneShadow(Path path, Offset center, double radius) {
    path.addOval(
      Rect.fromCircle(center: center + Offset(0, radius * 0.16), radius: radius),
    );
  }
}

/// 五子棋封面：整幅木纹棋盘，右侧一组黑棋连成金线五连，四周散落白棋。
class GomokuCoverPainter extends CustomPainter {
  /// 构造：[dark] 只影响木色深浅。
  const GomokuCoverPainter({required this.dark});

  final bool dark;

  @override
  void paint(Canvas canvas, Size size) {
    final Rect rect = Offset.zero & size;
    // 网格线与棋子按整张棋盘画，裁进封面矩形，父级圆角裁切前就不会越界。
    canvas.save();
    canvas.clipRect(rect);
    GomokuArt.paintWood(canvas, rect, dark);
    // 封面只画棋盘的一部分：按宽度分 9 格，行数随高度自然裁切。
    final double cell = size.width / 9;
    final double pad = cell * 0.5;
    final int cols = 10;
    final int rows = (size.height / cell).ceil() + 1;
    Offset at(int r, int c) => Offset(pad + c * cell, pad + r * cell);
    final Paint line = Paint()
      ..color = GomokuArt.lineColor.withValues(alpha: 0.8)
      ..strokeWidth = 1;
    for (int c = 0; c < cols; c++) {
      canvas.drawLine(at(-1, c), at(rows, c), line);
    }
    for (int r = 0; r < rows; r++) {
      canvas.drawLine(at(r, -1), at(r, cols), line);
    }
    // 五连黑棋横排在第 2 行居中，白棋散在上下两行；左下角留给大厅标题，不放棋子。
    const List<(int, int)> black = <(int, int)>[(2, 2), (2, 3), (2, 4), (2, 5), (2, 6)];
    const List<(int, int)> white = <(int, int)>[
      (1, 1), (1, 3), (1, 6), (3, 5), (3, 7),
    ];
    final double radius = cell * 0.44;
    final Path shadows = Path();
    for (final (int r, int c) in black) {
      GomokuArt.addStoneShadow(shadows, at(r, c), radius);
    }
    for (final (int r, int c) in white) {
      GomokuArt.addStoneShadow(shadows, at(r, c), radius);
    }
    canvas.drawPath(
      shadows,
      Paint()
        ..color = Colors.black.withValues(alpha: 0.26)
        ..maskFilter = MaskFilter.blur(BlurStyle.normal, radius * 0.16),
    );
    canvas.drawLine(
      at(black.first.$1, black.first.$2),
      at(black.last.$1, black.last.$2),
      Paint()
        ..color = GomokuArt.goldColor.withValues(alpha: 0.9)
        ..strokeWidth = radius * 0.34
        ..strokeCap = StrokeCap.round,
    );
    for (final (int r, int c) in black) {
      GomokuArt.paintStone(canvas, at(r, c), radius, 1);
      canvas.drawCircle(
        at(r, c),
        radius * 1.04,
        Paint()
          ..color = GomokuArt.goldColor
          ..style = PaintingStyle.stroke
          ..strokeWidth = radius * 0.16,
      );
    }
    for (final (int r, int c) in white) {
      GomokuArt.paintStone(canvas, at(r, c), radius, 2);
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant GomokuCoverPainter oldDelegate) => oldDelegate.dark != dark;
}

/// 斗地主牌桌配色与绿绒底绘制。
abstract final class DoudizhuFelt {
  /// 绒面顶部颜色。
  static const Color top = Color(0xFF3A8A5C);

  /// 绒面底部颜色。
  static const Color bottom = Color(0xFF1F5E3A);

  /// 顶灯打在牌桌中央的高光色。
  static const Color glow = Color(0xFF6FBF8C);

  /// 金色：地主标识、倍数、结算卡描边。
  static const Color gold = Color(0xFFF3C969);

  /// 主按钮（出牌）的琥珀色与其上的深色字。
  static const Color amber = Color(0xFFF0A93B);
  static const Color amberInk = Color(0xFF3A2400);

  /// 结算卡等浮层的深绿底。
  static const Color card = Color(0xFF1B4A30);

  /// 画一块绿绒牌桌：上下渐变、中央柔光、固定种子的绒面颗粒。
  static void paint(Canvas canvas, Rect rect) {
    canvas.drawRect(
      rect,
      Paint()
        ..shader = const LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: <Color>[top, bottom],
        ).createShader(rect),
    );
    // 中央柔光模拟顶灯，只覆盖一块圆形区域。
    final Rect halo = Rect.fromCircle(
      center: rect.center - Offset(0, rect.height * 0.12),
      radius: rect.width * 0.78,
    );
    canvas.drawRect(
      rect,
      Paint()
        ..shader = RadialGradient(
          colors: <Color>[glow.withValues(alpha: 0.32), glow.withValues(alpha: 0)],
        ).createShader(halo),
    );
    // 绒面颗粒：固定种子的一像素短竖线，密度随面积变化。
    final Paint grain = Paint()
      ..color = Colors.white.withValues(alpha: 0.05)
      ..strokeWidth = 1;
    final math.Random rng = math.Random(7);
    final int count = (rect.width * rect.height / 150).round();
    for (int i = 0; i < count; i++) {
      final Offset p = Offset(
        rect.left + rng.nextDouble() * rect.width,
        rect.top + rng.nextDouble() * rect.height,
      );
      canvas.drawLine(p, p + const Offset(0, 1.2), grain);
    }
  }
}

/// 整页绿绒背景绘制器；画面内容固定，父级重建时不需要重画。
class DoudizhuFeltPainter extends CustomPainter {
  /// 构造：无参数，整页只画一次。
  const DoudizhuFeltPainter();

  @override
  void paint(Canvas canvas, Size size) {
    // 牌桌上下各压一道暗边，让中间的出牌区更像坐在桌前看过去。
    DoudizhuFelt.paint(canvas, Offset.zero & size);
    canvas.drawRect(
      Offset.zero & size,
      Paint()
        ..shader = const LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          stops: <double>[0, 0.18, 0.82, 1],
          colors: <Color>[Color(0x33000000), Color(0x00000000), Color(0x00000000), Color(0x40000000)],
        ).createShader(Offset.zero & size),
    );
    // 横屏时在桌面中上部压一个极淡的「斗地主」水印，呼应欢乐斗地主的桌面 Logo；竖屏兜底排布太挤不画。
    if (size.width > size.height) {
      final TextPainter mark = TextPainter(
        text: TextSpan(
          text: '斗地主',
          style: TextStyle(
            color: Colors.white.withValues(alpha: 0.07),
            fontSize: math.min(size.width * 0.11, size.height * 0.2),
            fontWeight: FontWeight.w900,
            letterSpacing: size.width * 0.01,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      mark.paint(canvas, Offset((size.width - mark.width) / 2, size.height * 0.3 - mark.height / 2));
    }
  }

  @override
  bool shouldRepaint(covariant DoudizhuFeltPainter oldDelegate) => false;
}

/// 斗地主封面：绿绒牌桌上向右扇形摊开的四张牌（小王、红心 K、黑桃 A、一张盖牌）。
class DoudizhuCoverPainter extends CustomPainter {
  /// 构造：无参数，画面固定。
  const DoudizhuCoverPainter();

  @override
  void paint(Canvas canvas, Size size) {
    final Rect rect = Offset.zero & size;
    DoudizhuFelt.paint(canvas, rect);
    // 封面较矮（横屏大厅只有 150 高）时按高度缩放，扇形牌顶不被裁掉。
    final double cardW = math.min(size.width * 0.22, size.height * 0.5);
    final double cardH = cardW * PlayingCard.aspect;
    // 扇形的支点在牌的左下角附近，三张牌依次向右旋转。
    final Offset pivot = Offset(size.width * 0.6, size.height * 0.98);
    final List<(DdzCard?, double, double)> fan = <(DdzCard?, double, double)>[
      (null, -0.5, 0.0),
      (DdzCard.of(52), -0.3, 10.0),
      (DdzCard.ofSuitRank(1, 13), -0.1, 20.0),
      (DdzCard.ofSuitRank(0, 14), 0.12, 30.0),
    ];
    for (final (DdzCard? card, double angle, double lift) in fan) {
      canvas.save();
      canvas.translate(pivot.dx, pivot.dy - lift);
      canvas.rotate(angle);
      canvas.translate(-cardW * 0.5, -cardH);
      PlayingCardPainter(faceUp: card != null, card: card, covered: lift < 30).paint(
        canvas,
        Size(cardW, cardH),
      );
      canvas.restore();
    }
    // 左上角一排三张小盖牌代表底牌，呼应牌桌。
    final double miniW = math.min(size.width * 0.085, size.height * 0.24);
    for (int i = 0; i < 3; i++) {
      canvas.save();
      canvas.translate(size.width * 0.12 + i * miniW * 0.62, size.height * 0.14);
      PlayingCardPainter(faceUp: false).paint(canvas, Size(miniW, miniW * PlayingCard.aspect));
      canvas.restore();
    }
    // 金色圆环点缀在扇形牌后方。
    canvas.drawCircle(
      Offset(size.width * 0.74, size.height * 0.4),
      math.min(size.width * 0.19, size.height * 0.4),
      Paint()
        ..color = DoudizhuFelt.gold.withValues(alpha: 0.16)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2,
    );
  }

  @override
  bool shouldRepaint(covariant DoudizhuCoverPainter oldDelegate) => false;
}
