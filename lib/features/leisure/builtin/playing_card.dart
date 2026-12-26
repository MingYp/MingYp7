// ─────────────────────────────────────────────────────────────
// 文件：lib/features/leisure/builtin/playing_card.dart
// 职责：扑克牌绘制——牌面（粗体点数、矢量花色、人头牌内框、大小王）和牌背（红色暗纹金边）
//       都用 CustomPainter 画出来，供斗地主的手牌、桌面出牌、底牌与封面插画共用。
// 对外入口：PlayingCard（按宽度自适应的牌面/牌背部件）、PlayingCardPainter。
// 取舍：纯绘制、无状态、不依赖任何图片资源；牌面构图参照欢乐斗地主——左上角一列
//       粗体点数与花色（手牌重叠时只露这一列），整张露出时右下是一个大花色；右边被下一张牌
//       压住的牌（covered）只画这一列。花色用路径
//       画而不用字体里的花色字符，各机型渲染一致、也不会掉成表情符号。牌面配色固定
//       不随主题变，保证红黑花色在任何外观下都一眼可辨。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import 'doudizhu_domain.dart';

/// 一张按宽度自适应的扑克牌；高度固定为宽度的 [aspect] 倍。
class PlayingCard extends StatelessWidget {
  /// 构造：[card] 在 [faceUp] 为 false 时可为 null（只画牌背）。
  const PlayingCard({
    super.key,
    required this.card,
    required this.width,
    this.faceUp = true,
    this.selected = false,
    this.covered = false,
  });

  /// 要画的牌；盖牌时忽略。
  final DdzCard? card;

  /// 牌面宽度（逻辑像素），高度按 [aspect] 推算。
  final double width;

  /// 是否亮出牌面；false 时画牌背。
  final bool faceUp;

  /// 是否处于被选中状态：投影更大更远，像被拿起来一样。
  final bool selected;

  /// 右边是否被下一张牌压住（手牌、桌面出牌组里除最后一张外的牌）：
  /// 只画左上角一列点数花色，不画右下主图，免得主图露半截压在两张牌的交界上。
  final bool covered;

  /// 牌的高宽比：比真实扑克（约 1.4）略修长，手牌只露窄条时点数更醒目。
  static const double aspect = 1.5;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: width,
      height: width * aspect,
      child: CustomPaint(
        painter: PlayingCardPainter(faceUp: faceUp, card: card, selected: selected, covered: covered),
      ),
    );
  }
}

/// 扑克牌绘制器：牌面或牌背。
class PlayingCardPainter extends CustomPainter {
  /// 构造：faceUp 为 true 时必须给 card。
  const PlayingCardPainter({
    required this.faceUp,
    this.card,
    this.selected = false,
    this.covered = false,
  });

  final bool faceUp;
  final DdzCard? card;
  final bool selected;

  /// 右边被下一张牌压住：只画左上角一列，投影也只留在左侧一道细边。
  final bool covered;

  /// 红色花色（红心、方块）与大王的墨色。
  static const Color redInk = Color(0xFFE02B2B);

  /// 黑色花色（黑桃、梅花）与小王的墨色。
  static const Color blackInk = Color(0xFF1E1E1E);

  /// 牌面外圈的细描边。
  static const Color paperEdge = Color(0xFFD6D4CE);

  /// 牌背金边的颜色。
  static const Color backGold = Color(0xFFF3CF8A);

  @override
  void paint(Canvas canvas, Size size) {
    final RRect body = RRect.fromRectAndRadius(
      Offset.zero & size,
      Radius.circular(size.width * 0.09),
    );
    // 选中时投影更大更远，让挑出来的牌像被拿起来一样浮在手牌上方；
    // 被压住的牌只在左缘留一道细影，一排牌看上去是连着叠起来的，而不是一张张分开的小牌。
    final Paint shadow = Paint()
      ..color = Colors.black.withValues(alpha: selected ? 0.36 : (covered ? 0.18 : 0.24))
      ..maskFilter = MaskFilter.blur(BlurStyle.normal, selected ? 8 : (covered ? 2 : 3));
    canvas.drawRRect(body.shift(Offset(covered ? -1 : 0, selected ? 7 : (covered ? 1.5 : 2))), shadow);
    // 有牌且亮面就画牌面，否则一律画牌背。
    final DdzCard? c = faceUp ? card : null;
    if (c != null) {
      _paintFace(canvas, size, body, c);
    } else {
      _paintBack(canvas, size, body);
    }
  }

  /// 牌面：纸白底、左上角一列粗体点数与花色；整张露出时右下再画一个大花色。
  void _paintFace(Canvas canvas, Size size, RRect body, DdzCard c) {
    final Rect rect = Offset.zero & size;
    final double w = size.width;
    final double h = size.height;
    // 纸面自上而下从纯白到微暖灰，比纯白更有厚度。
    canvas.drawRRect(
      body,
      Paint()
        ..shader = const LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: <Color>[Color(0xFFFFFFFF), Color(0xFFF3F2EE)],
        ).createShader(rect),
    );
    canvas.drawRRect(
      body,
      Paint()
        ..color = paperEdge
        ..style = PaintingStyle.stroke
        ..strokeWidth = 0.8,
    );
    final bool bigJoker = c.rank == 17;
    final Color ink = c.isJoker
        ? (bigJoker ? redInk : blackInk)
        : (c.isRed ? redInk : blackInk);
    if (c.isJoker) {
      _paintJoker(canvas, size, bigJoker, ink);
      return;
    }

    // 左上角一列：粗体大点数（高度约占牌高 24%），正下方紧跟花色；手牌重叠时只露这一列。
    final double colX = w * 0.21;
    TextPainter rank = _text(c.rankLabel, ink, h * 0.235, FontWeight.w900);
    // 「10」两个字符太宽，缩到不超过四成牌宽，免得顶出牌边。
    if (rank.width > w * 0.42) {
      rank = _text(c.rankLabel, ink, h * 0.235 * w * 0.42 / rank.width, FontWeight.w900);
    }
    final double rankTop = h * 0.03;
    rank.paint(canvas, Offset(colX - rank.width / 2, rankTop));
    final double suitSize = h * 0.14;
    _paintSuit(
      canvas,
      c.suit,
      ink,
      Rect.fromCenter(
        center: Offset(colX, rankTop + rank.height + suitSize * 0.62),
        width: suitSize,
        height: suitSize,
      ),
    );

    // 右边被下一张牌压住就到此为止：主图露出来只会是半截，不如不画。
    if (covered) return;
    // 整张露出时右下画一个大花色；J/Q/K 不另加装饰（没有人物图，画框子只剩个空框）。
    _paintSuit(canvas, c.suit, ink, Rect.fromCenter(center: Offset(w * 0.6, h * 0.64), width: h * 0.3, height: h * 0.3));
  }

  /// 大小王：左上角竖排 JOKER，右下淡色圆底上一个「大/小」与「王」。
  void _paintJoker(Canvas canvas, Size size, bool bigJoker, Color ink) {
    final double w = size.width;
    final double h = size.height;
    const String letters = 'JOKER';
    final double letterSize = h * 0.082;
    double y = h * 0.035;
    for (int i = 0; i < letters.length; i++) {
      final TextPainter letter = _text(letters[i], ink, letterSize, FontWeight.w900);
      letter.paint(canvas, Offset(w * 0.21 - letter.width / 2, y));
      y += letterSize * 1.04;
    }
    if (covered) return;
    final Offset center = Offset(w * 0.58, h * 0.62);
    canvas.drawCircle(center, h * 0.25, Paint()..color = ink.withValues(alpha: 0.08));
    canvas.drawCircle(
      center,
      h * 0.25,
      Paint()
        ..color = ink.withValues(alpha: 0.35)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.2,
    );
    _paintCentered(canvas, _text(bigJoker ? '大' : '小', ink, h * 0.12, FontWeight.w800), center - Offset(0, h * 0.17));
    _paintCentered(canvas, _text('王', ink, h * 0.3, FontWeight.w900), center + Offset(0, h * 0.06));
  }

  /// 牌背：红色渐变底、斜向菱格暗纹、金色内框与中央小徽章。
  void _paintBack(Canvas canvas, Size size, RRect body) {
    final Rect rect = Offset.zero & size;
    final double w = size.width;
    final double h = size.height;
    canvas.drawRRect(
      body,
      Paint()
        ..shader = const LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: <Color>[Color(0xFFDC3B31), Color(0xFF9C1B16)],
        ).createShader(rect),
    );
    final RRect inner = RRect.fromRectAndRadius(
      rect.deflate(w * 0.08),
      Radius.circular(w * 0.06),
    );
    // 暗纹裁在内框里，不会溢出到金边外。
    canvas.save();
    canvas.clipRRect(inner);
    canvas.drawRect(rect, Paint()..color = const Color(0xFFB9251E));
    final Paint line = Paint()
      ..color = Colors.white.withValues(alpha: 0.14)
      ..strokeWidth = 1;
    // 两组斜线交织成菱格暗纹。
    for (double d = -h; d < w + h; d += w * 0.16) {
      canvas.drawLine(Offset(d, 0), Offset(d + h, h), line);
      canvas.drawLine(Offset(d, h), Offset(d + h, 0), line);
    }
    canvas.restore();
    canvas.drawRRect(
      inner,
      Paint()
        ..color = backGold
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.2,
    );
    // 中央徽章：金色圆环套一个淡金实心圆。
    final Offset center = Offset(w / 2, h / 2);
    canvas.drawCircle(center, w * 0.2, Paint()..color = backGold.withValues(alpha: 0.22));
    canvas.drawCircle(
      center,
      w * 0.2,
      Paint()
        ..color = backGold
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.4,
    );
  }

  /// 把 [suit]（0 黑桃、1 红心、2 梅花、3 方块）以 [color] 填充画进 [box]。
  static void _paintSuit(Canvas canvas, int suit, Color color, Rect box) {
    canvas.save();
    canvas.translate(box.left, box.top);
    canvas.scale(box.width / 100, box.height / 100);
    canvas.drawPath(
      _suitPath(suit),
      Paint()
        ..color = color
        ..isAntiAlias = true,
    );
    canvas.restore();
  }

  /// 花色路径：都在 100×100 的方框里画，由调用方按需缩放。
  static Path _suitPath(int suit) {
    switch (suit) {
      case 0:
        // 黑桃：倒置的心形加底部张开的短柄。
        return Path()
          ..moveTo(50, 0)
          ..cubicTo(60, 18, 98, 40, 98, 62)
          ..cubicTo(98, 78, 86, 88, 74, 88)
          ..cubicTo(64, 88, 56, 82, 52, 74)
          ..cubicTo(51, 72, 49, 72, 48, 74)
          ..cubicTo(44, 82, 36, 88, 26, 88)
          ..cubicTo(14, 88, 2, 78, 2, 62)
          ..cubicTo(2, 40, 40, 18, 50, 0)
          ..close()
          ..addPath(_stem(), Offset.zero);
      case 1:
        // 红心：两个圆弧鼓出上沿，收到底部尖角。
        return Path()
          ..moveTo(50, 96)
          ..cubicTo(10, 64, 0, 40, 0, 28)
          ..cubicTo(0, 10, 14, 0, 27, 0)
          ..cubicTo(38, 0, 46, 6, 50, 14)
          ..cubicTo(54, 6, 62, 0, 73, 0)
          ..cubicTo(86, 0, 100, 10, 100, 28)
          ..cubicTo(100, 40, 90, 64, 50, 96)
          ..close();
      case 2:
        // 梅花：三个等大的圆加底部张开的短柄。
        return Path()
          ..addOval(Rect.fromCenter(center: const Offset(50, 21), width: 42, height: 42))
          ..addOval(Rect.fromCenter(center: const Offset(27, 50), width: 42, height: 42))
          ..addOval(Rect.fromCenter(center: const Offset(73, 50), width: 42, height: 42))
          ..addPath(_stem(), Offset.zero);
      default:
        // 方块：四条略向外鼓的弧边。
        return Path()
          ..moveTo(50, 0)
          ..quadraticBezierTo(84, 26, 100, 50)
          ..quadraticBezierTo(84, 74, 50, 100)
          ..quadraticBezierTo(16, 74, 0, 50)
          ..quadraticBezierTo(16, 26, 50, 0)
          ..close();
    }
  }

  /// 黑桃与梅花底部的短柄：从 y=62 张到 y=100。
  static Path _stem() {
    return Path()
      ..moveTo(40, 100)
      ..cubicTo(42, 84, 46, 74, 50, 62)
      ..cubicTo(54, 74, 58, 84, 60, 100)
      ..close();
  }

  /// 以 [center] 为中心画一段已排版的文字。
  static void _paintCentered(Canvas canvas, TextPainter painter, Offset center) {
    painter.paint(canvas, center - Offset(painter.width / 2, painter.height / 2));
  }

  /// 构造一行已排版的文字；拉丁字母与数字固定用 Roboto 的黑体字重，行高压到 1，位置完全由调用方控制。
  static TextPainter _text(String text, Color color, double size, FontWeight weight) {
    return TextPainter(
      text: TextSpan(
        text: text,
        style: TextStyle(
          color: color,
          fontSize: size,
          fontWeight: weight,
          height: 1,
          letterSpacing: -size * 0.03,
          fontFamily: 'Roboto',
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
  }

  @override
  bool shouldRepaint(covariant PlayingCardPainter oldDelegate) =>
      oldDelegate.faceUp != faceUp ||
      oldDelegate.card != card ||
      oldDelegate.selected != selected ||
      oldDelegate.covered != covered;
}
