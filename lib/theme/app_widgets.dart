// ─────────────────────────────────────────────────────────────
// 文件：lib/theme/app_widgets.dart
// 职责：各页面共用的小部件——分区标题、说明文字、工具图标块、单选圆点，
//       让首页、设置页和各工具页用同一套层级和间距，不必各自手写。
// 对外入口：AppSectionTitle / AppCaption / AppToolIcon / appToolIcon / AppRadioDot /
//           AppChoiceTile / AppFilterChip。
// 取舍：只放不带业务、无状态的展示件；颜色全部取自主题，不在部件里写死具体色值。
//       筛选条件一律用带下拉菜单的筛选片，不用带下划线的旧式下拉或大号表单框，
//       这样笔记、阅读、打卡等工具的筛选区长得分毫不差。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import 'app_theme.dart';

// #region 文字
/// 分区标题：比页面标题小两号、加粗、次要文字色，不加色块也能分出层次。
class AppSectionTitle extends StatelessWidget {
  const AppSectionTitle(this.text, {super.key});
  /// 分区标题文字。
  final String text;

  /// 分区标题渲染：比页面标题小两号、加粗、次要文字色。
  ///
  /// 不加色块也能靠字号与字重分出层次，避免首页出现太多装饰性底色。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Text(
      text,
      style: theme.textTheme.titleSmall?.copyWith(
        fontWeight: FontWeight.w600,
        color: theme.colorScheme.onSurfaceVariant,
      ),
    );
  }
}

/// 标题或卡片下的一句说明：小一号的次要文字。padding 由调用处按上下间距给，默认只留顶部。
class AppCaption extends StatelessWidget {
  const AppCaption(this.text, {super.key, this.padding});
  final String text;

  /// 与上方内容的间距；放在列表里时按所在位置给不同的上下留白。
  final EdgeInsetsGeometry? padding;

  /// 说明文字渲染：小一号次要文字，间距由调用方给。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Padding(
      padding: padding ?? const EdgeInsets.only(top: 4),
      child: Text(
        text,
        style: theme.textTheme.bodySmall?.copyWith(
          color: theme.colorScheme.onSurfaceVariant,
        ),
      ),
    );
  }
}
// #endregion

// #region 工具图标
/// 各工具在壳层（首页、设置页）使用的图标；各工具内部页面的图标不受影响。
IconData appToolIcon(String toolId) => switch (toolId) {
  'notes' => Icons.edit_note_outlined,
  'ebook' => Icons.menu_book_outlined,
  'timer' => Icons.schedule_outlined,
  'checkin' => Icons.event_available_outlined,
  'browser' => Icons.travel_explore,
  'ledger' => Icons.account_balance_wallet_outlined,
  'calc' => Icons.calculate_outlined,
  'music' => Icons.library_music_outlined,
  'leisure' => Icons.sports_esports_outlined,
  _ => Icons.widgets_outlined,
};

/// 工具图标块：淡色圆角底板配同色相的图标，是首页、设置页上唯一成组出现的颜色。
class AppToolIcon extends StatelessWidget {
  const AppToolIcon({super.key, required this.toolId, this.size = 44});

  /// 工具 ID，与 toolbox_domain 里的 ToolboxTool.id 一致。
  final String toolId;

  /// 底板边长；圆角和图标大小都按它等比缩放，缩小后比例不变。
  final double size;

  /// 工具图标块：淡色圆角底板 + 同色相图标，颜色全部取自主题的 toolTint。
  ///
  /// 这是首页与设置页上唯一成组出现的颜色；圆角与图标都按 size 等比缩放，
  /// 缩小后观感比例不变。
  @override
  Widget build(BuildContext context) {
    final Brightness brightness = Theme.of(context).colorScheme.brightness;
    final AppToolTint tint = AppTheme.toolTint(toolId, brightness);
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: tint.background,
        borderRadius: BorderRadius.circular(size * 12 / 44),
      ),
      child: Icon(appToolIcon(toolId), size: size * 0.55, color: tint.foreground),
    );
  }
}
// #endregion

// #region 单选圆点
/// 单选圆点：选中时外圈和圆心用强调色，未选中只有一圈灰色细线；状态变化有短促的过渡。
class AppRadioDot extends StatelessWidget {
  const AppRadioDot({super.key, required this.selected});

  /// 是否为当前选中的那一项。
  final bool selected;

  /// 单选圆点渲染：选中时外圈与圆心都用强调色，未选中只有一圈细线。
  @override
  Widget build(BuildContext context) {
    final ColorScheme colors = Theme.of(context).colorScheme;
    return AnimatedContainer(
      duration: const Duration(milliseconds: 150),
      width: 20,
      height: 20,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        border: Border.all(
          color: selected ? colors.primary : colors.outline,
          width: selected ? 2 : 1.5,
        ),
      ),
      alignment: Alignment.center,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 150),
        width: selected ? 10 : 0,
        height: selected ? 10 : 0,
        decoration: BoxDecoration(shape: BoxShape.circle, color: colors.primary),
      ),
    );
  }
}

/// 设置卡片里的单选行：左侧单选圆点，右侧名称和可选说明，整行可点。
/// 用整行而不是窄分段按钮：大字模式下说明可以纵向增长，不会被截断。
class AppChoiceTile extends StatelessWidget {
  const AppChoiceTile({
    super.key,
    required this.selected,
    required this.title,
    required this.onTap,
    this.subtitle,
  });

  /// 是否为当前选中的那一项。
  final bool selected;
  final String title;

  /// 名称下的一句说明；没有说明时行高只有一行。
  final String? subtitle;

  /// 禁用期间（设置未读出或正在保存）传 null，整行不可点。
  final VoidCallback? onTap;

  /// 行间分隔线的缩进：从名称的位置起画，不穿过圆点列，与圆点后的文字左缘对齐。
  static const double dividerIndent = 52;

  /// 单选行布局：圆点 + 标题 + 可选说明，整行可点。
  ///
  /// 把选中状态并进整行的语义（MergeSemantics + checked），
  /// 读屏会念成「已选中」，而不是只读到一个图形。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme colors = theme.colorScheme;
    final String? subtitle = this.subtitle;
    // 把选中状态并进整行的朗读内容：读屏软件会念成「已选中」，而不是只有一个图形。
    return MergeSemantics(
      child: Semantics(
        checked: selected,
        inMutuallyExclusiveGroup: true,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
            child: Row(
              children: <Widget>[
                AppRadioDot(selected: selected),
                const SizedBox(width: 16),
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(title, style: theme.textTheme.bodyLarge),
                      if (subtitle != null) ...<Widget>[
                        const SizedBox(height: 2),
                        Text(
                          subtitle,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: colors.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
// #endregion

// #region 筛选片
/// 带下拉菜单的筛选片：点开后在下方列出全部选项，当前值前打勾。
/// active 表示筛选不是默认值，此时换一种底色，一眼能看出列表正被筛过。
class AppFilterChip<T extends Object> extends StatelessWidget {
  const AppFilterChip({
    super.key,
    required this.tooltip,
    required this.icon,
    required this.label,
    required this.value,
    required this.choices,
    required this.onSelected,
    this.active = false,
    this.enabled = true,
  });

  /// 长按和读屏时朗读的说明，例如「按文件夹筛选」。
  final String tooltip;

  /// 筛选片左侧的小图标，与下方菜单里的选项无关。
  final IconData icon;

  /// 片上显示的文字，通常是当前选项的名称。
  final String label;

  /// 当前选中的值；菜单里与之相同的选项会打勾。
  final T value;

  /// 全部选项及显示文字，顺序即菜单顺序。
  final List<(T, String)> choices;

  /// 选中某个选项时回调。
  final ValueChanged<T> onSelected;

  /// 筛选不是默认值时为 true。
  final bool active;

  /// 忙碌期间传 false，禁止改筛选。
  final bool enabled;

  // 名称太长时截断而不是把整行撑开；完整名称在展开的菜单里看得到。
  static const double _maxWidth = 178;

  /// 筛选片渲染：当前值 + 图标，点开在下方列出全部选项。
  ///
  /// active 时换底色，让用户一眼看出列表正被筛过；
  /// 名称太长时截断到 _maxWidth，完整名称在展开的菜单里能看到。
  @override
  Widget build(BuildContext context) {
    final ColorScheme colors = Theme.of(context).colorScheme;
    return PopupMenuButton<T>(
      tooltip: tooltip,
      // 菜单从筛选片下方展开：贴着自己的控件，视线不用来回移动。
      position: PopupMenuPosition.under,
      enabled: enabled,
      // 当前值：菜单里对应项会打勾。
      initialValue: value,
      onSelected: onSelected,
      itemBuilder: (_) => <PopupMenuEntry<T>>[
        // 每个选项一个带勾的菜单项；勾选状态 = 是否等于当前值。
        for (final (T, String) choice in choices)
          CheckedPopupMenuItem<T>(
            checked: choice.$1 == value,
            value: choice.$1,
            child: Text(choice.$2),
          ),
      ],
      child: ConstrainedBox(
        // 名称太长时截断，避免筛选片把整行撑开。
        constraints: const BoxConstraints(maxWidth: _maxWidth),
        child: Chip(
          // 图标：筛选过（active）用主色容器上的前景色，否则用次要文字色。
          avatar: Icon(
            icon,
            size: 17,
            color: active ? colors.onPrimaryContainer : colors.onSurfaceVariant,
          ),
          // 底色与描边同样按 active 区分：筛过的片一眼能看出来。
          backgroundColor: active
              ? colors.primaryContainer
              : colors.surfaceContainerLowest,
          side: BorderSide(
            color: active ? colors.primary : colors.outlineVariant,
          ),
          label: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              // 文字单行省略，完整名称在展开的菜单里能看到。
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: active
                      ? TextStyle(color: colors.onPrimaryContainer)
                      : null,
                ),
              ),
              // 右侧小箭头提示「点开有下拉菜单」。
              Icon(
                Icons.keyboard_arrow_down,
                size: 16,
                color: active ? colors.onPrimaryContainer : null,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
// #endregion
