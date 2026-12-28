// ─────────────────────────────────────────────────────────────
// 文件：lib/pages/home_page.dart
// 职责：液态玻璃风格的首页分页：标题与搜索入口、按时段问候、MingYp 智能助手主卡、
//       微信赞赏码/好友二维码玻璃卡、快捷动作与常用工具（前三列宫格）。
// 对外入口：HomePage，由 app_shell.dart 注入壳层 ToolboxController 与切 Tab 回调。
// 取舍：首页只负责导航与壳设置入口，不直接访问业务库；
//       完整工具列表、排序与三种布局切换放在「工具」Tab，首页只展示前 6 个常用入口，
//       两个入口分工不重复；「开始对话」按钮只切到「对话」Tab，本阶段不接 AI 逻辑。
//       二维码卡保留点击放大预览与保存相册；快捷动作自选仍在首页快捷区完成。
// ─────────────────────────────────────────────────────────────

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../theme/app_widgets.dart';
import '../theme/liquid_glass.dart';
import '../toolbox/home_shortcut_domain.dart';
import '../toolbox/toolbox_controller.dart';
import '../toolbox/toolbox_domain.dart';
import 'global_search_page.dart';
import 'home_action_page.dart';
import 'toolbox_launcher.dart';
import 'toolbox_tool_views.dart';

// #region 首页
/// 首页展示问候、智能助手主卡、码卡、快捷动作与常用工具，不直接读写任何业务数据库。
class HomePage extends StatelessWidget {
  /// 共用根应用控制器，设置页排序或改桌面名称后首页立即使用同一已提交快照。
  const HomePage({
    super.key,
    required this.settings,
    required this.onOpenChat,
    required this.onOpenTools,
  });

  /// 生命周期归根应用，不在首页打开/关闭时重置主题或偏好。
  final ToolboxController settings;

  /// 点击「开始对话」时切换到对话 Tab。
  final VoidCallback onOpenChat;

  /// 点击「全部工具」时切换到工具 Tab。
  final VoidCallback onOpenTools;

  /// 首页常用工具最多展示的数量：3 列 2 行，其余入口留给工具 Tab。
  static const int _commonToolCount = 6;

  /// 让用户从固定动作目录中选择快捷区内容，最多三项。
  Future<void> _editShortcuts(BuildContext context) async {
    // 设置尚未加载或正在保存时不打开选择，避免旧快照覆盖新选择。
    if (!settings.loaded || settings.busy) return;
    final List<String>? selected = await showDialog<List<String>>(
      context: context,
      builder: (_) => _ShortcutPicker(initial: settings.preferences.shortcuts),
    );
    // 取消不提交；确认后由控制器串行保存，失败保留原选择。
    if (selected == null) return;
    await settings.setShortcuts(selected);
  }

  /// 按本地钟点返回问候语：早晨、上午、下午、晚上四档。
  String _greeting(DateTime now) {
    final int hour = now.hour;
    // 5～11 点早上好，11～13 点中午好，13～18 点下午好，其余晚上好。
    if (hour >= 5 && hour < 11) return '早上好';
    if (hour >= 11 && hour < 13) return '中午好';
    if (hour >= 13 && hour < 18) return '下午好';
    return '晚上好';
  }

  /// 构建首页：渐变背景由壳层提供，本页只负责滚动内容与底部为悬浮导航留白。
  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: settings,
    builder: (BuildContext context, Widget? child) {
      final Map<String, ToolboxTool> tools = <String, ToolboxTool>{
        // 按工具稳定 ID 建立映射，排序不会依赖列表下标。
        for (final ToolboxTool tool in toolboxTools) tool.id: tool,
      };
      final ToolboxPreferences preferences = settings.preferences;
      final List<ToolboxTool> ordered = <ToolboxTool>[
        // 按归一化偏好顺序取工具，展示顺序不改变工具身份与入口。
        for (final String id in preferences.order) tools[id]!,
      ];
      final LiquidGlassPalette palette = LiquidGlassPalette.of(context);
      // 问候语称呼优先用首页自定义称呼，其次桌面名称，最后默认 MingYp。
      final String customName = preferences.homeGreetingName.trim();
      final String name = customName.isNotEmpty
          ? customName
          : (preferences.launcher.displayName.isEmpty
                ? 'MingYp'
                : preferences.launcher.displayName);
      // 按用户自定义的模块顺序组装首页区块；未选中的模块不生成。
      final List<Widget> sections = <Widget>[
        for (final String id in preferences.homeSections)
          switch (id) {
            'assistant' => _AssistantHeroCard(onOpenChat: onOpenChat),
            'support' => const _SupportQrRow(),
            'shortcuts' => _buildShortcutsSection(context, preferences, palette),
            'commonTools' => _buildCommonToolsSection(
              context,
              ordered,
              preferences,
            ),
            _ => const SizedBox.shrink(),
          },
      ];
      return SafeArea(
        bottom: false,
        child: LayoutBuilder(
          builder: (BuildContext context, BoxConstraints constraints) {
            // 内容限制最大宽度并居中，宽屏/平板上不被拉得过长。
            final double width = math.min(constraints.maxWidth, 900.0);
            final double side = math.max(16, (constraints.maxWidth - width) / 2 + 16);
            return CustomScrollView(
              slivers: <Widget>[
                SliverPadding(
                  padding: EdgeInsets.fromLTRB(side, 10, side, 120),
                  sliver: SliverToBoxAdapter(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        // 标题栏只保留统一搜索，其余入口由底部导航承担，避免重复。
                        Row(
                          children: <Widget>[
                            Expanded(
                              child: Text(
                                'MingYp 工具箱',
                                style: Theme.of(context).textTheme.titleLarge?.copyWith(
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                            GlassIconButton(
                              icon: Icons.search,
                              tooltip: '统一搜索笔记与资料',
                              onPressed: () => Navigator.of(context).push<void>(
                                MaterialPageRoute<void>(
                                  builder: (_) => const GlobalSearchPage(),
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 18),
                        // 问候语：按当前时段变化，名字跟随桌面名称设置。
                        Text(
                          '${_greeting(DateTime.now())}，$name',
                          style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const SizedBox(height: 14),
                        // 设置读取失败：工具仍可打开，但要说明设置没保存成功、
                        // 且不会覆盖原数据；未成功加载时给重试。
                        if (settings.error != null) ...<Widget>[
                          GlassPanel(
                            borderRadius: 20,
                            padding: const EdgeInsets.all(12),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: <Widget>[
                                Text(settings.error!),
                                const Text('工具仍可打开，未成功保存的设置不会覆盖原数据。'),
                                // 设置未载入时开放明确重试，不能用临时默认值覆盖真实偏好。
                                if (!settings.loaded)
                                  TextButton(
                                    onPressed: settings.initialize,
                                    child: const Text('重试加载设置'),
                                  ),
                              ],
                            ),
                          ),
                          const SizedBox(height: 14),
                        ],
                        // 按用户自定义的顺序与显隐渲染各模块，模块之间统一留 18 间距。
                        for (int index = 0; index < sections.length; index++) ...<Widget>[
                          if (index > 0) const SizedBox(height: 18),
                          sections[index],
                        ],
                        // 全部模块都隐藏时给一句提示，避免首页看起来像坏掉。
                        if (sections.isEmpty)
                          Text(
                            '首页模块已全部隐藏，可在「我的 → 首页自定义」里重新打开。',
                            style: Theme.of(context).textTheme.bodySmall?.copyWith(
                              color: palette.textSecondary,
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ],
            );
          },
        ),
      );
    },
  );

  /// 首页「快捷操作」区块：标题、自选入口与快捷动作胶囊；未选择时给出提示。
  Widget _buildShortcutsSection(
    BuildContext context,
    ToolboxPreferences preferences,
    LiquidGlassPalette palette,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: <Widget>[
            const AppSectionTitle('快捷操作'),
            TextButton.icon(
              onPressed: settings.loaded && !settings.busy
                  ? () => _editShortcuts(context)
                  : null,
              icon: const Icon(Icons.edit_outlined, size: 18),
              label: const Text('自选'),
            ),
          ],
        ),
        const SizedBox(height: 4),
        if (preferences.shortcuts.isEmpty)
          // 用户打开快捷区但还没选动作时给出引导，不显示空白区块。
          Text(
            '还没有快捷操作，点右上角「自选」挑几个常用动作。',
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
              color: palette.textSecondary,
            ),
          )
        else
          // 按保存顺序展示动作，点击直接进入目标操作而非仅打开工具首页。
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: <Widget>[
              for (final String id in preferences.shortcuts)
                ActionChip(
                  avatar: Icon(
                    toolboxShortcutIcon(id),
                    size: 18,
                    color: palette.accent,
                  ),
                  label: Text(homeShortcutForId(id)!.label),
                  backgroundColor: palette.glassSolid,
                  side: BorderSide(color: palette.rimInner),
                  onPressed: () => openToolboxShortcut(
                    context,
                    homeShortcutForId(id)!,
                  ),
                ),
            ],
          ),
      ],
    );
  }

  /// 首页「常用工具」区块：标题、全部工具入口与按偏好展示的工具宫格/卡片。
  Widget _buildCommonToolsSection(
    BuildContext context,
    List<ToolboxTool> ordered,
    ToolboxPreferences preferences,
  ) {
    // 默认跟随工具顺序取前 6 个；自选后按选择过滤，显示顺序仍跟随工具顺序。
    final List<ToolboxTool> shown;
    if (preferences.commonToolsDefault) {
      shown = ordered.take(_commonToolCount).toList();
    } else {
      final Set<String> picked = preferences.commonTools.toSet();
      shown = ordered
          .where((ToolboxTool tool) => picked.contains(tool.id))
          .toList();
    }
    final LiquidGlassPalette palette = LiquidGlassPalette.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        // 标题行右侧「全部工具」切到工具 Tab 看完整列表与排序。
        Row(
          children: <Widget>[
            const Expanded(child: AppSectionTitle('常用工具')),
            TextButton(
              onPressed: onOpenTools,
              child: const Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Text('全部工具'),
                  Icon(Icons.chevron_right, size: 18),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        if (shown.isEmpty)
          // 用户把所有常用工具都取消时给出去设置里挑选的引导。
          Text(
            '还没有选择常用工具，可在「我的 → 首页自定义」里挑选。',
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
              color: palette.textSecondary,
            ),
          )
        else
          ToolboxToolRows(
            columns: preferences.homeToolColumns,
            gap: 10,
            tools: shown,
            builder: (ToolboxTool tool) =>
                preferences.homeToolStyle == ToolboxHomeToolStyle.grid
                ? ToolboxToolTile(
                    tool: tool,
                    onOpen: () => openToolboxTool(context, tool),
                  )
                : ToolboxToolCard(
                    tool: tool,
                    onOpen: () => openToolboxTool(context, tool),
                  ),
          ),
      ],
    );
  }
}
// #endregion

// #region 智能助手主卡
/// 首页主推的「MingYp 智能助手」玻璃大卡：标题、副标题、装饰光球与「开始对话」按钮。
///
/// 本阶段只负责切到对话 Tab，不包含任何模型请求或对话状态。
class _AssistantHeroCard extends StatelessWidget {
  /// 构造：传入点击「开始对话」后的切 Tab 回调。
  const _AssistantHeroCard({required this.onOpenChat});

  /// 点击「开始对话」时触发。
  final VoidCallback onOpenChat;

  /// 构建玻璃卡、右侧蓝紫渐变光球与左侧文字按钮。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final LiquidGlassPalette palette = LiquidGlassPalette.of(context);
    return GlassPanel(
      blur: true,
      borderRadius: 28,
      padding: const EdgeInsets.fromLTRB(20, 22, 20, 18),
      child: Stack(
        children: <Widget>[
          // 装饰光球：放在右上角并被面板圆角裁切，只做氛围不接收点击。
          Positioned(
            right: -42,
            top: -36,
            child: IgnorePointer(
              child: Container(
                width: 196,
                height: 196,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  gradient: RadialGradient(
                    colors: <Color>[
                      Color(0xCC9DB4FF),
                      Color(0xCC8C6CF2),
                      Color(0x33B79CFF),
                    ],
                    stops: const <double>[0, 0.55, 1],
                  ),
                ),
              ),
            ),
          ),
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                'MingYp 智能助手',
                style: theme.textTheme.titleLarge?.copyWith(
                  fontSize: 24,
                  fontWeight: FontWeight.w800,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                '整理信息、记录灵感、规划时间',
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: palette.textSecondary,
                  fontWeight: FontWeight.w500,
                ),
              ),
              const SizedBox(height: 22),
              // 按钮靠右，与装饰光球同侧，对应设计稿的位置关系。
              Align(
                alignment: Alignment.centerRight,
                child: GlassPillButton(
                  label: '开始对话',
                  icon: Icons.auto_awesome,
                  onTap: onOpenChat,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
// #endregion

// #region 快捷动作选择弹窗
// 快捷动作多选弹窗；最多三项，确认前只改本地草稿。
class _ShortcutPicker extends StatefulWidget {
  // 传入已保存的动作 ID，作为初始选择。
  const _ShortcutPicker({required this.initial});

  // 当前已保存的选择。
  final List<String> initial;

  // 创建选择状态。
  @override
  State<_ShortcutPicker> createState() => _ShortcutPickerState();
}

// 快捷动作选择状态：按保存顺序维护最多三项草稿，取消不写回偏好。
class _ShortcutPickerState extends State<_ShortcutPicker> {
  // 选中顺序即首页展示顺序，用户可调整。
  late final List<String> _selected = List<String>.of(widget.initial);
  List<HomeShortcut> _choices = homeShortcuts;
  bool _loading = true;
  String? _error;

  /// 用户主动打开选择器才读取动态目标，不让普通首页构建触发跨模块查询。
  @override
  void initState() {
    super.initState();
    unawaited(_loadChoices());
  }

  /// 完整读出可选目标后才开放确认，失败不按空目录抹掉原有快捷项。
  Future<void> _loadChoices() async {
    try {
      final choices = await loadHomeActionChoices();
      // 组件已退出时不发布旧结果。
      if (!mounted) return;
      // 候选身份与读取状态同时发布，选择器不混用前后两次模块快照。
      setState(() {
        _choices = choices;
        _loading = false;
        _error = null;
      });
    } catch (_) {
      // 保留原选区，用户可重试或取消，不用默认目录覆盖动态身份。
      if (mounted) {
        // 候选读取失败保留已选身份，明确要求重试而不清空用户配置。
        setState(() {
          _loading = false;
          _error = '快捷目标读取失败，请重试或取消';
        });
      }
    }
  }

  // 切换动作：已选则移除，未选且未达上限则加入末尾。
  void _toggle(HomeShortcut item) {
    setState(() {
      // 重复点击只移除，不会产生同一动作的快捷区副本。
      if (_selected.contains(item.id)) {
        _selected.remove(item.id);
      } else if (_selected.length < maxHomeShortcuts) {
        _selected.add(item.id);
      }
    });
  }

  // 选择弹窗布局。
  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('自选首页快捷操作'),
    content: SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          // 每次最多三项，避免快捷区盖住工具入口。
          Text('最多选 $maxHomeShortcuts 项，点击后直接进入操作。'),
          // 读取候选时显示进度，避免用户把尚未加载的条目误认作已删除。
          if (_loading) const LinearProgressIndicator(),
          // 错误入口可主动重试，取消选择器仍不写首页偏好。
          if (_error != null)
            TextButton(onPressed: _loadChoices, child: Text(_error!)),
          // 原快捷目标删除后仍展示可取消项，不能无提示自动替换用户选择。
          for (final HomeShortcut item in [
            ..._choices,
            // 源对象已删的已选项仍可辨认和移除，不偷偷改选另一个同名目标。
            for (final id in _selected.where(
              (id) => !_choices.any((choice) => choice.id == id),
            ))
              homeShortcutForId(id)!,
          ])
            CheckboxListTile(
              value: _selected.contains(item.id),
              // 超过上限时只允许取消已选项，不让用户默默替换已有选择。
              onChanged:
                  !_loading &&
                      _error == null &&
                      (_selected.contains(item.id) ||
                          _selected.length < maxHomeShortcuts)
                  ? (_) => _toggle(item)
                  : null,
              title: Text(item.label),
              subtitle: Text(item.description),
            ),
        ],
      ),
    ),
    actions: <Widget>[
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(
        // 返回当前顺序，控制器会归一化后再保存。
        onPressed: _loading || _error != null
            ? null
            : () => Navigator.pop(context, List<String>.of(_selected)),
        child: const Text('保存'),
      ),
    ],
  );
}
// #endregion

// #region 首页并排赞赏码与好友码
/// 首页两张并排展示的玻璃码卡：左为微信赞赏码、右为微信好友码，下方为感谢副句；点击任意图可放大保存。
class _SupportQrRow extends StatelessWidget {
  const _SupportQrRow();

  /// 构建等宽一排的两张玻璃码卡与下方副句。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme colors = theme.colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: const <Widget>[
            Expanded(
              child: _SupportQrItem(
                assetPath: 'assets/support/reward_qr.png',
                label: '微信赞赏码',
                fileName: 'MingYp_微信赞赏码',
              ),
            ),
            SizedBox(width: 12),
            Expanded(
              child: _SupportQrItem(
                assetPath: 'assets/support/wechat_friend_qr.png',
                label: '好友二维码',
                fileName: 'MingYp_好友二维码',
              ),
            ),
          ],
        ),
        const SizedBox(height: 10),
        // 优化后的副句：既表达感谢打赏的心意，也自然衔接右边加好友二维码。
        Text(
          '感谢大哥大姐厚爱，每一分打赏都是心意；投缘的话，右边扫码交个朋友～',
          textAlign: TextAlign.center,
          style: theme.textTheme.bodyMedium?.copyWith(
            color: colors.onSurfaceVariant,
            fontWeight: FontWeight.w500,
            height: 1.4,
          ),
        ),
      ],
    );
  }
}

/// 单张二维码玻璃卡：顶部标签与放大提示，下方白底圆角内按原比例完整显示二维码（不裁切，保证扫码识别）。
class _SupportQrItem extends StatelessWidget {
  const _SupportQrItem({
    required this.assetPath,
    required this.label,
    required this.fileName,
  });

  /// 应用内置资源路径。
  final String assetPath;

  /// 卡片顶部小标签与预览页标题。
  final String label;

  /// 保存到相册时使用的默认文件名（不含扩展名）。
  final String fileName;

  /// 构建可点击的玻璃码卡。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final LiquidGlassPalette palette = LiquidGlassPalette.of(context);
    return GlassPanel(
      borderRadius: 24,
      padding: const EdgeInsets.all(12),
      onTap: () => Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => _QrPreviewPage(
            assetPath: assetPath,
            title: label,
            fileName: fileName,
          ),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          // 顶部一行：左侧码名称、右侧放大镜提示可点开预览。
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              Icon(Icons.zoom_in, size: 16, color: palette.textSecondary),
            ],
          ),
          const SizedBox(height: 8),
          // 二维码保持白底与原始比例，避免透明玻璃底影响扫码识别。
          AspectRatio(
            aspectRatio: 1,
            child: Container(
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(14),
              ),
              clipBehavior: Clip.antiAlias,
              child: Padding(
                padding: const EdgeInsets.all(6),
                child: Image.asset(assetPath, fit: BoxFit.contain),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 图片放大预览页：支持双指捏合缩放与拖动，底部提供「保存图片到相册」按钮（保存原图无压缩转码）。
class _QrPreviewPage extends StatefulWidget {
  const _QrPreviewPage({
    required this.assetPath,
    required this.title,
    required this.fileName,
  });

  /// 图片内置资源路径。
  final String assetPath;

  /// 页面标题。
  final String title;

  /// 保存到相册的文件名前缀。
  final String fileName;

  /// 创建预览页状态。
  @override
  State<_QrPreviewPage> createState() => _QrPreviewPageState();
}

class _QrPreviewPageState extends State<_QrPreviewPage> {
  // 保存通道：对应原生 ImageSavePlugin。
  static const MethodChannel _channel = MethodChannel('com.love.mingyp/image_save');

  /// 是否正在写入相册，防止重复连点生成多份副本。
  bool _saving = false;

  /// 把原图 PNG 写入相册并弹出结果提示。
  Future<void> _saveToGallery() async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      final Map<dynamic, dynamic>? reply = await _channel
          .invokeMethod<Map<dynamic, dynamic>?>(
        'saveAssetToGallery',
        <String, Object?>{
          'asset': widget.assetPath,
          'fileName': widget.fileName,
        },
      );
      final String location = (reply?['message'] as String?) ?? '相册';
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已保存到$location')),
      );
    } on PlatformException catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(e.message ?? '保存失败，请稍后重试')),
      );
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  /// 构建全屏暗色预览、InteractiveViewer 缩放画布与保存栏。
  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFF121212),
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: Text(widget.title),
      ),
      body: Column(
        children: <Widget>[
          Expanded(
            child: InteractiveViewer(
              minScale: 1,
              maxScale: 5,
              child: Center(
                child: Image.asset(widget.assetPath, fit: BoxFit.contain),
              ),
            ),
          ),
          SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(20, 8, 20, 14),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  const Text(
                    '双指捏合放大缩小 · 也可在微信里长按二维码识别',
                    style: TextStyle(color: Colors.white60, fontSize: 12),
                  ),
                  const SizedBox(height: 10),
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton.icon(
                      style: FilledButton.styleFrom(
                        backgroundColor: const Color(0xFF31C27C),
                        foregroundColor: Colors.white,
                        padding: const EdgeInsets.symmetric(vertical: 12),
                      ),
                      onPressed: _saving ? null : _saveToGallery,
                      icon: _saving
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: Colors.white,
                              ),
                            )
                          : const Icon(Icons.save_alt_rounded, size: 20),
                      label: Text(_saving ? '正在保存…' : '保存图片到相册'),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
// #endregion
