// ─────────────────────────────────────────────────────────────
// 文件：lib/pages/tool_switcher.dart
// 职责：工具间直接切换弹层：从当前工具直接压入另一个工具的根页面，返回时回到原工具且原状态保留。
// 对外入口：showToolSwitcher。
// 取舍：只负责导航与展示；各工具页面仍由各自模块构造，不共享状态、不复制数据。
//       用「压入新路由」而非替换根页面，这样返回能回到切换前的页面与滚动位置。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import '../features/browser/browser_page.dart';
import '../features/calc/calc_page.dart';
import '../features/checkin/checkin_page.dart';
import '../features/ebook/ebook_page.dart';
import '../features/ledger/ledger_page.dart';
import '../features/leisure/leisure_page.dart';
import '../features/music/music_page.dart';
import '../features/notes/notes_page.dart';
import '../features/timer/timer_page.dart';
import '../theme/app_theme.dart';
import '../theme/app_widgets.dart';
import '../toolbox/toolbox_domain.dart';

// #region 工具页面构造
// 各工具根页面的构造入口集中在这里；参数与首页打开时保持一致，不额外预填业务数据。
final Map<String, WidgetBuilder> _toolPageBuilders = <String, WidgetBuilder>{
  'notes': (_) => const NotesPage(),
  'ebook': (_) => const EbookPage(),
  // 从切换入口进入时间工具时与首页一致，先看日历标签。
  'timer': (_) => const TimerPage(initialTab: TimeToolTab.calendar),
  'checkin': (_) => const CheckinPage(),
  'browser': (_) => const BrowserPage(),
  'ledger': (_) => const LedgerPage(),
  'calc': (_) => const CalcPage(),
  // 音乐页与首页共用同一控制器单例，切换工具不会打断后台播放。
  'music': (_) => const MusicPage(),
  // 休闲页与其它工具一样独立压栈，返回时回到原工具现场。
  'leisure': (_) => const LeisurePage(),
};
// #endregion

// #region 切换弹层
/// 弹出工具切换面板；选中另一个工具后直接打开其根页面，返回时回到当前工具。
Future<void> showToolSwitcher(BuildContext context, String currentToolId) async {
  final String? selected = await showModalBottomSheet<String>(
    context: context,
    builder: (BuildContext sheetContext) => _ToolSwitcherSheet(
      currentToolId: currentToolId,
    ),
  );
  // 用户取消或选择当前工具时不做任何跳转。
  if (selected == null || selected == currentToolId || !context.mounted) return;
  final WidgetBuilder? builder = _toolPageBuilders[selected];
  // 目录外的身份不构造页面，避免把用户带到空白页。
  if (builder == null) return;
  await Navigator.of(context).push<void>(
    MaterialPageRoute<void>(
      // 路由名与首页保持一致，供根导航判断当前页面。
      settings: RouteSettings(
        name: selected == 'timer' ? '/timer' : '/tool/$selected',
      ),
      builder: builder,
    ),
  );
}

/// 工具切换弹层的状态无关展示：列出全部平级工具，当前工具高亮但不可重复选择。
class _ToolSwitcherSheet extends StatelessWidget {
  /// 构造：传入当前工具身份，用于高亮当前项。
  const _ToolSwitcherSheet({required this.currentToolId});

  /// 当前工具稳定 ID。
  final String currentToolId;

  /// 弹层布局：标题、说明与全部工具入口。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Row(
              children: <Widget>[
                Expanded(
                  child: Text('切换工具', style: theme.textTheme.titleMedium),
                ),
                IconButton(
                  tooltip: '关闭',
                  onPressed: () => Navigator.of(context).pop(),
                  icon: const Icon(Icons.close),
                ),
              ],
            ),
            Text(
              '直接打开另一个工具；返回时会回到当前页面，原来的筛选与输入仍然保留。',
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: <Widget>[
                // 每个工具一个选择片，当前工具显示勾选且点击只是关闭弹层。
                for (final ToolboxTool tool in toolboxTools)
                  ChoiceChip(
                    avatar: Icon(
                      appToolIcon(tool.id),
                      size: 18,
                      color: AppTheme.toolTint(
                        tool.id,
                        theme.colorScheme.brightness,
                      ).foreground,
                    ),
                    label: Text(tool.label),
                    selected: tool.id == currentToolId,
                    onSelected: (_) {
                      // 当前工具不需要重复打开，选择它会直接关闭弹层。
                      if (tool.id == currentToolId) {
                        Navigator.of(context).pop();
                        return;
                      }
                      // 其他工具把稳定身份返回给调用方，由其负责压入页面。
                      Navigator.of(context).pop(tool.id);
                    },
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
// #endregion
