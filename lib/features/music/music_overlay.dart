// ─────────────────────────────────────────────────────────────
// 文件：lib/features/music/music_overlay.dart
// 职责：音乐桌面悬浮窗的独立 Flutter 引擎入口与界面：迷你播放器、桌面歌词、
//       播放控制、歌词跟随和窗口尺寸切换。
// 对外入口：runMusicOverlay（由 main.dart 的 musicOverlayMain 转调）。
// 取舍：悬浮引擎不读数据库、不加载工具箱；歌曲标题、歌词和播放位置都由原生
//       播放服务经通道推送，主应用与悬浮窗不会各持一套播放状态。
//       顶部 26 逻辑像素留给原生拖动层，下面全部触摸交给 Flutter 按钮。
// ─────────────────────────────────────────────────────────────

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'lrc_domain.dart';
import 'music_domain.dart';

// #region 悬浮通道
/// 悬浮引擎与原生音乐宿主之间的固定通道；与 MusicHost.OVERLAY_CHANNEL 一致。
class MusicOverlayPlatform {
  /// 私有构造，只暴露静态入口。
  MusicOverlayPlatform._();

  /// 悬浮引擎通道；主界面使用另一条 music_ui 通道。
  static const MethodChannel channel = MethodChannel(
    'com.love.mingyp/music_overlay',
  );

  /// 报告悬浮引擎已准备好，并取回当前状态与样式。
  static Future<Map<String, Object?>?> ready() async {
    final Object? reply = await channel.invokeMethod<Object?>('ready');
    return _asMap(reply);
  }

  /// 转发播放命令；返回执行后的状态快照。
  static Future<Map<String, Object?>?> command(
    Map<String, Object?> arguments,
  ) async {
    final Object? reply = await channel.invokeMethod<Object?>(
      'command',
      arguments,
    );
    return _asMap(reply);
  }

  /// 请求原生调整悬浮窗尺寸；宽度和高度使用逻辑像素，由原生换算成 dp。
  static Future<void> resize(double width, double height) async {
    await channel.invokeMethod<void>('resize', <String, Object?>{
      'width': width,
      'height': height,
    });
  }

  /// 关闭悬浮窗；音乐继续播放。
  static Future<void> hide() async {
    await channel.invokeMethod<void>('hideOverlay');
  }

  /// 打开主应用。
  static Future<void> openApp() async {
    await channel.invokeMethod<void>('openApp');
  }

  /// 把原生 Map 安全转换为字符串键 Map；类型不符时返回 null。
  static Map<String, Object?>? _asMap(Object? value) {
    // 非 Map 的返回值不能当作状态使用。
    if (value is! Map) return null;
    return value.cast<String, Object?>();
  }
}
// #endregion

// #region 悬浮控制器
/// 悬浮窗状态：播放快照、当前歌曲、歌词、样式与进度插值。
class MusicOverlayController extends ChangeNotifier {
  /// 构造控制器；通道处理器由入口函数安装，避免在构造里重复接管。
  MusicOverlayController();

  /// 原生最近一次状态快照。
  Map<String, Object?>? _state;

  /// 当前歌曲的轻量快照；只在切歌或停止时更新。
  Map<String, Object?>? _track;

  /// 当前悬浮样式。
  MusicOverlayStyle _style = MusicOverlayStyle.mini;

  /// 歌词显示行数（1 或 2）；桌面歌词与透明歌词共用，状态栏歌词固定单行。
  int _lyricsLines = 2;

  /// 最近一次快照到达时间，用于两次推送之间插值进度。
  DateTime _stateAt = DateTime.now();

  /// 播放中的 250ms 刷新计时器。
  Timer? _ticker;

  /// 最近一条错误提示；显示在悬浮窗顶部一行。
  String? _error;

  /// 最近解析的歌词原文、时间轴结果与纯文本全文，避免高频重建重复解析。
  String? _lrcSource;
  LrcDocument? _lrcDocument;
  String? _plainText;

  /// 当前是否正在播放。
  bool get playing => _state?['playing'] == true;

  /// 当前歌曲是否已准备完成。
  bool get prepared => _state?['prepared'] == true;

  /// 当前样式。
  MusicOverlayStyle get style => _style;

  /// 当前歌词显示行数：1 为单行，2 为双行。
  int get lyricsLines => _lyricsLines;

  /// 最近错误；没有时为 null。
  String? get error => _error;

  /// 当前歌曲标题；没有当前歌曲时显示占位。
  String get title => _text(_track?['title'], '未在播放');

  /// 当前歌手；没有时显示「未知歌手」。
  String get artist => _text(_track?['artist'], '未知歌手');

  /// 封面缓存路径；没有封面时为 null。
  String? get coverPath {
    final Object? value = _track?['coverPath'];
    return value is String && value.trim().isNotEmpty ? value : null;
  }

  /// 当前总时长毫秒。
  int get durationMs => (_state?['durationMs'] as num?)?.toInt() ?? 0;

  /// 当前进度毫秒；播放中用到达时间插值，暂停时直接使用快照。
  int get positionMs {
    final int base =
        ((_state?['positionMs'] as num?)?.toInt() ?? 0)
            .clamp(0, 1 << 30)
            .toInt();
    // 暂停或停止时不推进时间。
    if (!playing) return base;
    final int elapsed = DateTime.now().difference(_stateAt).inMilliseconds;
    // 系统时钟回拨时 elapsed 可能为负，按 0 处理避免进度倒退。
    final int raw = base + (elapsed < 0 ? 0 : elapsed);
    final int total = durationMs;
    // 已知总时长时把插值钳在结尾。
    if (total > 0 && raw > total) return total;
    return raw;
  }

  /// 当前歌词文档；有时间轴时返回解析结果，纯文本歌词或没有歌词时为 null。
  LrcDocument? get lyrics {
    final Object? raw = _track?['lrc'];
    // 只有非空字符串才是可用歌词，其它类型统一视为没有歌词。
    final String? source = raw is String && raw.trim().isNotEmpty ? raw : null;
    // 歌词原文没变时复用上次解析结果。
    if (source == _lrcSource) return _lrcDocument;
    _lrcSource = source;
    _lrcDocument = LrcDocument.parse(source);
    // 没有时间轴的歌词拆成纯文本全文并缓存，迷你歌词与桌面歌词都从这里取。
    _plainText = _lrcDocument == null && source != null
        ? plainLyricLines(source).join('\n')
        : null;
    return _lrcDocument;
  }

  /// 当前歌曲的纯文本（未校准时间轴）歌词全文；已有时间轴或没有歌词时为 null。
  String? get plainLyricsText {
    // 先触发 lyrics getter 刷新纯文本缓存，已有时间轴时不再走静态歌词分支。
    final LrcDocument? document = lyrics;
    if (document != null) return null;
    final String? text = _plainText;
    // 只含元数据或空白的纯文本没有可显示行，视为没有纯文本歌词。
    return text == null || text.isEmpty ? null : text;
  }

  /// 当前应高亮的歌词行；还没到第一行时为 null。
  String? get currentLyric => lyrics?.textAt(positionMs);

  /// 下一句歌词；用于桌面歌词的第二行提示。
  String? get nextLyric {
    final LrcDocument? document = lyrics;
    // 没有歌词文档时没有下一句。
    if (document == null) return null;
    final int index = document.indexAt(positionMs);
    // 还处在前奏（当前行号为 -1）时把第一句当作下一句，其余取当前行之后一句。
    final int next = index < 0 ? 0 : index + 1;
    // 已经是最后一句或空文档时不再显示下一句。
    if (next < 0 || next >= document.lines.length) return null;
    return document.lines[next].text;
  }

  /// 应用原生 ready 回复：恢复样式和最后状态，并按样式请求窗口尺寸。
  void applyReady(Map<String, Object?>? ready) {
    final Object? styleId = ready?['style'];
    // 原生样式标识不是字符串时退回迷你播放器，避免悬浮窗无法渲染。
    _style = MusicOverlayStyle.fromId(styleId is String ? styleId : null);
    final Object? lineValue = ready?['lines'];
    // 行数只接受数字 1，其余（缺失、2 或异常值）回落双行，保证窗口尺寸与布局一致。
    _lyricsLines = lineValue is num && lineValue.toInt() == 1 ? 1 : 2;
    final Object? readyError = ready?['error'];
    // 入口连接原生失败时把原因带到悬浮窗内，而不是留一块透明窗口。
    if (readyError is String && readyError.trim().isNotEmpty) {
      _error = '连接播放服务失败：${readyError.trim()}';
    }
    final Map<String, Object?>? snapshot = _asMap(ready?['state']);
    // 有历史快照时先合并，避免悬浮窗首帧显示空白。
    if (snapshot != null) _applyState(snapshot, notify: false);
    unawaited(_resizeForStyle());
    notifyListeners();
  }

  /// 处理原生推送：状态、样式切换和错误提示。
  Future<dynamic> handlePlatformCall(MethodCall call) async {
    switch (call.method) {
      // 播放状态：合并快照并刷新界面。
      case 'state':
        final Map<String, Object?>? snapshot = _asMap(call.arguments);
        // 空快照直接忽略，保留当前显示。
        if (snapshot != null) _applyState(snapshot);
        return null;
      // 主界面切换了悬浮样式：立即改布局并请求原生调整窗口大小。
      case 'style':
        final Object? styleId = call.arguments;
        // 只接受字符串样式标识，异常参数退回迷你播放器而不是让悬浮界面崩溃。
        _style = MusicOverlayStyle.fromId(
          styleId is String ? styleId : null,
        );
        unawaited(_resizeForStyle());
        notifyListeners();
        return null;
      // 主界面切换了歌词行数：立即重排歌词并调整窗口高度。
      case 'lines':
        final Object? lineValue = call.arguments;
        // 行数只接受数字 1，其它值统一按双行布局处理。
        _lyricsLines = lineValue is num && lineValue.toInt() == 1 ? 1 : 2;
        unawaited(_resizeForStyle());
        notifyListeners();
        return null;
      // 原生服务错误：在悬浮窗顶部显示一行提示。
      case 'error':
        // 非字符串错误统一使用通用文案，避免悬浮窗展示 null。
        _error = call.arguments is String
            ? call.arguments as String
            : '播放服务发生错误。';
        notifyListeners();
        return null;
      // 未知方法明确报错，避免协议改了一半时静默失效。
      default:
        throw MissingPluginException('未知音乐悬浮方法：${call.method}');
    }
  }

  /// 应用状态快照；track 键缺席表示沿用当前歌曲，显式 null 表示停止。
  void _applyState(Map<String, Object?> snapshot, {bool notify = true}) {
    _state = snapshot;
    _stateAt = DateTime.now();
    // 只有快照携带 track 键时才改当前歌曲，高频进度推送不带该键。
    if (snapshot.containsKey('track')) {
      _track = _asMap(snapshot['track']);
    } else if ((snapshot['index'] as num?)?.toInt() == -1) {
      // 服务停止时 index 为 -1，即使没带 track 也清空当前歌曲。
      _track = null;
    }
    _syncTicker();
    // ready 合并阶段先不通知，由 applyReady 统一刷新一次。
    if (notify) notifyListeners();
  }

  /// 按播放状态启停进度刷新计时器。
  void _syncTicker() {
    // 播放中复用同一个周期计时器，避免多次状态推送叠加多个定时回调。
    if (playing) {
      _ticker ??= Timer.periodic(
        const Duration(milliseconds: 250),
        // 定时只触发重建，进度由 positionMs getter 按到达时间插值。
        (_) => notifyListeners(),
      );
    } else {
      // 暂停或停止时立即取消计时器，避免悬浮窗空耗 CPU。
      _ticker?.cancel();
      _ticker = null;
    }
  }

  /// 按当前样式与歌词行数请求窗口尺寸；状态栏歌词固定单行，其它歌词样式跟随行数设置。
  Future<void> _resizeForStyle() async {
    final double width;
    final double height;
    // 状态栏歌词固定单行并贴屏幕顶部，窗口只需容纳一行字。
    if (_style == MusicOverlayStyle.statusBar) {
      width = 360;
      height = 36;
    } else if (_style == MusicOverlayStyle.transparent) {
      // 透明歌词没有背景卡片与拖动把手留白，两行比单行多一行行高。
      width = 360;
      height = _lyricsLines == 1 ? 72 : 104;
    } else if (_style == MusicOverlayStyle.lyrics) {
      // 桌面歌词保留顶部把手与歌词区，单行时把下部多余高度收紧。
      width = 330;
      height = _lyricsLines == 1 ? 190 : 210;
    } else {
      // 迷你播放器使用固定尺寸，不受歌词行数设置影响。
      width = 270;
      height = 170;
    }
    // 把计算好的尺寸交给原生服务更新窗口；尺寸调整失败只显示提示，不改变当前布局。
    try {
      await MusicOverlayPlatform.resize(width, height);
    } catch (error) {
      // 尺寸调整失败只显示在悬浮窗内，当前布局仍按固定逻辑尺寸渲染。
      _error = '调整悬浮窗尺寸失败：$error';
      notifyListeners();
    }
  }

  /// 播放/暂停。
  Future<void> toggle() => _command(<String, Object?>{'op': 'toggle'});

  /// 上一首。
  Future<void> previous() => _command(<String, Object?>{'op': 'previous'});

  /// 下一首。
  Future<void> next() => _command(<String, Object?>{'op': 'next'});

  /// 关闭悬浮窗；音乐继续播放。
  Future<void> hideOverlay() async {
    // 原生隐藏失败只在悬浮窗内提示，播放服务继续运行。
    try {
      await MusicOverlayPlatform.hide();
    } catch (error) {
      // 关闭失败时把原因写入悬浮窗顶部提示，播放服务仍在运行。
      _error = '关闭悬浮窗失败：$error';
      notifyListeners();
    }
  }

  /// 打开主应用。
  Future<void> openApp() async {
    // 打开主应用交给原生处理任务栈；失败时留在悬浮窗并显示原因。
    try {
      await MusicOverlayPlatform.openApp();
    } catch (error) {
      // 系统限制或通道断开时显示错误，不退出当前悬浮内容。
      _error = '打开应用失败：$error';
      notifyListeners();
    }
  }

  /// 发送播放命令并合并返回状态；错误显示在悬浮窗内，不弹出系统对话框。
  Future<void> _command(Map<String, Object?> arguments) async {
    // 命令失败只显示在悬浮窗顶部，不关闭窗口，也不改变播放状态。
    try {
      final Map<String, Object?>? reply = await MusicOverlayPlatform.command(
        arguments,
      );
      // 有返回状态时立即合并，异步准备完成后的变化仍由事件推送。
      if (reply != null) _applyState(reply, notify: false);
      _error = null;
      notifyListeners();
    } catch (error) {
      // 命令失败只在悬浮窗顶部显示原因，不关闭悬浮窗或停止播放。
      _error = '播放操作失败：$error';
      notifyListeners();
    }
  }

  /// 读取字符串字段并提供默认值。
  static String _text(Object? value, String fallback) {
    // 非字符串或空串都使用默认文案。
    if (value is! String || value.trim().isEmpty) return fallback;
    return value.trim();
  }

  /// 把通道参数安全转换为字符串键 Map。
  static Map<String, Object?>? _asMap(Object? value) {
    // 非 Map 的脏数据直接忽略。
    if (value is! Map) return null;
    return value.cast<String, Object?>();
  }
}
// #endregion

// #region 悬浮入口与应用壳
/// 由 main.dart 保留入口转调的悬浮引擎启动函数；安装通道后报告 ready 再起界面。
Future<void> runMusicOverlay() async {
  WidgetsFlutterBinding.ensureInitialized();
  final MusicOverlayController controller = MusicOverlayController();
  // 先装通道回调再报告 ready，确保 ready 后的状态推送不会丢。
  MusicOverlayPlatform.channel.setMethodCallHandler(
    controller.handlePlatformCall,
  );
  // ready 握手同时取回样式和播放快照；通道断开时仍要显示窗口和错误提示。
  try {
    final Map<String, Object?>? ready = await MusicOverlayPlatform.ready();
    controller.applyReady(ready);
  } catch (error) {
    // 连接失败也启动界面，由悬浮窗内一行提示告知用户，而不是留一块透明窗口。
    controller.applyReady(<String, Object?>{'error': '$error'});
  }
  runApp(MusicOverlayApp(controller: controller));
}

/// 悬浮窗专属最小应用壳：深色主题、禁用系统字体缩放，避免大字号挤掉按钮。
class MusicOverlayApp extends StatelessWidget {
  /// 构造悬浮应用；控制器由入口创建并长于窗口挂载。
  const MusicOverlayApp({super.key, required this.controller});

  /// 悬浮窗状态控制器。
  final MusicOverlayController controller;

  /// 悬浮窗主题与内容。
  @override
  Widget build(BuildContext context) => MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: ThemeData(
      brightness: Brightness.dark,
      colorScheme: ColorScheme.fromSeed(
        seedColor: const Color(0xFF7FA8D9),
        brightness: Brightness.dark,
      ),
      scaffoldBackgroundColor: Colors.transparent,
    ),
    // 悬浮窗空间固定，系统大字体不能把控制按钮挤出窗口。
    builder: (BuildContext context, Widget? child) => MediaQuery(
      data: MediaQuery.of(
        context,
      ).copyWith(textScaler: TextScaler.noScaling),
      child: child ?? const SizedBox.shrink(),
    ),
    home: _OverlayBody(controller: controller),
  );
}
// #endregion

// #region 悬浮界面
/// 悬浮内容：按样式选择迷你播放器、桌面歌词、透明歌词或状态栏歌词。
class _OverlayBody extends StatelessWidget {
  /// 构造悬浮内容；状态全部来自控制器。
  const _OverlayBody({required this.controller});

  /// 悬浮窗状态控制器。
  final MusicOverlayController controller;

  /// 根据当前样式构建对应布局；引擎尚无 FlutterView 时不渲染固定高度控件。
  @override
  Widget build(BuildContext context) {
    // 原生可以先启动引擎再挂载窗口；状态栏歌词只有 36 高，低于 30 才留空首帧。
    if (MediaQuery.sizeOf(context).height < 30) {
      return const SizedBox.shrink();
    }
    // 监听控制器重建；当前样式决定渲染哪种悬浮界面。
    return AnimatedBuilder(
      animation: controller,
      builder: (BuildContext context, Widget? child) {
        // 透明歌词与状态栏歌词不使用深色卡片背景，直接显示带阴影的文字。
        if (controller.style == MusicOverlayStyle.transparent ||
            controller.style == MusicOverlayStyle.statusBar) {
          return _TransparentLyricsOverlay(controller: controller);
        }
        // 迷你播放器与桌面歌词继续使用带拖动把手和错误提示的深色外框。
        return _OverlayFrame(
          error: controller.error,
          // 选桌面歌词就渲染歌词布局，否则显示迷你播放器。
          child: controller.style == MusicOverlayStyle.lyrics
              ? _LyricsOverlay(controller: controller)
              : _MiniOverlay(controller: controller),
        );
      },
    );
  }
}

/// 悬浮窗外框：深色渐变、圆角、边框和顶部拖动把手。
class _OverlayFrame extends StatelessWidget {
  /// 构造外框；[child] 是迷你播放器或歌词内容。
  const _OverlayFrame({required this.child, required this.error});

  /// 内部内容。
  final Widget child;

  /// 顶部错误提示；没有错误时只显示拖动把手。
  final String? error;

  /// 外框布局；顶部 26 像素与原生拖动层重合。
  @override
  Widget build(BuildContext context) {
    // 深色渐变圆角外框，自上而下为拖动把手、可选错误行和当前样式内容。
    return Material(
      color: Colors.transparent,
      child: Container(
        decoration: BoxDecoration(
          gradient: const LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: <Color>[Color(0xF21A1D24), Color(0xF2252A33)],
          ),
          borderRadius: BorderRadius.circular(18),
          border: Border.all(color: Colors.white24),
          boxShadow: const <BoxShadow>[
            BoxShadow(
              color: Color(0x66000000),
              blurRadius: 18,
              offset: Offset(0, 8),
            ),
          ],
        ),
        child: Column(
          children: <Widget>[
            // 顶部只放拖动把手，触摸由原生透明层接管，不挡下面按钮。
            SizedBox(
              height: 26,
              child: Center(
                child: Container(
                  width: 38,
                  height: 4,
                  decoration: BoxDecoration(
                    color: Colors.white30,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
            ),
            // 有错误时占一行，正常播放时完全不占空间。
            if (error != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 4),
                child: Text(
                  error!,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Color(0xFFFFB4AB),
                    fontSize: 11,
                  ),
                ),
              ),
            Expanded(child: child),
          ],
        ),
      ),
    );
  }
}

/// 迷你播放器：封面、歌名/歌手/当前歌词、上一首/播放/下一首与进度。
class _MiniOverlay extends StatelessWidget {
  /// 构造迷你播放器；所有操作转发给控制器。
  const _MiniOverlay({required this.controller});

  /// 悬浮窗状态控制器。
  final MusicOverlayController controller;

  /// 迷你播放器布局。
  @override
  Widget build(BuildContext context) {
    final double progress = _progress(controller);
    // 顶部信息区：封面、歌名/歌手/当前歌词，右侧关闭按钮。
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 8, 10),
      child: Column(
        children: <Widget>[
          Expanded(
            child: Row(
              children: <Widget>[
                _OverlayCover(
                  path: controller.coverPath,
                  size: 56,
                  onTap: controller.openApp,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: InkWell(
                    onTap: controller.openApp,
                    borderRadius: BorderRadius.circular(10),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Text(
                            controller.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 15,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            controller.artist,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Colors.white60,
                              fontSize: 12,
                            ),
                          ),
                          const SizedBox(height: 4),
                          // 有时间轴显示当前句；纯文本显示首句，未校准时也能看到歌词内容。
                          Text(
                            controller.currentLyric ??
                                (controller.lyrics == null
                                    ? (controller.plainLyricsText
                                              ?.split('\n')
                                              .first ??
                                          '暂无歌词')
                                    : '前奏…'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Color(0xFFA8C6E8),
                              fontSize: 11,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                _OverlayIconButton(
                  tooltip: '关闭悬浮窗',
                  icon: Icons.close,
                  onPressed: controller.hideOverlay,
                ),
              ],
            ),
          ),
          const SizedBox(height: 2),
          // 底部控制区：上一首、播放暂停、下一首，右侧显示进度条与当前位置。
          Row(
            children: <Widget>[
              _OverlayIconButton(
                tooltip: '上一首',
                icon: Icons.skip_previous,
                onPressed: controller.previous,
              ),
              _OverlayIconButton(
                tooltip: controller.playing ? '暂停' : '播放',
                icon: controller.playing ? Icons.pause : Icons.play_arrow,
                filled: true,
                onPressed: controller.toggle,
              ),
              _OverlayIconButton(
                tooltip: '下一首',
                icon: Icons.skip_next,
                onPressed: controller.next,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(2),
                  child: LinearProgressIndicator(
                    value: progress,
                    minHeight: 3,
                    backgroundColor: Colors.white24,
                    valueColor: const AlwaysStoppedAnimation<Color>(
                      Colors.white,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Text(
                formatMusicDuration(controller.positionMs),
                style: const TextStyle(color: Colors.white54, fontSize: 10),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// 桌面歌词：当前句、下一句与一排播放控制，适合跟唱或看词。
class _LyricsOverlay extends StatelessWidget {
  /// 构造桌面歌词；歌词文本由控制器按播放位置计算。
  const _LyricsOverlay({required this.controller});

  /// 悬浮窗状态控制器。
  final MusicOverlayController controller;

  /// 桌面歌词布局。
  @override
  Widget build(BuildContext context) {
    final double progress = _progress(controller);
    final int lines = controller.lyricsLines;
    final String? current = controller.currentLyric;
    final String? next = controller.nextLyric;
    final bool hasLyrics = controller.lyrics != null;
    final String? plainLyrics = controller.plainLyricsText;
    // 顶部放歌曲信息与关闭按钮，中间突出当前歌词，底部保留播放控制与进度。
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 8, 10),
      child: Column(
        children: <Widget>[
          Row(
            children: <Widget>[
              _OverlayCover(
                path: controller.coverPath,
                size: 34,
                onTap: controller.openApp,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: InkWell(
                  onTap: controller.openApp,
                  borderRadius: BorderRadius.circular(8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        controller.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      Text(
                        controller.artist,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white60,
                          fontSize: 11,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              _OverlayIconButton(
                tooltip: '关闭悬浮窗',
                icon: Icons.close,
                onPressed: controller.hideOverlay,
              ),
            ],
          ),
          Expanded(
            // 纯文本歌词没有时间轴，静态显示全文；有时间轴才显示当前句和下一句。
            child: plainLyrics != null
                ? SingleChildScrollView(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 4,
                      vertical: 4,
                    ),
                    child: Text(
                      plainLyrics,
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        color: Colors.white70,
                        fontSize: 13,
                        height: 1.4,
                      ),
                    ),
                  )
                : Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Text(
                          lines == 1
                              ? (current ??
                                    next ??
                                    (hasLyrics
                                        ? '…'
                                        : '暂无歌词（请先导入 .lrc / .txt / .qrc）'))
                              : (current ??
                                    (hasLyrics
                                        ? '…'
                                        : '暂无歌词（请先导入 .lrc / .txt / .qrc）')),
                          maxLines: lines == 1 ? 1 : 2,
                          textAlign: TextAlign.center,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: hasLyrics ? Colors.white : Colors.white54,
                            fontSize: 17,
                            fontWeight: FontWeight.w600,
                            height: 1.3,
                          ),
                        ),
                        // 下一句只在有歌词时显示，帮助跟唱时提前看词。
                        if (lines == 2 && next != null) ...<Widget>[
                          const SizedBox(height: 4),
                          Text(
                            next,
                            maxLines: 1,
                            textAlign: TextAlign.center,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Colors.white38,
                              fontSize: 11,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
          ),
          // 底部控制区与迷你播放器一致：切歌、播放暂停、进度与时间。
          Row(
            children: <Widget>[
              _OverlayIconButton(
                tooltip: '上一首',
                icon: Icons.skip_previous,
                onPressed: controller.previous,
              ),
              _OverlayIconButton(
                tooltip: controller.playing ? '暂停' : '播放',
                icon: controller.playing ? Icons.pause : Icons.play_arrow,
                filled: true,
                onPressed: controller.toggle,
              ),
              _OverlayIconButton(
                tooltip: '下一首',
                icon: Icons.skip_next,
                onPressed: controller.next,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(2),
                  child: LinearProgressIndicator(
                    value: progress,
                    minHeight: 3,
                    backgroundColor: Colors.white24,
                    valueColor: const AlwaysStoppedAnimation<Color>(
                      Colors.white,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Text(
                formatMusicDuration(controller.positionMs),
                style: const TextStyle(color: Colors.white54, fontSize: 10),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// 透明歌词与状态栏歌词：无背景卡片，只显示带黑色阴影的歌词文字。
///
/// 透明歌词可共用桌面歌词的单行/双行设置；状态栏歌词固定单行、字号更小，
/// 窗口由原生贴在屏幕顶部，顶部仍然保留透明拖动条方便调整位置。
class _TransparentLyricsOverlay extends StatelessWidget {
  /// 构造透明歌词；[controller] 提供当前歌词、歌词行数与纯文本全文。
  const _TransparentLyricsOverlay({required this.controller});

  /// 悬浮窗状态控制器。
  final MusicOverlayController controller;

  /// 透明歌词布局：按样式选字号与顶边留白，按行数安排当前句与下一句。
  @override
  Widget build(BuildContext context) {
    final bool statusBar = controller.style == MusicOverlayStyle.statusBar;
    // 状态栏歌词固定单行，其它透明歌词跟随设置里的单行/双行。
    final int lines = statusBar ? 1 : controller.lyricsLines;
    final String? current = controller.currentLyric;
    final String? next = controller.nextLyric;
    final String? plainLyrics = controller.plainLyricsText;
    final bool hasTimed = controller.lyrics != null;
    final double fontSize = statusBar ? 15 : 20;
    // 透明歌词顶部留出原生拖动条高度；状态栏歌词要真正画到状态栏区域，所以贴近顶边。
    final double topPadding = statusBar ? 2 : 26;
    final Widget body;
    // 没有时间轴的纯文本仍静态显示全文，不强行按 1/2 行截断。
    if (plainLyrics != null) {
      body = SingleChildScrollView(
        child: Text(
          plainLyrics,
          textAlign: TextAlign.center,
          style: _outlineLyricStyle(fontSize),
        ),
      );
    } else if (lines == 1) {
      // 单行模式：优先当前句，前奏阶段显示下一句，没有歌词才显示占位。
      final String oneLine =
          current ??
          next ??
          (hasTimed ? '…' : '暂无歌词（请先导入 .lrc / .txt / .qrc）');
      body = Text(
        oneLine,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        textAlign: TextAlign.center,
        style: _outlineLyricStyle(fontSize, dimmed: !hasTimed && current == null),
      );
    } else {
      // 双行模式：当前句在上，下一句在下；下一句用较暗颜色区分层次。
      body = Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Text(
            current ??
                (hasTimed ? '…' : '暂无歌词（请先导入 .lrc / .txt / .qrc）'),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
            style: _outlineLyricStyle(fontSize),
          ),
          // 下一句只在实际存在时显示，前奏或最后一句时不留空行。
          if (next != null) ...<Widget>[
            const SizedBox(height: 2),
            Text(
              next,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: _outlineLyricStyle(fontSize - 4, dimmed: true),
            ),
          ],
        ],
      );
    }
    // 用完全透明的 Material 承载文字，不绘制背景、卡片或圆角。
    return Material(
      color: Colors.transparent,
      child: Padding(
        padding: EdgeInsets.fromLTRB(14, topPadding, 14, 6),
        child: Center(child: body),
      ),
    );
  }
}

/// 透明歌词文字样式：白字加多方向黑色阴影，保证在亮色或暗色壁纸上都能尽量看清。
TextStyle _outlineLyricStyle(double fontSize, {bool dimmed = false}) {
  return TextStyle(
    color: dimmed ? Colors.white70 : Colors.white,
    fontSize: fontSize,
    fontWeight: dimmed ? FontWeight.w500 : FontWeight.w700,
    height: 1.25,
    shadows: const <Shadow>[
      Shadow(color: Colors.black87, blurRadius: 3, offset: Offset(-1, -1)),
      Shadow(color: Colors.black87, blurRadius: 3, offset: Offset(1, -1)),
      Shadow(color: Colors.black87, blurRadius: 3, offset: Offset(-1, 1)),
      Shadow(color: Colors.black87, blurRadius: 3, offset: Offset(1, 1)),
      Shadow(color: Colors.black54, blurRadius: 6, offset: Offset(0, 2)),
    ],
  );
}

/// 计算进度条 0 到 1 的比例；未知时长时返回 0。
double _progress(MusicOverlayController controller) {
  final int total = controller.durationMs;
  // 总时长未知时不能除零，显示空进度。
  if (total <= 0) return 0;
  return (controller.positionMs / total).clamp(0.0, 1.0).toDouble();
}

/// 悬浮窗封面：有缓存图时显示图片，否则显示深色渐变与音符。
class _OverlayCover extends StatelessWidget {
  /// 构造悬浮封面；[onTap] 打开主应用。
  const _OverlayCover({
    required this.path,
    required this.size,
    required this.onTap,
  });

  /// 封面缓存路径。
  final String? path;

  /// 边长逻辑像素。
  final double size;

  /// 点击回调。
  final Future<void> Function() onTap;

  /// 封面布局。
  @override
  Widget build(BuildContext context) {
    // 没有封面或图片读取失败时显示音符渐变占位，保持悬浮窗视觉完整。
    final Widget fallback = Container(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: <Color>[Color(0xFF3A4A5E), Color(0xFF22303F)],
        ),
      ),
      alignment: Alignment.center,
      child: Icon(
        Icons.music_note,
        size: size * 0.5,
        color: Colors.white70,
      ),
    );
    final String? source = path;
    // 有路径时才读文件，读失败落回渐变占位。
    final Widget image = source == null
        ? fallback
        : Image.file(
            File(source),
            width: size,
            height: size,
            fit: BoxFit.cover,
            // 封面文件已被清理或损坏时退回占位图，避免显示破图。
            errorBuilder:
                (BuildContext context, Object error, StackTrace? stack) =>
                    fallback,
          );
    // 点击封面打开主应用；异步回调不阻塞点击手势的识别。
    return GestureDetector(
      onTap: () => unawaited(onTap()),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(size * 0.2),
        child: SizedBox(width: size, height: size, child: image),
      ),
    );
  }
}

/// 悬浮窗小按钮：默认透明图标，主播放键使用白色实心圆。
class _OverlayIconButton extends StatelessWidget {
  /// 构造小按钮；[filled] 为真时使用主播放键样式。
  const _OverlayIconButton({
    required this.tooltip,
    required this.icon,
    required this.onPressed,
    this.filled = false,
  });

  /// 长按提示文字。
  final String tooltip;

  /// 图标。
  final IconData icon;

  /// 点击回调。
  final Future<void> Function() onPressed;

  /// 是否使用白色实心圆。
  final bool filled;

  /// 按钮布局；悬浮窗空间有限，统一使用紧凑尺寸。
  @override
  Widget build(BuildContext context) {
    final Widget button = IconButton(
      tooltip: tooltip,
      iconSize: filled ? 24 : 20,
      visualDensity: VisualDensity.compact,
      padding: EdgeInsets.zero,
      constraints: BoxConstraints.tightFor(
        width: filled ? 36 : 30,
        height: filled ? 36 : 30,
      ),
      // 主播放键用白色实心圆突出；其余按钮保持透明，避免抢歌词的视觉焦点。
      style: filled
          ? IconButton.styleFrom(
              backgroundColor: Colors.white,
              foregroundColor: Colors.black87,
            )
          : IconButton.styleFrom(foregroundColor: Colors.white70),
      onPressed: () => unawaited(onPressed()),
      icon: Icon(icon),
    );
    return button;
  }
}
// #endregion
