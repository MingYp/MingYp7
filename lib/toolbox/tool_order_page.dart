// ─────────────────────────────────────────────────────────────
// 文件：lib/toolbox/tool_order_page.dart
// 职责：工具顺序设置独立页：拖动右侧手柄调整全部工具的展示顺序，所有工具都会保留。
// 对外入口：ToolOrderPage，由「我的」卡片入口传入根应用持有的 ToolboxController。
// 取舍：只移动入口顺序，不提供隐藏或业务资料删除；首页常用工具与工具 Tab 都按此顺序展示。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import '../theme/app_widgets.dart';
import 'toolbox_controller.dart';
import 'toolbox_domain.dart';

/// 工具顺序设置页：可拖动排序的完整工具列表。
class ToolOrderPage extends StatelessWidget {
  /// 构造：注入根应用持有的设置控制器。
  const ToolOrderPage({super.key, required this.controller});

  /// 壳层设置控制器，与首页、工具页共用同一份顺序偏好。
  final ToolboxController controller;

  /// 构建排序页：每行带图标、名称、说明与拖动手柄。
  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: controller,
    builder: (BuildContext context, Widget? child) {
      final ToolboxPreferences preferences = controller.preferences;
      final bool enabled = controller.loaded && !controller.busy;
      final Map<String, ToolboxTool> tools = <String, ToolboxTool>{
        // 工具目录按稳定身份索引，显示名称调整不会串改偏好。
        for (final ToolboxTool tool in toolboxTools) tool.id: tool,
      };
      return Scaffold(
        appBar: AppBar(title: const Text('工具顺序')),
        body: SafeArea(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 720),
              child: ListView(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
                children: <Widget>[
                  // 保存失败提示：原顺序保持不变。
                  if (controller.error != null) ...<Widget>[
                    Card(
                      margin: EdgeInsets.zero,
                      child: Padding(
                        padding: const EdgeInsets.all(16),
                        child: Text(controller.error!),
                      ),
                    ),
                    const SizedBox(height: 16),
                  ],
                  const AppCaption('拖动右侧手柄调整入口顺序；所有工具都会保留。首页常用工具与「工具」Tab 都按此顺序展示。'),
                  const SizedBox(height: 8),
                  Card(
                    margin: EdgeInsets.zero,
                    clipBehavior: Clip.antiAlias,
                    child: ReorderableListView.builder(
                      shrinkWrap: true,
                      padding: EdgeInsets.zero,
                      physics: const NeverScrollableScrollPhysics(),
                      buildDefaultDragHandles: false,
                      itemCount: preferences.order.length,
                      onReorderItem: (int oldIndex, int newIndex) {
                        // 未启用时忽略迟到回调，避免锁定期间改动偏好。
                        if (!enabled) return;
                        final List<String> order = List<String>.of(preferences.order);
                        // 新版回调已扣除移出的旧项，不能再次递减否则下拖会偏移。
                        final String id = order.removeAt(oldIndex);
                        order.insert(newIndex, id);
                        controller.reorder(order);
                      },
                      itemBuilder: (BuildContext context, int index) {
                        // 按当前顺序取工具：顺序列表与工具表必须一一对应。
                        final ToolboxTool tool = tools[preferences.order[index]]!;
                        return Column(
                          key: ValueKey<String>(tool.id),
                          children: <Widget>[
                            ListTile(
                              // 与首页同一个工具图标块，调整顺序时能直接对上是哪个入口。
                              leading: AppToolIcon(toolId: tool.id, size: 36),
                              title: Text(tool.label),
                              subtitle: Text(tool.description),
                              // 拖动手柄：只有 enabled 时才能拖。
                              trailing: ReorderableDragStartListener(
                                enabled: enabled,
                                index: index,
                                child: const Padding(
                                  padding: EdgeInsets.all(12),
                                  child: Icon(Icons.drag_handle),
                                ),
                              ),
                            ),
                            // 除了最后一项，每项后面一条分隔线。
                            if (index < preferences.order.length - 1)
                              const Divider(height: 1, indent: 16, endIndent: 16),
                          ],
                        );
                      },
                    ),
                  ),
                  // 保存进行中：底部进度条提示正在写入。
                  if (controller.busy)
                    const Padding(
                      padding: EdgeInsets.only(top: 12),
                      child: LinearProgressIndicator(),
                    ),
                ],
              ),
            ),
          ),
        ),
      );
    },
  );
}
