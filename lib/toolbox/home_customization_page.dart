// ─────────────────────────────────────────────────────────────
// 文件：lib/toolbox/home_customization_page.dart
// 职责：首页自定义页：模块显示/隐藏与上下排序、常用工具自选、宫格列数与样式、问候语称呼。
// 对外入口：HomeCustomizationPage，由「我的」设置页传入根应用持有的 ToolboxController。
// 取舍：所有改动走 ToolboxController 串行提交，保存成功才生效；本页只改首页展示偏好，
//       不动工具顺序、桌面图标或任何业务数据；偏好字段全部后向兼容旧存档。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import '../theme/app_widgets.dart';
import 'toolbox_controller.dart';
import 'toolbox_domain.dart';

/// 首页自定义页：四组设置，布局与设置页一致（小标题 + 说明 + 卡片）。
class HomeCustomizationPage extends StatefulWidget {
  /// 构造：注入根应用持有的设置控制器。
  const HomeCustomizationPage({super.key, required this.controller});

  /// 壳层设置控制器，首页与设置页共用同一份偏好快照。
  final ToolboxController controller;

  /// 创建自定义页状态。
  @override
  State<HomeCustomizationPage> createState() => _HomeCustomizationPageState();
}

/// 自定义页状态：维护模块全量顺序与称呼输入框，其余直接读控制器偏好。
class _HomeCustomizationPageState extends State<HomeCustomizationPage> {
  // 分区之间的空白，与设置页保持同一节奏。
  static const double _sectionGap = 28;

  // 全部首页模块的当前顺序（含隐藏项）；可见项按偏好顺序排前面，隐藏项补在末尾。
  late List<ToolboxHomeSection> _ordered;
  // 问候语称呼输入框控制器，页面销毁时释放。
  late final TextEditingController _nameController;

  /// 初始化模块顺序与称呼输入框初值。
  @override
  void initState() {
    super.initState();
    final ToolboxPreferences preferences = widget.controller.preferences;
    // 先按已保存的可见模块顺序排，再把未出现的隐藏模块按枚举顺序补到末尾。
    final List<ToolboxHomeSection> ordered = <ToolboxHomeSection>[];
    for (final String id in preferences.homeSections) {
      final ToolboxHomeSection? section = _sectionById(id);
      if (section != null && !ordered.contains(section)) ordered.add(section);
    }
    for (final ToolboxHomeSection section in ToolboxHomeSection.values) {
      if (!ordered.contains(section)) ordered.add(section);
    }
    _ordered = ordered;
    _nameController = TextEditingController(text: preferences.homeGreetingName);
  }

  /// 按稳定 ID 查找模块枚举；未知 ID 返回 null。
  ToolboxHomeSection? _sectionById(String id) {
    for (final ToolboxHomeSection section in ToolboxHomeSection.values) {
      if (section.id == id) return section;
    }
    return null;
  }

  /// 模块对应的图标，仅用于列表辨识。
  IconData _sectionIcon(ToolboxHomeSection section) => switch (section) {
    ToolboxHomeSection.assistant => Icons.auto_awesome_outlined,
    ToolboxHomeSection.support => Icons.qr_code_2_outlined,
    ToolboxHomeSection.shortcuts => Icons.bolt_outlined,
    ToolboxHomeSection.commonTools => Icons.apps_outlined,
  };

  /// 释放称呼输入框控制器。
  @override
  void dispose() {
    _nameController.dispose();
    super.dispose();
  }

  /// 保存模块可见顺序：只提交当前可见项，顺序即首页上下顺序。
  Future<void> _saveSections(Set<String> visibleIds) async {
    final List<String> ids = <String>[
      for (final ToolboxHomeSection section in _ordered)
        if (visibleIds.contains(section.id)) section.id,
    ];
    await widget.controller.setHomeSections(ids);
  }

  /// 切换某个模块的显示/隐藏；重新打开时排到可见模块末尾。
  Future<void> _toggleSection(ToolboxHomeSection section, bool visible) async {
    final Set<String> visibleIds = widget.controller.preferences.homeSections.toSet();
    if (visible) {
      // 打开时把该模块移到全量顺序末尾，保证它出现在可见列表最后一位。
      _ordered.remove(section);
      _ordered.add(section);
      visibleIds.add(section.id);
    } else {
      visibleIds.remove(section.id);
    }
    setState(() {});
    await _saveSections(visibleIds);
  }

  /// 拖动调整模块顺序：隐藏项也可一起排，保存时只取可见项的新顺序。
  Future<void> _reorderSections(int oldIndex, int newIndex) async {
    final ToolboxHomeSection moved = _ordered.removeAt(oldIndex);
    _ordered.insert(newIndex, moved);
    setState(() {});
    await _saveSections(widget.controller.preferences.homeSections.toSet());
  }

  /// 切换某个工具是否出现在首页常用工具里。
  Future<void> _toggleCommonTool(
    ToolboxTool tool,
    bool checked,
    Set<String> current,
    List<String> order,
  ) async {
    final Set<String> next = Set<String>.of(current);
    if (checked) {
      next.add(tool.id);
    } else {
      next.remove(tool.id);
    }
    // 自选列表按工具顺序重排后提交，首页展示顺序始终跟随工具顺序。
    final List<String> ids = <String>[
      for (final String id in order)
        if (next.contains(id)) id,
    ];
    await widget.controller.setCommonToolsSelection(ids);
  }

  /// 保存称呼：空串表示恢复跟随桌面名称。
  Future<void> _saveGreetingName() async {
    final bool ok = await widget.controller.setHomeGreetingName(_nameController.text);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(ok ? '首页称呼已保存' : '称呼保存失败，请重试')),
    );
  }

  /// 清空称呼输入框并保存，恢复跟随桌面名称。
  Future<void> _resetGreetingName() async {
    _nameController.clear();
    await _saveGreetingName();
  }

  /// 构建四组设置：模块显隐排序、常用工具自选、宫格样式、问候语称呼。
  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: widget.controller,
    builder: (BuildContext context, Widget? child) {
      final ToolboxController controller = widget.controller;
      final ToolboxPreferences preferences = controller.preferences;
      final bool enabled = controller.loaded && !controller.busy;
      final Set<String> visibleSections = preferences.homeSections.toSet();
      // 常用工具勾选集合：默认模式取工具顺序前 6 个，自选模式取保存的列表。
      final Set<String> checkedTools = preferences.commonToolsDefault
          ? preferences.order.take(6).toSet()
          : preferences.commonTools.toSet();
      // 工具勾选列表按工具顺序展示，和首页保持一致。
      final Map<String, ToolboxTool> toolById = <String, ToolboxTool>{
        for (final ToolboxTool tool in toolboxTools) tool.id: tool,
      };
      final List<ToolboxTool> orderedTools = <ToolboxTool>[
        for (final String id in preferences.order)
          if (toolById[id] != null) toolById[id]!,
      ];
      // 当前生效的桌面名称，用于称呼输入框的占位提示。
      final String launcherName = preferences.launcher.displayName.isEmpty
          ? 'MingYp'
          : preferences.launcher.displayName;
      return Scaffold(
        appBar: AppBar(title: const Text('首页自定义')),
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
                  // 设置保存失败时提示重试，不改动已保存的偏好。
                  if (controller.error != null) ...<Widget>[
                    Card(
                      margin: EdgeInsets.zero,
                      child: Padding(
                        padding: const EdgeInsets.all(16),
                        child: Text(controller.error!),
                      ),
                    ),
                    const SizedBox(height: _sectionGap),
                  ],
                  // ── 首页模块：开关显隐 + 拖动排序 ──
                  const AppSectionTitle('首页模块'),
                  const AppCaption('开关决定显示或隐藏，拖动右侧手柄调整上下顺序；全部隐藏时首页只保留标题与问候语。'),
                  const SizedBox(height: 8),
                  Card(
                    margin: EdgeInsets.zero,
                    clipBehavior: Clip.antiAlias,
                    child: ReorderableListView.builder(
                      shrinkWrap: true,
                      padding: EdgeInsets.zero,
                      physics: const NeverScrollableScrollPhysics(),
                      buildDefaultDragHandles: false,
                      itemCount: _ordered.length,
                      onReorderItem: (int oldIndex, int newIndex) {
                        // 未加载完成或正在保存时忽略迟到回调，避免覆盖真实偏好。
                        if (!enabled) return;
                        _reorderSections(oldIndex, newIndex);
                      },
                      itemBuilder: (BuildContext context, int index) {
                        final ToolboxHomeSection section = _ordered[index];
                        final bool visible = visibleSections.contains(section.id);
                        return Column(
                          key: ValueKey<String>(section.id),
                          children: <Widget>[
                            ListTile(
                              // 隐藏的模块文字变淡，一眼能看出当前不显示。
                              leading: Icon(
                                _sectionIcon(section),
                                color: visible
                                    ? null
                                    : Theme.of(context).colorScheme.onSurfaceVariant,
                              ),
                              title: Text(
                                section.label,
                                style: visible
                                    ? null
                                    : TextStyle(
                                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                                      ),
                              ),
                              subtitle: Text(section.description),
                              trailing: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: <Widget>[
                                  Switch(
                                    value: visible,
                                    onChanged: enabled
                                        ? (bool value) => _toggleSection(section, value)
                                        : null,
                                  ),
                                  ReorderableDragStartListener(
                                    enabled: enabled,
                                    index: index,
                                    child: const Padding(
                                      padding: EdgeInsets.all(12),
                                      child: Icon(Icons.drag_handle),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            // 除了最后一项，每项后面一条分隔线。
                            if (index < _ordered.length - 1)
                              const Divider(height: 1, indent: 16, endIndent: 16),
                          ],
                        );
                      },
                    ),
                  ),
                  const SizedBox(height: _sectionGap),
                  // ── 常用工具：勾选首页宫格显示哪些工具 ──
                  const AppSectionTitle('常用工具'),
                  const AppCaption('勾选首页常用工具显示哪些工具；显示顺序跟随工具顺序，最多显示全部已勾选项。'),
                  const SizedBox(height: 8),
                  Card(
                    margin: EdgeInsets.zero,
                    clipBehavior: Clip.antiAlias,
                    child: Column(
                      children: <Widget>[
                        for (int index = 0; index < orderedTools.length; index++) ...<Widget>[
                          if (index > 0) const Divider(height: 1, indent: 16, endIndent: 16),
                          CheckboxListTile(
                            value: checkedTools.contains(orderedTools[index].id),
                            // 忙碌期间禁止勾选，避免旧快照覆盖新选择。
                            onChanged: enabled
                                ? (bool? value) => _toggleCommonTool(
                                    orderedTools[index],
                                    value ?? false,
                                    checkedTools,
                                    preferences.order,
                                  )
                                : null,
                            secondary: AppToolIcon(
                              toolId: orderedTools[index].id,
                              size: 36,
                            ),
                            title: Text(orderedTools[index].label),
                            subtitle: Text(orderedTools[index].description),
                          ),
                        ],
                        // 自选后提供恢复默认入口，回到跟随工具顺序前 6 个。
                        if (!preferences.commonToolsDefault)
                          Padding(
                            padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
                            child: Align(
                              alignment: Alignment.centerLeft,
                              child: TextButton.icon(
                                onPressed: enabled
                                    ? () => controller.resetCommonTools()
                                    : null,
                                icon: const Icon(Icons.restart_alt, size: 18),
                                label: const Text('恢复默认（工具顺序前 6 个）'),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                  const SizedBox(height: _sectionGap),
                  // ── 宫格样式：列数 + 展示样式 ──
                  const AppSectionTitle('宫格样式'),
                  const AppCaption('决定首页常用工具怎么排；不影响「工具」Tab 的完整列表布局。'),
                  const SizedBox(height: 8),
                  Card(
                    margin: EdgeInsets.zero,
                    clipBehavior: Clip.antiAlias,
                    child: Column(
                      children: <Widget>[
                        // 列数二选一：2 列或 3 列。
                        for (final int columns in const <int>[3, 2]) ...<Widget>[
                          if (columns != 3) const Divider(height: 1, indent: AppChoiceTile.dividerIndent),
                          AppChoiceTile(
                            selected: preferences.homeToolColumns == columns,
                            title: '$columns 列',
                            subtitle: columns == 3 ? '一行三个入口，最紧凑' : '一行两个入口，图标和名称更大',
                            onTap: enabled
                                ? () => controller.setHomeToolColumns(columns)
                                : null,
                          ),
                        ],
                        const Divider(height: 1, indent: AppChoiceTile.dividerIndent),
                        // 展示样式：宫格或卡片。
                        for (int index = 0; index < ToolboxHomeToolStyle.values.length; index++) ...<Widget>[
                          if (index > 0) const Divider(height: 1, indent: AppChoiceTile.dividerIndent),
                          AppChoiceTile(
                            selected: preferences.homeToolStyle == ToolboxHomeToolStyle.values[index],
                            title: ToolboxHomeToolStyle.values[index].label,
                            subtitle: ToolboxHomeToolStyle.values[index].description,
                            onTap: enabled
                                ? () => controller.setHomeToolStyle(ToolboxHomeToolStyle.values[index])
                                : null,
                          ),
                        ],
                      ],
                    ),
                  ),
                  const SizedBox(height: _sectionGap),
                  // ── 问候语称呼：留空跟随桌面名称 ──
                  const AppSectionTitle('问候语称呼'),
                  AppCaption('首页问候语显示为「早上好，称呼」；留空则跟随桌面名称设置（当前：$launcherName）。'),
                  const SizedBox(height: 8),
                  Card(
                    margin: EdgeInsets.zero,
                    child: Padding(
                      padding: const EdgeInsets.all(16),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: <Widget>[
                          TextField(
                            controller: _nameController,
                            enabled: enabled,
                            maxLength: 20,
                            decoration: InputDecoration(
                              labelText: '自定义称呼',
                              hintText: '留空跟随桌面名称（当前：$launcherName）',
                              counterText: '',
                            ),
                            onSubmitted: (String _) => _saveGreetingName(),
                          ),
                          const SizedBox(height: 10),
                          Row(
                            children: <Widget>[
                              FilledButton(
                                onPressed: enabled ? _saveGreetingName : null,
                                child: const Text('保存称呼'),
                              ),
                              const SizedBox(width: 8),
                              TextButton(
                                onPressed: enabled ? _resetGreetingName : null,
                                child: const Text('恢复跟随桌面名称'),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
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
