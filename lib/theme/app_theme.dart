// ─────────────────────────────────────────────────────────────
// 文件：lib/theme/app_theme.dart
// 职责：工具箱全局简约主题。集中定义中性黑白灰配色、雾蓝强调色、圆角体系与各组件外观，
//       以及首页各工具图标的分色。
// 对外入口：AppTheme.light / AppTheme.dark（明暗两套 ThemeData）、AppTheme.cardBorder（卡片描边）、
//           AppTheme.toolTint（首页工具图标配色）、AppTheme.radius*（圆角常量）。
// 取舍：不引入新字体或第三方组件库，沿用系统字体与 Material 组件，页面只读主题即可统一外观。
//       表面用纯中性灰而不是由种子色派生，避免整屏带色相；强调色只出现在主操作和选中态上。
//       阅读页的纸面有自己的配色规则，不读取这里；明暗两套各只构建一次，切外观只换引用。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/material.dart';

import 'horizontal_slide_page_transitions.dart';

// #region 圆角体系
// 圆角按「控件越小越圆、容器越大越方」分四档，避免各页各写一个数字导致风格散掉。
const double _radiusChip = 10;
const double _radiusControl = 12;
const double _radiusCard = 16;
const double _radiusSheet = 20;
// #endregion

// #region 主题入口
/// 全局简约主题的唯一来源；应用壳和计时悬浮窗都从这里取，保证两处观感一致。
class AppTheme {
  AppTheme._();

  /// 浅色主题；延迟到第一次读取才构建，冷启动首帧不为用不到的那套明暗付代价。
  static final ThemeData light = _build(Brightness.light);

  /// 深色主题；与浅色同一套结构，只有配色和输入框填充不同。
  static final ThemeData dark = _build(Brightness.dark);

  /// 圆角常量供页面里脱离主题单独画形状时复用，保证与主题组件同一套数值。
  static const double radiusChip = _radiusChip;
  static const double radiusControl = _radiusControl;
  static const double radiusCard = _radiusCard;

  /// 卡片的细描边；页面自绘同款容器时用它，浅色是浅灰线、深色是略亮的灰线。
  static BorderSide cardBorder(ColorScheme colors) =>
      BorderSide(color: colors.outlineVariant);

  /// 首页某个工具图标的底色与前景色；未知的身份回落到中性灰，不会因为改了入口而报错。
  static AppToolTint toolTint(String toolId, Brightness brightness) {
    final _ToolTintSpec? spec = _toolTints[toolId];
    if (spec == null) {
      final bool dark = brightness == Brightness.dark;
      return AppToolTint(
        dark ? const Color(0xFF2C3138) : const Color(0xFFE8EBEF),
        dark ? const Color(0xFFC2C8D0) : const Color(0xFF5C6672),
      );
    }
    return brightness == Brightness.dark ? spec.dark : spec.light;
  }
}
// #endregion

// #region 中性配色
// 表面一律是无彩中性灰，只有 primary 一族带蓝：强调色出现在哪里，哪里就是可操作的重点。
// 各灰阶按用途命名而不是按深浅编号，换成别的强调色时只需改 primary 一族。
ColorScheme _scheme(Brightness brightness) {
  final bool dark = brightness == Brightness.dark;
  return ColorScheme(
    brightness: brightness,
    // 雾蓝：饱和度压低的中等蓝，在白底上对比度约 5:1，做文字和实心按钮都够清楚。
    primary: Color(dark ? 0xFFA3BDDF : 0xFF4F6F96),
    onPrimary: Color(dark ? 0xFF0F2A47 : 0xFFFFFFFF),
    primaryContainer: Color(dark ? 0xFF24405F : 0xFFE2EAF4),
    onPrimaryContainer: Color(dark ? 0xFFD5E3F6 : 0xFF27415F),
    // 次要色保持中性：色调按钮、选中列表等用它是「浅一层的操作」，不抢主按钮的风头。
    secondary: Color(dark ? 0xFFB4BCC6 : 0xFF5C6672),
    onSecondary: Color(dark ? 0xFF1E2329 : 0xFFFFFFFF),
    secondaryContainer: Color(dark ? 0xFF2C3138 : 0xFFE8EBEF),
    onSecondaryContainer: Color(dark ? 0xFFDEE2E7 : 0xFF2B313A),
    // 第三色目前没有页面使用，给一个同明度的灰蓝占位，避免默认值回落到蓝色造成歧义。
    tertiary: Color(dark ? 0xFFA9B6C2 : 0xFF526675),
    onTertiary: Color(dark ? 0xFF1B2831 : 0xFFFFFFFF),
    // 错误色只比常规红略柔和，仍要一眼认出是错误而不是另一种强调。
    error: Color(dark ? 0xFFFFB4AB : 0xFFC9403A),
    onError: Color(dark ? 0xFF690005 : 0xFFFFFFFF),
    errorContainer: Color(dark ? 0xFF93000A : 0xFFFBE7E5),
    onErrorContainer: Color(dark ? 0xFFFFDAD6 : 0xFF5A1A17),
    // 页面底色比卡片略深一档，白卡片不靠阴影也能和背景分开。
    surface: Color(dark ? 0xFF101215 : 0xFFF6F7F9),
    onSurface: Color(dark ? 0xFFE7E9EC : 0xFF1B1F24),
    onSurfaceVariant: Color(dark ? 0xFFA2A9B3 : 0xFF5C6470),
    surfaceContainerLowest: Color(dark ? 0xFF0B0D10 : 0xFFFFFFFF),
    surfaceContainerLow: Color(dark ? 0xFF181B1F : 0xFFFFFFFF),
    surfaceContainer: Color(dark ? 0xFF1F2328 : 0xFFEFF1F4),
    surfaceContainerHigh: Color(dark ? 0xFF272B31 : 0xFFE8EBEF),
    surfaceContainerHighest: Color(dark ? 0xFF2F343B : 0xFFE0E4E9),
    // outline 给按钮、输入框、筛选块的可见描边；outlineVariant 只做分割线和卡片细线。
    outline: Color(dark ? 0xFF555C66 : 0xFFC9CFD8),
    outlineVariant: Color(dark ? 0xFF33383F : 0xFFE3E7EC),
    inverseSurface: Color(dark ? 0xFFE7E9EC : 0xFF2A2E34),
    onInverseSurface: Color(dark ? 0xFF2A2E34 : 0xFFF1F2F4),
    inversePrimary: Color(dark ? 0xFF4F6F96 : 0xFFA3BDDF),
    shadow: const Color(0xFF000000),
    scrim: const Color(0xFF000000),
    surfaceTint: Color(dark ? 0xFFA3BDDF : 0xFF4F6F96),
  );
}
// #endregion

// #region 主题组装
// 所有组件主题都在一个函数里对着同一套配色和同一份文字样式生成，改一处即可全局同步。
ThemeData _build(Brightness brightness) {
  final ColorScheme colors = _scheme(brightness);
  final bool dark = brightness == Brightness.dark;
  // 沿用平台默认的字号与行高，只改颜色和字重：中文没有额外的字阶需求，自定义字体又会增大安装包。
  final Typography typography = Typography.material2021(
    platform: defaultTargetPlatform,
  );
  final TextTheme text = dark ? typography.white : typography.black;
  final Color transparent = Colors.transparent;
  final Color overlay = colors.primary.withValues(alpha: 0.08);
  final BorderRadius controlRadius = BorderRadius.circular(_radiusControl);

  // 输入框统一为「白底 + 浅灰细边」：白卡片和灰页面底上都能看清，比默认的深色粗边轻很多。
  final OutlineInputBorder fieldBorder = OutlineInputBorder(
    borderRadius: controlRadius,
    borderSide: BorderSide(color: colors.outline),
  );
  final OutlineInputBorder fieldFocused = OutlineInputBorder(
    borderRadius: controlRadius,
    borderSide: BorderSide(color: colors.primary, width: 1.6),
  );
  final OutlineInputBorder fieldError = OutlineInputBorder(
    borderRadius: controlRadius,
    borderSide: BorderSide(color: colors.error),
  );

  // 各类浮层（菜单、对话框、底部弹层）共用同一张白面与同一个阴影，叠在灰色页面上层次一致。
  final MenuStyle menuStyle = MenuStyle(
    backgroundColor: WidgetStatePropertyAll<Color>(colors.surfaceContainerLow),
    surfaceTintColor: WidgetStatePropertyAll<Color>(transparent),
    shadowColor: WidgetStatePropertyAll<Color?>(
      const Color(0x24000000),
    ),
    elevation: const WidgetStatePropertyAll<double>(3),
    shape: WidgetStatePropertyAll<OutlinedBorder>(
      RoundedRectangleBorder(borderRadius: BorderRadius.circular(_radiusCard)),
    ),
    padding: WidgetStatePropertyAll<EdgeInsetsGeometry>(
      const EdgeInsets.symmetric(vertical: 6),
    ),
  );

  return ThemeData(
    colorScheme: colors,
    scaffoldBackgroundColor: colors.surface,
    // Android 页面统一整页水平滑动；返回时当前页向右移出，不再轻微缩小或淡出。
    pageTransitionsTheme: const PageTransitionsTheme(
      builders: <TargetPlatform, PageTransitionsBuilder>{
        TargetPlatform.android: HorizontalSlidePageTransitionsBuilder(),
      },
    ),
    // 水波纹比默认的闪光更安静，符合简约的整体手感；触摸目标尺寸保持默认，不牺牲可点性。
    splashFactory: InkRipple.splashFactory,
    iconTheme: IconThemeData(color: colors.onSurface),
    appBarTheme: AppBarTheme(
      backgroundColor: colors.surface,
      foregroundColor: colors.onSurface,
      // 标题栏与页面同色、不带阴影，滚动变深的效果也关掉，内容向上滚动时不会出现一条色带。
      surfaceTintColor: transparent,
      shadowColor: transparent,
      elevation: 0,
      scrolledUnderElevation: 0,
      centerTitle: false,
      titleTextStyle: text.titleLarge?.copyWith(
        color: colors.onSurface,
        fontWeight: FontWeight.w600,
      ),
      iconTheme: IconThemeData(color: colors.onSurface, size: 24),
      actionsIconTheme: IconThemeData(color: colors.onSurface, size: 24),
    ),
    cardTheme: CardThemeData(
      color: colors.surfaceContainerLow,
      // 零阴影加一道细边来分区：比投影更干净，深色模式下也不会糊成一团黑。
      surfaceTintColor: transparent,
      shadowColor: transparent,
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(_radiusCard),
        side: AppTheme.cardBorder(colors),
      ),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: colors.surfaceContainerLowest,
      border: fieldBorder,
      enabledBorder: fieldBorder,
      focusedBorder: fieldFocused,
      errorBorder: fieldError,
      focusedErrorBorder: fieldError,
      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
    ),
    chipTheme: ChipThemeData(
      brightness: brightness,
      // 未选中的筛选块是白底细边，选中后换成淡雾蓝实底，一眼能分出「已生效」的筛选。
      backgroundColor: colors.surfaceContainerLow,
      selectedColor: colors.primaryContainer,
      disabledColor: colors.onSurface.withValues(alpha: 0.12),
      checkmarkColor: colors.primary,
      deleteIconColor: colors.onSurfaceVariant,
      side: BorderSide(color: colors.outline),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(_radiusChip),
      ),
      labelStyle: text.labelLarge?.copyWith(color: colors.onSurface),
      secondaryLabelStyle: text.labelLarge?.copyWith(
        color: colors.onSurface,
      ),
      showCheckmark: true,
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: ButtonStyle(
        minimumSize: const WidgetStatePropertyAll<Size>(Size(64, 44)),
        // 平面按钮：按下只变深一点，不抬升，和零阴影卡片是同一种「贴在纸面上」的手感。
        elevation: const WidgetStatePropertyAll<double>(0),
        shape: WidgetStatePropertyAll<OutlinedBorder>(
          RoundedRectangleBorder(borderRadius: controlRadius),
        ),
        overlayColor: WidgetStatePropertyAll<Color>(overlay),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: ButtonStyle(
        // 描边按钮用正文色而不是强调色，把蓝色留给真正的主操作，页面上不会到处是蓝字。
        foregroundColor: WidgetStatePropertyAll<Color>(colors.onSurface),
        minimumSize: const WidgetStatePropertyAll<Size>(Size(64, 44)),
        side: WidgetStateProperty.resolveWith<BorderSide>((
          Set<WidgetState> states,
        ) {
          if (states.contains(WidgetState.disabled)) {
            return BorderSide(color: colors.onSurface.withValues(alpha: 0.12));
          }
          return BorderSide(color: colors.outline);
        }),
        shape: WidgetStatePropertyAll<OutlinedBorder>(
          RoundedRectangleBorder(borderRadius: controlRadius),
        ),
        overlayColor: WidgetStatePropertyAll<Color>(overlay),
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: ButtonStyle(
        foregroundColor: WidgetStatePropertyAll<Color>(colors.primary),
        shape: WidgetStatePropertyAll<OutlinedBorder>(
          RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(_radiusChip),
          ),
        ),
        overlayColor: WidgetStatePropertyAll<Color>(overlay),
      ),
    ),
    iconButtonTheme: IconButtonThemeData(
      style: ButtonStyle(
        // 图标按钮默认用次要文字色，和标题拉开一档，按下时才显出强调色。
        foregroundColor: WidgetStatePropertyAll<Color>(colors.onSurfaceVariant),
        overlayColor: WidgetStatePropertyAll<Color>(overlay),
      ),
    ),
    floatingActionButtonTheme: FloatingActionButtonThemeData(
      backgroundColor: colors.primary,
      foregroundColor: colors.onPrimary,
      elevation: 2,
      focusElevation: 3,
      hoverElevation: 3,
      highlightElevation: 3,
      // 圆角矩形而不是全圆胶囊，和按钮、输入框同属一套几何。
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
      extendedIconLabelSpacing: 8,
      extendedPadding: const EdgeInsets.symmetric(horizontal: 18),
      extendedSizeConstraints: const BoxConstraints.tightFor(height: 52),
    ),
    listTileTheme: ListTileThemeData(
      iconColor: colors.onSurfaceVariant,
      textColor: colors.onSurface,
      titleTextStyle: text.bodyLarge,
      subtitleTextStyle: text.bodyMedium?.copyWith(
        color: colors.onSurfaceVariant,
      ),
      // 按压反馈收在圆角内，放在圆角卡片里时水波不会溢出卡片边角。
      shape: RoundedRectangleBorder(borderRadius: controlRadius),
    ),
    tabBarTheme: TabBarThemeData(
      indicatorSize: TabBarIndicatorSize.label,
      dividerColor: colors.outlineVariant,
      dividerHeight: 1,
      // 选中项是一小段圆头短线，比通栏下划线更轻，也让「当前在哪一页」足够清楚。
      indicator: UnderlineTabIndicator(
        borderSide: BorderSide(width: 3, color: colors.primary),
        borderRadius: BorderRadius.circular(3),
      ),
      labelColor: colors.primary,
      unselectedLabelColor: colors.onSurfaceVariant,
      labelStyle: text.titleSmall?.copyWith(fontWeight: FontWeight.w600),
      unselectedLabelStyle: text.titleSmall?.copyWith(
        fontWeight: FontWeight.w500,
      ),
      overlayColor: WidgetStatePropertyAll<Color>(overlay),
    ),
    navigationBarTheme: NavigationBarThemeData(
      // 底部导航：低容器色底 + 无阴影无高程，扁平、不抢内容。
      backgroundColor: colors.surfaceContainerLow,
      surfaceTintColor: transparent,
      indicatorColor: colors.primaryContainer,
      indicatorShape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(_radiusChip),
      ),
      shadowColor: transparent,
      elevation: 0,
      height: 64,
      // 图标颜色随选中态变化：选中用容器前景色（与指示器同底）。
      iconTheme: WidgetStateProperty.resolveWith<IconThemeData>((
        Set<WidgetState> states,
      ) {
        final bool selected = states.contains(WidgetState.selected);
        return IconThemeData(
          size: 24,
          color: selected ? colors.onPrimaryContainer : colors.onSurfaceVariant,
        );
      }),
      // 文字颜色与字重同样跟随选中态。
      labelTextStyle: WidgetStateProperty.resolveWith<TextStyle?>((
        Set<WidgetState> states,
      ) {
        final bool selected = states.contains(WidgetState.selected);
        return text.labelMedium?.copyWith(
          color: selected ? colors.onSurface : colors.onSurfaceVariant,
          fontWeight: FontWeight.w500,
        );
      }),
      overlayColor: WidgetStatePropertyAll<Color>(overlay),
    ),
    segmentedButtonTheme: SegmentedButtonThemeData(
      style: ButtonStyle(
        // 分段按钮：三个状态各自的底色——禁用灰、选中容器色、常态低表面。
        backgroundColor: WidgetStateProperty.resolveWith<Color>((
          Set<WidgetState> states,
        ) {
          if (states.contains(WidgetState.disabled)) {
            return colors.onSurface.withValues(alpha: 0.12);
          }
          if (states.contains(WidgetState.selected)) {
            return colors.primaryContainer;
          }
          return colors.surfaceContainerLow;
        }),
        // 前景色与前一条对应：禁用半透明、选中容器前景、常态普通文字。
        foregroundColor: WidgetStateProperty.resolveWith<Color>((
          Set<WidgetState> states,
        ) {
          if (states.contains(WidgetState.disabled)) {
            return colors.onSurface.withValues(alpha: 0.38);
          }
          if (states.contains(WidgetState.selected)) {
            return colors.onPrimaryContainer;
          }
          return colors.onSurface;
        }),
        side: WidgetStatePropertyAll<BorderSide>(
          BorderSide(color: colors.outline),
        ),
        shape: WidgetStatePropertyAll<OutlinedBorder>(
          RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(_radiusChip),
          ),
        ),
        overlayColor: WidgetStatePropertyAll<Color>(overlay),
      ),
    ),
    popupMenuTheme: PopupMenuThemeData(
      // 弹出菜单：低容器底 + 轻阴影 + 卡片级圆角，浮起来但不高。
      color: colors.surfaceContainerLow,
      surfaceTintColor: transparent,
      shadowColor: const Color(0x24000000),
      elevation: 3,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(_radiusCard),
      ),
      menuPadding: const EdgeInsets.symmetric(vertical: 6),
    ),
    menuTheme: MenuThemeData(style: menuStyle),
    dropdownMenuTheme: DropdownMenuThemeData(menuStyle: menuStyle),
    // 对话框：与菜单同一套「低容器底 + 无着色 + 轻阴影」的扁平风格。
    dialogTheme: DialogThemeData(
      backgroundColor: colors.surfaceContainerLow,
      surfaceTintColor: transparent,
      shadowColor: const Color(0x24000000),
      elevation: 3,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(_radiusSheet),
      ),
      titleTextStyle: text.headlineSmall?.copyWith(
        color: colors.onSurface,
        fontWeight: FontWeight.w600,
      ),
      contentTextStyle: text.bodyMedium?.copyWith(color: colors.onSurfaceVariant),
    ),
    bottomSheetTheme: BottomSheetThemeData(
      // 底部弹层：只圆上方两个角，贴底而无阴影压边。
      backgroundColor: colors.surfaceContainerLow,
      surfaceTintColor: transparent,
      modalBackgroundColor: colors.surfaceContainerLow,
      shadowColor: const Color(0x24000000),
      elevation: 2,
      modalElevation: 2,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(_radiusSheet)),
      ),
      dragHandleColor: colors.outline,
    ),
    snackBarTheme: SnackBarThemeData(
      backgroundColor: colors.inverseSurface,
      // 提示是配角，字号比正文小一档，不抢页面内容的注意力。
      contentTextStyle: text.bodySmall?.copyWith(
        color: colors.onInverseSurface,
      ),
      actionTextColor: colors.inversePrimary,
      // 悬浮圆角条：不贴死屏幕底边，也不会盖住底部导航或列表最后一行。
      behavior: SnackBarBehavior.floating,
      elevation: 2,
      shape: RoundedRectangleBorder(borderRadius: controlRadius),
      insetPadding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
    ),
    dividerTheme: DividerThemeData(color: colors.outlineVariant),
    progressIndicatorTheme: ProgressIndicatorThemeData(
      color: colors.primary,
      linearTrackColor: colors.surfaceContainerHighest,
      circularTrackColor: transparent,
    ),
    datePickerTheme: DatePickerThemeData(
      backgroundColor: colors.surfaceContainerLow,
      surfaceTintColor: transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(_radiusSheet),
      ),
      // 标题区不铺色块：年份和日期直接放在白底上，整个选择器是平的，只有选中日是蓝色。
      headerBackgroundColor: transparent,
      headerForegroundColor: colors.onSurface,
      headerHeadlineStyle: text.headlineSmall?.copyWith(
        color: colors.onSurface,
        fontWeight: FontWeight.w600,
      ),
      headerHelpStyle: text.labelMedium?.copyWith(
        color: colors.onSurfaceVariant,
      ),
      // 星期与日期：星期用次要色，日期用正文色；日期格用统一的小圆角方块。
      weekdayStyle: text.bodySmall?.copyWith(color: colors.onSurfaceVariant),
      dayStyle: text.bodyMedium,
      dayShape: WidgetStatePropertyAll<OutlinedBorder?>(
        RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(_radiusChip),
        ),
      ),
      // 日期选中态：主色填底 + 主色上的前景；未选中透明底、普通文字色。
      dayBackgroundColor: WidgetStateProperty.resolveWith<Color>((
        Set<WidgetState> states,
      ) {
        return states.contains(WidgetState.selected)
            ? colors.primary
            : transparent;
      }),
      dayForegroundColor: WidgetStateProperty.resolveWith<Color>((
        Set<WidgetState> states,
      ) {
        return states.contains(WidgetState.selected)
            ? colors.onPrimary
            : colors.onSurface;
      }),
      // 今天：不填色，只加主色描边与主色文字 —— 和「已选中」区分开。
      todayBackgroundColor: WidgetStatePropertyAll<Color>(transparent),
      todayForegroundColor: WidgetStatePropertyAll<Color>(colors.primary),
      todayBorder: BorderSide(color: colors.primary),
      // 年份网格同理：选中的年份主色填底、反色文字；其余透明。
      yearBackgroundColor: WidgetStateProperty.resolveWith<Color>((
        Set<WidgetState> states,
      ) {
        return states.contains(WidgetState.selected)
            ? colors.primary
            : transparent;
      }),
      yearForegroundColor: WidgetStateProperty.resolveWith<Color>((
        Set<WidgetState> states,
      ) {
        return states.contains(WidgetState.selected)
            ? colors.onPrimary
            : colors.onSurface;
      }),
      dividerColor: colors.outlineVariant,
    ),
    // 时间选择器：低容器底 + 弹层圆角；表盘与选中块用更浅的容器色。
    timePickerTheme: TimePickerThemeData(
      backgroundColor: colors.surfaceContainerLow,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(_radiusSheet),
      ),
      dialBackgroundColor: colors.surfaceContainer,
      hourMinuteShape: RoundedRectangleBorder(
        borderRadius: controlRadius,
      ),
      dayPeriodShape: RoundedRectangleBorder(
        borderRadius: controlRadius,
      ),
    ),
    // 文本选择：光标与选择手柄用主色，选区用主色 22% 透明度，不遮挡可读性。
    textSelectionTheme: TextSelectionThemeData(
      cursorColor: colors.primary,
      selectionColor: colors.primary.withValues(alpha: 0.22),
      selectionHandleColor: colors.primary,
    ),
  );
}
// #endregion

// #region 首页工具图标分色
/// 一个工具图标的底色与前景色；两者成对给出，保证图标和底板始终是同一色相的深浅两档。
class AppToolTint {
  /// 构造：成对给出一组底色与前景色，保证图标与底板同色相不同深浅。
  const AppToolTint(this.background, this.foreground);

  /// 图标底板的淡色。
  final Color background;

  /// 图标本身的深色，在底板上有足够对比。
  final Color foreground;
}

// 同一工具的明暗两档配色，集中声明以便整体调色相时一眼看全。
class _ToolTintSpec {
  const _ToolTintSpec(this.light, this.dark);
  final AppToolTint light;
  final AppToolTint dark;
}

// 各工具各占一个色相，饱和度都压低到同一水平：并排时能区分，单独看又都属于「淡彩」。
// 只用于首页入口识别；各功能内部不用这些颜色，免得和记账红绿等语义色混用。
const Map<String, _ToolTintSpec> _toolTints = <String, _ToolTintSpec>{
  // 笔记：琥珀
  'notes': _ToolTintSpec(
    AppToolTint(Color(0xFFFBF0DC), Color(0xFFA9721F)),
    AppToolTint(Color(0xFF3A2E1A), Color(0xFFE8BE7A)),
  ),
  // 阅读：靛紫
  'ebook': _ToolTintSpec(
    AppToolTint(Color(0xFFECE8F8), Color(0xFF5D52B8)),
    AppToolTint(Color(0xFF2B2740), Color(0xFFB9B0F0)),
  ),
  // 时间：蓝（与应用强调色同族）
  'timer': _ToolTintSpec(
    AppToolTint(Color(0xFFE2EAF5), Color(0xFF3D66A0)),
    AppToolTint(Color(0xFF1E2B40), Color(0xFF9FBEE8)),
  ),
  // 打卡：绿
  'checkin': _ToolTintSpec(
    AppToolTint(Color(0xFFE0F1E6), Color(0xFF2B8656)),
    AppToolTint(Color(0xFF1B3226), Color(0xFF84D0A6)),
  ),
  // 浏览：青
  'browser': _ToolTintSpec(
    AppToolTint(Color(0xFFDDF1F2), Color(0xFF1F8489)),
    AppToolTint(Color(0xFF173335), Color(0xFF7FD3D6)),
  ),
  // 记账：玫红
  'ledger': _ToolTintSpec(
    AppToolTint(Color(0xFFF9E3E8), Color(0xFFBC4469)),
    AppToolTint(Color(0xFF3A212A), Color(0xFFF0A2B8)),
  ),
  // 计算：橙，和笔记的琥珀拉开一档明度，并排时不混
  'calc': _ToolTintSpec(
    AppToolTint(Color(0xFFFCEBDF), Color(0xFFB26A34)),
    AppToolTint(Color(0xFF3B2A1E), Color(0xFFEBB48A)),
  ),
  // 音乐：品红，和记账的玫红错开，偏粉紫一些便于首页并排辨认
  'music': _ToolTintSpec(
    AppToolTint(Color(0xFFF8E4F1), Color(0xFFA23E7C)),
    AppToolTint(Color(0xFF371F30), Color(0xFFE7A6CE)),
  ),
  // 休闲：紫罗兰，和阅读的靛蓝紫、音乐的品红拉开色相，游戏手柄图标更易辨认
  'leisure': _ToolTintSpec(
    AppToolTint(Color(0xFFEFE6F7), Color(0xFF7C4DAB)),
    AppToolTint(Color(0xFF2E2140), Color(0xFFC69EE8)),
  ),
};
// #endregion
