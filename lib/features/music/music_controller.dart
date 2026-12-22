// ─────────────────────────────────────────────────────────────
// 文件：lib/features/music/music_controller.dart
// 职责：音乐主界面的唯一状态控制器：加载媒体库与偏好、连接原生播放宿主、
//       转发播放/音频与歌词导入/删除/悬浮窗命令，并用 250ms 定时器推进播放进度显示。
// 对外入口：MusicController.instance、initialize、importFiles、importLyrics、deleteTrack、
//           playIndex、toggle、next、previous、seek、stop、setPlayMode、
//           setOverlayStyle、showOverlay、hideOverlay。
// 取舍：控制器是应用级单例，页面销毁后仍保留状态；真正的播放与通知由原生
//       前台服务负责，因此离开工具页、锁屏或划走任务后音乐继续播放。
//       定时器只在「正在播放」时存在，暂停后立即停掉，避免空耗界面刷新。
// ─────────────────────────────────────────────────────────────

import 'dart:async';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'lrc_domain.dart';
import 'music_domain.dart';
import 'music_platform.dart';
import 'music_repository.dart';
import 'qrc_decoder.dart';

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

  /// 当前选中的歌曲对象；用于读取标题、歌手、封面和歌词。
  MusicTrack? get currentTrack {
    final String? path = currentPath;
    // 没有当前路径说明播放器已停止或还没选歌。
    if (path == null) return null;
    // 在媒体库中按路径找回完整记录，避免界面直接依赖原生快照里的展示文案。
    for (final MusicTrack track in _tracks) {
      // 路径一致的那条就是当前歌曲，直接返回完整记录。
      if (track.path == path) return track;
    }
    // 歌曲刚被删除时可能短时间找不到对应记录，交给界面按无当前歌曲显示。
    return null;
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
      _tracks
        ..clear()
        ..addAll(stored);
      _overlayStyle = style;
      _playMode = mode;
      _lyricsLines = lines;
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

  /// 播放列表中的第 [index] 首；先确保通知权限，再把整份队列交给原生服务。
  Future<void> playIndex(int index) async {
    // 下标越界说明界面数据与列表不同步，直接忽略而不是让原生抛异常。
    if (index < 0 || index >= _tracks.length) return;
    await _ensureNotificationPermission();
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

  /// 停止播放并结束前台服务；队列保留在本地数据库，下次点歌重新开始。
  Future<void> stop() async {
    await _send(<String, Object?>{'op': 'stop'});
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

  /// 把最新队列同步给原生并保留当前歌曲；当前歌曲已不存在时原生会停止播放。
  Future<void> _syncQueue() async {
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
