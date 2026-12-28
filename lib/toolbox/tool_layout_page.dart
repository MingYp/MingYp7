// ─────────────────────────────────────────────────────────────
// 文件：lib/toolbox/tool_layout_page.dart
// 职责：工具页布局设置独立页：选择单列列表 / 两列卡片 / 三列宫格，只影响「工具」Tab 的展示。
// 对外入口：ToolLayoutPage，由「我的」卡片入口传入根应用持有的 ToolboxController。
// 取舍：布局偏好与工具页右上角菜单是同一个设置，两处修改立即同步。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import '../theme/app_widgets.dart';
import 'toolbox_controller.dart';
import 'toolbox_domain.dart';

/// 工具页布局设置页：三种布局单选列表。
class ToolLayoutPage extends StatelessWidget {
  /// 构造：注入根应用持有的设置控制器。
  const ToolLayoutPage({super.key, required this.controller});

  /// 壳层设置控制器，与工具页共用同一份布局偏好。
  final ToolboxController controller;

  /// 构建布局单选页：每项副标题就是该布局的说明。
  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: controller,
    builder: (BuildContext context, Widget? child) {
      final ToolboxPreferences preferences = controller.preferences;
      final bool enabled = controller.loaded && !controller.busy;
      return Scaffold(
        appBar: AppBar(title: const Text('工具页布局')),
        body: SafeArea(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 720),
              child: ListView(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
                children: <Widget>[
                  // 保存失败提示：原设置保持不变。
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
                  Card(
                    margin: EdgeInsets.zero,
                    clipBehavior: Clip.antiAlias,
                    child: Column(
                      children: <Widget>[
                        for (int index = 0; index < ToolboxLayout.values.length; index++) ...<Widget>[
                          if (index > 0)
                            const Divider(height: 1, indent: AppChoiceTile.dividerIndent),
                          AppChoiceTile(
                            selected: preferences.layout == ToolboxLayout.values[index],
                            title: ToolboxLayout.values[index].label,
                            subtitle: ToolboxLayout.values[index].description,
                            onTap: enabled
                                ? () => controller.setLayout(ToolboxLayout.values[index])
                                : null,
                          ),
                        ],
                      ],
                    ),
                  ),
                  const AppCaption('决定工具 Tab 入口怎么排。工具页右上角也能随时切换，两处是同一个设置。'),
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
