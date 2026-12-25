// ─────────────────────────────────────────────────────────────
// 文件：lib/features/browser/browser_page.dart
// 职责：单页浏览器外壳，串联安全地址/搜索、导航、原生查找、文件选择与全屏。
// 对外入口：BrowserPage(initialUrl: ...)，继续兼容主页与签到的打开网址入口。
// 取舍：网页由 Android WebView 渲染，界面/状态用 Dart；用户指定 Bing 为默认首页，
//       调用方传入的网址仍优先打开。网页不能启动外部应用，权限全部拒绝；
//       上传必须由用户选已有文件，避免首页变化放宽原有安全边界；
//       原生视频用公开回调，不再通过网站可伪造的 JS 通道改变应用方向。
// ─────────────────────────────────────────────────────────────

import 'dart:async';
import 'dart:convert';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart';

import 'browser_domain.dart';
import 'browser_element_block_domain.dart';
import 'browser_block_rules_page.dart';
import 'browser_library_page.dart';
import 'browser_local_html_store.dart';
import 'browser_local_html_uri.dart';
import 'browser_reader_domain.dart';
import 'browser_reader_mode_page.dart';
import 'browser_offline_page.dart';
import 'browser_page_tools_domain.dart';
import 'browser_translate_domain.dart';
import 'browser_download_page.dart';
import 'browser_download_history_page.dart';
import 'browser_platform_bridge.dart';
import 'browser_repository.dart' show BrowserRepository;
import 'browser_script_store.dart';
import 'browser_source_page.dart';
import 'browser_tools_domain.dart';
import 'browser_tools_sheet.dart';
import 'url_utils.dart' show isValidHttpUrl;
import '../notes/notes_repository.dart' show NotesRepository;
import '../../pages/tool_switcher.dart';
import '../../toolbox/menu_visibility_store.dart';
import '../../toolbox/menu_visibility_sheet.dart';

export 'browser_tabs_page.dart' show BrowserPage;

// 可被隐藏的全部上网菜单项；底部固定「菜单显示设置…」不在清单内。
const List<MenuVisibilityOption>
_browserMenuVisibilityOptions = <MenuVisibilityOption>[
  MenuVisibilityOption(key: 'newTab', label: '新建标签', group: '标签'),
  MenuVisibilityOption(key: 'closedTabs', label: '最近关闭页', group: '标签'),
  MenuVisibilityOption(key: 'bookmarks', label: '收藏-js脚本', group: '收藏与记录'),
  MenuVisibilityOption(key: 'history', label: '历史记录', group: '收藏与记录'),
  MenuVisibilityOption(key: 'folders', label: '文件夹', group: '收藏与记录'),
  MenuVisibilityOption(key: 'downloads', label: '下载清单', group: '收藏与记录'),
  MenuVisibilityOption(key: 'find', label: '页内查找', group: '页面操作'),
  MenuVisibilityOption(key: 'copy', label: '复制当前链接', group: '页面操作'),
  MenuVisibilityOption(key: 'external', label: '手动用系统浏览器打开', group: '页面操作'),
  MenuVisibilityOption(key: 'fullscreen', label: '整页横屏全屏', group: '页面操作'),
  MenuVisibilityOption(
    key: 'pureFullscreen',
    label: '全屏模式',
    group: '页面操作',
  ),
  MenuVisibilityOption(key: 'reader', label: '长文阅读模式', group: '页面操作'),
  MenuVisibilityOption(key: 'offline', label: '离线长文', group: '页面操作'),
  MenuVisibilityOption(key: 'tools', label: '网页工具与搜索引擎…', group: '网页工具'),
  MenuVisibilityOption(key: 'source', label: '查看网页源码', group: '网页工具'),
  MenuVisibilityOption(key: 'share', label: '分享到其他 App', group: '网页工具'),
  MenuVisibilityOption(
    key: 'longScreenshot',
    label: '网页长截图：整页存成一张长图',
    group: '网页工具',
  ),
  MenuVisibilityOption(key: 'videos', label: '视频嗅探：找本页视频地址', group: '网页工具'),
  MenuVisibilityOption(key: 'colorPick', label: '网页取色：长按页面元素', group: '网页工具'),
  MenuVisibilityOption(
    key: 'translate',
    label: '网页翻译（中文，Google 翻译代理）',
    group: '网页工具',
  ),
  MenuVisibilityOption(key: 'blockPick', label: '屏蔽广告：点选要隐藏的区块', group: '广告屏蔽'),
  MenuVisibilityOption(key: 'blockUndo', label: '撤销上一条屏蔽', group: '广告屏蔽'),
  MenuVisibilityOption(
    key: 'blockRules',
    label: '屏蔽规则仓库（查看/导入/导出）',
    group: '广告屏蔽',
  ),
];

// #region 入口与界面状态
/// 单标签页面由BrowserPage工作区组合，initialUrl仅首次生效，不与其他标签共享控制器。
class BrowserTabPage extends StatefulWidget {
  /// 不传初始网址时打开用户指定的 Bing 首页，传入网址时保持原有直接打开行为。
  const BrowserTabPage({
    super.key,
    this.initialUrl,
    required this.active,
    required this.tabCount,
    required this.workspaceBusy,
    required this.onNewTab,
    required this.onShowTabs,
    required this.onClosedTabs,
    required this.onCloseWorkspace,
    required this.onTabBack,
    required this.onInfoChanged,
    this.extraJsChannels,
    this.extraDocumentStartScript,
    this.onControllerReady,
  });

  /// 调用方明确想打开的网址；不把错误的签到网址自动送给搜索引擎。
  final String? initialUrl;
  final bool active, workspaceBusy;
  final int tabCount;
  final VoidCallback onNewTab, onShowTabs, onClosedTabs;
  final Future<void> Function() onCloseWorkspace, onTabBack;
  final void Function(String url, String title) onInfoChanged;

  /// 宿主页面额外注册的 JS 通道（例如休闲 HTML 游戏的局域网桥）；普通上网页不传。
  final Map<String, void Function(JavaScriptMessage)>? extraJsChannels;

  /// 在文档开始前追加执行的宿主脚本（如注入 window.MingypLan），与用户站点脚本合并下发。
  final String? extraDocumentStartScript;

  /// WebView 控制器与通道就绪后回调一次，供宿主桥持有控制器回传事件与 Promise 结果。
  final void Function(WebViewController controller)? onControllerReady;

  /// 创建本页状态对象；状态的生命周期与这个路由一致。
  @override
  State<BrowserTabPage> createState() => _BrowserPageState();
}

/// 工作区只通过受限生命周期接口操作标签，不接触其控制器和页面表单。
abstract class BrowserTabState extends State<BrowserTabPage> {
  /// 最近关闭保存前取得当前网址，不取工作区可能迟到的显示快照。
  String get tabUrl;

  /// 标签标题只作选择器元数据，不参与导航目标判定。
  String get tabTitle;

  /// 切换前结束全屏和媒体，不销毁当前导航栈。
  Future<void> pauseForTabChange();

  /// 关闭标签停止网络并释放本会话，不清全局Cookie或其他标签。
  Future<void> releaseForClose();

  /// 返回标签只恢复视图，不隐式继续媒体播放。
  Future<void> resumeTab();
}

/// 每个标签独立持有一个WebView与原生桥，切换不销毁原导航、表单和滚动状态。
/// 标签集合和最近关闭由外层工作区管理，本页不做下载管理或主动清Cookie。
/// 状态里还维护多套「代数」，用来判定异步回调是否已经过期
/// （见各字段旁的说明）。
class _BrowserPageState extends BrowserTabState with WidgetsBindingObserver {
  // 一个标签只拥有一个WebView，工作区管理多个标签，不共享导航或查找状态。
  // 空白页仅表示 WebView 尚无网页或初始网址待修正，不与用户的默认首页混用。
  static const String _startUrl = 'about:blank';
  // 默认打开与首页按钮共享同一网址，防止入口和回首页行为不一致。
  static const String _homeUrl = 'https://www.bing.com';
  late final WebViewController _controller;
  BrowserPlatformBridge? _platform;
  final TextEditingController _address = TextEditingController();
  final FocusNode _addressFocus = FocusNode();
  final TextEditingController _find = TextEditingController();
  final FocusNode _findFocus = FocusNode();
  BrowserSearchEngine _engine = BrowserSearchEngine.bing;
  // 浏览器增强设置：桌面版、无图、字号、强制暗色、视频倍速与搜索引擎选择。
  BrowserToolSettings _tools = const BrowserToolSettings();
  // 上网菜单隐藏键统一存共享 MenuVisibilityStore 的 'browser' 作用域。
  // 划词菜单同时只允许一个底部选择面板，避免多次消息叠加。
  bool _selectionSheetOpen = false;
  // 网页取色模式是否已开启（仅影响下一次点击的提示与状态，不修改网页样式）。
  bool _colorPicking = false;
  String _currentUrl = _startUrl;
  // 本地 HTML 虚拟地址不含真实私有路径，这里缓存展示文件名供地址栏和标签标题回退。
  final Map<int, String> _localHtmlNames = <int, String>{};
  String _title = '';
  bool _ready = false;
  bool _initializing = false;
  bool _loading = false;

  /// 是否正在抓取网页长截图：抓取期间不重复发起。
  bool _capturing = false;
  int _progress = 0;
  bool _canBack = false;
  bool _canForward = false;
  bool _bookmarked = false;
  bool _bookmarkKnown = false;
  bool _bookmarkBusy = false;
  bool _libraryOpen = false;
  bool _backBusy = false;
  bool _pickerBusy = false;
  String? _initError;
  String? _hardError;
  String? _information;

  // 导航与元数据分代，旧重定向/旧数据库响应不能回填新页或打断正在输入的地址。
  int _navigationId = 0;
  int _metadataId = 0;
  bool _explicitPending = false;
  // 重定向共享同一访问的 epoch；已完成的同文档导航只改地址，不重开历史资格。
  bool _chainOpen = false;
  bool _anchorNavigation = false;
  bool _historyMove = false;
  int _pageStartCount = 0;
  int _moveStartCount = 0;
  int _urlEventId = 0;
  int _initializationId = 0;
  int _fullscreenRequestId = 0;
  String? _pendingTarget;
  bool _historyAllowed = true;
  Future<int> _visitEpoch = Future<int>.value(-1);
  String? _recordedVisit;
  String? _lastBlockedNotice;
  String? _lastDownloadNotice;
  // 下载确认页独占一次路由，重复回调不叠加多个下载页面。
  bool _downloadPageOpen = false;

  // 查找结果只来自指定原生 WebView，输入变化立即废弃旧结果并取消旧定时器。
  bool _findOpen = false;
  Timer? _findTimer;
  int _findRequestId = 0;
  BrowserFindResult? _findResult;
  String? _findError;

  // 视频自定义视图与手动整页全屏分开；系统方向操作串行，退出请求一定最后生效。
  bool _manualFullscreen = false;

  // 手动全屏是否锁定横屏：false 表示休闲游戏的「全屏模式」，保持/自由旋转不强制转横屏。
  Widget? _videoWidget;
  VoidCallback? _hideVideo;
  bool _screenModeChanged = false;
  Future<void> _screenChanges = Future<void>.value();
  // 当前站点已生效的屏蔽选择器；以及是否处于「点选要屏蔽的元素」模式。
  List<String> _blockSelectors = const <String>[];
  bool _blockPicking = false;
  // 浮球相对 Stack 左上角的位置；null 表示还没拖过，用默认右下角。
  Offset? _blockBallAt;
  // 最近一次正文区尺寸；浮球边界用它，避免直接用整屏尺寸导致右下越界。
  Size? _blockBallArea;
  // 上一次成功注入的「文档开始」整段脚本；用于判断脚本保存后是否需要刷新当前页。
  String? _installedDocumentScript;
  String? _publishedUrl, _publishedTitle;

  /// 工作区关闭时同步取得最新实际网址，不依赖上一帧的列表标题快照。
  String get tabUrl => _currentUrl;

  /// 标题只用于选择标签和最近关闭元数据，不影响WebView导航。
  String get tabTitle => _title;

  /// 切换前撤销本标签全屏和选择模式，保留网页控制器与前进后退历史。
  Future<void> pauseForTabChange() async {
    // 系统上传流程尚未返回时不切标签，文件结果不能交给另一网页。
    if (_pickerBusy) throw StateError('请先完成或取消当前文件选择');
    _addressFocus.unfocus();
    _findFocus.unfocus();
    await _exitFullscreen();
    // 屏蔽选择脚本只属于当前文档，离屏前退出，不改变已保存规则。
    if (_blockPicking) await _cancelBlockPicking();
    await _platform?.setTabActive(false);
  }

  /// 关闭前停止本页网络和媒体，再卸载控制器；关闭网址由工作区提前冻结。
  Future<void> releaseForClose() async {
    _initializationId++;
    _navigationId++;
    _metadataId++;
    await pauseForTabChange();
    // 只有已完成代理安装的控制器才加载空白页，不破坏在途初始化的安全边界。
    if (_ready) {
      await _platform?.stopLoading();
      await _controller.loadRequest(Uri.parse(_startUrl));
    }
  }

  /// 恢复只改变该标签的原生可见性，不自动播放媒体或重新加载网址。
  Future<void> resumeTab() => _syncTabActive();

  /// 元数据变化后通知标签选择器，回调推迟到帧后，避免构建中修改父级状态。
  void _publishTabInfo() {
    // 相同标题/网址的普通重绘不触发工作区循环刷新。
    if (_publishedUrl == _currentUrl && _publishedTitle == _title) return;
    _publishedUrl = _currentUrl;
    _publishedTitle = _title;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      // 旧标签卸载后不再把空白页回调写进其他标签的列表项。
      if (mounted) widget.onInfoChanged(_currentUrl, _title);
    });
  }

  bool get _fullscreen => _manualFullscreen || _videoWidget != null;

  /// 路由和标签同时可见才允许系统交互，离屏网页不能借共享路由抢前台资格。
  bool get _routeCurrent =>
      mounted && widget.active && (ModalRoute.of(context)?.isCurrent ?? true);
  bool get _hasPage =>
      isValidHttpUrl(_currentUrl) || isBrowserLocalHtmlUrl(_currentUrl);

  /// 把内部浏览地址转成可编辑栏文案；本地 HTML 显示文件名而不是应用内部协议。
  String _displayAddress(String url) {
    // 空白起始页不显示内部 about:blank，保留原有无地址占位语义。
    if (url == _startUrl) return '';
    final int? localId = browserLocalHtmlIdFromUrl(url);
    // 普通网页保持原始网址，地址栏继续允许用户直接修改和提交。
    if (localId == null) return url;
    final String name =
        _localHtmlNames[localId] ?? browserLocalHtmlDisplayName(url);
    return name == '本地 HTML' ? name : '本地 HTML · $name';
  }

  /// 首帧前建好控制器并启动初始化；此时还没开始任何网页加载。
  @override
  void initState() {
    super.initState();
    // 监听应用前后台切换，确保隐藏的原生 WebView 回到前台后一定恢复可见。
    WidgetsBinding.instance.addObserver(this);
    _controller = WebViewController(onPermissionRequest: _denyPermission);
    unawaited(_initialize());
    unawaited(_loadMenuVisibility());
  }

  /// 应用进入后台或回到前台时同步当前标签的原生视图可见性，防止 INVISIBLE 残留到前台。
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 只在 paused/resumed 边界同步；inactive/hidden 由随后的 paused 统一处理。
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.resumed) {
      unawaited(_syncTabActive());
    }
  }

  /// 预读共享菜单隐藏配置；完成后刷新本页以便菜单打开时直接取到最新值。
  Future<void> _loadMenuVisibility() async {
    await MenuVisibilityStore.instance.ensureLoaded();
    if (mounted) setState(() {});
  }

  /// 依赖变化时检查一次：本页已被别的路由盖住却还在全屏，就主动退出全屏。
  ///
  /// 计时器有独立入口，本页被覆盖但未销毁时若不收全屏，
  /// 横屏会一直留给后面的功能页。
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // 当前标签被另一个标签覆盖时暂停自己的媒体，切回只恢复视图而不重载网页。
    unawaited(_syncTabActive());
    // 其他路由盖住当前标签时先退全屏，不能把横屏留给后面的工具。
    if (!_routeCurrent && _fullscreen) {
      // 计时器有自己的路由入口，被覆盖但未销毁时也不能把横屏留给其它功能。
      WidgetsBinding.instance.addPostFrameCallback((_) {
        // 帧后再次确认遮挡状态，取消过期的全屏退出请求。
        if (mounted && !_routeCurrent) unawaited(_exitFullscreen());
      });
    }
  }

  /// 同一路由内切换标签也要同步可见性，不能只依赖Navigator的路由变化通知。
  @override
  void didUpdateWidget(covariant BrowserTabPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 隐藏页暂停自己的媒体，切回保留页面和导航现场。
    if (oldWidget.active != widget.active) unawaited(_syncTabActive());
  }

  /// 用路由可见性同步本标签暂停状态，不使用会影响所有WebView的全局计时器。
  Future<void> _syncTabActive() async {
    // 初始化或平台桥尚未建立时由后续attach和下一次依赖变化补同步。
    final bridge = _platform;
    // 没有自己的有效平台连接就等待attach，不误操作其他标签的实例。
    if (bridge == null || !mounted) return;
    // 原生暂停失败不改变网页存储，调用方下一次显式切换可重新同步。
    try {
      await bridge.setTabActive(
        _routeCurrent &&
            WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed,
      );
    } catch (_) {
      // 桥可能正随关闭/初始化换代，旧会话错误不覆盖新标签。
      // 标签切换期间桥可能正在重建，网页仍由当前控制器继续负责显示。
    }
  }

  /// 销毁时让所有在途异步操作失效，并释放控制器与原生连接。
  ///
  /// 这里把各种代数全部 +1，是为了让已经发出的回调（导航、查找、全屏）
  /// 返回时发现「页面已经没了」而直接退出，不会往已销毁的状态里写东西。
  @override
  void dispose() {
    // 先摘掉生命周期监听，避免销毁期间收到系统前后台事件再调原生桥。
    WidgetsBinding.instance.removeObserver(this);
    _initializationId++;
    _urlEventId++;
    _fullscreenRequestId++;
    _navigationId++;
    _metadataId++;
    _findRequestId++;
    _findTimer?.cancel();
    _hideVideo?.call();
    _hideVideo = null;
    if (_screenModeChanged) unawaited(_applyScreenMode(false));
    final BrowserPlatformBridge? bridge = _platform;
    if (bridge != null) unawaited(bridge.dispose().catchError((Object _) {}));
    _address.dispose();
    _addressFocus.dispose();
    _find.dispose();
    _findFocus.dispose();
    super.dispose();
  }

  // 提前发起的偏好读取把失败也变成结果，关页或代理失败时没有无人接收的 Future 错误。
  Future<(BrowserSearchEngine, String?)> _readSearchPreference() async {
    try {
      return (await BrowserRepository.getSearchEngine(), null);
    } catch (error) {
      return (
        BrowserSearchEngine.bing,
        '搜索偏好暂时未能读取，仍使用已确认的 Bing：${_errorText(error)}',
      );
    }
  }

  /// 读取浏览器增强工具设置；读取失败回退默认设置并给出一次提示。
  Future<(BrowserToolSettings, String?)> _readToolsPreference() async {
    try {
      // 读库失败时回退默认设置并附带提示文案
      return (await BrowserRepository.getToolSettings(), null);
    } catch (error) {
      // 捕获异常转为默认设置，不阻断浏览器初始化
      return (
        const BrowserToolSettings(),
        '网页工具设置暂时未能读取，仍按默认浏览行为：${_errorText(error)}',
      );
    }
  }

  // 全部配置等待完成后再加载网址，避免加载比导航/上传/权限代理更早发生。
  Future<void> _initialize() async {
    // 每标签最多一个初始化流程，离页后的旧回调不能再安装代理。
    if (_initializing || !mounted) return;
    final int initialization = ++_initializationId;
    // 进入初始化：清空旧错误，先显示加载态再开始建桥接。
    setState(() {
      _initializing = true;
      _initError = null;
    });
    try {
      // SQLite 读偏好与 WebView 安装代理互不依赖，进入本页才并行开始，不预热开屏。
      final Future<(BrowserSearchEngine, String?)> preference =
          _readSearchPreference();
      // 增强工具设置与旧搜索引擎偏好并行读取，不额外拖慢首屏。
      final Future<(BrowserToolSettings, String?)> toolsPreference =
          _readToolsPreference();
      await _controller.setJavaScriptMode(JavaScriptMode.unrestricted);
      // 只加一个接收「屏蔽哪块元素」的通道；网页只能回传选择器文本，拿不到任何应用能力。
      await _controller.addJavaScriptChannel(
        'MingYpBlock',
        onMessageReceived: (JavaScriptMessage message) =>
            unawaited(_receiveBlockSelectors(message.message)),
      );
      // 划词通道只接收当前选中文字，用于弹出搜索/复制/存笔记菜单。
      await _controller.addJavaScriptChannel(
        'MingYpSelection',
        onMessageReceived: (JavaScriptMessage message) =>
            _receiveSelectedText(message.message),
      );
      // 取色通道：页面元素点击后只回传颜色 JSON，不向网页暴露任何应用能力。
      await _controller.addJavaScriptChannel(
        'MingYpColor',
        onMessageReceived: (JavaScriptMessage message) =>
            _receiveColorPick(message.message),
      );
      // 休闲 HTML 游戏等宿主传入的额外通道在首个网址加载前注册完成。
      final Map<String, void Function(JavaScriptMessage)> extraChannels =
          widget.extraJsChannels ?? const <String, void Function(JavaScriptMessage)>{};
      for (final MapEntry<String, void Function(JavaScriptMessage)> entry
          in extraChannels.entries) {
        await _controller.addJavaScriptChannel(
          entry.key,
          onMessageReceived: entry.value,
        );
      }
      widget.onControllerReady?.call(_controller);
      // 每个await后复核同一初始化代次，关闭标签不能继续补装网页能力。
      if (!mounted || initialization != _initializationId) return;
      await _controller.setNavigationDelegate(
        NavigationDelegate(
          onNavigationRequest: _navigationRequest,
          onPageStarted: _pageStarted,
          onPageFinished: (String url) =>
              unawaited(_synchronize(finishedUrl: url)),
          onUrlChange: (UrlChange change) => _urlChanged(change.url),
          onProgress: (int value) {
            // 只更新仍存在的标签，进度限制在合法范围而不影响其他标签。
            if (mounted) setState(() => _progress = value.clamp(0, 100));
          },
          onWebResourceError: _resourceError,
          onHttpError: _httpError,
          onSslAuthError: _sslError,
        ),
      );
      // 导航代理安装完成前标签可能已经关闭，过期流程在此停止。
      if (!mounted || initialization != _initializationId) return;
      final Object android = _controller.platform;
      // 定位权限只能由 Android 的实现设置；别的平台实现直接拒绝，避免静默失效。
      if (android is! AndroidWebViewController) {
        throw StateError('此浏览器适配仅面向 Android。');
      }
      await android.setGeolocationEnabled(false);
      await android.setGeolocationPermissionsPromptCallbacks(
        onShowPrompt: (_) async =>
            const GeolocationPermissionsResponse(allow: false, retain: false),
      );
      await android.setOnShowFileSelector(_selectFiles);
      await android.setCustomWidgetCallbacks(
        onShowCustomWidget: _showVideo,
        onHideCustomWidget: _videoHidden,
      );
      // 自定义视频回调安装后仍需复核身份，禁止已关闭页继续注册原生桥。
      if (!mounted || initialization != _initializationId) return;
      // 使用公开标识与 ExternalApi，不修改 WebView 插件源码，也不把查找词送进网页 JS。
      final BrowserPlatformBridge bridge = BrowserPlatformBridge(
        viewId: android.webViewIdentifier,
        onFindResult: _receiveFindResult,
        onDownloadRequested: _downloadRequested,
      );
      // 在任何 await 前交给页面持有，关闭页时 dispose 总能找到本次临时连接。
      final BrowserPlatformBridge? previous = _platform;
      _platform = bridge;
      await previous?.dispose();
      // 每 await 一次都复核代次：用户可能已经离开或重新开始初始化，
      // 旧流程必须释放刚建好的桥接再退出，不能留下第二个存活实例。
      if (!mounted || initialization != _initializationId) {
        await bridge.dispose();
        return;
      }
      await bridge.attach();
      // 建桥完成后按当前路由状态暂停被覆盖的标签，避免新标签抢前台媒体。
      await bridge.setTabActive(_routeCurrent);
      // attach 期间也可能换代；同样释放后立即返回。
      if (!mounted || initialization != _initializationId) {
        await bridge.dispose();
        return;
      }
      // 在任何页面加载之前注入用户自己的脚本（browser/scripts/<网站>.js）。
      // 安装包里不带任何站点专用的拦截逻辑——各站拦截方式不同，硬编码会臃肿且追不上。
      await _installUserScript();
      // 脚本读取耗时后重新判断，关闭标签时撤销本次临时桥而非继续发请求。
      if (!mounted || initialization != _initializationId) {
        await bridge.dispose();
        return;
      }
      final (BrowserSearchEngine engine, String? preferenceNotice) =
          await preference;
      final (BrowserToolSettings toolSettings, String? toolsNotice) =
          await toolsPreference;
      // 读偏好是异步的，返回时若已换代就丢弃这次结果。
      if (!mounted || initialization != _initializationId) {
        await bridge.dispose();
        return;
      }
      // 偏好读失败只提示仍可见标签，不让离屏页把用户引到别的设置。
      if (preferenceNotice != null) _showMessage(preferenceNotice);
      if (toolsNotice != null) _showMessage(toolsNotice);
      // 旧版本只保存了内置搜索偏好；工具设置仍为默认 Bing 时沿用旧选择。
      final String engineKey =
          toolSettings.searchEngineKey == 'bing' &&
              engine != BrowserSearchEngine.bing
          ? engine.name
          : toolSettings.searchEngineKey;
      final BrowserToolSettings resolvedTools = toolSettings.copyWith(
        searchEngineKey: engineKey,
      );
      // 桌面版 UA 必须在首个页面加载之前设置，站点首包就按桌面版返回。
      await _controller.setUserAgent(
        resolvedTools.desktopSite ? kDesktopUserAgent : null,
      );
      // 初始化成功：写入引擎并标记就绪，随后加载首个网址。
      setState(() {
        _tools = resolvedTools;
        _engine = parseSearchEngine(engineKey);
        _ready = true;
      });
      // 首次设置 _tools 后重装一次文档开始脚本，确保首屏导航前就包含通用画布限耗脚本。
      await _installUserScript();
      if (!mounted || initialization != _initializationId) return;
      final String? initial = widget.initialUrl;
      // 调用方明确传入网址时优先处理，不用默认首页覆盖签到目标。
      if (initial != null && initial.trim().isNotEmpty) {
        final String address = initial.trim();
        final Uri? uri =
            parseHttpAddress(address) ??
            (isBrowserLocalHtmlUrl(address) ? Uri.parse(address) : null);
        // 无效初始网址保留待修正，不能悄悄送给搜索引擎。
        if (uri == null) {
          // 原生初始页本来就是空白；不再发一次加载回调，以免把待修正的网址清掉。
          _address.text = initial;
          // 无导航可启动时结束加载并提示用户修正地址，保留原始输入。
          setState(() {
            _loading = false;
            _information = '初始网址无效，请在地址栏修改；不会自动替调用方搜索。';
          });
          _addressFocus.requestFocus();
        } else {
          // 有效初始网址：走唯一加载入口
          // 有效初始网址沿用唯一加载入口，保证历史与权限规则一致。
          await _load(uri);
        }
      } else {
        // 没有指定初始网址：打开默认首页
        // 没有调用方指定网址时才打开首页，签到的目标网址不能被 Bing 覆盖。
        await _load(Uri.parse(_homeUrl));
      }
    } catch (error) {
      // 初始化失败只清理本标签桥接，不触碰其他标签或用户浏览数据。
      final BrowserPlatformBridge? failed = _platform;
      _platform = null;
      // 本次创建过原生连接才撤销，断开失败不能掩盖原初始化错误。
      if (failed != null) await failed.dispose().catchError((Object _) {});
      // 失败也只更新仍属于当前代次的界面，避免覆盖新初始化的成功状态。
      if (mounted && initialization == _initializationId) {
        // 只有本次初始化仍为最新流程才发布失败，旧响应不能盖住新成功状态。
        setState(() {
          _ready = false;
          _initError = '浏览器初始化失败：${_errorText(error)}';
        });
      }
    } finally {
      // 无论完成或失败都解除当前标签加载资格，不向已销毁对象写状态。
      if (mounted) setState(() => _initializing = false);
    }
  }
  // #endregion

  // #region 用户自定义脚本
  // 注入「文档开始」脚本 = 通用影子树补丁 + 所有已保存的按网站绑定脚本。
  // 通用补丁让屏蔽元素能进 closed shadow root；站点专用拦截放在用户文件里，不进安装包。
  // 合成脚本里每个网站的脚本都会先用 location.hostname 自检：打开 ikan76.com 的
  // 任意页面运行 ikan76 的脚本，打开别的网站只运行那个网站自己的脚本，没有就不运行。
  // 脚本随页面加载执行，离开网站页面卸载即停止，所以整个会话注册一次即可。
  Future<bool> _installUserScript() async {
    final BrowserPlatformBridge? bridge = _platform;
    if (bridge == null) return false;
    try {
      final Map<String, String> scripts = await BrowserScriptStore.readAll();
      // 通用画布限耗脚本走同一 document_start 通道（所有 iframe 生效，原生负责替换旧句柄），
      // 不含任何站点域名判断；与用户按站点脚本互不覆盖。
      final String guardPrefix = _tools.webglGuard
          ? '$kBrowserWebglGuardScript\n'
          : '';
      // 宿主预置脚本（如休闲联机桥）放在最前，确保先于页面脚本与用户脚本执行。
      final String hostPrefix = widget.extraDocumentStartScript == null
          ? ''
          : '${widget.extraDocumentStartScript}\n';
      final String combined =
          '$hostPrefix$guardPrefix${buildBrowserDocumentStartScript(shadowOpenPatchScript, scripts)}';
      if (_installedDocumentScript == combined) return false;
      await bridge.setDocumentScript(combined);
      _installedDocumentScript = combined;
      return true;
    } catch (error) {
      // 读脚本失败不应阻断浏览；提示一次即可。
      if (mounted) _showMessage('读取自定义脚本失败：${_errorText(error)}');
      return false;
    }
  }

  // #endregion

  // #region 导航、元数据与历史
  // 只有提交地址栏才把关键词送给搜索引擎；书签/签到入口始终按网址处理。
  Future<void> _submitAddress(String input) async {
    // 尚未初始化完成时没有可导航的 WebView，直接忽略提交。
    if (!_ready) return;
    final String text = input.trim();
    // 地址栏允许直接粘贴本应用本地 HTML 地址；本地页面未修改直接回车则按刷新处理。
    if (isBrowserLocalHtmlUrl(text) ||
        (isBrowserLocalHtmlUrl(_currentUrl) &&
            text == _displayAddress(_currentUrl))) {
      _addressFocus.unfocus();
      await _load(Uri.parse(isBrowserLocalHtmlUrl(text) ? text : _currentUrl));
      return;
    }
    final Uri? searchTarget = _searchUriFor(input);
    final BrowserAddressResult result = resolveBrowserAddress(
      input,
      engine: _engine,
    );
    // 关键词搜索且选了自定义引擎时用自定义模板替换内置搜索结果。
    final Uri? uri = result.isSearch && searchTarget != null
        ? searchTarget
        : result.uri;
    // 地址与关键词都无法解析时只提示原因，不发起导航。
    if (uri == null) {
      _showMessage(result.error ?? '请输入网址或关键词。');
      return;
    }
    _addressFocus.unfocus();
    await _load(uri);
  }

  /// 按当前引擎与自定义引擎设置，把关键词拼成搜索地址；不是关键词时返回 null。
  ///
  /// 先走原地址判定：网址、错误输入都不该被当成搜索词送给自定义模板。
  Uri? _searchUriFor(String input) {
    final BrowserAddressResult result = resolveBrowserAddress(
      input,
      engine: _engine,
    );
    // 不是关键词（网址或错误）时无需自定义模板。
    if (!result.isSearch) return null;
    final CustomSearchEngine? custom = _tools.activeCustomEngine;
    // 选中的自定义引擎仍存在时优先使用它，拼装失败再回退内置引擎。
    if (custom != null) {
      final Uri? built = buildCustomSearchUri(custom, input);
      // 自定义模板拼装成功才使用，否则回退到内置引擎的结果。
      if (built != null) return built;
    }
    return result.uri;
  }

  /// 开启一次「新的访问」：把上一页留下的导航、元数据、查找、提示状态整体换代。
  ///
  /// 为什么要统一在这里换代：网页会产生重定向、SPA 换页、迟到的回调，
  /// 它们都夹带着旧的一次访问的身份。给每次访问一个递增的代数，
  /// 后续回调只要对不上当前代数就作废，避免「新页被旧响应改写」。
  /// explicit 表示是不是用户自己发起的（点链接或提交地址栏），
  /// 它决定重定向链是否允许沿用本次访问记录。
  void _newVisit({required bool explicit}) {
    // 导航与元数据各自+1：等于让此前所有在途请求失效。
    _navigationId++;
    _metadataId++;
    // 记录本次是否用户显式发起，供后续重定向判断能否复用同一访问。
    _explicitPending = explicit;
    // 打开重定向链：链上的后续跳转不再新开访问，而是并入这一次。
    _chainOpen = true;
    // 新访问默认不是锚点跳转，也不是历史前进后退。
    _anchorNavigation = false;
    _historyMove = false;
    // 清掉待确认的目标地址，避免上一次的期望值误判这一次的重定向。
    _pendingTarget = null;
    _fullscreenRequestId++;
    _urlEventId++;
    // 清空「已记入历史」的键，新访问允许重新记一次。
    _recordedVisit = null;
    // 新访问默认允许写历史；加载失败时才在错误分支里关掉。
    _historyAllowed = true;
    // 提示去重要清空，否则新页遇到同一网址会被当成重复提示而静默。
    _lastBlockedNotice = null;
    _lastDownloadNotice = null;
    // epoch 在导航开始时获取，清空历史后迟到的旧访问不会重新写回。
    _visitEpoch = BrowserRepository.getHistoryEpoch().catchError(
      (Object _) => -1,
    );
    // 换页时页内查找必然失效：取消防抖、让旧结果作废、收起查找条。
    _findTimer?.cancel();
    _findFocus.unfocus();
    _findRequestId++;
    _findOpen = false;
    _findResult = null;
    _findError = null;
    // 顺手让原生 WebView 清掉高亮，否则新页里可能残留上一次的查找选中。
    final BrowserPlatformBridge? bridge = _platform;
    if (bridge != null) unawaited(bridge.clearFind().catchError((Object _) {}));
  }

  /// 页面内唯一的加载入口：先更新界面状态，再让 WebView 真正发起请求。
  ///
  /// 为什么先改状态再加载：WebView 的加载是异步且可能失败的，
  /// 界面必须先按「正在加载目标地址」渲染，否则会出现短暂继续显示上一页的情况。
  Future<void> _load(Uri uri) async {
    // 页面还没初始化完或已销毁时发起的加载没有意义，直接丢弃。
    if (!mounted || !_ready) return;
    final String target = uri.toString();
    final int? localHtmlId = browserLocalHtmlIdFromUrl(target);
    // 判断是不是「同文档锚点跳转」：同一个网址只改了 # 后面的部分。
    // 这种跳转不产生新的页面加载，不能当成一次新访问，否则历史里会多出一条。
    final bool anchor =
        (isValidHttpUrl(target) || localHtmlId != null) &&
        _hasPage &&
        target != _currentUrl &&
        _visitKey(target) == _visitKey(_currentUrl);
    if (anchor) {
      // 同文档锚点沿用原访问，不新读 epoch，也不因为缺少 PageStarted 卡住进度。
      _metadataId++;
      _anchorNavigation = true;
      _explicitPending = false;
      _chainOpen = false;
    } else {
      // 真正的新访问：先换代，再把目标地址记成「待确认」，
      // 用于稍后核对重定向是否偏离了用户想去的地方。
      _newVisit(explicit: true);
      _pendingTarget = target;
    }
    // 记下发起这次加载时的导航代数，回调时用它判断是否已被新的导航取代。
    final int navigation = _navigationId;
    // 统一把界面切到「正在加载目标地址」的样子，并清掉上一页的残留。
    setState(() {
      _currentUrl = target;
      // 锚点跳转不重新加载，所以不显示加载进度。
      _loading = !anchor;
      _progress = 0;
      _hardError = null;
      _information = null;
      // 只有真正加载新页面才清标题；锚点跳转标题不变。
      if (!anchor) _title = '';
      // 还没查过新网址是否已收藏，先标成未知，避免沿用上一页的星标状态。
      _bookmarkKnown = false;
      // 用户正在地址栏输入时不覆盖他的内容。
      if (!_addressFocus.hasFocus) {
        _address.text = _displayAddress(target);
      }
    });
    try {
      // 本地 HTML 从应用私有副本解码后交同一 WebView；普通网页继续原网络请求加载。
      if (localHtmlId != null) {
        await _loadLocalHtml(localHtmlId, navigation, target);
      } else {
        await _controller.loadRequest(uri);
      }
    } catch (error) {
      // 只有失败请求仍属于当前导航、且目标没被换掉时才显示错误：
      // 用户可能已经去了新页面，旧请求的失败不该把新页面弄成错误状态。
      if (mounted && navigation == _navigationId && target == _currentUrl) {
        setState(() {
          _loading = false;
          // 加载失败，这次访问不写入历史记录。
          _historyAllowed = false;
          _hardError = localHtmlId == null
              ? '无法加载网页：${_errorText(error)}'
              : '无法打开本地 HTML：${_errorText(error)}';
        });
      }
    }
  }

  /// 把本地 HTML 收藏的私有副本交给当前标签的 WebView，并保留虚拟地址作为页面身份。
  Future<void> _loadLocalHtml(int id, int navigation, String target) async {
    final BrowserLocalHtmlDocument? document =
        await BrowserLocalHtmlStore.getById(id);
    // 收藏已删除或旧地址失效时明确报错，不加载同名或另一份文档替代。
    if (document == null) {
      throw StateError('该本地 HTML 已不在收藏中，请到收藏页重新导入');
    }
    // 保存文件名供地址栏与无标题文档显示，不让内部随机文件名冒充用户文件名。
    _localHtmlNames[id] = document.name;
    final String html = await BrowserLocalHtmlStore.readHtml(document);
    // 读取期间用户可能已切换标签或再次导航，旧结果不能覆盖新的页面请求。
    if (!mounted || navigation != _navigationId || target != _currentUrl) {
      return;
    }
    final BrowserPlatformBridge? bridge = _platform;
    // 只有已连上原标签平台桥才能把虚拟地址写入历史；异常时让外层显示明确失败。
    if (bridge == null) throw StateError('网页平台连接尚未就绪。');
    // 以虚拟地址同时作 baseUrl 和历史地址，WebView 的地址回调、锚点与前进后退保持同一身份。
    await bridge.loadLocalHtml(
      baseUrl: browserLocalHtmlUri(id, name: document.name).toString(),
      html: html,
    );
  }

  /// 网页请求导航时的守门人：决定「放行导航」还是「拦下」。
  ///
  /// 允许 http(s)、空白起始页与本应用本地 HTML 地址通过；intent://、支付、电话等
  /// 一律拦下，避免网页把用户带到别的应用。拦下时给出一次提示并可复制链接。
  NavigationDecision _navigationRequest(NavigationRequest request) {
    // 页面已销毁就什么都不放行，避免对已释放的控制器操作。
    if (!mounted) return NavigationDecision.prevent;
    if (request.url == _startUrl || isValidHttpUrl(request.url)) {
      // 主框架上的跳转才需要判断访问身份；子框架（广告 iframe 等）不参与。
      if (request.isMainFrame &&
          !_explicitPending &&
          !_chainOpen &&
          request.url != _startUrl) {
        // 区分「同文档锚点」与「真的换页」：前者只改地址，后者要新开一次访问。
        final bool sameDocument =
            _hasPage &&
            request.url != _currentUrl &&
            _visitKey(request.url) == _visitKey(_currentUrl);
        if (sameDocument) {
          _anchorNavigation = true;
        } else if (_visitKey(request.url) != _visitKey(_currentUrl)) {
          // 真正跳到了不同页面：立刻换代并把界面切到加载状态，
          // 不等 PageStarted，避免页面已经变了却还显示旧的加载状态。
          _newVisit(explicit: false);
          setState(() {
            _loading = true;
            _progress = 0;
            _hardError = null;
          });
        }
      }
      return NavigationDecision.navigate;
    }
    // 本地 HTML 之间的链接也走统一加载入口，不能把应用虚拟协议交给系统当未知网页处理。
    if (isBrowserLocalHtmlUrl(request.url)) {
      // 原生历史中的本地 HTML 仍有完整文档，放行后退/前进才能复用原历史页而不重复读取。
      if (_historyMove) return NavigationDecision.navigate;
      final bool sameDocument =
          _hasPage && _visitKey(request.url) == _visitKey(_currentUrl);
      // 当前本地文档内的锚点只改片段，由 WebView 自己滚动，无需重新读取正文。
      if (sameDocument) return NavigationDecision.navigate;
      // 跨到另一份本地 HTML 时阻止原生自定义协议导航，并异步改走原加载入口。
      unawaited(_load(Uri.parse(request.url)));
      return NavigationDecision.prevent;
    }
    // 即使站点发来 intent/支付/电话链接也不打开应用；复制动作仍由用户自己点击。
    // 同一个被拦网址只提示一次，避免连续重试时刷屏。
    if (request.isMainFrame &&
        _routeCurrent &&
        _lastBlockedNotice != request.url) {
      _lastBlockedNotice = request.url;
      _showMessage('已拦截网页唤起其它应用或非 HTTP(s) 地址。', copyUrl: request.url);
    }
    return NavigationDecision.prevent;
  }

  /// 原生回调「开始加载某个网址」时同步界面状态。
  ///
  /// 它发生在真实导航开始时，时间点比导航请求更晚，所以这里主要做收尾：
  /// 确认本次访问的代数、记录开始次数、把地址和标题切换到新页。
  void _pageStarted(String url) {
    if (!mounted) return;
    // 用户点链接、且不处于重定向链、也不是锚点跳转时，说明这是一次新的自发访问。
    if (!_explicitPending && !_chainOpen && !_anchorNavigation) {
      _newVisit(explicit: false);
    }
    // 正在加载的重定向链继续使用原 epoch/禁写标记，不能穿过用户刚做的清空操作。
    _pageStartCount++;
    _metadataId++;
    // 到这里「待确认目标」已经兑现，后面的跳转按重定向链处理。
    _explicitPending = false;
    _pendingTarget = null;
    _chainOpen = true;
    _historyMove = false;
    // 界面切到新页：地址、标题、进度都按这次开始加载的网址刷新。
    setState(() {
      _currentUrl = url;
      // 只有当这次访问仍允许写历史时才显示加载态，加载失败的页面不再显示进度。
      _loading = _historyAllowed;
      _progress = 0;
      // 新页面开始时清掉上一页的硬错误；不允许写历史的失败页保留原错误。
      if (_historyAllowed) _hardError = null;
      _information = null;
      _bookmarkKnown = false;
      _title = '';
      // 地址栏正在输入时不打断用户。
      if (!_addressFocus.hasFocus) _address.text = _displayAddress(url);
    });
  }

  /// 网页地址变化（含 SPA 只改地址不换文档）时进入统一的核对流程。
  ///
  /// 这里只负责取代数快照并把核对交给异步方法，
  /// 因为判断「是不是真换页」必须回头问原生当前网址，不能直接信这次回调。
  void _urlChanged(String? url) {
    if (!mounted || url == null) return;
    // 事件号用于丢弃迟到的核对结果；导航代数用于判断是否已经换了页面。
    final int event = ++_urlEventId;
    final int navigation = _navigationId;
    unawaited(_acceptUrlChange(url, event, navigation));
  }

  /// 核对一次地址变化：确认它是否真的改变了访问，再决定要不要更新界面与历史。
  ///
  /// 为什么要绕一圈问原生：地址变化回调可能迟到，也可能与导航请求交错。
  /// 只有原生报告的当前网址与这次回调一致时，才认为这次变化可信。
  Future<void> _acceptUrlChange(String url, int event, int navigation) async {
    try {
      final String? nativeUrl = await _controller.currentUrl();
      // 三重校验：页面还在、事件号没被更新的事件取代、导航代数没变、
      // 且原生当前网址与回调一致，才继续处理。
      if (!mounted ||
          event != _urlEventId ||
          navigation != _navigationId ||
          nativeUrl == null ||
          Uri.tryParse(nativeUrl)?.toString() !=
              Uri.tryParse(url)?.toString()) {
        return;
      }
      // 用户显式指定的目标还没到达时，若原生网址偏离了目标，
      // 说明中间还有跳转没走完，先不动状态。
      if (_explicitPending &&
          _pendingTarget != null &&
          _visitKey(nativeUrl) != _visitKey(_pendingTarget!)) {
        return;
      }
      // 只有经原生当前网址复核的变化才可回填，迟到的 A URLchange 不会伪造 B 的 SPA 访问。
      final bool meaningful = _visitKey(nativeUrl) != _visitKey(_currentUrl);
      // 历史前进/后退只改地址时，用另一套计数判断，不与正常加载混在一起。
      final bool urlOnlyMove = _historyMove && _explicitPending;
      final int starts = urlOnlyMove ? _moveStartCount : _pageStartCount;
      // SPA 访问：地址真的变了，且不是「正在加载」或「等待目标」的中间状态。
      final bool spaVisit =
          meaningful && (urlOnlyMove || (!_loading && !_explicitPending));
      // 确认是新的 SPA 访问才换代，避免每次地址变化都当成新页。
      if (spaVisit && !urlOnlyMove) _newVisit(explicit: false);
      // 只有地址真的变了、或这是一次历史移动／锚点跳转时，才作废在途的元数据同步。
      // 地址没变时在途的正是同一网址的同步（多半是「页面加载完成」发起的那次）；
      // 快速加载的页面里这个核对会比加载完成更晚返回，无条件作废会让加载态永远不结束。
      if (meaningful || urlOnlyMove || _anchorNavigation) _metadataId++;
      // 历史移动或锚点跳转到这里就算完成，收尾清掉临时标记。
      if (urlOnlyMove || _anchorNavigation) {
        _explicitPending = false;
        _pendingTarget = null;
        _historyMove = false;
        if (_anchorNavigation) _chainOpen = false;
      }
      setState(() {
        _currentUrl = nativeUrl;
        // 只有「仅改地址」的情况才主动结束加载态；正常加载交给 PageFinished。
        if (urlOnlyMove || _anchorNavigation) _loading = false;
        if (!_addressFocus.hasFocus) {
          _address.text = _displayAddress(nativeUrl);
        }
      });
      // URL-only 历史遍历/SPA 可单独完成；若随后出现主文档 start，计数复核取消提前同步。
      if (!_loading && !_explicitPending) {
        await _synchronize(recordSpa: spaVisit, urlOnlyStartCount: starts);
      }
    } catch (error) {
      // 网址状态的错误提示同样只在事件仍是最新时显示。
      if (mounted && event == _urlEventId) {
        _showMessage('网址状态暂未同步：${_errorText(error)}');
      }
    }
  }

  /// 页面信息统一同步：把地址、标题、前进后退能力、收藏状态和历史记录对齐到当前页。
  ///
  /// 为什么要这么多重复校验：这里每个 await 之间页面都可能被用户或网页换掉，
  /// 一旦旧响应落在新页上，就会出现「标题是上一页的」「历史记了两条」这类错乱。
  /// 因此每次 await 之后都用导航代数 + 本次请求号复核，对不上就整体放弃。
  /// finishedUrl 表示这是 PageFinished 触发的同步；recordSpa 表示 SPA 换页也要记历史；
  /// urlOnlyStartCount 用于历史前进后退这类「只改地址」的同步。
  Future<void> _synchronize({
    String? finishedUrl,
    bool recordSpa = false,
    int? urlOnlyStartCount,
  }) async {
    // 等待用户指定的目标地址期间不同步，否则会用中间页的信息覆盖用户的期望。
    if (!mounted || _explicitPending) return;
    final int navigation = _navigationId;
    // 每次同步取一个新请求号，用来作废前面的同步结果。
    final int request = ++_metadataId;
    // 捕获这次访问的 epoch Future，旧数据库响应不能取到后来导航的新 epoch。
    final Future<int> epochForVisit = _visitEpoch;
    try {
      // 第一手信息只能来自原生当前网址，不能凭回调参数猜。
      final String? first = await _controller.currentUrl();
      // 等待期间页面被销毁或换了访问/换了请求，全部作废。
      if (first == null ||
          !mounted ||
          navigation != _navigationId ||
          request != _metadataId) {
        return;
      }
      // PageFinished 报告的网址与原生不一致，说明中间又跳转过，这次结果不可用。
      if (finishedUrl != null && _visitKey(finishedUrl) != _visitKey(first)) {
        return;
      }
      // 标题和前进后退能力各是一次异步查询，取完再一起复核一次。
      String title = (await _controller.getTitle()) ?? '';
      final int? localHtmlId = browserLocalHtmlIdFromUrl(first);
      // 本地 HTML 可能没有 title 标签，回退到用户文件名让标签页和收藏不显示空白标题。
      if (localHtmlId != null && title.trim().isEmpty) {
        title =
            _localHtmlNames[localHtmlId] ?? browserLocalHtmlDisplayName(first);
      }
      final bool back = await _controller.canGoBack();
      final bool forward = await _controller.canGoForward();
      // 两次异步查询期间可能已经换页；换代就丢弃结果，不用旧导航态覆盖新页面。
      if (!mounted || navigation != _navigationId || request != _metadataId) {
        return;
      }
      // 再读一次当前网址：上面几个 await 期间页面可能已经跳走。
      final String? url = await _controller.currentUrl();
      // 标题和导航查询期间可能已换页，全部元数据仍须与首次读取一致。
      if (url == null ||
          !mounted ||
          navigation != _navigationId ||
          request != _metadataId ||
          _visitKey(url) != _visitKey(first)) {
        return;
      }
      // 「只改地址」的同步还要求页面开始次数没有增加，否则说明是新的加载而非历史移动。
      if (urlOnlyStartCount != null && urlOnlyStartCount != _pageStartCount) {
        return;
      }
      // 网页与本地 HTML 都是可浏览页面；前者参与网页星标，后者已由本地收藏保存。
      final bool http = isValidHttpUrl(url);
      final bool local = isBrowserLocalHtmlUrl(url);
      // 到这里信息可信，一次性发布到界面，避免多帧闪烁。
      setState(() {
        _currentUrl = url;
        _title = title;
        _canBack = back;
        _canForward = forward;
        // 页面已加载完成或只是改地址：结束加载态、关闭重定向链、进度补满。
        if (finishedUrl != null || urlOnlyStartCount != null) {
          _loading = false;
          _chainOpen = false;
          _progress = 100;
        }
        // 地址栏正在输入时不打断用户。
        if (!_addressFocus.hasFocus) {
          _address.text = _displayAddress(url);
        }
      });
      // 隐藏标签完成加载后也立即暂停媒体，初始化中的网页不能绕过切换暂停。
      if (!_routeCurrent) unawaited(_syncTabActive());
      // 换页后按新站点重新取屏蔽规则并立刻应用，切站不会残留上一站的隐藏。
      unawaited(_applyBlockRulesFor(url, navigation));
      // 页面加载完成后注入无图/字号/暗色/倍速与划词监听，样式修改可重复执行。
      if (finishedUrl != null) unawaited(_applyPageTools(navigation));
      // 选择模式下页面一旦跳转，旧文档里的选择脚本会随页面销毁；
      // 这里重新注入，否则浮球还在、点击却不再被拦截（用户会看到「屏蔽失效、又跳走了」）。
      if (_blockPicking) unawaited(_injectBlockPicker());
      try {
        // 网页查询独立星标；本地 HTML 已保存在收藏页，用实心星标避免重复收藏入口。
        final bool marked =
            local || (http && await BrowserRepository.isBookmarked(url));
        // 收藏查询返回时再复核代次，旧网址不能覆盖当前页星标。
        if (!mounted || navigation != _navigationId || request != _metadataId) {
          return;
        }
        // 收藏状态查询完成：记录结果并解除「未知」，让星标可以正常显示。
        setState(() {
          _bookmarked = marked;
          // 标记「已知」，让顶栏星标可以正常显示而不是继续保持未知态。
          _bookmarkKnown = true;
        });
      } catch (error) {
        // 收藏失败只恢复未知状态，不撤销已同步的页面标题和地址。
        // 查询失败也不能用旧结果覆盖新页面；换代就直接返回。
        if (!mounted || navigation != _navigationId || request != _metadataId) {
          return;
        }
        // 查询失败时退回未知态，不把旧页面的收藏结果当作这一页的。
        setState(() => _bookmarkKnown = false);
        _showMessage('收藏状态读取失败：${_errorText(error)}');
      }
      // 历史锁之前再整体复核；旧查询不能污染新页已记录的去重键。
      if (!mounted ||
          navigation != _navigationId ||
          request != _metadataId ||
          (urlOnlyStartCount != null && urlOnlyStartCount != _pageStartCount)) {
        return;
      }
      // 这些情况都不该写入历史：非网页/本地收藏地址、加载失败、加载中出错、
      // 只是锚点跳转、或者不是 PageFinished 又不允许记 SPA。
      if ((!http && !local) ||
          !_historyAllowed ||
          _hardError != null ||
          _anchorNavigation ||
          (finishedUrl == null && !recordSpa)) {
        return;
      }
      // 取本次访问开始时捕获的 epoch；用户中途清空历史会导致它失效，返回 -1。
      final int epoch = await epochForVisit;
      // 清空历史或换页后旧epoch失效，不能将旧访问重新写回本地历史。
      if (epoch < 0 ||
          !mounted ||
          navigation != _navigationId ||
          request != _metadataId ||
          !_historyAllowed) {
        return;
      }
      // 用「导航代数 + 访问键」去重：同一次访问重复同步只写一条历史。
      final String key = '$navigation:${_visitKey(url)}';
      // 同次访问多次元数据回调仅写一条记录，不重复计算重定向。
      if (_recordedVisit == key) return;
      _recordedVisit = key;
      // 历史保存单独容错，数据库写失败不能让已显示的网页变成错误页。
      try {
        await BrowserRepository.recordHistory(url, title, expectedEpoch: epoch);
      } catch (error) {
        // 写历史失败只提示仍在本次访问的页面，不能影响其他标签。
        // 只有仍停留在这次访问时才提示，避免用户已经离开后弹出无意义的错误。
        if (mounted && navigation == _navigationId) {
          _showMessage('访问记录未能保存：${_errorText(error)}');
        }
      }
    } catch (error) {
      // 元数据读取整体失败时仅结束本请求加载，保留实际网页。
      // 整体失败时结束加载态，否则进度条会一直转；错误只提示一次。
      if (mounted && navigation == _navigationId && request == _metadataId) {
        // 错误只终止当前加载提示，不替换原网页或重建导航栈。
        setState(() => _loading = false);
        _showMessage('页面信息暂时未能同步：${_errorText(error)}');
      }
    }
  }

  /// 访问去重键：http(s) 网址归一化后再比，本地 HTML 只按收藏身份比较，其余原样比较。
  /// 用它判断「是不是同一个页面」，避免同一个网址的不同写法被当成两次访问。
  String _visitKey(String url) {
    // 本地 HTML 的展示文件名和片段都不改变文档身份，去掉它们才能识别页内锚点。
    final int? localId = browserLocalHtmlIdFromUrl(url);
    if (localId != null) return browserLocalHtmlUri(localId).toString();
    // 普通网页继续沿用原 URL 归一化，避免改坏既有的重定向/历史去重。
    if (isValidHttpUrl(url)) return browserVisitKey(url);
    return url;
  }

  // #region 元素屏蔽（隐藏广告区块）
  // 读取当前站点的规则并注入隐藏脚本；读取失败只是这页不屏蔽，不影响浏览。
  Future<void> _applyBlockRulesFor(String url, int navigation) async {
    final String site = blockSiteKey(url);
    if (site.isEmpty) {
      // 非网站地址（如 about:blank）没有屏蔽规则，清空显示以反映当前页。
      if (mounted && navigation == _navigationId) {
        setState(() => _blockSelectors = const <String>[]);
      }
      return;
    }
    try {
      final List<String> selectors = await BrowserRepository.getBlockSelectors(
        site,
      );
      if (!mounted || navigation != _navigationId) return;
      setState(() => _blockSelectors = selectors);
      final String script = blockApplyScript(selectors);
      if (script.isNotEmpty) await _controller.runJavaScript(script);
    } catch (error) {
      // 规则读取失败只提示最新的那次导航，避免旧页面的错误弹到当前页。
      if (mounted && navigation == _navigationId) {
        _showMessage('屏蔽规则读取失败：${_errorText(error)}');
      }
    }
  }

  // 进入/退出「点选屏蔽」。进入时注入选择脚本，用户点哪儿就把哪儿的选择器存下来。
  Future<void> _startBlockPicking() async {
    if (!_ready || !_hasPage || _loading) return;
    setState(() => _blockPicking = true);
    _showMessage('点一下选中广告区块，再点同一块才确认屏蔽；随时可点下方「退出选择」。');
    await _injectBlockPicker();
  }

  // 只负责把选择脚本注入当前页面；开始选择和换页后补装都走这里。
  Future<void> _injectBlockPicker() async {
    try {
      await _controller.runJavaScript(blockPickerScript);
    } catch (error) {
      if (!mounted) return;
      setState(() => _blockPicking = false);
      _showMessage('选择模式启动失败：${_errorText(error)}');
    }
  }

  // 退出选择模式：选择脚本下次会被重新注入，这里只需复位状态。
  Future<void> _cancelBlockPicking() async {
    if (!_blockPicking) return;
    setState(() => _blockPicking = false);
    // 同时撤掉网页里的监听和高亮，否则点击会被脚本一直吞掉。
    try {
      await _controller.runJavaScript(blockPickerCancelScript);
    } catch (_) {
      // 页面可能已经跳走，撤不掉也不影响后续浏览。
    }
    if (mounted) _showMessage('已退出屏蔽选择。');
  }

  /// 撤销最近一条屏蔽规则，只回退一步。
  ///
  /// 为什么不做「一次清空」：用户误屏蔽时通常只想退回上一步，
  /// 全清会把之前辛苦点出来的规则一起丢掉，代价太大。
  Future<void> _undoLastBlockRule() async {
    final String site = blockSiteKey(_currentUrl);
    // 没有站点或本来就没有规则时无事可做，直接返回不打扰用户。
    if (site.isEmpty || _blockSelectors.isEmpty) return;
    // 规则按添加顺序存，最后一条就是最近屏蔽的那一块。
    final List<String> next = _blockSelectors.sublist(
      0,
      _blockSelectors.length - 1,
    );
    try {
      // 先落库再改界面：保存失败时界面不该显示「已撤销」的假象。
      await BrowserRepository.setBlockSelectors(site, next);
      if (!mounted) return;
      setState(() => _blockSelectors = next);
      // 被隐藏的元素只能靠重新加载放回来：页面里的 display:none 无法可靠还原。
      await _controller.reload();
      if (mounted) {
        // 撤销到空时要明确告诉用户「本站已无规则」，否则会以为没生效。
        _showMessage(next.isEmpty ? '已撤销最后一条屏蔽，本站已无屏蔽规则。' : '已撤销最后一条屏蔽。');
      }
    } catch (error) {
      // 数据库失败时保留内存中的旧规则，界面与实际存储保持一致。
      if (mounted) _showMessage('撤销屏蔽失败：${_errorText(error)}');
    }
  }

  /// 打开屏蔽规则仓库页；按站点查看、勾选导出、导入与删除都在那一页完成。
  ///
  /// 回来后必须重新应用当前站规则——用户可能刚删掉或刚导入了这一站的条目，
  /// 不重新应用的话页面会继续沿用进仓库之前的隐藏结果。
  Future<void> _openBlockRules() async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(builder: (_) => const BrowserBlockRulesPage()),
    );
    if (!mounted) return;
    await _applyBlockRulesFor(_currentUrl, _navigationId);
  }

  /// 接收网页回传的屏蔽消息，分「预览锁定」和「确认屏蔽」两种。
  ///
  /// 这是网页与 App 之间唯一的通道，网页只能回传文本，拿不到任何应用能力。
  /// 两段式的意义：第一次点只是高亮锁定，第二次点同一块才真正写入规则，
  /// 避免手滑点到正文就把有用内容隐藏掉。
  Future<void> _receiveBlockSelectors(String payload) async {
    if (!mounted) return;
    // 默认按确认处理，只有明确收到 preview 才走预览分支。
    String kind = 'confirm';
    List<String> incoming = const <String>[];
    try {
      // 网页传来的是 JSON 字符串；结构不符时按空列表兜底。
      final Object? decoded = jsonDecode(payload);
      if (decoded is Map) {
        final Object? rawKind = decoded['kind'];
        if (rawKind is String) kind = rawKind;
        final Object? list = decoded['selectors'];
        if (list is List) {
          // 只收字符串项，其它类型一律丢弃，避免把网页塞进来的杂数据当选择器。
          incoming = <String>[
            for (final Object? item in list)
              if (item is String) item,
          ];
        }
      }
    } catch (_) {
      // 回传内容不可解析时按空处理，不把异常抛给网页。
    }
    // 第一次点击：只提示「再点一次确认」，不改动任何数据，选择模式继续。
    if (kind == 'preview') {
      _showMessage('已选中这一块；再点同一块才会真正屏蔽。');
      return;
    }
    // 规范化并过滤：过宽、过短或形状不对的选择器在这里被拒，防止误伤整页。
    final List<String> valid = <String>[
      for (final String item in incoming)
        if (normalizeBlockSelector(item) != null) normalizeBlockSelector(item)!,
    ];
    if (valid.isEmpty) {
      // 选到无效块时保持选择模式，用户可以立刻改点别处，不用重开菜单。
      _showMessage('这一块没有可屏蔽的图像或区块，换个位置再试。');
      await _restartBlockPicking();
      return;
    }
    final String site = blockSiteKey(_currentUrl);
    // 没有可用站点键（比如空白页）时不写规则，避免规则挂到错误的分组下。
    if (site.isEmpty) return;
    // 新规则追加在已有规则后面；撤销时按「最后一条」回退，顺序必须保持。
    final List<String> next = <String>[..._blockSelectors, ...valid];
    try {
      await BrowserRepository.setBlockSelectors(site, next);
      if (!mounted) return;
      setState(() => _blockSelectors = next);
      // 只对刚确认的这几条执行隐藏，不必把整站规则重跑一遍。
      final String script = blockApplyScript(valid);
      if (script.isNotEmpty) await _controller.runJavaScript(script);
      // 连续屏蔽：这一块确认后立刻重新进入选择模式，
      // 用户可以接着点下一块，直到自己按「退出选择」为止。
      await _restartBlockPicking();
      if (mounted) {
        _showMessage('已屏蔽这一块，可继续点下一块；本站共 ${next.length} 条规则。');
      }
    } catch (error) {
      // 保存失败时退出选择模式，避免用户继续点却什么都没存下来。
      if (!mounted) return;
      setState(() => _blockPicking = false);
      _showMessage('保存屏蔽规则失败：${_errorText(error)}');
    }
  }

  /// 重新注入选择脚本，实现「屏蔽完一块接着选下一块」。
  ///
  /// 网页里的脚本在确认时会自行卸载，这里等同于再点一次菜单进入，
  /// 但不需要用户操作，连续屏蔽才会顺手。
  Future<void> _restartBlockPicking() async {
    if (!mounted) return;
    setState(() => _blockPicking = true);
    try {
      await _controller.runJavaScript(blockPickerScript);
    } catch (_) {
      // 页面跳走或脚本被拦时不强求；用户仍可从菜单重新进入。
      if (mounted) setState(() => _blockPicking = false);
    }
  }

  /// 选择模式下的可拖动浮球：单击退出选择，拖动换位置（位置在本页内记住）。
  ///
  /// 用浮球而不是整条横幅：横幅会盖住网页底部区域，用户想点的按钮就点不到了。
  ///
  /// 注意必须让 Positioned 直接作为 Stack 的子节点：若外面再包一层 LayoutBuilder，
  /// ParentDataWidget 会报「Positioned 的父级不是 Stack」，release 下整屏灰。
  /// 所以这里用页面缓存的可用区尺寸，不再用 LayoutBuilder。
  Widget _blockPickerBall() {
    final ColorScheme colors = Theme.of(context).colorScheme;
    // 浮球直径固定，位置换算成「左上角坐标」，便于拖动时按边界夹紧。
    const double diameter = 56;
    const double margin = 12;
    // 用页面缓存的可用区域，而不是整屏尺寸：浮球活在 body 的 Stack 里，
    // 整屏尺寸包含状态栏与底栏，右下角会越界。
    final Size area = _blockBallArea ?? MediaQuery.sizeOf(context);
    // 可移动范围的上限：减掉浮球自身直径与边距，保证右下角不出界。
    final double maxX = (area.width - diameter - margin).clamp(
      0,
      double.infinity,
    );
    final double maxY = (area.height - diameter - margin).clamp(
      0,
      double.infinity,
    );
    // 用户没拖过时默认停在右下角；拖过就沿用记住的位置。
    final Offset position = _blockBallAt ?? Offset(maxX, maxY);
    return Positioned(
      // 写入前再夹紧一次：屏幕旋转或可用区变化后，旧坐标可能落到界外。
      left: position.dx.clamp(0, maxX),
      top: position.dy.clamp(0, maxY),
      child: GestureDetector(
        // 拖动更新位置；用 onPanUpdate 而不是长按，拖动要即时跟手。
        onPanUpdate: (DragUpdateDetails details) {
          final Offset current = _blockBallAt ?? Offset(maxX, maxY);
          setState(() {
            // 每帧只累加位移增量，并当场夹进边界，拖出屏幕也拉不丢。
            _blockBallAt = Offset(
              (current.dx + details.delta.dx).clamp(0, maxX),
              (current.dy + details.delta.dy).clamp(0, maxY),
            );
          });
        },
        // 单击（不是拖动）才退出选择模式，避免拖动结束被误判成点击。
        onTap: () => unawaited(_cancelBlockPicking()),
        child: Tooltip(
          message: '拖动可移动位置，点一下退出屏蔽选择',
          child: Material(
            color: colors.primaryContainer,
            shape: const CircleBorder(),
            elevation: 4,
            child: SizedBox(
              width: diameter,
              height: diameter,
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: <Widget>[
                  Icon(Icons.close, size: 22, color: colors.onPrimaryContainer),
                  Text(
                    '退出',
                    textScaler: TextScaler.noScaling,
                    style: TextStyle(
                      fontSize: 10,
                      height: 1.1,
                      color: colors.onPrimaryContainer,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
  // #endregion

  /// 网页资源加载失败（含证书、断网、域名解析失败等）时的处理。
  ///
  /// 关键取舍：只有「主文档」失败才把整页盖成错误页；图片、字体、广告脚本等
  /// 子资源失败不能这么做，否则一个广告加载失败就把能看的正文一起盖掉了。
  void _resourceError(WebResourceError error) {
    if (!mounted) return;
    // 旧加载的取消/错误可能迟到，只有当前 URL 的错误才可覆盖本页。
    if (error.url != null && _visitKey(error.url!) != _visitKey(_currentUrl)) {
      return;
    }
    // isForMainFrame 为空时退一步猜：错误网址与当前页一致就当作主文档。
    final bool main =
        error.isForMainFrame == true ||
        (error.isForMainFrame == null &&
            error.url != null &&
            _visitKey(error.url!) == _visitKey(_currentUrl));
    if (!main) return; // 图片/字体等子资源失败不能把整页盖成加载失败。
    setState(() {
      // 加载失败：这次访问不写历史，也不显示加载进度，直接给硬错误。
      _historyAllowed = false;
      _loading = false;
      _hardError = '网页加载失败（${error.errorCode}）：${error.description}';
    });
  }

  /// 服务器返回 4xx/5xx 时的处理：只给不阻断的状态提示，不覆盖页面内容。
  ///
  /// 为什么不当成加载失败：404、登录失效等页面本身就是站点返回的正常内容，
  /// 盖成错误页反而让用户看不到站点自己的说明与登录入口。
  void _httpError(HttpResponseError error) {
    if (!mounted) return;
    final Uri? uri = error.request?.uri;
    // 不是当前页的请求（比如页面里的某个接口）不弹提示，避免噪音。
    if (uri == null || _visitKey(uri.toString()) != _visitKey(_currentUrl)) {
      return;
    }
    // HTTP 错误正文仍是站点内容，不盖掉登录/404 页面；只给不阻断的状态提示。
    setState(
      () => _information =
          '网站返回 HTTP ${error.response?.statusCode ?? '错误'}，仍可查看其页面内容。',
    );
  }

  /// HTTPS 证书校验失败：一律取消连接，绝不「继续访问」。
  ///
  /// 这是安全底线——绕过证书校验等于把流量暴露给中间人，
  /// 所以这里只提示并终止，不提供忽略选项。
  void _sslError(SslAuthError error) {
    // 先取消连接再处理界面：不能让请求在等待用户操作期间继续挂着。
    unawaited(error.cancel().catchError((Object _) {}));
    if (!mounted) return;
    final Object platform = error.platform;
    // 只有当前主文档的证书错误才盖整页错误；子资源的证书问题不当成整页失败。
    final bool main =
        platform is AndroidSslAuthError &&
        _visitKey(platform.url) == _visitKey(_currentUrl);
    if (main) {
      // 主文档证书错误：停止加载、禁用历史、显示整页错误，且明确不会绕过校验。
      setState(() {
        _historyAllowed = false;
        _loading = false;
        _hardError = 'HTTPS 证书错误，连接已取消；不会绕过证书校验。';
      });
    } else {
      setState(() => _information = '已拦截页面内的证书错误资源；不会绕过证书校验。');
    }
  }

  /// 底部栏那个按钮的双重身份：正在加载时是「停止」，否则是「刷新」。
  ///
  /// 为什么不分成两个按钮：手机底栏空间紧张，且这两个动作天然互斥，
  /// 合成一个按钮既省位置，也符合用户「加载中就想停」的直觉。
  Future<void> _reloadOrStop() async {
    if (!_ready) return;
    int navigation = _navigationId;
    try {
      if (_loading) {
        // 先禁写并作废同步，再等待原生停止；已排队的 finish 不等于用户完成了访问。
        // 顺序很重要：先禁写历史，否则停止瞬间到达的 PageFinished 还会记一条残缺访问。
        _historyAllowed = false;
        _metadataId++;
        _explicitPending = false;
        await _platform?.stopLoading();
        // 只有仍停留在本次导航时才收起进度，避免把用户刚发起的新加载误收。
        if (mounted && navigation == _navigationId) {
          setState(() => _loading = false);
        }
      } else {
        // 本地 HTML 按原收藏重新读取正文，刷新、桌面版切换和工具重注入都走同一路径。
        if (isBrowserLocalHtmlUrl(_currentUrl)) {
          await _load(Uri.parse(_currentUrl));
          return;
        }
        // 刷新等同于重新访问当前地址：换代并把当前地址记成待确认目标。
        _newVisit(explicit: true);
        _pendingTarget = _currentUrl;
        navigation = _navigationId;
        // 立刻切到加载态，不让用户觉得按钮没反应。
        setState(() {
          _loading = true;
          _progress = 0;
          _hardError = null;
          _information = null;
        });
        await _controller.reload();
      }
    } catch (error) {
      // 失败时只提示，不改历史资格：用户可能只是因为页面还没就绪而点了刷新。
      if (mounted && navigation == _navigationId) {
        _showMessage('导航操作失败：${_errorText(error)}');
      }
    }
  }

  /// 网页前进或后退。
  ///
  /// 与普通加载的区别：历史移动可能只改地址（同文档），也可能真的换页。
  /// 所以这里先问原生「能不能走」和「要走到哪个地址」，据此判断属于哪种，
  /// 再用单独的计数（_moveStartCount）与普通加载区分开，避免历史记录记重。
  Future<void> _webMove({required bool forward}) async {
    if (!_ready) return;
    int navigation = _navigationId;
    try {
      // 先确认目标方向确实有历史可走，否则点了没反应会让用户困惑。
      final bool available = forward
          ? await _controller.canGoForward()
          : await _controller.canGoBack();
      // 目标地址用于判断这是「只改地址」还是「真换页」，也用于稍后核对落地页。
      final String? target = await _platform?.historyTarget(forward: forward);
      // 等待期间页面可能被换掉或用户已经离开，这些情况下放弃本次历史移动。
      if (!mounted || !available || navigation != _navigationId) return;
      _addressFocus.unfocus();
      // 目标与当前页只差 # 锚点时，历史移动不会产生新的页面加载。
      final bool anchor =
          target != null &&
          target != _currentUrl &&
          _hasPage &&
          _visitKey(target) == _visitKey(_currentUrl);
      if (anchor) {
        // 锚点式历史移动沿用原访问，只作废元数据同步并标记为锚点跳转。
        _metadataId++;
        _anchorNavigation = true;
        _chainOpen = false;
        _explicitPending = true;
      } else {
        // 真正换页：新开一次访问，并把它标记成「用户显式发起」。
        _newVisit(explicit: true);
      }
      // 打开历史移动模式，并快照此刻的页面开始次数，供后续核对是否真的换了页。
      _historyMove = true;
      _moveStartCount = _pageStartCount;
      _pendingTarget = target;
      navigation = _navigationId;
      // 锚点式移动不重新加载，所以不显示进度。
      setState(() {
        _loading = !anchor;
        _progress = 0;
        _hardError = null;
        _information = null;
      });
      if (forward) {
        await _controller.goForward();
      } else {
        await _controller.goBack();
      }
    } catch (error) {
      // 失败时清掉「等待目标」标记，否则后续同步会一直卡在等待状态。
      if (mounted && navigation == _navigationId) {
        _explicitPending = false;
        setState(() => _loading = false);
        _showMessage('网页前进／后退失败：${_errorText(error)}');
      }
    }
  }
  // #endregion

  // #region 收藏、管理页及用户主动外开
  /// 顶栏星标按钮：网页已收藏则先确认再取消，未收藏则直接收藏到默认收藏。
  ///
  /// 为什么取消要弹确认：收藏是用户主动积累的内容，误点丢掉的代价比多点一次大。
  /// 为什么收藏不用确认：收藏是无损操作，多余的弹窗只会拖慢高频动作。
  Future<void> _toggleBookmark() async {
    // 页面未就绪、还在加载或收藏状态未知时不给点，避免写错目标。
    if (!_hasPage || !_bookmarkKnown || _bookmarkBusy || _loading) return;
    // 本地 HTML 已由收藏页持久保存，星标只表达保存态，不重复写进网页收藏表。
    if (isBrowserLocalHtmlUrl(_currentUrl)) {
      _showMessage('本地 HTML 已保存在收藏中，可在“收藏与历史”里打开或删除。');
      return;
    }
    // 把网址和导航代数先固定下来：后面每个 await 之后都要用它核对
    // 「用户还没换页」，否则会把 A 页的收藏结果写到 B 页上。
    final String url = _currentUrl;
    final int navigation = _navigationId;
    final bool wasMarked = _bookmarked;
    // committed 记录「数据库写入是否已经成功」，供失败提示区分两种情形。
    bool committed = false;
    setState(() => _bookmarkBusy = true);
    try {
      if (wasMarked) {
        // 取消收藏：先问用户，默认按钮是「保留」，让误触的默认结果是无损的。
        final bool? remove = await showDialog<bool>(
          context: context,
          builder: (BuildContext dialogContext) => AlertDialog(
            title: const Text('取消收藏这页？'),
            content: Text(_title.isEmpty ? url : _title),
            actions: <Widget>[
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(false),
                child: const Text('保留'),
              ),
              FilledButton(
                onPressed: () => Navigator.of(dialogContext).pop(true),
                child: const Text('取消收藏'),
              ),
            ],
          ),
        );
        // 用户选择保留、或等待弹窗期间页面已经被换掉，就放弃这次操作。
        if (remove != true ||
            !mounted ||
            navigation != _navigationId ||
            url != _currentUrl) {
          return;
        }
        await BrowserRepository.removeBookmark(url);
        committed = true;
      } else {
        // 新增收藏：标题取自网页真实标题，取不到就用空标题（列表会回退显示网址）。
        final String title = (await _controller.getTitle()) ?? '';
        if (!mounted || navigation != _navigationId || url != _currentUrl) {
          return;
        }
        await BrowserRepository.addBookmark(url, title);
        committed = true;
      }
      // 写入成功后回读一次真实状态，而不是拿本地推测值直接改亮星标。
      if (mounted && navigation == _navigationId && url == _currentUrl) {
        final bool marked = await BrowserRepository.isBookmarked(url);
        if (!mounted || navigation != _navigationId || url != _currentUrl) {
          return;
        }
        // 回读结果仍是当前页的，才写入星标状态（写库后已二次核对过代次）。
        setState(() {
          _bookmarked = marked;
          _bookmarkKnown = true;
        });
        _showMessage(wasMarked ? '已取消收藏' : '已收藏到默认收藏，可在管理页编辑标题和文件夹。');
      }
    } catch (error) {
      if (mounted) {
        // 已经写进库、只是回读失败：不能说「操作失败」，否则用户会以为没存上而重复操作。
        if (committed) {
          if (navigation == _navigationId && url == _currentUrl) {
            setState(() => _bookmarkKnown = false);
          }
          _showMessage('收藏修改已提交，但状态刷新失败，请刷新页面：${_errorText(error)}');
        } else {
          _showMessage('收藏操作失败：${_errorText(error)}');
        }
      }
    } finally {
      // 无论成败都要解锁按钮，否则一次异常会让星标再也点不动。
      if (mounted) setState(() => _bookmarkBusy = false);
    }
  }

  /// 打开收藏／历史管理页，并把用户在那里的选择带回当前浏览器。
  ///
  /// 管理页返回的是一个网址字符串（用户点了某条收藏或历史）或 null（只是关闭）。
  /// 返回网址就加载它；只是关闭时，若管理页里改过脚本则刷新当前页让新脚本生效。
  Future<void> _showLibrary([
    BrowserLibrarySection section = BrowserLibrarySection.bookmarks,
  ]) async {
    // 防止连点两次打开两个管理页。
    if (_libraryOpen) return;
    _addressFocus.unfocus();
    setState(() => _libraryOpen = true);
    try {
      final String? url = await showBrowserLibrary(
        context: context,
        initialSection: section,
      );
      if (!mounted) return;
      // 管理页里可能改了某条收藏的脚本；重装文档开始脚本，变了的才让当前页刷新。
      // 这样刚保存脚本后不用手动刷新或重开页面。
      final bool scriptChanged = await _installUserScript();
      if (!mounted) return;
      if (url != null) {
        // 用户选了某条记录：网页走原 HTTP(S) 导航，本地 HTML 走同一标签的本地加载入口。
        final Uri? localUri = isBrowserLocalHtmlUrl(url)
            ? Uri.parse(url)
            : null;
        // 能解析成本地收藏或 HTTP(S) 地址才导航，
        // 脏数据不猜、不搜索，只提示去管理页修改或删除。
        final Uri? uri = parseHttpAddress(url);
        // 本地收藏交原标签统一加载入口，不能当成普通 HTTP(s) 地址拒绝。
        if (localUri != null) {
          await _load(localUri);
        } else if (uri == null) {
          _showMessage('该记录不是可浏览的 HTTP(s) 地址，可以在管理页编辑或删除。');
          if (_ready) await _synchronize();
        } else {
          await _load(uri);
        }
      } else if (scriptChanged && _ready && _hasPage) {
        // 关闭管理页时没有选择其它网址：脚本变了就刷新当前页，让正在看的页面用上新脚本。
        try {
          // 本地 HTML 从私有副本重新注入比原 WebView reload 更确定带出新设置。
          if (isBrowserLocalHtmlUrl(_currentUrl)) {
            await _load(Uri.parse(_currentUrl));
          } else {
            await _controller.reload();
          }
        } catch (_) {
          // 页面还在空白时刷新失败不算错误。
        }
      } else if (_ready) {
        // 什么都没改：只同步一次收藏状态，管理页里可能删掉了当前页的收藏。
        await _synchronize();
      }
    } catch (error) {
      if (mounted) _showMessage('收藏／历史管理暂时不可用：${_errorText(error)}');
    } finally {
      // 无论如何都要解锁入口，否则一次异常会让管理页再也打不开。
      if (mounted) setState(() => _libraryOpen = false);
    }
  }

  /// 复制链接到剪贴板；不传参数时复制当前页地址。
  ///
  /// 空白起始页没有可复制的意义，直接静默返回，避免复制出 "about:blank"。
  Future<void> _copyLink([String? url]) async {
    final String value = url ?? _currentUrl;
    if (value == _startUrl || value.isEmpty) return;
    // 本地 HTML 的内部收藏地址不对应网络链接，不把不可移植的协议写进剪贴板。
    if (isBrowserLocalHtmlUrl(value)) {
      _showMessage('本地 HTML 保存在本机，没有可分享的在线链接');
      return;
    }
    try {
      await Clipboard.setData(ClipboardData(text: value));
      if (mounted) _showMessage('已复制链接');
    } catch (error) {
      if (mounted) _showMessage('复制失败：${_errorText(error)}');
    }
  }

  /// 把当前网址交给系统浏览器打开，仅响应用户在菜单里的主动点击。
  ///
  /// 网页自己无权触发这个动作——站内不能把用户弹出应用，
  /// 所以这里只由菜单调用，且要求当前路由仍然可见。
  Future<void> _openSystemBrowser() async {
    if (!_routeCurrent || !_hasPage || !_ready) return;
    // 系统浏览器不能读取应用私有副本，本地 HTML 继续在当前上网标签中浏览。
    if (isBrowserLocalHtmlUrl(_currentUrl)) {
      _showMessage('本地 HTML 仅在本应用的上网标签中打开');
      return;
    }
    try {
      await _platform?.openSystemBrowser(_currentUrl);
      if (mounted) _showMessage('已把请求交给系统浏览器。');
    } catch (error) {
      if (mounted) _showMessage('未能交给系统浏览器：${_errorText(error)}');
    }
  }

  /// 网页只提出下载意图，当前标签可见时打开确认页，用户点击开始后才联网写缓存。
  void _downloadRequested(String url) {
    // 同一网址只提示一次，避免页面反复请求下载时刷屏。
    if (!mounted ||
        !widget.active ||
        !_routeCurrent ||
        _downloadPageOpen ||
        _lastDownloadNotice == url)
      return;
    _lastDownloadNotice = url;
    // 旧页面或 iframe 的下载只提示，不取消后来页面的访问资格或加载状态。
    final bool currentLoad =
        _loading && _visitKey(url) == _visitKey(_currentUrl);
    if (currentLoad) {
      // 当前这次加载被下载请求打断：不写历史、作废同步，并立刻收起进度条。
      _historyAllowed = false;
      _metadataId++;
      _explicitPending = false;
      _pendingTarget = null;
      _chainOpen = false;
      // 下载回调终止当前访问的加载显示，避免下载确认页后原网页进度一直悬挂。
      setState(() => _loading = false);
      // 补一次同步，把标题、前进后退状态重新对齐到实际停下的页面。
      unawaited(_synchronize());
    }
    // 仅激活且可见的标签可提出确认，后台回调不抢占当前工具。
    if (_routeCurrent) {
      // 信息只说明待确认意图，网络请求由新页的确认按钮发起。
      setState(() {
        _information = '页面请求下载，请在下载页核对网址并确认开始。';
      });
      // 后台标签不得抢开下载路由；前台下载页自行管理进度、取消和保存。
      _downloadPageOpen = true;
      unawaited(
        Navigator.of(context)
            .push<void>(
              MaterialPageRoute(builder: (_) => BrowserDownloadPage(url: url)),
            )
            .catchError((Object _) {
              // 路由未打开不能留下永久锁，原网页仍可重新请求同一文件。
              if (mounted) _showMessage('下载确认页未打开，请重试');
            })
            .whenComplete(() {
              _downloadPageOpen = false;
              _lastDownloadNotice = null;
            }),
      );
    }
  }
  // #endregion

  // #region 页内查找：原生搜索不把关键词注入网站
  /// 下载清单仅由可见标签菜单打开，独占导航避免网页下载回调叠加新路由。
  Future<void> _showDownloadHistory() async {
    // 只允许当前可见标签发起清单导航，网页后台回调不能抢占界面。
    if (!mounted || !widget.active || !_routeCurrent || _downloadPageOpen)
      return;
    _downloadPageOpen = true;
    // 等待清单路由结束后再恢复当前标签菜单，期间不触发自动下载。
    try {
      await Navigator.of(context).push<void>(
        MaterialPageRoute(builder: (_) => const BrowserDownloadHistoryPage()),
      );
    } finally // 路由成功或异常都解除独占导航，不永久屏蔽后续下载意图。
    {
      _downloadPageOpen = false;
    }
  }

  void _openFind() {
    if (!_ready || !_hasPage || _loading) return;
    _addressFocus.unfocus();
    // 打开查找栏：先清掉上次的错误，再把焦点交给查找输入框。
    setState(() {
      _findOpen = true;
      _findError = null;
    });
    _findFocus.requestFocus();
  }

  /// 查找输入变化：防抖 250ms 后再真正查，避免每敲一个字就打一次原生查找。
  ///
  /// 每次输入都先作废上一次的请求号，迟到的旧结果不会覆盖新关键词的命中。
  void _findChanged(String query) {
    // 取消上一次还没触发的防抖，只保留最后一次输入。
    _findTimer?.cancel();
    final int request = ++_findRequestId;
    // 立刻清掉旧结果，让计数显示为空白而不是上一次关键词的命中数。
    setState(() {
      _findResult = null;
      _findError = null;
    });
    // 250ms 是打字间隙与响应速度的折中：太短会频繁触发，太长会觉得卡。
    _findTimer = Timer(
      const Duration(milliseconds: 250),
      () => unawaited(_performFind(query, request)),
    );
  }

  /// 真正调用原生查找；关键词只在设备本地的 WebView 内使用，不注入网页 JS。
  ///
  /// 前置校验：本页还在、查找条还开着、且这次请求仍是最新的一次。
  Future<void> _performFind(String query, int request) async {
    if (!mounted || !_findOpen || request != _findRequestId) return;
    try {
      if (query.isEmpty) {
        // 关键词清空时撤掉网页里的高亮，而不是继续保留上一次的标记。
        await _platform?.clearFind();
      } else {
        await _platform?.find(query, requestId: request);
      }
    } catch (error) {
      // 只有这次请求仍有效时才把错误写进查找条，避免旧错误盖住新输入。
      if (mounted && request == _findRequestId) {
        setState(() => _findError = _errorText(error));
      }
    }
  }

  /// 接收原生查找结果并刷新计数；只接受当前这次请求的结果。
  void _receiveFindResult(BrowserFindResult result) {
    // 查找条已关闭，或结果来自更早的请求时直接丢弃。
    if (!mounted || !_findOpen || result.requestId != _findRequestId) return;
    setState(() => _findResult = result);
  }

  /// 关闭查找条：先复位界面状态，再让原生撤掉高亮。
  ///
  /// 顺序不能反——先撤高亮再收界面的话，撤高亮失败会留下一个打开的查找条。
  /// 撤高亮失败本身不算错误：页面可能已经换掉，高亮随旧文档一起消失了。
  Future<void> _closeFind() async {
    // 取消防抖并作废在途请求，之后的命中结果不再回填。
    _findTimer?.cancel();
    _findRequestId++;
    _findFocus.unfocus();
    // 仍在页面上才收起查找条；页面已销毁时不再 setState。
    if (mounted) {
      setState(() {
        _findOpen = false;
        _findResult = null;
        _findError = null;
      });
    }
    try {
      await _platform?.clearFind();
    } catch (_) {
      // 视图销毁时只需结束 UI 查找状态，不能为了旧高亮妨碍返回页面。
    }
  }

  /// 跳到下一个或上一个匹配项；失败只显示在查找条里，不打断浏览。
  Future<void> _findMove(bool forward) async {
    try {
      await _platform?.findNext(forward: forward);
    } catch (error) {
      if (mounted) setState(() => _findError = _errorText(error));
    }
  }
  // #endregion

  // #region 网页文件选择与敏感权限
  /// 网页申请敏感权限（相机、麦克风、定位等）时一律拒绝。
  ///
  /// 这是既定边界：应用不申请、也不代用户批准任何系统权限，
  /// 所以连「询问用户」这一步都不做，直接拒绝并说明原因。
  void _denyPermission(WebViewPermissionRequest request) {
    // 用户已选择全部拒绝，未知资源也拒绝，不申请或自动批准任何 Android 权限。
    unawaited(request.deny().catchError((Object _) {}));
    if (_routeCurrent) _showMessage('当前浏览器未启用网页相机、麦克风等敏感权限，已拒绝请求。');
  }

  /// 网页的 `<input type=file>` 触发时，让用户从系统选择器里挑已有文件。
  ///
  /// 三条边界：
  /// 1. 只支持「打开」，不支持「保存」（应用不向网页写文件）；
  /// 2. 只选已有文件，不提供拍照或录音（不碰相机、麦克风）；
  /// 3. 选择期间页面若换了导航，就丢弃这次选择结果，不把文件交给后来的网页。
  Future<List<String>> _selectFiles(FileSelectorParams params) async {
    // 页面不可见、已有一次选择在进行、或网页想「保存」时，都不提供服务。
    if (!_routeCurrent || _pickerBusy || params.mode == FileSelectorMode.save) {
      // 「保存」是明确的缺失能力，要告诉用户，而不是静默失败。
      if (_routeCurrent && params.mode == FileSelectorMode.save) {
        _showMessage('本次未提供文件保存／下载功能。');
      }
      return <String>[];
    }
    _pickerBusy = true;
    try {
      // 网页要求拍照/录音时只提示并继续走普通选文件，不申请相机麦克风权限。
      if (params.isCaptureEnabled) _showMessage('当前只选择已有文件，不提供拍照或录音。');
      // 记下发起选择时的导航与页面，用于选择回来后核对页面是否被换掉。
      final int navigation = _navigationId;
      final String sourcePage = _visitKey(_currentUrl);
      // 把网页给的 accept 提示换算成系统选择器的过滤条件。
      final _FileFilter filter = _fileFilter(params.acceptTypes);
      final List<PlatformFile> files;
      // file_picker 13 的单选/多选分别是静态入口，直接使用授权 URI，不读取文件字节。
      if (params.mode == FileSelectorMode.openMultiple) {
        files = await FilePicker.pickFiles(
          type: filter.type,
          allowedExtensions: filter.extensions,
        );
      } else {
        final PlatformFile? file = await FilePicker.pickFile(
          type: filter.type,
          allowedExtensions: filter.extensions,
        );
        files = file == null ? <PlatformFile>[] : <PlatformFile>[file];
      }
      // 选择期间页面被换掉或本页已不可见时，放弃这批文件。
      if (!_routeCurrent ||
          navigation != _navigationId ||
          sourcePage != _visitKey(_currentUrl)) {
        return <String>[];
      }
      // 页面在选择期间换了导航就取消旧请求，不把选中文件交给后来的网页。
      // 只接受 file/content 两种授权 URI，拒绝其它 scheme，避免把奇怪路径交给网页。
      return files
          .map((PlatformFile file) => file.uri)
          .where((Uri uri) => uri.scheme == 'file' || uri.scheme == 'content')
          .map((Uri uri) => uri.toString())
          .toList();
    } catch (error) {
      if (mounted) _showMessage('文件选择未完成：${_errorText(error)}');
      return <String>[];
    } finally {
      // 任何路径都要解锁，否则一次异常会让网页再也无法发起文件选择。
      _pickerBusy = false;
    }
  }
  // #endregion

  // #region 视频/整页全屏与返回
  /// 网页视频进入全屏播放时接管界面：隐藏地址栏与底栏，把系统方向切横屏。
  ///
  /// 视频是由网页通过公开回调交上来的 widget，应用只负责摆放位置与系统栏，
  /// 不参与播放控制，也不通过网页可伪造的 JS 通道改变方向。
  void _showVideo(Widget widget, VoidCallback hide) {
    // 用户已经离开本页时立刻归还控制权，避免把全屏状态带到别的功能里。
    if (!_routeCurrent) {
      hide();
      return;
    }
    // 作废旧的退出请求，并收起可能打开着的查找条与输入框焦点。
    _fullscreenRequestId++;
    _addressFocus.unfocus();
    unawaited(_closeFind());
    // 视频全屏优先于手动全屏：清掉手动标记，用视频 widget 作为全屏依据。
    setState(() {
      _manualFullscreen = false;
      _videoWidget = widget;
      _hideVideo = hide;
    });
    unawaited(_applyScreenMode(true));
  }

  /// 网页视频退出全屏时恢复普通界面。
  ///
  /// 无论之前是手动全屏还是视频全屏，退出后都回到非全屏状态，
  /// 并归还方向与系统栏，避免用户被卡在横屏。
  void _videoHidden() {
    if (!mounted) return;
    // 作废在途的全屏进入请求，防止退出后又被旧的进入请求拉回全屏。
    _fullscreenRequestId++;
    setState(() {
      _videoWidget = null;
      _hideVideo = null;
      _manualFullscreen = false;
    });
    unawaited(_applyScreenMode(false));
  }

  /// 用户从菜单进入整页全屏；[landscape] 为 true 时锁定横屏（横屏全屏），为 false 时保持当前方向不强制旋转（全屏模式，适合竖屏 HTML 小游戏）。
  ///
  /// 先收起查找与输入焦点，再确认这几步等待期间页面没有被换掉或用户没退出，
  /// 才真正切全屏——否则会出现「已经离开页面却仍被转成横屏」。
  Future<void> _enterFullscreen({bool landscape = true}) async {
    if (!_routeCurrent || !_hasPage || !_ready) return;
    // 请求号用于判定这次进入是否已被后续操作取代；导航代数用于判定是否换了页。
    final int request = ++_fullscreenRequestId;
    final int navigation = _navigationId;
    _addressFocus.unfocus();
    await _closeFind();
    // 等待期间只要有一项变了，就放弃这次进入全屏。
    if (!_routeCurrent ||
        request != _fullscreenRequestId ||
        navigation != _navigationId) {
      return;
    }
    setState(() {
      _manualFullscreen = true;
    });
    await _applyScreenMode(true, landscape: landscape);
  }

  /// 退出全屏：手动全屏与视频全屏一并收掉。
  ///
  /// 先改界面状态再生效系统方向，让界面先回到普通布局，
  /// 避免方向切换与布局切换同时发生造成闪动。
  Future<void> _exitFullscreen() async {
    // 作废在途的进入请求，防止刚退出又被拉回去。
    _fullscreenRequestId++;
    final VoidCallback? hide = _hideVideo;
    _hideVideo = null;
    // 仍在页面上才更新全屏界面状态；已销毁时直接走后面的清理。
    if (mounted) {
      setState(() {
        _manualFullscreen = false;
        _videoWidget = null;
      });
    }
    // 视频 widget 由网页提供，退出时必须把它自己的隐藏回调还给它。
    hide?.call();
    // 只有确实改过系统方向才需要恢复，没改过就不做多余的窗口操作。
    if (_screenModeChanged) await _applyScreenMode(false);
  }

  /// 真正去改系统方向与系统栏，并把多次请求串行化。
  ///
  /// 为什么串行：切方向、切系统栏都是异步且互相影响的系统调用，
  /// 并发调用会让最终状态取决于谁后完成，出现「退出全屏却仍是横屏」。
  /// 这里用 _screenChanges 把请求排成队列，保证最后一次生效。
  Future<void> _applyScreenMode(bool on, {bool landscape = true}) {
    _screenModeChanged = true;
    _screenChanges = _screenChanges.catchError((Object _) {}).then((_) async {
      // 准备进入全屏时若页面已不可见或已退出全屏，就跳过这次进入，避免方向被拉走。
      if (on && (!mounted || !_routeCurrent || !_fullscreen)) return;
      try {
        await SystemChrome.setPreferredOrientations(
          // 全屏模式（landscape=false）传空列表交回系统方向：不强行掰成横屏，也不把正在横屏的游戏拉回竖屏。
          on
              ? (landscape
                    ? <DeviceOrientation>[
                        DeviceOrientation.landscapeLeft,
                        DeviceOrientation.landscapeRight,
                      ]
                    : <DeviceOrientation>[])
              : <DeviceOrientation>[DeviceOrientation.portraitUp],
        );
        await SystemChrome.setEnabledSystemUIMode(
          on ? SystemUiMode.immersiveSticky : SystemUiMode.edgeToEdge,
        );
      } catch (error) {
        if (_routeCurrent) _showMessage('系统未能应用全屏方向：${_errorText(error)}');
      }
      // 即使方向请求失败也要恢复系统栏，避免一个 Future 异常妨碍后续退出。
      // Android 新版本的 edge-to-edge 限制由 WindowInsets 适配补足，作用范围只有本窗口。
      try {
        await _platform?.setSystemFullscreen(on);
      } catch (_) {
        // 页面关闭时原生 detach 同样恢复系统栏；方向恢复不能因此失败。
      }
    });
    return _screenChanges;
  }

  /// 系统返回键 / 手势的分层处理：按「最该先退的」顺序一层层退。
  ///
  /// 顺序是刻意安排的：全屏 → 查找条 → 网页上一页 → 关闭浏览器。
  /// 这样用户按返回时总是先撤销当前最表层的状态，
  /// 不会一按就直接把整个浏览器关掉、把网页历史留在一半。
  Future<void> _back() async {
    // 防止连续快速返回触发多次移动，导致一次按倒退好几页。
    if (_backBusy || !widget.active || widget.workspaceBusy) return;
    _backBusy = true;
    try {
      // 优先结束全屏，系统返回不能越过最上层状态直接关闭工作区。
      if (_fullscreen) {
        // 全屏时返回只退出全屏，不离开页面。
        await _exitFullscreen();
      } else if (_findOpen) {
        // 查找是当前页临时状态，关闭后仍停留同一网页。
        // 查找条打开时先收起它，网页不动。
        await _closeFind();
      } else if (_ready && await _controller.canGoBack()) {
        // 仅本WebView有历史时执行原生后退。
        // 网页还有上一页就回退一页（这一步可能只是改地址，也可能是真换页）。
        if (mounted) await _webMove(forward: false);
      } else if (mounted) {
        // 当前标签没有可退网页，再由工作区决定关闭标签或返回原工具。
        // 退无可退时交工作区关闭当前标签；最后一个标签才返回原工具。
        await widget.onTabBack();
      }
    } catch (error) {
      // 返回失败留在原标签，让用户可重试而非丢失浏览现场。
      // 只有页面仍在才反馈，迟到异常不访问已销毁context。
      if (mounted) _showMessage('返回操作未完成：${_errorText(error)}');
    } finally {
      // 无论成败都解锁，否则一次异常会让返回键彻底失效。
      _backBusy = false;
    }
  }

  /// 顶栏关闭按钮：先收干净全屏，再退出本页。
  ///
  /// 必须先退出全屏：否则会把横屏与沉浸式系统栏留给后面的工具页。
  Future<void> _closeBrowser() async {
    await _exitFullscreen();
    // 退出工作区由外层统一保存关闭元数据并释放全部标签，不仅弹出一层子路由。
    if (mounted) await widget.onCloseWorkspace();
  }
  // #endregion

  // #region 界面
  /// 地址栏长按菜单的定制：只把系统的英文「Read aloud」换成「朗读」，其余原样保留。
  ///
  /// 为什么只改这一项：这些按钮来自系统文本处理服务，Flutter 不会本地化它们。
  /// 全都自己重写会丢掉系统的选区、剪贴板与无障碍行为，得不偿失，
  /// 所以只替换已知的这一个标签，回调仍用系统原来的。
  Widget _addressContextMenu(
    BuildContext context,
    EditableTextState editable,
  ) => AdaptiveTextSelectionToolbar.buttonItems(
    anchors: editable.contextMenuAnchors,
    buttonItems: <ContextMenuButtonItem>[
      for (final ContextMenuButtonItem item in editable.contextMenuButtonItems)
        if (item.kind == ContextMenuButtonKind.custom &&
            item.label?.toLowerCase() == 'read aloud')
          ContextMenuButtonItem(
            kind: item.kind,
            label: '朗读',
            onPressed: item.onPressed,
          )
        else
          item,
    ],
  );

  /// 浏览器主界面：顶栏地址、正文 WebView、底栏导航，全屏时把顶底栏一起隐藏。
  ///
  /// 为什么用 PopScope 而不是直接 pop：返回键要按层级退（见 _back），
  /// 所以这里拦下默认的关闭行为，统一交给 _back 判断。
  @override
  Widget build(BuildContext context) {
    _publishTabInfo();
    return PopScope(
      canPop: !widget.active,
      onPopInvokedWithResult: (bool didPop, Object? result) {
        // didPop 为 false 说明默认返回被拦住，这时才走我们自己的分层返回。
        if (!didPop && widget.active) unawaited(_back());
      },
      child: Scaffold(
        appBar: _fullscreen
            ? null
            : AppBar(
                leading: IconButton(
                  tooltip: '关闭浏览，返回原工具页面',
                  icon: const Icon(Icons.close),
                  onPressed: _closeBrowser,
                ),
                titleSpacing: 0,
                title: TextField(
                  controller: _address,
                  focusNode: _addressFocus,
                  contextMenuBuilder: _addressContextMenu,
                  // 用网址键盘，回车直接当「前往」，符合浏览器习惯。
                  keyboardType: TextInputType.url,
                  textInputAction: TextInputAction.go,
                  onSubmitted: _submitAddress,
                  // 点输入框外面收起键盘，避免键盘长期占住半屏。
                  onTapOutside: (_) => _addressFocus.unfocus(),
                  decoration: InputDecoration(
                    hintText:
                        '网址或关键词 · ${_tools.activeCustomEngine?.name ?? searchEngineLabel(_engine)}',
                    isDense: true,
                    filled: true,
                    // 左侧图标同时充当安全状态指示：警告 > 锁 > 明文 > 搜索。
                    prefixIcon: Icon(
                      _hardError != null
                          ? Icons.warning_amber
                          : isBrowserLocalHtmlUrl(_currentUrl)
                          ? Icons.description_outlined
                          : _currentUrl.startsWith('https:')
                          ? Icons.lock_outline
                          : _currentUrl.startsWith('http:')
                          ? Icons.no_encryption_gmailerrorred
                          : Icons.search,
                      size: 18,
                    ),
                    border: const OutlineInputBorder(
                      borderRadius: BorderRadius.all(Radius.circular(24)),
                    ),
                  ),
                ),
                actions: <Widget>[
                  IconButton(
                    tooltip: '标签页（${widget.tabCount}）',
                    onPressed: widget.workspaceBusy ? null : widget.onShowTabs,
                    icon: Badge(
                      label: Text('${widget.tabCount}'),
                      child: const Icon(Icons.tab_outlined),
                    ),
                  ),
                  IconButton(
                    tooltip: isBrowserLocalHtmlUrl(_currentUrl)
                        ? '本地 HTML 已保存在收藏'
                        : _bookmarked
                        ? '取消收藏'
                        : '收藏到默认收藏',
                    // 只在「页面可收藏、收藏状态已知、不在加载、没有并发操作」时才可点。
                    onPressed:
                        _ready &&
                            _hasPage &&
                            _bookmarkKnown &&
                            !_loading &&
                            !_bookmarkBusy
                        ? _toggleBookmark
                        : null,
                    icon: Icon(_bookmarked ? Icons.star : Icons.star_border),
                  ),
                  // 工具间直接切换：打开其他工具根页，返回时仍保留当前网页与标签现场。
                  IconButton(
                    tooltip: '切换工具',
                    onPressed: () => showToolSwitcher(context, 'browser'),
                    icon: const Icon(Icons.swap_horiz),
                  ),
                  _menu(),
                ],
              ),
        body: _body(),
        // 屏蔽选择期间的提示条直接叠在正文上方（见 _body），
        // 不用 persistentFooterButtons——它内部包 OverflowBar，
        // 放 Expanded 会触发布局错误，release 下整页只剩灰屏。
        bottomNavigationBar: _fullscreen
            ? null
            : BottomAppBar(
                height: 56,
                padding: const EdgeInsets.symmetric(horizontal: 8),
                child: Row(
                  // 五个按钮均分整条底栏，窄屏也不会互相挤压。
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: <Widget>[
                    IconButton(
                      tooltip: '网页后退',
                      // 没有可退历史时禁用，而不是点了没反应。
                      onPressed: _ready && _canBack
                          ? () => _webMove(forward: false)
                          : null,
                      icon: const Icon(Icons.arrow_back),
                    ),
                    IconButton(
                      tooltip: '网页前进',
                      onPressed: _ready && _canForward
                          ? () => _webMove(forward: true)
                          : null,
                      icon: const Icon(Icons.arrow_forward),
                    ),
                    IconButton(
                      // 同一个按钮两种身份：加载中是「停止」，否则是「刷新」。
                      tooltip: _loading ? '停止加载' : '刷新',
                      onPressed: _ready ? _reloadOrStop : null,
                      icon: Icon(_loading ? Icons.close : Icons.refresh),
                    ),
                    IconButton(
                      tooltip: '收藏与历史',
                      // 管理页已经打开时禁用，避免叠加两个页面。
                      onPressed: _libraryOpen ? null : _showLibrary,
                      icon: const Icon(Icons.bookmarks_outlined),
                    ),
                    IconButton(
                      tooltip: '首页（Bing）',
                      // 首页固定为 Bing：用户已定，不再提供搜索引擎切换。
                      onPressed: _ready
                          ? () => _load(Uri.parse(_homeUrl))
                          : null,
                      icon: const Icon(Icons.home_outlined),
                    ),
                  ],
                ),
              ),
      ),
    );
  }

  /// 正文区：加载进度、提示条、查找条、WebView 与点选浮球的分层组合。
  ///
  /// 初始化失败时整体换成错误面板，不显示一个空 WebView 让用户困惑。
  Widget _body() {
    if (_initError != null) {
      return _ErrorPanel(
        message: _initError!,
        // 初始化还在进行时禁用重试按钮，避免并发初始化。
        onRetry: _initializing ? null : _initialize,
      );
    }
    return Column(
      children: <Widget>[
        // 顶部细进度条：只有正在加载且非全屏时才出现。
        // 进度未知（0 或 100）时传 null，交给系统显示不确定态动画。
        if (_loading && !_fullscreen)
          LinearProgressIndicator(
            minHeight: 2,
            value: _progress > 0 && _progress < 100 ? _progress / 100 : null,
          ),
        // 不阻断的状态提示（HTTP 错误、下载提示、偏好读取失败等），可手动关闭。
        if (_information != null && !_fullscreen)
          MaterialBanner(
            content: Text(_information!),
            leading: const Icon(Icons.info_outline),
            actions: <Widget>[
              TextButton(
                onPressed: () => setState(() => _information = null),
                child: const Text('关闭'),
              ),
            ],
          ),
        // 查找条只在非全屏时显示，避免全屏看视频被它挡住。
        if (_findOpen && !_fullscreen) _findBar(),
        Expanded(
          // 用 LayoutBuilder 只是为了记下正文区尺寸给浮球做边界；
          // 它包住整个 Stack，因此 Stack 的直接子节点仍是 Positioned，不会触发 ParentData 错误。
          child: LayoutBuilder(
            builder: (BuildContext context, BoxConstraints webConstraints) {
              // 缓存正文可用尺寸给浮球做边界；放在 Stack 外面量，
              // 才能既拿到尺寸又不破坏 Positioned 必须是 Stack 直接子节点的约束。
              _blockBallArea = Size(
                webConstraints.maxWidth,
                webConstraints.maxHeight,
              );
              // Stack 里按层叠顺序摆放：网页在最底，提示/错误/视频/浮球依次盖在上面。
              return Stack(
                fit: StackFit.expand,
                children: <Widget>[
                  // 网页本体永远在最底层，其余都是叠加层。
                  _buildWebViewWidget(),
                  // 空白起始页的引导页：只在还没有网页、非全屏且没有硬错误时出现。
                  if (_currentUrl == _startUrl &&
                      !_fullscreen &&
                      _hardError == null)
                    ColoredBox(
                      color: Theme.of(context).colorScheme.surface,
                      child: Center(
                        child: SingleChildScrollView(
                          padding: const EdgeInsets.all(24),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: <Widget>[
                              Icon(
                                Icons.travel_explore,
                                size: 54,
                                color: Theme.of(context).colorScheme.primary,
                              ),
                              const SizedBox(height: 16),
                              Text(
                                '浏览',
                                style: Theme.of(context)
                                    .textTheme
                                    .headlineSmall,
                              ),
                              const SizedBox(height: 12),
                              const Text(
                                '默认首页为 Bing。\n也可输入网址或关键词开始浏览。',
                                textAlign: TextAlign.center,
                              ),
                              const SizedBox(height: 16),
                              OutlinedButton.icon(
                                onPressed: _libraryOpen ? null : _showLibrary,
                                icon: const Icon(Icons.bookmarks_outlined),
                                label: const Text('收藏与历史'),
                              ),
                              const SizedBox(height: 12),
                              // 把三条安全边界直接写在引导页上，用户不用去别处问。
                              const Text(
                                '网页外部应用跳转已禁用；敏感权限拒绝。\n文件上传只由你选择已有文件。',
                                textAlign: TextAlign.center,
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  // 硬错误（加载失败、证书错误、初始化失败）整页覆盖，并提供重试。
                  if (_hardError != null && !_fullscreen)
                    ColoredBox(
                      color: Theme.of(context).colorScheme.surface,
                      child: _ErrorPanel(
                        message: _hardError!,
                        // 只有就绪后才能重试；重试就是把当前地址重新加载一次。
                        onRetry: _ready
                            ? () => _load(Uri.parse(_currentUrl))
                            : null,
                      ),
                    ),
                  // 网页视频全屏时，这里是网页交上来的播放控件。
                  ?_videoWidget,
                  // 屏蔽选择浮球：可拖动，避免挡住用户想点的区块。
                  // 不占满整条底边——整条横幅会盖住网页底部按钮，正是影响操作的原因。
                  if (_blockPicking) _blockPickerBall(),
                  // 全屏时保留一个小的退出按钮：否则用户只能靠返回键猜怎么退出。
                  if (_fullscreen)
                    Positioned(
                      top: 8,
                      right: 8,
                      child: SafeArea(
                        child: IconButton(
                          tooltip: '退出全屏',
                          onPressed: _exitFullscreen,
                          icon: const Icon(Icons.fullscreen_exit),
                          // 半透明黑底保证在任意网页配色下都看得清。
                          style: IconButton.styleFrom(
                            backgroundColor: Colors.black54,
                            foregroundColor: Colors.white,
                          ),
                        ),
                      ),
                    ),
                  // 初始化期间盖一个转圈，避免用户对着空白 WebView 干等。
                  if (!_ready && _initializing)
                    const Center(child: CircularProgressIndicator()),
                ],
              );
            },
          ),
        ),
      ],
    );
  }

  /// 页内查找条：输入框 + 命中计数 + 上下切换 + 关闭。
  ///
  /// 查找由原生 WebView 完成，关键词不注入网页 JS——
  /// 这样网站拿不到用户在找什么，也不会被页面脚本改写查找行为。
  Widget _findBar() => Padding(
    padding: const EdgeInsets.fromLTRB(8, 4, 4, 4),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Row(
          children: <Widget>[
            Expanded(
              child: TextField(
                controller: _find,
                focusNode: _findFocus,
                decoration: const InputDecoration(
                  hintText: '在当前页查找',
                  isDense: true,
                ),
                // 输入变化走防抖，避免每敲一个字就打一次原生查找。
                onChanged: _findChanged,
                // 回车立刻查一次，跳过防抖等待。
                onSubmitted: (String query) {
                  _findTimer?.cancel();
                  unawaited(_performFind(query, _findRequestId));
                },
              ),
            ),
            const SizedBox(width: 8),
            // 命中计数（如「3/12」）；还没结果时留空，不显示误导性的 0。
            Text(_findResult == null ? '' : findResultLabel(_findResult!)),
            IconButton(
              tooltip: '上一个匹配',
              // 没有任何命中时禁用翻页按钮，避免点了没反应。
              onPressed: (_findResult?.total ?? 0) > 0
                  ? () => _findMove(false)
                  : null,
              icon: const Icon(Icons.keyboard_arrow_up),
            ),
            IconButton(
              tooltip: '下一个匹配',
              onPressed: (_findResult?.total ?? 0) > 0
                  ? () => _findMove(true)
                  : null,
              icon: const Icon(Icons.keyboard_arrow_down),
            ),
            IconButton(
              tooltip: '关闭查找',
              onPressed: _closeFind,
              icon: const Icon(Icons.close),
            ),
          ],
        ),
        // 查找出错时把原因显示在查找条内，不弹全局提示打断输入。
        if (_findError != null)
          Text(
            _findError!,
            style: TextStyle(color: Theme.of(context).colorScheme.error),
          ),
      ],
    ),
  );

  /// 浏览菜单：收藏管理（含 js 脚本入口）、历史、文件夹，以及页内操作与屏蔽工具。
  ///
  /// 每一项的可用性都按当前状态判断：没有页面时不给查找/复制/外开，
  /// 选择模式进行中不给重复进入，没有规则时不给撤销。
  // 长文阅读：通用抽取 article/main/body，不按站点写专用规则。
  // 动态站点由 WebView 渲染后才有正文，仍走 body 兜底但不承诺完整。
  Future<void> _openReaderMode() async {
    // 只有当前页已就绪才抽取，避免对错误页或空白页执行脚本。
    if (!_ready || !_hasPage || _loading) return;
    // 抽取期间冻结重复请求，原网页导航状态不被多个结果交错覆盖。
    setState(() => _loading = true);
    try {
      // 脚本先取语义正文，再退到页面主体；纯文本回传，不加载额外资源。
      const String extractScript = '''
        (() => {
          const candidates = [document.querySelector("article"), document.querySelector("main"), document.body];
          // 优先语义正文节点，再回退主体，减少菜单等无关内容。
          for (const node of candidates) {
            // 网站可能没有这些节点，缺失时继续下一候选而非中断抽取。
            if (!node) continue;
            const text = (node.innerText || node.textContent || "").trim();
            // 过短候选多为标题或占位，继续寻找更完整的正文。
            if (text.length > 120) return text;
          }
          return (document.body && document.body.innerText || "").trim();
        })()
      ''';
      final Object? raw = await _controller.runJavaScriptReturningResult(
        extractScript,
      );
      // WebView 可能把字符串包成 JSON 字面量，先解一层再规整段落。
      String text = raw is String ? raw : raw?.toString() ?? '';
      if (text.length >= 2 && text.startsWith('"') && text.endsWith('"')) {
        // 解析失败时保留原文本，不让抽取结果整段丢失。
        try {
          final Object? decoded = jsonDecode(text);
          // 只接受解码后的字符串，其他JSON值仍保留原始可读文本。
          if (decoded is String) text = decoded;
        } catch (_) {
          // 非JSON的普通正文继续使用原字符串，不能因解码失败丢掉全文。
        }
      }
      // 标题与网址在打开阅读页前取一次，避免页面关闭后拿不到。
      final String title = (await _controller.getTitle()) ?? '';
      final String url = (await _controller.currentUrl()) ?? '';
      // 抽取和元数据等待后再次确认页面仍在，避免打开脱离原宿主的阅读页。
      if (!mounted) return;
      // 正文规整是纯函数，不在页面里改原始抽取文本。
      await showBrowserReaderMode(
        context,
        title: title,
        url: url,
        paragraphs: normalizeReaderParagraphs(text),
      );
    } catch (error) {
      // 抽取失败只提示，原网页保持原样，不自动切页或重载。
      if (mounted) _showMessage('长文抽取失败：$error');
    } finally {
      // 无论成功失败都恢复页面可操作状态。
      if (mounted) setState(() => _loading = false);
    }
  }

  // 离线库路由单独防重入，不借用网页加载状态，以免网页回调提前释放路由锁。
  bool _offlineLibraryOpen = false;

  /// 打开离线纯文本库；不要求当前网页加载成功，也不会重新请求文章网址。
  Future<void> _openOfflineLibrary() async {
    // 连点或后台路由不再压入第二个离线库。
    if (_offlineLibraryOpen || !mounted) return;
    // 路由打开前同步占锁，防止连点叠加多个离线库。
    setState(() => _offlineLibraryOpen = true);
    // 导航也纳入异常边界，退出子页后统一释放入口锁。
    try {
      await Navigator.of(context).push<void>(
        MaterialPageRoute<void>(builder: (_) => const BrowserOfflinePage()),
      );
    } // 子页未打开只给当前浏览页反馈，原网页保持可用。
    catch (error) {
      // 路由异常不影响当前 WebView，用户可再次打开。
      if (mounted) _showMessage('离线库未能打开：$error');
    } finally {
      // 返回网页后才释放路由锁，不依赖网页的导航回调。
      if (mounted) setState(() => _offlineLibraryOpen = false);
    }
  }

  // #region 浏览器增强工具（桌面版/无图/字号/暗色/倍速/源码/划词）
  /// 构建网页平台视图：开启 Hybrid Composition，让 WebView 原生画面直接参与 Android 硬件合成，
  /// 不经过 SurfaceTexture 纹理拷贝与 Flutter 光栅层二次重绘（对所有网站一致的通用渲染配置）。
  Widget _buildWebViewWidget() {
    final Object platform = _controller.platform;
    if (platform is AndroidWebViewController) {
      return WebViewWidget.fromPlatform(
        platform: AndroidWebViewWidget(
          AndroidWebViewWidgetCreationParams(
            controller: platform,
            displayWithHybridComposition: true,
          ),
        ),
      );
    }
    // 非 Android 平台没有该参数，退回默认构造。
    return WebViewWidget(controller: _controller);
  }

  /// 打开网页工具设置并保存；桌面版切换会重载当前页，其余样式立即重新注入。
  Future<void> _openTools() async {
    // 尚未初始化完成时没有可写的控制器，先不打开设置。
    if (!_ready) return;
    final BrowserToolSettings? next = await showBrowserToolsSheet(
      context,
      settings: _tools,
    );
    // 用户取消或页面已关闭时保持原设置。
    if (next == null || !mounted) return;
    final bool desktopChanged = next.desktopSite != _tools.desktopSite;
    final bool webglGuardChanged = next.webglGuard != _tools.webglGuard;
    try {
      // 持久化失败时保留原设置并提示用户重试
      await BrowserRepository.setToolSettings(next);
      // 把内置搜索选择同步回旧偏好键，保持旧版本的地址栏行为一致。
      await BrowserRepository.setSearchEngine(
        parseSearchEngine(next.searchEngineKey),
      );
    } catch (error) {
      // 保存失败不改变内存中的生效设置，提示用户稍后重试。
      if (mounted) _showMessage('保存网页工具设置失败：${_errorText(error)}');
      return;
    }
    // 写入期间页面可能已关闭，此时不再操作控制器。
    if (!mounted) return;
    // 已落库的新设置同步到内存，地址栏引擎与页面注入随即使用新值。
    setState(() {
      _tools = next;
      _engine = parseSearchEngine(next.searchEngineKey);
    });
    // 通用限耗开关变化时先替换 document_start 脚本，随后刷新当前页让主文档与 iframe 都按新配置启动。
    if (webglGuardChanged) {
      await _installUserScript();
      if (!mounted) return;
    }
    try {
      // UA 设置失败只影响桌面版，不阻断其他设置的生效
      await _controller.setUserAgent(
        next.desktopSite ? kDesktopUserAgent : null,
      );
    } catch (error) {
      // UA 设置失败只影响桌面版，提示用户而不回滚已保存的其他设置。
      if (mounted) _showMessage('桌面版标识设置失败：${_errorText(error)}');
    }
    // UA 或画布限耗开关变更只有重新加载才会作用到已打开的页面。
    if ((desktopChanged || webglGuardChanged) && _hasPage) {
      // 正在加载中时由原刷新/停止逻辑负责，避免叠加两次导航。
      if (!_loading) await _reloadOrStop();
      // 仅样式类设置变化时直接重新注入脚本，无需重新加载页面。
    } else {
      // 其余样式类设置直接对当前页面重新注入，无需重新加载。
      await _applyPageTools(_navigationId);
    }
    // 保存并应用完成后才给出成功提示。
    if (mounted) _showMessage('网页工具设置已保存');
  }

  /// 打开菜单显示设置并保存；只更新共享菜单过滤配置，不触发 UA、页面样式或网页重载。
  Future<void> _openMenuVisibility() async {
    if (!mounted) return;
    await MenuVisibilityStore.instance.ensureLoaded();
    if (!mounted) return;
    final List<String>? hidden = await showMenuVisibilitySheet(
      context,
      title: '上网菜单显示设置',
      options: _browserMenuVisibilityOptions,
      hiddenKeys: MenuVisibilityStore.instance.hiddenFor('browser').toList(),
    );
    // 用户取消时不做任何写入。
    if (hidden == null || !mounted) return;
    try {
      // 落库失败保留旧菜单显示配置并给出可读原因
      await MenuVisibilityStore.instance.saveScope('browser', hidden);
    } catch (error) {
      if (mounted) _showMessage('保存菜单显示设置失败：${_errorText(error)}');
      return;
    }
    if (!mounted) return;
    // 共享缓存已更新，触发本页重绘；其他标签下次打开菜单也会直接读取最新缓存。
    setState(() {});
    _showMessage('菜单显示设置已保存');
  }

  /// 把当前工具设置以脚本形式注入页面；只影响显示与视频播放速度，不改网页内容。
  Future<void> _applyPageTools(int navigation) async {
    // 导航已换代或页面没有有效网页时不注入，避免脚本落错页面。
    if (!mounted || navigation != _navigationId || !_ready || !_hasPage) {
      return;
    }
    try {
      // 个别站点禁止脚本时静默忽略，不影响原网页浏览
      await _controller.runJavaScript(buildBrowserToolsScript(_tools));
    } catch (_) {
      // 个别站点禁止脚本时只影响增强样式，保持原网页可浏览，不弹出错误。
    }
  }

  /// 把 JS 返回的字符串结果解码；WebView 可能给出 JSON 字面量形式。
  String _decodeJsText(Object? raw) {
    String text = raw is String ? raw : raw?.toString() ?? '';
    // 形如 "\"...\"" 的 JSON 字符串先解一层，失败则保留原文。
    if (text.length >= 2 && text.startsWith('"') && text.endsWith('"')) {
      try {
        // JSON 解析失败时保留原字符串，不丢源码内容
        final Object? decoded = jsonDecode(text);
        // 只接受解码后仍是字符串的值，其他 JSON 值保留原始文本。
        if (decoded is String) text = decoded;
      } catch (_) {
        // 非 JSON 的普通文本继续原样使用，不丢内容。
      }
    }
    return text;
  }

  /// 查看当前页面渲染后的 HTML 源码；不执行源码，只作只读文本展示。
  Future<void> _viewSource() async {
    // 页面未就绪或正在加载时没有完整 DOM 可取。
    if (!_ready || !_hasPage || _loading) return;
    try {
      // 脚本被拒绝或页面失效时只提示失败，不改动原网页
      final Object? raw = await _controller.runJavaScriptReturningResult(
        'document.documentElement.outerHTML',
      );
      // 读取期间页面可能已关闭或换页，不再打开过期源码。
      if (!mounted) return;
      final String source = _decodeJsText(raw);
      final String title = _title;
      final String url = _currentUrl;
      await Navigator.of(context).push<void>(
        MaterialPageRoute<void>(
          builder: (_) =>
              BrowserSourcePage(title: title, url: url, source: source),
        ),
      );
    } catch (error) {
      // 脚本被站点策略拒绝或页面已销毁时只提示，不改原网页。
      if (mounted) _showMessage('获取网页源码失败：${_errorText(error)}');
    }
  }

  /// JS 通道回调：收到选中文字后弹出搜索/复制/存笔记菜单。
  void _receiveSelectedText(String message) {
    // 标签不在前台、正在加载或已有菜单打开时不重复弹出。
    if (!mounted ||
        !_ready ||
        !_routeCurrent ||
        _loading ||
        _selectionSheetOpen) {
      return;
    }
    final String text = message.trim();
    // 空字符串或异常超长文本不进入菜单，避免拖慢界面。
    if (text.isEmpty || text.length > 5000) return;
    unawaited(_showSelectionActions(text));
  }

  /// 为选中的文字弹出底部菜单：搜索、复制或存入笔记，任一动作都不自动执行。
  Future<void> _showSelectionActions(String text) async {
    // 同一时间只允许一个划词菜单，避免消息密集时叠加多个弹层。
    if (_selectionSheetOpen) return;
    _selectionSheetOpen = true;
    try {
      // 菜单或动作失败时只提示，不改变网页或选中文字
      final String? action = await showModalBottomSheet<String>(
        context: context,
        builder: (BuildContext sheetContext) => SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.all(16),
                child: Text(
                  '“${text.length > 120 ? '${text.substring(0, 120)}…' : text}”',
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(sheetContext).textTheme.bodySmall,
                ),
              ),
              const Divider(height: 1),
              ListTile(
                leading: const Icon(Icons.search),
                title: Text(
                  '用 ${_tools.activeCustomEngine?.name ?? searchEngineLabel(_engine)} 搜索',
                ),
                onTap: () => Navigator.of(sheetContext).pop('search'),
              ),
              ListTile(
                leading: const Icon(Icons.copy),
                title: const Text('复制文字'),
                onTap: () => Navigator.of(sheetContext).pop('copy'),
              ),
              ListTile(
                leading: const Icon(Icons.note_add_outlined),
                title: const Text('存进笔记'),
                onTap: () => Navigator.of(sheetContext).pop('note'),
              ),
            ],
          ),
        ),
      );
      // 用户取消菜单或页面已关闭时不做任何动作。
      if (action == null || !mounted) return;
      // 选择「搜索」：按当前搜索引擎与自定义引擎打开搜索结果。
      if (action == 'search') {
        final Uri? uri = _searchUriFor(text);
        // 选中的自定义模板失效时回退内置引擎搜索。
        if (uri != null) await _load(uri);
        // 选择「复制」：把选中文字写入系统剪贴板。
      } else if (action == 'copy') {
        await Clipboard.setData(ClipboardData(text: text));
        // 异步写入期间页面可能已关闭，此时不再提示。
        if (mounted) _showMessage('已复制选中文字');
        // 选择「存进笔记」：调用笔记仓库新建一篇正文为选中文字的笔记。
      } else if (action == 'note') {
        await NotesRepository.create(text);
        // 写入期间页面可能已关闭，此时不再提示。
        if (mounted) _showMessage('已存为新笔记');
      }
    } catch (error) {
      // 复制、搜索或新建笔记失败时只提示，原网页与选中内容不受影响。
      if (mounted) _showMessage('划词操作失败：${_errorText(error)}');
    } finally {
      // 无论成功失败都释放菜单占用，允许下一次划词。
      _selectionSheetOpen = false;
    }
  }
  // #endregion

  // #region 网页分享、视频嗅探与取色
  /// 通过翻译代理打开当前网页的中文翻译页；只重写地址，不修改原网页或收藏历史。
  Future<void> _translatePage() async {
    // 页面未就绪或加载中没有稳定网址可翻译。
    if (!_ready || !_hasPage || _loading) return;
    final String? translated = buildBrowserTranslateUrl(_currentUrl);
    // 非 http/https 或带自定义端口的地址无法生成代理地址，明确提示原因。
    if (translated == null) {
      _showMessage('当前网址无法生成翻译地址（仅支持无自定义端口的 http/https 网页）');
      return;
    }
    _showMessage('正在通过翻译代理打开中文翻译页（需要能访问 Google 翻译服务）');
    await _load(Uri.parse(translated));
  }

  /// 抓取当前网页的长截图并让用户保存到本地。
  ///
  /// 抓取由原生分段滚动完成，采集完恢复原滚动位置；保存位置由系统文件选择器决定。
  Future<void> _longScreenshot() async {
    // 页面未就绪时没有可抓取的稳定内容。
    if (!_ready || !_hasPage || _loading) return;
    // 正在抓取时不重复发起。
    if (_capturing) return;
    final BrowserPlatformBridge? bridge = _platform;
    // 平台桥未连接时无法调用原生抓取。
    if (bridge == null) {
      _showMessage('网页平台桥尚未连接，无法长截图');
      return;
    }
    // 抓取期间不弹「请稍候」提示条：提示条盖在网页上，会被一起拍进长图；
    // 长页面需要逐段滚动，网页自己滚动就是进度提示。
    setState(() => _capturing = true);
    try {
      // 抓取或保存失败只提示原因，网页本身不受影响。
      final Uint8List png = await bridge.longScreenshot();
      // 抓取期间页面可能已关闭，此时不再弹保存框。
      if (!mounted) return;
      // 文件名用当前标题，去掉路径分隔符等非法字符。
      final String safeName = (_title.isEmpty ? '网页长截图' : _title)
          .replaceAll(RegExp(r'[\/:*?"<>|]'), '_')
          .trim();
      final Uri? saved = await FilePicker.saveFile(
        dialogTitle: '保存网页长截图',
        fileName: '${safeName.isEmpty ? '网页长截图' : safeName}.png',
        bytes: png,
        mimeType: 'image/png',
        type: FileType.custom,
        allowedExtensions: const <String>['png'],
      );
      // 用户取消保存不提示失败，只在真正保存后提示成功。
      if (mounted && saved != null) {
        _showMessage('长截图已保存');
      }
    } catch (error) {
      // 抓取或保存失败只提示原因，网页本身不受影响。
      if (mounted) _showMessage('网页长截图失败：${_errorText(error)}');
    } finally {
      // 无论成败都解除抓取标记，长截图入口恢复可用。
      if (mounted) setState(() => _capturing = false);
    }
  }

  /// 把当前网页标题与网址交给系统分享面板；只发起分享选择，不自动选择目标应用。
  Future<void> _sharePage() async {
    // 页面未完成加载或正在加载时没有稳定的标题与网址可分享。
    if (!_ready || !_hasPage || _loading) return;
    final BrowserPlatformBridge? bridge = _platform;
    // 原生分享通道尚未连接时提示，不假装已打开分享面板。
    if (bridge == null) {
      _showMessage('分享通道尚未就绪，请稍后重试');
      return;
    }
    final String url = _currentUrl;
    // 空白地址无法作为分享内容，直接返回。
    if (url.isEmpty) return;
    final String title = _title.trim();
    // 本地 HTML 只分享可读文件名说明，不把应用内部虚拟地址交给其他应用当网址。
    final String sharedTarget = isBrowserLocalHtmlUrl(url)
        ? '${_displayAddress(url)}（保存在设备上）'
        : url;
    try {
      // 分享失败只提示，不改当前网页或剪贴板
      final bool shared = await bridge.shareText(
        '${title.isEmpty ? '网页' : title}\n$sharedTarget',
      );
      // 异步调用期间页面可能已关闭，此时不再提示。
      if (mounted) {
        _showMessage(shared ? '已打开系统分享面板' : '当前无法打开系统分享面板');
      }
    } catch (error) {
      // 原生桥异常或没有可处理分享的应用时只提示，不影响继续浏览。
      if (mounted) _showMessage('分享失败：${_errorText(error)}');
    }
  }

  /// 嗅探当前页面已加载的视频地址并列出；用户点选「下载」后才进入原下载确认页。
  Future<void> _sniffVideos() async {
    // 页面没有完成加载时 DOM 与资源列表不完整，不做嗅探。
    if (!_ready || !_hasPage || _loading) return;
    try {
      // 站点 CSP 可能禁止注入脚本，只提示找不到而不影响网页
      final Object? raw = await _controller.runJavaScriptReturningResult(
        buildBrowserVideoSniffScript(),
      );
      // 读取期间页面可能已关闭，此时不再弹出列表。
      if (!mounted) return;
      final List<String> urls = parseBrowserVideoSniffResult(
        _decodeJsText(raw),
      );
      // 没有找到地址时给出明确提示，不弹出空列表。
      if (urls.isEmpty) {
        _showMessage('没有在当前页面找到可直接下载的视频地址（仅支持已加载的 http/https 视频）');
        return;
      }
      final String? chosen = await showModalBottomSheet<String>(
        context: context,
        isScrollControlled: true,
        builder: (BuildContext sheetContext) => SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              const Padding(
                padding: EdgeInsets.all(16),
                child: Text('找到的视频地址（点选后才进入下载确认）'),
              ),
              const Divider(height: 1),
              // 地址列表较长时滚动查看；每条只展示网址与下载入口。
              Flexible(
                child: ListView.separated(
                  shrinkWrap: true,
                  itemCount: urls.length,
                  separatorBuilder: (_, _) => const Divider(height: 1),
                  itemBuilder: (BuildContext itemContext, int index) =>
                      ListTile(
                        title: Text('视频 ${index + 1}'),
                        subtitle: Text(
                          urls[index],
                          maxLines: 3,
                          overflow: TextOverflow.ellipsis,
                        ),
                        trailing: const Icon(Icons.download_outlined),
                        onTap: () => Navigator.of(itemContext).pop(urls[index]),
                      ),
                ),
              ),
              const Padding(
                padding: EdgeInsets.all(12),
                child: Text(
                  '只列出当前页面 DOM 与已加载资源中的视频地址，不能发现加密或尚未加载的分片；下载仍由用户确认并遵守网站条款。',
                  style: TextStyle(fontSize: 12),
                ),
              ),
            ],
          ),
        ),
      );
      // 用户取消选择时不做任何下载或导航。
      if (chosen == null || !mounted) return;
      _downloadRequested(chosen);
    } catch (error) {
      // 脚本被拒绝或页面失效时只提示，不改原网页。
      if (mounted) _showMessage('视频地址嗅探失败：${_errorText(error)}');
    }
  }

  /// 开启网页取色：下一次点击页面元素只读取颜色并发回 MingYpColor 通道。
  Future<void> _startColorPick() async {
    // 页面未就绪时无法注入取色监听。
    if (!_ready || !_hasPage || _loading) return;
    try {
      // 站点禁用脚本时只提示失败，不改变网页
      await _controller.runJavaScript(buildBrowserColorPickScript());
      // 注入期间页面可能已关闭，此时不再更新状态或提示。
      if (!mounted) return;
      setState(() => _colorPicking = true); // 开启取色状态让菜单显示取色中
      _showMessage('请长按网页上的元素取色（约半秒）');
    } catch (error) {
      // 注入失败时复位取色状态，原网页仍可正常浏览。
      if (mounted) {
        setState(() => _colorPicking = false); // 注入失败则复位取色状态
        _showMessage('开启网页取色失败：${_errorText(error)}');
      }
    }
  }

  /// 接收取色脚本回传的 JSON：解析元素颜色并展示色块与十六进制值。
  void _receiveColorPick(String message) {
    // 标签不在前台或页面已销毁时丢弃回传，不弹无主面板。
    if (!mounted || !_routeCurrent) return;
    final BrowserPickedColor? picked;
    try {
      // JSON 解析失败时复位取色状态，不显示损坏数据
      final Object? decoded = jsonDecode(message);
      // 只有对象映射才可还原取色数据，异常消息直接忽略。
      if (decoded is! Map) return;
      picked = BrowserPickedColor.fromJson(<String, Object?>{
        for (final MapEntry<Object?, Object?> item
            in decoded.entries) // 逐项转为字符串键映射
          if (item.key is String) item.key as String: item.value, // 非字符串键忽略
      });
    } catch (_) {
      // 解析失败时复位取色状态，不显示损坏数据。
      if (mounted) setState(() => _colorPicking = false);
      return;
    }
    // 收到有效数据后复位状态，允许再次取色。
    setState(() => _colorPicking = false);
    unawaited(_showPickedColor(picked));
  }

  /// 把 #RRGGBB 或 #RRGGBBAA 十六进制文本解析为 Flutter 颜色；无效时返回 null。
  Color? _parseHexColor(String hex) {
    final String raw = hex.startsWith('#') ? hex.substring(1) : hex;
    // 只接受 6 位或 8 位十六进制，其它格式（如 transparent）没有色块。
    if (raw.length != 6 && raw.length != 8) return null;
    final int? value = int.tryParse(raw, radix: 16);
    // 非十六进制文本无法绘制色块，回落为不显示色块。
    if (value == null) return null;
    return Color(raw.length == 6 ? 0xFF000000 | value : value);
  }

  /// 展示用户取到的元素颜色：背景、文字、边框三行，每行可复制十六进制值。
  Future<void> _showPickedColor(
    BrowserPickedColor color,
  ) => showModalBottomSheet<void>(
    context: context,
    builder: (BuildContext sheetContext) {
      final ThemeData theme = Theme.of(sheetContext);

      /// 构建一行颜色：色块 + 中文名 + CSS 原值与十六进制 + 复制按钮。
      Widget row(String label, String css, String hex) {
        final Color? swatch = _parseHexColor(hex);
        return ListTile(
          leading: Container(
            width: 36,
            height: 36,
            decoration: BoxDecoration(
              color: swatch ?? Colors.transparent,
              border: Border.all(color: theme.colorScheme.outlineVariant),
              borderRadius: BorderRadius.circular(6),
            ),
          ),
          title: Text(label),
          subtitle: Text('$hex\n$css'),
          isThreeLine: true,
          trailing: IconButton(
            tooltip: '复制$label',
            icon: const Icon(Icons.copy, size: 20),
            onPressed: () async {
              await Clipboard.setData(
                ClipboardData(text: hex.isEmpty ? css : hex),
              );
              // 异步写入期间面板可能已关闭，此时只写剪贴板不提示。
              if (sheetContext.mounted) {
                ScaffoldMessenger.of(sheetContext).showSnackBar(
                  SnackBar(
                    content: Text('已复制$label ${hex.isEmpty ? css : hex}'),
                  ),
                );
              }
            },
          ),
        );
      }

      return SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.all(16),
                child: Text(
                  '取色结果 · <${color.tag.isEmpty ? '元素' : color.tag}>'
                  '${color.sample.isEmpty ? '' : '\n“${color.sample}”'}',
                  style: theme.textTheme.titleSmall,
                  maxLines: 4,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              const Divider(height: 1),
              row('背景色', color.background, color.backgroundHex),
              row('文字颜色', color.textColor, color.textHex),
              row('上边框颜色', color.border, color.borderHex),
              const Padding(
                padding: EdgeInsets.all(12),
                child: Text(
                  '颜色来自该元素渲染后的计算样式；透明元素的背景会显示为透明。只读取当前页面显示值，不修改网页，也不发起网络请求。',
                  style: TextStyle(fontSize: 12),
                ),
              ),
            ],
          ),
        ),
      );
    },
  );
  // #endregion

  // 浏览菜单只分派动作，抽取正文、屏蔽和收藏各自在独立方法中完成。
  Widget _menu() => PopupMenuButton<String>(
    tooltip: '浏览选项',
    onSelected: (String option) {
      switch (option) {
        // 新建标签只压入新路由，不复制当前WebView的历史或Cookie现场。
        case 'newTab':
          widget.onNewTab();
        // 最近关闭页从本地只读元数据恢复一个新标签。
        case 'closedTabs':
          widget.onClosedTabs();
        // 书签入口沿用独立管理路由，不改当前网页。
        case 'bookmarks':
          // 收藏管理里同时放着「自定义脚本」入口，所以菜单名标了 js 脚本。
          unawaited(_showLibrary());
        // 历史入口只切换管理页分区，避免把历史误作收藏。
        case 'history':
          // 仅打开本地历史页，不触发清理或网络请求。
          unawaited(_showLibrary(BrowserLibrarySection.history));
        // 文件夹入口直接定位分类，保留当前浏览会话。
        case 'folders':
          // 文件夹管理沿用收藏库路由。
          unawaited(_showLibrary(BrowserLibrarySection.folders));
        // 清单不发起下载，用户明确选择重新下载后仍要经过原确认页。
        case 'downloads':
          unawaited(_showDownloadHistory());
        // 网页查找继续交WebView处理，和纯文本离线查找各有范围。
        case 'find':
          // 查找只作用于当前网页。
          _openFind();
        // 仅用户主动选择才改系统剪贴板，复制当前网址。
        case 'copy':
          // 复制仅在用户选择后写剪贴板。
          unawaited(_copyLink());
        // 系统浏览器跳转沿用原有外部打开确认边界。
        case 'external':
          // 外部打开保持原有显式用户动作边界。
          unawaited(_openSystemBrowser());
        // 横屏全屏只改变当前显示，不保存新的网页会话。
        case 'fullscreen':
          // 横屏全屏锁定横屏方向，沿用原横屏游戏/视频场景。
          unawaited(_enterFullscreen(landscape: true));
        // 全屏模式保持当前方向不强制旋转，专为竖屏 HTML 小游戏与普通网页全屏准备。
        case 'pureFullscreen':
          // 传 landscape:false 进入不强制旋转的沉浸全屏。
          unawaited(_enterFullscreen(landscape: false));
        // 元素选择器仍走原页面规则，离线文本不执行此动作。
        case 'blockPick':
          // 点选屏蔽沿用独立的选择状态机。
          unawaited(_startBlockPicking());
        // 撤销只移除最后屏蔽规则，不清空整个屏蔽库。
        case 'blockUndo':
          // 撤销只退一步，比一次清空更安全。
          unawaited(_undoLastBlockRule());
        // 屏蔽规则独立管理，避免菜单直接改写网页设置。
        case 'blockRules':
          // 规则仓库：按站点查看、勾选导出、导入与删除都在那一页。
          unawaited(_openBlockRules());
        // 正文抽取使用当前网页快照，交给纯文本阅读页展示。
        case 'reader':
          // 长文只抽取本页已呈现文本。
          unawaited(_openReaderMode());
        // 离线入口只读已保存文本，不触发原站网络请求。
        case 'offline':
          // 离线入口始终来自本地存储，不依赖当前站点状态。
          unawaited(_openOfflineLibrary());
        // 网页工具：桌面版、无图、字号、强制暗色、视频倍速与搜索引擎设置。
        case 'tools':
          // 设置只在此入口打开，关闭菜单后由弹窗决定是否保存。
          unawaited(_openTools());
        // 菜单显示设置：固定入口不受隐藏配置影响，保证用户随时能改回。
        case 'menuVisibility':
          unawaited(_openMenuVisibility());
        // 查看源码：读取当前渲染后的 DOM 文本，只读展示。
        case 'source':
          // 源码读取要求页面已加载完成。
          unawaited(_viewSource());
        // 系统分享：只把当前标题与网址交给系统选择器，不自动选目标应用。
        case 'share':
          // 分享失败只提示，不影响当前网页与剪贴板。
          unawaited(_sharePage());
        // 网页长截图：抓整页长图并交给系统保存，不改动网页内容。
        case 'longScreenshot':
          unawaited(_longScreenshot());
        // 视频嗅探：列出本页已加载的视频地址，用户点选下载后才进入原确认页。
        case 'videos':
          // 嗅探本身不发起下载，也不读取登录态。
          unawaited(_sniffVideos());
        // 网页取色：开启一次性元素点选，取到颜色后展示色块与十六进制值。
        case 'colorPick':
          // 取色只读计算样式，不修改网页。
          unawaited(_startColorPick());
        // 网页翻译：重写为 Google 翻译代理地址，在同一标签加载中文翻译页。
        case 'translate':
          // 翻译只读当前网址，不修改原网页、历史记录或收藏。
          unawaited(_translatePage());
      }
    },
    itemBuilder: (_) => _buildMenuItems(),
  );

  /// 按用户保存的隐藏清单过滤菜单，并只在非空分组之间补分隔线，末尾固定保留显示设置入口。
  List<PopupMenuEntry<String>> _buildMenuItems() {
    // 共享内存缓存每次打开菜单实时读取，多标签间无需重建页面即可同步。
    final Set<String> hidden = MenuVisibilityStore.instance.hiddenFor(
      'browser',
    );
    // 原菜单的五个视觉分组；空分组不输出，避免出现连续或首尾多余分隔线。
    final List<List<PopupMenuItem<String>>>
    groups = <List<PopupMenuItem<String>>>[
      <PopupMenuItem<String>>[
        PopupMenuItem<String>(
          value: 'newTab',
          enabled: !widget.workspaceBusy,
          child: const Text('新建标签'),
        ),
        PopupMenuItem<String>(
          value: 'closedTabs',
          enabled: !widget.workspaceBusy,
          child: const Text('最近关闭页'),
        ),
      ],
      <PopupMenuItem<String>>[
        // 菜单名直接标出这里含自定义脚本入口，用户不用再猜脚本在哪。
        const PopupMenuItem<String>(value: 'bookmarks', child: Text('收藏-js脚本')),
        const PopupMenuItem<String>(value: 'history', child: Text('历史记录')),
        const PopupMenuItem<String>(value: 'folders', child: Text('文件夹')),
        const PopupMenuItem<String>(value: 'downloads', child: Text('下载清单')),
      ],
      <PopupMenuItem<String>>[
        PopupMenuItem<String>(
          value: 'find',
          enabled: _ready && _hasPage && !_loading,
          child: const Text('页内查找'),
        ),
        PopupMenuItem<String>(
          value: 'copy',
          enabled: _hasPage,
          child: const Text('复制当前链接'),
        ),
        PopupMenuItem<String>(
          value: 'external',
          enabled: _ready && _hasPage,
          child: const Text('手动用系统浏览器打开'),
        ),
        PopupMenuItem<String>(
          value: 'fullscreen',
          enabled: _ready && _hasPage,
          child: const Text('整页横屏全屏'),
        ),
        // 全屏模式：不转横屏、隐藏顶底栏与系统栏，右上角留小按钮退出。
        PopupMenuItem<String>(
          value: 'pureFullscreen',
          enabled: _ready && _hasPage,
          child: const Text('全屏模式'),
        ),
        // 长文阅读只抽取当前页的静态正文，不改原网页与脚本规则。
        PopupMenuItem<String>(
          value: 'reader',
          enabled: _ready && _hasPage && !_loading,
          child: const Text('长文阅读模式'),
        ),
        PopupMenuItem<String>(
          value: 'offline',
          enabled: !_offlineLibraryOpen,
          child: const Text('离线长文'),
        ),
      ],
      <PopupMenuItem<String>>[
        // 增强工具：桌面版、无图、字号、暗色、倍速与搜索引擎统一在一个设置面板。
        PopupMenuItem<String>(
          value: 'tools',
          enabled: _ready,
          child: const Text('网页工具与搜索引擎…'),
        ),
        // 查看渲染后的页面源码，只读、不执行源码。
        PopupMenuItem<String>(
          value: 'source',
          enabled: _ready && _hasPage && !_loading,
          child: const Text('查看网页源码'),
        ),
        // 网页其他动作：系统分享、视频地址嗅探、取色，都要求页面已加载完成。
        PopupMenuItem<String>(
          value: 'share',
          enabled: _ready && _hasPage && !_loading,
          child: const Text('分享到其他 App'),
        ),
        PopupMenuItem<String>(
          value: 'longScreenshot',
          enabled: _ready && _hasPage && !_loading,
          child: const Text('网页长截图：整页存成一张长图'),
        ),
        PopupMenuItem<String>(
          value: 'videos',
          enabled: _ready && _hasPage && !_loading,
          child: const Text('视频嗅探：找本页视频地址'),
        ),
        PopupMenuItem<String>(
          value: 'colorPick',
          enabled: _ready && _hasPage && !_loading,
          child: Text(_colorPicking ? '网页取色中…（请长按页面元素）' : '网页取色：长按页面元素'),
        ),
        PopupMenuItem<String>(
          value: 'translate',
          enabled: _ready && _hasPage && !_loading,
          child: const Text('网页翻译（中文，Google 翻译代理）'),
        ),
      ],
      <PopupMenuItem<String>>[
        // 屏蔽 = 隐藏广告区块，不是拦截请求；文案写给不看「元素」的人。
        PopupMenuItem<String>(
          value: 'blockPick',
          // 选择模式进行中时，退出由下方常驻按钮负责，菜单项本身不可重复进入。
          enabled: _ready && _hasPage && !_loading && !_blockPicking,
          child: const Text('屏蔽广告：点选要隐藏的区块'),
        ),
        PopupMenuItem<String>(
          value: 'blockUndo',
          enabled: _ready && _hasPage && _blockSelectors.isNotEmpty,
          child: Text(
            _blockSelectors.isEmpty
                ? '本站暂无屏蔽规则'
                : '撤销上一条屏蔽（本站还剩 ${_blockSelectors.length} 条）',
          ),
        ),
        // 规则仓库：按站点查看、勾选导出、导入合并、单站删除都在里面。
        const PopupMenuItem<String>(
          value: 'blockRules',
          child: Text('屏蔽规则仓库（查看/导入/导出）'),
        ),
      ],
    ];
    final List<PopupMenuEntry<String>> entries = <PopupMenuEntry<String>>[];
    // 逐组剔除隐藏项，仅把仍有可见项的分组拼入菜单并在组间加分隔线。
    for (final List<PopupMenuItem<String>> group in groups) {
      final List<PopupMenuItem<String>> visible = <PopupMenuItem<String>>[
        for (final PopupMenuItem<String> item in group)
          if (!hidden.contains(item.value)) item,
      ];
      if (visible.isEmpty) continue;
      if (entries.isNotEmpty) entries.add(const PopupMenuDivider());
      entries.addAll(visible);
    }
    // 固定设置入口始终位于末尾，即使用户隐藏了全部 22 个功能项也不会把自己锁在外面。
    if (entries.isNotEmpty) entries.add(const PopupMenuDivider());
    entries.add(
      const PopupMenuItem<String>(
        value: 'menuVisibility',
        child: Text('菜单显示设置…'),
      ),
    );
    return entries;
  }

  /// 统一的浏览器内提示：短、小字号，可选带「复制链接」动作。
  ///
  /// 为什么固定 1.5 秒：提示只是即时反馈，浏览器里操作频繁，
  /// 默认 4 秒会一直挡住网页内容；带网址时小字号避免撑成两行。
  /// 只有当前路由可见时才提示，避免在别的工具页上弹出无主提示。
  void _showMessage(String message, {String? copyUrl}) {
    if (!_routeCurrent) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        // 提示只作即时反馈，1.5 秒足够读完一句短话；默认 4 秒会挡视线。
        duration: const Duration(milliseconds: 1500),
        // 浏览器提示常带网址，显式给小字号，避免长地址把提示条撑成两行。
        content: Text(message, style: const TextStyle(fontSize: 12)),
        // 被拦下的跳转、下载请求等带网址的提示，顺手给一个复制入口。
        action: copyUrl == null
            ? null
            : SnackBarAction(
                label: '复制链接',
                onPressed: () {
                  if (mounted) unawaited(_copyLink(copyUrl));
                },
              ),
      ),
    );
  }
  // #endregion
}

// #region 文件类型提示与错误外观
/// 网页 accept 提示换算后的结果：要么放开任意文件，要么限定一组扩展名。
///
/// HTML 的 accept 只是「建议」，不是强制约束；这里尽力把它换算成
/// 系统选择器的过滤条件，但不会假装已经 100% 限制了用户能选什么。
class _FileFilter {
  /// 构造：type 决定系统选择器的模式，extensions 是限定使用的扩展名列表。
  const _FileFilter(this.type, this.extensions);

  /// 交给 file_picker 的选择模式（any / custom）。
  final FileType type;

  /// custom 模式下的扩展名白名单；any 模式为 null。
  final List<String>? extensions;
}

/// 把网页给的 MIME/扩展名列表换算成系统文件选择器的过滤条件。
///
/// 取舍：遇到任何一个不认识的类型就整体放开为「任意文件」。
/// 宁可让用户能选到，也不要因为一条冷门 MIME 就把正常上传卡死。
_FileFilter _fileFilter(List<String> acceptTypes) {
  // 常见 MIME 到扩展名的映射；只用于把类型换成更可靠的后缀过滤。
  const Map<String, List<String>> known = <String, List<String>>{
    'image/jpeg': <String>['jpg', 'jpeg'],
    'image/png': <String>['png'],
    'image/gif': <String>['gif'],
    'image/webp': <String>['webp'],
    'image/*': <String>[
      'jpg',
      'jpeg',
      'png',
      'gif',
      'webp',
      'bmp',
      'heic',
      'heif',
    ],
    'video/*': <String>['mp4', 'mkv', 'mov', 'webm', 'avi', '3gp'],
    'audio/*': <String>['mp3', 'wav', 'aac', 'm4a', 'ogg', 'flac'],
    'application/pdf': <String>['pdf'],
    'text/plain': <String>['txt'],
    'application/zip': <String>['zip'],
    'application/msword': <String>['doc'],
    'application/vnd.openxmlformats-officedocument.wordprocessingml.document':
        <String>['docx'],
    'application/vnd.ms-excel': <String>['xls'],
    'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet':
        <String>['xlsx'],
  };
  final Set<String> extensions = <String>{};
  // 网页没给 accept，或给了通配，就直接放开任意文件。
  if (acceptTypes.isEmpty) return const _FileFilter(FileType.any, null);
  for (final String raw in acceptTypes) {
    final String type = raw.trim().toLowerCase();
    // 空项与 */* 都表示不限制。
    if (type.isEmpty || type == '*/*') {
      return const _FileFilter(FileType.any, null);
    }
    if (type.startsWith('.') && RegExp(r'^\.[a-z0-9]+$').hasMatch(type)) {
      // 网页直接给了 .ext 形式，取后缀即可。
      extensions.add(type.substring(1));
    } else if (known.containsKey(type)) {
      // 已知 MIME：展开成它可能对应的全部常见后缀。
      extensions.addAll(known[type]!);
    } else {
      // 未知类型不冒险：放开为任意文件，保证上传不会因为过滤过严而失败。
      return const _FileFilter(FileType.any, null);
    }
  }
  // 一条都没解析出来时同样放开，避免生成一个空白名单让用户什么都选不到。
  return extensions.isEmpty
      ? const _FileFilter(FileType.any, null)
      : _FileFilter(FileType.custom, extensions.toList());
}

/// 把异常转成用户能读的一句话。
///
/// 平台/数据库错误只展示可读原因，不要求用户根据英文异常包装去猜该怎么办；
/// 这里顺手剥掉 Dart 常见的异常前缀，避免提示里出现 "Exception:" 之类的噪音。
String _errorText(Object error) => error is PlatformException
    ? error.message ?? '平台暂时不可用'
    : error.toString().replaceFirst(
        RegExp(r'^(Exception|Bad state|Invalid argument\(s\)):\s*'),
        '',
      );

/// 整页错误面板：图标 + 原因 + 重试按钮。
///
/// 用于初始化失败与整页加载失败；重试为 null 时按钮自动禁用
/// （例如初始化仍在进行中，不能并发再来一次）。
class _ErrorPanel extends StatelessWidget {
  /// 构造：message 是要展示的原因，onRetry 为空表示当前不能重试。
  const _ErrorPanel({required this.message, required this.onRetry});

  /// 面向用户的错误说明（已经是可读文本，不再二次翻译）。
  final String message;

  /// 重试回调；为 null 时按钮禁用。
  final VoidCallback? onRetry;

  /// 错误面板布局：居中的图标 + 可滚动的原因文本 + 重试按钮。
  ///
  /// 用 SingleChildScrollView 包住：错误原因可能很长（含网址或原生错误串），
  /// 小屏上不滚动就会被裁掉，用户看不到完整原因。
  @override
  Widget build(BuildContext context) => Center(
    child: SingleChildScrollView(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Icon(
            Icons.error_outline,
            size: 44,
            color: Theme.of(context).colorScheme.error,
          ),
          const SizedBox(height: 16),
          Text(message, textAlign: TextAlign.center),
          const SizedBox(height: 16),
          FilledButton.icon(
            onPressed: onRetry,
            icon: const Icon(Icons.refresh),
            label: const Text('重试'),
          ),
        ],
      ),
    ),
  );
}
// #endregion
