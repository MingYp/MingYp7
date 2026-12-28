// ─────────────────────────────────────────────────────────────
// 文件：lib/pages/toolbox_launcher.dart
// 职责：从壳层分页打开各工具根页面与首页快捷动作的统一入口，集中维护工具页面映射与路由名。
// 对外入口：openToolboxTool、openToolboxShortcut、buildToolboxShortcutPage、toolboxShortcutIcon。
// 取舍：首页与工具 Tab 共用同一套打开逻辑，不各自维护一份页面表；
//       路由名保持原口径（timer 仍用 /timer，其余用 /tool/<id>），根导航与通知识别不受影响。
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
import '../platform/cold_entry_probe.dart';
import '../toolbox/home_shortcut_domain.dart';
import '../toolbox/toolbox_domain.dart';
import 'home_action_page.dart';

// #region 工具页面构造
// 实际页面只在壳层集中分发，入口描述不含各模块状态。
final Map<String, WidgetBuilder> _toolPages = <String, WidgetBuilder>{
  'notes': (_) => const NotesPage(),
  'ebook': (_) => const EbookPage(),
  // 从壳层打开才先看日历，系统通知的命名路由仍用计时页原有默认落点。
  'timer': (_) => const TimerPage(initialTab: TimeToolTab.calendar),
  'checkin': (BuildContext context) => CheckinPage(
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
  'browser': (_) => const BrowserPage(),
  'ledger': (_) => const LedgerPage(),
  // 计算与音乐各自独立页面、独立存储，壳层只做分发。
  'calc': (_) => const CalcPage(),
  // 音乐同样独立存储；播放服务在离开页面后仍由原生前台服务继续。
  'music': (_) => const MusicPage(),
  // 休闲聚合内置小游戏与本地 HTML 游戏；HTML 副本存储仍复用上网模块。
  'leisure': (_) => const LeisurePage(),
};
// #endregion

// #region 打开工具与快捷动作
/// 打开某个工具入口页：记录冷启动打点，并按稳定路由名压入根导航。
///
/// 底部导航栏属于根壳，工具页压入后全屏覆盖底栏，返回时回到原 Tab。
void openToolboxTool(BuildContext context, ToolboxTool tool) {
  // 仅诊断包记录固定工具 ID；必须从用户实际触发的入口开始计时。
  ColdEntryProbe.mark('tap.${tool.id}');
  final WidgetBuilder? builder = _toolPages[tool.id];
  // 目录外的身份不构造页面，避免把用户带到空白页。
  if (builder == null) return;
  Navigator.of(context).push(
    MaterialPageRoute<void>(
      // 悬浮旧 /timer 身份保留；其他稳定路由供根导航识别当前页，不读取内容。
      settings: RouteSettings(
        name: tool.id == 'timer' ? '/timer' : '/tool/${tool.id}',
      ),
      builder: builder,
    ),
  );
}

/// 按快捷动作身份构造目标页面；只有用户选中的快捷动作才会走到这里。
Widget buildToolboxShortcutPage(HomeShortcut shortcut) => switch (shortcut.id) {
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
  _ => homeShortcutForId(shortcut.id) == null
      ? const SizedBox.shrink()
      : HomeActionPage(actionId: shortcut.id),
};

/// 打开首页快捷动作：沿用所属工具的路由身份，冷启动统计保持同一口径。
void openToolboxShortcut(BuildContext context, HomeShortcut shortcut) {
  // 解析出的页面为空说明存档里有未知动作，直接忽略而不压入空白路由。
  final Widget page = buildToolboxShortcutPage(shortcut);
  if (page is SizedBox) return;
  ColdEntryProbe.mark('shortcut.${shortcut.id}');
  Navigator.of(context).push(
    MaterialPageRoute<void>(
      settings: RouteSettings(name: '/tool/${shortcut.toolId}'),
      builder: (_) => page,
    ),
  );
}

/// 快捷动作图标：按固定动作 ID 返回图标常量，避免从动态列表取值破坏 const 构造。
IconData toolboxShortcutIcon(String id) => switch (id) {
  'note.new' => Icons.edit_note,
  'ledger.expense' => Icons.payments_outlined,
  _ => Icons.timer_outlined,
};
// #endregion
