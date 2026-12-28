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

import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show FragmentProgram, FragmentShader, ImageFilter;

import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';
import 'package:flutter/scheduler.dart' show Ticker;
import 'package:flutter/services.dart';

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
    glassTop: Color(0xD1FFFFFF),
    glassBottom: Color(0x99FFFFFF),
    glassSolid: Color(0x9EFFFFFF),
    rimOuter: Color(0x12000000),
    rimInner: Color(0xBFFFFFFF),
    // 静止选中高亮对齐 MonetSU：浅色下是一层淡灰（黑 7.4%），不是发白的亮块。
    navIndicator: Color(0x13000000),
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
    navIndicator: Color(0x1AFFFFFF),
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

/// 悬浮液态玻璃胶囊导航栏：对齐 MonetSU / iOS Liquid Glass 的交互与动效。
///
/// - 点按：选中胶囊用弹簧滑到目标项，不浮起；
/// - 按住 ≥120ms 或横向拖动：选中胶囊「浮起」放大成折射透镜（56→78 高），
///   跟手拖动并按速度横向拉伸，松手后弹簧吸附最近一项再回落；
/// - 浮起时用背景模糊 + 透镜着色器（设备支持时）模拟折射与色散，不支持则退回纯模糊。
///
/// 组件高度固定 78（胶囊 64 + 上下各 7 浮起余量），调用方负责左右留白与底部安全区。
class GlassPillNavBar extends StatefulWidget {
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

  /// 创建导航栏状态。
  @override
  State<GlassPillNavBar> createState() => _GlassPillNavBarState();
}

/// 导航栏状态：维护选中位置、按压浮起、拖动速度三组弹簧动画与透镜着色器。
class _GlassPillNavBarState extends State<GlassPillNavBar>
    with TickerProviderStateMixin {
  // 尺寸常量对齐 MonetSU：胶囊底座 64、内边距 4、选中胶囊 56，浮起后放大到 78 高。
  static const double _dockHeight = 64;
  static const double _pillHeight = 56;
  static const double _dockInset = 4;
  static const double _overhang = 12;
  static const double _liftScale = 78 / 56;
  static const double _totalHeight = 78;

  // 选中位置（单位：Tab 下标，可连续取 0..n-1）的弹簧控制器。
  late final AnimationController _valueCtrl;
  // 浮起进度 0..1：按压时升到 1，松手回落。
  late final AnimationController _pressCtrl;
  // 拖动速度衰减控制器：驱动胶囊横向/纵向拉伸并自然回弹。
  late final AnimationController _velocityCtrl;

  // 透镜着色器程序：仅 Impeller 支持 ImageFilter.shader 时加载，失败退回纯模糊。
  FragmentProgram? _lensProgram;

  // 长按 120ms 后才浮起，快速点按只滑动不浮起。
  Timer? _liftTimer;

  // 是否正在横向拖动：拖动期间位置完全跟手，不让外部下标变化打断。
  bool _dragging = false;
  double _dragStartValue = 0;
  double _dragStartX = 0;

  // 拖动时的速度采样（tab 单位/秒），用于计算胶囊的液态拉伸。
  double _velocity = 0;
  double _lastSampleValue = 0;
  DateTime _lastSampleTime = DateTime.now();
  // 拖动速度平滑：用 Ticker 按时间常数一阶逼近目标速度，
  // 避免原始触摸速度忽正忽负导致胶囊拉伸忽大忽小、来回抖动。
  Ticker? _dragTicker;
  double _targetVelocity = 0;
  DateTime _lastDragSampleTime = DateTime.now();
  Duration _lastTickElapsed = Duration.zero;

  // 指针在组件内的位置：浮起时在胶囊上显示跟随指针的白色高光。
  Offset? _pointerLocal;

  // 等待位置接近目标时自动回落的目标值；NaN 表示当前不需要回落。
  double _releaseTarget = double.nan;

  // 本组件主动通知父级切换的目标下标，用来区分「自己点的」与「外部切换的 Tab」。
  int? _lastNotifiedIndex;

  /// 初始化三组弹簧控制器、监听器与透镜着色器加载。
  @override
  void initState() {
    super.initState();
    _valueCtrl = AnimationController.unbounded(vsync: this)
      ..value = widget.selectedIndex.toDouble()
      ..addListener(_onValueTick);
    _pressCtrl = AnimationController.unbounded(vsync: this)
      ..value = 0
      ..addListener(_onPressTick);
    _velocityCtrl = AnimationController.unbounded(vsync: this)
      ..value = 0
      ..addListener(_onVelocityTick);
    unawaited(_loadLensProgram());
  }

  /// 着色器只加载一次；非 Impeller 或加载失败时保持为 null，走纯模糊降级。
  Future<void> _loadLensProgram() async {
    // 引擎不支持 ImageFilter.shader 时不必加载资源。
    if (!ImageFilter.isShaderFilterSupported) return;
    try {
      final FragmentProgram program = await FragmentProgram.fromAsset(
        'shaders/lens.frag',
      );
      // 页面已销毁时丢弃结果，避免对已卸载 State 调用 setState。
      if (!mounted) return;
      setState(() => _lensProgram = program);
    } catch (error) {
      // 着色器异常只记录日志并退回纯模糊，不影响导航栏可用性。
      debugPrint('液态玻璃透镜着色器加载失败：$error');
    }
  }

  /// 把阻尼比与刚度换算成 Flutter 的弹簧描述（质量固定为 1）。
  SpringDescription _spring(double dampingRatio, double stiffness) =>
      SpringDescription(
        mass: 1,
        stiffness: stiffness,
        damping: 2 * dampingRatio * math.sqrt(stiffness),
      );

  /// 位置弹簧监听：接近目标时提前释放浮起，并触发重绘。
  void _onValueTick() {
    // 位置进入目标 2.5% 以内时开始回落，避免胶囊到站后还长时间悬着。
    if (!_releaseTarget.isNaN &&
        (_valueCtrl.value - _releaseTarget).abs() < 0.025) {
      _releaseTarget = double.nan;
      _setPress(0, pressing: false);
    }
    if (mounted) setState(() {});
  }

  /// 浮起进度变化时重绘（缩放、模糊、高光都跟随进度）。
  void _onPressTick() {
    if (mounted) setState(() {});
  }

  /// 速度衰减时同步拉伸量并重绘。
  void _onVelocityTick() {
    _velocity = _velocityCtrl.value;
    if (mounted) setState(() {});
  }

  /// 启动位置弹簧动画；releaseAfter 为 true 时在接近或到达目标后自动回落浮起。
  void _animateValueTo(
    double target, {
    double dampingRatio = 0.82,
    double stiffness = 590,
    bool releaseAfter = false,
  }) {
    final TickerFuture future = _valueCtrl.animateWith(
      SpringSimulation(
        _spring(dampingRatio, stiffness),
        _valueCtrl.value,
        target,
        0,
      ),
    );
    if (!releaseAfter) return;
    _releaseTarget = target;
    // 弹簧自然结束仍没触发阈值时兜底释放，防止胶囊一直停在浮起态。
    unawaited(
      future.then((void _) {
        if (!mounted || _releaseTarget != target) return;
        _releaseTarget = double.nan;
        _setPress(0, pressing: false);
      }).catchError((Object _) {
        // 被新的手势动画打断时由新手势接管，不重复释放。
      }),
    );
  }

  /// 切换浮起弹簧：按压用更硬更弹的弹簧，松手用更软的回弹。
  void _setPress(double target, {required bool pressing}) {
    _pressCtrl.animateWith(
      SpringSimulation(
        _spring(pressing ? 0.92 : 0.76, pressing ? 1450 : 460),
        _pressCtrl.value,
        target,
        0,
      ),
    );
  }

  /// 选中某个 Tab：通知父级切换，并让选中胶囊弹簧滑过去。
  void _selectIndex(int target) {
    // 只在真正换 Tab 时给一次轻触反馈。
    if (target != widget.selectedIndex) {
      HapticFeedback.selectionClick();
      _lastNotifiedIndex = target;
      widget.onSelected(target);
    }
    _animateValueTo(target.toDouble());
  }

  /// 父级从外部切 Tab（首页按钮等）时，胶囊也要跟过去；自己点的已经在上面处理过。
  @override
  void didUpdateWidget(GlassPillNavBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.selectedIndex != oldWidget.selectedIndex && !_dragging) {
      // 自己通知的切换已经启动过动画，不重复启动。
      if (widget.selectedIndex != _lastNotifiedIndex) {
        _animateValueTo(widget.selectedIndex.toDouble());
      }
      _lastNotifiedIndex = null;
    }
  }

  /// 按下：记录指针位置并启动 120ms 长按计时，到点后浮起透镜。
  void _handleTapDown(TapDownDetails details) {
    _pointerLocal = details.localPosition;
    _liftTimer?.cancel();
    _liftTimer = Timer(const Duration(milliseconds: 120), () {
      // 拖动已经开始或页面已销毁时不再单独浮起。
      if (!mounted || _dragging) return;
      _setPress(1, pressing: true);
      HapticFeedback.lightImpact();
    });
  }

  /// 抬起：取消长按计时，按下的位置决定目标 Tab；若已浮起先回落。
  void _handleTapUp(TapUpDetails details, double tabWidth) {
    _liftTimer?.cancel();
    _liftTimer = null;
    final int count = widget.items.length;
    final int target = count == 0
        ? 0
        : ((details.localPosition.dx - _dockInset) / tabWidth)
              .floor()
              .clamp(0, count - 1);
    if (_pressCtrl.value > 0.01) _setPress(0, pressing: false);
    _pointerLocal = null;
    _selectIndex(target);
  }

  /// 点按被拖动手势取消：只取消计时与浮起，不切换 Tab。
  void _handleTapCancel() {
    _liftTimer?.cancel();
    _liftTimer = null;
    if (!_dragging && _pressCtrl.value > 0.01) _setPress(0, pressing: false);
    _pointerLocal = null;
  }

  /// 横向拖动开始：立即浮起，记录起点并清零速度采样，启动速度平滑 Ticker。
  void _onDragStart(DragStartDetails details, double tabWidth) {
    _liftTimer?.cancel();
    _liftTimer = null;
    _dragging = true;
    _releaseTarget = double.nan;
    _dragStartValue = _valueCtrl.value;
    _dragStartX = details.globalPosition.dx;
    _pointerLocal = details.localPosition;
    _lastSampleValue = _valueCtrl.value;
    _lastSampleTime = DateTime.now();
    _lastDragSampleTime = _lastSampleTime;
    _velocity = 0;
    _targetVelocity = 0;
    _lastTickElapsed = Duration.zero;
    _velocityCtrl.stop();
    _dragTicker ??= createTicker(_onDragTick);
    // 每次开始拖动都从 0 计时，保证一阶低通的 dt 计算正确。
    if (_dragTicker!.isActive) _dragTicker!.stop();
    _dragTicker!.start();
    _setPress(1, pressing: true);
    HapticFeedback.lightImpact();
  }

  /// 横向拖动中：位置跟手，只记录目标速度；实际速度由 Ticker 平滑逼近。
  void _onDragUpdate(DragUpdateDetails details, double tabWidth) {
    final int count = widget.items.length;
    if (count == 0) return;
    final double dx = details.globalPosition.dx - _dragStartX;
    final double raw = (_dragStartValue + dx / tabWidth).clamp(
      0.0,
      (count - 1).toDouble(),
    );
    _valueCtrl.value = raw;
    _pointerLocal = details.localPosition;
    // 速度采样换算成 tab 单位/秒并限幅，交给 Ticker 做时间常数平滑。
    final DateTime now = DateTime.now();
    final int dtUs = now.difference(_lastSampleTime).inMicroseconds;
    if (dtUs > 0) {
      final double instVel = ((raw - _lastSampleValue) / (dtUs / 1e6))
          .clamp(-10.0, 10.0);
      _targetVelocity = instVel;
      _lastSampleValue = raw;
      _lastSampleTime = now;
      _lastDragSampleTime = now;
    }
    setState(() {});
  }

  /// 拖动期间每帧平滑速度：时间常数 0.12s 一阶低通，停手超过 80ms 目标速度归零，
  /// 让胶囊拉伸平滑跟随手指，不会因事件速度抖动而忽大忽小。
  void _onDragTick(Duration elapsed) {
    final double dt = (elapsed - _lastTickElapsed).inMicroseconds / 1e6;
    _lastTickElapsed = elapsed;
    // 一段时间没有新的位置事件说明手指停住，拉伸目标归零自然回落。
    if (DateTime.now().difference(_lastDragSampleTime).inMilliseconds > 80) {
      _targetVelocity = 0;
    }
    if (dt <= 0) return;
    final double alpha = 1 - math.exp(-dt / 0.12);
    _velocity += (_targetVelocity - _velocity) * alpha;
    if (mounted) setState(() {});
  }

  /// 停止拖动速度平滑 Ticker，交给速度弹簧做松手回弹。
  void _stopDragTicker() {
    _targetVelocity = 0;
    _dragTicker?.stop();
    _lastTickElapsed = Duration.zero;
  }

  /// 横向拖动结束：吸附最近一项并让速度弹簧归零，位置接近后胶囊回落。
  void _onDragEnd() {
    _dragging = false;
    _stopDragTicker();
    final int count = widget.items.length;
    final int target = count == 0
        ? 0
        : _valueCtrl.value.round().clamp(0, count - 1);
    if (target != widget.selectedIndex) {
      HapticFeedback.selectionClick();
      _lastNotifiedIndex = target;
      widget.onSelected(target);
    }
    _animateValueTo(target.toDouble(), releaseAfter: true);
    _decayVelocity();
  }

  /// 拖动被取消：位置退回当前选中项并让速度归零。
  void _onDragCancel() {
    _dragging = false;
    _stopDragTicker();
    _releaseTarget = widget.selectedIndex.toDouble();
    _animateValueTo(widget.selectedIndex.toDouble(), releaseAfter: true);
    _decayVelocity();
  }

  /// 让拖动速度按软弹簧衰减到 0，使拉伸自然回弹。
  void _decayVelocity() {
    _velocityCtrl.value = _velocity;
    _velocityCtrl.animateWith(
      SpringSimulation(_spring(0.5, 300), _velocity, 0, 0),
    );
  }

  /// 构建底座、静止高亮、正常图标、浮起透镜四层，并接管点按/长按/横向拖动。
  @override
  Widget build(BuildContext context) {
    final LiquidGlassPalette palette = LiquidGlassPalette.of(context);
    final double dpr = MediaQuery.devicePixelRatioOf(context);
    final int count = widget.items.length;
    return SizedBox(
      height: _totalHeight,
      child: LayoutBuilder(
        builder: (BuildContext context, BoxConstraints constraints) {
          final double dockWidth = constraints.maxWidth;
          final double tabWidth = count == 0
              ? dockWidth
              : (dockWidth - _dockInset * 2) / count;
          final double value = count == 0
              ? 0
              : _valueCtrl.value.clamp(0.0, (count - 1).toDouble());
          final double press = _pressCtrl.value.clamp(0.0, 1.0);
          // 浮起前 4% 不动，随后到 52% 之间渐显透镜，避免刚按下就突然变模糊。
          final double lensBlend = ((press - 0.04) / 0.48).clamp(0.0, 1.0);
          // 速度拉伸公式对齐 MonetSU：横向最多 ±20%，纵向最多 ±5%。
          final double horizontalStretch =
              1 / (1 - (_velocity / 10 * 0.75).clamp(-0.2, 0.2));
          final double verticalStretch =
              1 - (_velocity / 10 * 0.25).clamp(-0.2, 0.2);
          final double baseScale = 1 + (_liftScale - 1) * press;
          final double pillLeft = _dockInset + value * tabWidth;
          // 浮起放大不能超出底座左右各 12dp 的溢出范围，按剩余空间限制最大横向倍数。
          final double room = math
              .min(pillLeft + _overhang, dockWidth + _overhang - pillLeft - tabWidth)
              .clamp(0.0, double.infinity);
          final double maxScale = 1 + 2 * room / math.max(1, tabWidth);
          final double scaleX = (baseScale * (1 + (horizontalStretch - 1) * press))
              .clamp(1.0, maxScale);
          final double scaleY = (baseScale * (1 + (verticalStretch - 1) * press))
              .clamp(1.0, _liftScale);
          // 透镜在导航栏坐标系里的矩形：中心对准选中胶囊中心，宽高随浮起/拉伸放大。
          // 透镜本身不用 Transform 放大，而是直接按放大后的尺寸布局，保证内部图标 1:1 不放大。
          final double lensW = tabWidth * scaleX;
          final double lensH = _pillHeight * scaleY;
          final double lensCenterX = pillLeft + tabWidth / 2;
          // 透镜中心在底座坐标系里的垂直位置（底座 64 高，胶囊 56 居中 → 32）；
          // 组件坐标比底座坐标整体下移 7（顶部留给浮起溢出）。
          final double lensCenterYDock = _dockInset + _pillHeight / 2;
          final double lensCenterY = 7 + lensCenterYDock;
          final double lensLeft = lensCenterX - lensW / 2;
          final double lensTop = lensCenterY - lensH / 2;
          // 指针相对透镜左上角的偏移，用于浮起时的反光光斑。
          final Offset? highlight = _pointerLocal == null
              ? null
              : _pointerLocal! - Offset(lensLeft, lensTop);
          // 透镜参数对齐 MonetSU：折射带 10dp、折射强度 14dp，随浮起进度增长并随透镜放大；开启色散。
          final double refractionHeight = 10 * dpr * press * scaleY;
          final double refractionAmount = 14 * dpr * press * scaleY;
          final double lensHalfWidthPx = lensW * dpr / 2;
          final double lensHalfHeightPx = lensH * dpr / 2;
          // 透镜的两张滤镜：背景透镜（直接折射背后的底座与页面），以及图标副本的折射色散。
          ImageFilter? backdropFilter;
          ImageFilter? glyphFilter;
          if (lensBlend > 0.02) {
            if (_lensProgram != null) {
              try {
                // 背景滤镜：纹理是透镜自身大小，透镜中心即纹理中心；不做额外模糊，
                // 因为底座本身已经是磨砂玻璃，透镜只负责边缘折射与色散（与 MonetSU 一致）。
                final FragmentShader backdropShader = _lensProgram!.fragmentShader()
                  ..setFloat(2, refractionHeight)
                  ..setFloat(3, refractionAmount)
                  ..setFloat(4, 1)
                  ..setFloat(5, lensHalfWidthPx)
                  ..setFloat(6, lensHalfHeightPx)
                  ..setFloat(7, lensHalfWidthPx)
                  ..setFloat(8, lensHalfHeightPx);
                backdropFilter = ImageFilter.shader(
                  backdropShader,
                  filterQuality: FilterQuality.low,
                );
                // 图标副本滤镜：纹理是整条导航栏（dockWidth × 64），透镜中心在其中的位置单独传入。
                final FragmentShader glyphShader = _lensProgram!.fragmentShader()
                  ..setFloat(2, refractionHeight)
                  ..setFloat(3, refractionAmount)
                  ..setFloat(4, 1)
                  ..setFloat(5, lensHalfWidthPx)
                  ..setFloat(6, lensHalfHeightPx)
                  ..setFloat(7, lensCenterX * dpr)
                  ..setFloat(8, lensCenterYDock * dpr);
                glyphFilter = ImageFilter.shader(
                  glyphShader,
                  filterQuality: FilterQuality.low,
                );
              } catch (_) {
                // 着色器创建失败时退回纯模糊背景与无折射的图标副本，不让导航栏崩溃。
                backdropFilter = ImageFilter.blur(
                  sigmaX: 8 * press,
                  sigmaY: 8 * press,
                );
                glyphFilter = null;
              }
            } else {
              // 设备不支持 ImageFilter.shader 时的降级：只模糊背景，图标副本保持原样。
              backdropFilter = ImageFilter.blur(
                sigmaX: 8 * press,
                sigmaY: 8 * press,
              );
            }
          }
          return GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapDown: _handleTapDown,
            onTapUp: (TapUpDetails d) => _handleTapUp(d, tabWidth),
            onTapCancel: _handleTapCancel,
            onHorizontalDragStart: (DragStartDetails d) => _onDragStart(d, tabWidth),
            onHorizontalDragUpdate: (DragUpdateDetails d) => _onDragUpdate(d, tabWidth),
            onHorizontalDragEnd: (DragEndDetails _) => _onDragEnd(),
            onHorizontalDragCancel: _onDragCancel,
            child: Stack(
              clipBehavior: Clip.none,
              children: <Widget>[
                // 第一层：磨砂胶囊底座，固定 64 高居中，上下各留 7 给浮起胶囊溢出。
                Positioned(
                  left: 0,
                  right: 0,
                  top: 7,
                  height: _dockHeight,
                  child: GlassPanel(
                    blur: true,
                    blurSigma: 22,
                    borderRadius: _dockHeight / 2,
                    child: const SizedBox.expand(),
                  ),
                ),
                // 第二层：静止态选中高亮（图一的浅灰胶囊）；浮起时淡出，由上方透镜接管。
                Positioned(
                  left: pillLeft,
                  top: 7 + _dockInset,
                  width: tabWidth,
                  height: _pillHeight,
                  child: IgnorePointer(
                    child: Opacity(
                      opacity: (1 - lensBlend).clamp(0.0, 1.0),
                      child: Transform.scale(
                        scaleX: scaleX,
                        scaleY: scaleY,
                        child: _RestingHighlight(palette: palette),
                      ),
                    ),
                  ),
                ),
                // 第三层：正常图标与文字；浮起时按透镜胶囊形状挖空，避免透镜背景采样到
                // 正常图标而与透镜内的蓝色折射副本叠成重影与彩边乱色。
                Positioned(
                  left: 0,
                  right: 0,
                  top: 7,
                  height: _dockHeight,
                  child: ClipPath(
                    clipper: lensBlend > 0.01
                        ? _LensCutoutClipper(
                            Rect.fromLTWH(lensLeft, lensTop - 7, lensW, lensH),
                          )
                        : null,
                    child: Padding(
                      padding: const EdgeInsets.all(_dockInset),
                      child: Row(
                        children: <Widget>[
                          for (int index = 0; index < count; index++)
                            Expanded(
                              child: Builder(
                                builder: (BuildContext _) {
                                  // 离选中位置越近越接近强调色，胶囊滑动时颜色跟着渐变。
                                  final double near =
                                      (1 - (value - index).abs()).clamp(0.0, 1.0);
                                  return _GlassNavButton(
                                    item: widget.items[index],
                                    selected: index == widget.selectedIndex,
                                    active: index == widget.selectedIndex,
                                    // 浮起时正常层退回普通文字色，强调色交给透镜内的副本。
                                    colorT: near * (1 - lensBlend),
                                    scale: 1,
                                    onTap: () => _selectIndex(index),
                                  );
                                },
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
                // 第四层：浮起透镜（图二）；静止时不构建，省掉每帧模糊与着色器开销。
                if (lensBlend > 0.01)
                  Positioned(
                    left: lensLeft,
                    top: lensTop,
                    width: lensW,
                    height: lensH,
                    child: IgnorePointer(
                      child: _SelectionLens(
                        palette: palette,
                        press: press,
                        lensBlend: lensBlend,
                        radius: lensH / 2,
                        backdropFilter: backdropFilter,
                        highlight: highlight,
                        glyphs: _buildGlyphCopy(
                          dockWidth: dockWidth,
                          lensW: lensW,
                          lensH: lensH,
                          lensCenterX: lensCenterX,
                          lensCenterYDock: lensCenterYDock,
                          value: value,
                          glyphFilter: glyphFilter,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          );
        },
      ),
    );
  }

  /// 构建透镜里的图标副本：整条导航栏图标按原尺寸、原位置用强调色重画一份，
  /// 再套透镜着色器。中心区域与正常图标完全重合（不变形、不放大），
  /// 只有靠近透镜边缘的部分被折射扭曲并出现色散彩边。
  Widget _buildGlyphCopy({
    required double dockWidth,
    required double lensW,
    required double lensH,
    required double lensCenterX,
    required double lensCenterYDock,
    required double value,
    required ImageFilter? glyphFilter,
  }) {
    final int count = widget.items.length;
    // 整条导航栏的图标行（dockWidth × 64），统一用强调色画，尺寸与正常图标一致（不放大）。
    Widget row = SizedBox(
      width: dockWidth,
      height: _dockHeight,
      child: Padding(
        padding: const EdgeInsets.all(_dockInset),
        child: Row(
          children: <Widget>[
            for (int index = 0; index < count; index++)
              Expanded(
                // 副本只负责视觉折射，不重复暴露无障碍节点。
                child: ExcludeSemantics(
                  child: _GlassNavButton(
                    item: widget.items[index],
                    selected: index == widget.selectedIndex,
                    active: (value - index).abs() < 0.5,
                    colorT: 1,
                    scale: 1,
                    onTap: null,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
    // 有透镜着色器时让图标副本也经过折射与色散；没有时保留原样副本。
    if (glyphFilter != null) {
      row = ImageFiltered(imageFilter: glyphFilter, child: row);
    }
    // 在透镜自己的坐标系里平移整条导航栏，使透镜中心（lensCenterX, lensCenterYDock）
    // 正好落在透镜盒子的中心；不缩放，保证图标 1:1 与正常图标重合。
    return SizedBox(
      width: lensW,
      height: lensH,
      child: Stack(
        clipBehavior: Clip.hardEdge,
        children: <Widget>[
          Positioned(
            left: lensW / 2 - lensCenterX,
            top: lensH / 2 - lensCenterYDock,
            width: dockWidth,
            height: _dockHeight,
            child: row,
          ),
        ],
      ),
    );
  }

  /// 释放三组动画控制器、拖动 Ticker 与长按计时器，避免内存泄漏与迟到回调。
  @override
  void dispose() {
    _liftTimer?.cancel();
    _dragTicker?.dispose();
    _valueCtrl.dispose();
    _pressCtrl.dispose();
    _velocityCtrl.dispose();
    super.dispose();
  }
}

/// 正常图标层的挖空裁剪：在透镜位置挖掉一个胶囊形空洞，
/// 让透镜区域只显示折射副本，不再叠出正常图标的重影与彩色杂边。
class _LensCutoutClipper extends CustomClipper<Path> {
  /// 构造：传入透镜在正常图标层坐标系里的矩形。
  const _LensCutoutClipper(this.lensRect);

  /// 透镜矩形（正常图标层坐标系，胶囊形即圆角等于高度一半）。
  final Rect lensRect;

  /// 构建「整层矩形减去透镜胶囊」的奇偶填充路径。
  @override
  Path getClip(Size size) {
    return Path()
      ..fillType = PathFillType.evenOdd
      ..addRect(Offset.zero & size)
      ..addRRect(
        RRect.fromRectAndRadius(
          lensRect,
          Radius.circular(lensRect.height / 2),
        ),
      );
  }

  /// 透镜位置变化时重新计算裁剪路径。
  @override
  bool shouldReclip(_LensCutoutClipper oldClipper) =>
      oldClipper.lensRect != lensRect;
}

/// 静止态选中高亮（图一）：一层浅灰/浅白的半透明胶囊，盖在底座上但不遮挡图标。
class _RestingHighlight extends StatelessWidget {
  /// 构造：取当前明暗主题的液态玻璃令牌。
  const _RestingHighlight({required this.palette});

  /// 当前明暗主题的液态玻璃令牌。
  final LiquidGlassPalette palette;

  /// 构建浅灰半透明胶囊。
  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: palette.navIndicator,
        borderRadius: BorderRadius.circular(
          _GlassPillNavBarState._pillHeight / 2,
        ),
        border: Border.all(
          color: palette.rimInner.withValues(alpha: 0.35),
          width: 0.8,
        ),
      ),
    );
  }
}

/// 浮起透镜（图二）：背景模糊折射 + 放大折射的图标副本 + 高光/内阴影。
class _SelectionLens extends StatelessWidget {
  /// 构造：当前主题令牌、浮起进度、透镜混合度、圆角半径、背景滤镜、高光位置与图标副本。
  const _SelectionLens({
    required this.palette,
    required this.press,
    required this.lensBlend,
    required this.radius,
    required this.backdropFilter,
    required this.highlight,
    required this.glyphs,
  });

  /// 当前明暗主题的液态玻璃令牌。
  final LiquidGlassPalette palette;

  /// 浮起进度 0..1。
  final double press;

  /// 透镜显隐进度 0..1：静止为 0，完全浮起为 1。
  final double lensBlend;

  /// 透镜圆角半径（等于透镜高度的一半，形成胶囊形）。
  final double radius;

  /// 背景滤镜（透镜折射）；为空时只画玻璃底色。
  final ImageFilter? backdropFilter;

  /// 指针相对透镜左上角的位置；为空时高光取透镜默认顶部位置。
  final Offset? highlight;

  /// 已折射的图标副本，叠在玻璃底上形成图二里的蓝色折射图标。
  final Widget glyphs;

  /// 构建外部投影、玻璃底色、背景透镜、图标副本与高光覆盖层。
  @override
  Widget build(BuildContext context) {
    final BorderRadius borderRadius = BorderRadius.circular(radius);
    // 透镜玻璃底色：乳白偏灰的半透明渐变，让背景隐约透出但能托住折射图标。
    final Color top = palette.rimInner.withValues(
      alpha: palette.rimInner.a * 0.58,
    );
    final Color bottom = palette.rimInner.withValues(
      alpha: palette.rimInner.a * 0.30,
    );
    final Widget glassFill = DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: borderRadius,
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: <Color>[top, bottom],
        ),
      ),
    );
    // 背景透镜：对底座与页面内容做边缘折射；无滤镜时只铺玻璃底色。
    final Widget backdrop = backdropFilter == null
        ? glassFill
        : BackdropFilter(filter: backdropFilter!, child: glassFill);
    return Container(
      decoration: BoxDecoration(
        borderRadius: borderRadius,
        boxShadow: <BoxShadow>[
          BoxShadow(
            color: palette.shadow.withValues(
              alpha: (palette.shadow.a * (1 + 2.6 * press)).clamp(0.0, 1.0),
            ),
            blurRadius: 14 + 16 * press,
            offset: Offset(0, 4 + 6 * press),
            spreadRadius: press,
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: borderRadius,
        child: Stack(
          fit: StackFit.expand,
          children: <Widget>[
            // 1) 背景透镜：让底座与页面内容在边缘弯曲。
            backdrop,
            // 2) 折射的图标副本：透镜内保持原尺寸的蓝色图标，只有靠近边缘的部分被扭曲并带彩边。
            Opacity(opacity: lensBlend.clamp(0.0, 1.0), child: glyphs),
            // 3) 高光、内阴影、色散细边与外圈描边。
            CustomPaint(
              painter: _LensHighlightPainter(
                palette: palette,
                press: press,
                lensBlend: lensBlend,
                highlight: highlight,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 选中胶囊上的高光画法：内阴影、指针光斑、内圈高光、浮起色散细边与外圈描边。
class _LensHighlightPainter extends CustomPainter {
  /// 构造：令牌与当前动画进度。
  const _LensHighlightPainter({
    required this.palette,
    required this.press,
    required this.lensBlend,
    required this.highlight,
  });

  /// 当前明暗主题的液态玻璃令牌。
  final LiquidGlassPalette palette;

  /// 浮起进度 0..1。
  final double press;

  /// 透镜显隐进度 0..1。
  final double lensBlend;

  /// 指针相对胶囊左上角的位置。
  final Offset? highlight;

  /// 按浮起进度叠加多层高光与边缘，模拟玻璃厚度与折射色散。
  @override
  void paint(Canvas canvas, Size size) {
    final RRect rrect = RRect.fromRectAndRadius(
      Offset.zero & size,
      Radius.circular(size.height / 2),
    );
    // 浮起时：内阴影压暗边缘，增强玻璃厚度感。
    if (press > 0.01) {
      final Paint innerShadow = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 12 * press
        ..color = Colors.black.withValues(alpha: 0.14 * press)
        ..maskFilter = MaskFilter.blur(BlurStyle.inner, 9 * press);
      canvas.drawRRect(rrect.deflate(0.5), innerShadow);
    }
    // 指针处的白色光斑：跟随按压/拖动位置，像玻璃表面反光。
    if (press > 0.01) {
      final Offset center = highlight ?? Offset(size.width / 2, size.height * 0.28);
      final Paint glow = Paint()
        ..shader = RadialGradient(
          colors: <Color>[
            Colors.white.withValues(alpha: 0.42 * press),
            Colors.white.withValues(alpha: 0),
          ],
        ).createShader(Rect.fromCircle(center: center, radius: size.height * 1.15));
      canvas.drawRRect(rrect, glow);
    }
    // 内圈高光描边：上亮、中间淡、下亮，模拟液态玻璃边缘折光。
    final Paint rim = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.0
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: <Color>[
          Colors.white.withValues(alpha: 0.85),
          Colors.white.withValues(alpha: 0.20),
          Colors.white.withValues(alpha: 0.62),
        ],
        stops: const <double>[0, 0.48, 1],
      ).createShader(Offset.zero & size);
    canvas.drawRRect(rrect.deflate(0.6), rim);
    // 浮起时的色散细边：左青右紫的极细渐变，暗示玻璃边缘的折射色散。
    if (lensBlend > 0.01) {
      final Paint chroma = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.6
        ..maskFilter = MaskFilter.blur(BlurStyle.normal, 1.4)
        ..shader = LinearGradient(
          begin: Alignment.centerLeft,
          end: Alignment.centerRight,
          colors: <Color>[
            const Color(0xFF6BE3FF).withValues(alpha: 0.34 * lensBlend),
            Colors.transparent,
            const Color(0xFFB58CFF).withValues(alpha: 0.34 * lensBlend),
          ],
        ).createShader(Offset.zero & size);
      canvas.drawRRect(rrect.deflate(1.4), chroma);
    }
    // 外圈细描边：浮起后略微加深轮廓，让透镜与底座分层更清楚。
    canvas.drawRRect(
      rrect.deflate(0.3),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 0.8
        ..color = palette.rimOuter.withValues(
          alpha: (palette.rimOuter.a + 0.18 * lensBlend).clamp(0.0, 1.0),
        ),
    );
  }

  /// 动画进度、高光位置或令牌变化时才重绘。
  @override
  bool shouldRepaint(_LensHighlightPainter oldDelegate) =>
      oldDelegate.press != press ||
      oldDelegate.lensBlend != lensBlend ||
      oldDelegate.highlight != highlight ||
      oldDelegate.palette != palette;
}

/// 导航栏里的单个按钮：图标在上、文字在下，颜色随胶囊位置渐变，浮起时同步放大。
class _GlassNavButton extends StatelessWidget {
  /// 构造：导航项、是否选中、是否使用实心图标、强调色程度、缩放与无障碍点击回调。
  const _GlassNavButton({
    required this.item,
    required this.selected,
    required this.active,
    required this.colorT,
    required this.scale,
    required this.onTap,
  });

  /// 这一项展示的图标与文字。
  final GlassNavItem item;

  /// 是否为当前选中项（决定无障碍选中态与字重）。
  final bool selected;

  /// 是否使用实心图标（选中项或浮起胶囊最近的一项）。
  final bool active;

  /// 强调色混合程度 0..1，由离选中胶囊的距离决定。
  final double colorT;

  /// 图标文字整体缩放，浮起时选中项放大到 1.2 倍。
  final double scale;

  /// 无障碍点击回调；手势由父级 GestureDetector 统一处理，避免与拖动冲突。
  /// 透镜内的图标副本传 null，只负责视觉折射。
  final VoidCallback? onTap;

  /// 构建图标与文字。
  @override
  Widget build(BuildContext context) {
    final LiquidGlassPalette palette = LiquidGlassPalette.of(context);
    final Color color = Color.lerp(
      palette.textSecondary,
      palette.accent,
      colorT.clamp(0.0, 1.0),
    )!;
    return Semantics(
      button: true,
      selected: selected,
      label: item.label,
      onTap: onTap,
      child: Transform.scale(
        scale: scale,
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: <Widget>[
            Icon(active ? item.selectedIcon : item.icon, size: 24, color: color),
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
    );
  }
}
// #endregion
