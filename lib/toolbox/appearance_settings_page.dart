// ─────────────────────────────────────────────────────────────
// 文件：lib/toolbox/appearance_settings_page.dart
// 职责：外观设置独立页：选择跟随系统 / 浅色 / 深色，保存成功后由壳层统一切换主题。
// 对外入口：AppearanceSettingsPage，由「我的」卡片入口传入根应用持有的 ToolboxController。
// 取舍：只改壳层外观偏好，不影响阅读纸面主题、系统悬浮小窗与响铃页。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import '../theme/app_widgets.dart';
import 'toolbox_controller.dart';
import 'toolbox_domain.dart';

/// 外观设置页：三选一的外观单选列表。
class AppearanceSettingsPage extends StatelessWidget {
  /// 构造：注入根应用持有的设置控制器。
  const AppearanceSettingsPage({super.key, required this.controller});

  /// 壳层设置控制器，与壳层共用同一份外观偏好。
  final ToolboxController controller;

  /// 选项文案：系统用「跟随系统」，其余用颜色名。
  String _label(ToolboxAppearance appearance) => switch (appearance) {
    ToolboxAppearance.system => '跟随系统',
    ToolboxAppearance.light => '浅色',
    ToolboxAppearance.dark => '深色',
  };

  /// 构建外观单选页：选中即提交，保存失败保留原选择。
  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: controller,
    builder: (BuildContext context, Widget? child) {
      final ToolboxPreferences preferences = controller.preferences;
      final bool enabled = controller.loaded && !controller.busy;
      return Scaffold(
        appBar: AppBar(title: const Text('外观')),
        body: SafeArea(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 720),
              child: ListView(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
                children: <Widget>[
                  // 保存失败提示：原设置保持不变，提示用户重新操作。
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
                        for (int index = 0; index < ToolboxAppearance.values.length; index++) ...<Widget>[
                          if (index > 0)
                            const Divider(height: 1, indent: AppChoiceTile.dividerIndent),
                          AppChoiceTile(
                            selected: preferences.appearance == ToolboxAppearance.values[index],
                            title: _label(ToolboxAppearance.values[index]),
                            // 不可写时不响应点击，避免在旧设置上覆盖。
                            onTap: enabled
                                ? () => controller.setAppearance(ToolboxAppearance.values[index])
                                : null,
                          ),
                        ],
                      ],
                    ),
                  ),
                  const AppCaption('仅影响工具箱普通页面。阅读的纸面主题与系统悬浮小窗保持各自设置。'),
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
