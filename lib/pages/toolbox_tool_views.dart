// ─────────────────────────────────────────────────────────────
// 文件：lib/pages/toolbox_tool_views.dart
// 职责：液态玻璃风格的工具入口展示件——圆形淡彩图标、多列排布、单列列表、两列卡片与三列宫格，
//       供首页「常用工具」与工具 Tab 共用，避免两处分叉样式。
// 对外入口：GlassToolIcon、ToolboxToolRows、ToolboxToolList、ToolboxToolCard、ToolboxToolTile。
// 取舍：这些展示件只负责排版与点击回调，不直接打开页面或读取偏好；
//       列表与卡片用不开启背景模糊的 GlassPanel，滚动时不逐项模糊，保证流畅度。
// ─────────────────────────────────────────────────────────────

import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../theme/app_theme.dart';
import '../theme/app_widgets.dart';
import '../theme/liquid_glass.dart';
import '../toolbox/toolbox_domain.dart';

// #region 工具图标
/// 液态玻璃风格的工具图标：像一滴水盖在图标上的水晶围棋棋子。
///
/// 结构分三层：底层是带柔和投影的水晶球体底色，中层是工具图标，
/// 顶层是左上主高光、底部折光月牙与玻璃边缘描边，让图标看起来被水珠盖住。
class GlassToolIcon extends StatelessWidget {
  /// 构造：工具 ID 与圆形水晶棋子边长。
  const GlassToolIcon({super.key, required this.toolId, this.size = 46});

  /// 工具 ID，与 toolbox_domain 里的 ToolboxTool.id 一致。
  final String toolId;

  /// 水晶棋子直径；图标与高光按比例缩放。
  final double size;

  /// 构建带投影、球体渐变、图标与高光描边的水晶棋子。
  @override
  Widget build(BuildContext context) {
    final Brightness brightness = Theme.of(context).colorScheme.brightness;
    final bool dark = brightness == Brightness.dark;
    final AppToolTint tint = AppTheme.toolTint(toolId, brightness);
    // 水晶球体：左上偏亮、右下偏深的三段径向渐变，像被光打透的玻璃棋子。
    final Color base = tint.background;
    final Color light = Color.alphaBlend(
      Colors.white.withValues(alpha: dark ? 0.30 : 0.65),
      base,
    );
    final Color deep = Color.alphaBlend(
      tint.foreground.withValues(alpha: dark ? 0.28 : 0.20),
      base,
    );
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        boxShadow: <BoxShadow>[
          // 棋子落在底板上的柔和投影，略微向下偏移，让水珠像浮在卡片上。
          BoxShadow(
            color: tint.foreground.withValues(alpha: dark ? 0.30 : 0.22),
            blurRadius: size * 0.22,
            offset: Offset(0, size * 0.10),
          ),
        ],
      ),
      child: ClipOval(
        child: Stack(
          fit: StackFit.expand,
          children: <Widget>[
            // 第一层：水晶球体底色（左上高光 → 淡彩 → 右下深色）。
            DecoratedBox(
              decoration: BoxDecoration(
                gradient: RadialGradient(
                  center: const Alignment(-0.42, -0.52),
                  radius: 1.05,
                  colors: <Color>[light, base, deep],
                  stops: const <double>[0, 0.55, 1],
                ),
              ),
            ),
            // 第二层：工具图标，放在水晶球体里面。
            Center(
              child: Icon(
                appToolIcon(toolId),
                size: size * 0.50,
                color: tint.foreground,
              ),
            ),
            // 第三层：水滴高光与玻璃边缘，盖在图标上方形成「水珠盖住图标」的观感。
            IgnorePointer(
              child: CustomPaint(
                painter: _CrystalStonePainter(tint: tint, dark: dark),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 水晶棋子表面的高光与边缘画法：左上主高光、次高光、底部折光、玻璃边缘与右下内阴影。
class _CrystalStonePainter extends CustomPainter {
  /// 构造：当前工具的淡彩色与明暗模式。
  const _CrystalStonePainter({required this.tint, required this.dark});

  /// 当前工具的淡彩色板，用于描边与内阴影。
  final AppToolTint tint;

  /// 是否为深色模式，决定高光与描边的透明度。
  final bool dark;

  /// 按顺序绘制水珠高光、折光月牙、玻璃边缘与内阴影。
  @override
  void paint(Canvas canvas, Size size) {
    final double w = size.width;
    final double h = size.height;
    // 1. 左上主高光：一颗柔边白点，像水珠顶部的反光。
    final Paint mainHighlight = Paint()
      ..color = Colors.white.withValues(alpha: dark ? 0.72 : 0.92)
      ..maskFilter = MaskFilter.blur(BlurStyle.normal, w * 0.045);
    canvas.drawOval(
      Rect.fromCenter(
        center: Offset(w * 0.33, h * 0.24),
        width: w * 0.34,
        height: h * 0.20,
      ),
      mainHighlight,
    );
    // 2. 次高光：主高光旁的小亮点，增强水珠质感。
    canvas.drawCircle(
      Offset(w * 0.56, h * 0.17),
      w * 0.045,
      Paint()..color = Colors.white.withValues(alpha: dark ? 0.55 : 0.80),
    );
    // 3. 底部折光：沿下缘的一段月牙亮边，模拟光穿过水晶后的折射。
    final Paint caustic = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = w * 0.10
      ..strokeCap = StrokeCap.round
      ..color = Colors.white.withValues(alpha: dark ? 0.26 : 0.42)
      ..maskFilter = MaskFilter.blur(BlurStyle.normal, w * 0.06);
    canvas.drawArc(
      Rect.fromCircle(center: Offset(w * 0.5, h * 0.5), radius: w * 0.36),
      0.35,
      1.1,
      false,
      caustic,
    );
    // 4. 玻璃边缘：上亮下暗的细描边，把水珠和背景分开。
    final Paint rim = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.2
      ..shader = LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: <Color>[
          Colors.white.withValues(alpha: dark ? 0.55 : 0.90),
          Colors.white.withValues(alpha: dark ? 0.10 : 0.25),
          tint.foreground.withValues(alpha: dark ? 0.35 : 0.28),
        ],
        stops: const <double>[0, 0.5, 1],
      ).createShader(Offset.zero & size);
    canvas.drawCircle(Offset(w / 2, h / 2), w / 2 - 0.8, rim);
    // 5. 右下内阴影：让球体看起来有体积，而不是一张平面圆片。
    final Paint innerShade = Paint()
      ..shader = RadialGradient(
        center: const Alignment(0.55, 0.65),
        radius: 0.7,
        colors: <Color>[
          Colors.transparent,
          tint.foreground.withValues(alpha: dark ? 0.22 : 0.12),
        ],
        stops: const <double>[0.45, 1],
      ).createShader(Offset.zero & size);
    canvas.drawCircle(Offset(w / 2, h / 2), w / 2, innerShade);
  }

  /// 工具淡彩色或明暗模式变化时才重绘。
  @override
  bool shouldRepaint(_CrystalStonePainter oldDelegate) =>
      oldDelegate.tint != tint || oldDelegate.dark != dark;
}
// #endregion

// #region 多列排布
/// 把入口按列数排成一行行。每行用固有高度等高对齐，高度跟着内容走，不靠公式估算文字占几行。
class ToolboxToolRows extends StatelessWidget {
  /// 构造：列数、列间距、工具列表与单格构建器。
  const ToolboxToolRows({
    super.key,
    required this.columns,
    required this.gap,
    required this.tools,
    required this.builder,
  });

  /// 每行放几格。
  final int columns;

  /// 列间距和行间距用同一个值，宫格略窄、卡片略宽。
  final double gap;

  /// 按偏好顺序排好的工具列表。
  final List<ToolboxTool> tools;

  /// 单格构建器，由调用方决定用卡片还是宫格。
  final Widget Function(ToolboxTool tool) builder;

  /// 多列布局构建器：把工具按 columns 切行，每行高度由最高的那格决定。
  ///
  /// 用 IntrinsicHeight 让同一行的格子等高，避免说明文字长短不一时
  /// 卡片高低参差。行与行之间留 gap 的间距。
  @override
  Widget build(BuildContext context) {
    final List<Widget> rows = <Widget>[];
    for (int start = 0; start < tools.length; start += columns) {
      final int end = math.min(start + columns, tools.length);
      rows.add(
        IntrinsicHeight(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              for (int index = start; index < end; index++) ...<Widget>[
                if (index > start) SizedBox(width: gap),
                Expanded(child: builder(tools[index])),
              ],
              // 最后一行不满时补空位，末行入口保持和其他行一样的宽度，不被拉宽。
              for (int rest = end - start; rest < columns; rest++) ...<Widget>[
                SizedBox(width: gap),
                const Spacer(),
              ],
            ],
          ),
        ),
      );
      if (end < tools.length) rows.add(SizedBox(height: gap));
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: rows,
    );
  }
}
// #endregion

// #region 单列列表
/// 单列列表：全部入口装在同一张玻璃面板里，行间用缩进细线分隔。
///
/// 缩进让分隔线不穿过图标列，视线顺着文字往下走；
/// 分成一张张大卡片反而显得零碎。
class ToolboxToolList extends StatelessWidget {
  /// 构造：工具列表与打开回调。
  const ToolboxToolList({super.key, required this.tools, required this.onOpen});

  /// 按偏好顺序排好的工具列表。
  final List<ToolboxTool> tools;

  /// 点击某个入口后的回调。
  final ValueChanged<ToolboxTool> onOpen;

  /// 构建整块玻璃列表与每一行入口。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme colors = theme.colorScheme;
    return GlassPanel(
      borderRadius: 22,
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Column(
        children: <Widget>[
          for (int index = 0; index < tools.length; index++) ...<Widget>[
            // 分隔线从名称的位置起画，不穿过图标列，视线顺着文字往下走。
            if (index > 0)
              Divider(
                height: 1,
                indent: 74,
                endIndent: 16,
                color: colors.outlineVariant.withValues(alpha: 0.5),
              ),
            // 单行入口：整行可点，右端箭头提示「点进去」。
            InkWell(
              onTap: () => onOpen(tools[index]),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                child: Row(
                  children: <Widget>[
                    // 左侧圆形淡彩图标，与宫格、卡片同一套视觉。
                    GlassToolIcon(toolId: tools[index].id, size: 42),
                    const SizedBox(width: 14),
                    // 中间：名称 + 说明，占满剩余宽度。
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          // 工具名称：加粗，比说明更醒目。
                          Text(
                            tools[index].label,
                            style: theme.textTheme.titleMedium?.copyWith(
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(height: 2),
                          // 一句话说明这个工具做什么。
                          Text(
                            tools[index].description,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: colors.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    // 右箭头：纯视觉提示，颜色用半透明次要色避免抢眼。
                    Icon(
                      Icons.chevron_right,
                      size: 22,
                      color: colors.onSurfaceVariant.withValues(alpha: 0.5),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
// #endregion

// #region 两列卡片与三列宫格
/// 两列卡片：玻璃卡片里图标在上，名称和说明在下；说明放不下时自然换行。
class ToolboxToolCard extends StatelessWidget {
  /// 构造：工具与打开回调。
  const ToolboxToolCard({super.key, required this.tool, required this.onOpen});

  /// 这一格展示的工具。
  final ToolboxTool tool;

  /// 点击打开回调。
  final VoidCallback onOpen;

  /// 构建卡片布局。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return GlassPanel(
      borderRadius: 22,
      onTap: onOpen,
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          GlassToolIcon(toolId: tool.id),
          const SizedBox(height: 12),
          Text(
            tool.label,
            style: theme.textTheme.titleMedium?.copyWith(
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 2),
          Text(
            tool.description,
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}

/// 三列宫格：玻璃小格里只放圆形图标和名称，内容垂直居中，最紧凑。
class ToolboxToolTile extends StatelessWidget {
  /// 构造：工具与打开回调。
  const ToolboxToolTile({super.key, required this.tool, required this.onOpen});

  /// 这一格展示的工具。
  final ToolboxTool tool;

  /// 点击打开回调。
  final VoidCallback onOpen;

  /// 构建三列宫格单格。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return GlassPanel(
      borderRadius: 22,
      onTap: onOpen,
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 16),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: <Widget>[
          GlassToolIcon(toolId: tool.id),
          const SizedBox(height: 10),
          Text(
            tool.label,
            textAlign: TextAlign.center,
            style: theme.textTheme.bodyMedium?.copyWith(
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }
}
// #endregion
