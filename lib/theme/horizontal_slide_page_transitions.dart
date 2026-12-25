// ─────────────────────────────────────────────────────────────
// 职责：应用统一页面转场：新页面整页从右滑入，返回时整页向右滑出，不缩放也不淡出。
// 对外入口：HorizontalSlidePageTransitionsBuilder，由 AppTheme 的 PageTransitionsTheme 注册。
// 取舍：只改变页面自身位置，下层页面保持不动，返回时不会缩小或先闪出背景；
//       只用于 MaterialPageRoute，弹窗、底部弹层与零时长响铃页保留各自的原有转场。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/widgets.dart';

// #region 水平整页转场
/// 用纯水平位移取代 Android 默认的缩放淡入淡出，让打开和返回都保持整页移动。
class HorizontalSlidePageTransitionsBuilder extends PageTransitionsBuilder {
  /// 无状态且只持有编译期常量，可作为全局主题中的常量转场构建器复用。
  const HorizontalSlidePageTransitionsBuilder();

  /// 进入和退出使用同一时长，避免不同页面的返回速度忽快忽慢。
  @override
  Duration get transitionDuration => const Duration(milliseconds: 300);

  /// 返回复用进入时长，用户返回时无需等待额外更长的转场。
  @override
  Duration get reverseTransitionDuration => transitionDuration;

  /// 按路由进度只做水平滑动：进入从右侧 100% 宽度到原位，返回从原位整页滑向右侧。
  ///
  /// 不使用 FadeTransition、ScaleTransition 或快照淡出，页面内容在移动中保持原有尺寸与不透明度；
  /// secondaryAnimation 不驱动下层页面，避免前一层页面跟着缩放或移出视口。
  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    // 起点偏移一整屏宽度，终点为原位；反向播放动画时自然成为整页向右移出。
    final Animation<Offset> position = animation.drive(
      Tween<Offset>(
        begin: const Offset(1, 0),
        end: Offset.zero,
      ).chain(CurveTween(curve: Curves.fastOutSlowIn)),
    );
    // 固定从左到右的坐标，返回时整页向右移动，不因阅读页的本地主题改变方向。
    // SlideTransition 只改变水平位移，不改变子页面的尺寸或透明度。
    return SlideTransition(
      position: position,
      textDirection: TextDirection.ltr,
      child: child,
    );
  }
}
// #endregion
