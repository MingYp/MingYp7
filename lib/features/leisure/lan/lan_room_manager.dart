// ─────────────────────────────────────────────────────────────
// 文件：lib/features/leisure/lan/lan_room_manager.dart
// 职责：MingypLan v1 局域网星型房间传输层（纯 Dart，不依赖 Flutter UI）。
//       房主在 Wi-Fi 网卡上开 WebSocket 服务并固定坐 seat 0；其它设备连入后由房主
//       分配 seat 1..N-1、校验 4 位房间码，并统一分配单调递增 seq 转发游戏数据。
// 协议说明：严格对齐 d:\atext\deepseek\flutter-dart\html 游戏联机制作.md 的 State 与接口语义。
// 取舍：只在用户主动创建/加入房间时监听或连接，离开即关闭 socket 与 HttpServer；
//       私发 to=seat 只投递给目标座位，广播默认不含发送者本人；非定向消息每端限速 60 条/秒。
// ─────────────────────────────────────────────────────────────

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/services.dart';

String _briefError(Object error) => error.toString().replaceAll(RegExp(r'\s+'), ' ').trim();

/// Android 17 本地网络权限申请通道（对应 MainActivity 的 com.love.mingyp/lan_network）。
const MethodChannel _lanPermissionChannel = MethodChannel('com.love.mingyp/lan_network');

/// 建房或加入前确保本地网络权限已授予；非 Android 或 Android 16 及更早系统直接放行。
Future<bool> ensureLanPermission() async {
  if (!Platform.isAndroid) return true;
  try {
    return await _lanPermissionChannel.invokeMethod<bool>('ensurePermission') ?? false;
  } on MissingPluginException {
    return true;
  }
}

/// 局域网房间默认端口与协议常量。
class LanRoomProtocol {
  LanRoomProtocol._();

  /// 默认首选监听端口（用户选定 7521）。被占用时按备用候选列表依次尝试，最后退回系统随机空闲端口；
  /// 若建房因端口占用换到了非默认端口，房主面板地址与邀请文本都会带真实端口，以面板为准。
  static const int defaultPort = 7521;

  /// 房间码与地址查询参数名，邀请链接形如 mingyplan://join?addr=IP%3Aport&code=1234。
  static const String inviteScheme = 'mingyplan://join';

  /// 单条 data JSON 序列化后的最大 UTF-8 字节数（64 KB）。
  static const int maxDataBytes = 64 * 1024;

  /// 单个发送者每秒最多发出的非定向（广播）消息条数。
  static const int maxBroadcastPerSecond = 60;
}

/// 一条来自其它玩家的游戏消息。
class LanIncomingMessage {
  const LanIncomingMessage({
    required this.fromSeat,
    required this.data,
    required this.seq,
  });

  final int fromSeat;
  final Object? data;
  final int seq;
}

/// 房间内部成员记录（不含按查看者变化的 isMe 字段）。
class _LanMember {
  _LanMember({
    required this.seat,
    required this.name,
    required this.isHost,
    required this.ready,
  });

  int seat;
  String name;
  bool isHost;
  bool ready;

  Map<String, Object?> toWire() => <String, Object?>{
    'seat': seat,
    'name': name,
    'isHost': isHost,
    'ready': ready,
  };
}

/// 非定向消息滑动窗口计数器。
class _SendWindow {
  int windowStartMs = 0;
  int count = 0;

  /// 记录一次广播并返回是否超限；窗口超过 1 秒自动重置。
  bool allow() {
    final int now = DateTime.now().millisecondsSinceEpoch;
    if (now - windowStartMs >= 1000) {
      windowStartMs = now;
      count = 1;
      return true;
    }
    count++;
    return count <= LanRoomProtocol.maxBroadcastPerSecond;
  }
}

/// 房主侧一条已接入客户端连接。
class _HostClientConn {
  _HostClientConn({required this.seat, required this.socket, required this.token});

  final int seat;
  final WebSocket socket;
  final String token;
  StreamSubscription<Object?>? sub;
}

/// 全局单例房间管理器：同一台设备同一时刻只处于一个局域网房间。
/// 面板展示用的一个候选局域网地址及其来源标签（如「热点」「Wi-Fi」「有线」）。
class LanAddressOption {
  const LanAddressOption({
    required this.ip,
    required this.label,
    required this.isLanFallback,
  });

  final String ip;
  final String label;

  /// true 表示未能识别到标准热点/Wi-Fi 网卡、仅保底列出该地址，直连成功率低。
  final bool isLanFallback;
}

class _RawLanIp {
  _RawLanIp({required this.ip, required this.iface});

  final String ip;
  final String iface;
  String label = '其它';
  int score = 4;
  bool fallback = false;

  /// 根据 Android 常见网卡命名规则分类并排序权重。
  void classify() {
    // Android 热点 AP 网卡名常见为 ap0/ap1、swlan0、wlan1 等（ap0 在热点关闭后无 IPv4 地址）。
    if (RegExp(r'^ap\d').hasMatch(iface) ||
        iface.contains('softap') ||
        iface.contains('swlan') ||
        iface.contains('tether') ||
        RegExp(r'^wlan[1-9]').hasMatch(iface)) {
      label = '热点';
      score = 0;
    } else if (iface.startsWith('wlan') || iface.startsWith('wifi')) {
      label = 'Wi-Fi';
      score = 1;
    } else if (iface.startsWith('eth')) {
      label = '有线';
      score = 3;
    } else {
      label = '其它';
      score = 4;
    }
  }
}

class LanRoomManager {
  LanRoomManager._();

  /// 全局共享实例。
  static final LanRoomManager instance = LanRoomManager._();

  final Random _random = Random.secure();
  final StreamController<Map<String, Object?>> _stateController =
      StreamController<Map<String, Object?>>.broadcast();
  final StreamController<LanIncomingMessage> _messageController =
      StreamController<LanIncomingMessage>.broadcast();

  // 对外可见的房间状态字段（与接口文档 2.1 节一一对应）。
  bool _inRoom = false;
  bool _connecting = false;
  bool _isHost = false;
  int _mySeat = -1;
  int _maxPlayers = 8;
  String? _roomCode;
  String? _address;
  String? _inviteText;
  String? _error;
  int _boundPort = LanRoomProtocol.defaultPort;
  List<_LanMember> _members = <_LanMember>[];
  final List<String> _candidateIps = <String>[];
  final List<LanAddressOption> _candidateOptions = <LanAddressOption>[];

  // 房主侧网络资源。
  HttpServer? _httpServer;
  final Map<int, _HostClientConn> _clients = <int, _HostClientConn>{};
  int _seq = 0;
  final Map<int, _SendWindow> _sendWindows = <int, _SendWindow>{};

  // 客户端侧网络资源与握手状态。
  WebSocket? _clientSocket;
  StreamSubscription<Object?>? _clientSub;
  Completer<Map<String, Object?>>? _joinCompleter;
  Timer? _joinTimeout;
  String _clientConnectAddress = '';
  String _clientMyName = '玩家1';
  bool _intentionalClose = false;

  /// 房间状态变化流：每次广播前先调用 [getState] 取得最新快照。
  Stream<Map<String, Object?>> get stateChanges => _stateController.stream;

  /// 其它玩家发来的游戏数据流。
  Stream<LanIncomingMessage> get messages => _messageController.stream;

  /// 最近一次建房或取到的本机局域网 IPv4 候选（面板多网卡切换地址用）。
  List<String> get candidateIps => List<String>.unmodifiable(_candidateIps);

  /// 带「热点 / Wi-Fi / 有线」中文标签的候选地址列表（顺序与 candidateIps 一致）。
  List<LanAddressOption> get candidateOptions =>
      List<LanAddressOption>.unmodifiable(_candidateOptions);

  /// 本机当前是否房主。
  bool get isHost => _isHost;

  /// 同步获取当前最新房间状态快照（纯 JSON 可序列化 Map）。
  Map<String, Object?> getState() => <String, Object?>{
    'inRoom': _inRoom,
    'connecting': _connecting,
    'isHost': _isHost,
    'mySeat': _mySeat,
    'maxPlayers': _maxPlayers,
    'roomCode': _roomCode,
    'address': _address,
    'inviteText': _inviteText,
    'error': _error,
    'players': _members
        .map(
          (_LanMember m) => <String, Object?>{
            'seat': m.seat,
            'name': m.name,
            'isHost': m.isHost,
            'ready': m.ready,
            'isMe': m.seat == _mySeat,
          },
        )
        .toList(growable: false),
  };

  void _emitState() {
    if (!_stateController.isClosed) _stateController.add(getState());
  }

  /// 规范化昵称：去首尾空白，1～16 个字符；为空时用默认值。
  static String normalizePlayerName(String? raw, {String fallback = '玩家1'}) {
    final String text = (raw ?? '').trim();
    if (text.isEmpty) return fallback;
    if (text.runes.length > 16) {
      return String.fromCharCodes(text.runes.take(16));
    }
    return text;
  }

  // #region 建房与网络监听

  /// 创建局域网房间：本机成为房主 seat 0，返回建房后的 State。
  Future<Map<String, Object?>> createRoom({
    int maxPlayers = 8,
    String? playerName,
    int? fixedListenPort,
  }) async {
    if (_inRoom || _connecting) {
      throw StateError('当前已在房间中，请先离开当前房间');
    }
    if (!await ensureLanPermission()) {
      _connecting = false;
      _error = '需要「本地网络」权限才能开启局域网房间，请在系统弹窗点允许（或在系统设置 → 应用 → 权限里开启）';
      _emitState();
      throw StateError(_error!);
    }
    _connecting = true;
    _error = null;
    _emitState();
    try {
      HttpServer? boundServer;
      // 非空非 0 的 port 代表用户/游戏明确绑定的固定端口：被占用时明确报错，不静默换端口。
      final int? fixedPort = (fixedListenPort == null || fixedListenPort == 0)
          ? null
          : fixedListenPort;
      if (fixedPort != null) {
        if (fixedPort < 1024 || fixedPort > 65535) {
          throw StateError('自定义端口需在 1024～65535 之间（避免低端口权限限制），0 或留空使用默认');
        }
        try {
          boundServer = await HttpServer.bind(InternetAddress.anyIPv4, fixedPort);
        } on SocketException {
          throw StateError('端口 $fixedPort 已被占用（可能已有其它房间或应用监听），请换一个端口');
        }
      } else {
        // 未指定固定端口时按优先级尝试默认与备用候选，默认端口被占用可自动换空闲端口。
        final List<int> portCandidates = <int>[LanRoomProtocol.defaultPort, 7752, 11985, 0];
        for (int i = 0; i < portCandidates.length; i++) {
          try {
            boundServer = await HttpServer.bind(InternetAddress.anyIPv4, portCandidates[i]);
            break;
          } on SocketException {
            if (i == portCandidates.length - 1) rethrow;
          }
        }
      }
      final HttpServer server = boundServer!;
      await _collectLocalIps();
      final int port = server.port;
      final String preferredIp = _candidateIps.isNotEmpty
          ? _candidateIps.first
          : '127.0.0.1';
      final String addr = '$preferredIp:$port';
      final String code = (1000 + _random.nextInt(9000)).toString();
      final String hostName = normalizePlayerName(playerName, fallback: '玩家1');
      final String invite =
          '快来一起玩局域网游戏！\n地址：$addr\n房间码：$code\n'
          '${LanRoomProtocol.inviteScheme}?addr=${Uri.encodeComponent(addr)}&code=$code';

      _httpServer = server;
      _boundPort = port;
      _isHost = true;
      _inRoom = true;
      _mySeat = 0;
      _maxPlayers = maxPlayers.clamp(2, 16);
      _roomCode = code;
      _address = addr;
      _inviteText = invite;
      _members = <_LanMember>[
        _LanMember(seat: 0, name: hostName, isHost: true, ready: true),
      ];
      _seq = 0;
      _sendWindows.clear();
      _clients.clear();

      // 仅在获得本地网络权限后再启动监听（已在 createRoom 入口校验权限）。
      server.listen(_handleHostHttpRequest, onError: (_) {});
      _connecting = false;
      _emitState();
      return getState();
    } catch (error) {
      _connecting = false;
      _inRoom = false;
      _error = error is StateError ? error.message.toString() : '创建房间失败：$error';
      _emitState();
      rethrow;
    }
  }

  /// 收集本机候选局域网 IPv4：剔除 4G/5G 移动数据网卡（rmnet/ccmni/pdp/wwan）与 VPN 网卡，
  /// 按「热点 AP → Wi-Fi → 有线 → 其它」排序；同优先级优先 192.168.* 私有地址。
  Future<void> _collectLocalIps() async {
    _candidateIps.clear();
    _candidateOptions.clear();
    final List<_RawLanIp> raw = <_RawLanIp>[];
    final Set<String> seen = <String>{};
    try {
      final List<NetworkInterface> interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLinkLocal: false,
      );
      bool isMobileOrVpn(String name) =>
          name.startsWith('rmnet') ||
          name.startsWith('ccmni') ||
          name.startsWith('pdp') ||
          name.startsWith('wwan') ||
          name.startsWith('tun') ||
          name.startsWith('ppp') ||
          name.startsWith('wg');
      for (final NetworkInterface ni in interfaces) {
        final String iface = ni.name.toLowerCase();
        if (isMobileOrVpn(iface)) continue;
        for (final InternetAddress addr in ni.addresses) {
          final String ip = addr.address;
          if (addr.isLoopback || ip.startsWith('169.254.')) continue;
          if (seen.add(ip)) raw.add(_RawLanIp(ip: ip, iface: iface));
        }
      }
      // 保底分支：只有移动数据/VPN 网卡时才把它们列出来，并打上低优先级标记供手动选择。
      if (raw.isEmpty) {
        for (final NetworkInterface ni in interfaces) {
          final String iface = ni.name.toLowerCase();
          for (final InternetAddress addr in ni.addresses) {
            final String ip = addr.address;
            if (!addr.isLoopback && !ip.startsWith('169.254.') && seen.add(ip)) {
              final _RawLanIp item = _RawLanIp(ip: ip, iface: iface);
              item.fallback = true;
              item.label = '移动网络?';
              item.score = 9;
              raw.add(item);
            }
          }
        }
      }
    } catch (_) {
      // 网卡列表读取失败时保持空列表，上层回退 127.0.0.1 并在面板提示。
    }
    for (final _RawLanIp item in raw) {
      if (!item.fallback) item.classify();
    }
    raw.sort((_RawLanIp a, _RawLanIp b) {
      if (a.score != b.score) return a.score.compareTo(b.score);
      final bool aHome = a.ip.startsWith('192.168.');
      final bool bHome = b.ip.startsWith('192.168.');
      if (aHome != bHome) return aHome ? -1 : 1;
      return a.ip.compareTo(b.ip);
    });
    for (final _RawLanIp item in raw) {
      _candidateIps.add(item.ip);
      _candidateOptions.add(
        LanAddressOption(
          ip: item.ip,
          label: item.label,
          isLanFallback: item.fallback,
        ),
      );
    }
  }

  /// 房主手动刷新本机网卡：先开热点再建房或中途开关热点时，不用解散房间也能更新邀请地址。
  Future<void> refreshHostNetworks() async {
    await _collectLocalIps();
    if (_inRoom && _isHost) {
      final String currentIp = (_address ?? '').split(':').first;
      // 当前公布的 IP 已不在网卡列表中（例如网卡被关闭或换了热点）时，自动切到最优候选网卡。
      if (_candidateIps.isNotEmpty && !_candidateIps.contains(currentIp)) {
        switchHostAddressIp(_candidateIps.first);
      }
    }
    _emitState();
  }

  /// 房主 HttpServer 请求处理：只升级 `/lan` 路径的 WebSocket，其余返回 404。
  Future<void> _handleHostHttpRequest(HttpRequest request) async {
    if (request.uri.path != '/lan' ||
        !WebSocketTransformer.isUpgradeRequest(request)) {
      request.response.statusCode = HttpStatus.notFound;
      await request.response.close();
      return;
    }
    try {
      final WebSocket socket = await WebSocketTransformer.upgrade(request);
      socket.pingInterval = const Duration(seconds: 8);
      _preparePendingHostSocket(socket);
    } catch (_) {
      try {
        await request.response.close();
      } catch (_) {}
    }
  }

  /// 新 TCP/WebSocket 连接先处于未分配座位状态，10 秒内完成 hello 校验。
  void _preparePendingHostSocket(WebSocket socket) {
    int? assignedSeat;
    bool settled = false;
    final Timer handshakeTimer = Timer(const Duration(seconds: 10), () {
      if (!settled) unawaited(socket.close());
    });
    late final StreamSubscription<Object?> sub;
    sub = socket.listen(
      (Object? raw) {
        try {
          final Object? decoded = jsonDecode(raw as String);
          if (decoded is! Map) return;
          final Map<String, Object?> msg = Map<String, Object?>.from(decoded);
          final String? type = msg['t'] as String?;
          if (assignedSeat == null) {
            if (type != 'hello') return;
            settled = true;
            handshakeTimer.cancel();
            assignedSeat = _handleHello(socket, msg, sub);
          } else {
            _handleHostClientMessage(assignedSeat!, msg);
          }
        } catch (_) {
          // 非 JSON 或格式异常的消息直接忽略，不影响房间内其它成员。
        }
      },
      onError: (_) => _cleanupSocket(assignedSeat, socket),
      onDone: () {
        handshakeTimer.cancel();
        if (!settled || assignedSeat != null) {
          _cleanupSocket(assignedSeat, socket);
        }
      },
    );
  }

  /// 处理客户端加入请求：校验房间码与人数上限，分配最低空闲座位并回 welcome。
  int? _handleHello(
    WebSocket socket,
    Map<String, Object?> msg,
    StreamSubscription<Object?> sub,
  ) {
    if (!_inRoom || !_isHost) {
      unawaited(_rejectSocket(socket, '房间已关闭'));
      return null;
    }
    final String code = (msg['code'] ?? '').toString().trim();
    if (code != _roomCode) {
      unawaited(_rejectSocket(socket, '房间码不正确'));
      return null;
    }
    int? freeSeat;
    for (int seat = 1; seat < _maxPlayers; seat++) {
      if (!_clients.containsKey(seat)) {
        freeSeat = seat;
        break;
      }
    }
    if (freeSeat == null) {
      unawaited(_rejectSocket(socket, '房间人数已满（上限 $_maxPlayers 人）'));
      return null;
    }
    final String name = normalizePlayerName(
      msg['name']?.toString(),
      fallback: '玩家${freeSeat + 1}',
    );
    final String token = _randomBytesHex(16);
    final _HostClientConn conn = _HostClientConn(
      seat: freeSeat,
      socket: socket,
      token: token,
    )..sub = sub;
    _clients[freeSeat] = conn;
    _members.add(_LanMember(seat: freeSeat, name: name, isHost: false, ready: false));
    _sortMembers();

    socket.add(
      jsonEncode(<String, Object?>{
        't': 'welcome',
        'seat': freeSeat,
        'token': token,
        'maxPlayers': _maxPlayers,
        'roomCode': _roomCode,
        'address': _address,
        'inviteText': _inviteText,
        'players': _members.map((_LanMember m) => m.toWire()).toList(),
      }),
    );
    _broadcastRoster();
    return freeSeat;
  }

  Future<void> _rejectSocket(WebSocket socket, String message) async {
    try {
      socket.add(jsonEncode(<String, Object?>{'t': 'error', 'message': message}));
      await socket.close();
    } catch (_) {}
  }

  String _randomBytesHex(int count) {
    final List<int> bytes = List<int>.generate(count, (_) => _random.nextInt(256));
    return bytes.map((int b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  void _cleanupSocket(int? seat, WebSocket socket) {
    if (seat == null) {
      try {
        socket.close();
      } catch (_) {}
      return;
    }
    final _HostClientConn? removed = _clients.remove(seat);
    if (removed == null) return;
    _members.removeWhere((_LanMember m) => m.seat == seat);
    _broadcastRoster();
    try {
      socket.close();
    } catch (_) {}
  }

  void _handleHostClientMessage(int seat, Map<String, Object?> msg) {
    if (!_clients.containsKey(seat)) return;
    switch (msg['t']) {
      case 'msg':
        _relayFromSender(
          senderSeat: seat,
          data: msg['data'],
          to: msg['to'] is int ? msg['to'] as int : null,
          includeSelf: msg['includeSelf'] == true,
        );
        break;
      case 'state':
        final bool ready = msg['ready'] == true;
        for (final _LanMember m in _members) {
          if (m.seat == seat) m.ready = ready;
        }
        _broadcastRoster();
        break;
      case 'name':
        final String name = normalizePlayerName(msg['name']?.toString());
        for (final _LanMember m in _members) {
          if (m.seat == seat) m.name = name;
        }
        _broadcastRoster();
        break;
      case 'leave':
        final WebSocket? socket = _clients[seat]?.socket;
        if (socket != null) _cleanupSocket(seat, socket);
        break;
      default:
        break;
    }
  }

  /// 多网卡设备切换对外公布的房主 IP（更新 inviteText 并同步给房内成员）。
  void switchHostAddressIp(String ip) {
    if (!_inRoom || !_isHost || ip.trim().isEmpty) return;
    final String addr = '${ip.trim()}:$_boundPort';
    final String code = _roomCode ?? '';
    _address = addr;
    _inviteText =
        '快来一起玩局域网游戏！\n地址：$addr\n房间码：$code\n'
        '${LanRoomProtocol.inviteScheme}?addr=${Uri.encodeComponent(addr)}&code=$code';
    _broadcastRoster();
  }

  void _sortMembers() {
    _members.sort((_LanMember a, _LanMember b) => a.seat.compareTo(b.seat));
  }

  void _broadcastRoster() {
    final String payload = jsonEncode(<String, Object?>{
      't': 'roster',
      'players': _members.map((_LanMember m) => m.toWire()).toList(),
      // 房主切换多网卡 IP 时同步地址与邀请文本，让已在房内成员的 address 也保持一致。
      'address': _address,
      'inviteText': _inviteText,
    });
    for (final _HostClientConn conn in _clients.values) {
      try {
        conn.socket.add(payload);
      } catch (_) {}
    }
    _emitState();
  }

  // #endregion

  // #region 加入与离开房间

  /// 加入房主房间：[target] 支持 `IP:端口`、邀请链接或粘贴的完整邀请文本。
  Future<Map<String, Object?>> joinRoom(
    String target,
    String? roomCode, {
    String? playerName,
  }) async {
    final _JoinTarget parsed = _parseJoinTarget(target, roomCode);
    if (parsed.error != null) {
      _error = parsed.error;
      _emitState();
      throw StateError(parsed.error!);
    }
    if (_inRoom || _connecting) {
      await leaveRoom();
    }
    if (!await ensureLanPermission()) {
      _connecting = false;
      _error = '需要「本地网络」权限才能加入局域网房间，请在系统弹窗点允许（或在系统设置 → 应用 → 权限里开启）';
      _emitState();
      throw StateError(_error!);
    }
    _connecting = true;
    _error = null;
    _clientConnectAddress = parsed.address!;
    // 昵称留空时原样发空串，由房主按座位自动编号（玩家2、玩家3…）；非空则裁剪到 16 字。
    _clientMyName = normalizePlayerName(playerName, fallback: '');
    _intentionalClose = false;
    _emitState();

    final Completer<Map<String, Object?>> completer =
        Completer<Map<String, Object?>>();
    _joinCompleter = completer;
    _joinTimeout = Timer(const Duration(seconds: 10), () {
      if (!completer.isCompleted) {
        completer.completeError(StateError('加入超时：已连上但未完成握手，或连不上 ws://${parsed.address}/lan'));
      }
      unawaited(_closeClientSocket());
      if (_connecting) {
        _connecting = false;
        _error = '加入超时（目标 ws://${parsed.address}/lan）：10 秒内未完成连接或握手';
        _emitState();
      }
    });

    try {
      final WebSocket socket = await WebSocket.connect(
        'ws://${parsed.address}/lan',
      ).timeout(const Duration(seconds: 10));
      if (!identical(_joinCompleter, completer)) {
        await socket.close();
        throw StateError('加入已取消');
      }
      socket.pingInterval = const Duration(seconds: 8);
      _clientSocket = socket;
      _clientSub = socket.listen(
        (Object? raw) => _onClientRawMessage(raw, completer),
        onError: (Object error) => _onClientDisconnected(completer, '连接出错：$error'),
        onDone: () => _onClientDisconnected(completer, '与房主的连接已断开'),
      );
      socket.add(
        jsonEncode(<String, Object?>{
          't': 'hello',
          'name': _clientMyName,
          'code': parsed.code,
        }),
      );
    } catch (error) {
      _joinTimeout?.cancel();
      _joinCompleter = null;
      _connecting = false;
      if (error is StateError && error.message == '加入已取消') rethrow;
      String detail = _briefError(error);
      if (detail.length > 140) detail = detail.substring(0, 140);
      final String text = '连接失败（目标 ${parsed.address}）：$detail';
      _error = text;
      _emitState();
      await _closeClientSocket();
      if (!completer.isCompleted) {
        completer.completeError(StateError(text));
      }
      throw StateError(text);
    }
    return completer.future;
  }

  /// 解析裸地址、mingyplan:// 邀请链接或微信粘贴的多行邀请文本。
  _JoinTarget _parseJoinTarget(String target, String? roomCodeParam) {
    String raw = target.trim();
    String? code = roomCodeParam?.trim();
    if (code != null && code.isEmpty) code = null;

    // 提取邀请链接中的 addr 与 code（兼容整体编码与未编码冒号两种写法）。
    final RegExp linkPattern = RegExp(
      r'addr=([^&\s]+)&code=([0-9]{1,6})',
    );
    final RegExpMatch? linkMatch = linkPattern.firstMatch(raw);
    if (linkMatch != null) {
      String addrPart = linkMatch.group(1)!;
      if (addrPart.contains('%')) {
        try {
          addrPart = Uri.decodeComponent(addrPart);
        } catch (_) {}
      }
      raw = addrPart;
      code ??= linkMatch.group(2);
    } else {
      // 多行中文邀请文本：地址：IP:port / 房间码：1234
      final RegExpMatch? addrLine = RegExp(
        r'地址[：:]\s*([^\s]+)',
      ).firstMatch(raw);
      final RegExpMatch? codeLine = RegExp(
        r'房间码[：:]\s*([0-9]{1,6})',
      ).firstMatch(raw);
      if (addrLine != null) {
        raw = addrLine.group(1)!;
        code ??= codeLine?.group(1);
      }
    }

    raw = raw.replaceFirst(RegExp(r'^(ws|wss|http|https)://'), '');
    raw = raw.split('/').first.trim();
    if (raw.isEmpty) {
      return const _JoinTarget.error('请输入房主的 IP 地址或粘贴邀请文本');
    }
    if (!raw.contains(':')) raw = '$raw:${LanRoomProtocol.defaultPort}';
    if (code == null || code.length != 4 || int.tryParse(code) == null) {
      return const _JoinTarget.error('请输入 4 位数字房间码，或直接粘贴邀请文本');
    }
    return _JoinTarget(address: raw, code: code);
  }

  void _onClientRawMessage(
    Object? raw,
    Completer<Map<String, Object?>> joinCompleter,
  ) {
    try {
      final Object? decoded = jsonDecode(raw as String);
      if (decoded is! Map) return;
      final Map<String, Object?> msg = Map<String, Object?>.from(decoded);
      final String? type = msg['t'] as String?;
      switch (type) {
        case 'welcome':
          if (joinCompleter.isCompleted) return;
          _joinTimeout?.cancel();
          _inRoom = true;
          _connecting = false;
          _isHost = false;
          _mySeat = msg['seat'] as int;
          _maxPlayers = (msg['maxPlayers'] as int?) ?? _maxPlayers;
          _roomCode = msg['roomCode'] as String?;
          // address 按规范统一表示房主的局域网地址（与房主一致）；本机拨号用的入口地址可能只是中转桥或备选网卡 IP。
          _address = (msg['address'] as String?) ?? _clientConnectAddress;
          _inviteText = msg['inviteText'] as String?;
          _applyWirePlayers(msg['players'] as List<Object?>? ?? <Object?>[]);
          _error = null;
          _emitState();
          joinCompleter.complete(getState());
          break;
        case 'error':
          final String reason = (msg['message'] ?? '加入被房间拒绝').toString();
          if (!joinCompleter.isCompleted) {
            joinCompleter.completeError(StateError(reason));
          }
          _joinTimeout?.cancel();
          _error = reason;
          _resetRoomFields(keepError: true);
          unawaited(_closeClientSocket());
          break;
        case 'msg':
          _messageController.add(
            LanIncomingMessage(
              fromSeat: (msg['from'] as int?) ?? -1,
              data: msg['data'],
              seq: (msg['seq'] as num?)?.toInt() ?? 0,
            ),
          );
          break;
        case 'roster':
          _applyWirePlayers(msg['players'] as List<Object?>? ?? <Object?>[]);
          if (msg['address'] is String) _address = msg['address'] as String;
          if (msg['inviteText'] is String) {
            _inviteText = msg['inviteText'] as String;
          }
          _emitState();
          break;
        case 'kicked':
          final String reason = (msg['reason'] ?? '你已被房主移出房间').toString();
          _joinTimeout?.cancel();
          _error = reason;
          _resetRoomFields(keepError: true);
          _intentionalClose = true;
          unawaited(_closeClientSocket());
          _emitState();
          break;
        case 'closed':
          final String reason = (msg['reason'] ?? '房主已解散房间').toString();
          _joinTimeout?.cancel();
          _error = reason;
          _resetRoomFields(keepError: true);
          _intentionalClose = true;
          unawaited(_closeClientSocket());
          _emitState();
          break;
        default:
          break;
      }
    } catch (_) {
      // 忽略非法帧，保持连接。
    }
  }

  void _onClientDisconnected(
    Completer<Map<String, Object?>> joinCompleter,
    String reason,
  ) {
    if (_intentionalClose) return;
    _joinTimeout?.cancel();
    if (!_inRoom && !_connecting) return;
    if (!joinCompleter.isCompleted) {
      joinCompleter.completeError(StateError(reason));
    }
    _error = reason;
    _resetRoomFields(keepError: true);
    unawaited(_closeClientSocket());
  }

  Future<void> _closeClientSocket() async {
    _intentionalClose = true;
    final StreamSubscription<Object?>? sub = _clientSub;
    _clientSub = null;
    try {
      await sub?.cancel();
    } catch (_) {}
    final WebSocket? socket = _clientSocket;
    _clientSocket = null;
    try {
      await socket?.close();
    } catch (_) {}
  }

  void _applyWirePlayers(List<Object?> rawPlayers) {
    _members = rawPlayers.whereType<Map>().map((Map<Object?, Object?> raw) {
      return _LanMember(
        seat: (raw['seat'] as num?)?.toInt() ?? 0,
        name: (raw['name'] ?? '玩家').toString(),
        isHost: raw['isHost'] == true,
        ready: raw['ready'] == true,
      );
    }).toList();
    _sortMembers();
  }

  void _resetRoomFields({bool keepError = false}) {
    _inRoom = false;
    _connecting = false;
    _isHost = false;
    _mySeat = -1;
    _maxPlayers = 8;
    _roomCode = null;
    _address = null;
    _inviteText = null;
    _members = <_LanMember>[];
    _seq = 0;
    _sendWindows.clear();
    if (!keepError) _error = null;
  }

  /// 主动离开当前房间；若本机是房主则解散整个房间并关闭局域网服务。
  Future<Map<String, Object?>> leaveRoom() async {
    if (!_inRoom && !_connecting) {
      return getState();
    }
    _joinTimeout?.cancel();
    _joinTimeout = null;
    if (_joinCompleter != null && !_joinCompleter!.isCompleted) {
      _joinCompleter!.completeError(StateError('已取消加入房间'));
    }
    _joinCompleter = null;

    if (_isHost) {
      final String closedMsg = jsonEncode(<String, Object?>{
        't': 'closed',
        'reason': '房主已解散房间',
      });
      final List<_HostClientConn> all = _clients.values.toList();
      _clients.clear();
      for (final _HostClientConn conn in all) {
        try {
          conn.socket.add(closedMsg);
          await conn.socket.close();
        } catch (_) {}
      }
      final HttpServer? server = _httpServer;
      _httpServer = null;
      if (server != null) {
        try {
          await server.close(force: true);
        } catch (_) {}
      }

    } else {
      try {
        _clientSocket?.add(jsonEncode(<String, Object?>{'t': 'leave'}));
      } catch (_) {}
      await _closeClientSocket();
    }
    _resetRoomFields();
    _emitState();
    return getState();
  }

  // #endregion

  // #region 数据收发、准备、改名与移出

  /// 发送游戏数据：默认广播给除本机外的所有人，`to` 指定座位号则定向私发。
  /// 成功交给网络层返回 true；未在房间、不可 JSON 序列化或超过 64 KB 返回 false。
  bool send(Object? data, {int? to, bool includeSelf = false}) {
    if (!_inRoom) return false;
    String encodedData;
    try {
      encodedData = jsonEncode(data);
    } catch (_) {
      return false;
    }
    if (utf8.encode(encodedData).length > LanRoomProtocol.maxDataBytes) {
      return false;
    }
    if (isHost) {
      return _relayFromSender(
        senderSeat: _mySeat,
        data: data,
        to: to,
        includeSelf: includeSelf,
      );
    }
    final WebSocket? socket = _clientSocket;
    if (socket == null) return false;
    try {
      socket.add(
        jsonEncode(<String, Object?>{
          't': 'msg',
          'data': jsonDecode(encodedData),
          'to': to,
          'includeSelf': includeSelf,
        }),
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  /// 房主核心星型路由：统一分配 seq、执行限速，并把消息发给目标座位集合。
  bool _relayFromSender({
    required int senderSeat,
    required Object? data,
    required int? to,
    required bool includeSelf,
  }) {
    final Set<int> targets = <int>{};
    if (to != null) {
      if (!_members.any((_LanMember m) => m.seat == to)) return false;
      targets.add(to);
    } else {
      final _SendWindow window = _sendWindows.putIfAbsent(
        senderSeat,
        _SendWindow.new,
      );
      if (!window.allow()) {
        // 超过 60 条/秒的广播直接丢弃，防刷保护；已收到网络层故按协议返回 true。
        return true;
      }
      for (final _LanMember m in _members) {
        if (m.seat != senderSeat || includeSelf) targets.add(m.seat);
      }
    }

    final int seq = ++_seq;
    final String wireMsg = jsonEncode(<String, Object?>{
      't': 'msg',
      'from': senderSeat,
      'data': data,
      'seq': seq,
    });
    for (final int targetSeat in targets) {
      if (targetSeat == 0) {
        _messageController.add(
          LanIncomingMessage(fromSeat: senderSeat, data: data, seq: seq),
        );
      } else {
        final WebSocket? socket = _clients[targetSeat]?.socket;
        if (socket != null) {
          try {
            socket.add(wireMsg);
          } catch (_) {}
        }
      }
    }
    return true;
  }

  /// 设置本机准备状态；房主立即生效，客户端乐观更新后同步给房主。
  Future<Map<String, Object?>> setReady(bool ready) async {
    if (!_inRoom) throw StateError('当前不在房间中');
    for (final _LanMember m in _members) {
      if (m.seat == _mySeat) m.ready = ready;
    }
    if (_isHost) {
      _broadcastRoster();
    } else {
      _emitState();
      _clientSocket?.add(
        jsonEncode(<String, Object?>{'t': 'state', 'ready': ready}),
      );
    }
    return getState();
  }

  /// 修改本机昵称（1～16 字符）并同步给全房间。
  Future<Map<String, Object?>> setPlayerName(String name) async {
    final String trimmed = name.trim();
    if (trimmed.isEmpty || trimmed.runes.length > 16) {
      throw StateError('昵称需为 1～16 个字符');
    }
    if (!_inRoom) {
      throw StateError('当前不在房间中，请进房后再修改昵称');
    }
    for (final _LanMember m in _members) {
      if (m.seat == _mySeat) m.name = trimmed;
    }
    if (_isHost) {
      _broadcastRoster();
    } else {
      _emitState();
      _clientSocket?.add(
        jsonEncode(<String, Object?>{'t': 'name', 'name': trimmed}),
      );
    }
    return getState();
  }

  /// 房主将指定座位成员移出房间（不能移出房主自己）。
  Future<Map<String, Object?>> kick(int seat) async {
    if (!_inRoom || !_isHost) {
      throw StateError('只有房主可以移出成员');
    }
    if (seat == 0) throw StateError('不能移出房主自己');
    final _HostClientConn? conn = _clients.remove(seat);
    if (conn != null) {
      _members.removeWhere((_LanMember m) => m.seat == seat);
      try {
        conn.socket.add(
          jsonEncode(<String, Object?>{
            't': 'kicked',
            'reason': '你已被房主移出房间',
          }),
        );
        await conn.socket.close();
      } catch (_) {}
      _broadcastRoster();
    }
    return getState();
  }

  // #endregion
}

class _JoinTarget {
  const _JoinTarget({this.address, this.code, this.error});

  const _JoinTarget.error(String message) : this(error: message);

  final String? address;
  final String? code;
  final String? error;
}
