// ─────────────────────────────────────────────────────────────
// 文件：lib/features/browser/browser_platform_bridge.dart
// 职责：浏览器主 WebView 的薄平台通道，连接原生查找、下载提示、手动浏览器外开与本地 HTML 加载。
// 对外入口：BrowserPlatformBridge；仅由浏览器外壳持有，不读取数据库或其它功能。
// 取舍：原生查找不会把关键词注入网站 JS；视图 ID＋会话号隔离异步回调，
//       通道按实例分发，旧页面销毁不拆掉新的页面。下载只提示，不写文件。
// ─────────────────────────────────────────────────────────────

import 'dart:typed_data';

import 'package:flutter/services.dart';

import 'browser_domain.dart';

// #region 原生桥与回调路由
/// 一个 WebView 的平台连接，生命周期随浏览器页面，不承担页面或账务业务。
class BrowserPlatformBridge {
  /// 原生实例标识来自 AndroidWebViewController 的公开接口，避免查找或反射视图树。
  BrowserPlatformBridge({
    required this.viewId,
    required this.onFindResult,
    required this.onDownloadRequested,
  }) : _session = ++_nextSession {
    if (!_handlerInstalled) {
      _channel.setMethodCallHandler(_routeMessage);
      _handlerInstalled = true;
    }
  }

  /// 目标 WebView 标识，不能用其它功能的 FlutterEngine 或平台视图。
  final int viewId;

  /// 只把查找结果交给 UI，调用方负责按 requestId 丢弃过期结果。
  final void Function(BrowserFindResult result) onFindResult;

  /// 只告知页面请求下载，让外壳提供手动选项，不自动保存或打开应用。
  final void Function(String url) onDownloadRequested;

  // 一个主引擎共享通道，回调通过视图标识与会话分发到正确的持有者。
  static const MethodChannel _channel = MethodChannel(
    'com.love.mingyp/browser_platform',
  );
  static final Map<int, BrowserPlatformBridge> _instances =
      <int, BrowserPlatformBridge>{};
  static bool _handlerInstalled = false;
  static int _nextSession = 0;
  final int _session;
  bool _attached = false;
  bool _disposed = false;

  /// 在 WebView 已创建、导航代理已设置后连接，避免插件默认下载回调覆盖本连接。
  Future<void> attach() async {
    if (_disposed || _attached) return;
    _instances[viewId] = this;
    try {
      await _channel.invokeMethod<void>('attach', _identity);
      if (_disposed) {
        await _channel.invokeMethod<void>('detach', _identity);
      } else {
        _attached = true;
      }
    } catch (_) {
      if (identical(_instances[viewId], this)) _instances.remove(viewId);
      rethrow;
    }
  }

  // 标识由桥统一加入，调用方不能误把查找命令发给另一个实例。
  Map<String, Object?> get _identity => <String, Object?>{
    'id': viewId,
    'session': _session,
  };

  /// 调用原生前的统一前置检查：连接已建立且未被释放。
  ///
  /// 每个桥方法开头都调它，避免向一个已经 detach 的视图发命令，
  /// 让失败原因停在「连接未就绪」这一句，而不是原生侧报出难以理解的错误。
  void _requireAttached() {
    if (_disposed || !_attached) throw StateError('网页平台连接尚未就绪。');
  }

  /// 原生搜索当前页面，requestId 只作为 UI 的异步结果代数，不传入网站。
  Future<void> find(String query, {required int requestId}) async {
    _requireAttached();
    await _channel.invokeMethod<void>('find', <String, Object?>{
      ..._identity,
      'requestId': requestId,
      'query': query,
    });
  }

  /// 在已有结果中前后定位；原生回调仍携带当前搜索的 requestId。
  Future<void> findNext({required bool forward}) async {
    _requireAttached();
    await _channel.invokeMethod<void>('findNext', <String, Object?>{
      ..._identity,
      'forward': forward,
    });
  }

  /// 通用控制器没有停止 API，调用指定 WebView 的原生停止，不影响其它页面。
  Future<void> stopLoading() async {
    _requireAttached();
    await _channel.invokeMethod<void>('stopLoading', _identity);
  }

  /// 将收藏的本地 HTML 写入当前标签的 WebView，并把虚拟地址同时作为地址与历史记录。
  Future<void> loadLocalHtml({
    required String baseUrl,
    required String html,
  }) async {
    _requireAttached();
    await _channel.invokeMethod<void>('loadLocalHtml', <String, Object?>{
      ..._identity,
      'baseUrl': baseUrl,
      'html': html,
    });
  }

  /// 只暂停或恢复本标签WebView，不调用会影响其他标签的全局pauseTimers。
  Future<void> setTabActive(bool active) async {
    // 初始化尚未连桥或已销毁时由完成初始化/销毁流程负责最终状态。
    if (_disposed || !_attached) return;
    await _channel.invokeMethod<void>('tabActive', {
      ..._identity,
      'active': active,
    });
  }

  /// 只读取当前 WebView 的后退/前进目标，让外壳把同文档锚点与新页面分开。
  Future<String?> historyTarget({required bool forward}) async {
    _requireAttached();
    return _channel.invokeMethod<String>('historyTarget', <String, Object?>{
      ..._identity,
      'forward': forward,
    });
  }

  /// 关闭查找或导航时清除自己的高亮，不清页面缓存、cookie 或历史。
  Future<void> clearFind() async {
    if (_disposed || !_attached) return;
    await _channel.invokeMethod<void>('clearFind', _identity);
  }

  /// 注入「文档开始执行前」的脚本；传空串表示移除。
  /// 用于抢占 closed shadow root 的创建时机——运行后再注入就进不去它的影子树了。
  Future<void> setDocumentScript(String script) async {
    if (_disposed || !_attached) return;
    await _channel.invokeMethod<void>('setDocumentScript', <String, Object?>{
      ..._identity,
      'script': script,
    });
  }

  /// 新 Android 仍用 WindowInsets 真正隐藏/恢复系统栏，Dart 负责全屏布局与方向。
  Future<void> setSystemFullscreen(bool enabled) async {
    if (_disposed || !_attached) return;
    await _channel.invokeMethod<void>('systemFullscreen', <String, Object?>{
      ..._identity,
      'enabled': enabled,
    });
  }

  /// 仅供用户手动点击；原生只接受 HTTP(s) 并仅选通用系统浏览器。
  Future<void> openSystemBrowser(String url) async {
    _requireAttached();
    await _channel.invokeMethod<bool>('openSystemBrowser', <String, Object?>{
      ..._identity,
      'url': url,
    });
  }

  /// 把当前网页标题与网址交给系统分享面板；返回是否成功发出分享请求。
  Future<bool> shareText(String text) async {
    // 实例已销毁或未连接时不能借用旧通道，直接返回未分享。
    if (_disposed || !_attached) return false;
    final bool? shared = await _channel.invokeMethod<bool>(
      'shareText',
      <String, Object?>{..._identity, 'text': text},
    );
    return shared ?? false;
  }

  /// 抓取当前网页的长截图（PNG 字节）；失败时抛出带中文原因的异常。
  ///
  /// 抓取由原生分段滚动完成，采集完恢复原滚动位置；这里只负责发起与取回结果。
  Future<Uint8List> longScreenshot() async {
    _requireAttached();
    final Uint8List? png = await _channel.invokeMethod<Uint8List>(
      'longScreenshot',
      <String, Object?>{..._identity},
    );
    // 拿不到图片字节时明确报错，不用空结果冒充成功。
    if (png == null || png.isEmpty) {
      throw StateError('长截图没有返回图片内容');
    }
    return png;
  }

  /// 页面离开时撤销本实例；迟到的旧 detach 由原生会话号保护，不影响新实例。
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    if (identical(_instances[viewId], this)) _instances.remove(viewId);
    if (_attached) {
      _attached = false;
      await _channel.invokeMethod<void>('detach', _identity);
    }
  }

  // 原生消息不直接调用导航/授权，只路由结果；错误或过期标识不触碰任何 UI。
  static Future<void> _routeMessage(MethodCall call) async {
    final Object? raw = call.arguments;
    if (raw is! Map) return;
    final int? id = (raw['id'] as num?)?.toInt();
    final int? session = (raw['session'] as num?)?.toInt();
    final BrowserPlatformBridge? instance = _instances[id];
    if (instance == null ||
        instance._disposed ||
        session != instance._session) {
      return;
    }
    switch (call.method) {
      case 'findResult':
        instance.onFindResult(
          BrowserFindResult(
            requestId: (raw['requestId'] as num?)?.toInt() ?? -1,
            activeIndex: (raw['activeIndex'] as num?)?.toInt() ?? 0,
            total: (raw['total'] as num?)?.toInt() ?? 0,
            done: raw['done'] == true,
          ),
        );
      case 'downloadRequested':
        instance.onDownloadRequested(
          raw['url'] is String ? raw['url'] as String : '',
        );
      default:
        return;
    }
  }
}
// #endregion
