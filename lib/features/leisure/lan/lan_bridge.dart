// ─────────────────────────────────────────────────────────────
// 文件：lib/features/leisure/lan/lan_bridge.dart
// 职责：连接 WebView 与 LanRoomManager 的 MingypLan v1 桥。
//       通过文档开始前脚本注入只读 `window.MingypLan`（含同步 getState/send/订阅），
//       异步方法经 `MingypLanNative` JS 通道转 Dart 执行，结果回传 resolve/reject Promise。
// 生命周期：随 LeisureHtmlPlayerPage 创建与销毁；页面退出时自动 leaveRoom 并断开控制器引用，
//           不污染普通「上网」浏览页。
// ─────────────────────────────────────────────────────────────

import 'dart:async';
import 'dart:convert';

import 'package:webview_flutter/webview_flutter.dart';

import 'lan_room_manager.dart';

/// MingypLan 与原生之间的桥实例（一个休闲 HTML 游戏页对应一个实例）。
class MingypLanBridge {
  // ignore: prefer_initializing_formals, named_param 私有下划线需保留公开参数名 onOpenPanel
  MingypLanBridge({required Future<void> Function() onOpenPanel})
    : _onOpenPanel = onOpenPanel {
    _stateSub = LanRoomManager.instance.stateChanges.listen(_pushState);
    _msgSub = LanRoomManager.instance.messages.listen(_pushMessage);
  }

  /// JS 通道名（只在休闲 HTML 游戏播放页注册，不上网浏览页不注册）。
  static const String channelName = 'MingypLanNative';

  final Future<void> Function() _onOpenPanel;

  /// 当前这款 HTML 游戏绑定的默认联机端口（0 或 null 表示未自定义，走全局默认与备用候选）。
  int? preferredLanPort;
  WebViewController? _controller;
  StreamSubscription<Map<String, Object?>>? _stateSub;
  StreamSubscription<LanIncomingMessage>? _msgSub;

  /// 绑定 BrowserTabPage 就绪后的 WebView 控制器。
  void attachController(WebViewController controller) {
    _controller = controller;
  }

  /// 解绑控制器，后续房间事件不再往已销毁页面发送。
  void detachController(WebViewController controller) {
    if (identical(_controller, controller)) _controller = null;
  }

  /// 供 BrowserTabPage.extraJsChannels 注册的回调签名。
  void onChannelMessage(JavaScriptMessage message) {
    unawaited(handleRawMessage(message.message));
  }

  /// 处理 JS 侧发来的一条 JSON 指令。
  Future<void> handleRawMessage(String raw) async {
    Map<String, Object?> req;
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      req = Map<String, Object?>.from(decoded);
    } catch (_) {
      return;
    }
    final String? op = req['op'] as String?;
    if (op == null) return;

    if (op == 'sync') {
      _pushState(LanRoomManager.instance.getState());
      return;
    }
    if (op == 'send') {
      LanRoomManager.instance.send(
        req['data'],
        to: req['to'] is num ? (req['to'] as num).toInt() : null,
        includeSelf: req['includeSelf'] == true,
      );
      return;
    }

    final int? reqId = (req['reqId'] as num?)?.toInt();
    if (reqId == null) return;
    try {
      Object? result;
      switch (op) {
        case 'createRoom':
          final Map<String, Object?> options = _mapOf(req['options']);
          final Object? portRaw = options['port'];
          final int? boundPort = (preferredLanPort != null && preferredLanPort != 0)
              ? preferredLanPort
              : null;
          result = await LanRoomManager.instance.createRoom(
            maxPlayers: (options['maxPlayers'] as num?)?.toInt() ?? 8,
            playerName: options['playerName']?.toString(),
            fixedListenPort: portRaw is num ? portRaw.toInt() : boundPort,
          );
          break;
        case 'joinRoom':
          final Map<String, Object?> options = _mapOf(req['options']);
          result = await LanRoomManager.instance.joinRoom(
            (req['target'] ?? '').toString(),
            req['roomCode']?.toString(),
            playerName: options['playerName']?.toString(),
          );
          break;
        case 'leaveRoom':
          result = await LanRoomManager.instance.leaveRoom();
          break;
        case 'setReady':
          result = await LanRoomManager.instance.setReady(req['ready'] == true);
          break;
        case 'setPlayerName':
          result = await LanRoomManager.instance.setPlayerName(
            (req['name'] ?? '').toString(),
          );
          break;
        case 'kick':
          final Object? seatRaw = req['seat'];
          final int seat = seatRaw is num ? seatRaw.toInt() : -1;
          result = await LanRoomManager.instance.kick(seat);
          break;
        case 'openPanel':
          await _onOpenPanel();
          result = null;
          break;
        default:
          throw StateError('不支持的联机操作：$op');
      }
      _resolvePromise(reqId, result: result);
    } catch (error) {
      final String message = error is StateError
          ? error.message.toString()
          : error.toString().replaceFirst('Exception: ', '');
      _resolvePromise(reqId, errorMessage: message);
    }
  }

  static Map<String, Object?> _mapOf(Object? raw) {
    if (raw is Map) return Map<String, Object?>.from(raw);
    return <String, Object?>{};
  }

  void _pushState(Map<String, Object?> state) {
    _runJs(
      'window.__mingypLanStateChanged && window.__mingypLanStateChanged(${jsonEncode(state)});',
    );
  }

  void _pushMessage(LanIncomingMessage message) {
    final String encodedData = message.data == null
        ? 'null'
        : jsonEncode(message.data);
    _runJs(
      'window.__mingypLanMessage && window.__mingypLanMessage(${message.fromSeat}, $encodedData, ${message.seq});',
    );
  }

  void _resolvePromise(int reqId, {Object? result, String? errorMessage}) {
    final String args = errorMessage == null
        ? '${jsonEncode(result)}, null'
        : 'null, ${jsonEncode(errorMessage)}';
    _runJs('window.__mingypLanResult && window.__mingypLanResult($reqId, $args);');
  }

  void _runJs(String script) {
    final WebViewController? controller = _controller;
    if (controller == null) return;
    unawaited(controller.runJavaScript(script).catchError((Object _) {}));
  }

  /// 释放桥：解绑页面事件并退出当前局域网房间，关闭房主监听端口。
  Future<void> dispose() async {
    await _stateSub?.cancel();
    await _msgSub?.cancel();
    _stateSub = null;
    _msgSub = null;
    _controller = null;
    await LanRoomManager.instance.leaveRoom();
  }

  /// 文档开始前注入的完整脚本：先于 HTML 自身 `<script>` 执行，支持页面刷新后自动重建。
  static String get documentStartScript => _bootstrapJs;

  static const String _bootstrapJs = r'''
(function () {
  if (typeof window === 'undefined' || window !== window.top) return;
  if (window.MingypLan && window.MingypLan.available === true) return;

  var initialState = {
    inRoom: false, connecting: false, isHost: false, mySeat: -1,
    maxPlayers: 8, roomCode: null, address: null, inviteText: null,
    error: null, players: []
  };
  var state = initialState;
  var msgCallbacks = [];
  var roomCallbacks = [];
  var pending = {};
  var nextReqId = 1;

  function post(payload) {
    try {
      window.MingypLanNative.postMessage(JSON.stringify(payload));
    } catch (e) {}
  }

  function invoke(op, extra) {
    return new Promise(function (resolve, reject) {
      var id = nextReqId++;
      pending[id] = { resolve: resolve, reject: reject };
      var payload = { op: op, reqId: id };
      if (extra) {
        for (var k in extra) {
          if (Object.prototype.hasOwnProperty.call(extra, k)) payload[k] = extra[k];
        }
      }
      post(payload);
    });
  }

  function utf8Length(str) {
    if (typeof TextEncoder !== 'undefined') {
      try { return new TextEncoder().encode(str).length; } catch (e) {}
    }
    try { return unescape(encodeURIComponent(str)).length; } catch (e) { return str.length * 3; }
  }

  var api = {
    available: true,
    getState: function () {
      try { return JSON.parse(JSON.stringify(state)); } catch (e) { return state; }
    },
    send: function (data, options) {
      if (!state.inRoom) return false;
      var encoded;
      try { encoded = JSON.stringify(data); } catch (e) { return false; }
      if (typeof encoded !== 'string') return false;
      if (utf8Length(encoded) > 65536) return false;
      var opts = options || {};
      var to = (typeof opts.to === 'number' && isFinite(opts.to)) ? Math.floor(opts.to) : null;
      post({
        op: 'send',
        data: JSON.parse(encoded),
        to: to,
        includeSelf: opts.includeSelf === true
      });
      return true;
    },
    onMessage: function (cb) {
      if (typeof cb !== 'function') return function () {};
      msgCallbacks.push(cb);
      return function () {
        var i = msgCallbacks.indexOf(cb);
        if (i !== -1) msgCallbacks.splice(i, 1);
      };
    },
    onRoomChange: function (cb) {
      if (typeof cb !== 'function') return function () {};
      roomCallbacks.push(cb);
      return function () {
        var i = roomCallbacks.indexOf(cb);
        if (i !== -1) roomCallbacks.splice(i, 1);
      };
    },
    createRoom: function (options) {
      return invoke('createRoom', { options: options || {} });
    },
    joinRoom: function (target, roomCode, options) {
      return invoke('joinRoom', {
        target: target == null ? '' : String(target),
        roomCode: roomCode == null ? null : String(roomCode),
        options: options || {}
      });
    },
    leaveRoom: function () {
      return invoke('leaveRoom', {});
    },
    setReady: function (ready) {
      return invoke('setReady', { ready: !!ready });
    },
    setPlayerName: function (name) {
      return invoke('setPlayerName', { name: name == null ? '' : String(name) });
    },
    kick: function (seat) {
      return invoke('kick', { seat: Number(seat) });
    },
    openPanel: function () {
      return invoke('openPanel', {});
    }
  };

  window.__mingypLanStateChanged = function (nextState) {
    if (!nextState || typeof nextState !== 'object') return;
    state = nextState;
    var snapshot = api.getState();
    var copy = roomCallbacks.slice();
    for (var i = 0; i < copy.length; i++) {
      try { copy[i](snapshot); } catch (e) {}
    }
  };

  window.__mingypLanMessage = function (fromSeat, data, seq) {
    var copy = msgCallbacks.slice();
    for (var i = 0; i < copy.length; i++) {
      try { copy[i](fromSeat, data, seq); } catch (e) {}
    }
  };

  window.__mingypLanResult = function (id, value, errorMessage) {
    var entry = pending[id];
    if (!entry) return;
    delete pending[id];
    if (errorMessage !== null && errorMessage !== undefined) {
      entry.reject(new Error(String(errorMessage)));
    } else {
      entry.resolve(value);
    }
  };

  try {
    Object.defineProperty(window, 'MingypLan', {
      value: api, writable: false, configurable: false, enumerable: true
    });
  } catch (e) {
    window.MingypLan = api;
  }
  post({ op: 'sync' });
})();
''';
}
