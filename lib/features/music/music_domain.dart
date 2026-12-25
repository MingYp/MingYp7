// ─────────────────────────────────────────────────────────────
// 文件：lib/features/music/music_domain.dart
// 职责：音乐工具的纯数据模型与纯函数——歌曲元数据、播放模式、悬浮样式、
//       文件名解析与时长格式化；不读写文件、不依赖 Flutter、不访问平台通道。
// 对外入口：MusicTrack、MusicOverlayStyle、MusicPlayMode、allowedMusicExtensions、
//           parseTrackFileName、formatMusicDuration、sanitizeMusicFileName、
//           isMp3MusicPath、musicMp3ExportFileName、MusicExportResult。
// 取舍：播放状态与媒体库持久化分别放在控制器和仓库里，本文件只保留可单测的值对象；
//       文件名字段只作为缺少标签时的兜底，不把猜测结果写回用户文件。
// ─────────────────────────────────────────────────────────────

import 'package:path/path.dart' as p;

// #region 导入范围
/// 允许导入的音频扩展名；与系统文件选择器的过滤条件保持同一份来源。
///
/// 这里只列 Android 媒体播放器常见且不需要额外解码库的格式：
/// mp3、flac、m4a、aac、wav、ogg、opus。选择器之外的文件即使被手动改名，
/// 导入时仍会再校验一次，避免把图片或文档复制进音乐目录。
const List<String> allowedMusicExtensions = <String>[
  'mp3',
  'flac',
  'm4a',
  'aac',
  'wav',
  'ogg',
  'opus',
];

/// 判断路径或文件名是否在允许导入的音频范围内。
///
/// 只比较扩展名，不读取文件头：用户从系统选择器选中的文件本身已由系统
/// 按 MIME 过滤，这里再挡一次是为了防止旧存档或手工改名的路径混入。
bool isAllowedMusicFile(String name) {
  final String extension = p.extension(name).replaceFirst('.', '').toLowerCase();
  return allowedMusicExtensions.contains(extension);
}
// #endregion

// #region 歌曲模型
/// 一首已导入到应用私有目录的歌曲。
///
/// [path] 指向应用自己的副本，不引用系统选择器返回的临时路径；
/// [lrc] 保存用户显式导入的歌词正文，悬浮歌词直接读这份文本，不再依赖外部文件。
/// [id] 为 0 表示尚未写入数据库，插入成功后由仓库回填。
class MusicTrack {
  /// 构造一首歌曲；所有文本字段都允许为空，展示时由 getter 统一兜底。
  const MusicTrack({
    required this.id,
    required this.path,
    required this.title,
    required this.artist,
    required this.album,
    required this.durationMs,
    required this.coverPath,
    required this.lrc,
    required this.addedAt,
  });

  /// 数据库主键；0 表示还没落库。
  final int id;

  /// 应用私有目录里的音频文件绝对路径。
  final String path;

  /// 歌曲名；标签缺失时来自文件名解析。
  final String title;

  /// 歌手名；标签缺失时可能为空。
  final String artist;

  /// 专辑名；没有标签时为空。
  final String album;

  /// 时长毫秒；导入时由原生媒体检索器读取，读不到时为 0。
  final int durationMs;

  /// 封面图片的私有缓存路径；没有内嵌封面时为 null。
  final String? coverPath;

  /// 用户导入的 .lrc 歌词正文；没有歌词时为 null。
  final String? lrc;

  /// 导入时间毫秒，用作播放列表的稳定排序依据。
  final int addedAt;

  /// 列表主标题：标签和文件名都为空时给出可辨认的占位，而不是空白行。
  String get displayTitle => title.trim().isEmpty ? '未命名音频' : title.trim();

  /// 歌手展示名：缺少标签时统一显示「未知歌手」，避免不同页面各写一套兜底。
  String get displayArtist => artist.trim().isEmpty ? '未知歌手' : artist.trim();

  /// 专辑展示名：没有专辑时返回空串，由调用方决定是否拼接分隔点。
  String get displayAlbum => album.trim();

  /// 列表副标题：有专辑时拼成「歌手 · 专辑」，否则只显示歌手。
  String get subtitle {
    final String albumName = displayAlbum;
    return albumName.isEmpty
        ? displayArtist
        : '$displayArtist · $albumName';
  }

  /// 转为数据库行；不包含 id，插入时由 SQLite 自增。
  Map<String, Object?> toDbMap() => <String, Object?>{
    'path': path,
    'title': title,
    'artist': artist,
    'album': album,
    'duration_ms': durationMs,
    'cover_path': coverPath,
    'lrc': lrc,
    'added_at': addedAt,
  };

  /// 转为传给原生的播放队列条目；原生只认识播放所需字段，不接触数据库 id。
  Map<String, Object?> toPlatformMap() => <String, Object?>{
    'path': path,
    'title': displayTitle,
    'artist': displayArtist,
    'album': displayAlbum,
    'durationMs': durationMs,
    'coverPath': coverPath,
    'lrc': lrc,
  };

  /// 从数据库行还原；旧库缺列或类型不符时退回安全默认值，不让单行坏数据阻断整个列表。
  factory MusicTrack.fromDb(Map<String, Object?> row) => MusicTrack(
    id: (row['id'] as num?)?.toInt() ?? 0,
    path: row['path'] as String? ?? '',
    title: row['title'] as String? ?? '',
    artist: row['artist'] as String? ?? '',
    album: row['album'] as String? ?? '',
    durationMs: (row['duration_ms'] as num?)?.toInt() ?? 0,
    coverPath: row['cover_path'] as String?,
    lrc: row['lrc'] as String?,
    addedAt: (row['added_at'] as num?)?.toInt() ?? 0,
  );

  /// 复制并替换指定字段；仓库插入成功后用它回填数据库 id。
  MusicTrack copyWith({
    int? id,
    String? path,
    String? title,
    String? artist,
    String? album,
    int? durationMs,
    String? coverPath,
    String? lrc,
    int? addedAt,
  }) => MusicTrack(
    id: id ?? this.id,
    path: path ?? this.path,
    title: title ?? this.title,
    artist: artist ?? this.artist,
    album: album ?? this.album,
    durationMs: durationMs ?? this.durationMs,
    coverPath: coverPath ?? this.coverPath,
    lrc: lrc ?? this.lrc,
    addedAt: addedAt ?? this.addedAt,
  );
}
// #endregion

// #region 文件名兜底
/// 从文件名猜测「歌手 - 歌名」；只作为缺少内嵌标签时的兜底。
///
/// 常见本地音乐命名是「歌手 - 歌名.mp3」或「歌名 - 歌手.mp3」，
/// 这里按第一个「 - 」切开并假定左边是歌手。猜错也不会修改文件或数据库里的
/// 原始标签，用户仍可看到文件本身携带的标题。
({String title, String artist}) parseTrackFileName(String fileName) {
  final String base = p.basenameWithoutExtension(fileName).trim();
  // 空文件名没有可拆分的信息，直接给出空标题让上层使用占位文案。
  if (base.isEmpty) return (title: '', artist: '');
  final int separator = base.indexOf(' - ');
  // 分隔符在开头或结尾时没有同时包含两边，按普通歌名处理。
  if (separator <= 0 || separator >= base.length - 3) {
    return (title: base, artist: '');
  }
  final String artist = base.substring(0, separator).trim();
  final String title = base.substring(separator + 3).trim();
  // 切完后任一侧为空说明只是名字里恰好带分隔符，不做进一步猜测。
  if (artist.isEmpty || title.isEmpty) return (title: base, artist: '');
  return (title: title, artist: artist);
}

/// 清理复制到私有目录时使用的文件名，避免路径分隔符和非法字符。
///
/// 只替换文件名本身，不改变扩展名；清理后为空时回退到 audio，
/// 保证复制目标始终有一个合法名称。
String sanitizeMusicFileName(String name) {
  final String base = p.basename(name).trim();
  final String cleaned = base.replaceAll(
    RegExp(r'[\\/:*?"<>|\x00-\x1F]'),
    '_',
  );
  // 清理后为空说明原名只有非法字符或空白，用 audio 作为保底文件名。
  return cleaned.isEmpty ? 'audio' : cleaned;
}
// #endregion

// #region 导出 MP3 的纯规则与结果值对象
/// 判断本地音频路径是否已经是 MP3（是则导出直接复制，不重编码损失音质）。
bool isMp3MusicPath(String path) => path.toLowerCase().endsWith('.mp3');

/// 生成导出用的 MP3 文件名：`歌手 - 标题.mp3`（清理非法字符并限制长度，保证以 `.mp3` 结尾）。
String musicMp3ExportFileName(MusicTrack track) {
  final String artistPart = track.artist.trim();
  final String rawBase = artistPart.isEmpty
      ? sanitizeMusicFileName(track.displayTitle)
      : '${sanitizeMusicFileName(artistPart)} - ${sanitizeMusicFileName(track.displayTitle)}';
  // 预留 .mp3 扩展名长度后截断过长名称，避免部分 SAF 提供器拒绝超长文件名。
  final String base = rawBase.length > 110 ? rawBase.substring(0, 110).trim() : rawBase;
  return '$base.mp3';
}

/// 一次导出任务的结果汇总（单曲或批量共用），页面只按字段生成提示文案。
class MusicExportResult {
  /// 构造导出结果；各计数与失败明细已由控制器汇总好。
  const MusicExportResult({
    required this.savedCount,
    required this.directCount,
    required this.convertedCount,
    required this.failures,
    required this.cancelled,
  });

  /// 成功写入目标位置的 MP3 文件总数（等于 directCount + convertedCount）。
  final int savedCount;

  /// 源文件本身即 MP3、直接复制的首数。
  final int directCount;

  /// 源文件非 MP3、经解码再 LAME 编码转成真 MP3 的首数。
  final int convertedCount;

  /// 导出失败的明细（每条形如 `标题（原因）`）；空列表表示零失败。
  final List<String> failures;

  /// 用户是否取消了系统保存位置选择或点了中途取消。
  final bool cancelled;

  /// 是否存在任何失败文件；用于决定是否弹出明细对话框。
  bool get hasFailures => failures.isNotEmpty;
}
// #endregion

// #region 悬浮样式
/// 音乐悬浮窗的展示方式；具体布局由独立悬浮引擎和原生窗口服务实现。
enum MusicOverlayStyle {
  /// 迷你播放器：封面、歌名、歌手和一排播放控制，适合边做别的事边切歌。
  mini,

  /// 桌面歌词：以当前歌词行为主，附上一行下一句，适合跟唱或看词。
  lyrics,

  /// 透明歌词：无背景卡片，只显示带描边阴影的歌词文字，按住文字即可自由拖动。
  transparent,

  /// 状态栏歌词：位于系统状态栏正下方居中的单行半透明胶囊，可拖动到任意位置。
  statusBar,

  /// 极光胶囊：紫蓝渐变细长胶囊，上小行歌名歌手、下大当前歌词，右侧迷你播放键。
  pill,

  /// 流光玻璃：青蓝紫玻璃感渐变圆角卡，封面、双行歌词、播放键与细进度线。
  glass,

  /// 杂志大字：无硬边框柔光底衬的大号粗体歌词，左对齐排版配播放小圆钮。
  minimal,

  /// 黑胶唱片：播放时左侧黑胶缓缓旋转（内嵌封面），右侧歌词与切歌控制。
  vinyl,

  /// QQ 状态栏纯字：无底色极简单行歌词，QQ 绿小圆点 + 白字描边，紧贴状态栏下沿。
  qqStatus,

  /// QQ 经典悬浮词：半透明墨黑圆角卡 + QQ 绿高亮当前句 + 下一句浅色，带绿色播放键。
  qqFloat;

  /// 稳定标识，写入本地设置并传给原生悬浮服务。
  String get id => name;

  /// 设置页与悬浮菜单共用的中文名。
  String get label => switch (this) {
    // 迷你播放器只显示紧凑信息与播放控制。
    MusicOverlayStyle.mini => '迷你播放器',
    // 桌面歌词以歌词上下文为主。
    MusicOverlayStyle.lyrics => '桌面歌词',
    // 透明歌词无背景，并可在单行与双行之间切换。
    MusicOverlayStyle.transparent => '透明歌词',
    // 状态栏歌词位于状态栏正下方，单行胶囊形态。
    MusicOverlayStyle.statusBar => '状态栏歌词',
    // 极光紫蓝渐变胶囊样式。
    MusicOverlayStyle.pill => '极光胶囊',
    // 玻璃感渐变卡片样式。
    MusicOverlayStyle.glass => '流光玻璃',
    // 无框大号粗体文字样式。
    MusicOverlayStyle.minimal => '杂志大字',
    // 旋转黑胶封面卡片样式。
    MusicOverlayStyle.vinyl => '黑胶唱片',
    // 无底纯字状态栏样式。
    MusicOverlayStyle.qqStatus => 'QQ 状态栏纯字',
    // QQ 绿经典歌词卡片样式。
    MusicOverlayStyle.qqFloat => 'QQ 经典悬浮词',
  };

  /// 一句话说明，帮助用户在切换前知道会看到什么。
  String get description => switch (this) {
    // 说明迷你播放器的内容与拖动方式。
    MusicOverlayStyle.mini => '封面、歌名与播放控制卡片，按住顶部把手或卡片空白处拖动',
    // 提醒桌面歌词需要在歌曲菜单里手动导入歌词文件（普通文本或加密 QRC）。
    MusicOverlayStyle.lyrics => '歌词卡片（当前句+下一句）与播放控制，按住顶部把手拖动',
    // 说明透明歌词无背景、按住文字直接移动。
    MusicOverlayStyle.transparent => '纯白描边文字无卡片，按住歌词文字任意位置即可拖动，支持单行/双行',
    // 说明状态栏歌词默认位置与自由拖动。
    MusicOverlayStyle.statusBar => '单行半透明小胶囊，默认在状态栏正下方居中，按住胶囊可拖到屏幕任意位置',
    // 极光胶囊固定单行外观与可拖区域。
    MusicOverlayStyle.pill => '紫蓝极光圆角胶囊：歌名+大字歌词+播放键，按住左侧手柄或歌词文字拖动',
    // 流光玻璃卡片外观与拖动方式。
    MusicOverlayStyle.glass => '青蓝紫渐变玻璃感圆角卡，封面+歌词+控制键，支持单行/双行，按住把手或卡片空白处拖动',
    // 杂志大字风格外观与拖动方式。
    MusicOverlayStyle.minimal => '柔光底衬无硬边框的大号粗体歌词与歌名，按住歌词文字可拖，支持单行/双行',
    // 黑胶唱片风格特点。
    MusicOverlayStyle.vinyl => '左侧黑胶随播放旋转（内嵌封面），右侧歌词与切歌按钮，按住把手或卡片空白处拖动',
    // QQ 状态栏纯字说明。
    MusicOverlayStyle.qqStatus => '参考 QQ 状态栏歌词：无底纯字 + QQ 绿小圆点，紧贴状态栏下方，按住文字拖动',
    // QQ 经典悬浮词说明。
    MusicOverlayStyle.qqFloat => '参考 QQ 悬浮歌词：墨黑半透明卡 + QQ 绿当前句高亮，支持单行/双行，按住卡片任意处拖动',
  };

  /// 是否可切换歌词显示行数；桌面歌词、透明歌词、流光玻璃、杂志大字与 QQ 经典悬浮词支持。
  bool get supportsLineToggle =>
      this == MusicOverlayStyle.lyrics ||
      this == MusicOverlayStyle.transparent ||
      this == MusicOverlayStyle.glass ||
      this == MusicOverlayStyle.minimal ||
      this == MusicOverlayStyle.qqFloat;

  /// 从存档或原生参数还原；未知值回落到迷你播放器，避免旧数据让悬浮窗打不开。
  static MusicOverlayStyle fromId(String? id) => switch (id) {
    // 明确传入 lyrics 时启用桌面歌词。
    'lyrics' => MusicOverlayStyle.lyrics,
    // 明确传入 transparent 时启用无背景的透明歌词。
    'transparent' => MusicOverlayStyle.transparent,
    // 明确传入 statusBar 时启用状态栏下方单行胶囊歌词。
    'statusBar' => MusicOverlayStyle.statusBar,
    // 明确传入 pill 时启用极光胶囊。
    'pill' => MusicOverlayStyle.pill,
    // 明确传入 glass 时启用流光玻璃。
    'glass' => MusicOverlayStyle.glass,
    // 明确传入 minimal 时启用杂志大字。
    'minimal' => MusicOverlayStyle.minimal,
    // 明确传入 vinyl 时启用黑胶唱片。
    'vinyl' => MusicOverlayStyle.vinyl,
    // 明确传入 qqStatus 时启用 QQ 状态栏纯字。
    'qqStatus' => MusicOverlayStyle.qqStatus,
    // 明确传入 qqFloat 时启用 QQ 经典悬浮词。
    'qqFloat' => MusicOverlayStyle.qqFloat,
    // 缺失或未知值统一回到迷你播放器。
    _ => MusicOverlayStyle.mini,
  };
}
// #endregion

// #region 播放模式
/// 播放顺序；原生服务按这个值决定自动下一首与「下一首」按钮的行为。
enum MusicPlayMode {
  /// 顺序播放：播到列表末尾后停止。
  sequence,

  /// 列表循环：末尾回到第一首，默认模式。
  repeatAll,

  /// 单曲循环：自动结束时重播当前歌曲；用户手动点下一首仍会切歌。
  repeatOne,

  /// 随机播放：每次从其它歌曲中随机选择，避免连续重复同一首。
  shuffle;

  /// 稳定标识，写入本地设置并传给原生播放服务。
  String get id => name;

  /// 播放控制按钮的提示文字。
  String get label => switch (this) {
    // 顺序播放：播完当前列表即停止。
    MusicPlayMode.sequence => '顺序播放',
    // 列表循环：末尾回到列表开头。
    MusicPlayMode.repeatAll => '列表循环',
    // 单曲循环：自动结束后重播当前歌曲。
    MusicPlayMode.repeatOne => '单曲循环',
    // 随机播放：每次从其它歌曲中挑选。
    MusicPlayMode.shuffle => '随机播放',
  };

  /// 从存档或原生参数还原；未知值回落到列表循环。
  static MusicPlayMode fromId(String? id) => switch (id) {
    // 明确保存为顺序播放时保持顺序模式。
    'sequence' => MusicPlayMode.sequence,
    // 明确保存为单曲循环时保持单曲循环。
    'repeatOne' => MusicPlayMode.repeatOne,
    // 明确保存为随机播放时启用随机模式。
    'shuffle' => MusicPlayMode.shuffle,
    // 缺失或未知值回到默认的列表循环。
    _ => MusicPlayMode.repeatAll,
  };
}
// #endregion

// #region 时长格式
/// 把毫秒格式化成播放器常见的「分:秒」或「时:分:秒」。
///
/// 负数按 0 处理；不足一秒的部分直接舍去，进度条本身仍保留毫秒精度。
String formatMusicDuration(int milliseconds) {
  final int totalSeconds = (milliseconds < 0 ? 0 : milliseconds) ~/ 1000;
  final int hours = totalSeconds ~/ 3600;
  final int minutes = (totalSeconds % 3600) ~/ 60;
  final int seconds = totalSeconds % 60;
  // 秒和分统一补零到两位，保持「分:秒」固定宽度便于进度显示对齐。
  String two(int value) => value.toString().padLeft(2, '0');
  // 超过一小时才显示小时位，普通歌曲保持更短的「分:秒」。
  if (hours > 0) return '$hours:${two(minutes)}:${two(seconds)}';
  // 不足一小时只显示「分:秒」，避免多一位 0 占了时间标签宽度。
  return '$minutes:${two(seconds)}';
}
// #endregion
