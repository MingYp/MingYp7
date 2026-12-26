// ─────────────────────────────────────────────────────────────
// 文件：lib/features/leisure/builtin/gomoku_domain.dart
// 职责：五子棋纯规则（15 路棋盘、落子、五连判定）与联机对局状态机（回合、悔棋、认输、
//       再来一局、局数比分），并把本机动作翻译成待发送的房间消息。
// 对外入口：GomokuStone、GomokuPhase、GomokuEndReason、GomokuMove、GomokuLogic、
//           GomokuMatch、gomokuGameId。
// 取舍：纯 Dart 无副作用——不做网络 IO，方法只返回 LanGameOutgoing 列表由页面发送；
//       本机与远端走同一套 apply 纯执行函数，保证两端棋盘按同一规则推进不分叉。
//       规则为无禁手：黑先，任意一方先连成五子即胜，黑白限制相同；每局黑白轮换。
// ─────────────────────────────────────────────────────────────

import '../lan/lan_game_session.dart';

/// 本游戏在房间消息信封里的 game 标识。
const String gomokuGameId = 'gomoku';

/// 棋子颜色；code 即棋盘数组里的存储值（0 为空）。
enum GomokuStone {
  /// 黑棋，每局先手。
  black(1, '黑棋'),

  /// 白棋，后手。
  white(2, '白棋');

  const GomokuStone(this.code, this.label);

  final int code;

  /// 中文名称。
  final String label;

  /// 按存储值取颜色；非 2 的一律当黑棋。
  static GomokuStone ofCode(int code) =>
      code == GomokuStone.white.code ? GomokuStone.white : GomokuStone.black;
}

/// 对局阶段。
enum GomokuPhase {
  /// 尚未开局。
  idle,

  /// 对局进行中。
  playing,

  /// 已分出胜负或平局。
  finished,
}

/// 对局结束的原因。
enum GomokuEndReason {
  /// 未结束。
  none,

  /// 一方连成五子。
  five,

  /// 一方认输。
  resign,

  /// 棋盘下满无人连五。
  draw,
}

/// 一步落子记录。
final class GomokuMove {
  /// 构造：记录位置与落子方座位。
  const GomokuMove({required this.row, required this.col, required this.seat});

  final int row;
  final int col;
  final int seat;
}

/// 五子棋纯规则计算入口，所有方法不修改传入的棋盘。
abstract final class GomokuLogic {
  /// 棋盘路数（15×15）。
  static const int size = 15;

  /// 新建空棋盘（按行展开的一维数组，长度 225）。
  static List<int> emptyBoard() => List<int>.filled(size * size, 0);

  /// 行列转一维下标。
  static int indexOf(int row, int col) => row * size + col;

  /// 判断行列是否在棋盘内。
  static bool inBounds(int row, int col) =>
      row >= 0 && row < size && col >= 0 && col < size;

  /// 判断落在 (row, col) 的棋子是否形成五连及以上；返回连线上的格子（按顺序），没有则 null。
  static List<(int, int)>? winningLine(List<int> board, int row, int col) {
    final int stone = board[indexOf(row, col)];
    if (stone == 0) return null;
    const List<(int, int)> directions = <(int, int)>[(1, 0), (0, 1), (1, 1), (1, -1)];
    for (final (int dr, int dc) in directions) {
      // 从落点出发向正反两个方向延伸，收集连续同色的格子。
      final List<(int, int)> line = <(int, int)>[(row, col)];
      for (final int sign in <int>[1, -1]) {
        int r = row + dr * sign;
        int c = col + dc * sign;
        while (inBounds(r, c) && board[indexOf(r, c)] == stone) {
          if (sign == 1) {
            line.add((r, c));
          } else {
            line.insert(0, (r, c));
          }
          r += dr * sign;
          c += dc * sign;
        }
      }
      if (line.length >= 5) return line;
    }
    return null;
  }
}

/// 五子棋联机对局状态机（每位玩家各持一份，靠相同消息推进到相同状态）。
final class GomokuMatch {
  /// 本机座位；由 [updateRoom] 从房间状态同步。
  int mySeat = -1;

  List<int> _seats = <int>[];
  final Map<int, String> _names = <int, String>{};

  GomokuPhase phase = GomokuPhase.idle;

  /// 已开始的对局序号（从 1 起）。
  int gameNumber = 0;

  /// 本局执黑（先手）的座位；每局轮换。
  int blackSeat = 0;

  /// 棋盘（按行展开，0 空、1 黑、2 白）。
  List<int> board = GomokuLogic.emptyBoard();

  final List<GomokuMove> _moves = <GomokuMove>[];

  /// 当前轮到落子的座位。
  int turnSeat = 0;

  /// 胜者座位；平局为 null。
  int? winnerSeat;

  GomokuEndReason endReason = GomokuEndReason.none;

  /// 认输者的座位。
  int? resigner;

  /// 获胜的五连（或长连）格子，用于高亮。
  List<(int, int)> winLine = const <(int, int)>[];

  /// 累计胜局：座位 → 胜局数。
  final Map<int, int> wins = <int, int>{};

  /// 正在等待答复的悔棋请求者座位；null 表示没有挂起的悔棋。
  int? undoRequester;

  /// 本机发出的悔棋请求最近一次得到的答复（true 同意 / false 拒绝）；页面取用后清空。
  bool? lastUndoAccepted;

  /// 已点「再来一局」的座位。
  final Set<int> rematchReady = <int>{};

  // #region 只读视图

  /// 本机是否房主（座位 0）。
  bool get isHost => mySeat == 0;

  /// 当前成员座位（升序）。
  List<int> get seats => _seats;

  /// 本机执子颜色。
  GomokuStone get myStone => stoneOf(mySeat);

  /// 某座位执子颜色：本局黑方为黑，其余为白。
  GomokuStone stoneOf(int seat) => seat == blackSeat ? GomokuStone.black : GomokuStone.white;

  /// 对手座位；不在两人房间里为 -1。
  int get opponentSeat {
    for (final int seat in _seats) {
      if (seat != mySeat) return seat;
    }
    return -1;
  }

  /// 某座位昵称。
  String nameOf(int seat) => _names[seat] ?? '玩家${seat + 1}';

  /// 最后一手；没落过子为 null。
  GomokuMove? get lastMove => _moves.isEmpty ? null : _moves.last;

  /// 已落子数。
  int get moveCount => _moves.length;

  /// 是否轮到本机落子。
  bool get isMyTurn => phase == GomokuPhase.playing && turnSeat == mySeat;

  /// 是否平局。
  bool get isDraw => phase == GomokuPhase.finished && endReason == GomokuEndReason.draw;

  /// 本机是否赢了本局。
  bool get iWon => phase == GomokuPhase.finished && winnerSeat == mySeat;

  /// 此刻能否发起悔棋：对局中、没有挂起的请求、且本机落过子。
  bool get canRequestUndo =>
      phase == GomokuPhase.playing && undoRequester == null && _hasMove(mySeat);

  // #endregion

  /// 用房间快照同步座位与昵称。
  void updateRoom(LanGameRoom room) {
    mySeat = room.mySeat;
    _seats = room.seats;
    _names
      ..clear()
      ..addAll(<int, String>{for (final LanGamePlayer p in room.players) p.seat: p.name});
  }

  /// 对局无法继续（有人离开、房间解散）时回到未开局；[resetScores] 为 true 时连同胜局比分清零。
  void abort({bool resetScores = false}) {
    phase = GomokuPhase.idle;
    board = GomokuLogic.emptyBoard();
    _moves.clear();
    turnSeat = 0;
    winnerSeat = null;
    endReason = GomokuEndReason.none;
    resigner = null;
    winLine = const <(int, int)>[];
    undoRequester = null;
    lastUndoAccepted = null;
    rematchReady.clear();
    if (resetScores) {
      wins.clear();
      gameNumber = 0;
    }
  }

  // #region 开局

  /// 房主开局：本局序号加一并按序号轮换黑方，广播 start。返回待发消息。
  List<LanGameOutgoing> beginAsHost() {
    if (!isHost || _seats.length != 2) return const <LanGameOutgoing>[];
    _startGame(number: gameNumber + 1);
    return <LanGameOutgoing>[
      LanGameOutgoing(LanGameWire.pack(gomokuGameId, 'start', <String, Object?>{
        'no': gameNumber,
        'black': blackSeat,
      })),
    ];
  }

  /// 收到 start：按消息里的序号与黑方开新一局。
  void onStart(Map<String, Object?> msg) {
    final int black = LanGameWire.intOf(msg, 'black', 0);
    if (!_seats.contains(black)) return;
    _startGame(number: LanGameWire.intOf(msg, 'no', gameNumber + 1), black: black);
  }

  /// 开新一局：清盘、设置黑方先手、清掉上一局的悔棋与再来一局标记。
  void _startGame({required int number, int? black}) {
    gameNumber = number;
    // 未指定黑方时按序号在成员间轮换：第 1 局座位最小者执黑，第 2 局换人。
    blackSeat = black ?? _seats[(number - 1) % _seats.length];
    board = GomokuLogic.emptyBoard();
    _moves.clear();
    turnSeat = blackSeat;
    winnerSeat = null;
    endReason = GomokuEndReason.none;
    resigner = null;
    winLine = const <(int, int)>[];
    undoRequester = null;
    lastUndoAccepted = null;
    rematchReady.clear();
    phase = GomokuPhase.playing;
  }

  // #endregion

  // #region 落子

  /// 本机在 (row, col) 落子：轮到本机且格子为空才生效。返回要广播的 move 消息。
  List<LanGameOutgoing> placeLocal(int row, int col) {
    if (!isMyTurn || !_isEmpty(row, col)) return const <LanGameOutgoing>[];
    _applyMove(row, col, mySeat);
    return <LanGameOutgoing>[
      LanGameOutgoing(LanGameWire.pack(gomokuGameId, 'move', <String, Object?>{'r': row, 'c': col})),
    ];
  }

  /// 收到对方落子：必须正是轮到对方且格子为空才落子，非法消息直接忽略。
  void onRemoteMove(int fromSeat, int row, int col) {
    if (phase != GomokuPhase.playing || fromSeat != turnSeat || fromSeat == mySeat) return;
    if (!_isEmpty(row, col)) return;
    _applyMove(row, col, fromSeat);
  }

  bool _isEmpty(int row, int col) =>
      GomokuLogic.inBounds(row, col) && board[GomokuLogic.indexOf(row, col)] == 0;

  /// 纯执行落子：写棋盘、记谱、判胜、换手；任何挂起的悔棋请求都作废。
  void _applyMove(int row, int col, int seat) {
    board[GomokuLogic.indexOf(row, col)] = stoneOf(seat).code;
    _moves.add(GomokuMove(row: row, col: col, seat: seat));
    undoRequester = null;
    lastUndoAccepted = null;
    final List<(int, int)>? line = GomokuLogic.winningLine(board, row, col);
    if (line != null) {
      _finish(seat, GomokuEndReason.five, line);
      return;
    }
    // 棋盘下满仍无人连五为平局。
    if (_moves.length == board.length) {
      _finish(null, GomokuEndReason.draw, const <(int, int)>[]);
      return;
    }
    turnSeat = _otherSeat(seat);
  }

  /// 除 [seat] 之外的另一位玩家。
  int _otherSeat(int seat) {
    for (final int s in _seats) {
      if (s != seat) return s;
    }
    return seat;
  }

  void _finish(int? winner, GomokuEndReason reason, List<(int, int)> line) {
    phase = GomokuPhase.finished;
    winnerSeat = winner;
    endReason = reason;
    winLine = line;
    rematchReady.clear();
    if (winner != null) wins[winner] = (wins[winner] ?? 0) + 1;
  }

  // #endregion

  // #region 悔棋

  /// 本机请求悔掉自己最近的一步；没有可悔的棋或已有挂起请求时忽略。返回要广播的消息。
  List<LanGameOutgoing> requestUndo() {
    if (phase != GomokuPhase.playing || undoRequester != null || !_hasMove(mySeat)) {
      return const <LanGameOutgoing>[];
    }
    undoRequester = mySeat;
    lastUndoAccepted = null;
    return <LanGameOutgoing>[LanGameOutgoing(LanGameWire.pack(gomokuGameId, 'undo_request'))];
  }

  /// 收到对方悔棋请求；对方没落过子时忽略。
  void onUndoRequest(int fromSeat) {
    if (phase != GomokuPhase.playing || fromSeat == mySeat || !_hasMove(fromSeat)) return;
    undoRequester = fromSeat;
  }

  /// 本机答复对方的悔棋请求；同意时两端各自撤回对方最近一步。返回要广播的答复。
  List<LanGameOutgoing> answerUndo(bool accept) {
    final int? requester = undoRequester;
    if (requester == null || requester == mySeat) return const <LanGameOutgoing>[];
    undoRequester = null;
    if (accept) _undoFor(requester);
    return <LanGameOutgoing>[
      LanGameOutgoing(LanGameWire.pack(gomokuGameId, accept ? 'undo_accept' : 'undo_reject')),
    ];
  }

  /// 收到对方对自己悔棋请求的答复；只认当初请求者的答复，过期答复直接忽略。
  void onUndoAnswer(int fromSeat, bool accept) {
    if (undoRequester != fromSeat || fromSeat == mySeat) return;
    undoRequester = null;
    lastUndoAccepted = accept;
    if (accept) _undoFor(mySeat);
  }

  bool _hasMove(int seat) => _moves.any((GomokuMove m) => m.seat == seat);

  /// 撤回 [seat] 最近的一步棋；若对方在其后又落了一子，那一子一并撤掉，撤完仍轮到 seat 落子。
  void _undoFor(int seat) {
    final int cut = _moves.lastIndexWhere((GomokuMove m) => m.seat == seat);
    if (cut < 0) return;
    for (int i = _moves.length - 1; i >= cut; i--) {
      final GomokuMove m = _moves[i];
      board[GomokuLogic.indexOf(m.row, m.col)] = 0;
    }
    _moves.removeRange(cut, _moves.length);
    turnSeat = seat;
  }

  // #endregion

  // #region 认输与再来一局

  /// 本机认输。返回要广播的消息。
  List<LanGameOutgoing> resign() => _resign(mySeat);

  /// 收到对方认输。
  void onResign(int fromSeat) {
    if (fromSeat != mySeat) _resign(fromSeat);
  }

  List<LanGameOutgoing> _resign(int seat) {
    if (phase != GomokuPhase.playing || (seat != mySeat && seat != opponentSeat)) {
      return const <LanGameOutgoing>[];
    }
    resigner = seat;
    _finish(_otherSeat(seat), GomokuEndReason.resign, const <(int, int)>[]);
    // 对方认输时房间层会把消息送过来，这里只有本机认输需要自己广播。
    if (seat != mySeat) return const <LanGameOutgoing>[];
    return <LanGameOutgoing>[LanGameOutgoing(LanGameWire.pack(gomokuGameId, 'resign'))];
  }

  /// 本机点「再来一局」；双方都点过后由房主开下一局。返回待发消息。
  List<LanGameOutgoing> pressRematch() {
    if (phase != GomokuPhase.finished) return const <LanGameOutgoing>[];
    rematchReady.add(mySeat);
    final List<LanGameOutgoing> out = <LanGameOutgoing>[
      LanGameOutgoing(LanGameWire.pack(gomokuGameId, 'rematch')),
    ];
    if (isHost && rematchReady.containsAll(_seats)) out.addAll(beginAsHost());
    return out;
  }

  /// 收到对方点「再来一局」；房主在双方都点过后直接开下一局。
  List<LanGameOutgoing> onRematch(int fromSeat) {
    if (phase != GomokuPhase.finished || !_seats.contains(fromSeat)) {
      return const <LanGameOutgoing>[];
    }
    rematchReady.add(fromSeat);
    if (isHost && rematchReady.containsAll(_seats)) return beginAsHost();
    return const <LanGameOutgoing>[];
  }

  // #endregion

  /// 统一处理一条来自房间内其他座位的本游戏消息；返回需要随后发出的消息。
  List<LanGameOutgoing> onRemote(int fromSeat, Map<String, Object?> msg) {
    // 自己发的消息房间层不会回传，这里兜底防重；房间外的座位一律忽略。
    if (fromSeat == mySeat || !_seats.contains(fromSeat)) return const <LanGameOutgoing>[];
    final String? type = msg[LanGameWire.typeKey] as String?;
    switch (type) {
      case 'start':
        if (fromSeat == 0) onStart(msg);
      case 'move':
        onRemoteMove(fromSeat, LanGameWire.intOf(msg, 'r', -1), LanGameWire.intOf(msg, 'c', -1));
      case 'undo_request':
        onUndoRequest(fromSeat);
      case 'undo_accept':
        onUndoAnswer(fromSeat, true);
      case 'undo_reject':
        onUndoAnswer(fromSeat, false);
      case 'resign':
        onResign(fromSeat);
      case 'rematch':
        return onRematch(fromSeat);
    }
    return const <LanGameOutgoing>[];
  }
}
