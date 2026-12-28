# 构建 137：液态玻璃 UI 与底部四 Tab 壳层（实现明细归档）

> 2026-12-28。版本 `0.5.3+137`（`pubspec.yaml`），功能同构建 136，仅 UI 壳层与视觉改版，不含任何 AI 对话逻辑。

## 1. 开工前与用户确认的 4 项决策

1. 首页精简 + 工具 Tab 放完整列表：首页只展示前 6 个常用工具入口（`HomePage._commonToolCount`），完整九宫格、排序入口、三种布局切换在「工具」Tab。
2. 进工具后底栏隐藏：工具页仍走根 Navigator 全屏压栈，盖住底栏，返回回到原 Tab；通知/悬浮窗/分享跳转路由不变。
3. 标题栏只留搜索：首页标题栏仅保留「MingYp 工具箱」+ 搜索；布局切换菜单移到工具 Tab 右上角；快捷动作自选仍在首页快捷区；原设置页入口归「我的」Tab。
4. 深色模式做深色液态玻璃版：`LiquidGlassPalette.dark` 与浅色同一套结构，只换色值。

视觉参考 MonetSU（iOS 实时液态玻璃 Liquid Glass）：半透明磨砂、细高光描边、胶囊圆角、柔和投影；全部用 Flutter 原生 `BackdropFilter` / 渐变实现，未引入第三方 UI 库、字体或新依赖。

## 2. 新增文件

| 文件 | 职责 |
|---|---|
| `lib/theme/liquid_glass.dart` | 液态玻璃令牌与基础组件：`LiquidGlassPalette`（明/暗两套：背景三段渐变、三色光斑、玻璃渐变填充、`glassSolid`、内外描边、选中胶囊、阴影、强调色、次要文字色）；`GlassBackground`（渐变 + 三团径向光斑 `CustomPainter`，静态无模糊）；`GlassPanel`（圆角玻璃面板，可选 `BackdropFilter` 模糊，列表小格不开模糊）；`GlassIconButton`、`GlassPillButton`；`GlassNavItem`、`GlassPillNavBar`（悬浮胶囊导航，`AnimatedAlign` + `FractionallySizedBox` 实现选中胶囊滑动） |
| `lib/pages/app_shell.dart` | 四 Tab 主壳：`IndexedStack` 保活；`PopScope` 使非首页 Tab 按返回先回首页 Tab；`AnnotatedRegion<SystemUiOverlayStyle>` 同步状态栏/系统导航栏图标亮度；`Scaffold(extendBody: true)` + 底部 `SafeArea` + `GlassPillNavBar`（四项：首页 / 工具 / 对话 / 我的） |
| `lib/pages/tools_page.dart` | 工具 Tab：完整入口 + 列表/卡片/宫格三布局切换菜单（布局图标与旧首页一致），排序沿用 `ToolboxController`，底部留白 120 避开悬浮导航 |
| `lib/pages/chat_placeholder_page.dart` | 对话 Tab 占位页：玻璃空态卡「AI 对话即将上线」，不发请求、不建库、不读模型配置 |
| `lib/pages/profile_page.dart` | 我的 Tab：局部 `Theme` 覆盖把设置页 `Card`/`Divider` 换成半透明玻璃样式，嵌入 `ToolboxSettingsPage(embedded: true, bottomInset: 120)` |
| `lib/pages/toolbox_launcher.dart` | 从旧 `home_page.dart` 抽出的统一打开入口：`openToolboxTool`、`openToolboxShortcut`、`buildToolboxShortcutPage`、`toolboxShortcutIcon`；路由名保持 `/timer` 与 `/tool/<id>`，`ColdEntryProbe` 打点保留 |
| `lib/pages/toolbox_tool_views.dart` | 首页与工具 Tab 共用的玻璃展示件：`GlassToolIcon`（圆形淡彩渐变底 + 图标）、`ToolboxToolRows`、`ToolboxToolList`、`ToolboxToolCard`、`ToolboxToolTile` |

## 3. 修改文件

- `lib/app.dart`：`home` 由 `HomePage` 改为 `AppShell(settings: _settings)`；通知、小组件、分享、音乐悬浮、朗读等路由与回调不变。
- `lib/pages/home_page.dart`：整体重写为玻璃首页——标题 + `GlassIconButton` 搜索；按钟点问候「早上好/中午好/下午好/晚上好，<名字>」（名字取 `ToolboxPreferences.launcher.displayName`，空则 `MingYp`）；`_AssistantHeroCard`（「MingYp 智能助手 / 整理信息、记录灵感、规划时间 / 开始对话」，点击切到对话 Tab，右侧蓝紫渐变装饰光球被面板圆角裁切）；`_SupportQrRow` 两张码卡改为 `GlassPanel`（顶部标签 + 放大提示，白底二维码保持原比例，点击放大预览、保存相册原逻辑不变）；快捷动作区保留 `_ShortcutPicker`；常用工具 3 列宫格取偏好顺序前 6 项，右侧「全部工具」切到工具 Tab；保留设置读取失败重试卡。
- `lib/toolbox/toolbox_settings_page.dart`：新增 `embedded`（嵌入 Tab 时不画 Scaffold/AppBar）与 `bottomInset`（列表底部留白）；「首页布局」改为「工具页布局」，说明同步为工具 Tab 右上角可切换。
- `pubspec.yaml`：版本 `0.5.2+136` → `0.5.3+137`。

## 4. 视觉与性能取舍

- 背景模糊（`BackdropFilter`）只用于少量静态大块：底部导航、首页助手主卡、二维码卡、对话占位卡；每处外层 `RepaintBoundary` 隔离重绘。
- 工具小格、设置页卡片等大量重复元素不开模糊，用半透明渐变 + 高光描边模拟玻璃感，避免滚动时逐项模糊掉帧。
- 各工具内部页面、阅读纸面、音乐悬浮窗、响铃页的配色与布局保持原样，未改 `theme/app_theme.dart`。

## 5. 编译验证与未决项

- 统计（`scripts/check-project-stats.ps1`）：Dart 382 文件 / 137490 行，Kotlin 41 文件 / 12104 行；`modules=9`、`featureDirs=10`；运行依赖 22、开发依赖 2。
- 编译验证：`flutter pub get` 成功；`flutter analyze` 零 error 零 warning（439 条 info，均为既有 `flutter/material.dart` 弃用类提示）；`flutter build apk --debug` 产出 APK。
- 未做真机/功能验收（归用户）：液态玻璃观感与模糊滚动流畅度、深色模式对比度、四 Tab 切换与返回键行为、首页「开始对话 / 全部工具」切 Tab、工具页全屏覆盖底栏、二维码放大保存、设置页嵌入后各设置项生效、大字体与横屏/平板宽度。
- 后续未决：AI 对话功能本身（模型配置、流式输出、会话保存、生成小游戏接入 `LeisureHtmlStore.importHtml`）尚未开始。
