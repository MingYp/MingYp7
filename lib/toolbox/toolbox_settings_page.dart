// ─────────────────────────────────────────────────────────────
// 文件：lib/toolbox/toolbox_settings_page.dart
// 职责：「我的」Tab 的卡片式入口中心：外观、HDR 玻璃高光、桌面图标与名称、首页自定义、
//       工具页布局、工具顺序、数据与备份管理、完整本地备份与恢复、提醒与听书状态。
// 对外入口：ToolboxSettingsPage；调用方提供根应用持有的 ToolboxController。
// 取舍：所有设置项都做成卡片入口并跳转到各自独立页面，副标题直接显示当前设置值；
//       本页不直接改任何偏好，只做导航与状态摘要；不接触任何业务数据。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import '../theme/app_widgets.dart';
import 'app_diagnostics_page.dart';
import 'appearance_settings_page.dart';
import 'home_customization_page.dart';
import 'hdr_settings_page.dart';
import 'local_backup_page.dart';
import 'storage_management_page.dart';
import 'tool_layout_page.dart';
import 'tool_order_page.dart';
import 'toolbox_controller.dart';
import 'toolbox_domain.dart';
import 'toolbox_launcher_page.dart';

/// 「我的」页：全部设置都以卡片入口呈现，点击进入各自独立页面。
class ToolboxSettingsPage extends StatelessWidget {
  /// 根应用传入同一控制器，切换主题后当前路由和工具状态保持不变。
  const ToolboxSettingsPage({
    super.key,
    required this.controller,
    this.embedded = false,
    this.bottomInset = 32,
  });

  /// 由根应用管理生命周期，设置页关闭时不会释放它。
  final ToolboxController controller;

  /// 是否嵌入「我的」Tab：为 true 时不画 Scaffold/AppBar，只返回居中设置列表。
  final bool embedded;

  /// 列表底部留白：独立打开用 32，嵌入 Tab 时由外层传入更大值避开悬浮导航。
  final double bottomInset;

  // 分组之间的空白，与其它设置页保持同一节奏。
  static const double _sectionGap = 24;

  // 卡片入口之间的间隔。
  static const double _cardGap = 10;

  /// 外观当前值的显示文案。
  String _appearanceLabel(ToolboxAppearance appearance) => switch (appearance) {
    ToolboxAppearance.system => '跟随系统',
    ToolboxAppearance.light => '浅色',
    ToolboxAppearance.dark => '深色',
  };

  /// 构建一个卡片式设置入口：图标、标题、当前值副标题与右箭头。
  Widget _entryCard(
    BuildContext context, {
    required IconData icon,
    required String title,
    required String subtitle,
    required VoidCallback? onTap,
  }) {
    return Card(
      margin: EdgeInsets.zero,
      clipBehavior: Clip.antiAlias,
      child: ListTile(
        leading: Icon(icon),
        title: Text(title),
        subtitle: Text(subtitle),
        trailing: const Icon(Icons.chevron_right),
        onTap: onTap,
      ),
    );
  }

  /// 打开独立设置页；忙碌或未加载完成时传 null 禁用入口。
  void _open(BuildContext context, Widget page) {
    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => page));
  }

  /// 构建设置入口列表：分组标题 + 每个设置项一张卡片入口。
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
      // 工具顺序当前值的摘要：按已保存顺序拼接工具名称。
      final String orderSummary = preferences.order
          .map((String id) => tools[id]?.label ?? id)
          .join('、');
      // HDR 当前值摘要：关闭时只显示已关闭，开启时显示两个亮度百分比。
      final String hdrSummary = preferences.hdrHighlightsEnabled
          ? '已开启 · 底栏 ${(preferences.hdrDockBrightness * 100).round()}% · '
                '卡片 ${(preferences.hdrCardBrightness * 100).round()}%'
          : '已关闭';
      final Widget list = ListView(
        padding: EdgeInsets.fromLTRB(16, 12, 16, bottomInset),
        children: <Widget>[
          // 首次加载还没结果：顶部细进度条。
          if (!controller.loaded && controller.error == null)
            const LinearProgressIndicator(),
          // 读取错误：未加载成功时给重试；已加载的刷新失败则说明原设置未变。
          if (controller.error != null) ...<Widget>[
            Card(
              margin: EdgeInsets.zero,
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(controller.error!),
                    // 首次加载失败提供重试；已加载后提交失败保留原值并说明。
                    if (!controller.loaded)
                      TextButton(
                        onPressed: controller.initialize,
                        child: const Text('重试加载'),
                      )
                    else
                      const Text('原设置保持不变，请重新执行未保存的操作。'),
                  ],
                ),
              ),
            ),
            const SizedBox(height: _sectionGap),
          ],
          // ── 外观与界面 ──
          const AppSectionTitle('外观与界面'),
          const SizedBox(height: 8),
          _entryCard(
            context,
            icon: Icons.brightness_6_outlined,
            title: '外观',
            subtitle: _appearanceLabel(preferences.appearance),
            onTap: enabled
                ? () => _open(context, AppearanceSettingsPage(controller: controller))
                : null,
          ),
          const SizedBox(height: _cardGap),
          _entryCard(
            context,
            icon: Icons.auto_awesome_outlined,
            title: 'HDR 玻璃高光',
            subtitle: hdrSummary,
            onTap: enabled
                ? () => _open(context, HdrSettingsPage(controller: controller))
                : null,
          ),
          const SizedBox(height: _cardGap),
          _entryCard(
            context,
            icon: Icons.apps_outlined,
            title: '桌面图标与名称',
            subtitle: preferences.launcher.isCustom
                ? '自定义 · ${preferences.launcher.displayName.isEmpty ? '默认名称' : preferences.launcher.displayName}'
                : '内置图标 · ${preferences.launcher.icon.label}',
            onTap: () => _open(
              context,
              ToolboxLauncherPage(controller: controller),
            ),
          ),
          const SizedBox(height: _cardGap),
          _entryCard(
            context,
            icon: Icons.dashboard_customize_outlined,
            title: '首页自定义',
            subtitle: '模块显示与顺序、常用工具自选、宫格样式、问候语称呼',
            onTap: () => _open(
              context,
              HomeCustomizationPage(controller: controller),
            ),
          ),
          const SizedBox(height: _cardGap),
          _entryCard(
            context,
            icon: Icons.view_quilt_outlined,
            title: '工具页布局',
            subtitle: '当前：${preferences.layout.label}',
            onTap: enabled
                ? () => _open(context, ToolLayoutPage(controller: controller))
                : null,
          ),
          const SizedBox(height: _cardGap),
          _entryCard(
            context,
            icon: Icons.reorder,
            title: '工具顺序',
            subtitle: orderSummary.isEmpty ? '拖动调整工具入口顺序' : orderSummary,
            onTap: enabled
                ? () => _open(context, ToolOrderPage(controller: controller))
                : null,
          ),
          const SizedBox(height: _sectionGap),
          // ── 数据与备份 ──
          const AppSectionTitle('数据与备份'),
          const SizedBox(height: 8),
          _entryCard(
            context,
            icon: Icons.storage_outlined,
            title: '数据与备份管理',
            subtitle: '分类占用、最近成功导出与旧回退副本清理',
            // 只有主动进入才扫描文件大小，本页不读取业务正文或自动清理资料。
            onTap: enabled
                ? () => _open(context, const StorageManagementPage())
                : null,
          ),
          const SizedBox(height: _cardGap),
          _entryCard(
            context,
            icon: Icons.backup_outlined,
            title: '完整本地备份与恢复',
            subtitle: '未加密整包备份、校验预览、覆盖及本地回退',
            // 只进入明确说明与预览页，本页不读取或替换业务文件。
            onTap: enabled ? () => _open(context, const LocalBackupPage()) : null,
          ),
          const SizedBox(height: _sectionGap),
          // ── 提醒与后台状态 ──
          const AppSectionTitle('提醒与后台状态'),
          const SizedBox(height: 8),
          _entryCard(
            context,
            icon: Icons.health_and_safety_outlined,
            title: '提醒与听书状态',
            subtitle: '查看通知、精确闹钟、全屏、离线声音和后台会话资格',
            // 用户主动进入才查询，不为本页预热系统 TTS 或后台计时。
            onTap: () => _open(context, const AppDiagnosticsPage()),
          ),
          // 保存进行中：底部再来一条进度条（与顶部那条互补）。
          if (controller.busy)
            const Padding(
              padding: EdgeInsets.only(top: 12),
              child: LinearProgressIndicator(),
            ),
        ],
      );
      final Widget centered = Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 720),
          child: list,
        ),
      );
      // 嵌入「我的」Tab 时不重复画 Scaffold/AppBar，由壳层提供标题与安全区。
      if (embedded) return centered;
      return Scaffold(
        appBar: AppBar(title: const Text('工具箱设置')),
        body: SafeArea(child: centered),
      );
    },
  );
}
