// ─────────────────────────────────────────────────────────────
// 文件：lib/features/music/music_controller.dart
// 职责：音乐主界面的唯一状态控制器：加载本地媒体库/QQ Cookie 与偏好、连接原生播放宿主、
//       转发播放/歌词导入/删除/悬浮窗命令，并处理 QQ 在线搜索、取链降级、链接过期重取与歌词封面补齐。
// 对外入口：MusicController.instance、initialize、importFiles、importLyrics、deleteTrack、
//           playIndex、playOnlineIndex、searchOnline、loadMoreOnline、applyQqCookie、syncQqCookieFromBrowser、logoutQq、
//           onlineDisplayTrack、onlineCoverPath、isOnlineResolving、downloadOnlineSong、
//           isOnlineDownloading、isOnlineDownloaded、exportBusy、exportProgressText、
//           exportSingleTrackToMp3、exportTracksToMp3Folder、cancelExport、toggle、next、previous、seek、stop、
//           setPlayMode、setOverlayStyle、showOverlay、hideOverlay。
// 取舍：控制器是应用级单例，页面销毁后仍保留状态；真正的播放与通知由原生
//       前台服务负责，因此离开工具页、锁屏或划走任务后音乐继续播放。
//       在线临时播放地址只在内存按 songmid 缓存（20 分钟有效期），不落库、不写死过期链接；
//       定时器只在「正在播放」时存在，暂停后立即停掉，避免空耗界面刷新。
// ─────────────────────────────────────────────────────────────

import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:webview_flutter/webview_flutter.dart';

import 'lrc_domain.dart';
import 'music_domain.dart';
import 'music_platform.dart';
import 'music_repository.dart';
import 'qrc_decoder.dart';
import 'qq_music_api.dart';
import 'qq_music_domain.dart';

/// 当前原生播放队列的来源；决定导入/删除本地歌时是否允许覆盖原生队列。
enum MusicQueueOrigin { local, qq }

/// 内存缓存的一条已解析在线流及获取时刻。
typedef _ResolvedOnlineStream = ({
  String url,
  Map<String, String> headers,
  String qualityLabel,
  String filename,
  int fetchedAtMs,
});

// #region 导入结果
/// 一次批量导入的结果；页面据此显示成功数量与失败文件名。
class MusicImportResult {
  /// 构造导入结果；取消选择时 canceled 为真，成功与失败都不计数。
  const MusicImportResult({
    required this.imported,
    required this.failures,
    required this.canceled,
  });

  /// 成功写入媒体库的歌曲数量。
  final int imported;

  /// 每一首失败歌曲的「文件名：原因」，供用户定位问题。
  final List<String> failures;

  /// 用户是否取消了系统文件选择器。
  final bool canceled;
}
// #endregion

// #region 控制器
/// 音乐主界面状态控制器；应用级单例，生命周期长于任何页面。
class MusicController extends ChangeNotifier {
  /// 私有构造：只建立平台事件入口，此时还不读数据库或启动服务。
  MusicController._() {
    // 通道推送统一由控制器分发；命令回复仍由 MusicPlatform 的 Future 接收。
    MusicPlatform.channel.setMethodCallHandler(_handlePlatformCall);
  }

  /// 全局唯一实例；首页、音乐页与悬浮返回共用同一条连接。
  static final MusicController instance = MusicController._();

  // ---------------- 本地媒体库与原生播放快照 ----------------

  /// 已导入歌曲列表，顺序与数据库一致（导入时间升序）。
  final List<MusicTrack> _tracks = <MusicTrack>[];

  /// 原生最近一次推送的播放状态；字段见原生 MusicPlaybackService 快照。
  Map<String, Object?>? _state;

  /// 当前歌曲的轻量快照；只在切换/停止歌曲时更新，不含整份队列。
  Map<String, Object?>? _track;

  /// 悬浮窗样式；持久化在 music_prefs。
  MusicOverlayStyle _overlayStyle = MusicOverlayStyle.mini;

  /// 歌词显示行数（只能为 1 或 2）；桌面歌词与透明歌词共用，持久化在 music_prefs。
  int _lyricsLines = 2;

  /// 播放模式；持久化在 music_prefs。
  MusicPlayMode _playMode = MusicPlayMode.repeatAll;

  /// 原生悬浮窗当前是否已挂载；关闭小窗不会停止音乐。
  bool _overlayVisible = false;

  /// 首次加载媒体库期间为真，页面显示进度圈。
  bool _loading = true;

  /// 是否已经执行过初始化，防止重复读库与 attach。
  bool _initialized = false;

  /// 导入或删除期间的忙碌标志，避免并发修改列表。
  bool _busy = false;

  /// 最近一条可读错误；下一次操作成功或用户关闭提示后清空。
  String? _error;

  /// 最近一次状态快照到达的本地时间，用于在两次推送之间插值播放进度。
  DateTime _stateAt = DateTime.now();

  /// 播放中的界面刷新计时器；暂停或停止后取消。
  Timer? _ticker;

  /// 悬浮窗/通知点击「打开应用」时的导航回调，由根应用壳设置。
  VoidCallback? onOpenMusic;

  // ---------------- QQ 在线音乐状态（仅内存，歌曲不入库） ----------------

  /// 每页在线搜索结果条数；与 QqMusicApi 默认 pageSize 一致。
  static const int _onlinePageSize = 30;

  /// 在线临时播放地址内存缓存有效期 20 分钟（QQ vkey 通常更长，留提前量防过期）。
  static const int _streamCacheTtlMs = 20 * 60 * 1000;

  /// 连续无法在线播放的歌曲达到 3 首即停止自动跳过。
  static const int _maxOnlineFailStreak = 3;

  /// 本机保存的 QQ Cookie 快照原文；空串表示未登录。
  String _qqCookie = '';

  /// Cookie 是否具备 qqmusic_key 等登录凭证；由 _setQqCookieInternal 同步维护。
  bool _qqCookieUsable = false;

  /// 登录态展示文案（如 QQ 123456），未登录为空串。
  String _qqAccountLabel = '';

  /// 最近一次在线搜索的结果列表；新搜索或清空搜索时替换。
  List<QqSong> _onlineResults = <QqSong>[];

  /// 接口返回的总结果条数。
  int _onlineResultTotal = 0;

  /// 已加载到最后一页之后的页码；加载更多时请求这一页。
  int _onlineNextPage = 2;

  /// 最近一次发起搜索的关键词，供加载更多复用。
  String _lastOnlineQuery = '';

  /// 首页搜索进行中标志。
  bool _onlineSearching = false;

  /// 翻页加载更多进行中标志。
  bool _onlineLoadingMore = false;

  /// 搜索代次计数：后发搜索的结果覆盖先发但迟到的结果。
  int _onlineSearchGeneration = 0;

  /// 当前原生队列是本地媒体库还是 QQ 在线临时队列。
  MusicQueueOrigin _queueOrigin = MusicQueueOrigin.local;

  /// 当前在线临时队列对应的歌曲元数据（与原生队列顺序一致）；本地队列时为空。
  List<QqSong> _onlineQueueSongs = <QqSong>[];

  /// songmid → 已拉取并解码的 LRC 文本缓存（本次进程内有效）。
  final Map<String, String> _onlineLrcCache = <String, String>{};

  /// 已尝试过拉取歌词的 songmid；即使无歌词也不反复请求同一首。
  final Set<String> _onlineLyricsRequested = <String>{};

  /// songmid → 已下载到本地的封面绝对路径缓存。
  final Map<String, String> _onlineCoverCache = <String, String>{};

  /// songmid → 最近解析出的临时播放流（按 20 分钟 TTL 复用）。
  final Map<String, _ResolvedOnlineStream> _onlineStreamCache =
      <String, _ResolvedOnlineStream>{};

  /// trackPath（qq://mid）→ 正在进行的取链 Future；同一首并发请求合并复用。
  final Map<String, Future<_ResolvedOnlineStream>> _onlineStreamPending =
      <String, Future<_ResolvedOnlineStream>>{};

  /// 当前正在解析播放地址的 trackPath 集合，供列表行显示小菊花。
  final Set<String> _onlineResolvingPaths = <String>{};

  /// 当前已经重取过一次地址的在线曲目 path；同一首歌连续异常不无限重取。
  final Set<String> _onlineRetryUsed = <String>{};

  /// 上一次状态快照里的曲目 path；切到不同歌曲时重置单曲重试配额。
  String? _lastSnapshotTrackPath;

  /// 最近一次原生在线拉流错误的 what/extra 代码，拼进最终失败原因方便定位防盗链或解码问题。
  String _lastNativePlayError = '';

  /// 已下载到本地库的在线歌曲映射：songmid → 本地音频文件路径（持久化在 music_prefs）。
  final Map<String, String> _onlineDownloadPaths = <String, String>{};

  /// 正在下载音频或歌词入库的 songmid 集合，防止同一首歌并发重复下载。
  final Set<String> _onlineDownloadingMids = <String>{};

  /// 本地音乐是否正在导出 MP3 或转码中；界面据此禁用重复点击。
  bool _exportBusy = false;

  /// 导出进行中展示给用户的进度文案（例如「正在导出 2/10：歌名」）。
  String _exportProgressText = '';

  /// 导出忙碌状态与进度文案只读 getter。
  bool get exportBusy => _exportBusy;
  String get exportProgressText => _exportProgressText;

  /// 状态栏歌词专属参数（存 music_prefs，与悬浮窗实时双向同步）。
  StatusBarLyricConfig _statusBarConfig = const StatusBarLyricConfig();

  /// 桌面歌词专属参数（字号、颜色、固定位置锁定）。
  DesktopLyricConfig _desktopConfig = const DesktopLyricConfig();

  /// 两份配置的只读 getter。
  StatusBarLyricConfig get statusBarConfig => _statusBarConfig;
  DesktopLyricConfig get desktopConfig => _desktopConfig;

  /// 更新状态栏歌词参数：本地生效、落库并推送给原生悬浮窗。
  Future<void> updateStatusBarConfig(StatusBarLyricConfig next) async {
    _statusBarConfig = next;
    notifyListeners();
    try {
      await MusicRepository.saveStatusBarConfig(next);
    } catch (error) {
      _error = '保存状态栏歌词设置失败：$error';
    }
    await _pushOverlayConfig();
  }

  /// 重置状态栏歌词参数到默认。
  Future<void> resetStatusBarConfig() =>
      updateStatusBarConfig(const StatusBarLyricConfig());

  /// 更新桌面歌词参数（字号/颜色/锁定）：本地生效、落库并推送悬浮窗。
  Future<void> updateDesktopConfig(DesktopLyricConfig next) async {
    _desktopConfig = next;
    notifyListeners();
    try {
      await MusicRepository.saveDesktopConfig(next);
    } catch (error) {
      _error = '保存桌面歌词设置失败：$error';
    }
    await _pushOverlayConfig();
  }

  /// 把两份配置推给原生宿主保存并转发到悬浮引擎；失败只记日志不打断滑块调节。
  Future<void> _pushOverlayConfig() async {
    try {
      await MusicPlatform.updateOverlayConfig(<String, Object?>{
        'statusBar': _statusBarConfig.toJson(),
        'desktop': _desktopConfig.toJson(),
      });
    } catch (error) {
      debugPrint('同步悬浮配置失败：$error');
    }
  }

  /// 正在执行「取链后开播/跳过错曲」任务的 path 集合，避免原生事件重复触发并发跳曲。
  final Set<String> _onlineItemJobs = <String>{};

  /// 连续在线失败计数；确认开始播放（原生 playing=true）时归零。
  int _onlineFailStreak = 0;

  // ---------------- 对外只读状态 ----------------

  /// 当前媒体库歌曲列表；返回不可修改视图，页面不能绕过仓库改列表。
  List<MusicTrack> get tracks => List<MusicTrack>.unmodifiable(_tracks);

  /// 是否正在进行首次加载。
  bool get loading => _loading;

  /// 是否正在导入或删除。
  bool get busy => _busy;

  /// 最近一条错误提示；没有时为 null。
  String? get error => _error;

  /// 当前悬浮窗样式。
  MusicOverlayStyle get overlayStyle => _overlayStyle;

  /// 当前歌词显示行数：1 为单行，2 为双行。
  int get lyricsLines => _lyricsLines;

  /// 当前播放模式。
  MusicPlayMode get playMode => _playMode;

  /// 原生悬浮窗是否已显示。
  bool get overlayVisible => _overlayVisible;

  /// 原生是否处于播放状态（包括准备中的自动播放请求完成后）。
  bool get playing => _state?['playing'] == true;

  /// 当前曲目是否已经准备完成；准备前进度条不可拖动。
  bool get prepared => _state?['prepared'] == true;

  /// 当前歌曲的稳定路径；没有选中或已停止时为 null。
  String? get currentPath => _track?['path'] as String?;

  /// 当前选中的歌曲对象；优先查本地库，其次查在线队列，最后退回原生快照字段拼装。
  MusicTrack? get currentTrack {
    final String? path = currentPath;
    // 没有当前路径说明播放器已停止或还没选歌。
    if (path == null) return null;
    // 在本地媒体库中按路径找回完整记录，本地歌优先走数据库记录。
    for (final MusicTrack track in _tracks) {
      // 路径一致的那条就是当前歌曲，直接返回完整记录。
      if (track.path == path) return track;
    }
    // 在线歌不在本地数据库列表里：按稳定 path 在在线队列/搜索结果里找元数据并合并歌词封面缓存。
    if (path.startsWith('qq://')) {
      for (final QqSong song in _onlineQueueSongs) {
        if (song.trackPath == path) return onlineDisplayTrack(song);
      }
      for (final QqSong song in _onlineResults) {
        if (song.trackPath == path) return onlineDisplayTrack(song);
      }
    }
    // 应用重进或队列尚未同步时用原生快照兜底，保证播放卡片不空、歌词预览有内容。
    final Map<String, Object?>? snapshotTrack = _track;
    if (snapshotTrack != null) {
      return MusicTrack(
        id: 0,
        path: path,
        title: snapshotTrack['title'] as String? ?? '',
        artist: snapshotTrack['artist'] as String? ?? '',
        album: snapshotTrack['album'] as String? ?? '',
        durationMs: (snapshotTrack['durationMs'] as num?)?.toInt() ?? 0,
        coverPath: snapshotTrack['coverPath'] as String?,
        lrc: snapshotTrack['lrc'] as String?,
        addedAt: 0,
      );
    }
    // 快照也没有信息时交给界面按无当前歌曲显示。
    return null;
  }

  /// 当前是否处于 QQ 在线队列。
  bool get isOnlineQueue => _queueOrigin == MusicQueueOrigin.qq;

  /// 当前已保存的 QQ Cookie 快照（供排查或请求层以外显式需要使用；界面只读状态请用下面 getter）。
  String get qqCookie => _qqCookie;

  /// 是否已保存有效的 QQ 登录 Cookie。
  bool get qqLoggedIn => _qqCookieUsable;

  /// QQ 登录账号展示文案；未登录为空串。
  String get qqAccountLabel => _qqAccountLabel;

  /// 在线搜索结果只读列表。
  List<QqSong> get onlineResults =>
      List<QqSong>.unmodifiable(_onlineResults);

  /// 在线搜索结果总条数。
  int get onlineResultTotal => _onlineResultTotal;

  /// 是否正在执行首次/新关键词搜索。
  bool get onlineSearching => _onlineSearching;

  /// 是否正在加载更多搜索结果。
  bool get onlineLoadingMore => _onlineLoadingMore;

  /// 最近一次搜索关键词。
  String get lastOnlineQuery => _lastOnlineQuery;

  /// 当前在线搜索结果是否还有下一页可加载。
  bool get hasMoreOnline =>
      _lastOnlineQuery.isNotEmpty &&
      _onlineResults.isNotEmpty &&
      _onlineResults.length < _onlineResultTotal;

  /// 把在线元数据转成界面共用的 MusicTrack（合并当前内存里的歌词与本地封面缓存）。
  MusicTrack onlineDisplayTrack(QqSong song) {
    final String lrc = _onlineLrcCache[song.songmid] ?? '';
    return MusicTrack(
      id: 0,
      path: song.trackPath,
      title: song.title,
      artist: song.artist,
      album: song.album,
      durationMs: song.durationMs,
      coverPath: _onlineCoverCache[song.songmid],
      lrc: lrc.isEmpty ? null : lrc,
      addedAt: 0,
    );
  }

  /// 在线歌曲已缓存好的本地封面路径；尚未下载完成时返回 null。
  String? onlineCoverPath(QqSong song) => _onlineCoverCache[song.songmid];

  /// 指定 trackPath 是否正在取播放地址；列表行据此显示加载指示。
  bool isOnlineResolving(String trackPath) =>
      _onlineResolvingPaths.contains(trackPath);

  /// 这首歌是否正在执行下载到本地库流程。
  bool isOnlineDownloading(QqSong song) =>
      _onlineDownloadingMids.contains(song.songmid);

  /// 这首歌是否已下载且仍存在于本地媒体库列表中（用户在「本地」页删除后自动变回未下载）。
  bool isOnlineDownloaded(QqSong song) {
    final String? path = _onlineDownloadPaths[song.songmid];
    if (path == null || path.isEmpty) return false;
    for (final MusicTrack track in _tracks) {
      // 本地列表里还找得到对应文件路径才算已下载状态。
      if (track.path == path) return true;
    }
    return false;
  }

  /// 当前在线播放曲目是否为试听片段（原生报告的实际可播时长明显短于标称时长时判定）。
  bool get currentOnlineIsTrial {
    // 非在线曲目或未准备完成不做判断。
    if (!isOnlineQueue || !prepared) return false;
    final int nominal = currentTrack?.durationMs ?? 0;
    final int actual = (_state?['durationMs'] as num?)?.toInt() ?? 0;
    // 实际可播时长不足标称时长 70% 视为疑似试听片段，照常播但标注提示。
    return nominal > 0 && actual > 0 && actual < nominal * 0.7;
  }

  /// 当前曲目在队列中的下标；没有选中时为 -1。
  int get currentIndex => (_state?['index'] as num?)?.toInt() ?? -1;

  /// 当前曲目总时长毫秒；原生尚未准备时退回导入时记录的时长。
  int get durationMs {
    final int fromState = (_state?['durationMs'] as num?)?.toInt() ?? 0;
    // 原生准备完成后时长最准确，优先使用。
    if (fromState > 0) return fromState;
    return currentTrack?.durationMs ?? 0;
  }

  /// 当前播放进度毫秒；播放中用到达时间插值，避免每 250ms 都等一次通道推送。
  int get positionMs {
    final int base =
        ((_state?['positionMs'] as num?)?.toInt() ?? 0)
            .clamp(0, 1 << 30)
            .toInt();
    // 暂停或停止时直接使用快照位置，不推进时间。
    if (!playing) return base;
    final int elapsed = DateTime.now().difference(_stateAt).inMilliseconds;
    // 系统时钟回拨或快照时间异常时 elapsed 可能为负，按 0 处理避免进度倒退。
    final int raw = base + (elapsed < 0 ? 0 : elapsed);
    final int total = durationMs;
    // 已知总时长时把插值上限钳在结尾，避免进度条短暂越界。
    if (total > 0 && raw > total) return total;
    return raw;
  }

  // ---------------- 初始化与事件入口 ----------------

  /// 首次加载媒体库、偏好并连接原生宿主；重复调用直接返回。
  ///
  /// 数据库读取失败与通道连接失败分开处理：前者只让媒体库为空，
  /// 后者仍允许页面显示已有列表并提示无法控制播放。
  Future<void> initialize() async {
    // 已经初始化过就不再重复读库或 attach，避免覆盖后续状态。
    if (_initialized) return;
    _initialized = true;
    // 先读本地媒体库与偏好；失败时保留空列表和默认偏好，不能阻断原生连接。
    try {
      final List<MusicTrack> stored = await MusicRepository.loadTracks();
      final MusicOverlayStyle style =
          await MusicRepository.loadOverlayStyle();
      final MusicPlayMode mode = await MusicRepository.loadPlayMode();
      final int lines = await MusicRepository.loadLyricsLines();
      final String? storedCookie = await MusicRepository.loadQqCookie();
      final Map<String, String> downloadMap =
          await MusicRepository.loadQqDownloadMap();
      final StatusBarLyricConfig statusCfg =
          await MusicRepository.loadStatusBarConfig();
      final DesktopLyricConfig desktopCfg =
          await MusicRepository.loadDesktopConfig();
      _tracks
        ..clear()
        ..addAll(stored);
      _onlineDownloadPaths
        ..clear()
        ..addAll(downloadMap);
      _overlayStyle = style;
      _playMode = mode;
      _lyricsLines = lines;
      _statusBarConfig = statusCfg;
      _desktopConfig = desktopCfg;
      // 恢复上次保存的 QQ Cookie 快照并同步登录状态标记。
      _setQqCookieInternal(storedCookie ?? '');
    } catch (error) {
      // 读取失败时保留空列表，不让异常阻断平台连接。
      _error = '读取本地音乐失败：$error';
    }
    // 再连接原生播放宿主取回当前快照；attach 本身不会启动播放服务。
    try {
      final Map<String, Object?>? attached = await MusicPlatform.attach();
      // attach 返回悬浮可见性和可选的最后状态；attach 本身不会启动播放服务。
      if (attached != null) {
        final Object? visible = attached['overlayVisible'];
        // 只有布尔值才是可信的悬浮可见标记，其它类型保持默认假。
        if (visible is bool) _overlayVisible = visible;
        final Object? state = attached['state'];
        final Map<String, Object?>? snapshot = _asMap(state);
        // 回到页面时原生还在播放，就先合并快照，避免界面先闪回空状态。
        if (snapshot != null) _applyState(snapshot, notify: false);
      }
    } catch (error) {
      // 通道失败保留本地列表，页面仍可展示并可稍后重试操作。
      _error ??= '连接音乐播放服务失败：$error';
    }
    // 初始化末尾把已读取的配置推给原生宿主，保证随后打开悬浮窗首帧就拿到最新参数。
    unawaited(_pushOverlayConfig());
    _loading = false;
    notifyListeners();
  }

  /// 处理原生推送：状态快照、悬浮显隐、打开音乐页和错误提示。
  Future<dynamic> _handlePlatformCall(MethodCall call) async {
    switch (call.method) {
      // 播放状态：替换本地快照并刷新界面；歌曲字段只在切换时出现。
      case 'state':
        final Map<String, Object?>? snapshot = _asMap(call.arguments);
        // 空或类型不符的推送忽略，避免把当前状态清掉。
        if (snapshot != null) _applyState(snapshot);
        return null;
      // 原生在线队列切到未解析地址的曲目：由 Dart 取链后通过 replaceOnlineStream 恢复播放。
      case 'onlineTrackNeeded':
        final Map<String, Object?>? args = _asMap(call.arguments);
        // 参数缺失或队列已切走时忽略迟到请求。
        if (args != null) _handleOnlineTrackNeeded(args);
        return null;
      // 原生在线流拉取出错（常见于临时链接过期或防盗链 403）：交 Dart 重取一次或跳下一首。
      case 'onlinePlayError':
        final Map<String, Object?>? args = _asMap(call.arguments);
        if (args != null) _handleOnlinePlayError(args);
        return null;
      // 悬浮控制台修改了桌面/状态栏参数：同步回主界面并落库（不再回推悬浮，避免回声循环）。
      case 'overlayConfig':
        final Map<String, Object?>? cfgMap = _asMap(call.arguments);
        if (cfgMap != null) {
          final StatusBarLyricConfig s = StatusBarLyricConfig.fromJson(
            _asMap(cfgMap['statusBar']),
          );
          final DesktopLyricConfig d = DesktopLyricConfig.fromJson(
            _asMap(cfgMap['desktop']),
          );
          _statusBarConfig = s;
          _desktopConfig = d;
          unawaited(MusicRepository.saveStatusBarConfig(s));
          unawaited(MusicRepository.saveDesktopConfig(d));
          notifyListeners();
        }
        return null;
      // 悬浮窗显隐：仅更新标记，不影响播放。
      case 'overlayChanged':
        _overlayVisible = call.arguments == true;
        notifyListeners();
        return null;
      // 用户点击悬浮窗或媒体通知：交给根导航打开音乐页。
      case 'openMusic':
        onOpenMusic?.call();
        return null;
      // 原生服务报告错误：显示在音乐页顶部，不中断已有播放。
      case 'error':
        _error = call.arguments is String
            ? call.arguments as String
            : '音乐播放服务发生错误。';
        notifyListeners();
        return null;
      // 未知方法明确报出，防止协议改了一半时静默丢消息。
      default:
        throw MissingPluginException('未知音乐界面方法：${call.method}');
    }
  }

  /// 应用一份原生状态快照；歌曲字段缺席表示沿用当前歌曲，显式 null 表示清空。
  void _applyState(Map<String, Object?> snapshot, {bool notify = true}) {
    _state = snapshot;
    _stateAt = DateTime.now();
    // 只有快照携带 track 键时才改当前歌曲：高频进度推送不带该键。
    if (snapshot.containsKey('track')) {
      final Map<String, Object?>? track = _asMap(snapshot['track']);
      _track = track;
    } else if ((snapshot['index'] as num?)?.toInt() == -1) {
      // 服务整体停止时 index 为 -1，即使没带 track 也应清空当前歌曲。
      _track = null;
    }
    // 切到不同曲目时重置单曲重取配额，防止新歌沿用上一首已用过的重试次数。
    final String? trackPath = _track?['path'] as String?;
    if (trackPath != _lastSnapshotTrackPath) {
      _lastSnapshotTrackPath = trackPath;
      _onlineRetryUsed.clear();
      // 切到不同歌曲时清掉上一首的原生错误码，避免拼到新歌的失败原因里。
      _lastNativePlayError = '';
    }
    // 在线歌曲真正开始发声后清零连续失败计数，后续单曲异常不会继承前面的失败次数。
    if (_queueOrigin == MusicQueueOrigin.qq && playing) _onlineFailStreak = 0;
    _syncTicker();
    // 批量初始化时会先合并状态再统一通知，避免一帧刷新两次。
    if (notify) notifyListeners();
  }

  /// 按播放状态启停进度刷新计时器；只有播放时才需要 250ms 重绘。
  void _syncTicker() {
    // 播放中确保存在一个周期计时器；已存在则复用，避免叠加多个刷新循环。
    if (playing) {
      _ticker ??= Timer.periodic(
        const Duration(milliseconds: 250),
        // 每次定时只通知重建，positionMs getter 按时间插值读取最新进度。
        (_) => notifyListeners(),
      );
    } else {
      // 暂停或停止时立即取消，避免界面空转耗电。
      _ticker?.cancel();
      _ticker = null;
    }
  }

  // ---------------- 播放控制 ----------------

  /// 播放本地媒体库中的第 [index] 首；把队列来源切回 local 并整批下发原生服务。
  Future<void> playIndex(int index) async {
    // 下标越界说明界面数据与列表不同步，直接忽略而不是让原生抛异常。
    if (index < 0 || index >= _tracks.length) return;
    await _ensureNotificationPermission();
    // 切回本地队列后，后续本地导入/删除才允许重新同步这份原生队列。
    _queueOrigin = MusicQueueOrigin.local;
    _onlineQueueSongs = <QqSong>[];
    // 使正在进行中的在线点歌异步结果失效，防止本地点歌后被迟到的在线取链结果覆盖。
    _playRequestVersion++;
    final List<Map<String, Object?>> queue = _tracks
        .map((MusicTrack track) => track.toPlatformMap())
        .toList(growable: false);
    await _send(<String, Object?>{
      'op': 'setQueue',
      'queue': queue,
      'index': index,
      'autoplay': true,
      'mode': _playMode.id,
    });
  }

  /// 播放/暂停切换；还没有当前歌曲时从第一首开始播放。
  Future<void> toggle() async {
    // 从未选歌时把播放按钮当作「播放列表第一首」。
    if (_track == null) {
      // 空媒体库没有可播放项，保持停止状态。
      if (_tracks.isNotEmpty) await playIndex(0);
      return;
    }
    await _send(<String, Object?>{'op': 'toggle'});
  }

  /// 下一首；具体顺序由原生按当前播放模式决定。
  Future<void> next() async {
    // 没有队列时不做任何操作。
    if (_track == null) return;
    await _send(<String, Object?>{'op': 'next'});
  }

  /// 上一首；播放超过 3 秒时原生会先回到本曲开头。
  Future<void> previous() async {
    // 没有当前歌曲时忽略。
    if (_track == null) return;
    await _send(<String, Object?>{'op': 'previous'});
  }

  /// 跳转到指定毫秒；准备完成前不允许跳转，上限为当前总时长。
  Future<void> seek(int milliseconds) async {
    // 播放器还没准备好或不知道时长时跳过，避免原生 seek 到非法位置。
    if (!prepared) return;
    final int total = durationMs;
    // 负值当作从头播放，超过总时长时钳到结尾，保证传给原生的是合法位置。
    final int target = milliseconds < 0
        ? 0
        : (total > 0 && milliseconds > total ? total : milliseconds);
    await _send(<String, Object?>{'op': 'seek', 'positionMs': target});
  }

  /// 停止播放并结束前台服务；本地队列保留在数据库，在线临时队列清空内存映射。
  Future<void> stop() async {
    _playRequestVersion++;
    await _send(<String, Object?>{'op': 'stop'});
    // 原生队列已清空，同步清掉在线队列映射与重试状态。
    _onlineQueueSongs = <QqSong>[];
    _onlineRetryUsed.clear();
    _onlineFailStreak = 0;
    notifyListeners();
  }

  /// 切换播放模式；先保存偏好，再通知正在运行的原生服务。
  Future<void> setPlayMode(MusicPlayMode mode) async {
    // 选择当前模式时无需重复保存或发命令。
    if (_playMode == mode) return;
    _playMode = mode;
    notifyListeners();
    // 保存偏好失败不应中断本次切换；先记下原因，等原生命令完成后再显示。
    String? saveFailure;
    // 写入偏好；失败只记下原因，不抛出异常也不必回滚内存中的模式。
    try {
      await MusicRepository.savePlayMode(mode);
    } catch (error) {
      // 偏好保存失败只在页面提示，本次会话仍按新模式播放。
      saveFailure = '保存播放模式失败：$error';
    }
    // 播放器正在运行时立即切换，未选歌时只影响下次播放。
    if (_track != null) {
      await _send(<String, Object?>{'op': 'setMode', 'mode': mode.id});
    }
    // _send 成功会清空旧错误，所以保存失败的原因要在命令之后再补回。
    if (saveFailure != null) {
      _error = saveFailure;
      notifyListeners();
    } else if (_track == null) {
      // 未选歌时没有原生服务可通知，刷新一次让勾选状态可见。
      notifyListeners();
    }
  }

  // ---------------- 悬浮窗与通知权限 ----------------

  /// 切换悬浮样式；已显示时原生立即改样式，未显示时只保存偏好。
  Future<void> setOverlayStyle(MusicOverlayStyle style) async {
    // 样式没变时不做任何事。
    if (_overlayStyle == style) return;
    _overlayStyle = style;
    notifyListeners();
    // 先保存样式偏好；保存失败时仍保留本次选择，但把原因显示给用户。
    try {
      await MusicRepository.saveOverlayStyle(style);
    } catch (error) {
      // 保存失败时仍保留本次选择，但把原因显示给用户。
      _error = '保存悬浮样式失败：$error';
      notifyListeners();
    }
    // 悬浮窗已显示时立即让原生切换布局，未显示时下次打开使用新样式。
    if (_overlayVisible) {
      // 原生切换失败只记错误，下一次显示或切换时可再试。
      try {
        await MusicPlatform.showOverlay(style, lyricsLines: _lyricsLines);
      } catch (error) {
        // 原生切换失败只记错误，下一次显示或切换时可再试。
        _error = '切换悬浮样式失败：$error';
        notifyListeners();
      }
    }
  }

  /// 切换歌词显示行数（1 或 2）；桌面歌词与透明歌词共用，已显示悬浮窗时立即通知原生。
  Future<void> setLyricsLines(int lines) async {
    final int normalized = lines == 1 ? 1 : 2;
    // 行数没有变化时无需保存或通知原生。
    if (_lyricsLines == normalized) return;
    _lyricsLines = normalized;
    notifyListeners();
    // 先保存偏好；失败时仍保留本次选择，但把原因显示给用户。
    try {
      await MusicRepository.saveLyricsLines(normalized);
    } catch (error) {
      // 偏好保存失败只提示，不中断本次会话的显示行数切换。
      _error = '保存歌词行数失败：$error';
      notifyListeners();
    }
    // 悬浮窗已显示时通知原生更新窗口尺寸和悬浮界面。
    if (_overlayVisible) {
      // 原生切换失败只记错误，下次打开或切换时会再尝试。
      try {
        await MusicPlatform.showOverlay(
          _overlayStyle,
          lyricsLines: _lyricsLines,
        );
      } catch (error) {
        // 原生通知失败时保留本地行数偏好，并提示用户。
        _error = '切换歌词行数失败：$error';
        notifyListeners();
      }
    }
  }

  /// 显示悬浮窗；没有系统悬浮权限时打开授权页并返回 false，需用户返回后再点一次。
  Future<bool> showOverlay() async {
    // 先检查悬浮权限；未授权时只引导去系统设置，不把打开的设置页当作已授权。
    try {
      final bool allowed = await MusicPlatform.canOverlay();
      // 未授权时只打开设置页，不把打开设置当作授权成功。
      if (!allowed) {
        await MusicPlatform.requestOverlayPermission();
        _error = '请在系统设置中允许「显示在其他应用上层」，返回后再次点击显示悬浮窗。';
        notifyListeners();
        return false;
      }
      await MusicPlatform.showOverlay(
        _overlayStyle,
        lyricsLines: _lyricsLines,
      );
      return true;
    } catch (error) {
      // 原生拒绝或通道异常时保留当前播放，只把原因交给页面提示。
      _error = '打开悬浮窗失败：$error';
      notifyListeners();
      return false;
    }
  }

  /// 关闭悬浮窗；音乐继续播放。
  Future<void> hideOverlay() async {
    // 关闭请求交给原生；失败只提示原因，播放服务不受影响。
    try {
      await MusicPlatform.hideOverlay();
    } catch (error) {
      // 关闭失败时交由页面显示错误，原生播放不受影响。
      _error = '关闭悬浮窗失败：$error';
      notifyListeners();
    }
  }

  /// 首次播放前尝试申请通知权限；用户拒绝也继续播放，只是通知栏控制不可用。
  Future<void> _ensureNotificationPermission() async {
    // 查询并请求通知权限；拒绝或通道失败都不阻断播放。
    try {
      final bool allowed = await MusicPlatform.notificationsAllowed();
      // 已允许时不重复弹系统授权框。
      if (!allowed) await MusicPlatform.requestNotifications();
    } catch (_) {
      // 权限查询失败不阻断播放，系统仍可能允许前台服务运行。
    }
  }

  // ---------------- 导入与删除 ----------------

  /// 打开系统文件选择器多选音频并逐个导入；返回成功数和失败原因。
  Future<MusicImportResult> importFiles() async {
    // 正在导入或删除时拒绝重入，避免列表被两批修改交叉覆盖。
    if (_busy) {
      return const MusicImportResult(
        imported: 0,
        failures: <String>[],
        canceled: true,
      );
    }
    _busy = true;
    _error = null;
    notifyListeners();
    // 整批导入期间保持忙碌，选择器或复制中断都在外层 catch 统一提示。
    try {
      final List<PlatformFile> files = await FilePicker.pickFiles(
        type: FileType.custom,
        allowedExtensions: allowedMusicExtensions,
      );
      // 用户取消选择时不弹结果，也不触碰媒体库。
      if (files.isEmpty) {
        return const MusicImportResult(
          imported: 0,
          failures: <String>[],
          canceled: true,
        );
      }
      int imported = 0;
      final List<String> failures = <String>[];
      // 逐个导入：单首失败记录原因后继续，不让整批文件一起失败。
      for (final PlatformFile file in files) {
        // 单首导入包在独立 try 中，失败只记入失败清单。
        try {
          final String? sourcePath = file.path;
          // 某些文件提供方不返回可读取路径，跳过并告知用户文件名。
          if (sourcePath == null) throw StateError('文件提供方未返回可读取路径');
          await MusicRepository.importFile(
            sourcePath: sourcePath,
            originalName: file.name,
          );
          imported++;
        } catch (error) {
          // 记录「文件名：原因」，界面只展示首条并告知失败数量。
          failures.add('${file.name}：$error');
        }
      }
      await _reloadTracks();
      // 正在播放时把新列表同步给原生，保留当前歌曲和播放进度。
      if (currentPath != null) await _syncQueue();
      return MusicImportResult(
        imported: imported,
        failures: failures,
        canceled: false,
      );
    } catch (error) {
      // 选择器异常等整批级失败统一显示在页面顶部，并保持原有媒体库。
      _error = '导入音乐失败：$error';
      return MusicImportResult(
        imported: 0,
        failures: <String>['$error'],
        canceled: false,
      );
    } finally {
      // 无论成功、取消或失败都解除忙碌并刷新按钮可用状态。
      _busy = false;
      notifyListeners();
    }
  }

  /// 让用户为指定歌曲选择并导入歌词文件（带时间轴的 .lrc 或无时间轴的纯文本）；返回是否保存成功。
  ///
  /// 支持 .lrc 与 .txt（UTF-8/GBK 自动识别）以及 QQ 音乐 .qrc 加密歌词（离线自动解密）。
  /// 纯文本会保存为静态歌词，可在歌词页手动校准时间。
  /// 歌词正文写入 music.db 的该歌曲记录；若原生队列仍在运行，同时同步整份队列。
  Future<bool> importLyrics(MusicTrack track) async {
    // 忙碌时拒绝重入，避免与音频导入、删除交叉修改同一批歌曲记录。
    if (_busy) {
      _error = '正在处理其他操作，请稍后再导入歌词。';
      notifyListeners();
      return false;
    }
    // 没有数据库主键的歌曲还没有落库，无法保存歌词。
    if (track.id <= 0) {
      _error = '这首歌尚未保存到媒体库，无法导入歌词。';
      notifyListeners();
      return false;
    }
    _busy = true;
    _error = null;
    notifyListeners();
    // 选择器、文件读取、解码与数据库写入统一包在外层 try，失败时保留原有歌词。
    try {
      // 用 FileType.any 避免 Android 无 lrc MIME 时被过滤掉；后缀在下方自行校验。
      final PlatformFile? file = await FilePicker.pickFile(
        dialogTitle: '选择歌词文件（.lrc / .txt / .qrc）',
        type: FileType.any,
      );
      // 用户取消选择时直接结束，不改已有歌词也不显示错误。
      if (file == null) return false;
      final String fileName = file.name.toLowerCase();
      final bool isQrc = fileName.endsWith('.qrc');
      final bool isTextLyrics =
          fileName.endsWith('.lrc') || fileName.endsWith('.txt');
      // 只接受 .lrc、.txt 与 .qrc：避免误选音频或图片后把二进制内容存成歌词。
      if (!isQrc && !isTextLyrics) {
        _error = '请选择 .lrc、.txt 或 .qrc 格式的歌词文件。';
        return false;
      }
      final List<int> bytes = await file.readAsBytes();
      // QRC 是 QQ 音乐的加密歌词，先离线解密转成 LRC；普通歌词仍按 UTF-8/GBK 读取。
      final String text = (isQrc ? decodeQrcLyrics(bytes) : decodeLyricsBytes(bytes))
          .trim();
      // 至少要有时轴歌词或纯文本歌词，空文件与乱码一律拒绝，避免把已有歌词覆盖掉。
      final bool hasTimed = LrcDocument.parse(text) != null;
      final bool hasPlain = plainLyricLines(text).isNotEmpty;
      if (!hasTimed && !hasPlain) {
        _error = '歌词文件是空的，或没有可显示的歌词内容。';
        return false;
      }
      return await _saveLyricsContent(track, text);
    } catch (error) {
      // 读取、解码或数据库异常统一转成页面可读错误，不破坏已有歌词。
      _error = '导入歌词失败：$error';
      return false;
    } finally {
      // 成功、失败或取消都解除忙碌并刷新界面上的按钮与错误条。
      _busy = false;
      notifyListeners();
    }
  }

  /// 保存校准页组装好的带时间轴 LRC；返回是否保存成功。
  Future<bool> saveTimedLyrics(MusicTrack track, String timedLrc) async {
    // 忙碌时拒绝重入，校准页一次只能保存一份歌词。
    if (_busy) {
      _error = '正在处理其他操作，请稍后再保存歌词时间。';
      notifyListeners();
      return false;
    }
    // 记录尚未落库时没有可写入的歌曲行。
    if (track.id <= 0) {
      _error = '这首歌尚未保存到媒体库，无法保存歌词时间。';
      notifyListeners();
      return false;
    }
    // 校准结果必须仍能被解析器读成带时间轴的歌词，否则拒绝保存。
    if (LrcDocument.parse(timedLrc) == null) {
      _error = '校准结果没有有效的时间标签，请检查每句时间。';
      notifyListeners();
      return false;
    }
    _busy = true;
    _error = null;
    notifyListeners();
    // 数据库写入统一包在 try 内，失败时保留数据库里的原歌词。
    try {
      return await _saveLyricsContent(track, timedLrc);
    } catch (error) {
      // 数据库异常转成页面可见错误，原歌词保留在数据库里不变。
      _error = '保存歌词时间失败：$error';
      return false;
    } finally {
      // 无论成功失败都解除忙碌并刷新界面。
      _busy = false;
      notifyListeners();
    }
  }

  /// 把已经校验过的歌词文本写入 music.db 并同步原生队列；调用方负责忙碌状态。
  Future<bool> _saveLyricsContent(MusicTrack track, String text) async {
    final bool saved = await MusicRepository.saveLyrics(track.id, text);
    // 数据库中没有对应歌曲时说明列表已过期，明确报错而不是显示成功。
    if (!saved) {
      _error = '保存歌词失败：这首歌可能已被删除，请返回列表后重试。';
      return false;
    }
    await _reloadTracks();
    // 原生服务正在持有队列时同步整份队列，让当前曲目与后续自动切歌都拿到新歌词。
    if (currentPath != null) await _syncQueue();
    return true;
  }

  /// 从媒体库删除一首歌；若正在播放它，先停止服务再删文件。
  Future<void> deleteTrack(MusicTrack track) async {
    // 忙碌中或无效记录不处理，避免重复删除同一数据库行。
    if (_busy || track.id <= 0) return;
    _busy = true;
    _error = null;
    notifyListeners();
    // 删除需要先停当前播放再删文件，整个流程保持忙碌防重复点击。
    try {
      final bool deletingCurrent = currentPath == track.path;
      // 删除当前歌曲前先让原生释放音频文件，避免播放器持有已删除路径。
      if (deletingCurrent) {
        await _send(<String, Object?>{'op': 'stop'});
        _track = null;
      }
      await MusicRepository.deleteTrack(track);
      await _reloadTracks();
      // 删除非当前歌曲时同步队列，保证原生下标与新列表一致。
      if (!deletingCurrent && currentPath != null) await _syncQueue();
    } catch (error) {
      // 数据库或文件错误显示在顶部，列表下次重载时再对齐真实状态。
      _error = '删除歌曲失败：$error';
    } finally {
      // 成功或失败都解除忙碌并刷新列表与按钮状态。
      _busy = false;
      notifyListeners();
    }
  }

  /// 从数据库重读歌曲列表，保持 _tracks 实例不变以便界面安全遍历。
  Future<void> _reloadTracks() async {
    final List<MusicTrack> stored = await MusicRepository.loadTracks();
    _tracks
      ..clear()
      ..addAll(stored);
  }

  /// 把最新本地队列同步给原生并保留当前歌曲；在线队列播放时绝不用本地列表覆盖它。
  Future<void> _syncQueue() async {
    // 当前播放的是 QQ 在线队列时，本地导入/删除歌词不能顶掉原生里的在线队列。
    if (_queueOrigin != MusicQueueOrigin.local) return;
    final String? path = currentPath;
    // 没有当前歌曲时没有可保留的播放进度，不需要同步。
    if (path == null) return;
    final List<Map<String, Object?>> queue = _tracks
        .map((MusicTrack track) => track.toPlatformMap())
        .toList(growable: false);
    await _send(<String, Object?>{
      'op': 'setQueue',
      'queue': queue,
      'currentPath': path,
      'autoplay': false,
      'mode': _playMode.id,
    });
  }

  // ---------------- QQ 在线登录、搜索与播放调度 ----------------

  /// 手动点歌/停止的代次令牌：只有最后一次点歌请求的异步取链结果允许落地开播。
  int _playRequestVersion = 0;

  /// 同步维护 Cookie 原文、可用标记和账号展示名（不写数据库）。
  void _setQqCookieInternal(String cookie) {
    _qqCookie = cookie.trim();
    final Map<String, String> parsed = parseCookieHeader(_qqCookie);
    _qqCookieUsable = _qqCookie.isNotEmpty && isQqLoginCookie(parsed);
    _qqAccountLabel = _qqCookieUsable ? qqCookieDisplayLabel(parsed) : '';
  }

  /// 保存登录页返回的 QQ Cookie 到 music_prefs 并立即生效；校验失败返回 false。
  Future<bool> applyQqCookie(String rawCookie) async {
    final Map<String, String> parsed = parseCookieHeader(rawCookie);
    // 缺少 qqmusic_key 等核心凭证时拒绝入库，给出明确提示。
    if (!isQqLoginCookie(parsed)) {
      _error = '这段 Cookie 里缺少有效的 qqmusic_key（或 qm_keyst），请重新复制完整 Cookie。';
      notifyListeners();
      return false;
    }
    final String normalized = serializeCookieMap(parsed);
    // 数据库写入失败时不改内存状态，避免重启后前后不一致。
    try {
      await MusicRepository.saveQqCookie(normalized);
    } catch (error) {
      _error = '保存 QQ 登录态失败：$error';
      notifyListeners();
      return false;
    }
    _setQqCookieInternal(normalized);
    // 换了账号/新 Cookie 后旧的临时地址缓存和重试计数不再可信，全部清掉。
    _onlineStreamCache.clear();
    _onlineRetryUsed.clear();
    _onlineFailStreak = 0;
    _error = null;
    notifyListeners();
    return true;
  }

  /// 从上网工具共享的系统 WebView Cookie 池读取 QQ 音乐登录态并写入 music_prefs；成功返回 true。
  ///
  /// 不自己开内嵌 WebView 页，避免手机 H5 页只显示「下载 APP」找不到登录入口。
  Future<bool> syncQqCookieFromBrowser() async {
    final WebViewCookieManager cookieManager = WebViewCookieManager();
    final Map<String, String> merged = <String, String>{};
    // Android 系统 CookieManager 在同一 App 内全局共享，按 QQ 相关 URL 逐个读取合并即可拿到上网页登录态。
    final List<Uri> domains = <Uri>[
      Uri.parse('https://y.qq.com/'),
      Uri.parse('https://u.y.qq.com/'),
      Uri.parse('https://c.y.qq.com/'),
      Uri.parse('https://www.qq.com/'),
      Uri.parse('https://ptlogin2.qq.com/'),
    ];
    // 跨域读取若遇到平台异常按同步失败处理，由页面提示用户改用其它方式。
    try {
      for (final Uri domain in domains) {
        final List<WebViewCookie> cookies = await cookieManager.getCookies(
          domain: domain,
        );
        // 合并键值；空键名忽略，避免污染 Cookie 请求头。
        for (final WebViewCookie cookie in cookies) {
          final String name = cookie.name.trim();
          if (name.isEmpty) continue;
          merged[name] = cookie.value.trim();
        }
      }
    } catch (_) {
      return false;
    }
    if (!isQqLoginCookie(merged)) return false;
    return applyQqCookie(serializeCookieMap(merged));
  }

  /// 退出 QQ 登录：只删 music_prefs 中的快照，不清 WebView 全局 Cookie，不打断当前已加载音频。
  Future<void> logoutQq() async {
    // 先删数据库快照；失败时保留内存登录态并提示，防止重启后旧 Cookie 复活让人困惑。
    try {
      await MusicRepository.clearQqCookie();
    } catch (error) {
      _error = '清除 QQ 登录态失败：$error';
      notifyListeners();
      return;
    }
    _setQqCookieInternal('');
    _onlineStreamCache.clear();
    _onlineRetryUsed.clear();
    _error = null;
    notifyListeners();
  }

  /// 发起 QQ 关键词首页搜索；后发搜索通过代次标记覆盖先发迟到的结果。
  Future<void> searchOnline(String keyword) async {
    final String query = keyword.trim();
    if (query.isEmpty) return;
    final int generation = ++_onlineSearchGeneration;
    _onlineSearching = true;
    _onlineLoadingMore = false;
    _lastOnlineQuery = query;
    _onlineResults = <QqSong>[];
    _onlineResultTotal = 0;
    _onlineNextPage = 2;
    _error = null;
    notifyListeners();
    // 网络与解析异常统一转成页面顶部错误条，结束后关闭搜索 loading。
    try {
      final QqSearchResult result = await QqMusicApi.searchSongs(
        query,
        page: 1,
        pageSize: _onlinePageSize,
        cookie: _qqCookie,
      );
      // 已经有更新的搜索请求在跑或完成时，丢弃这次迟到响应。
      if (generation != _onlineSearchGeneration) return;
      _onlineResults = List<QqSong>.of(result.songs);
      _onlineResultTotal = result.total;
      _onlineNextPage = result.page + 1;
      _error = null;
    } catch (error) {
      if (generation != _onlineSearchGeneration) return;
      _error = _onlineErrorText(error, prefix: '搜索失败');
    } finally {
      // 只属于当前最新代次时才关闭 loading 并通知刷新。
      if (generation == _onlineSearchGeneration) {
        _onlineSearching = false;
        notifyListeners();
      }
    }
  }

  /// 加载下一页搜索结果并按 trackPath 去重追加；正在加载或无更多结果时忽略。
  Future<void> loadMoreOnline() async {
    if (_onlineLoadingMore || _onlineSearching || !hasMoreOnline) return;
    final int generation = _onlineSearchGeneration;
    final String query = _lastOnlineQuery;
    final int page = _onlineNextPage;
    _onlineLoadingMore = true;
    notifyListeners();
    // 翻页请求失败保留已加载的列表，只显示错误原因。
    try {
      final QqSearchResult result = await QqMusicApi.searchSongs(
        query,
        page: page,
        pageSize: _onlinePageSize,
        cookie: _qqCookie,
      );
      // 用户在翻页途中发起了新关键词搜索时丢弃旧翻页结果。
      if (generation != _onlineSearchGeneration) return;
      final Set<String> seen = _onlineResults
          .map((QqSong song) => song.trackPath)
          .toSet();
      final List<QqSong> merged = List<QqSong>.of(_onlineResults);
      // 追加新页里尚未出现过的歌曲，防止跨页重复曲目在列表里出现两次。
      for (final QqSong song in result.songs) {
        if (seen.add(song.trackPath)) merged.add(song);
      }
      _onlineResults = merged;
      _onlineResultTotal = result.total;
      _onlineNextPage = page + 1;
      _error = null;
    } catch (error) {
      if (generation != _onlineSearchGeneration) return;
      _error = _onlineErrorText(error, prefix: '加载更多失败');
    } finally {
      // 只处理仍属于当前搜索代次的翻页收尾。
      if (generation == _onlineSearchGeneration) {
        _onlineLoadingMore = false;
        notifyListeners();
      }
    }
  }

  /// 点击搜索结果第 [index] 首：把当前搜索结果快照作为在线临时队列，从可播的一首开始播放。
  ///
  /// 选中的那首取不到地址（无版权/会员限制）时按顺序尝试后面最多 3 首；全部失败则报错不动原队列。
  Future<void> playOnlineIndex(int index) async {
    if (index < 0 || index >= _onlineResults.length) return;
    final int version = ++_playRequestVersion;
    final List<QqSong> candidateQueue = List<QqSong>.of(_onlineResults);
    await _ensureNotificationPermission();
    // 候选下标按点击位置向后依次尝试（列表循环不足时绕回开头，但总数不超过上限，绝不死循环）。
    final int maxAttempts = candidateQueue.length < _maxOnlineFailStreak
        ? candidateQueue.length
        : _maxOnlineFailStreak;
    final List<int> candidateIndices = <int>[];
    final Set<int> usedIndices = <int>{};
    for (int offset = 0; offset < maxAttempts; offset++) {
      final int candidate = (index + offset) % candidateQueue.length;
      if (usedIndices.add(candidate)) candidateIndices.add(candidate);
    }

    String lastReason = '';
    int failedCount = 0;
    // 逐个候选尝试取链；拿到第一首可播地址后再一次性下发队列给原生，避免未取链队列反复触发原生回调。
    for (final int targetIndex in candidateIndices) {
      // 用户中途改点了本地歌、别的在线歌或停止播放时立即终止本次点击任务。
      if (version != _playRequestVersion) return;
      final QqSong song = candidateQueue[targetIndex];
      // 歌词和封面后台并行准备，不阻塞音频流开播。
      unawaited(_enrichOnlineSongMedia(song));
      // 单曲取链失败按版权/网络异常处理，鉴权失败则不再继续试后面的歌。
      try {
        await _ensureOnlineStream(song, forceRefresh: false);
        if (version != _playRequestVersion) return;
        // 更新当前在线队列映射与来源标记后下发原生 setQueue。
        _onlineQueueSongs = candidateQueue;
        _queueOrigin = MusicQueueOrigin.qq;
        _onlineRetryUsed.clear();
        _onlineFailStreak = 0;
        final List<Map<String, Object?>> platformQueue = _onlineQueueSongs
            .map(_onlinePlatformMap)
            .toList(growable: false);
        await _send(<String, Object?>{
          'op': 'setQueue',
          'queue': platformQueue,
          'index': targetIndex,
          'autoplay': true,
          'mode': _playMode.id,
        });
        // 自动跳过前几个不可播曲目时给出明确反馈，否则保持无错误条。
        if (failedCount > 0) {
          _error = '前面 $failedCount 首歌曲无可用播放地址，已自动切到「${song.title}」';
          notifyListeners();
        }
        unawaited(_prefetchOnlineStreams(candidateQueue, targetIndex));
        return;
      } catch (error) {
        failedCount++;
        lastReason = _onlineErrorText(error);
        // Cookie 失效属于账号级问题，跳其它歌同样失败，直接退出循环提示重新登录。
        if (error is QqApiException && error.authError) break;
      }
    }
    // 所有候选都失败且没有新的点歌请求覆盖时展示最近原因。
    if (version != _playRequestVersion) return;
    _error = lastReason.isNotEmpty ? lastReason : '所选歌曲暂时无法在线播放';
    notifyListeners();
  }

  /// 组装传给原生的在线队列条目：path 用稳定 qq://mid，有缓存流时才附带 playUrl 与请求头。
  Map<String, Object?> _onlinePlatformMap(QqSong song) {
    final _ResolvedOnlineStream? stream = _freshStreamCache(song.songmid);
    return <String, Object?>{
      'path': song.trackPath,
      'source': 'qq',
      'title': song.title,
      'artist': song.artist,
      'album': song.album,
      'durationMs': song.durationMs,
      'coverPath': _onlineCoverCache[song.songmid],
      'lrc': _onlineLrcCache[song.songmid],
      if (stream != null) 'playUrl': stream.url,
      if (stream != null) 'headers': stream.headers,
    };
  }

  /// 读取内存里尚未超过 TTL 的播放流缓存；过期或不存在时返回 null。
  _ResolvedOnlineStream? _freshStreamCache(String songmid) {
    final _ResolvedOnlineStream? cached = _onlineStreamCache[songmid];
    if (cached == null) return null;
    final int age = DateTime.now().millisecondsSinceEpoch - cached.fetchedAtMs;
    // 负 age（系统改时间）或超过 20 分钟都视为过期，下次重新取链。
    if (age < 0 || age >= _streamCacheTtlMs) return null;
    return cached;
  }

  /// 获取一首歌的在线流；优先命中未过期内存缓存，同一首歌的并发取链共享同一个 Future。
  Future<_ResolvedOnlineStream> _ensureOnlineStream(
    QqSong song, {
    required bool forceRefresh,
  }) {
    final String path = song.trackPath;
    if (!forceRefresh) {
      final _ResolvedOnlineStream? cached = _freshStreamCache(song.songmid);
      if (cached != null) return Future<_ResolvedOnlineStream>.value(cached);
    }
    final Future<_ResolvedOnlineStream>? running = _onlineStreamPending[path];
    if (running != null) return running;
    // 同步登记 pending Future 与 loading 标记，保证并发调用复用同一个请求。
    final Future<_ResolvedOnlineStream> future = _fetchOnlineStream(song);
    _onlineStreamPending[path] = future;
    _onlineResolvingPaths.add(path);
    notifyListeners();
    // 等待共享请求并在结束后只清理自己这一份 Future（防误删后来新起的请求）。
    return future.whenComplete(() {
      if (identical(_onlineStreamPending[path], future)) {
        _onlineStreamPending.remove(path);
      }
      _onlineResolvingPaths.remove(path);
      notifyListeners();
    });
  }

  /// 实际调用 QQ 接口按 320k→128k→默认流降级取链并写入内存缓存。
  Future<_ResolvedOnlineStream> _fetchOnlineStream(QqSong song) async {
    final QqResolvedStream resolved = await QqMusicApi.resolvePlayStream(
      song.songmid,
      cookie: _qqCookie,
    );
    final _ResolvedOnlineStream entry = (
      url: resolved.url,
      headers: resolved.headers,
      qualityLabel: resolved.qualityLabel,
      filename: resolved.filename,
      fetchedAtMs: DateTime.now().millisecondsSinceEpoch,
    );
    _onlineStreamCache[song.songmid] = entry;
    return entry;
  }

  /// 处理原生「遇到未解析地址的在线曲目」事件：取链后交给 replaceOnlineStream 开播。
  void _handleOnlineTrackNeeded(Map<String, Object?> args) {
    // 本地队列或非当前队列状态的迟到事件不处理。
    if (_queueOrigin != MusicQueueOrigin.qq) return;
    final String path = (args['path'] as String?) ?? '';
    final QqSong? song = _findOnlineQueueSong(path);
    if (song == null) return;
    final int positionMs = (args['positionMs'] as num?)?.toInt() ?? 0;
    final bool autoplay = args['autoplay'] as bool? ?? true;
    unawaited(
      _resolveAndReplaceOnlineItem(
        song,
        positionMs: positionMs,
        autoplay: autoplay,
        forceRefresh: false,
      ),
    );
  }

  /// 处理原生「在线流播放失败」事件：每首歌先重取一次新地址续播，仍失败再走自动跳过。
  void _handleOnlinePlayError(Map<String, Object?> args) {
    if (_queueOrigin != MusicQueueOrigin.qq) return;
    final String path = (args['path'] as String?) ?? '';
    // 用户已经切到其它歌曲时忽略旧播放器的迟到错误。
    if (currentPath != path) return;
    final QqSong? song = _findOnlineQueueSong(path);
    if (song == null) return;
    final int positionMs = (args['positionMs'] as num?)?.toInt() ?? 0;
    final int what = (args['what'] as num?)?.toInt() ?? -1;
    final int extra = (args['extra'] as num?)?.toInt() ?? -1;
    _lastNativePlayError = '原生拉流错误码 $what/$extra';
    // 还没用过本次重试配额：强制绕开缓存重新取一次地址并从出错位置续播。
    if (!_onlineRetryUsed.contains(path)) {
      _onlineRetryUsed.add(path);
      unawaited(
        _resolveAndReplaceOnlineItem(
          song,
          positionMs: positionMs,
          autoplay: true,
          forceRefresh: true,
        ),
      );
      return;
    }
    // 已重取过仍失败：进入自动跳过流程（避免同一首歌无限报错重试）。
    if (!_onlineItemJobs.contains(path)) {
      _onlineItemJobs.add(path);
      unawaited(
        _skipOnlineAfterFailure(
          failedPath: path,
          reason: '「${song.title}」重取地址后仍无法播放（$_lastNativePlayError）',
        ).whenComplete(() => _onlineItemJobs.remove(path)),
      );
    }
  }

  /// 取链并调用原生 replaceOnlineStream 开播；失败时转入自动跳过；同 path 并发任务合并。
  Future<void> _resolveAndReplaceOnlineItem(
    QqSong song, {
    required int positionMs,
    required bool autoplay,
    required bool forceRefresh,
  }) async {
    final String path = song.trackPath;
    if (_onlineItemJobs.contains(path)) return;
    _onlineItemJobs.add(path);
    // 取链或原生替换失败统一落入跳过错曲分支；锁在 finally 释放。
    try {
      final _ResolvedOnlineStream stream = await _ensureOnlineStream(
        song,
        forceRefresh: forceRefresh,
      );
      // 取链期间用户若切回了本地队列，不再改动原生播放器。
      if (_queueOrigin != MusicQueueOrigin.qq) return;
      await _send(<String, Object?>{
        'op': 'replaceOnlineStream',
        'path': path,
        'playUrl': stream.url,
        'headers': stream.headers,
        'positionMs': positionMs < 0 ? 0 : positionMs,
        'autoplay': autoplay,
      });
      _onlineFailStreak = 0;
      unawaited(_enrichOnlineSongMedia(song));
      final int queueIndex = _onlineQueueSongs.indexWhere(
        (QqSong item) => item.trackPath == path,
      );
      if (queueIndex >= 0) {
        unawaited(_prefetchOnlineStreams(_onlineQueueSongs, queueIndex));
      }
    } catch (error) {
      final bool authError = error is QqApiException && error.authError;
      final String nativeHint = _lastNativePlayError.isEmpty
          ? ''
          : '（$_lastNativePlayError）';
      await _skipOnlineAfterFailure(
        failedPath: path,
        reason: '${_onlineErrorText(error)}$nativeHint',
        isAuthError: authError,
      );
    } finally {
      _onlineItemJobs.remove(path);
    }
  }

  /// 自动跳过失败曲目：顺序尝试后续曲目，连续失败满 3 首或鉴权失败时停止并给出提示。
  Future<void> _skipOnlineAfterFailure({
    required String failedPath,
    required String reason,
    bool isAuthError = false,
  }) async {
    if (_queueOrigin != MusicQueueOrigin.qq) return;
    final List<QqSong> queue = List<QqSong>.of(_onlineQueueSongs);
    if (queue.isEmpty) return;
    _onlineFailStreak++;
    String lastReason = reason;
    final int startIndex = queue.indexWhere(
      (QqSong song) => song.trackPath == failedPath,
    );
    if (startIndex < 0) return;
    // 从失败曲目的下一首开始尝试；顺序播放模式到队列末尾不绕回，其它模式绕回但受总数与连续失败上限约束。
    for (int step = 1; step <= queue.length; step++) {
      // 已达 3 次连续失败或中途切走队列时停止尝试。
      if (_onlineFailStreak >= _maxOnlineFailStreak ||
          _queueOrigin != MusicQueueOrigin.qq) {
        break;
      }
      final int rawIndex = startIndex + step;
      int targetIndex;
      if (rawIndex >= queue.length) {
        // 顺序播放到队尾遇到坏歌时按顺序规则收尾，不再循环跳。
        if (_playMode == MusicPlayMode.sequence) break;
        targetIndex = rawIndex % queue.length;
      } else {
        targetIndex = rawIndex;
      }
      final QqSong target = queue[targetIndex];
      // 队列只有一首歌时取模会指回失败曲本身，直接结束循环。
      if (target.trackPath == failedPath) continue;
      // 单个候选解析失败继续试下一个，但累计连续失败次数。
      try {
        final _ResolvedOnlineStream stream = await _ensureOnlineStream(
          target,
          forceRefresh: false,
        );
        if (_queueOrigin != MusicQueueOrigin.qq) return;
        // 原生按 path 找到目标队列项、更新其流地址并直接切到该项播放。
        await _send(<String, Object?>{
          'op': 'replaceOnlineStream',
          'path': target.trackPath,
          'playUrl': stream.url,
          'headers': stream.headers,
          'positionMs': 0,
          'autoplay': true,
        });
        _onlineFailStreak = 0;
        _error = '已自动跳过无法播放的在线歌曲，当前播放「${target.title}」';
        notifyListeners();
        unawaited(_enrichOnlineSongMedia(target));
        unawaited(_prefetchOnlineStreams(queue, targetIndex));
        return;
      } catch (error) {
        _onlineFailStreak++;
        lastReason = _onlineErrorText(error);
        // 登录态失效时不再继续自动跳过其余歌曲，直接走停止提示。
        if (error is QqApiException && error.authError) {
          isAuthError = true;
          break;
        }
      }
    }
    // 达到上限或无后续候选：停止前台服务并展示明确原因，不让队列卡在加载中。
    await _send(<String, Object?>{'op': 'stop'});
    _onlineQueueSongs = <QqSong>[];
    _onlineRetryUsed.clear();
    _onlineFailStreak = 0;
    _error = isAuthError
        ? lastReason
        : '连续无法播放在线歌曲，已停止自动跳过。最近原因：$lastReason';
    notifyListeners();
  }

  /// 在在线队列映射里按稳定 path 查找歌曲；找不到返回 null。
  QqSong? _findOnlineQueueSong(String path) {
    // 遍历当前在线队列映射，匹配稳定 trackPath。
    for (final QqSong song in _onlineQueueSongs) {
      if (song.trackPath == path) return song;
    }
    return null;
  }

  /// 后台补齐一首歌的在线歌词与封面：完成后更新内存缓存和原生队列对应项并刷新界面。
  Future<void> _enrichOnlineSongMedia(QqSong song) async {
    // 歌词只尝试拉取一次；无歌词歌曲记入已请求集合，避免每次高亮刷新反复打接口。
    if (!_onlineLyricsRequested.contains(song.songmid)) {
      _onlineLyricsRequested.add(song.songmid);
      // 歌词网络失败属于非致命情况，捕获后保持「暂无歌词」即可。
      try {
        final String lrc = await QqMusicApi.fetchLyrics(
          song.songmid,
          cookie: _qqCookie,
        );
        if (lrc.trim().isNotEmpty) {
          _onlineLrcCache[song.songmid] = lrc.trim();
          await _pushOnlineTrackMeta(song.songmid, lrc: lrc.trim());
          notifyListeners();
        }
      } catch (_) {
        // 忽略歌词异常，音频继续正常播放。
      }
    }
    // 封面未缓存时下载到 music_covers 私有目录，成功后再通知原生更新封面路径。
    if (song.albumMid.isNotEmpty &&
        _onlineCoverCache[song.songmid] == null) {
      // 封面下载失败返回 null，不影响下面歌词或其它逻辑。
      try {
        final String? coverPath = await QqMusicApi.cacheCoverImage(song.albumMid);
        if (coverPath != null && coverPath.isNotEmpty) {
          _onlineCoverCache[song.songmid] = coverPath;
          await _pushOnlineTrackMeta(song.songmid, coverPath: coverPath);
          notifyListeners();
        }
      } catch (_) {
        // 封面失败只影响封面显示，静默兜底为默认音符图标。
      }
    }
  }

  /// 把在线歌曲已就绪的歌词/封面推给原生队列更新；只更新仍在原生队列里的歌曲。
  Future<void> _pushOnlineTrackMeta(
    String songmid, {
    String? lrc,
    String? coverPath,
  }) async {
    // 不在当前原生队列里的歌不用推，避免无用通道往返。
    if (_findOnlineQueueSong('qq://$songmid') == null) return;
    final Map<String, Object?> args = <String, Object?>{
      'op': 'updateTrackMeta',
      'path': 'qq://$songmid',
    };
    // 只携带非空字段，避免用 null 覆盖掉另一项已就绪的歌词或封面。
    if (lrc != null) args['lrc'] = lrc;
    if (coverPath != null) args['coverPath'] = coverPath;
    // 元数据同步失败不影响播放本身，也不污染页面错误条。
    try {
      await MusicPlatform.command(args);
    } catch (_) {
      // 忽略原生快照更新异常；下次切换或同步时还会携带缓存值。
    }
  }

  /// 静默预取当前曲目后 1~2 首的播放地址 JSON（只取 URL 不下载音频），让自动切歌更顺滑。
  Future<void> _prefetchOnlineStreams(
    List<QqSong> queue,
    int fromIndex,
  ) async {
    // 依次预取后面两首，失败静默忽略，真正播到时会走正常取链/跳过流程。
    for (int offset = 1; offset <= 2; offset++) {
      final int targetIndex = fromIndex + offset;
      if (targetIndex < 0 || targetIndex >= queue.length) continue;
      final QqSong song = queue[targetIndex];
      if (_freshStreamCache(song.songmid) != null) continue;
      try {
        await _ensureOnlineStream(song, forceRefresh: false);
      } catch (_) {
        // 预取失败无需打扰用户；播放到这首时会重新尝试并按规则跳过。
      }
    }
  }

  /// 下载一首在线歌曲到私有音乐目录，并把同步歌词一并写入本地媒体库，自动出现在「本地」页。
  ///
  /// 返回 true 表示音频已入库（歌词若接口无数据则歌词为空，不影响音频导入）；失败返回 false 并写入 `_error`。
  Future<bool> downloadOnlineSong(QqSong song) async {
    // 同一首歌正在下载时忽略重复点击。
    if (_onlineDownloadingMids.contains(song.songmid)) return false;
    _onlineDownloadingMids.add(song.songmid);
    _error = null;
    notifyListeners();
    // 收集下载与转码产生的临时文件路径，在 finally 里统一清理。
    final List<String> tempAudioPaths = <String>[];
    try {
      // 歌词与音频并行准备：歌词拉取本身不抛异常，超时或失败也只会得到空串。
      final Future<String> lrcFuture = QqMusicApi.fetchLyrics(
        song.songmid,
        cookie: _qqCookie,
      );
      final _ResolvedOnlineStream stream = await _ensureOnlineStream(
        song,
        forceRefresh: false,
      );
      // 带标准 UA 与 Referer 把音频流下载到临时文件（尚未进入本地媒体库）。
      final ({String path, String extension}) downloaded =
          await QqMusicApi.downloadStreamAudio(
            QqResolvedStream(
              url: stream.url,
              headers: stream.headers,
              qualityLabel: stream.qualityLabel,
              filename: stream.filename,
            ),
            song.songmid,
          );
      tempAudioPaths.add(downloaded.path);
      String audioForImportPath = downloaded.path;
      String importExtension = downloaded.extension;
      // 非 MP3 兜底流在入库前先转码成真正的 MP3（带标题/歌手/专辑与封面），保证本地下载歌曲统一 MP3。
      if (importExtension != 'mp3') {
        final String mp3TempPath = await MusicExportPlatform.transcodeToMp3File(
          sourcePath: audioForImportPath,
          title: song.title,
          artist: song.artist,
          album: song.album,
        );
        tempAudioPaths.add(mp3TempPath);
        audioForImportPath = mp3TempPath;
        importExtension = 'mp3';
      }
      final String lrc = (await lrcFuture).trim();
      final String originalName =
          '${sanitizeMusicFileName(song.artist)} - '
          '${sanitizeMusicFileName(song.title)}.$importExtension';
      // 复用现有导入流程：复制到私有 music 目录、原生读标签与内嵌封面、写 music_tracks（含 lrc）。
      final MusicTrack imported = await MusicRepository.importFile(
        sourcePath: audioForImportPath,
        originalName: originalName,
        lrc: lrc.isEmpty ? null : lrc,
      );
      // 记录 songmid 与本地路径的映射供在线页显示「已下载」，映射写盘失败不影响已入库的歌曲。
      _onlineDownloadPaths[song.songmid] = imported.path;
      try {
        await MusicRepository.saveQqDownloadMap(_onlineDownloadPaths);
      } catch (_) {
        // 映射只是展示缓存，下次仍可正常播放本地歌。
      }
      if (lrc.isNotEmpty) _onlineLrcCache[song.songmid] = lrc;
      // 刷新内存中的本地媒体库列表；正在播本地队列时同步给原生（在线队列由 _syncQueue 内部跳过）。
      await _reloadTracks();
      if (currentPath != null) await _syncQueue();
      return true;
    } catch (error) {
      _error = '下载失败：${_onlineErrorText(error)}';
      notifyListeners();
      return false;
    } finally {
      // 清理临时下载与转码文件（importFile 已完成私有目录复制，源临时文件不再需要）。
      for (final String tempPath in tempAudioPaths) {
        // 临时清理失败只留系统缓存目录，不覆盖下载结果。
        try {
          final File file = File(tempPath);
          if (await file.exists()) await file.delete();
        } catch (_) {
          // 忽略清理异常。
        }
      }
      _onlineDownloadingMids.remove(song.songmid);
      notifyListeners();
    }
  }

  /// 把一首本地歌曲导出为 MP3 到系统另存为位置；非 MP3 会自动转码为真 MP3。
  ///
  /// 返回结果区分「已保存 / 用户取消 / 失败原因」，由页面决定弹 SnackBar 还是对话框。
  Future<MusicExportResult> exportSingleTrackToMp3(MusicTrack track) async {
    // 已有导出进行中时直接返回保护结果，不并发启动第二个转码任务。
    if (_exportBusy) {
      return const MusicExportResult(
        savedCount: 0,
        directCount: 0,
        convertedCount: 0,
        failures: <String>['已有导出任务正在进行'],
        cancelled: false,
      );
    }
    _exportBusy = true;
    _exportProgressText = '准备导出：${track.displayTitle}';
    notifyListeners();
    try {
      final bool isMp3 = isMp3MusicPath(track.path);
      final bool saved = await MusicExportPlatform.exportSingleMp3(
        sourcePath: track.path,
        fileName: musicMp3ExportFileName(track),
        transcode: !isMp3,
        title: track.displayTitle,
        artist: track.artist,
        album: track.album,
      );
      return MusicExportResult(
        savedCount: saved ? 1 : 0,
        directCount: saved && isMp3 ? 1 : 0,
        convertedCount: saved && !isMp3 ? 1 : 0,
        failures: const <String>[],
        cancelled: !saved,
      );
    } on PlatformException catch (error) {
      return MusicExportResult(
        savedCount: 0,
        directCount: 0,
        convertedCount: 0,
        failures: <String>['${track.displayTitle}（${error.message ?? '原生导出失败'}）'],
        cancelled: false,
      );
    } finally {
      _exportBusy = false;
      _exportProgressText = '';
      notifyListeners();
    }
  }

  /// 批量导出本地歌曲到用户选定的文件夹；先选一次文件夹，再在后台逐首写出并回传进度。
  ///
  /// 已是 MP3 的直接复制，非 MP3 的转成真 MP3；失败项汇总在结果 `failures` 中，不中断后续曲目。
  Future<MusicExportResult> exportTracksToMp3Folder(
    List<MusicTrack> tracks,
  ) async {
    if (_exportBusy || tracks.isEmpty) {
      return const MusicExportResult(
        savedCount: 0,
        directCount: 0,
        convertedCount: 0,
        failures: <String>['没有可导出的歌曲'],
        cancelled: false,
      );
    }
    // 选择系统目标文件夹阶段不置 busy 进度条，取消选择直接静默返回。
    final String? treeUri;
    try {
      treeUri = await MusicExportPlatform.pickExportFolder();
    } on PlatformException catch (error) {
      return MusicExportResult(
        savedCount: 0,
        directCount: 0,
        convertedCount: 0,
        failures: <String>['打开文件夹选择器失败：${error.message ?? ''}'],
        cancelled: false,
      );
    }
    // 用户放弃选择文件夹时返回取消状态。
    if (treeUri == null || treeUri.isEmpty) {
      return const MusicExportResult(
        savedCount: 0,
        directCount: 0,
        convertedCount: 0,
        failures: <String>[],
        cancelled: true,
      );
    }

    _exportBusy = true;
    _exportProgressText = '共 ${tracks.length} 首，准备开始导出…';
    notifyListeners();
    // 原生逐首开始处理前推送进度；更新文案通知界面刷新，但不触碰播放状态。
    MusicExportPlatform.setProgressListener((Map<String, Object?> info) {
      final int current = (info['index'] as num?)?.toInt() ?? 0;
      final int total = (info['total'] as num?)?.toInt() ?? tracks.length;
      final String title = info['title'] as String? ?? '';
      _exportProgressText = '正在导出 $current/$total：$title';
      notifyListeners();
    });

    try {
      final List<Map<String, Object?>> items = <Map<String, Object?>>[
        for (final MusicTrack track in tracks)
          <String, Object?>{
            'sourcePath': track.path,
            'fileName': musicMp3ExportFileName(track),
            'transcode': !isMp3MusicPath(track.path),
            'title': track.displayTitle,
            'artist': track.artist,
            'album': track.album,
          },
      ];
      final Map<String, Object?> summary = await MusicExportPlatform.exportBatchMp3(
        treeUri: treeUri,
        items: items,
      );
      final int direct = (summary['directCount'] as num?)?.toInt() ?? 0;
      final int converted = (summary['convertedCount'] as num?)?.toInt() ?? 0;
      final List<String> failures = <String>[
        for (final Object? item in (summary['failures'] as List<Object?>? ?? const <Object?>[]))
          item.toString(),
      ];
      return MusicExportResult(
        savedCount: direct + converted,
        directCount: direct,
        convertedCount: converted,
        failures: failures,
        cancelled: summary['cancelled'] as bool? ?? false,
      );
    } on PlatformException catch (error) {
      return MusicExportResult(
        savedCount: 0,
        directCount: 0,
        convertedCount: 0,
        failures: <String>[error.message ?? '批量导出异常中断'],
        cancelled: false,
      );
    } finally {
      MusicExportPlatform.setProgressListener(null);
      _exportBusy = false;
      _exportProgressText = '';
      notifyListeners();
    }
  }

  /// 请求中途取消当前正在进行的 MP3 导出；已写完整的文件保留，正在写的半成品由原生清理。
  void cancelExport() {
    if (!_exportBusy) return;
    unawaited(MusicExportPlatform.cancelExport());
  }

  /// 把异常对象整理成用户可读文本；prefix 非空时加在普通异常前面。
  String _onlineErrorText(Object error, {String prefix = ''}) {
    // 已格式化的 QqApiException 直接返回其中文说明。
    if (error is QqApiException) return error.message;
    return prefix.isEmpty ? '$error' : '$prefix：$error';
  }

  // ---------------- 公共辅助 ----------------

  /// 清空错误提示；用户点掉错误条时调用。
  void clearError() {
    // 没有错误时不需要通知界面重建。
    if (_error == null) return;
    _error = null;
    notifyListeners();
  }

  /// 向原生发送一条播放命令并合并回复快照；异常转换成页面可见的错误。
  Future<Map<String, Object?>?> _send(Map<String, Object?> arguments) async {
    // 通道调用及快照合并统一在这里处理，失败时保留上一次有效状态。
    try {
      final Map<String, Object?>? reply = await MusicPlatform.command(
        arguments,
      );
      // 有的命令没有返回值，只有返回状态时才合并。
      if (reply != null) _applyState(reply, notify: false);
      _error = null;
      notifyListeners();
      return reply;
    } catch (error) {
      // 原生命令失败时把异常转成页面可读错误，保留最近一次有效状态。
      _error = '播放操作失败：$error';
      notifyListeners();
      return null;
    }
  }

  /// 把通道参数安全转换为字符串键 Map；不是 Map 时返回 null。
  static Map<String, Object?>? _asMap(Object? value) {
    // 非 Map 的脏数据不能让控制器崩溃。
    if (value is! Map) return null;
    return value.cast<String, Object?>();
  }
}
// #endregion
