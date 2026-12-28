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
/// 液态玻璃风格的工具图标：圆形淡彩底板 + 同色相图标，对应设计稿的圆形图标底。
class GlassToolIcon extends StatelessWidget {
  /// 构造：工具 ID 与圆形底板边长。
  const GlassToolIcon({super.key, required this.toolId, this.size = 46});

  /// 工具 ID，与 toolbox_domain 里的 ToolboxTool.id 一致。
  final String toolId;

  /// 圆形底板直径；图标按比例缩放。
  final double size;

  /// 构建圆形淡彩底板与图标。
  @override
  Widget build(BuildContext context) {
    final Brightness brightness = Theme.of(context).colorScheme.brightness;
    final AppToolTint tint = AppTheme.toolTint(toolId, brightness);
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        // 顶部略亮的高光渐变让底板更像玻璃珠，而不是一块纯色圆片。
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: <Color>[
            Color.alphaBlend(
              Colors.white.withValues(alpha: brightness == Brightness.dark ? 0.10 : 0.45),
              tint.background,
            ),
            tint.background,
          ],
        ),
      ),
      child: Icon(appToolIcon(toolId), size: size * 0.52, color: tint.foreground),
    );
  }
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
