// ─────────────────────────────────────────────────────────────
// 职责：工具箱入口身份、顺序、首页布局、桌面图标与主题的纯值对象及转换规则。
// 对外入口：ToolboxTool、ToolboxPreferences、ToolboxAppearance、ToolboxLayout、
//           ToolboxLauncherIcon、ToolboxIconFit、ToolboxLauncher、toolboxTools。
// 取舍：只保存入口身份与自选快捷动作，不读取各功能数据库；集合防御性复制，不读时钟或 IO。
// ─────────────────────────────────────────────────────────────

import 'home_shortcut_domain.dart';

// #region 固定身份与描述
/// 稳定入口身份不依赖中文名称，改文案不会丢失已保存顺序。
class ToolboxTool {
  /// 名称和说明供首页及设置复用，避免两处入口发生歧义。
  const ToolboxTool(this.id, this.label, this.description);

  /// 本地设置中的稳定键，不用于跨模块数据库关联。
  final String id;

  /// 首页和排序页使用同一中文名称。
  final String label;

  /// 只说明工具职责，不暴露笔记或财务等业务数据。
  final String description;
}

/// 平级入口顺序：旧入口保持原始相对顺序，新工具一律往末尾追加（如休闲排在音乐之后），
/// 这样旧存档里的既有排序不受影响，归一化时只会往尾部补齐当前入口。
/// 旧通知及悬浮返回仍使用 /timer。
const List<ToolboxTool> toolboxTools = <ToolboxTool>[
  ToolboxTool('notes', '笔记', '记录文字与图片'),
  // 显示名称按用户要求精简；稳定身份继续用于原排序和系统回跳，改名不影响已存数据。
  ToolboxTool('ebook', '阅读', '阅读与停留统计'),
  ToolboxTool('timer', '时间', '日历、闹钟、倒计时、秒表'),
  // 显示名按用户要求改为「记忆」「上网」；稳定身份仍用 checkin/browser，
  // 旧排序、数据库与路由都不受影响。
  ToolboxTool('checkin', '记忆', '每日记录与分类'),
  ToolboxTool('browser', '上网', '网页、收藏与历史'),
  ToolboxTool('ledger', '记账', '收支、账户与模板'),
  // 计算：五个分页共用同一个纯计算层，不落库、不依赖其它工具。
  ToolboxTool('calc', '计算', '计算器、房贷、税率与换算'),
  // 音乐：本地音频导入、后台播放与可拖动悬浮窗；媒体库存在自己的 music.db。
  ToolboxTool('music', '音乐', '本地音乐与悬浮播放'),
  // 休闲：内置五子棋局域网联机游戏与本地 HTML 小游戏集合。
  ToolboxTool('leisure', '休闲', '内置小游戏与 HTML 小游戏'),
];

// #endregion

// #region 不可变设置与纯变换
/// 系统、浅色、深色使用纯枚举，domain 不依赖 Flutter ThemeMode。
enum ToolboxAppearance { system, light, dark }

/// 首页各入口的排列方式；只决定怎么排，不影响入口顺序和各功能页面。
enum ToolboxLayout {
  /// 每个工具一行：图标、名称、一行说明，基本一屏看全。
  list,

  /// 两列卡片：保留说明文字，行数随窗口宽度变化。
  cards,

  /// 三列宫格：最紧凑，只放图标和名称。
  grid;

  /// 首页菜单和设置页共用同一份名称，避免两处叫法不一致。
  String get label => switch (this) {
    ToolboxLayout.list => '单列列表',
    ToolboxLayout.cards => '两列卡片',
    ToolboxLayout.grid => '三列宫格',
  };

  /// 一句话说明取舍，帮助在切换前知道会少掉或多出什么信息。
  String get description => switch (this) {
    ToolboxLayout.list => '每个工具一行，带说明，基本一屏看全',
    ToolboxLayout.cards => '卡片带说明，随宽度排两到三列',
    ToolboxLayout.grid => '只放图标和名称，最紧凑',
  };
}

// #region 首页自定义
/// 首页模块身份：只决定首页展示哪些区块以及上下顺序，不影响工具本身。
enum ToolboxHomeSection {
  assistant('assistant', '智能助手主卡', '顶部「MingYp 智能助手」大卡与「开始对话」按钮'),
  support('support', '赞赏码与好友码', '两张并排二维码卡片与感谢副句'),
  shortcuts('shortcuts', '快捷操作', '自选的一键操作入口，最多三项'),
  commonTools('commonTools', '常用工具', '常用工具入口，可自选显示哪些工具');

  /// 构造：稳定身份、中文名与设置页说明。
  const ToolboxHomeSection(this.id, this.label, this.description);

  /// 存档身份，改文案不影响已保存顺序。
  final String id;

  /// 首页自定义页显示的中文名。
  final String label;

  /// 说明这个模块在首页展示什么。
  final String description;
}

/// 首页常用工具的展示样式：圆形水晶图标宫格，或带一句话说明的卡片。
enum ToolboxHomeToolStyle {
  grid('宫格', '圆形水晶图标 + 名称，紧凑'),
  cards('卡片', '图标 + 名称 + 一句话说明');

  /// 构造：中文名与说明。
  const ToolboxHomeToolStyle(this.label, this.description);

  /// 设置页显示的名称。
  final String label;

  /// 设置页显示的一句话说明。
  final String description;
}
// #endregion

// #region 桌面入口外观
/// 内置桌面图标。每个值有一个 [id]（下划线风格），它同时是安卓资源名 `ic_launcher_<id>`、
/// 原生入口别名和预览图文件名，三处靠同一个字符串对应；新增图标时按这个 id 把三处一起加上即可。
/// 枚举名本身遵循 Dart 的小驼峰规范，所以另设 [id] 而不直接用 name。
enum ToolboxLauncherIcon {
  dots,
  dotsDark,
  dotsLight,
  mono,
  monoDark,
  ring,
  grid,
  lines;

  /// 与安卓资源、原生别名、存档字段对应的名字；只有带后缀的三个与枚举名不同。
  String get id => switch (this) {
    ToolboxLauncherIcon.dotsDark => 'dots_dark',
    ToolboxLauncherIcon.dotsLight => 'dots_light',
    ToolboxLauncherIcon.monoDark => 'mono_dark',
    _ => name,
  };

  /// 设置页显示的中文名。
  String get label => switch (this) {
    ToolboxLauncherIcon.dots => '六点·雾蓝',
    ToolboxLauncherIcon.dotsDark => '六点·墨黑',
    ToolboxLauncherIcon.dotsLight => '六点·浅底',
    ToolboxLauncherIcon.mono => 'M 字·雾蓝',
    ToolboxLauncherIcon.monoDark => 'M 字·墨黑',
    ToolboxLauncherIcon.ring => '圆环·雾蓝',
    ToolboxLauncherIcon.grid => '四格·雾蓝',
    ToolboxLauncherIcon.lines => '横线·雾蓝',
  };

  /// 设置页预览图的路径；由开发脚本 make_launcher_icons.py 随图标一起生成，画面就是桌面可见区域。
  String get asset => 'assets/launcher/$id.png';
}

/// 导入的图片在图标里的摆放方式。
enum ToolboxIconFit {
  /// 裁切铺满：图片放大到铺满整块图标，四边会被桌面的形状裁掉一些。
  cover,

  /// 完整显示：整张图片缩进图标正中，四周留所选的底色，适合标志、头像这类不能裁的图。
  contain,
}

/// 桌面入口的样子：用哪套内置图标，是否另起了名称或换成了自己的图片。
/// 只保存设置值，不接触系统组件或图片文件本身；图片由平台层单独保管，这里只记「有没有」。
class ToolboxLauncher {
  /// 默认是第一套内置图标、默认名称，也就是普通的真实应用图标。
  const ToolboxLauncher({
    this.icon = ToolboxLauncherIcon.dots,
    this.name = '',
    this.hasImage = false,
    this.fit = ToolboxIconFit.cover,
    this.background = 0xFFF6F7F9,
  });

  /// 选中的内置图标；自定义了名称但没有换图时，快捷方式也用这套图。
  final ToolboxLauncherIcon icon;

  /// 自己起的桌面名称；空串表示沿用应用默认名称。
  final String name;

  /// 是否已导入图片并用作图标。图片文件本身不在设置里，只在这里记一个开关。
  final bool hasImage;

  /// 导入图片的摆放方式，只在 [hasImage] 为真时有意义。
  final ToolboxIconFit fit;

  /// 「完整显示」时图标四周的底色，ARGB 整数而不是 Flutter 的 Color，保持本类不依赖界面库。
  final int background;

  /// 去掉首尾空白后的桌面名称；为空表示用默认名称。
  String get displayName => name.trim();

  /// 只要改了名称或换了图片，桌面入口就不能再用真实应用图标，而要换成自定义快捷方式。
  bool get isCustom => displayName.isNotEmpty || hasImage;

  /// 纯复制只改指定字段。
  ToolboxLauncher copyWith({
    ToolboxLauncherIcon? icon,
    String? name,
    bool? hasImage,
    ToolboxIconFit? fit,
    int? background,
  }) => ToolboxLauncher(
    icon: icon ?? this.icon,
    name: name ?? this.name,
    hasImage: hasImage ?? this.hasImage,
    fit: fit ?? this.fit,
    background: background ?? this.background,
  );

  /// 明列全部字段，读写用同一组键。图标用 [ToolboxLauncherIcon.id] 存档，与原生层的名字一致。
  Map<String, Object?> toJson() => <String, Object?>{
    'icon': icon.id,
    'name': name,
    'hasImage': hasImage,
    'fit': fit.name,
    'background': background,
  };

  /// 认不出的图标或摆放方式明确报错，不悄悄换成默认值后把原设置覆盖掉。
  factory ToolboxLauncher.fromJson(Map<String, Object?> json) {
    final ToolboxLauncherIcon? icon = ToolboxLauncherIcon.values
        .where((ToolboxLauncherIcon value) => value.id == json['icon'])
        .firstOrNull;
    final ToolboxIconFit? fit = ToolboxIconFit.values
        .where((ToolboxIconFit value) => value.name == json['fit'])
        .firstOrNull;
    final Object? background = json['background'];
    if (icon == null || fit == null || background is! int) {
      // 三个字段缺一不可：缺任一就无法还原出有效的桌面图标配置。
      throw const FormatException('桌面图标设置无法识别');
    }
    return ToolboxLauncher(
      icon: icon,
      name: json['name'] is String ? json['name'] as String : '',
      hasImage: json['hasImage'] == true,
      fit: fit,
      background: background,
    );
  }
}
// #endregion

/// 保存壳层设置，不聚合各功能数据，也不记录时间和访问次数。
class ToolboxPreferences {
  /// 构造时保证入口顺序只含合法工具，并为缺失的当前工具补齐位置。
  ToolboxPreferences({
    this.appearance = ToolboxAppearance.system,
    this.layout = ToolboxLayout.list,
    this.launcher = const ToolboxLauncher(),
    Iterable<String> order = const <String>[],
    Iterable<String> shortcuts = const <String>[],
    Iterable<String>? homeSections,
    Iterable<String>? commonTools,
    this.commonToolsDefault = true,
    this.homeToolColumns = 3,
    this.homeToolStyle = ToolboxHomeToolStyle.grid,
    this.homeGreetingName = '',
    this.hdrHighlightsEnabled = true,
    this.hdrDockBrightness = 0.30,
    this.hdrCardBrightness = 0.50,
    this.dockLensTransparency = 0.80,
  }) : order = List<String>.unmodifiable(
         _normalize(order, appendMissing: true),
       ),
       shortcuts = List<String>.unmodifiable(normalizeHomeShortcuts(shortcuts)),
       homeSections = List<String>.unmodifiable(
         _normalizeHomeSections(homeSections),
       ),
       commonTools = List<String>.unmodifiable(
         _normalizeCommonTools(commonTools),
       );

  /// 默认跟随系统，不影响阅读页独立的纸面主题。
  final ToolboxAppearance appearance;

  /// 工具页入口的排列方式；默认单列列表，用户在工具页菜单或设置页切换后保存。
  final ToolboxLayout layout;

  /// 桌面图标与名称；默认是内置图标加应用默认名称。
  final ToolboxLauncher launcher;

  /// 固定全部入口的展示顺序，不能通过排序隐藏工具。
  final List<String> order;

  /// 用户自选的首页快捷动作身份；默认空表示不显示快捷区。
  final List<String> shortcuts;

  /// 首页展示哪些模块以及上下顺序（存 [ToolboxHomeSection.id]）；空列表表示首页不展示任何模块。
  final List<String> homeSections;

  /// 首页常用工具自选列表（存工具 ID）；显示顺序跟随 [order]。
  final List<String> commonTools;

  /// 常用工具是否仍为默认（跟随工具顺序取前 6 个）；用户自选后为 false。
  final bool commonToolsDefault;

  /// 首页常用工具宫格列数，仅允许 2 或 3。
  final int homeToolColumns;

  /// 首页常用工具展示样式：宫格或卡片。
  final ToolboxHomeToolStyle homeToolStyle;

  /// 首页问候语自定义称呼；空串表示跟随桌面名称（未设置则用 MingYp）。
  final String homeGreetingName;

  /// HDR 玻璃高光总开关；关闭时玻璃边缘与浮起透镜高光回到基础亮度。
  final bool hdrHighlightsEnabled;

  /// 底栏玻璃高光亮度 0..1：作用于底部导航底座与浮起透镜的边缘高光/色散强度。
  final double hdrDockBrightness;

  /// 玻璃卡片高光亮度 0..1：作用于首页助手卡、二维码卡、对话卡与工具格等玻璃面板。
  final double hdrCardBrightness;

  /// 底栏拖动浮起胶囊的透明度 0..1：1 为最透明（只留折射与高光），0 为近乎不透明的乳白玻璃。
  final double dockLensTransparency;

  /// 纯复制只修改指定字段，操作失败时原快照仍可安全展示。
  ToolboxPreferences copyWith({
    ToolboxAppearance? appearance,
    ToolboxLayout? layout,
    ToolboxLauncher? launcher,
    Iterable<String>? order,
    Iterable<String>? shortcuts,
    Iterable<String>? homeSections,
    Iterable<String>? commonTools,
    bool? commonToolsDefault,
    int? homeToolColumns,
    ToolboxHomeToolStyle? homeToolStyle,
    String? homeGreetingName,
    bool? hdrHighlightsEnabled,
    double? hdrDockBrightness,
    double? hdrCardBrightness,
    double? dockLensTransparency,
  }) => ToolboxPreferences(
    appearance: appearance ?? this.appearance,
    layout: layout ?? this.layout,
    launcher: launcher ?? this.launcher,
    order: order ?? this.order,
    shortcuts: shortcuts ?? this.shortcuts,
    homeSections: homeSections ?? this.homeSections,
    commonTools: commonTools ?? this.commonTools,
    commonToolsDefault: commonToolsDefault ?? this.commonToolsDefault,
    homeToolColumns: homeToolColumns ?? this.homeToolColumns,
    homeToolStyle: homeToolStyle ?? this.homeToolStyle,
    homeGreetingName: homeGreetingName ?? this.homeGreetingName,
    hdrHighlightsEnabled: hdrHighlightsEnabled ?? this.hdrHighlightsEnabled,
    hdrDockBrightness: hdrDockBrightness ?? this.hdrDockBrightness,
    hdrCardBrightness: hdrCardBrightness ?? this.hdrCardBrightness,
    dockLensTransparency: dockLensTransparency ?? this.dockLensTransparency,
  );

  /// 明列版本和合法字段，后续新增工具可由归一化补齐而不重置已有排序。
  Map<String, Object?> toJson() => <String, Object?>{
    'version': 1,
    'appearance': appearance.name,
    'layout': layout.name,
    'launcher': launcher.toJson(),
    'order': order,
    'shortcuts': shortcuts,
    // 首页自定义字段都是后加的：旧版本读新存档会忽略这些键，因此版本号保持 1。
    'homeSections': homeSections,
    'commonTools': commonTools,
    'commonToolsDefault': commonToolsDefault,
    'homeToolColumns': homeToolColumns,
    'homeToolStyle': homeToolStyle.name,
    'homeGreetingName': homeGreetingName,
    // HDR 玻璃高光设置同样是后加字段：旧版本读新存档会忽略，版本号保持 1。
    'hdrHighlightsEnabled': hdrHighlightsEnabled,
    'hdrDockBrightness': hdrDockBrightness,
    'hdrCardBrightness': hdrCardBrightness,
    'dockLensTransparency': dockLensTransparency,
  };

  /// 持久化损坏明确抛错，不能静默覆盖无法解读的旧设置。
  factory ToolboxPreferences.fromJson(Map<String, Object?> json) {
    if (json['version'] != 1 || json['order'] is! List) {
      throw const FormatException('工具箱设置格式不支持');
    }
    // 旧存档可能仍带 recent 使用记录；首页已不展示该功能，因此忽略旧键且保存时自然淘汰。
    final ToolboxAppearance appearance = switch (json['appearance']) {
      'system' => ToolboxAppearance.system,
      'light' => ToolboxAppearance.light,
      'dark' => ToolboxAppearance.dark,
      _ => throw const FormatException('工具箱主题设置无法识别'),
    };
    // 布局是后加的字段：旧存档没有这一项时用默认值；有值却认不出来时明确报错，不悄悄改写。
    // 版本号保持 1 是因为旧版本读新存档只会忽略这一项，不构成需要迁移的破坏性变化。
    final ToolboxLayout layout;
    if (json['layout'] == null) {
      layout = ToolboxLayout.list;
    } else {
      layout = switch (json['layout']) {
        'list' => ToolboxLayout.list,
        'cards' => ToolboxLayout.cards,
        'grid' => ToolboxLayout.grid,
        _ => throw const FormatException('工具箱首页布局无法识别'),
      };
    }
    // 桌面图标同样是后加的字段：旧存档没有这一项时保持默认的内置图标，不改动用户桌面上已有的样子。
    final ToolboxLauncher launcher;
    if (json['launcher'] == null) {
      launcher = const ToolboxLauncher();
      // 旧格式里 launcher 是对象；没有则用默认配置，而不是让整份设置失效。
    } else if (json['launcher'] is Map<String, Object?>) {
      launcher = ToolboxLauncher.fromJson(
        json['launcher']! as Map<String, Object?>,
      );
    } else {
      throw const FormatException('桌面图标设置格式不正确');
    }
    final List<dynamic> order = json['order'] as List<dynamic>;
    // 快捷动作是后加字段：旧存档没有时用空列表，不替用户默认选择任何动作。
    final List<dynamic> shortcuts = json['shortcuts'] is List
        ? (json['shortcuts'] as List<dynamic>)
        : const <dynamic>[];
    if (order.any((dynamic id) => id is! String) ||
        shortcuts.any((dynamic id) => id is! String)) {
      throw const FormatException('工具入口身份格式不正确');
    }
    // 首页模块列表是后加字段：旧存档没有时保持 null，由构造器补成全部模块。
    final Object? rawSections = json['homeSections'];
    final List<String>? homeSections;
    if (rawSections == null) {
      homeSections = null;
    } else if (rawSections is List) {
      // 模块身份必须是字符串，混入其它类型说明存档损坏，明确报错不静默丢弃。
      if (rawSections.any((dynamic id) => id is! String)) {
        throw const FormatException('首页模块设置格式不正确');
      }
      homeSections = rawSections.cast<String>();
    } else {
      throw const FormatException('首页模块设置格式不正确');
    }
    // 常用工具自选列表同样为后加字段：旧存档没有时保持 null，由构造器归一化为空表。
    final Object? rawCommonTools = json['commonTools'];
    final List<String>? commonTools;
    if (rawCommonTools == null) {
      commonTools = null;
    } else if (rawCommonTools is List) {
      if (rawCommonTools.any((dynamic id) => id is! String)) {
        throw const FormatException('常用工具设置格式不正确');
      }
      commonTools = rawCommonTools.cast<String>();
    } else {
      throw const FormatException('常用工具设置格式不正确');
    }
    // 其余首页自定义字段缺省时取默认值；有值但认不出来时明确报错，不悄悄改写。
    final Object? rawCommonToolsDefault = json['commonToolsDefault'];
    if (rawCommonToolsDefault != null && rawCommonToolsDefault is! bool) {
      throw const FormatException('常用工具默认设置格式不正确');
    }
    final Object? rawColumns = json['homeToolColumns'];
    final int homeToolColumns;
    if (rawColumns == null) {
      homeToolColumns = 3;
    } else if (rawColumns == 2 || rawColumns == 3) {
      homeToolColumns = rawColumns as int;
    } else {
      throw const FormatException('首页宫格列数无法识别');
    }
    final Object? rawStyle = json['homeToolStyle'];
    final ToolboxHomeToolStyle homeToolStyle;
    if (rawStyle == null) {
      homeToolStyle = ToolboxHomeToolStyle.grid;
    } else {
      homeToolStyle = switch (rawStyle) {
        'grid' => ToolboxHomeToolStyle.grid,
        'cards' => ToolboxHomeToolStyle.cards,
        _ => throw const FormatException('首页展示样式无法识别'),
      };
    }
    final Object? rawGreetingName = json['homeGreetingName'];
    if (rawGreetingName != null && rawGreetingName is! String) {
      throw const FormatException('首页称呼格式不正确');
    }
    // HDR 玻璃高光设置：缺省时取默认值（开启、底栏 30%、卡片 50%）；类型不对明确报错。
    final Object? rawHdrEnabled = json['hdrHighlightsEnabled'];
    if (rawHdrEnabled != null && rawHdrEnabled is! bool) {
      throw const FormatException('HDR 玻璃高光设置格式不正确');
    }
    final Object? rawHdrDock = json['hdrDockBrightness'];
    if (rawHdrDock != null && rawHdrDock is! num) {
      throw const FormatException('底栏玻璃高光亮度格式不正确');
    }
    final Object? rawHdrCard = json['hdrCardBrightness'];
    if (rawHdrCard != null && rawHdrCard is! num) {
      throw const FormatException('玻璃卡片高光亮度格式不正确');
    }
    final Object? rawLensTransparency = json['dockLensTransparency'];
    if (rawLensTransparency != null && rawLensTransparency is! num) {
      throw const FormatException('拖动胶囊透明度格式不正确');
    }
    return ToolboxPreferences(
      appearance: appearance,
      layout: layout,
      launcher: launcher,
      order: order.cast<String>(),
      shortcuts: shortcuts.cast<String>(),
      homeSections: homeSections,
      commonTools: commonTools,
      commonToolsDefault: rawCommonToolsDefault != false,
      homeToolColumns: homeToolColumns,
      homeToolStyle: homeToolStyle,
      homeGreetingName: rawGreetingName == null ? '' : rawGreetingName as String,
      hdrHighlightsEnabled: rawHdrEnabled != false,
      hdrDockBrightness: rawHdrDock == null
          ? 0.30
          : (rawHdrDock as num).toDouble().clamp(0.0, 1.0),
      hdrCardBrightness: rawHdrCard == null
          ? 0.50
          : (rawHdrCard as num).toDouble().clamp(0.0, 1.0),
      dockLensTransparency: rawLensTransparency == null
          ? 0.80
          : (rawLensTransparency as num).toDouble().clamp(0.0, 1.0),
    );
  }

  // 忽略已不存在的入口身份，但顺序总补齐全部入口，避免设置让工具无法打开。
  static List<String> _normalize(
    Iterable<String> ids, {
    bool appendMissing = false,
  }) {
    final Set<String> valid = toolboxTools
        .map((ToolboxTool tool) => tool.id)
        .toSet();
    final Set<String> seen = <String>{};
    final List<String> result = <String>[];
    for (final String id in ids) {
      if (valid.contains(id) && seen.add(id)) result.add(id);
    }
    if (appendMissing) {
      for (final ToolboxTool tool in toolboxTools) {
        if (seen.add(tool.id)) result.add(tool.id);
      }
    }
    return result;
  }

  // 归一化首页模块：旧存档（null）默认展示全部模块；显式空列表表示首页不展示任何模块。
  static List<String> _normalizeHomeSections(Iterable<String>? ids) {
    if (ids == null) {
      return ToolboxHomeSection.values
          .map((ToolboxHomeSection section) => section.id)
          .toList();
    }
    final Set<String> valid = ToolboxHomeSection.values
        .map((ToolboxHomeSection section) => section.id)
        .toSet();
    final Set<String> seen = <String>{};
    final List<String> result = <String>[];
    for (final String id in ids) {
      if (valid.contains(id) && seen.add(id)) result.add(id);
    }
    return result;
  }

  // 归一化常用工具自选：只保留合法工具 ID 并去重，显示顺序由工具顺序决定。
  static List<String> _normalizeCommonTools(Iterable<String>? ids) {
    if (ids == null) return const <String>[];
    final Set<String> valid = toolboxTools
        .map((ToolboxTool tool) => tool.id)
        .toSet();
    final Set<String> seen = <String>{};
    final List<String> result = <String>[];
    for (final String id in ids) {
      if (valid.contains(id) && seen.add(id)) result.add(id);
    }
    return result;
  }
}
// #endregion
