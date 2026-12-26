// ─────────────────────────────────────────────────────────────
// 文件：lib/features/leisure/lan/lan_game_session.dart
// 职责：原生内置联机小游戏（五子棋、斗地主）共用的房间快照视图、待发消息与信封编解码。
// 对外入口：LanGamePlayer、LanGameRoom、LanGameOutgoing、LanGameWire。
// 取舍：纯 Dart 无副作用——只做 Map 与值对象之间的互转，不订阅流、不发送、不读时钟；
//       房间事件的订阅与消息发送由各游戏页面持有，与 LanRoomManager 的生命周期对齐。
//       消息沿用「html 游戏联机制作.md」的 game + type 信封约定，别的游戏或 HTML 游戏
//       发来的消息一律按 game 标识过滤掉。
// ─────────────────────────────────────────────────────────────

/// 房间里的一位成员；字段与 LanRoomManager.getState() 的 players 元素一一对应。
final class LanGamePlayer {
  /// 构造：只接收已解析好的字段。
  const LanGamePlayer({
    required this.seat,
    required this.name,
    required this.isHost,
    required this.ready,
    required this.isMe,
  });

  /// 座位号，房主固定为 0。
  final int seat;

  /// 昵称；房间层已保证非空且不超过 16 个字符。
  final String name;

  /// 是否房主。
  final bool isHost;

  /// 是否已准备；房主创建房间即视为已准备。
  final bool ready;

  /// 是否本机自己。
  final bool isMe;

  /// 昵称的首个字符，用作头像里的字；空昵称退回「玩」。
  String get initial =>
      name.isEmpty ? '玩' : String.fromCharCode(name.runes.first);

  /// 从房间状态的 players 元素还原；字段缺失或类型不符时用保守默认值，不让一条脏数据打断游戏。
  factory LanGamePlayer.fromMap(Object? raw) {
    if (raw is! Map) {
      return const LanGamePlayer(
        seat: -1,
        name: '玩家',
        isHost: false,
        ready: false,
        isMe: false,
      );
    }
    final Object? rawSeat = raw['seat'];
    final Object? rawName = raw['name'];
    return LanGamePlayer(
      // 座位号必须是整数；解析失败记为 -1，房间视图会把它过滤掉。
      seat: rawSeat is num ? rawSeat.toInt() : -1,
      name: rawName == null ? '玩家' : rawName.toString(),
      isHost: raw['isHost'] == true,
      ready: raw['ready'] == true,
      isMe: raw['isMe'] == true,
    );
  }
}

/// 房间状态快照；房间每次变化时由页面用 LanRoomManager.getState() 重新生成。
final class LanGameRoom {
  /// 构造：players 必须已按座位升序且不含非法座位。
  const LanGameRoom({
    required this.inRoom,
    required this.isHost,
    required this.mySeat,
    required this.players,
    required this.connecting,
    this.inviteText,
    this.error,
  });

  /// 不在任何房间时的空快照，页面初始状态直接使用。
  static const LanGameRoom empty = LanGameRoom(
    inRoom: false,
    isHost: false,
    mySeat: -1,
    players: <LanGamePlayer>[],
    connecting: false,
  );

  /// 是否已在某个房间里。
  final bool inRoom;

  /// 本机是否房主。
  final bool isHost;

  /// 本机座位号；不在房间时为 -1。
  final int mySeat;

  /// 当前全部成员，按座位升序。
  final List<LanGamePlayer> players;

  /// 是否正在创建或加入房间。
  final bool connecting;

  /// 房主的邀请文本；只有房主和加入成功后才有。
  final String? inviteText;

  /// 最近一次房间错误的说明；正常时为 null。
  final String? error;

  /// 从 LanRoomManager.getState() 的结果生成快照。
  factory LanGameRoom.fromState(Map<String, Object?> state) {
    final Object? rawPlayers = state['players'];
    final List<LanGamePlayer> players = <LanGamePlayer>[];
    if (rawPlayers is List) {
      for (final Object? item in rawPlayers) {
        final LanGamePlayer player = LanGamePlayer.fromMap(item);
        // 丢弃座位非法的脏数据，避免空位判断被 -1 座位干扰。
        if (player.seat >= 0) players.add(player);
      }
    }
    players.sort((LanGamePlayer a, LanGamePlayer b) => a.seat.compareTo(b.seat));
    final Object? rawSeat = state['mySeat'];
    final Object? invite = state['inviteText'];
    final Object? error = state['error'];
    return LanGameRoom(
      inRoom: state['inRoom'] == true,
      isHost: state['isHost'] == true,
      mySeat: rawSeat is num ? rawSeat.toInt() : -1,
      players: List<LanGamePlayer>.unmodifiable(players),
      connecting: state['connecting'] == true,
      inviteText: invite is String ? invite : null,
      error: error is String ? error : null,
    );
  }

  /// 按座位号查成员；不在房间里或该座位为空时返回 null。
  LanGamePlayer? playerAt(int seat) {
    for (final LanGamePlayer player in players) {
      if (player.seat == seat) return player;
    }
    return null;
  }

  /// 本机成员；不在房间里返回 null。
  LanGamePlayer? get me => playerAt(mySeat);

  /// 是否已坐满 [requiredPlayers] 人。
  bool isFull(int requiredPlayers) =>
      inRoom && players.length >= requiredPlayers;

  /// 除房主外是否都已准备；不在房间或人未到齐时为 false。
  bool get allGuestsReady =>
      players.isNotEmpty && players.every((LanGamePlayer p) => p.isHost || p.ready);

  /// 当前成员的座位号集合（升序）。
  List<int> get seats => <int>[for (final LanGamePlayer p in players) p.seat];
}

/// 一条待发出的本游戏消息；to 为 null 表示广播给房间内其他人。
final class LanGameOutgoing {
  /// 构造：data 为完整信封，to 为空表示广播。
  const LanGameOutgoing(this.data, {this.to});

  /// 完整的消息对象（含 game 与 type）。
  final Map<String, Object?> data;

  /// 目标座位；null 表示广播。
  final int? to;
}

/// 房间消息信封的编解码；所有内置联机游戏统一带 game 与 type 两个标识字段。
abstract final class LanGameWire {
  /// 信封里游戏标识的字段名。
  static const String gameKey = 'game';

  /// 信封里消息类型的字段名。
  static const String typeKey = 'type';

  /// 封装一条消息：固定写入 game 与 type，再并入选定的字段。
  static Map<String, Object?> pack(
    String gameId,
    String type, [
    Map<String, Object?> fields = const <String, Object?>{},
  ]) => <String, Object?>{gameKey: gameId, typeKey: type, ...fields};

  /// 解包：只认本游戏、带字符串 type 的对象消息；其余返回 null 让调用方忽略。
  static Map<String, Object?>? unpack(Object? data, String gameId) {
    if (data is! Map) return null;
    if (data[gameKey] != gameId) return null;
    final Object? type = data[typeKey];
    if (type is! String) return null;
    return Map<String, Object?>.from(data);
  }

  /// 读一个整数字段；缺失或不是数字时返回 [fallback]。
  static int intOf(Map<String, Object?> msg, String key, int fallback) {
    final Object? value = msg[key];
    return value is num ? value.toInt() : fallback;
  }

  /// 读一个整数列表字段（如手牌、底牌的牌 id）；不是列表时返回空列表。
  static List<int> intListOf(Map<String, Object?> msg, String key) {
    final Object? value = msg[key];
    if (value is! List) return const <int>[];
    return <int>[
      for (final Object? item in value)
        if (item is num) item.toInt(),
    ];
  }
}
