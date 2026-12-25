// ─────────────────────────────────────────────────────────────
// 职责：平级工具的自适应入口（单列列表／两列卡片／三列宫格，可随时切换）
//       与壳设置入口。
// 对外入口：HomePage，由 app.dart 注入壳层 ToolboxController。
// 取舍：首页只负责导航与壳设置入口，不直接访问业务库；
//       宽屏多列，小屏和大字按内容自然增高并滚动。
//       签到跳网站继续回调注入，模块之间仍不互相 import。
//       入口高度随文字内容自然撑开而不是写死：大字模式下标签和说明都不会被截断或溢出。
//       各工具的图标各用一种淡色，只在首页区分入口；各功能内部不沿用这些颜色。
//       分区标题和工具图标块用 theme/app_widgets.dart 里的共用件，与设置页同一套层级。
// ─────────────────────────────────────────────────────────────

import 'dart:math' as math;
import 'dart:async';

import 'home_action_page.dart';
import 'global_search_page.dart';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../features/browser/browser_page.dart';
import '../features/calc/calc_page.dart';
import '../features/checkin/checkin_page.dart';
import '../features/ebook/ebook_page.dart';
import '../features/ledger/ledger_page.dart';
import '../features/leisure/leisure_page.dart';
import '../features/music/music_page.dart';
import '../features/notes/notes_page.dart';
import '../features/timer/timer_page.dart';
import '../platform/cold_entry_probe.dart';
import '../theme/app_widgets.dart';
import '../toolbox/toolbox_controller.dart';
import '../toolbox/toolbox_domain.dart';
import '../toolbox/home_shortcut_domain.dart';
import '../toolbox/toolbox_settings_page.dart';

// #region 页面构造
// 实际页面只在首页集中分发，纯入口描述不含 Widget 或各模块状态。
class _FeatureEntry {
  const _FeatureEntry(this.page);
  final WidgetBuilder page;
}

final Map<String, _FeatureEntry> _features = <String, _FeatureEntry>{
  'notes': _FeatureEntry((_) => const NotesPage()),
  'ebook': _FeatureEntry((_) => const EbookPage()),
  // 从首页打开才先看日历，系统通知的命名路由仍用计时页原有默认落点。
  'timer': _FeatureEntry(
    (_) => const TimerPage(initialTab: TimeToolTab.calendar),
  ),
  'checkin': _FeatureEntry(
    (BuildContext context) => CheckinPage(
      onOpenSite: (String url) {
        // 网页跳转仍在组合层实现，顺便给根导航可识别的工具身份。
        Navigator.of(context).push(
          MaterialPageRoute<void>(
            settings: const RouteSettings(name: '/tool/browser'),
            builder: (_) => BrowserPage(initialUrl: url),
          ),
        );
      },
    ),
  ),
  'browser': _FeatureEntry((_) => const BrowserPage()),
  'ledger': _FeatureEntry((_) => const LedgerPage()),
  // 计算与音乐各自独立页面、独立存储，首页只做分发。
  'calc': _FeatureEntry((_) => const CalcPage()),
  // 音乐同样独立存储；播放服务在离开页面后仍由原生前台服务继续。
  'music': _FeatureEntry((_) => const MusicPage()),
  // 休闲聚合内置小游戏与本地 HTML 游戏；HTML 副本存储仍复用上网模块。
  'leisure': _FeatureEntry((_) => const LeisurePage()),
};

// 三种布局各配一个图标：标题栏按钮显示当前布局，菜单里三项用同一套图标，便于互相对应。
const Map<ToolboxLayout, IconData> _layoutIcons = <ToolboxLayout, IconData>{
  ToolboxLayout.list: Icons.view_agenda_outlined,
  ToolboxLayout.cards: Icons.grid_view_outlined,
  ToolboxLayout.grid: Icons.apps_outlined,
};
// #endregion

// #region 首页
/// 首页展示工具入口与壳设置，不直接读写任何业务数据库。
class HomePage extends StatelessWidget {
  /// 共用根应用控制器，设置页排序后返回首页立即使用同一已提交快照。
  const HomePage({super.key, required this.settings});

  /// 生命周期归根应用，不在首页打开/关闭时重置最近入口或主题。
  final ToolboxController settings;

  /// 打开某个工具入口页。
  ///
  /// 除了导航还做两件事：
  /// - 在诊断模式下打一个点，用来测量「从首页点击到工具页出现」的启动耗时；
  /// - 给路由设一个稳定的名字（`/tool/<id>`），让根导航能识别当前页面。
  void _open(BuildContext context, ToolboxTool tool) {
    // 仅诊断包记录固定工具 ID；必须从用户实际触发的入口开始计时。
    ColdEntryProbe.mark('tap.${tool.id}');
    final _FeatureEntry entry = _features[tool.id]!;
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        // 悬浮旧 /timer 身份保留；其他稳定路由供根导航识别当前页，不读取内容。
        settings: RouteSettings(
          name: tool.id == 'timer' ? '/timer' : '/tool/${tool.id}',
        ),
        builder: entry.page,
      ),
    );
  }

  /// 按动作身份直接构造目标页面；只有用户选中的快捷动作才会走到这里。
  Widget _shortcutPage(HomeShortcut shortcut) => switch (shortcut.id) {
    // 新建笔记快捷项进入原表单，输入确认前不保存空笔记。
    'note.new' => const NotesPage(openNewOnReady: true),
    // 记支出快捷项进入原支出编辑器，金额和账户仍需用户确认。
    'ledger.expense' => const LedgerPage(openExpenseOnReady: true),
    // 五分钟快捷项仅预填时长，实际开始继续由原按钮确认。
    'timer.5' => const TimerPage(
      initialTab: TimeToolTab.countdown,
      initialCountdownSeconds: 300,
    ),
    // 十分钟快捷项沿用同一预填规则，不在首页点击时静默启动后台计时。
    'timer.10' => const TimerPage(
      initialTab: TimeToolTab.countdown,
      initialCountdownSeconds: 600,
    ),
    // 二十五分钟快捷项保持可修改表单，用户最终确认后才创建活动记录。
    'timer.25' => const TimerPage(
      initialTab: TimeToolTab.countdown,
      initialCountdownSeconds: 1500,
    ),
    // 目录外的旧存档 ID 不构造页面，避免把用户带到错误工具。
    _ =>
      homeShortcutForId(shortcut.id) == null
          ? const SizedBox.shrink()
          : HomeActionPage(actionId: shortcut.id),
  };

  // 快捷动作沿用工具路由身份，冷启动统计保持同一口径。
  void _openShortcut(BuildContext context, HomeShortcut shortcut) {
    // 解析出的页面为空说明存档里有未知动作，直接忽略而不压入空白路由。
    final Widget page = _shortcutPage(shortcut);
    if (page is SizedBox) return;
    ColdEntryProbe.mark('shortcut.${shortcut.id}');
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        settings: RouteSettings(name: '/tool/${shortcut.toolId}'),
        builder: (_) => page,
      ),
    );
  }

  // 每个动作用固定图标常量，避免从动态列表取值破坏 const 构造。
  IconData _shortcutIcon(String id) => switch (id) {
    'note.new' => Icons.edit_note,
    'ledger.expense' => Icons.payments_outlined,
    _ => Icons.timer_outlined,
  };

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

  // 布局切换直接放在首页标题栏：比较三种排列时不必来回进出设置页，两处改的是同一个设置。
  Widget _layoutMenu(BuildContext context, ToolboxPreferences preferences) {
    final ColorScheme colors = Theme.of(context).colorScheme;
    final ToolboxLayout current = preferences.layout;
    return PopupMenuButton<ToolboxLayout>(
      tooltip: '切换首页布局，当前是${current.label}',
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
                  color: layout == current
                      ? colors.primary
                      : colors.onSurfaceVariant,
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

  /// 首页布局：标题栏（布局切换与设置入口）+ 快捷操作 + 全部工具。
  ///
  /// 用 AnimatedBuilder 监听设置控制器：排序或布局变化时自动重建，
  /// 首页自己不需要复制任何偏好状态。
  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: settings,
    builder: (BuildContext context, Widget? child) {
      final Map<String, ToolboxTool> tools = <String, ToolboxTool>{
        // 按工具稳定ID建立映射，首页排序不会依赖列表下标。
        for (final ToolboxTool tool in toolboxTools) tool.id: tool,
      };
      final ToolboxPreferences preferences = settings.preferences;
      final List<ToolboxTool> ordered = <ToolboxTool>[
        // 按归一化偏好顺序取工具，展示顺序不改变工具身份与入口。
        for (final String id in preferences.order) tools[id]!,
      ];
      return Scaffold(
        appBar: AppBar(
          title: const Text('MingYp 工具箱'),
          actions: <Widget>[
            // 明确点击统一搜索才构建跨模块组合页，首页本身仍不查业务内容。
            IconButton(
              tooltip: '统一搜索笔记与资料',
              icon: const Icon(Icons.search),
              onPressed: () => Navigator.of(context).push<void>(
                MaterialPageRoute(builder: (_) => const GlobalSearchPage()),
              ),
            ),
            _layoutMenu(context, preferences),
            // 未选择快捷动作时也需要一个入口，不然用户无法发现自选能力。
            IconButton(
              tooltip: '自选首页快捷操作',
              onPressed: settings.loaded && !settings.busy
                  ? () => _editShortcuts(context)
                  : null,
              icon: const Icon(Icons.auto_awesome_outlined),
            ),
            IconButton(
              tooltip: '工具箱设置与入口排序',
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => ToolboxSettingsPage(controller: settings),
                ),
              ),
              icon: const Icon(Icons.settings_outlined),
            ),
          ],
        ),
        body: SafeArea(
          child: LayoutBuilder(
            builder: (BuildContext context, BoxConstraints constraints) {
              // 列表在大屏上不铺满整行，否则图标和名称离得太远；卡片和宫格用更宽的幅面多排几列。
              final double width = math.min(
                constraints.maxWidth,
                switch (preferences.layout) {
                  // 三种布局各有最大宽度：列表最窄、卡片最宽、宫格居中。
                  ToolboxLayout.list => 720.0,
                  // 卡片布局限制内容宽度，宽屏避免把单张卡片横向拉得过长。
                  ToolboxLayout.cards => 1100.0,
                  // 网格采用更紧凑宽度预算，仍为文字缩放留出可读空间。
                  ToolboxLayout.grid => 900.0,
                },
              );
              // 横屏/短窗口优先露出工具，避免放大后的介绍头区占满可视高度。
              final bool compactHeader = constraints.maxHeight < 500;
              final double side = math.max(
                16,
                // 居中留白：内容窄于屏幕时把左右边距撑开，内容始终居中。
                (constraints.maxWidth - width) / 2 + 16,
              );
              // 内容宽 = 内容区宽 − 两侧各 16 的内边距。
              final double contentWidth = width - 32;
              final TextScaler scaler = MediaQuery.textScalerOf(context);
              return CustomScrollView(
                slivers: <Widget>[
                  SliverPadding(
                    padding: EdgeInsets.fromLTRB(side, 12, side, 0),
                    sliver: SliverToBoxAdapter(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          // 已移除「你的本地工具箱 / 八个工具，资料各自保存。」介绍文字；
                          // 原位放并排两张码图（左赞赏码、右好友码）与下方感谢副句，点击进入缩放预览并可保存相册。
                          if (!compactHeader) ...<Widget>[
                            const _SupportQrRow(),
                            const SizedBox(height: 20),
                          ],
                          // 设置读取失败：工具仍可打开，但要说明设置没保存成功、
                          // 且不会覆盖原数据；未成功加载时给重试。
                          if (settings.error != null) ...<Widget>[
                            Card(
                              margin: EdgeInsets.zero,
                              child: Padding(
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
                            ),
                            const SizedBox(height: 16),
                          ],
                          // 自选快捷动作：用户未选择时不占首屏，设置入口始终可见。
                          if (preferences.shortcuts.isNotEmpty) ...<Widget>[
                            // 标题行右侧的自选入口与顶栏入口相同，用户能就地调整。
                            Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: <Widget>[
                                const AppSectionTitle('快捷操作'),
                                TextButton.icon(
                                  onPressed: settings.loaded && !settings.busy
                                      ? () => _editShortcuts(context)
                                      : null,
                                  icon: const Icon(
                                    Icons.edit_outlined,
                                    size: 18,
                                  ),
                                  label: const Text('自选'),
                                ),
                              ],
                            ),
                            const SizedBox(height: 8),
                            // 按保存顺序展示动作，点击直接进入目标操作而非仅打开工具首页。
                            Wrap(
                              spacing: 8,
                              runSpacing: 8,
                              children: <Widget>[
                                // 仅展示用户选定的快捷身份，点击后仍由所属模块重新读取真实目标。
                                for (final String id in preferences.shortcuts)
                                  // 身份已在保存时归一化，firstWhere 不会落空。
                                  ActionChip(
                                    avatar: Icon(_shortcutIcon(id), size: 18),
                                    label: Text(homeShortcutForId(id)!.label),
                                    onPressed: () => _openShortcut(
                                      context,
                                      homeShortcutForId(id)!,
                                    ),
                                  ),
                              ],
                            ),
                            const SizedBox(height: 20),
                          ],
                          const AppSectionTitle('全部工具'),
                        ],
                      ),
                    ),
                  ),
                  SliverPadding(
                    padding: EdgeInsets.fromLTRB(side, 8, side, 32),
                    sliver: SliverToBoxAdapter(
                      child: switch (preferences.layout) {
                        // 列表布局复用同一工具顺序和打开入口，只改变呈现方式。
                        ToolboxLayout.list => _ToolList(
                          tools: ordered,
                          onOpen: (ToolboxTool tool) => _open(context, tool),
                        ),
                        // 卡片按可用宽度与字号计算列数，窄屏不压缩到难以操作。
                        ToolboxLayout.cards => _ToolRows(
                          // 大字模式减少列数：每列至少容得下缩放后的名称，才不会被挤成很多行。
                          columns:
                              ((contentWidth + 12) /
                                      (math.max(156, scaler.scale(96)) + 12))
                                  .floor()
                                  .clamp(1, 3),
                          gap: 12,
                          tools: ordered,
                          builder: (ToolboxTool tool) => _ToolCard(
                            tool: tool,
                            onOpen: () => _open(context, tool),
                          ),
                        ),
                        // 网格维持紧凑列数预算，字号放大仍按同一工具定义进入原模块。
                        ToolboxLayout.grid => _ToolRows(
                          // 宫格最少三列：名称在大字下自动换成两行也放得下，再多列反而挤。
                          columns:
                              ((contentWidth + 10) /
                                      (math.max(100, scaler.scale(76)) + 10))
                                  .floor()
                                  .clamp(3, 6),
                          gap: 10,
                          tools: ordered,
                          builder: (ToolboxTool tool) => _ToolTile(
                            tool: tool,
                            onOpen: () => _open(context, tool),
                          ),
                        ),
                      },
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      );
    },
  );
}
// #endregion

// #region 共用小部件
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
      if (mounted)
        // 候选读取失败保留已选身份，明确要求重试而不清空用户配置。
        setState(() {
          _loading = false;
          _error = '快捷目标读取失败，请重试或取消';
        });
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

// #region 首页并排赞赏码与好友码
/// 首页两张并排展示的图片卡片：左为微信赞赏码、右为微信好友码，下方为感谢副句；点击任意图可放大保存。
class _SupportQrRow extends StatelessWidget {
  const _SupportQrRow();

  /// 构建等宽一排的两张码图卡片与下方副句。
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

/// 单张二维码缩略卡：白底圆角内按原比例完整显示二维码（不裁切，保证扫码识别），右上角小放大镜提示可点大。
class _SupportQrItem extends StatelessWidget {
  const _SupportQrItem({
    required this.assetPath,
    required this.label,
    required this.fileName,
  });

  /// 应用内置资源路径。
  final String assetPath;

  /// 图片下方小标签与预览页标题。
  final String label;

  /// 保存到相册时使用的默认文件名（不含扩展名）。
  final String fileName;

  /// 构建白底方形卡片与标签。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return InkWell(
      onTap: () => Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => _QrPreviewPage(
            assetPath: assetPath,
            title: label,
            fileName: fileName,
          ),
        ),
      ),
      borderRadius: BorderRadius.circular(12),
      child: Column(
        children: <Widget>[
          AspectRatio(
            aspectRatio: 1,
            child: Container(
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(
                  color: theme.colorScheme.outlineVariant.withValues(alpha: 0.6),
                ),
              ),
              clipBehavior: Clip.antiAlias,
              child: Stack(
                fit: StackFit.expand,
                children: <Widget>[
                  Padding(
                    padding: const EdgeInsets.all(4),
                    child: Image.asset(assetPath, fit: BoxFit.contain),
                  ),
                  Positioned(
                    right: 6,
                    top: 6,
                    child: Container(
                      padding: const EdgeInsets.all(3),
                      decoration: BoxDecoration(
                        color: Colors.black26,
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: const Icon(Icons.zoom_in, size: 14, color: Colors.white),
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 6),
          Text(
            label,
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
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

// 把入口按列数排成一行行。每行用固有高度等高对齐，高度跟着内容走，不靠公式估算文字占几行。
class _ToolRows extends StatelessWidget {
  const _ToolRows({
    required this.columns,
    required this.gap,
    required this.tools,
    required this.builder,
  });
  final int columns;

  // 列间距和行间距用同一个值，宫格略窄、卡片略宽。
  final double gap;
  final List<ToolboxTool> tools;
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
// 全部入口装在同一张卡片里，行间用缩进的细线分隔：整块是白面，看起来比一张张卡片更整。
class _ToolList extends StatelessWidget {
  const _ToolList({required this.tools, required this.onOpen});
  final List<ToolboxTool> tools;
  final ValueChanged<ToolboxTool> onOpen;

  /// 单列列表：全部入口装在同一张卡片里，行间用缩进细线分隔。
  ///
  /// 缩进让分隔线不穿过图标列，视线顺着文字往下走；
  /// 分成一张张大卡片反而显得零碎。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme colors = theme.colorScheme;
    return Card(
      margin: EdgeInsets.zero,
      clipBehavior: Clip.antiAlias,
      child: Column(
        children: <Widget>[
          for (int index = 0; index < tools.length; index++) ...<Widget>[
            // 分隔线从名称的位置起画，不穿过图标列，视线顺着文字往下走。
            if (index > 0) const Divider(height: 1, indent: 74, endIndent: 16),
            // 单行入口：整行可点，右端箭头提示「点进去」。
            InkWell(
              onTap: () => onOpen(tools[index]),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 12,
                ),
                child: Row(
                  children: <Widget>[
                    // 左侧图标块：与设置页用同一个图标，方便对应。
                    AppToolIcon(toolId: tools[index].id),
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
// 两列卡片：图标在上，名称和说明在下；说明放不下时自然换行。
class _ToolCard extends StatelessWidget {
  const _ToolCard({required this.tool, required this.onOpen});
  final ToolboxTool tool;
  final VoidCallback onOpen;

  /// 两列卡片：图标在上，名称与说明在下，说明放不下时自然换行。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Card(
      margin: EdgeInsets.zero,
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onOpen,
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              AppToolIcon(toolId: tool.id),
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
        ),
      ),
    );
  }
}

// 三列宫格：只放图标和名称，内容垂直居中，同一行的高度由最高的那格决定。
class _ToolTile extends StatelessWidget {
  const _ToolTile({required this.tool, required this.onOpen});
  final ToolboxTool tool;
  final VoidCallback onOpen;

  /// 三列宫格：只放图标和名称，内容垂直居中，布局最紧凑。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Card(
      margin: EdgeInsets.zero,
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onOpen,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 16),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: <Widget>[
              AppToolIcon(toolId: tool.id),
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
        ),
      ),
    );
  }
}
// #endregion
