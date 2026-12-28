// ─────────────────────────────────────────────────────────────
// 文件：lib/pages/profile_page.dart
// 职责：「我的」Tab：液态玻璃风格下承载原有工具箱设置内容（外观、工具页布局、工具顺序、
//       桌面图标与名称、数据与备份管理、完整本地备份与恢复、提醒与听书状态等）。
// 对外入口：ProfilePage，由 app_shell.dart 注入壳层 ToolboxController。
// 取舍：不新增账号/云同步等新业务，只把现有设置页嵌进 Tab；
//       通过局部 Theme 覆盖把设置页卡片换成半透明玻璃底，不改设置页内部逻辑。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import '../theme/liquid_glass.dart';
import '../toolbox/toolbox_controller.dart';
import '../toolbox/toolbox_settings_page.dart';

/// 我的 Tab：标题 + 嵌入的原有设置页内容。
class ProfilePage extends StatelessWidget {
  /// 构造：注入根应用持有的设置控制器。
  const ProfilePage({super.key, required this.settings});

  /// 壳层设置控制器，设置页与壳层共用同一份偏好。
  final ToolboxController settings;

  /// 构建标题与局部玻璃化后的设置页内容。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final LiquidGlassPalette palette = LiquidGlassPalette.of(context);
    // 局部主题覆盖：设置页里的 Card / Divider 换成半透明玻璃样式，其余组件保持不变。
    final ThemeData glassTheme = theme.copyWith(
      scaffoldBackgroundColor: Colors.transparent,
      cardTheme: CardThemeData(
        color: palette.glassSolid,
        surfaceTintColor: Colors.transparent,
        shadowColor: Colors.transparent,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
          side: BorderSide(color: palette.rimInner),
        ),
      ),
      dividerTheme: DividerThemeData(
        color: palette.rimInner.withValues(alpha: 0.6),
      ),
    );
    return SafeArea(
      bottom: false,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          // 标题与其它 Tab 保持同一字号字重。
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 2),
            child: Text(
              '我的',
              style: theme.textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w700),
            ),
          ),
          Expanded(
            child: Theme(
              data: glassTheme,
              // 嵌入模式不画 AppBar，底部额外留白避免最后一项被悬浮导航遮住。
              child: ToolboxSettingsPage(
                controller: settings,
                embedded: true,
                bottomInset: 120,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
