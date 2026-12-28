// ─────────────────────────────────────────────────────────────
// 文件：lib/pages/app_shell.dart
// 职责：应用主壳：液态玻璃渐变背景 + 四个 Tab（首页 / 工具 / 对话 / 我的）+ 底部悬浮胶囊导航栏，
//       并处理 Tab 切换、状态保活与非首页 Tab 的系统返回。
// 对外入口：AppShell，由 app.dart 注入根应用持有的 ToolboxController。
// 取舍：四个 Tab 用 IndexedStack 保活，切走再回来不丢滚动位置与后续对话状态；
//       工具页仍由根 Navigator 全屏压栈（盖住底栏），通知/悬浮窗/分享跳转无需改造；
//       非首页 Tab 按系统返回先回首页 Tab，再按一次才退出应用。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../theme/liquid_glass.dart';
import '../toolbox/toolbox_controller.dart';
import '../toolbox/toolbox_domain.dart';
import 'chat_placeholder_page.dart';
import 'home_page.dart';
import 'profile_page.dart';
import 'tools_page.dart';

/// 四 Tab 主壳。
class AppShell extends StatefulWidget {
  /// 构造：注入根应用持有的壳设置控制器。
  const AppShell({super.key, required this.settings});

  /// 壳层设置控制器，首页、工具与我的三个 Tab 共用同一份快照。
  final ToolboxController settings;

  /// 创建主壳状态。
  @override
  State<AppShell> createState() => _AppShellState();
}

/// 主壳状态：只保存当前 Tab 下标，业务状态归各 Tab 自己管理。
class _AppShellState extends State<AppShell> {
  // 底部导航四项：顺序固定为 首页、工具、对话、我的，与设计稿一致。
  static const List<GlassNavItem> _navItems = <GlassNavItem>[
    GlassNavItem(
      icon: Icons.home_outlined,
      selectedIcon: Icons.home_rounded,
      label: '首页',
    ),
    GlassNavItem(
      icon: Icons.grid_view_outlined,
      selectedIcon: Icons.grid_view_rounded,
      label: '工具',
    ),
    GlassNavItem(
      icon: Icons.chat_bubble_outline_rounded,
      selectedIcon: Icons.chat_bubble_rounded,
      label: '对话',
    ),
    GlassNavItem(
      icon: Icons.person_outline_rounded,
      selectedIcon: Icons.person_rounded,
      label: '我的',
    ),
  ];

  // 当前选中的 Tab 下标：0 首页、1 工具、2 对话、3 我的。
  int _index = 0;

  /// 切换 Tab；点当前项不触发重建。
  void _select(int index) {
    if (index == _index) return;
    setState(() => _index = index);
  }

  /// 构建渐变背景、保活的四 Tab 内容与底部悬浮胶囊导航。
  @override
  Widget build(BuildContext context) {
    final bool dark = Theme.of(context).brightness == Brightness.dark;
    return AnnotatedRegion<SystemUiOverlayStyle>(
      // 背景浅/深变化时同步状态栏与系统导航栏图标亮度，透明底色让渐变铺满全屏。
      value: (dark ? SystemUiOverlayStyle.light : SystemUiOverlayStyle.dark).copyWith(
        statusBarColor: Colors.transparent,
        systemNavigationBarColor: Colors.transparent,
        systemNavigationBarIconBrightness: dark ? Brightness.light : Brightness.dark,
      ),
      child: PopScope(
        // 只有首页 Tab 才允许系统返回直接退出应用。
        canPop: _index == 0,
        onPopInvokedWithResult: (bool didPop, Object? result) {
          // 其它 Tab 按返回先回到首页 Tab，而不是直接退出。
          if (!didPop && _index != 0) setState(() => _index = 0);
        },
        child: Scaffold(
          backgroundColor: Colors.transparent,
          // 内容延伸到悬浮导航栏后方，由各 Tab 自己留出底部空白。
          extendBody: true,
          body: AnimatedBuilder(
            animation: widget.settings,
            builder: (BuildContext context, Widget? child) {
              // 把 HDR 玻璃高光设置传给子树里的玻璃面板与底栏透镜。
              final ToolboxPreferences prefs = widget.settings.preferences;
              return LiquidGlassHdr(
                spec: GlassHdrSpec(
                  enabled: prefs.hdrHighlightsEnabled,
                  dockBrightness: prefs.hdrDockBrightness,
                  cardBrightness: prefs.hdrCardBrightness,
                  lensTransparency: prefs.dockLensTransparency,
                ),
                child: child!,
              );
            },
            child: GlassBackground(
              child: IndexedStack(
                index: _index,
                children: <Widget>[
                  HomePage(
                    settings: widget.settings,
                    onOpenChat: () => _select(2),
                    onOpenTools: () => _select(1),
                  ),
                  ToolsPage(settings: widget.settings),
                  const ChatPlaceholderPage(),
                  ProfilePage(settings: widget.settings),
                ],
              ),
            ),
          ),
          bottomNavigationBar: SafeArea(
            top: false,
            // 底部最小留白 10，避开手势条同时保持胶囊悬浮感。
            minimum: const EdgeInsets.only(bottom: 10),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 18),
              child: GlassPillNavBar(
                items: _navItems,
                selectedIndex: _index,
                onSelected: _select,
              ),
            ),
          ),
        ),
      ),
    );
  }
}
