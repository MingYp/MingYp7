// ─────────────────────────────────────────────────────────────
// 文件：lib/pages/tools_page.dart
// 职责：液态玻璃风格的「工具」Tab：展示全部工具入口，支持列表/卡片/宫格三种布局切换，
//       排序与布局偏好沿用壳设置 ToolboxController。
// 对外入口：ToolsPage，由 app_shell.dart 注入壳层 ToolboxController。
// 取舍：完整工具列表只在这里展示，首页只保留常用工具入口；
//       三种布局的展示件来自 toolbox_tool_views.dart，与首页共用同一套玻璃样式；
//       点击入口仍走 toolbox_launcher.dart 的全屏压栈，底栏被工具页覆盖。
// ─────────────────────────────────────────────────────────────

import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../theme/app_widgets.dart';
import '../toolbox/toolbox_controller.dart';
import '../toolbox/toolbox_domain.dart';
import 'toolbox_launcher.dart';
import 'toolbox_tool_views.dart';

// #region 布局图标
// 三种布局各配一个图标：标题栏按钮显示当前布局，菜单里三项用同一套图标，便于互相对应。
const Map<ToolboxLayout, IconData> _layoutIcons = <ToolboxLayout, IconData>{
  ToolboxLayout.list: Icons.view_agenda_outlined,
  ToolboxLayout.cards: Icons.grid_view_outlined,
  ToolboxLayout.grid: Icons.apps_outlined,
};
// #endregion

// #region 工具 Tab
/// 工具 Tab：完整入口列表 + 布局切换，玻璃背景由壳层提供。
class ToolsPage extends StatelessWidget {
  /// 构造：注入根应用持有的设置控制器，布局变化时自动重建。
  const ToolsPage({super.key, required this.settings});

  /// 壳层设置控制器，负责布局读取与保存。
  final ToolboxController settings;

  // 布局切换菜单：从标题栏按钮弹出，与「我的」设置页改的是同一个布局偏好。
  Widget _layoutMenu(BuildContext context, ToolboxPreferences preferences) {
    final ColorScheme colors = Theme.of(context).colorScheme;
    final ToolboxLayout current = preferences.layout;
    return PopupMenuButton<ToolboxLayout>(
      tooltip: '切换工具布局，当前是${current.label}',
      // 设置还没读出或正在保存时不接受切换，避免用默认值覆盖尚未加载的存档。
      enabled: settings.loaded && !settings.busy,
      position: PopupMenuPosition.under,
      onSelected: (ToolboxLayout layout) {
        if (layout != current) settings.setLayout(layout);
      },
      // 按钮图标随当前布局变化，不点开菜单也能看出现在用的是哪一种。
      icon: Icon(_layoutIcons[current]),
      itemBuilder: (_) => <PopupMenuEntry<ToolboxLayout>>[
        for (final ToolboxLayout layout in ToolboxLayout.values)
          PopupMenuItem<ToolboxLayout>(
            value: layout,
            child: Row(
              children: <Widget>[
                Icon(
                  _layoutIcons[layout],
                  size: 20,
                  color: layout == current ? colors.primary : colors.onSurfaceVariant,
                ),
                const SizedBox(width: 12),
                Expanded(child: Text(layout.label)),
                if (layout == current) ...<Widget>[
                  const SizedBox(width: 12),
                  Icon(Icons.check, size: 18, color: colors.primary),
                ],
              ],
            ),
          ),
      ],
    );
  }

  /// 构建工具页：标题栏（标题 + 布局切换）与下方三种布局的完整入口。
  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: settings,
    builder: (BuildContext context, Widget? child) {
      final Map<String, ToolboxTool> tools = <String, ToolboxTool>{
        // 按稳定 ID 建映射，排序变化不会依赖列表下标。
        for (final ToolboxTool tool in toolboxTools) tool.id: tool,
      };
      final ToolboxPreferences preferences = settings.preferences;
      final List<ToolboxTool> ordered = <ToolboxTool>[
        // 按归一化偏好顺序取工具，展示顺序不改变工具身份与入口。
        for (final String id in preferences.order) tools[id]!,
      ];
      return SafeArea(
        bottom: false,
        child: LayoutBuilder(
          builder: (BuildContext context, BoxConstraints constraints) {
            // 与旧首页一致：三种布局各有最大宽度，宽屏下内容居中不拉伸。
            final double width = math.min(
              constraints.maxWidth,
              switch (preferences.layout) {
                ToolboxLayout.list => 720.0,
                ToolboxLayout.cards => 1100.0,
                ToolboxLayout.grid => 900.0,
              },
            );
            final double side = math.max(16, (constraints.maxWidth - width) / 2 + 16);
            // 内容宽 = 内容区宽 − 两侧各 16 的内边距。
            final double contentWidth = width - 32;
            final TextScaler scaler = MediaQuery.textScalerOf(context);
            return CustomScrollView(
              slivers: <Widget>[
                SliverPadding(
                  padding: EdgeInsets.fromLTRB(side, 10, side, 0),
                  sliver: SliverToBoxAdapter(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        // 标题栏：标题 + 布局切换菜单；底栏承担页面切换，这里不再放其它图标。
                        Row(
                          children: <Widget>[
                            Expanded(
                              child: Text(
                                '工具',
                                style: Theme.of(context).textTheme.titleLarge?.copyWith(
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                            _layoutMenu(context, preferences),
                          ],
                        ),
                        const SizedBox(height: 4),
                        const AppSectionTitle('全部工具'),
                        const AppCaption('拖动排序在「我的」里调整；当前布局可点右上角切换。'),
                      ],
                    ),
                  ),
                ),
                SliverPadding(
                  padding: EdgeInsets.fromLTRB(side, 10, side, 120),
                  sliver: SliverToBoxAdapter(
                    child: switch (preferences.layout) {
                      // 列表布局复用同一工具顺序和打开入口，只改变呈现方式。
                      ToolboxLayout.list => ToolboxToolList(
                        tools: ordered,
                        onOpen: (ToolboxTool tool) => openToolboxTool(context, tool),
                      ),
                      // 卡片按可用宽度与字号计算列数，窄屏不压缩到难以操作。
                      ToolboxLayout.cards => ToolboxToolRows(
                        // 大字模式减少列数：每列至少容得下缩放后的名称，才不会被挤成很多行。
                        columns:
                            ((contentWidth + 12) /
                                    (math.max(156, scaler.scale(96)) + 12))
                                .floor()
                                .clamp(1, 3),
                        gap: 12,
                        tools: ordered,
                        builder: (ToolboxTool tool) => ToolboxToolCard(
                          tool: tool,
                          onOpen: () => openToolboxTool(context, tool),
                        ),
                      ),
                      // 网格维持紧凑列数预算，字号放大仍按同一工具定义进入原模块。
                      ToolboxLayout.grid => ToolboxToolRows(
                        // 宫格最少三列：名称在大字下自动换成两行也放得下，再多列反而挤。
                        columns:
                            ((contentWidth + 10) /
                                    (math.max(100, scaler.scale(76)) + 10))
                                .floor()
                                .clamp(3, 6),
                        gap: 10,
                        tools: ordered,
                        builder: (ToolboxTool tool) => ToolboxToolTile(
                          tool: tool,
                          onOpen: () => openToolboxTool(context, tool),
                        ),
                      ),
                    },
                  ),
                ),
              ],
            );
          },
        ),
      );
    },
  );
}
// #endregion
