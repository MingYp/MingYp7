// ─────────────────────────────────────────────────────────────
// 文件：lib/toolbox/toolbox_settings_page.dart
// 职责：壳层主题、首页布局、桌面图标入口、全部入口排序与最近使用清理界面，不接触功能数据。
// 对外入口：ToolboxSettingsPage；调用方提供根应用持有的 ToolboxController。
// 取舍：所有更改成功提交才展示，排序只移动入口，不提供隐藏或业务资料删除。
//       每个分区是「小标题 + 一句说明 + 一张卡片」，卡片不带外边距，与标题、说明的左缘对齐；
//       分区之间留一整段空白，靠间距分组而不是靠大标题或色块。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import '../theme/app_widgets.dart';
import 'toolbox_controller.dart';
import 'toolbox_domain.dart';
import 'toolbox_launcher_page.dart';
import 'app_diagnostics_page.dart';
import 'local_backup_page.dart';
import 'storage_management_page.dart';

/// 明暗选择和排序复用主应用设置，不创建另一份私有状态。
class ToolboxSettingsPage extends StatelessWidget {
  /// 根应用传入同一控制器，切换主题后当前路由和工具状态保持不变。
  const ToolboxSettingsPage({super.key, required this.controller});

  /// 由根应用管理生命周期，设置页关闭时不会释放它。
  final ToolboxController controller;

  // 分区之间的一段空白：比卡片内的行距大得多，一眼能看出上下是两组设置。
  static const double _sectionGap = 28;

  // 仅请求确认入口记录清理，与笔记/财务等资料的删除严格分离。
  Future<void> _clearRecent(BuildContext context) async {
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: const Text('清空最近使用？'),
        content: const Text('只清理首页的工具快捷入口记录，不删除任何笔记、书籍、打卡记录或账目，也不改变工具顺序。'),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('清空入口记录'),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return;
    final bool saved = await controller.clearRecent();
    // 清空成功且页面仍在时提示；失败不误导说「已清空」。
    if (saved && context.mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('最近使用已清空，工具资料未改动。')));
    }
  }

  /// 设置页布局：分组设置项（外观、布局、桌面图标与名称等）。
  ///
  /// 用 AnimatedBuilder 监听控制器：任何设置变化都会自动重建，
  /// 本页不需要自己复制一份偏好状态。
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
        appBar: AppBar(title: const Text('工具箱设置')),
        body: SafeArea(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 720),
              child: ListView(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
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
                  // ── 外观：跟随系统 / 浅色 / 深色 ──
                  const AppSectionTitle('外观'),
                  const SizedBox(height: 8),
                  Card(
                    margin: EdgeInsets.zero,
                    clipBehavior: Clip.antiAlias,
                    child: Column(
                      children: <Widget>[
                        // 三个外观选项逐个渲染，中间用缩进分隔线。
                        for (
                          int index = 0;
                          index < ToolboxAppearance.values.length;
                          index++
                        ) ...<Widget>[
                          // 仅相邻工具间画分隔线，首项不额外占用点击区域。
                          if (index > 0)
                            const Divider(
                              height: 1,
                              indent: AppChoiceTile.dividerIndent,
                            ),
                          AppChoiceTile(
                            selected:
                                preferences.appearance ==
                                ToolboxAppearance.values[index],
                            title: switch (ToolboxAppearance.values[index]) {
                              // 选项文案：系统用「跟随系统」，其余用颜色名。
                              ToolboxAppearance.system => '跟随系统',
                              // 浅色偏好明确映射原主题模式，不让快捷项扩展改变用户外观设置。
                              ToolboxAppearance.light => '浅色',
                              // 深色偏好保留独立名称，系统模式继续由原默认分支处理。
                              ToolboxAppearance.dark => '深色',
                            },
                            // 不可写时不响应点击，避免在旧设置上覆盖。
                            onTap: enabled
                                ? () => controller.setAppearance(
                                    ToolboxAppearance.values[index],
                                  )
                                : null,
                          ),
                        ],
                      ],
                    ),
                  ),
                  const SizedBox(height: 8),
                  // 桌面图标单独成页：要放八套图标的预览、导入图片和系统限制说明，塞进本页会太长。
                  // 这一行是入口：副标题直接说清当前用的是内置图标还是自定义。
                  Card(
                    margin: EdgeInsets.zero,
                    clipBehavior: Clip.antiAlias,
                    child: ListTile(
                      leading: const Icon(Icons.apps_outlined),
                      title: const Text('桌面图标与名称'),
                      // 副标题直接说出桌面当前用的是哪种入口，不必点进去才知道。
                      subtitle: Text(
                        preferences.launcher.isCustom
                            ? '自定义 · ${preferences.launcher.displayName.isEmpty ? '默认名称' : preferences.launcher.displayName}'
                            : '内置图标 · ${preferences.launcher.icon.label}',
                      ),
                      trailing: const Icon(Icons.chevron_right),
                      onTap: () => Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (_) =>
                              ToolboxLauncherPage(controller: controller),
                        ),
                      ),
                    ),
                  ),
                  const AppCaption('仅影响工具箱普通页面。阅读的纸面主题与系统悬浮小窗保持各自设置。'),
                  const SizedBox(height: _sectionGap),
                  // ── 首页布局：列表 / 卡片 / 宫格 ──
                  const AppSectionTitle('首页布局'),
                  const AppCaption('决定首页入口怎么排。首页右上角也能随时切换，两处是同一个设置。'),
                  const SizedBox(height: 8),
                  Card(
                    margin: EdgeInsets.zero,
                    clipBehavior: Clip.antiAlias,
                    child: Column(
                      children: <Widget>[
                        // 每种布局一个可选项，副标题就是该布局的说明。
                        for (
                          int index = 0;
                          index < ToolboxLayout.values.length;
                          index++
                        ) ...<Widget>[
                          // 样式组只在项间分隔，保持整块设置入口清晰。
                          if (index > 0)
                            const Divider(
                              height: 1,
                              indent: AppChoiceTile.dividerIndent,
                            ),
                          AppChoiceTile(
                            selected:
                                preferences.layout ==
                                ToolboxLayout.values[index],
                            title: ToolboxLayout.values[index].label,
                            subtitle: ToolboxLayout.values[index].description,
                            onTap: enabled
                                ? () => controller.setLayout(
                                    ToolboxLayout.values[index],
                                  )
                                : null,
                          ),
                        ],
                      ],
                    ),
                  ),
                  const SizedBox(height: _sectionGap),
                  // ── 工具顺序：拖动右侧手柄调整，所有工具都保留 ──
                  const AppSectionTitle('工具顺序'),
                  const AppCaption('拖动右侧手柄调整入口顺序；所有工具都会保留。'),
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
                        final List<String> order = List<String>.of(
                          preferences.order,
                        );
                        // 新版回调已扣除移出的旧项，不能再次递减否则下拖会偏移。
                        final String id = order.removeAt(oldIndex);
                        order.insert(newIndex, id);
                        controller.reorder(order);
                      },
                      itemBuilder: (BuildContext context, int index) {
                        // 按当前顺序取工具：顺序列表与工具表必须一一对应。
                        final ToolboxTool tool =
                            tools[preferences.order[index]]!;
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
                              const Divider(
                                height: 1,
                                indent: 16,
                                endIndent: 16,
                              ),
                          ],
                        );
                      },
                    ),
                  ),
                  const SizedBox(height: _sectionGap),
                  // ── 最近使用：只记录工具名，不读内容 ──
                  const AppSectionTitle('提醒与后台状态'),
                  Card(
                    margin: EdgeInsets.zero,
                    child: ListTile(
                      leading: const Icon(Icons.storage_outlined),
                      title: const Text('数据与备份管理'),
                      subtitle: const Text('分类占用、最近成功导出与旧回退副本清理'),
                      trailing: const Icon(Icons.chevron_right),
                      // 只有主动进入才扫描文件大小，设置页不读取业务正文或自动清理资料。
                      onTap: enabled
                          ? () => Navigator.of(context).push<void>(
                              MaterialPageRoute(
                                builder: (_) => const StorageManagementPage(),
                              ),
                            )
                          : null,
                    ),
                  ),
                  const SizedBox(height: 12),
                  Card(
                    margin: EdgeInsets.zero,
                    child: ListTile(
                      leading: const Icon(Icons.backup_outlined),
                      title: const Text('完整本地备份与恢复'),
                      subtitle: const Text('未加密整包备份、校验预览、覆盖及本地回退'),
                      trailing: const Icon(Icons.chevron_right),
                      // 只进入明确说明与预览页，设置页本身不读取或替换业务文件。
                      onTap: enabled
                          ? () => Navigator.of(context).push<void>(
                              MaterialPageRoute<void>(
                                builder: (_) => const LocalBackupPage(),
                              ),
                            )
                          : null,
                    ),
                  ),
                  const SizedBox(height: 12),
                  const AppCaption('查看通知、精确闹钟、全屏、离线声音和后台会话资格，可复制不含正文的诊断摘要。'),
                  Card(
                    margin: EdgeInsets.zero,
                    child: ListTile(
                      leading: const Icon(Icons.health_and_safety_outlined),
                      title: const Text('提醒与听书状态'),
                      trailing: const Icon(Icons.chevron_right),
                      // 用户主动进入才查询，不为设置页预热系统TTS或后台计时。
                      onTap: () => Navigator.of(context).push<void>(
                        MaterialPageRoute<void>(
                          builder: (_) => const AppDiagnosticsPage(),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: _sectionGap),
                  // 最近使用只记录入口，诊断不参与工具使用排序。
                  const AppSectionTitle('最近使用'),
                  const AppCaption('只记录打开过的工具名称，按最新在前去重；不读取资料内容、网址或金额。'),
                  const SizedBox(height: 8),
                  OutlinedButton.icon(
                    // 只剩没有最近记录或不可写时禁用：空的时候清空没有意义。
                    onPressed: enabled && preferences.recent.isNotEmpty
                        ? () => _clearRecent(context)
                        : null,
                    icon: const Icon(Icons.history),
                    label: const Text('清空最近使用'),
                  ),
                  // 保存进行中：底部再来一条进度条（与顶部那条互补）。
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
