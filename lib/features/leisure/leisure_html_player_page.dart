// ─────────────────────────────────────────────────────────────
// 文件：lib/features/leisure/leisure_html_player_page.dart
// 职责：HTML 小游戏运行页——启动该游戏专属的固定端口本地回环服务，取得稳定
//       `http://127.0.0.1:<port>/index.html` 地址后，交给上网现成的 BrowserTabPage 渲染，
//       并在文档开始前注入 window.MingypLan 局域网桥（仅本页生效，不污染普通上网页）。
// 对外入口：LeisureHtmlPlayerPage（传入 LeisureHtmlGame）。
// 取舍：用固定回环 origin 加载，让 HTML 游戏的 localStorage / IndexedDB 存档按标准来源
//       由 WebView 原生持久化；本页不读写上网的标签组会话与最近关闭记录。
//       右上角上网菜单里可直接选新增的「全屏模式」（不强制转横屏）或「整页横屏全屏」。
//       退出本游戏页时自动离开/解散当前局域网房间并关闭房间端口。
// ─────────────────────────────────────────────────────────────

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../browser/browser_page.dart' show BrowserTabPage, BrowserTabState;
import '../browser/browser_tabs_page.dart' show BrowserPage;
import 'lan/lan_bridge.dart';
import 'lan/lan_panel.dart';
import 'leisure_domain.dart';
import 'leisure_game_server.dart';
import 'leisure_store.dart';

/// 休闲 HTML 游戏单页运行页；内部嵌入上网工具的单标签浏览器组件。
class LeisureHtmlPlayerPage extends StatefulWidget {
  /// 构造：传入已经从 LeisureHtmlStore 读出的 HTML 游戏索引。
  const LeisureHtmlPlayerPage({super.key, required this.game});

  /// 要游玩的 HTML 游戏索引（含固定本地端口与私有目录令牌）。
  final LeisureHtmlGame game;

  /// 创建页面状态。
  @override
  State<LeisureHtmlPlayerPage> createState() => _LeisureHtmlPlayerPageState();
}

class _LeisureHtmlPlayerPageState extends State<LeisureHtmlPlayerPage> {
  final GlobalKey<BrowserTabState> _tabKey = GlobalKey<BrowserTabState>();
  late final MingypLanBridge _lanBridge;

  // 本地服务就绪后的游戏入口 URL；就绪前显示短暂加载圈。
  Uri? _gameUri;
  String? _initError;

  // 关闭互斥标记，防止返回手势与关闭按钮连点触发重复释放。
  bool _closing = false;

  // 联机面板打开标记：游戏页退出前若面板还开着，先关掉根路由上的底部弹窗。
  bool _panelOpen = false;
  NavigatorState? _rootNavigator;

  // 这款游戏绑定的自定义联机端口（0 表示未绑定，建房走全局默认 7521）。
  int _customLanPort = 0;

  /// 页面创建即启动专属本地回环服务，并初始化本页专属的局域网桥。
  @override
  void initState() {
    super.initState();
    _lanBridge = MingypLanBridge(onOpenPanel: _openLanPanel);
    unawaited(_loadLanPort());
    unawaited(_startServer());
  }

  /// 读取这款游戏在列表里设置的固定联机端口并交给桥；失败按未绑定处理不影响单机。
  Future<void> _loadLanPort() async {
    try {
      final int port = await LeisureStore.readHtmlLanPort(widget.game.id);
      if (!mounted) return;
      _customLanPort = port;
      _lanBridge.preferredLanPort = port != 0 ? port : null;
    } catch (_) {}
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _rootNavigator ??= Navigator.of(context, rootNavigator: true);
  }

  /// 页面销毁时解绑桥并离开房间，同时释放本地游戏服务引用。
  @override
  void dispose() {
    if (_panelOpen) {
      _panelOpen = false;
      final NavigatorState? nav = _rootNavigator;
      nav?.pop();
    }
    unawaited(_lanBridge.dispose());
    unawaited(LeisureGameServers.release(widget.game.id));
    super.dispose();
  }

  /// 异步取得专属本地 URL 并触发首次渲染；失败给出重试入口。
  Future<void> _startServer() async {
    try {
      final Uri uri = await LeisureGameServers.acquire(widget.game);
      if (!mounted) {
        // 启动完成时页面已退出则补一次释放，避免端口引用泄漏。
        await LeisureGameServers.release(widget.game.id);
        return;
      }
      setState(() {
        _gameUri = uri;
        _initError = null;
      });
    } catch (error) {
      // 端口绑定或文件目录异常展示明确原因，不抛红屏。
      if (mounted) setState(() => _initError = '本地游戏服务启动失败：$error');
    }
  }

  /// 响应 HTML 里 `MingypLan.openPanel()`：弹出原生联机面板，关闭后 Future 完成。
  Future<void> _openLanPanel() async {
    if (!mounted) return;
    _panelOpen = true;
    try {
      await LanRoomPanel.show(
        context,
        initialPort: _customLanPort != 0 ? _customLanPort : null,
      );
    } finally {
      _panelOpen = false;
    }
  }

  /// 结束当前游戏并返回休闲列表：先停网页加载与媒体，再弹出本路由。
  Future<void> _exitGame() async {
    if (_closing || !mounted) return;
    setState(() => _closing = true);
    try {
      // 退出前暂停媒体并停止加载，沿用上网关闭标签的清理方式。
      await _tabKey.currentState?.releaseForClose();
    } catch (_) {
      // 即使停止加载异常也不能把用户困在游戏页；BrowserTabPage.dispose 仍会释放原生桥。
    }
    if (mounted) Navigator.of(context).pop();
  }

  /// 打开完整的「上网」工作区处理新建标签、标签列表或最近关闭等浏览器级操作。
  Future<void> _openFullBrowser() async {
    if (!mounted) return;
    await Navigator.of(
      context,
    ).push<void>(MaterialPageRoute<void>(builder: (_) => const BrowserPage()));
  }

  /// 构建页面：本地端口服务未就绪时短暂转圈；就绪后直接用上网 BrowserTabPage 加载固定 http 地址。
  @override
  Widget build(BuildContext context) {
    final Uri? uri = _gameUri;
    if (uri == null) {
      return Scaffold(
        appBar: AppBar(title: Text(widget.game.title)),
        body: Center(
          child: _initError == null
              ? const CircularProgressIndicator()
              : Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Text(_initError!, textAlign: TextAlign.center),
                      const SizedBox(height: 12),
                      FilledButton(
                        onPressed: () {
                          setState(() => _initError = null);
                          unawaited(_startServer());
                        },
                        child: const Text('重试'),
                      ),
                    ],
                  ),
                ),
        ),
      );
    }
    return BrowserTabPage(
      key: _tabKey,
      initialUrl: uri.toString(),
      active: true,
      tabCount: 1,
      workspaceBusy: _closing,
      onNewTab: () => unawaited(_openFullBrowser()),
      onShowTabs: () => unawaited(_openFullBrowser()),
      onClosedTabs: () => unawaited(_openFullBrowser()),
      onCloseWorkspace: _exitGame,
      onTabBack: _exitGame,
      // 单页游戏模式不管理标签元数据，地址变化由 BrowserTabPage 自身处理。
      onInfoChanged: (String url, String title) {},
      // 局域网桥：只在休闲游戏页注册，文档开始前先于游戏脚本执行。
      extraJsChannels: <String, void Function(JavaScriptMessage)>{
        MingypLanBridge.channelName: _lanBridge.onChannelMessage,
      },
      extraDocumentStartScript: MingypLanBridge.documentStartScript,
      onControllerReady: _lanBridge.attachController,
    );
  }
}
