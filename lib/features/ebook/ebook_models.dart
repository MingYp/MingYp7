// ─────────────────────────────────────────────────────────────
// 职责：书架状态、全局阅读设置、书签与正文包的纯 Dart 值对象。
// 对外入口：BookReadState、BookSortOrder、EbookTheme、EbookReaderSettings、
//           EbookBookmark、EbookContent；不读取时钟、数据库或 Flutter 全局状态。
// 取舍：可变数据边界使用防御性复制，UI/仓库不能悄悄修改共享章节或设置。
// ─────────────────────────────────────────────────────────────

import 'ebook_domain.dart';
import 'ebook_features.dart';

// #region 书架与主题枚举
/// 阅读状态由用户手动设置，与页码进度独立，不自动把翻到末页当成已读。
enum BookReadState {
  /// 用户尚未开始或明确重新标为未读。
  unread,

  /// 用户手动标记为正在阅读。
  reading,

  /// 用户手动标记为已读，仍保留原阅读位置。
  finished;

  /// 列表/筛选使用同一中文名称。
  String get label => switch (this) {
    unread => '未读',
    reading => '在读',
    finished => '已读',
  };
}

/// 置顶永远优先，组内按这里选择的稳定顺序排列。
enum BookSortOrder {
  /// 默认延续旧书架的最近导入在前。
  imported,

  /// 优先最近阅读，没有记录时回退导入时间而不伪造阅读时间。
  recent,

  /// 按书名排列，同名以主键确定稳定顺序。
  title;

  /// 面向排序菜单的中文说明。
  String get label => switch (this) {
    imported => '导入时间',
    recent => '最近阅读',
    title => '书名',
  };
}

/// 仅影响阅读器，不改变整个工具箱主题；颜色作为纯整数不依赖 Flutter。
enum EbookTheme {
  /// 白色纸面，与普通阅读默认一致。
  paper,

  /// 暖色米黄纸面，不宣称具有医学护眼效果。
  sepia,

  /// 深色纸面供夜间阅读。
  night;

  /// 设置菜单与按钮采用统一名称。
  String get label => switch (this) {
    paper => '白纸',
    sepia => '米黄',
    night => '夜间',
  };

  /// 页面背景 ARGB，由 UI 层再转换为 Color。
  int get backgroundArgb => switch (this) {
    paper => 0xfffafafa,
    sepia => 0xfff4ecd8,
    night => 0xff171717,
  };

  /// 正文字色 ARGB，与背景作为固定配对保存。
  int get textArgb => switch (this) {
    paper => 0xff202020,
    sepia => 0xff3b3024,
    night => 0xffdedede,
  };
}
// #endregion

// #region 全局阅读设置
/// 所有书共用的不可变设置，默认沿用中字号与1.6行距，横向边距20；四边统一调节。
class EbookReaderSettings {
  /// 用户保存时由仓库调用 validate，构造器不读取宿主设置或执行副作用。
  const EbookReaderSettings({
    this.fontSize = 18,
    this.lineHeight = 1.6,
    this.margin = 20,
    this.theme = EbookTheme.paper,
    this.dim = 0,
    this.dailyGoalMinutes = 0,
    this.fontFamily = EbookFontFamily.system,
    this.paragraphSpacing = 0,
    this.firstLineIndent = false,
    this.insetTop = 20,
    this.insetBottom = 20,
    this.insetLeft = 20,
    this.insetRight = 20,
    this.pageTurnAnimation = EbookPageTurnAnimation.slide,
    this.tapZone = EbookTapZone.quarter,
    this.scrollMode = false,
    this.keepAwake = false,
    this.volumeKeyPaging = false,
    this.codeMonospace = true,
  });

  /// 正文字号，允许16..30逻辑像素。
  final double fontSize;

  /// 正文行距倍率，允许1.2..2.0。
  final double lineHeight;

  /// 正文四周页边距，允许8..32逻辑像素。
  final double margin;

  /// 阅读器局部主题。
  final EbookTheme theme;

  /// 阅读页亮度遮罩强度 0..0.65：只压暗正文区（不改系统亮度），0 表示不压暗。
  final double dim;

  /// 每日阅读时长目标（分钟）：0 表示不设目标，1..600 为设定值。
  final int dailyGoalMinutes;

  /// 正文字体族：系统/衬线/无衬线/等宽，用于技术书等宽显示（122）。
  final EbookFontFamily fontFamily;

  /// 段前间距（逻辑像素 0..24），仅影响富文本段落排版（26）。
  final double paragraphSpacing;

  /// 是否首行缩进两个字符（26）。
  final bool firstLineIndent;

  /// 四边独立页边距（逻辑像素 8..48）；margin 为兼容旧版的整体边距（26）。
  final double insetTop;
  final double insetBottom;
  final double insetLeft;
  final double insetRight;

  /// 翻页动画：滑动/淡入淡出/无动画（39）。
  final EbookPageTurnAnimation pageTurnAnimation;

  /// 点击翻页区域：四分/三分/左右半屏（39）。
  final EbookTapZone tapZone;

  /// 是否使用上下滚动阅读模式（23）。
  final bool scrollMode;

  /// 阅读时是否保持屏幕常亮（22）。
  final bool keepAwake;

  /// 是否允许音量键翻页（22）。
  final bool volumeKeyPaging;

  /// 技术书代码块是否用等宽字体显示（122）。
  final bool codeMonospace;

  /// 生成新设置而不影响对话框打开时持有的旧快照。
  EbookReaderSettings copyWith({
    double? fontSize,
    double? lineHeight,
    double? margin,
    EbookTheme? theme,
    double? dim,
    int? dailyGoalMinutes,
    EbookFontFamily? fontFamily,
    double? paragraphSpacing,
    bool? firstLineIndent,
    double? insetTop,
    double? insetBottom,
    double? insetLeft,
    double? insetRight,
    EbookPageTurnAnimation? pageTurnAnimation,
    EbookTapZone? tapZone,
    bool? scrollMode,
    bool? keepAwake,
    bool? volumeKeyPaging,
    bool? codeMonospace,
  }) => EbookReaderSettings(
    fontSize: fontSize ?? this.fontSize,
    lineHeight: lineHeight ?? this.lineHeight,
    margin: margin ?? this.margin,
    theme: theme ?? this.theme,
    dim: dim ?? this.dim,
    dailyGoalMinutes: dailyGoalMinutes ?? this.dailyGoalMinutes,
    fontFamily: fontFamily ?? this.fontFamily,
    paragraphSpacing: paragraphSpacing ?? this.paragraphSpacing,
    firstLineIndent: firstLineIndent ?? this.firstLineIndent,
    insetTop: insetTop ?? this.insetTop,
    insetBottom: insetBottom ?? this.insetBottom,
    insetLeft: insetLeft ?? this.insetLeft,
    insetRight: insetRight ?? this.insetRight,
    pageTurnAnimation: pageTurnAnimation ?? this.pageTurnAnimation,
    tapZone: tapZone ?? this.tapZone,
    scrollMode: scrollMode ?? this.scrollMode,
    keepAwake: keepAwake ?? this.keepAwake,
    volumeKeyPaging: volumeKeyPaging ?? this.volumeKeyPaging,
    codeMonospace: codeMonospace ?? this.codeMonospace,
  );

  /// 发布构建仍显式拒绝无效范围，不把输入静默截成不同参数。
  void validate() {
    // 任一项越界或非有限都抛错，调用方需先修正再保存，不静默截断。
    if (!fontSize.isFinite ||
        fontSize < 16 ||
        fontSize > 30 ||
        !lineHeight.isFinite ||
        lineHeight < 1.2 ||
        lineHeight > 2.0 ||
        !margin.isFinite ||
        margin < 8 ||
        margin > 32 ||
        !dim.isFinite ||
        dim < 0 ||
        dim > 0.65 ||
        dailyGoalMinutes < 0 ||
        dailyGoalMinutes > 600 ||
        paragraphSpacing < 0 ||
        paragraphSpacing > 24 ||
        insetTop < 8 ||
        insetTop > 48 ||
        insetBottom < 8 ||
        insetBottom > 48 ||
        insetLeft < 8 ||
        insetLeft > 48 ||
        insetRight < 8 ||
        insetRight > 48) {
      throw ArgumentError('阅读设置超出字号、行距或页边距允许范围');
    }
  }

  /// SQLite保存使用基本值，主题用名称而不是易随枚举顺序改变的序号。
  Map<String, Object?> toMap() => <String, Object?>{
    'font_size': fontSize,
    'line_height': lineHeight,
    'margin': margin,
    'theme': theme.name,
    'dim': dim,
    'daily_goal_minutes': dailyGoalMinutes,
  };

  /// 新增排版/翻页偏好单独存为 JSON，避免改动 reader_settings 的固定列结构。
  Map<String, Object?> toExtraMap() => <String, Object?>{
    'fontFamily': fontFamily.name,
    'paragraphSpacing': paragraphSpacing,
    'firstLineIndent': firstLineIndent,
    'insetTop': insetTop,
    'insetBottom': insetBottom,
    'insetLeft': insetLeft,
    'insetRight': insetRight,
    'pageTurnAnimation': pageTurnAnimation.name,
    'tapZone': tapZone.name,
    'scrollMode': scrollMode,
    'keepAwake': keepAwake,
    'volumeKeyPaging': volumeKeyPaging,
    'codeMonospace': codeMonospace,
  };

  /// 缺失或损坏的单项回退默认值，不让一个设置坏值导致所有旧书无法打开。
  factory EbookReaderSettings.fromMap(
    Map<String, Object?> map, {
    Map<String, Object?> extra = const <String, Object?>{},
  }) {
    /// 读一个数值项：类型不对、非有限值或超出范围时一律回退默认值。
    ///
    /// 逐个字段独立兜底，而不是整份设置判废——
   double number(String key, double fallback, double min, double max) {
      final Object? raw = map[key];
      if (raw is! num) return fallback; // 缺失或类型不对时使用默认值
      final double value = raw.toDouble();
      return value.isFinite && value >= min && value <= max ? value : fallback;
    }

    return EbookReaderSettings(
      fontSize: number('font_size', 18, 16, 30),
      lineHeight: number('line_height', 1.6, 1.2, 2.0),
      margin: number('margin', 20, 8, 32),
      dim: number('dim', 0, 0, 0.65),
      dailyGoalMinutes: switch (map['daily_goal_minutes']) {
        final int value when value >= 0 && value <= 600 => value, // 合法分钟数直接采用
        _ => 0, // 缺失、非法或越界按不设目标处理
      },
      fontFamily: switch (extra['fontFamily']) {
        'serif' => EbookFontFamily.serif, // 衬线字体还原
        'sans' => EbookFontFamily.sans, // 无衬线字体还原
        'mono' => EbookFontFamily.mono, // 等宽字体还原
        _ => EbookFontFamily.system, // 未知字体名回退系统默认
      },
      paragraphSpacing: numberFrom(extra, 'paragraphSpacing', 0, 0, 24),
      firstLineIndent: extra['firstLineIndent'] == true,
      insetTop: numberFrom(extra, 'insetTop', 20, 8, 48),
      insetBottom: numberFrom(extra, 'insetBottom', 20, 8, 48),
      insetLeft: numberFrom(extra, 'insetLeft', 20, 8, 48),
      insetRight: numberFrom(extra, 'insetRight', 20, 8, 48),
      pageTurnAnimation: switch (extra['pageTurnAnimation']) {
        'fade' => EbookPageTurnAnimation.fade, // 淡入淡出动画还原
        'none' => EbookPageTurnAnimation.none, // 无动画还原
        _ => EbookPageTurnAnimation.slide, // 未知动画名回退滑动
      },
      tapZone: switch (extra['tapZone']) {
        'thirds' => EbookTapZone.thirds, // 三分区域还原
        'halves' => EbookTapZone.halves, // 半屏区域还原
        _ => EbookTapZone.quarter, // 未知区域名回退四分
      },
      scrollMode: extra['scrollMode'] == true,
      keepAwake: extra['keepAwake'] == true,
      volumeKeyPaging: extra['volumeKeyPaging'] == true,
      codeMonospace: extra['codeMonospace'] != false,
      theme: EbookTheme.values.firstWhere(
        (EbookTheme item) => item.name == map['theme'],
        orElse: () => EbookTheme.paper,
      ),
    );
  }

  /// 从扩展偏好映射读取数值；局部函数 number 只覆盖固定列，这里单独处理新字段。
  static double numberFrom(
    Map<String, Object?> map,
    String key,
    double fallback,
    double min,
    double max,
  ) {
    // 类型不对或非有限值回退默认值。
    final Object? raw = map[key];
    if (raw is! num) return fallback; // 非数值字段回退默认值
    final double value = raw.toDouble();
    return value.isFinite && value >= min && value <= max ? value : fallback;
  }
}

// #region 阅读排版与翻页偏好枚举
/// 正文字体族：系统默认、衬线、无衬线、等宽（技术书代码区分显示）。
enum EbookFontFamily {
  /// 跟随系统正文默认字体。
  system,

  /// 衬线字体（适合长文小说）。
  serif,

  /// 无衬线字体（适合屏幕阅读）。
  sans,

  /// 等宽字体（适合技术书正文/代码）。
  mono,
}

/// 翻页动画类型：左右滑动、淡入淡出、无动画。
enum EbookPageTurnAnimation {
  /// 默认横向滑动。
  slide,

  /// 淡入淡出（无横向位移）。
  fade,

  /// 无动画直接切换。
  none,
}

/// 点击翻页区域：四分屏（中间点击唤工具栏）、三分屏、左右半屏。
enum EbookTapZone {
  /// 屏幕左右各 1/4 点击翻页，中间区域唤工具栏。
  quarter,

  /// 屏幕左右各 1/3 点击翻页。
  thirds,

  /// 屏幕左右各 1/2 点击翻页（无工具栏点击区）。
  halves,
}
// #endregion
// #endregion

// #region 书签与加载结果
/// 书签保存章节与UTF16原文位置，不保存容易随排版改变的页号。
class EbookBookmark {
  /// 所有字段只读，改备注或删除须显式调用仓库。
  const EbookBookmark({
    required this.id,
    required this.bookId,
    required this.chapterIndex,
    required this.offset,
    required this.label,
    required this.createdAt,
  });

  /// 书签主键。
  final int id;

  /// 所属书籍主键，删除书时只清理这本书的书签。
  final int bookId;

  /// 增强正文中的章节下标。
  final int chapterIndex;

  /// 章内 canonical 原文 UTF16 偏移，包含章节标题。
  final int offset;

  /// 用户可编辑的备注；默认名称由仓库明确提供。
  final String label;

  /// 真实添加时刻，只用于展示，不参与定位。
  final DateTime createdAt;

  /// 从数据库字段恢复值，不转换或推测正文位置。
  factory EbookBookmark.fromMap(Map<String, Object?> map) => EbookBookmark(
    id: map['id'] as int,
    bookId: map['book_id'] as int,
    chapterIndex: map['chapter_index'] as int,
    offset: map['char_offset'] as int,
    label: map['label'] as String,
    createdAt: DateTime.fromMillisecondsSinceEpoch(map['created_at'] as int),
  );
}

/// 一次正文加载的不可变包；旧章节仅用于首次迁移旧页号，不作为新阅读内容。
class EbookContent {
  /// 复制列表而不是章节文本，既隔离外部修改又避免整本书反复复制字符串。
  EbookContent({
    required List<EbookChapter> chapters,
    List<EbookChapter>? legacyChapters,
    Map<int, List<EbookRichBlock>>? richChapters,
  }) : chapters = List<EbookChapter>.unmodifiable(chapters),
       legacyChapters = legacyChapters == null
           ? null
           : List<EbookChapter>.unmodifiable(legacyChapters),
       richChapters = richChapters == null
           ? null
           : Map<int, List<EbookRichBlock>>.unmodifiable({
               for (final MapEntry<int, List<EbookRichBlock>> item
                   in richChapters.entries)
                 item.key: List<EbookRichBlock>.unmodifiable(item.value),
             });

  /// 当前增强解析的章节，搜索/分页/书签必须共用这一份 canonical 内容。
  final List<EbookChapter> chapters;

  /// 仅旧书缺字符锚点时附带，以旧规则测量页号后再匹配到新正文。
  final List<EbookChapter>? legacyChapters;

  /// 图文显示只增加零字符图片引用和基本格式，文字范围仍对应chapters中的原文。
  final Map<int, List<EbookRichBlock>>? richChapters;
}
// #endregion
