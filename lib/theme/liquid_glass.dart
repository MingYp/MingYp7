// ─────────────────────────────────────────────────────────────
// 文件：lib/theme/liquid_glass.dart
// 职责：液态玻璃（Liquid Glass）视觉令牌与基础组件：渐变背景、玻璃面板、玻璃图标按钮、
//       胶囊按钮与底部悬浮胶囊导航栏，供首页、工具、对话、我的四个壳层分页共用。
// 对外入口：LiquidGlassPalette（明暗两套令牌）、GlassBackground、GlassPanel、
//           GlassIconButton、GlassPillButton、GlassNavItem、GlassPillNavBar。
// 取舍：参考 MonetSU / iOS Liquid Glass 的半透明磨砂、细高光描边与柔和阴影，但全部用
//       Flutter 原生 BackdropFilter / 渐变实现，不引入第三方 UI 库或着色器资源。
//       背景模糊（BackdropFilter）开销较高，只在少量静态大块（导航栏、助手卡、二维码卡）
//       开启；列表里的工具小格用半透明渐变 + 高光描边模拟，滚动时不逐项模糊。
//       颜色只从本文件令牌与 Theme 取，不在业务页面写死具体色值。
// ─────────────────────────────────────────────────────────────

import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';

// #region 视觉令牌
/// 液态玻璃在浅色/深色主题下的配色令牌；页面只读取令牌，不各自写死颜色。
class LiquidGlassPalette {
  /// 构造：明暗两套色值集中在此，改一处即可整体换肤。
  const LiquidGlassPalette({
    required this.background,
    required this.blobBlue,
    required this.blobViolet,
    required this.blobCyan,
    required this.glassTop,
    required this.glassBottom,
    required this.glassSolid,
    required this.rimOuter,
    required this.rimInner,
    required this.navIndicator,
    required this.shadow,
    required this.accent,
    required this.accentSoft,
    required this.textSecondary,
  });

  /// 页面渐变背景的三段颜色：左上、中部、右下。
  final List<Color> background;

  /// 背景装饰光斑的三组颜色（蓝、紫、青），用于画出柔和的彩色氛围。
  final Color blobBlue;
  final Color blobViolet;
  final Color blobCyan;

  /// 玻璃面板从上到下的渐变填充色。
  final Color glassTop;
  final Color glassBottom;

  /// 不开启模糊时使用的半透明纯色底（设置页卡片等大量重复元素）。
  final Color glassSolid;

  /// 玻璃外圈细描边（压暗轮廓）与内圈高光描边（提亮边缘）。
  final Color rimOuter;
  final Color rimInner;

  /// 底部导航选中项背后的胶囊高亮色。
  final Color navIndicator;

  /// 玻璃面板的柔和投影色。
  final Color shadow;

  /// 选中态、主操作使用的强调色及其淡色容器。
  final Color accent;
  final Color accentSoft;

  /// 次要文字色：未选中导航项、副标题等低对比文字。
  final Color textSecondary;

  /// 浅色令牌：淡蓝紫渐变背景 + 乳白半透明玻璃，对应设计稿的浅色版。
  static const LiquidGlassPalette light = LiquidGlassPalette(
    background: <Color>[Color(0xFFF1F4FF), Color(0xFFF7F5FF), Color(0xFFE9F3FB)],
    blobBlue: Color(0x334F7CF7),
    blobViolet: Color(0x336F5BE0),
    blobCyan: Color(0x3357C7E8),
    glassTop: Color(0xC7FFFFFF),
    glassBottom: Color(0x6BFFFFFF),
    glassSolid: Color(0x9EFFFFFF),
    rimOuter: Color(0x12000000),
    rimInner: Color(0xBFFFFFFF),
    navIndicator: Color(0x99FFFFFF),
    shadow: Color(0x14000000),
    accent: Color(0xFF4F6F96),
    accentSoft: Color(0x33A3BDDF),
    textSecondary: Color(0xFF5C6470),
  );

  /// 深色令牌：深蓝紫渐变背景 + 低透明度暗玻璃，保持与浅色同一套结构。
  static const LiquidGlassPalette dark = LiquidGlassPalette(
    background: <Color>[Color(0xFF0B1020), Color(0xFF141A2C), Color(0xFF0D1626)],
    blobBlue: Color(0x334F7CF7),
    blobViolet: Color(0x336F5BE0),
    blobCyan: Color(0x2E2F8FA8),
    glassTop: Color(0x24FFFFFF),
    glassBottom: Color(0x0FFFFFFF),
    glassSolid: Color(0xB31B2233),
    rimOuter: Color(0x1AFFFFFF),
    rimInner: Color(0x33FFFFFF),
    navIndicator: Color(0x1FFFFFFF),
    shadow: Color(0x66000000),
    accent: Color(0xFFA3BDDF),
    accentSoft: Color(0x334F6F96),
    textSecondary: Color(0xFFA2A9B3),
  );

  /// 按当前主题明暗取对应令牌。
  static LiquidGlassPalette of(BuildContext context) =>
      Theme.of(context).brightness == Brightness.dark ? dark : light;
}
// #endregion

// #region 渐变背景
/// 全屏液态玻璃背景：三段柔和渐变叠加几团低透明度彩色光斑。
///
/// 纯静态绘制，不用 BackdropFilter，作为整个四 Tab 壳层的最底层，开销很低。
class GlassBackground extends StatelessWidget {
  /// 构造：child 为铺在背景之上的页面内容。
  const GlassBackground({super.key, this.child});

  /// 叠在渐变背景之上的内容。
  final Widget? child;

  /// 构建渐变底色、光斑画布与子内容。
  @override
  Widget build(BuildContext context) {
    final LiquidGlassPalette palette = LiquidGlassPalette.of(context);
    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: palette.background,
        ),
      ),
      child: Stack(
        fit: StackFit.expand,
        children: <Widget>[
          // 光斑层：按屏幕比例定位，横竖屏都不会跑出可视区。
          RepaintBoundary(
            child: CustomPaint(painter: _GlassBlobPainter(palette)),
          ),
          ?child,
        ],
      ),
    );
  }
}

/// 背景光斑画法：右上蓝、左中紫、左下青三团径向渐变，模拟液态玻璃背后的彩色光晕。
class _GlassBlobPainter extends CustomPainter {
  /// 构造：取当前明暗令牌里的三组光斑色。
  const _GlassBlobPainter(this.palette);

  /// 当前主题对应的液态玻璃配色。
  final LiquidGlassPalette palette;

  /// 绘制三团径向渐变光斑；颜色本身带低透明度，边缘自然淡出。
  @override
  void paint(Canvas canvas, Size size) {
    // 光斑半径按短边比例给，避免宽屏上光斑被拉成椭圆。
    final double unit = size.shortestSide;
    _drawBlob(canvas, Offset(size.width * 0.88, size.height * 0.10), unit * 0.55, palette.blobBlue);
    _drawBlob(canvas, Offset(size.width * 0.06, size.height * 0.42), unit * 0.50, palette.blobViolet);
    _drawBlob(canvas, Offset(size.width * 0.78, size.height * 0.92), unit * 0.58, palette.blobCyan);
  }

  /// 画一团从中心向外淡出的圆形光斑。
  void _drawBlob(Canvas canvas, Offset center, double radius, Color color) {
    final Paint paint = Paint()
      ..shader = RadialGradient(
        colors: <Color>[color, color.withValues(alpha: 0)],
      ).createShader(Rect.fromCircle(center: center, radius: radius));
    canvas.drawCircle(center, radius, paint);
  }

  /// 令牌不变就不重绘；换明暗主题时令牌是不同实例，会正常触发重绘。
  @override
  bool shouldRepaint(_GlassBlobPainter oldDelegate) =>
      oldDelegate.palette != palette;
}
// #endregion

// #region 玻璃面板
/// 圆角玻璃面板：半透明渐变底 + 内圈高光描边 + 外圈细描边 + 柔和投影。
///
/// [blur] 为 true 时开启背景模糊（BackdropFilter），只建议用在少量静态大块上；
/// 列表里的小卡片保持 false，仅靠半透明渐变表现玻璃感，避免逐项模糊拖慢滚动。
class GlassPanel extends StatelessWidget {
  /// 构造：可指定圆角、内边距、是否模糊、点击回调与额外染色。
  const GlassPanel({
    super.key,
    required this.child,
    this.padding,
    this.margin,
    this.borderRadius = 26,
    this.blur = false,
    this.blurSigma = 18,
    this.onTap,
    this.tint,
  });

  /// 面板内容。
  final Widget child;

  /// 内容内边距；为空时由调用方自行控制内部留白。
  final EdgeInsetsGeometry? padding;

  /// 面板外边距；常用于列表项之间的间隔。
  final EdgeInsetsGeometry? margin;

  /// 圆角半径；胶囊形状传高度的一半。
  final double borderRadius;

  /// 是否开启背景模糊；静态大卡片用 true，列表小格用 false。
  final bool blur;

  /// 模糊强度（sigma），仅在 [blur] 为 true 时生效。
  final double blurSigma;

  /// 点击回调；为空时面板不可点击，也不建水波纹层。
  final VoidCallback? onTap;

  /// 叠加在玻璃渐变上的淡色（如主色淡染），为空时只用标准玻璃色。
  final Color? tint;

  /// 构建外圈阴影、裁剪、可选模糊与内部渐变描边。
  @override
  Widget build(BuildContext context) {
    final LiquidGlassPalette palette = LiquidGlassPalette.of(context);
    final BorderRadius radius = BorderRadius.circular(borderRadius);
    final Color top = tint == null ? palette.glassTop : Color.alphaBlend(tint!, palette.glassTop);
    final Color bottom = tint == null ? palette.glassBottom : Color.alphaBlend(tint!, palette.glassBottom);
    // 渐变填充 + 内圈高光描边：玻璃质感主要来自这两层。
    final BoxDecoration fill = BoxDecoration(
      borderRadius: radius,
      gradient: LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: <Color>[top, bottom],
      ),
      border: Border.all(color: palette.rimInner, width: 1),
    );
    Widget content = padding == null
        ? child
        : Padding(padding: padding!, child: child);
    // 可点击时把水波纹放在面板内部，保证按压反馈显示在玻璃之上而不是被背景遮住。
    if (onTap != null) {
      content = Material(
        color: Colors.transparent,
        child: Ink(decoration: fill, child: InkWell(
          onTap: onTap,
          borderRadius: radius,
          child: content,
        )),
      );
    } else {
      content = DecoratedBox(decoration: fill, child: content);
    }
    // 模糊只裁剪内部内容，不裁剪外圈投影；RepaintBoundary 隔离模糊重绘范围。
    Widget clipped = ClipRRect(
      borderRadius: radius,
      child: blur
          ? RepaintBoundary(
              child: BackdropFilter(
                filter: ImageFilter.blur(sigmaX: blurSigma, sigmaY: blurSigma),
                child: content,
              ),
            )
          : content,
    );
    return Container(
      margin: margin,
      decoration: BoxDecoration(
        borderRadius: radius,
        boxShadow: <BoxShadow>[
          BoxShadow(
            color: palette.shadow,
            blurRadius: 22,
            offset: const Offset(0, 10),
          ),
        ],
        // 外圈细描边压出轮廓，深色模式下也能和背景分开。
        border: Border.all(color: palette.rimOuter, width: 0.8),
      ),
      child: clipped,
    );
  }
}
// #endregion

// #region 小按钮
/// 玻璃圆形图标按钮：与底部导航同一套玻璃质感，用于首页标题栏搜索等小操作。
class GlassIconButton extends StatelessWidget {
  /// 构造：图标、提示文字与点击回调。
  const GlassIconButton({
    super.key,
    required this.icon,
    required this.tooltip,
    required this.onPressed,
  });

  /// 按钮图标。
  final IconData icon;

  /// 长按与读屏提示文字。
  final String tooltip;

  /// 点击回调；为空时按钮呈禁用态。
  final VoidCallback? onPressed;

  /// 构建 42 见方的玻璃圆钮。
  @override
  Widget build(BuildContext context) {
    final LiquidGlassPalette palette = LiquidGlassPalette.of(context);
    final ThemeData theme = Theme.of(context);
    return Tooltip(
      message: tooltip,
      child: GlassPanel(
        borderRadius: 21,
        blur: true,
        blurSigma: 12,
        onTap: onPressed,
        child: SizedBox(
          width: 42,
          height: 42,
          child: Icon(
            icon,
            size: 22,
            color: onPressed == null
                ? theme.colorScheme.onSurface.withValues(alpha: 0.38)
                : palette.accent,
          ),
        ),
      ),
    );
  }
}

/// 玻璃胶囊按钮：用于首页「开始对话」这类主操作，白玻璃底 + 强调色文字。
class GlassPillButton extends StatelessWidget {
  /// 构造：按钮文字、可选前置图标与点击回调。
  const GlassPillButton({
    super.key,
    required this.label,
    required this.onTap,
    this.icon,
  });

  /// 按钮文字。
  final String label;

  /// 可选的前置图标。
  final IconData? icon;

  /// 点击回调。
  final VoidCallback onTap;

  /// 构建白玻璃胶囊，内部图标与文字同色。
  @override
  Widget build(BuildContext context) {
    final LiquidGlassPalette palette = LiquidGlassPalette.of(context);
    return GlassPanel(
      borderRadius: 999,
      blur: true,
      blurSigma: 10,
      onTap: onTap,
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 11),
      tint: palette.rimInner.withValues(alpha: 0.55),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          if (icon != null) ...<Widget>[
            Icon(icon, size: 18, color: palette.accent),
            const SizedBox(width: 6),
          ],
          Text(
            label,
            style: Theme.of(context).textTheme.labelLarge?.copyWith(
              color: palette.accent,
              fontWeight: FontWeight.w700,
            ),
          ),
        ],
      ),
    );
  }
}
// #endregion

// #region 底部胶囊导航
/// 底部导航的一项：未选中与选中两套图标 + 文字标签。
class GlassNavItem {
  /// 构造：三项都为必填，避免出现空标签或空图标。
  const GlassNavItem({
    required this.icon,
    required this.selectedIcon,
    required this.label,
  });

  /// 未选中时的线框图标。
  final IconData icon;

  /// 选中时的实心图标。
  final IconData selectedIcon;

  /// 底部显示的中文标签。
  final String label;
}

/// 悬浮液态玻璃胶囊导航栏：半透明磨砂底 + 选中胶囊滑动动画。
///
/// 高度固定 68，调用方负责外层左右留白与底部安全区。
class GlassPillNavBar extends StatelessWidget {
  /// 构造：导航项、当前下标与切换回调。
  const GlassPillNavBar({
    super.key,
    required this.items,
    required this.selectedIndex,
    required this.onSelected,
  });

  /// 全部导航项，按展示顺序排列。
  final List<GlassNavItem> items;

  /// 当前选中项下标。
  final int selectedIndex;

  /// 点击某项后的回调。
  final ValueChanged<int> onSelected;

  /// 构建胶囊玻璃底、滑动选中块与四个导航按钮。
  @override
  Widget build(BuildContext context) {
    final LiquidGlassPalette palette = LiquidGlassPalette.of(context);
    final BorderRadius radius = BorderRadius.circular(34);
    // 选中块的水平对齐值：-1 最左、1 最右，按当前下标线性映射。
    final double alignmentX = items.length <= 1
        ? 0
        : -1 + 2 * selectedIndex / (items.length - 1);
    return Container(
      height: 68,
      decoration: BoxDecoration(
        borderRadius: radius,
        boxShadow: <BoxShadow>[
          BoxShadow(
            color: palette.shadow,
            blurRadius: 24,
            offset: const Offset(0, 10),
          ),
        ],
        border: Border.all(color: palette.rimOuter, width: 0.8),
      ),
      child: ClipRRect(
        borderRadius: radius,
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 22, sigmaY: 22),
          child: DecoratedBox(
            decoration: BoxDecoration(
              borderRadius: radius,
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: <Color>[palette.glassTop, palette.glassBottom],
              ),
              border: Border.all(color: palette.rimInner, width: 1),
            ),
            child: Material(
              color: Colors.transparent,
              child: Stack(
                children: <Widget>[
                  // 选中胶囊：位置变化用缓动过渡，点击切换时平滑滑到新 Tab。
                  AnimatedAlign(
                    duration: const Duration(milliseconds: 260),
                    curve: Curves.easeOutCubic,
                    alignment: Alignment(alignmentX, 0),
                    child: FractionallySizedBox(
                      widthFactor: 1 / items.length,
                      heightFactor: 1,
                      child: Padding(
                        padding: const EdgeInsets.all(6),
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            color: palette.navIndicator,
                            borderRadius: BorderRadius.circular(28),
                            border: Border.all(
                              color: palette.rimInner.withValues(alpha: 0.7),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                  // 四个按钮平分宽度，盖在选中胶囊之上。
                  Row(
                    children: <Widget>[
                      for (int index = 0; index < items.length; index++)
                        Expanded(
                          child: _GlassNavButton(
                            item: items[index],
                            selected: index == selectedIndex,
                            onTap: () => onSelected(index),
                          ),
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 导航栏里的单个按钮：图标在上、文字在下，选中态换强调色。
class _GlassNavButton extends StatelessWidget {
  /// 构造：对应导航项、是否选中与点击回调。
  const _GlassNavButton({
    required this.item,
    required this.selected,
    required this.onTap,
  });

  /// 这一项展示的图标与文字。
  final GlassNavItem item;

  /// 是否为当前选中项。
  final bool selected;

  /// 点击回调。
  final VoidCallback onTap;

  /// 构建整格可点的图标文字按钮。
  @override
  Widget build(BuildContext context) {
    final LiquidGlassPalette palette = LiquidGlassPalette.of(context);
    final Color color = selected ? palette.accent : palette.textSecondary;
    return Semantics(
      button: true,
      selected: selected,
      label: item.label,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(28),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: <Widget>[
              Icon(selected ? item.selectedIcon : item.icon, size: 24, color: color),
              const SizedBox(height: 3),
              Text(
                item.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11,
                  height: 1.1,
                  fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                  color: color,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
// #endregion
