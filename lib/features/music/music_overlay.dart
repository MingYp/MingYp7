// ─────────────────────────────────────────────────────────────
// 文件：lib/features/music/music_overlay.dart
// 职责：音乐桌面悬浮窗的独立 Flutter 引擎入口与界面：十种样式（迷你播放器、桌面歌词、
//       透明歌词、状态栏胶囊、极光胶囊、流光玻璃、杂志大字、黑胶唱片）、播放控制与歌词跟随。
// 对外入口：runMusicOverlay（由 main.dart 的 musicOverlayMain 转调）。
// 取舍：悬浮引擎不读数据库、不加载工具箱；歌曲标题、歌词和播放位置都由原生
//       播放服务经通道推送，主应用与悬浮窗不会各持一套播放状态。
//       窗口拖动由原生 OverlayDragContainer 在超滑动阈值后按屏幕绝对坐标接管，
//       Dart 不逐帧转发位移消息，消除坐标反馈抖动；未超阈值的点击照常触发 Flutter 按钮。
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

  /// 请求原生调整窗口尺寸，并可选指定左上角坐标（状态栏歌词滑块定位用，单位逻辑像素）。
  static Future<void> resizeAt(
    double width,
    double height, {
    double? x,
    double? y,
  }) async {
    await channel.invokeMethod<void>('resize', <String, Object?>{
      'width': width,
      'height': height,
      'x': ?x,
      'y': ?y,
    });
  }

  /// 同步原生拖动锁定状态与顶部可拖动区域高度（逻辑像素；展开控制台时限制滑块区不被拦截）。
  static Future<void> setOverlayInteraction({
    required bool locked,
    double? dragBottom,
  }) async {
    await channel.invokeMethod<void>('setOverlayInteraction', <String, Object?>{
      'locked': locked,
      'dragBottom': dragBottom,
    });
  }

  /// 把悬浮控制台里改过的参数推给原生宿主，同步回主界面并落库。
  static Future<void> pushOverlayConfig(Map<String, Object?> config) async {
    await channel.invokeMethod<void>('updateOverlayConfig', config);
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

  /// 状态栏歌词参数（来自主界面下发或本地默认）。
  StatusBarLyricConfig _statusConfig = const StatusBarLyricConfig();

  /// 桌面歌词参数（字号、颜色、锁定）。
  DesktopLyricConfig _desktopConfig = const DesktopLyricConfig();

  /// 桌面歌词当前是否已展开控制面板。
  bool _desktopExpanded = false;

  /// 屏幕逻辑宽与状态栏下沿逻辑 y 坐标（ready 时原生下发，用于计算状态栏歌词固定坐标）。
  double _screenWidth = 360.0;
  double _statusBarBottom = 24.0;

  /// 对外只读 getter：状态栏配置、桌面配置、桌面控制台是否展开。
  StatusBarLyricConfig get statusConfig => _statusConfig;
  DesktopLyricConfig get desktopConfig => _desktopConfig;
  bool get desktopExpanded => _desktopExpanded;

  /// 桌面歌词顶部纯歌词区域高度（与 _LyricsOverlay 展开面板偏移严格一致，展开时原生拖动区不超过它）。
  double get desktopLyricHeight {
    final double fs = _desktopConfig.fontSize;
    return _lyricsLines == 2
        ? (fs * 2.8 + 28).clamp(72.0, 180.0).toDouble()
        : (fs * 1.7 + 22).clamp(50.0, 120.0).toDouble();
  }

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
    // 读取原生下发的两份参数配置与屏幕度量。
    final Map<String, Object?>? cfg = _asMap(ready?['config']);
    _statusConfig = StatusBarLyricConfig.fromJson(_asMap(cfg?['statusBar']));
    _desktopConfig = DesktopLyricConfig.fromJson(_asMap(cfg?['desktop']));
    final Map<String, Object?>? metrics = _asMap(ready?['metrics']);
    _screenWidth =
        (metrics?['screenWidth'] as num?)?.toDouble() ?? _screenWidth;
    _statusBarBottom =
        (metrics?['statusBarBottom'] as num?)?.toDouble() ?? _statusBarBottom;
    _desktopExpanded = false;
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
        _desktopExpanded = false;
        unawaited(_resizeForStyle());
        notifyListeners();
        return null;
      // 主界面滑块实时下发的状态栏/桌面歌词参数。
      case 'overlayConfig':
        final Map<String, Object?>? cfg = _asMap(call.arguments);
        if (cfg != null) {
          _statusConfig = StatusBarLyricConfig.fromJson(
            _asMap(cfg['statusBar']),
          );
          _desktopConfig = DesktopLyricConfig.fromJson(_asMap(cfg['desktop']));
          unawaited(_resizeForStyle());
          notifyListeners();
        }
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

  /// 点击桌面歌词文字：展开或收起下方的控制面板（窗口高度随之增减）。
  void toggleDesktopExpanded() {
    if (_style != MusicOverlayStyle.lyrics) return;
    _desktopExpanded = !_desktopExpanded;
    unawaited(_resizeForStyle());
    notifyListeners();
  }

  /// 悬浮控制台里修改桌面歌词参数：本地即时生效，同时回传宿主同步主界面并落库。
  void updateDesktopConfig(DesktopLyricConfig next) {
    _desktopConfig = next;
    unawaited(_resizeForStyle());
    notifyListeners();
    unawaited(
      MusicOverlayPlatform.pushOverlayConfig(<String, Object?>{
        'statusBar': _statusConfig.toJson(),
        'desktop': _desktopConfig.toJson(),
      }).catchError((Object _) {}),
    );
  }

  /// 按当前样式、行数与参数计算窗口尺寸并同步原生拖动锁定配置。
  Future<void> _resizeForStyle() async {
    final bool twoLines = _lyricsLines == 2;
    // 交互参数：状态栏固定锁定不可拖；桌面歌词受 locked 控制且展开控制台时只让顶部歌词区起拖。
    bool locked = false;
    double? dragBottom;
    // 把计算好的尺寸交给原生服务更新窗口；尺寸调整失败只显示提示，不改变当前布局。
    try {
      if (_style == MusicOverlayStyle.statusBar) {
        // 状态栏歌词：宽高与左上角完全由参数滑块算出（不受手指拖动改变）。
        final double screenW = _screenWidth > 120 ? _screenWidth : 360.0;
        final double w = ((screenW - 16) * _statusConfig.widthRatio)
            .clamp(90.0, screenW - 16)
            .toDouble();
        final double h = (_statusConfig.fontSize * 1.5 + 8)
            .clamp(24.0, 56.0)
            .toDouble();
        final double travel = ((screenW - w - 16) / 2).clamp(0.0, 500.0);
        final double baseX = switch (_statusConfig.align) {
          'left' => 8.0,
          'right' => screenW - w - 8.0,
          _ => (screenW - w) / 2,
        };
        final double x = baseX + (_statusConfig.hOffset - 0.5) * 2 * travel;
        final double y = _statusBarBottom + _statusConfig.vOffset * 150.0;
        locked = true;
        await MusicOverlayPlatform.resizeAt(w, h, x: x, y: y);
      } else if (_style == MusicOverlayStyle.lyrics) {
        // 桌面歌词：透明文字区高度随字号与行数自适应；展开控制台时在下方额外增加 182 高度。
        final double lyricH = desktopLyricHeight;
        final double h = _desktopExpanded ? lyricH + 182.0 : lyricH;
        locked = _desktopConfig.locked;
        dragBottom = _desktopExpanded ? lyricH : null;
        await MusicOverlayPlatform.resize(340, h);
      } else {
        final double width = switch (_style) {
          MusicOverlayStyle.transparent => 350,
          MusicOverlayStyle.mini => 280,
          MusicOverlayStyle.pill => 340,
          MusicOverlayStyle.glass => 340,
          MusicOverlayStyle.minimal => 340,
          MusicOverlayStyle.vinyl => 336,
          // 其余分支上面已单独处理，这里兜底宽度。
          _ => 330,
        };
        final double height = switch (_style) {
          MusicOverlayStyle.transparent => twoLines ? 80 : 52,
          MusicOverlayStyle.mini => 172,
          MusicOverlayStyle.pill => 72,
          MusicOverlayStyle.glass => twoLines ? 194 : 176,
          MusicOverlayStyle.minimal => twoLines ? 130 : 96,
          MusicOverlayStyle.vinyl => 176,
          _ => 160,
        };
        await MusicOverlayPlatform.resize(width, height);
      }
      // 尺寸确定后同步原生拖动锁定与可拖区域，防止展开面板内的滑块拖动被当成移动窗口。
      unawaited(
        MusicOverlayPlatform.setOverlayInteraction(
          locked: locked,
          dragBottom: dragBottom,
        ),
      );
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
/// 悬浮内容：按八种样式选择对应组件；卡片类用带 Flutter 拖动把手的 `_OverlayFrame`，文字/胶囊类整区域可拖。
class _OverlayBody extends StatelessWidget {
  /// 构造悬浮内容；状态全部来自控制器。
  const _OverlayBody({required this.controller});

  /// 悬浮窗状态控制器。
  final MusicOverlayController controller;

  /// 根据当前样式构建对应布局；引擎尚无 FlutterView 时不渲染固定高度控件。
  @override
  Widget build(BuildContext context) {
    // 原生可以先启动引擎再挂载窗口；低于最小高度 30 时首帧留空避免越界。
    if (MediaQuery.sizeOf(context).height < 30) {
      return const SizedBox.shrink();
    }
    // 监听控制器重建；当前样式决定渲染哪种悬浮界面。
    return AnimatedBuilder(
      animation: controller,
      builder: (BuildContext context, Widget? child) {
        final Widget content = switch (controller.style) {
          // 桌面歌词：透明背景歌词文字，点击展开/收起控制台。
          MusicOverlayStyle.lyrics => _LyricsOverlay(controller: controller),
          // 透明歌词：无背景纯描边文字，按住文字直接滑动拖动。
          MusicOverlayStyle.transparent => _TransparentLyricsOverlay(
            controller: controller,
          ),
          // 状态栏歌词：固定位置不可手拖的小字纯字，由参数面板滑块控制位置与外观。
          MusicOverlayStyle.statusBar => _StatusBarTextOverlay(
            controller: controller,
          ),
          // 极光胶囊新样式。
          MusicOverlayStyle.pill => _AuroraPillOverlay(controller: controller),
          // 流光玻璃渐变卡片新样式。
          MusicOverlayStyle.glass => _OverlayFrame(
            controller: controller,
            error: controller.error,
            decoration: BoxDecoration(
              gradient: const LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: <Color>[
                  Color(0xE81C2E3D),
                  Color(0xE6233F5C),
                  Color(0xE83A2E58),
                ],
              ),
              borderRadius: BorderRadius.circular(24),
              border: Border.all(color: const Color(0x40A8E6FF)),
              boxShadow: const <BoxShadow>[
                BoxShadow(color: Color(0x59001830), blurRadius: 22, offset: Offset(0, 10)),
              ],
            ),
            child: _GlassCardOverlay(controller: controller),
          ),
          // 杂志大字新样式：柔光渐变底衬无硬边框。
          MusicOverlayStyle.minimal => _MinimalLyricsOverlay(
            controller: controller,
          ),
          // 黑胶唱片旋转封面新样式。
          MusicOverlayStyle.vinyl => _OverlayFrame(
            controller: controller,
            error: controller.error,
            decoration: BoxDecoration(
              gradient: const LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: <Color>[Color(0xF215151B), Color(0xF2262233)],
              ),
              borderRadius: BorderRadius.circular(22),
              border: Border.all(color: const Color(0x30FFFFFF)),
              boxShadow: const <BoxShadow>[
                BoxShadow(color: Color(0x73000000), blurRadius: 20, offset: Offset(0, 8)),
              ],
            ),
            child: _VinylOverlay(controller: controller),
          ),
          // 迷你播放器默认卡片。
          MusicOverlayStyle.mini => _OverlayFrame(
            controller: controller,
            error: controller.error,
            child: _MiniOverlay(controller: controller),
          ),
        };
        return content;
      },
    );
  }
}

/// 悬浮窗外框：深色渐变、圆角、边框和顶部拖动把手。
class _OverlayFrame extends StatelessWidget {
  /// 构造外框；[child] 是卡片内容，[controller] 用于把顶部把手位移下发给原生。
  const _OverlayFrame({
    required this.child,
    required this.error,
    required this.controller,
    this.decoration,
  });

  /// 内部内容。
  final Widget child;

  /// 顶部错误提示；没有错误时只显示拖动把手。
  final String? error;

  /// 悬浮控制器，用来转发把手拖动的位移。
  final MusicOverlayController controller;

  /// 自定义卡片背景装饰；为空时使用默认深灰渐变卡片。
  final BoxDecoration? decoration;

  /// 外框布局；顶部 24 像素把手完全由 Flutter GestureDetector 响应拖动，不再有原生遮挡层。
  @override
  Widget build(BuildContext context) {
    // 深色渐变圆角外框，自上而下为拖动把手、可选错误行和当前样式内容。
    return Material(
      color: Colors.transparent,
      child: Container(
        decoration:
            decoration ??
            BoxDecoration(
              gradient: const LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: <Color>[Color(0xF21A1D24), Color(0xF2252A33)],
              ),
              borderRadius: BorderRadius.circular(20),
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
            // 顶部视觉把手提示条；拖动由原生容器统一识别（此区域没有任何按钮，纯展示）。
            SizedBox(
              height: 24,
              width: double.infinity,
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

/// QQ 风格桌面歌词：平时只有透明背景的歌词文字；点击文字展开/收起下方控制台。
/// 控制台含上一首/播放暂停/下一首、固定位置（锁定/解锁）、字号滑块、颜色色板与收起/关闭按钮。
class _LyricsOverlay extends StatelessWidget {
  /// 构造桌面歌词；状态与参数来自 [controller]。
  const _LyricsOverlay({required this.controller});

  /// 悬浮窗状态控制器。
  final MusicOverlayController controller;

  /// 构建上半部透明歌词区与下半部可展开控制台；歌词区高度严格用 controller.desktopLyricHeight 与窗口同步。
  @override
  Widget build(BuildContext context) {
    final DesktopLyricConfig cfg = controller.desktopConfig;
    final bool twoLines = controller.lyricsLines == 2;
    final Color lyricColor = _colorFromHex(cfg.colorHex);
    final List<Shadow> shadows = _lyricReadableShadows(lyricColor);
    final String? plain = controller.plainLyricsText;
    String firstLine = _mainLyricText(controller);
    String? secondLine = controller.nextLyric;
    if (plain != null) {
      // 纯文本歌词没有时间轴，取前两行展示（最多两行，行数切换控制是否显示第二行）。
      final List<String> rows = plain
          .split('\n')
          .where((String s) => s.trim().isNotEmpty)
          .toList();
      if (rows.isNotEmpty) firstLine = rows.first;
      secondLine = rows.length > 1 ? rows[1] : null;
    }
    return Material(
      color: Colors.transparent,
      child: Column(
        children: <Widget>[
          // 上半部：纯透明背景歌词文字；点击切换控制台展开/收起（原生超过滑动阈值后才视为拖动）。
          SizedBox(
            height: controller.desktopLyricHeight,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: controller.toggleDesktopExpanded,
              child: Container(
                color: Colors.transparent,
                alignment: Alignment.center,
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: <Widget>[
                    Text(
                      controller.error ?? firstLine,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: controller.error == null
                            ? lyricColor
                            : const Color(0xFFFFB4AB),
                        fontSize: cfg.fontSize,
                        fontWeight: FontWeight.w700,
                        height: 1.25,
                        shadows: shadows,
                      ),
                    ),
                    if (twoLines && secondLine != null && controller.error == null) ...<Widget>[
                      const SizedBox(height: 2),
                      Text(
                        secondLine,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          color: lyricColor.withValues(alpha: 0.72),
                          fontSize: (cfg.fontSize * 0.62).clamp(10.0, 22.0),
                          fontWeight: FontWeight.w500,
                          height: 1.2,
                          shadows: shadows,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
          // 下半部：仅在展开时挂载控制台面板（窗口高度同步多出 182dp）。
          if (controller.desktopExpanded)
            SizedBox(
              height: 182,
              child: _DesktopControlPanel(controller: controller),
            ),
        ],
      ),
    );
  }
}

/// 桌面歌词展开后的控制台面板；原生已限制底部区域不拦截拖动，内部滑块与按钮可直接操作。
class _DesktopControlPanel extends StatelessWidget {
  /// 构造控制台；状态来自 [controller]。
  const _DesktopControlPanel({required this.controller});

  /// QQ 绿强调色。
  static const Color accent = Color(0xFF31C27C);

  /// 悬浮控制器。
  final MusicOverlayController controller;

  /// 构建切歌、锁定、字号与颜色四组控件。
  @override
  Widget build(BuildContext context) {
    final DesktopLyricConfig cfg = controller.desktopConfig;
    return Padding(
      padding: const EdgeInsets.fromLTRB(6, 2, 6, 4),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: const Color(0xEB181D28),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: Colors.white24),
        ),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.spaceEvenly,
          children: <Widget>[
            // 第一行：上一首 / 播放暂停 / 下一首 + 固定位置锁定开关 + 收起 + 关闭悬浮窗。
            Row(
              children: <Widget>[
                _OverlayIconButton(
                  tooltip: '上一首',
                  icon: Icons.skip_previous,
                  onPressed: controller.previous,
                ),
                IconButton(
                  tooltip: controller.playing ? '暂停' : '播放',
                  onPressed: () => unawaited(controller.toggle()),
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints.tightFor(width: 34, height: 34),
                  iconSize: 20,
                  style: IconButton.styleFrom(
                    backgroundColor: accent,
                    foregroundColor: const Color(0xFF102015),
                  ),
                  icon: Icon(controller.playing ? Icons.pause_rounded : Icons.play_arrow_rounded),
                ),
                _OverlayIconButton(
                  tooltip: '下一首',
                  icon: Icons.skip_next,
                  onPressed: controller.next,
                ),
                const Spacer(),
                // 固定位置开关：锁定后歌词拖不动，解锁后按住上方歌词文字可拖动窗口。
                InkWell(
                  onTap: () => controller.updateDesktopConfig(
                    cfg.copyWith(locked: !cfg.locked),
                  ),
                  borderRadius: BorderRadius.circular(14),
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
                    decoration: BoxDecoration(
                      color: cfg.locked
                          ? accent.withValues(alpha: 0.22)
                          : Colors.white.withValues(alpha: 0.1),
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(
                        color: cfg.locked ? accent : Colors.white24,
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Icon(
                          cfg.locked ? Icons.lock_rounded : Icons.lock_open_rounded,
                          size: 13,
                          color: cfg.locked ? accent : Colors.white,
                        ),
                        const SizedBox(width: 3),
                        Text(
                          cfg.locked ? '已固定' : '可移动',
                          style: TextStyle(
                            fontSize: 10.5,
                            color: cfg.locked ? accent : Colors.white,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                _OverlayIconButton(
                  tooltip: '收起面板',
                  icon: Icons.keyboard_arrow_up,
                  onPressed: () async => controller.toggleDesktopExpanded(),
                ),
                IconButton(
                  tooltip: '关闭桌面歌词',
                  onPressed: controller.hideOverlay,
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints.tightFor(width: 28, height: 30),
                  iconSize: 16,
                  color: Colors.white60,
                  icon: const Icon(Icons.close),
                ),
              ],
            ),
            // 第二行：字号滑块（14..40）。
            Row(
              children: <Widget>[
                const Icon(Icons.format_size, size: 18, color: Colors.white70),
                Expanded(
                  child: SliderTheme(
                    data: SliderTheme.of(context).copyWith(
                      activeTrackColor: accent,
                      inactiveTrackColor: Colors.white24,
                      thumbColor: Colors.white,
                      overlayColor: accent.withValues(alpha: 0.2),
                      trackHeight: 3,
                    ),
                    child: Slider(
                      value: cfg.fontSize,
                      min: 14,
                      max: 40,
                      divisions: 26,
                      onChanged: (double value) => controller.updateDesktopConfig(
                        cfg.copyWith(fontSize: value),
                      ),
                    ),
                  ),
                ),
                SizedBox(
                  width: 30,
                  child: Text(
                    '${cfg.fontSize.round()}',
                    textAlign: TextAlign.right,
                    style: const TextStyle(color: Colors.white70, fontSize: 11),
                  ),
                ),
              ],
            ),
            // 第三行：颜色色板圆点（点击即改歌词颜色并落库）。
            Row(
              children: <Widget>[
                const Icon(Icons.palette_outlined, size: 16, color: Colors.white70),
                const SizedBox(width: 10),
                Expanded(
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: <Widget>[
                      for (final String hex in lyricColorHexes)
                        GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: () => controller.updateDesktopConfig(
                            cfg.copyWith(colorHex: hex),
                          ),
                          child: Container(
                            width: 22,
                            height: 22,
                            decoration: BoxDecoration(
                              color: _colorFromHex(hex),
                              shape: BoxShape.circle,
                              border: Border.all(
                                color: cfg.colorHex.toUpperCase() == hex
                                    ? accent
                                    : Colors.white38,
                                width: cfg.colorHex.toUpperCase() == hex ? 2.5 : 1,
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// 取当前主显示歌词文本：优先当前句，前奏取第一句，纯文本取首行，都没有时回退歌名或占位文案。
String _mainLyricText(MusicOverlayController controller) {
  final String? current = controller.currentLyric;
  if (current != null && current.trim().isNotEmpty) return current;
  final String? next = controller.nextLyric;
  if (next != null && next.trim().isNotEmpty) return next;
  final String? plain = controller.plainLyricsText;
  if (plain != null && plain.trim().isNotEmpty) {
    final List<String> lines = plain
        .split('\n')
        .map((String line) => line.trim())
        .where((String line) => line.isNotEmpty)
        .toList();
    if (lines.isNotEmpty) return lines.first;
  }
  if (controller.lyrics != null) return '…';
  return controller.title == '未在播放' ? '暂无歌词 · 点歌播放后跟随' : controller.title;
}

/// 透明歌词：无背景卡片、文字垂直居中；整块区域（包括歌词文字本身）按住即可自由拖动。
class _TransparentLyricsOverlay extends StatelessWidget {
  /// 构造透明歌词；[controller] 提供当前歌词、歌词行数与纯文本全文。
  const _TransparentLyricsOverlay({required this.controller});

  /// 悬浮窗状态控制器。
  final MusicOverlayController controller;

  /// 透明歌词布局：去掉原先上方 26px 空白把手区，纯文本歌词按行数截取前几行避免溢出。
  @override
  Widget build(BuildContext context) {
    final int lines = controller.lyricsLines;
    final String? current = controller.currentLyric;
    final String? next = controller.nextLyric;
    final String? plainLyrics = controller.plainLyricsText;
    final bool hasTimed = controller.lyrics != null;
    final Widget body;
    if (plainLyrics != null) {
      // 纯文本没有时间轴：取前 1 或 2 行直接展示，保持小窗口干净可拖。
      final List<String> plainLines = plainLyrics
          .split('\n')
          .map((String s) => s.trim())
          .where((String s) => s.isNotEmpty)
          .take(lines)
          .toList();
      body = Column(
        mainAxisSize: MainAxisSize.min,
        mainAxisAlignment: MainAxisAlignment.center,
        children: <Widget>[
          for (int i = 0; i < plainLines.length; i++)
            Padding(
              padding: EdgeInsets.only(top: i == 0 ? 0 : 3),
              child: Text(
                plainLines[i],
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: _outlineLyricStyle(
                  i == 0 ? (lines == 1 ? 20 : 18) : 14,
                  dimmed: i > 0,
                ),
              ),
            ),
        ],
      );
    } else if (lines == 1) {
      final String oneLine = current ?? next ?? (hasTimed ? '…' : '暂无歌词 · 点播放试试');
      body = Text(
        oneLine,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        textAlign: TextAlign.center,
        style: _outlineLyricStyle(20, dimmed: !hasTimed && current == null),
      );
    } else {
      body = Column(
        mainAxisSize: MainAxisSize.min,
        mainAxisAlignment: MainAxisAlignment.center,
        children: <Widget>[
          Text(
            current ?? (hasTimed ? '…' : '暂无歌词 · 点播放试试'),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
            style: _outlineLyricStyle(19, dimmed: !hasTimed && current == null),
          ),
          if (next != null) ...<Widget>[
            const SizedBox(height: 3),
            Text(
              next,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: _outlineLyricStyle(14, dimmed: true),
            ),
          ],
        ],
      );
    }
    // 纯展示透明区域：原生容器负责在按住滑动超过阈值后拖动窗口，无需 Dart 手势转发。
    return Material(
      color: Colors.transparent,
      child: Container(
        color: Colors.transparent,
        alignment: Alignment.center,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
        child: body,
      ),
    );
  }
}

/// QQ 状态栏歌词：固定在状态栏附近的小字纯字（原生不拦截/不拖动），外观由 StatusBarLyricConfig 全量控制。
class _StatusBarTextOverlay extends StatelessWidget {
  /// 构造状态栏歌词组件；状态与参数来自 [controller]。
  const _StatusBarTextOverlay({required this.controller});

  /// 悬浮控制器。
  final MusicOverlayController controller;

  /// 构建单字状态栏歌词：透明度为 0 时完全无底纯字，点击按开关播放暂停。
  @override
  Widget build(BuildContext context) {
    final StatusBarLyricConfig cfg = controller.statusConfig;
    // 暂停时若未开启「暂停时显示歌词/歌名」，只保留透明空区域，不显示文字。
    final String text = (!controller.playing && !cfg.showWhenPaused)
        ? ''
        : (cfg.contentMode == 'title'
              ? controller.title
              : (controller.error ?? _mainLyricText(controller)));
    final Color textColor = controller.error == null
        ? _colorFromHex(cfg.colorHex)
        : const Color(0xFFFFB4AB);
    final bool lightText = textColor.computeLuminance() > 0.45;
    final List<Shadow> shadows = cfg.opacity > 0.25 && !lightText
        ? const <Shadow>[]
        : (lightText
              ? const <Shadow>[
                  Shadow(color: Colors.black87, blurRadius: 3, offset: Offset(-0.8, -0.8)),
                  Shadow(color: Colors.black87, blurRadius: 3, offset: Offset(0.8, 0.8)),
                  Shadow(color: Colors.black54, blurRadius: 4, offset: Offset(0, 1)),
                ]
              : const <Shadow>[
                  Shadow(color: Colors.white70, blurRadius: 3, offset: Offset(0, 0)),
                ]);
    final TextAlign align = switch (cfg.align) {
      'left' => TextAlign.left,
      'right' => TextAlign.right,
      _ => TextAlign.center,
    };
    return Material(
      color: Colors.transparent,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () {
          // 仅在设置里开启「点击播放暂停」时点击才切播放暂停；不影响系统层触摸。
          if (cfg.tapToPause) unawaited(controller.toggle());
        },
        child: Container(
          width: double.infinity,
          height: double.infinity,
          alignment: Alignment.center,
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
          decoration: BoxDecoration(
            color: cfg.opacity <= 0.005
                ? Colors.transparent
                : Colors.black.withValues(alpha: (cfg.opacity * 0.78).clamp(0.0, 0.85)),
            borderRadius: BorderRadius.circular(16),
          ),
          child: Text(
            text,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            textAlign: align,
            style: TextStyle(
              color: textColor,
              fontSize: cfg.fontSize,
              fontWeight: FontWeight.w600,
              height: 1.2,
              shadows: shadows,
            ),
          ),
        ),
      ),
    );
  }
}

/// 极光胶囊：紫蓝深极光渐变药丸，左侧拖动手柄、中部小行歌名歌手 + 大字歌词、右侧播放键与关闭键。
class _AuroraPillOverlay extends StatelessWidget {
  /// 构造极光胶囊；状态与动作由 [controller] 提供。
  const _AuroraPillOverlay({required this.controller});

  /// 悬浮控制器。
  final MusicOverlayController controller;

  /// 构建胶囊布局；左侧手柄与文字区都可拖动，按钮独立放外层保证点击灵敏。
  @override
  Widget build(BuildContext context) {
    final Widget textArea = Column(
      mainAxisAlignment: MainAxisAlignment.center,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          controller.error ??
              '${controller.title} · ${controller.artist}',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            color: controller.error == null
                ? const Color(0xBFD8CCFF)
                : const Color(0xFFFFB4AB),
            fontSize: 10.5,
            fontWeight: FontWeight.w500,
          ),
        ),
        const SizedBox(height: 3),
        Text(
          _mainLyricText(controller),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(
            color: Colors.white,
            fontSize: 15.5,
            fontWeight: FontWeight.w700,
            shadows: <Shadow>[Shadow(color: Color(0x668B5CF6), blurRadius: 8)],
          ),
        ),
      ],
    );

    return Material(
      color: Colors.transparent,
      child: Container(
        decoration: BoxDecoration(
          gradient: const LinearGradient(
            begin: Alignment.centerLeft,
            end: Alignment.centerRight,
            colors: <Color>[Color(0xEC1E1536), Color(0xEC2E1C4E), Color(0xEC183049)],
          ),
          borderRadius: BorderRadius.circular(36),
          border: Border.all(color: const Color(0x55B9A5FF)),
          boxShadow: const <BoxShadow>[
            BoxShadow(color: Color(0x523B1E78), blurRadius: 20, offset: Offset(0, 8)),
          ],
        ),
        padding: const EdgeInsets.fromLTRB(4, 6, 6, 6),
        child: Row(
          children: <Widget>[
            // 左侧视觉拖动提示图标（原生容器同样允许此处起拖）。
            const SizedBox(
              width: 30,
              height: double.infinity,
              child: Icon(
                Icons.drag_indicator,
                size: 20,
                color: Colors.white38,
              ),
            ),
            // 中间歌词展示区域；拖动由原生容器统一处理，右侧按钮独立响应点击。
            Expanded(child: textArea),
            const SizedBox(width: 4),
            // 半透明小圆播放键。
            Material(
              color: Colors.white.withValues(alpha: 0.14),
              shape: const CircleBorder(),
              child: InkWell(
                onTap: () => unawaited(controller.toggle()),
                customBorder: const CircleBorder(),
                child: SizedBox(
                  width: 34,
                  height: 34,
                  child: Icon(
                    controller.playing
                        ? Icons.pause_rounded
                        : Icons.play_arrow_rounded,
                    color: Colors.white,
                    size: 20,
                  ),
                ),
              ),
            ),
            const SizedBox(width: 2),
            SizedBox(
              width: 28,
              height: 32,
              child: IconButton(
                tooltip: '关闭悬浮窗',
                onPressed: () => unawaited(controller.hideOverlay()),
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints.tightFor(width: 28, height: 32),
                iconSize: 16,
                color: Colors.white60,
                icon: const Icon(Icons.close),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 流光玻璃内容：封面与歌名行、青白渐亮歌词区、切歌控制与青色细进度条；外层套玻璃渐变 _OverlayFrame。
class _GlassCardOverlay extends StatelessWidget {
  /// 构造流光玻璃内容。
  const _GlassCardOverlay({required this.controller});

  /// 悬浮控制器。
  final MusicOverlayController controller;

  /// 构建卡片内部布局；歌词区用 Expanded 弹性居中，行数变化都不会溢出。
  @override
  Widget build(BuildContext context) {
    final int lines = controller.lyricsLines;
    final String? next = controller.nextLyric;
    final double progress = _progress(controller);
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 0, 8, 10),
      child: Column(
        children: <Widget>[
          Row(
            children: <Widget>[
              _OverlayCover(
                path: controller.coverPath,
                size: 42,
                onTap: controller.openApp,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: InkWell(
                  onTap: () => unawaited(controller.openApp()),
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
                          fontSize: 13.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      Text(
                        controller.artist,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Color(0xA8D6ECFF),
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
          // 歌词高亮区：使用清透薄荷白突出当前句。
          Expanded(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: <Widget>[
                  Text(
                    controller.error ?? _mainLyricText(controller),
                    maxLines: lines == 1 ? 2 : 1,
                    textAlign: TextAlign.center,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: controller.error == null
                          ? const Color(0xFFB9F7EC)
                          : const Color(0xFFFFB4AB),
                      fontSize: 16,
                      fontWeight: FontWeight.w700,
                      height: 1.3,
                    ),
                  ),
                  if (lines == 2 && next != null && controller.error == null) ...<Widget>[
                    const SizedBox(height: 4),
                    Text(
                      next,
                      maxLines: 1,
                      textAlign: TextAlign.center,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Color(0x8CD8ECFF),
                        fontSize: 12,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          // 底部切歌控制与进度线。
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
              const SizedBox(width: 8),
              Expanded(
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(2),
                  child: LinearProgressIndicator(
                    value: progress,
                    minHeight: 3,
                    backgroundColor: Colors.white.withValues(alpha: 0.16),
                    valueColor: const AlwaysStoppedAnimation<Color>(
                      Color(0xFF7AE7D3),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// 杂志大字：左侧淡蓝竖条与柔光渐变底衬（无硬边框），大号粗体歌词左对齐，右侧竖排播放/关闭小钮，整块文字可拖。
class _MinimalLyricsOverlay extends StatelessWidget {
  /// 构造杂志大字组件。
  const _MinimalLyricsOverlay({required this.controller});

  /// 悬浮控制器。
  final MusicOverlayController controller;

  /// 构建左对齐大字排版与右侧紧凑按钮列；拖动由原生容器接管，按钮点击独立生效。
  @override
  Widget build(BuildContext context) {
    final bool twoLines = controller.lyricsLines == 2;
    final String? next = controller.nextLyric;
    final Widget textBlock = Column(
      mainAxisAlignment: MainAxisAlignment.center,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Expanded(
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                controller.error ?? _mainLyricText(controller),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: controller.error == null
                      ? Colors.white
                      : const Color(0xFFFFB4AB),
                  fontSize: twoLines ? 20 : 22,
                  fontWeight: FontWeight.w800,
                  height: 1.2,
                  letterSpacing: 0.3,
                  shadows: const <Shadow>[
                    Shadow(color: Colors.black87, blurRadius: 10, offset: Offset(0, 2)),
                  ],
                ),
              ),
              const SizedBox(height: 4),
              Text(
                twoLines
                    ? (next ?? '${controller.title} · ${controller.artist}')
                    : '${controller.title} · ${controller.artist}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  color: Color(0xC2FFFFFF),
                  fontSize: 12,
                  fontWeight: FontWeight.w500,
                  shadows: <Shadow>[Shadow(color: Colors.black54, blurRadius: 4)],
                ),
              ),
            ],
          ),
        ),
        // 底部细进度线（纯文字风，不加卡片边框）。
        Padding(
          padding: const EdgeInsets.only(right: 8, top: 6),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(2),
            child: LinearProgressIndicator(
              value: _progress(controller),
              minHeight: 2,
              backgroundColor: Colors.white24,
              valueColor: const AlwaysStoppedAnimation<Color>(
                Color(0xCC9CC2FF),
              ),
            ),
          ),
        ),
      ],
    );
    return Material(
      color: Colors.transparent,
      child: Container(
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.centerLeft,
            end: Alignment.centerRight,
            colors: <Color>[Color(0xB814161E), Color(0x7814161E), Color(0x0014161E)],
            stops: <double>[0.0, 0.78, 1.0],
          ),
          borderRadius: BorderRadius.all(Radius.circular(18)),
        ),
        child: Row(
          children: <Widget>[
            // 左侧 3px 淡蓝竖色条用独立 Container 画，避免非对称 Border 与圆角冲突断言。
            Container(width: 3, color: const Color(0xFF9CC2FF)),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(14, 8, 8, 8),
                child: Row(
                  children: <Widget>[
                    Expanded(child: textBlock),
                    Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: <Widget>[
                        _OverlayIconButton(
                          tooltip: controller.playing ? '暂停' : '播放',
                          icon: controller.playing
                              ? Icons.pause
                              : Icons.play_arrow,
                          filled: true,
                          onPressed: controller.toggle,
                        ),
                        const SizedBox(height: 4),
                        SizedBox(
                          width: 28,
                          height: 24,
                          child: IconButton(
                            tooltip: '关闭悬浮窗',
                            onPressed: () => unawaited(controller.hideOverlay()),
                            padding: EdgeInsets.zero,
                            constraints: const BoxConstraints.tightFor(
                              width: 28,
                              height: 24,
                            ),
                            iconSize: 15,
                            color: Colors.white54,
                            icon: const Icon(Icons.close),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 黑胶唱片内容：左侧黑胶随播放旋转，右侧歌词与控制键、进度线。
class _VinylOverlay extends StatelessWidget {
  /// 构造黑胶唱片内容。
  const _VinylOverlay({required this.controller});

  /// 悬浮控制器。
  final MusicOverlayController controller;

  /// 构建黑胶与右侧内容区布局。
  @override
  Widget build(BuildContext context) {
    final String? next = controller.nextLyric;
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 0, 10, 10),
      child: Column(
        children: <Widget>[
          Expanded(
            child: Row(
              children: <Widget>[
                // 左侧旋转黑胶唱片装饰（点击打开主 App）。
                _VinylDisc(
                  path: controller.coverPath,
                  size: 104,
                  playing: controller.playing,
                  onTap: () => unawaited(controller.openApp()),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Flexible(
                        child: Text(
                          controller.error ?? _mainLyricText(controller),
                          maxLines: 3,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: controller.error == null
                                ? Colors.white
                                : const Color(0xFFFFB4AB),
                            fontSize: 15,
                            fontWeight: FontWeight.w700,
                            height: 1.3,
                          ),
                        ),
                      ),
                      if (next != null && controller.error == null) ...<Widget>[
                        const SizedBox(height: 5),
                        Text(
                          next,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Colors.white54,
                            fontSize: 11.5,
                          ),
                        ),
                      ],
                      const SizedBox(height: 4),
                      Text(
                        '${controller.title} · ${controller.artist}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white38,
                          fontSize: 10.5,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          // 底部控制与进度线。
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
              const SizedBox(width: 8),
              Expanded(
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(2),
                  child: LinearProgressIndicator(
                    value: _progress(controller),
                    minHeight: 3,
                    backgroundColor: Colors.white24,
                    valueColor: const AlwaysStoppedAnimation<Color>(
                      Color(0xFFB9A5FF),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 4),
              IconButton(
                tooltip: '关闭悬浮窗',
                onPressed: () => unawaited(controller.hideOverlay()),
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints.tightFor(width: 28, height: 32),
                iconSize: 17,
                color: Colors.white54,
                icon: const Icon(Icons.close),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// 旋转黑胶装饰组件：外圈黑胶纹路环静止，内圈封面与中心轴孔随播放平滑旋转、暂停即停。
class _VinylDisc extends StatefulWidget {
  /// 构造黑胶组件；[size] 为直径逻辑像素。
  const _VinylDisc({
    required this.path,
    required this.size,
    required this.playing,
    required this.onTap,
  });

  /// 封面文件路径；无封面时显示渐变占位。
  final String? path;

  /// 外径尺寸。
  final double size;

  /// 是否正在播放（控制旋转动画启停）。
  final bool playing;

  /// 点击黑胶封面的回调。
  final VoidCallback onTap;

  /// 创建动画状态对象。
  @override
  State<_VinylDisc> createState() => _VinylDiscState();
}

class _VinylDiscState extends State<_VinylDisc>
    with SingleTickerProviderStateMixin {
  late final AnimationController _spin = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 12),
  );

  /// 初次挂载若正在播放则开始旋转。
  @override
  void initState() {
    super.initState();
    if (widget.playing) _spin.repeat();
  }

  /// 播放状态切换时启停动画；暂停保留当前角度不跳回起点。
  @override
  void didUpdateWidget(covariant _VinylDisc oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.playing == oldWidget.playing) return;
    if (widget.playing) {
      _spin.repeat();
    } else {
      _spin.stop();
    }
  }

  /// 销毁时释放动画控制器。
  @override
  void dispose() {
    _spin.dispose();
    super.dispose();
  }

  /// 构建黑胶外环与内嵌封面旋转层。
  @override
  Widget build(BuildContext context) {
    final double innerSize = widget.size * 0.62;
    final Widget fallback = Container(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          colors: <Color>[Color(0xFF4B3F72), Color(0xFF24203A)],
        ),
      ),
      alignment: Alignment.center,
      child: Icon(Icons.music_note, size: innerSize * 0.5, color: Colors.white70),
    );
    final Widget cover = widget.path == null
        ? fallback
        : Image.file(
            File(widget.path!),
            fit: BoxFit.cover,
            width: innerSize,
            height: innerSize,
            errorBuilder: (BuildContext c, Object e, StackTrace? s) => fallback,
          );
    return GestureDetector(
      onTap: widget.onTap,
      child: SizedBox(
        width: widget.size,
        height: widget.size,
        child: Stack(
          alignment: Alignment.center,
          children: <Widget>[
            // 黑胶外圆盘。
            Container(
              width: widget.size,
              height: widget.size,
              decoration: const BoxDecoration(
                shape: BoxShape.circle,
                gradient: RadialGradient(
                  colors: <Color>[Color(0xFF2A2A32), Color(0xFF0B0B0F), Color(0xFF1A1A21)],
                  stops: <double>[0.0, 0.62, 1.0],
                ),
              ),
            ),
            // 两圈细腻唱片纹路。
            for (final double factor in <double>[0.9, 0.78])
              Container(
                width: widget.size * factor,
                height: widget.size * factor,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  border: Border.all(color: Colors.white12, width: 0.8),
                ),
              ),
            // 内圈封面与轴孔一起旋转。
            AnimatedBuilder(
              animation: _spin,
              builder: (BuildContext context, Widget? child) => Transform.rotate(
                angle: _spin.value * 6.283185307179586,
                child: child,
              ),
              child: ClipOval(
                child: SizedBox(width: innerSize, height: innerSize, child: cover),
              ),
            ),
            // 中心小轴孔（不旋转）。
            Container(
              width: 7,
              height: 7,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: const Color(0xFF111116),
                border: Border.all(color: Colors.white38, width: 1),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 把 6 位 RRGGBB 颜色字符串解析为 Flutter Color；异常时返回白色兜底。
Color _colorFromHex(String hex) {
  final int? value = int.tryParse(hex, radix: 16);
  return Color(value == null ? 0xFFFFFFFF : (0xFF000000 | value));
}

/// 歌词可读性阴影：按颜色亮度决定用黑描边还是浅描边，深色字浅色字在壁纸上都尽量清晰。
List<Shadow> _lyricReadableShadows(Color color) {
  return color.computeLuminance() > 0.45
      ? const <Shadow>[
          Shadow(color: Colors.black87, blurRadius: 4, offset: Offset(-0.8, -0.8)),
          Shadow(color: Colors.black87, blurRadius: 4, offset: Offset(0.8, 0.8)),
          Shadow(color: Colors.black54, blurRadius: 6, offset: Offset(0, 1.5)),
        ]
      : const <Shadow>[
          Shadow(color: Colors.white70, blurRadius: 4, offset: Offset(-1, -1)),
          Shadow(color: Colors.white70, blurRadius: 4, offset: Offset(1, 1)),
        ];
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
