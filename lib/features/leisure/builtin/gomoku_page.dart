// ─────────────────────────────────────────────────────────────
// 文件：lib/features/leisure/builtin/gomoku_page.dart
// 职责：五子棋页面——未开局时显示联机大厅（建房/加入/准备/开始），开局后显示木纹棋盘、
//       双方信息栏、两段式落子确认、悔棋/认输、结算与再来一局；本机动作经 LanRoomManager 广播。
// 对外入口：GomokuPage、GomokuBoardPainter。
// 取舍：规则与消息翻译全在 gomoku_domain.dart，本页只管订阅房间事件、发送待发消息和渲染；
//       页面退出即离开/解散当前房间，与 HTML 游戏页的约定一致；仅联机，不提供人机或同屏双人。
//       棋盘与棋子用 CustomPainter 一次画完，只有最新一手用部件动画弹出，兼顾观感与性能。
//       落子采用「点一下预放、再点同一处确认」，避免 15 路棋盘在手机上误触落错位置。
// ─────────────────────────────────────────────────────────────

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../lan/lan_game_lobby.dart';
import '../lan/lan_game_session.dart';
import '../lan/lan_panel.dart';
import '../lan/lan_room_manager.dart';
import 'gomoku_domain.dart';
import 'leisure_game_art.dart';

/// 五子棋页面的纸色背景与前景，按明暗模式取值；棋盘本身是「实物」不随主题翻转。
final class _GomokuPalette {
  const _GomokuPalette({
    required this.top,
    required this.bottom,
    required this.foreground,
    required this.muted,
    required this.card,
    required this.dark,
  });

  final Color top;
  final Color bottom;
  final Color foreground;
  final Color muted;

  /// 结算卡的底色。
  final Color card;
  final bool dark;

  static const _GomokuPalette paper = _GomokuPalette(
    top: Color(0xFFFAF5EA),
    bottom: Color(0xFFEFE4D0),
    foreground: Color(0xFF2B2118),
    muted: Color(0xFF7A6A57),
    card: Color(0xFFFFFBF3),
    dark: false,
  );

  static const _GomokuPalette night = _GomokuPalette(
    top: Color(0xFF2A241E),
    bottom: Color(0xFF17130F),
    foreground: Color(0xFFEDE3D4),
    muted: Color(0xFFA79A88),
    card: Color(0xFF2E2822),
    dark: true,
  );
}

/// 五子棋页面；仅联机，两人房间才能开局。
class GomokuPage extends StatefulWidget {
  /// 无参构造，页面自行订阅房间事件。
  const GomokuPage({super.key});

  @override
  State<GomokuPage> createState() => _GomokuPageState();
}

class _GomokuPageState extends State<GomokuPage> {
  final LanRoomManager _manager = LanRoomManager.instance;
  StreamSubscription<Map<String, Object?>>? _stateSub;
  StreamSubscription<LanIncomingMessage>? _msgSub;
  LanGameRoom _room = LanGameRoom.empty;
  final GomokuMatch _match = GomokuMatch();

  // 两段式落子：第一次点击只把棋子预放到交叉点，再点同一处才真正落子。
  (int, int)? _pending;

  // 面板或准备等房间操作进行中，禁用会再次触发网络操作的按钮。
  bool _busy = false;

  /// 订阅房间状态与消息，并读一次当前房间状态作为初始快照。
  @override
  void initState() {
    super.initState();
    _stateSub = _manager.stateChanges.listen(_onRoomState);
    _msgSub = _manager.messages.listen(_onMessage);
    _onRoomState(_manager.getState());
  }

  /// 取消订阅并离开/解散当前房间。
  @override
  void dispose() {
    unawaited(_stateSub?.cancel());
    unawaited(_msgSub?.cancel());
    // 退出页面即离开房间，与 HTML 游戏页的约定一致。
    unawaited(_manager.leaveRoom());
    super.dispose();
  }

  /// 房间变化：同步快照；对局中若成员变动或房间没了，对局作废回到大厅。
  void _onRoomState(Map<String, Object?> state) {
    final LanGameRoom next = LanGameRoom.fromState(state);
    final LanGameRoom prev = _room;
    final bool inGame = _match.phase != GomokuPhase.idle;
    final bool seatsChanged = !_sameSeats(prev.seats, next.seats);
    String? notice;
    if (inGame && (!next.inRoom || seatsChanged || next.mySeat != prev.mySeat)) {
      // 成员变了（或已不在房间里）累计比分作废；仅自己换座位且成员不变时保留。
      _match.abort(resetScores: seatsChanged || !next.inRoom);
      _pending = null;
      notice = !next.inRoom
          ? (next.error ?? '已离开房间，对局结束')
          : '房间成员有变化，对局已结束';
    }
    if (!next.inRoom) _busy = false;
    _room = next;
    _match.updateRoom(next);
    if (!mounted) return;
    setState(() {});
    if (notice != null) _toast(notice);
  }

  /// 收到房间消息：只处理本游戏的信封，并把状态机产生的后续消息发出去。
  void _onMessage(LanIncomingMessage message) {
    final Map<String, Object?>? msg = LanGameWire.unpack(message.data, gomokuGameId);
    if (msg == null) return;
    _flush(_match.onRemote(message.fromSeat, msg));
    // 对方落子后轮到自己，之前预放的棋子作废，避免误确认。
    if (_match.isMyTurn) _pending = null;
    if (!mounted) return;
    setState(() {});
    // 自己发出的悔棋请求有了答复，提示一下结果。
    final bool? answered = _match.lastUndoAccepted;
    if (answered != null) {
      _match.lastUndoAccepted = null;
      _toast(answered ? '对方同意了悔棋' : '对方拒绝了悔棋');
    }
  }

  /// 把状态机返回的消息交给房间层发出；定向消息按座位私发。
  void _flush(List<LanGameOutgoing> messages) {
    for (final LanGameOutgoing m in messages) {
      _manager.send(m.data, to: m.to);
    }
  }

  /// 打开局域网面板：五子棋固定两人房，昵称留空时按座位自动编号。
  Future<void> _openPanel() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await LanRoomPanel.show(context, maxPlayers: 2, initialName: '');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 非房主切换准备状态。
  Future<void> _toggleReady() async {
    final LanGamePlayer? me = _room.me;
    if (me == null || _busy) return;
    setState(() => _busy = true);
    try {
      await _manager.setReady(!me.ready);
    } catch (error) {
      _toast('准备状态更新失败：$error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 房主开始对战：广播开局并进入对局。
  void _start() {
    final List<LanGameOutgoing> out = _match.beginAsHost();
    if (out.isEmpty) return;
    _flush(out);
    setState(() {});
  }

  /// 房主复制邀请文本。
  Future<void> _copyInvite() async {
    final String? invite = _room.inviteText;
    if (invite == null || invite.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: invite));
    _toast('邀请文本已复制，发给同一 Wi-Fi 下的好友');
  }

  /// 点击棋盘：把点击位置换算成最近的交叉点，走两段式落子。
  void _onBoardTap(Offset local, double side) {
    final (double pad, double cell) = GomokuBoardPainter.metrics(side);
    final int col = ((local.dx - pad) / cell).round();
    final int row = ((local.dy - pad) / cell).round();
    // 离最近交叉点超过半格说明点在棋盘边沿，忽略。
    if (!GomokuLogic.inBounds(row, col)) return;
    if (_match.phase != GomokuPhase.playing) return;
    if (!_match.isMyTurn) {
      _toast('还没轮到你落子');
      return;
    }
    // 点在已有棋子的位置：清掉预放并忽略。
    if (_match.board[GomokuLogic.indexOf(row, col)] != 0) {
      if (_pending != null) setState(() => _pending = null);
      return;
    }
    // 再点同一处确认落子；点别处则移动预放的棋子。
    if (_pending == (row, col)) {
      setState(() => _pending = null);
      _flush(_match.placeLocal(row, col));
    } else {
      setState(() => _pending = (row, col));
    }
  }

  /// 请求悔棋；没有可悔的棋或已有请求挂起时提示原因。
  void _undo() {
    final List<LanGameOutgoing> out = _match.requestUndo();
    if (out.isEmpty) {
      _toast(_match.undoRequester != null ? '已有悔棋请求在等待答复' : '你还没有落过子');
      return;
    }
    _flush(out);
    setState(() {});
  }

  /// 答复对方的悔棋请求。
  void _answerUndo(bool accept) {
    _flush(_match.answerUndo(accept));
    setState(() {});
  }

  /// 认输：弹确认框，确认后广播认输并结算。
  Future<void> _resign() async {
    if (_match.phase != GomokuPhase.playing) return;
    final bool? ok = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: const Text('认输？'),
        content: const Text('认输后本局判对方获胜，累计比分也会记上一局。'),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('继续下棋'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('认输'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    _flush(_match.resign());
    setState(() {});
  }

  /// 再来一局：双方都点过后由房主开下一局。
  void _rematch() {
    _flush(_match.pressRematch());
    setState(() {});
  }

  /// 底部简短提示；页面已卸载时忽略。
  void _toast(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  /// 页面：暖纸色渐变背景，未开局显示大厅，开局后显示对局。
  @override
  Widget build(BuildContext context) {
    final bool dark = Theme.of(context).brightness == Brightness.dark;
    final _GomokuPalette palette = dark ? _GomokuPalette.night : _GomokuPalette.paper;
    final bool inGame = _match.phase != GomokuPhase.idle;
    return Scaffold(
      backgroundColor: palette.top,
      appBar: AppBar(
        backgroundColor: palette.top,
        foregroundColor: palette.foreground,
        title: const Text('五子棋'),
        actions: <Widget>[
          IconButton(
            tooltip: '联机面板',
            onPressed: _openPanel,
            icon: const Icon(Icons.wifi_tethering),
          ),
        ],
      ),
      body: DecoratedBox(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: <Color>[palette.top, palette.bottom],
          ),
        ),
        child: AnimatedSwitcher(
          duration: const Duration(milliseconds: 260),
          child: inGame
              ? _buildGame(context, palette)
              : LanGameLobby(
                  key: const ValueKey<String>('lobby'),
                  gameTitle: '五子棋',
                  tagline: '双人局域网对战 · 黑先 · 无禁手',
                  requiredPlayers: 2,
                  room: _room,
                  cover: GomokuCoverPainter(dark: dark),
                  seatColors: const <Color>[Color(0xFF3A3A3A), Color(0xFF8C8A80)],
                  rules: const <String>[
                    '房主建房后发邀请给好友，好友加入并准备即可开局',
                    '黑棋先手，先连成五子者胜，无禁手',
                    '每局黑白轮换；支持悔棋请求、认输与再来一局',
                  ],
                  busy: _busy,
                  onOpenPanel: _openPanel,
                  onStart: _start,
                  onReady: _toggleReady,
                  onCopyInvite: _copyInvite,
                ),
        ),
      ),
    );
  }

  /// 对局视图：对方信息栏、棋盘、状态条、己方信息栏、操作按钮，结算时叠一层结果卡。
  Widget _buildGame(BuildContext context, _GomokuPalette palette) {
    final GomokuMatch m = _match;
    final int opponent = m.opponentSeat;
    final bool playing = m.phase == GomokuPhase.playing;
    final Widget table = SafeArea(
      child: Column(
        children: <Widget>[
          // 对方栏、棋盘、状态条、己方栏作为一个整体垂直居中，留白平均分在上下两侧，
          // 而不是让棋盘孤零零地悬在两块空白中间。
          Expanded(
            child: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  _PlayerBar(
                    name: opponent >= 0 ? m.nameOf(opponent) : '对手',
                    stone: m.stoneOf(opponent),
                    role: '对手',
                    active: playing && m.turnSeat == opponent,
                    palette: palette,
                  ),
                  LayoutBuilder(
                    builder: (BuildContext context, BoxConstraints constraints) =>
                        _buildBoard(constraints, palette),
                  ),
                  _buildStatusBar(palette),
                  _PlayerBar(
                    name: m.mySeat >= 0 ? m.nameOf(m.mySeat) : '我',
                    stone: m.myStone,
                    role: '我',
                    active: playing && m.turnSeat == m.mySeat,
                    palette: palette,
                  ),
                ],
              ),
            ),
          ),
          _buildActions(palette),
        ],
      ),
    );
    return KeyedSubtree(
      key: const ValueKey<String>('game'),
      child: Stack(
        children: <Widget>[
          table,
          if (m.phase == GomokuPhase.finished) _buildResultOverlay(palette),
        ],
      ),
    );
  }

  /// 棋盘：取可用宽高中较小的一边，整块棋盘连同边距都在屏内。
  Widget _buildBoard(BoxConstraints constraints, _GomokuPalette palette) {
    final double side = math.min(constraints.maxWidth - 16, constraints.maxHeight - 12);
    final GomokuMatch m = _match;
    final GomokuMove? last = m.lastMove;
    final (double pad, double cell) = GomokuBoardPainter.metrics(side);
    final double diameter = cell * 0.91;
    return SizedBox(
      width: side,
      height: side,
      child: Stack(
        // 棋盘绘制与点击层都没有子节点，必须撑满整块棋盘，否则宽松约束下尺寸会塌成 0。
        fit: StackFit.expand,
        children: <Widget>[
          CustomPaint(
            painter: GomokuBoardPainter(
              board: m.board,
              // 最新一手的棋子交给上面的动画部件画，绘制器跳过它避免重影。
              skipIndex: last == null ? -1 : GomokuLogic.indexOf(last.row, last.col),
              winLine: m.winLine,
              pending: _pending,
              pendingStone: m.myStone,
              dark: palette.dark,
            ),
          ),
          if (last != null)
            _LastStone(
              key: ValueKey<int>(m.moveCount),
              stone: m.stoneOf(last.seat),
              center: Offset(pad + last.col * cell, pad + last.row * cell),
              diameter: diameter,
            ),
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapUp: (TapUpDetails details) => _onBoardTap(details.localPosition, side),
          ),
        ],
      ),
    );
  }

  /// 棋盘与己方信息栏之间的状态条：轮到谁、预放提示，或对方的悔棋请求（带同意/拒绝）。
  Widget _buildStatusBar(_GomokuPalette palette) {
    final GomokuMatch m = _match;
    final int? requester = m.undoRequester;
    final Widget child;
    if (requester != null && requester != m.mySeat) {
      // 对方请求悔棋：给两个按钮，答复前不能再落子。
      child = Row(
        children: <Widget>[
          Expanded(
            child: Text(
              '对方请求悔棋一步',
              style: TextStyle(color: palette.foreground, fontWeight: FontWeight.w600),
            ),
          ),
          TextButton(
            onPressed: () => _answerUndo(false),
            child: const Text('拒绝'),
          ),
          FilledButton.tonal(
            onPressed: () => _answerUndo(true),
            child: const Text('同意'),
          ),
        ],
      );
    } else if (requester != null) {
      child = Text(
        '已请求悔棋，等待对方答复…',
        style: TextStyle(color: palette.muted),
      );
    } else if (m.phase == GomokuPhase.playing) {
      // 轮到谁由两侧的回合胶囊提示，这里只放棋谱信息：预放提示，或最后落子与已落子数。
      child = _pending != null
          ? Text(
              '再点一次确认落子',
              style: const TextStyle(
                color: GomokuArt.markColor,
                fontWeight: FontWeight.w600,
              ),
            )
          : Row(
              children: <Widget>[
                Icon(Icons.my_location, size: 14, color: palette.muted),
                const SizedBox(width: 5),
                Text(
                  '最后落子 ${_coordLabel(m.lastMove)}',
                  style: TextStyle(color: palette.muted),
                ),
                const Spacer(),
                Text(
                  '已落 ${m.moveCount} 子',
                  style: TextStyle(color: palette.muted),
                ),
              ],
            );
    } else {
      child = Text(_endSummary(m), style: TextStyle(color: palette.muted));
    }
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: SizedBox(height: 48, child: Align(alignment: Alignment.centerLeft, child: child)),
    );
  }

  /// 操作按钮：悔棋与认输，只在落子阶段可用。
  Widget _buildActions(_GomokuPalette palette) {
    final bool playing = _match.phase == GomokuPhase.playing;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
      child: Row(
        children: <Widget>[
          Expanded(
            child: OutlinedButton.icon(
              onPressed: playing && _match.canRequestUndo ? _undo : null,
              icon: const Icon(Icons.undo, size: 18),
              label: const Text('悔棋'),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: OutlinedButton.icon(
              onPressed: playing ? _resign : null,
              style: OutlinedButton.styleFrom(foregroundColor: palette.foreground),
              icon: const Icon(Icons.flag_outlined, size: 18),
              label: const Text('认输'),
            ),
          ),
        ],
      ),
    );
  }

  /// 结算遮罩：结果卡显示胜负原因、累计比分与再来一局按钮。
  Widget _buildResultOverlay(_GomokuPalette palette) {
    final GomokuMatch m = _match;
    final bool draw = m.isDraw;
    final bool iWon = m.iWon;
    final int opponent = m.opponentSeat;
    final int myWins = m.wins[m.mySeat] ?? 0;
    final int opWins = opponent >= 0 ? (m.wins[opponent] ?? 0) : 0;
    final bool ready = m.rematchReady.contains(m.mySeat);
    return Positioned.fill(
      child: ColoredBox(
        color: const Color(0x66000000),
        child: Center(
          child: Container(
            width: 304,
            padding: const EdgeInsets.fromLTRB(22, 24, 22, 22),
            decoration: BoxDecoration(
              color: palette.card,
              borderRadius: BorderRadius.circular(20),
              border: Border.all(color: GomokuArt.goldColor.withValues(alpha: 0.6), width: 1.2),
              boxShadow: const <BoxShadow>[
                BoxShadow(blurRadius: 28, color: Color(0x59000000)),
              ],
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                SizedBox(
                  width: 76,
                  height: 76,
                  child: CustomPaint(
                    // 胜方棋子套金环；平局显示黑白双子里的黑子。
                    painter: _StonePainter(
                      stone: draw || m.winnerSeat == null
                          ? GomokuStone.black
                          : m.stoneOf(m.winnerSeat!),
                      ring: !draw,
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                Text(
                  draw ? '平局' : (iWon ? '你赢了' : '你输了'),
                  style: TextStyle(
                    fontSize: 26,
                    fontWeight: FontWeight.w800,
                    color: iWon && !draw ? GomokuArt.goldColor : palette.foreground,
                  ),
                ),
                const SizedBox(height: 4),
                Text(_endSummary(m), style: TextStyle(color: palette.muted, fontSize: 13)),
                const SizedBox(height: 16),
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: <Widget>[
                    _ScoreSide(
                      name: m.mySeat >= 0 ? m.nameOf(m.mySeat) : '我',
                      wins: myWins,
                      stone: m.myStone,
                      align: TextAlign.right,
                      palette: palette,
                    ),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 14),
                      child: Text(
                        '$myWins : $opWins',
                        style: TextStyle(
                          fontSize: 30,
                          fontWeight: FontWeight.w800,
                          color: palette.foreground,
                          fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
                        ),
                      ),
                    ),
                    _ScoreSide(
                      name: opponent >= 0 ? m.nameOf(opponent) : '对手',
                      wins: opWins,
                      stone: opponent >= 0 ? m.stoneOf(opponent) : GomokuStone.white,
                      align: TextAlign.left,
                      palette: palette,
                    ),
                  ],
                ),
                const SizedBox(height: 18),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton.icon(
                    onPressed: ready ? null : _rematch,
                    icon: Icon(ready ? Icons.hourglass_top : Icons.replay, size: 18),
                    label: Text(ready ? '等待对方再来一局…' : '再来一局'),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 落子的棋谱坐标：列用 A～O、行用 15～1（上大下小），没有落子时显示破折号。
  String _coordLabel(GomokuMove? move) {
    if (move == null) return '—';
    final String col = String.fromCharCode(0x41 + move.col);
    return '$col${GomokuLogic.size - move.row}';
  }

  /// 一句话结束原因。
  String _endSummary(GomokuMatch m) => switch (m.endReason) {
    GomokuEndReason.five => '${m.stoneOf(m.winnerSeat ?? 0).label}五连获胜',
    GomokuEndReason.resign => m.resigner == m.mySeat ? '你认输了' : '对方认输',
    GomokuEndReason.draw => '棋盘下满，无人连五',
    GomokuEndReason.none => '',
  };
}

/// 比较两个座位列表是否相同（顺序无关）。
bool _sameSeats(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  final Set<int> set = a.toSet();
  return set.length == b.length && set.containsAll(b);
}

/// 玩家信息栏：棋子图标、昵称、执子颜色与回合指示。
class _PlayerBar extends StatelessWidget {
  /// 构造：[active] 为 true 表示轮到该玩家落子。
  const _PlayerBar({
    required this.name,
    required this.stone,
    required this.role,
    required this.active,
    required this.palette,
  });

  final String name;
  final GomokuStone stone;
  final String role;
  final bool active;
  final _GomokuPalette palette;

  @override
  Widget build(BuildContext context) {
    final bool mine = role == '我';
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 6, 16, 6),
      child: Row(
        children: <Widget>[
          SizedBox(
            width: 26,
            height: 26,
            child: CustomPaint(painter: _StonePainter(stone: stone)),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Text(
                  name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w700,
                    color: palette.foreground,
                  ),
                ),
                Text(
                  '$role · 执${stone == GomokuStone.black ? '黑' : '白'}',
                  style: TextStyle(fontSize: 12, color: palette.muted),
                ),
              ],
            ),
          ),
          _TurnPill(active: active, mine: mine, palette: palette),
        ],
      ),
    );
  }
}

/// 回合指示：轮到该玩家时显示朱红胶囊与呼吸圆点，否则显示灰色的「等待中」。
class _TurnPill extends StatefulWidget {
  /// 构造：[mine] 决定文案是「轮到你」还是「对方」。
  const _TurnPill({
    required this.active,
    required this.mine,
    required this.palette,
  });

  final bool active;
  final bool mine;
  final _GomokuPalette palette;

  @override
  State<_TurnPill> createState() => _TurnPillState();
}

class _TurnPillState extends State<_TurnPill> with SingleTickerProviderStateMixin {
  late final AnimationController _pulse = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 900),
  )..repeat(reverse: true);

  @override
  void dispose() {
    _pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final _GomokuPalette palette = widget.palette;
    if (!widget.active) {
      return Text(
        '等待中',
        style: TextStyle(fontSize: 12, color: palette.muted.withValues(alpha: 0.8)),
      );
    }
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: GomokuArt.markColor,
        borderRadius: BorderRadius.circular(999),
        boxShadow: <BoxShadow>[
          BoxShadow(color: GomokuArt.markColor.withValues(alpha: 0.35), blurRadius: 10),
        ],
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          // 呼吸圆点：透明度在 0.4～1 之间往复。
          FadeTransition(
            opacity: Tween<double>(begin: 0.4, end: 1).animate(_pulse),
            child: Container(
              width: 7,
              height: 7,
              decoration: const BoxDecoration(color: Colors.white, shape: BoxShape.circle),
            ),
          ),
          const SizedBox(width: 6),
          Text(
            widget.mine ? '轮到你落子' : '对方落子中',
            style: const TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w700,
              color: Colors.white,
            ),
          ),
        ],
      ),
    );
  }
}

/// 最新一手的棋子：以落点为中心从 30% 弹性放大到原尺寸。
class _LastStone extends StatelessWidget {
  /// 构造：[center] 为交叉点在棋盘部件内的坐标。
  const _LastStone({
    super.key,
    required this.stone,
    required this.center,
    required this.diameter,
  });

  final GomokuStone stone;
  final Offset center;
  final double diameter;

  @override
  Widget build(BuildContext context) {
    return Positioned(
      left: center.dx - diameter / 2,
      top: center.dy - diameter / 2,
      width: diameter,
      height: diameter,
      child: TweenAnimationBuilder<double>(
        tween: Tween<double>(begin: 0.3, end: 1),
        duration: const Duration(milliseconds: 200),
        curve: Curves.easeOutBack,
        builder: (BuildContext context, double t, Widget? child) =>
            Transform.scale(scale: t, child: child),
        child: CustomPaint(painter: _StonePainter(stone: stone, mark: true)),
      ),
    );
  }
}

/// 单颗棋子绘制：投影 + 棋子，可选金环（结算卡里标注胜方）与最后一手的朱红点。
class _StonePainter extends CustomPainter {
  /// 构造：[ring] 为 true 时在棋子外画一圈金环；[mark] 为 true 时在棋子中心点一个朱红点。
  const _StonePainter({required this.stone, this.ring = false, this.mark = false});

  final GomokuStone stone;
  final bool ring;

  /// 是否标注为最后一手。
  final bool mark;

  @override
  void paint(Canvas canvas, Size size) {
    final Offset center = size.center(Offset.zero);
    final double radius = size.shortestSide / 2 * (ring ? 0.82 : 0.9);
    final Path shadow = Path();
    GomokuArt.addStoneShadow(shadow, center, radius);
    canvas.drawPath(
      shadow,
      Paint()
        ..color = Colors.black.withValues(alpha: 0.3)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 3),
    );
    GomokuArt.paintStone(canvas, center, radius, stone.code);
    // 最后一手的朱红点压在棋子正中，黑白棋子上都看得清。
    if (mark) {
      canvas.drawCircle(center, radius * 0.24, Paint()..color = GomokuArt.markColor);
    }
    if (ring) {
      canvas.drawCircle(
        center,
        radius * 1.12,
        Paint()
          ..color = GomokuArt.goldColor
          ..style = PaintingStyle.stroke
          ..strokeWidth = 3,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _StonePainter oldDelegate) =>
      oldDelegate.stone != stone || oldDelegate.ring != ring || oldDelegate.mark != mark;
}

/// 结算卡里比分两侧的玩家名、棋子与胜局数。
class _ScoreSide extends StatelessWidget {
  /// 构造：[align] 为对该侧的对齐方向，让两侧都朝中间的比分靠拢。
  const _ScoreSide({
    required this.name,
    required this.wins,
    required this.stone,
    required this.align,
    required this.palette,
  });

  final String name;
  final int wins;
  final GomokuStone stone;
  final TextAlign align;
  final _GomokuPalette palette;

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: align == TextAlign.right
          ? CrossAxisAlignment.end
          : CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          name,
          style: TextStyle(fontSize: 12, color: palette.muted),
          textAlign: align,
        ),
        const SizedBox(height: 2),
        Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            if (align == TextAlign.right) ...<Widget>[
              Text('$wins 胜', style: TextStyle(fontSize: 12, color: palette.foreground)),
              const SizedBox(width: 4),
            ],
            SizedBox(
              width: 16,
              height: 16,
              child: CustomPaint(painter: _StonePainter(stone: stone)),
            ),
            if (align == TextAlign.left) ...<Widget>[
              const SizedBox(width: 4),
              Text('$wins 胜', style: TextStyle(fontSize: 12, color: palette.foreground)),
            ],
          ],
        ),
      ],
    );
  }
}

/// 棋盘绘制器：木纹底板、网格与星位、所有棋子（可跳过最新一手）、胜利连线、预放棋子。
class GomokuBoardPainter extends CustomPainter {
  /// 构造：[skipIndex] 为交给动画部件画的棋子下标，-1 表示不跳过；[pendingStone] 为预放棋子的颜色。
  GomokuBoardPainter({
    required this.board,
    required this.skipIndex,
    required this.winLine,
    required this.pending,
    required this.pendingStone,
    required this.dark,
  });

  final List<int> board;
  final int skipIndex;
  final List<(int, int)> winLine;
  final (int, int)? pending;

  /// 预放棋子的颜色（本机执子）。
  final GomokuStone pendingStone;
  final bool dark;

  /// 棋盘边距与格距：边距取边长的 5.5%，网格正好铺满剩余宽度。
  static (double pad, double cell) metrics(double side) {
    final double pad = side * 0.055;
    return (pad, (side - pad * 2) / (GomokuLogic.size - 1));
  }

  @override
  void paint(Canvas canvas, Size size) {
    final int n = GomokuLogic.size;
    final double side = size.shortestSide;
    final (double pad, double cell) = metrics(side);
    Offset at(int r, int c) => Offset(pad + c * cell, pad + r * cell);
    final bool finished = winLine.isNotEmpty;

    GomokuArt.paintWood(canvas, Offset.zero & size, dark, radius: side * 0.035);

    // 网格线与略粗的外框。
    final Paint line = Paint()
      ..color = GomokuArt.lineColor.withValues(alpha: 0.9)
      ..strokeWidth = math.max(1, cell * 0.045)
      ..strokeCap = StrokeCap.round;
    for (int i = 0; i < n; i++) {
      canvas.drawLine(at(0, i), at(n - 1, i), line);
      canvas.drawLine(at(i, 0), at(i, n - 1), line);
    }
    // 外框比网格线略粗；必须显式设成描边，默认的填充会把整块网格盖成实心色块。
    final Paint frame = Paint()
      ..color = GomokuArt.lineColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = math.max(1.2, cell * 0.07);
    canvas.drawRect(Rect.fromPoints(at(0, 0), at(n - 1, n - 1)), frame);
    // 星位：四个角星加天元。
    final Paint star = Paint()..color = GomokuArt.lineColor;
    for (final (int r, int c) in const <(int, int)>[(3, 3), (3, 11), (7, 7), (11, 3), (11, 11)]) {
      canvas.drawCircle(at(r, c), cell * 0.1, star);
    }

    // 坐标标注用细小号字压在棋盘留白里，颜色比网格线淡一档，只作参照不抢棋子。
    final TextStyle labelStyle = TextStyle(
      color: GomokuArt.lineColor.withValues(alpha: 0.62),
      fontSize: math.max(7, cell * 0.34),
      height: 1,
      fontWeight: FontWeight.w600,
    );
    final TextPainter label = TextPainter(
      text: TextSpan(text: '', style: labelStyle),
      textDirection: TextDirection.ltr,
    );
    for (int i = 0; i < n; i++) {
      // 列：A～O 居中写在每条竖线正上方；行：15～1 居中写在每条横线左侧。
      label.text = TextSpan(text: String.fromCharCode(0x41 + i), style: labelStyle);
      label.layout();
      label.paint(canvas, Offset(at(0, i).dx - label.width / 2, pad - 6 - label.height));
      label.text = TextSpan(text: '${n - i}', style: labelStyle);
      label.layout();
      label.paint(canvas, Offset(pad - 7 - label.width, at(i, 0).dy - label.height / 2));
    }

    // 胜利连线压在棋子下面，只在棋子之间的空隙里露出。
    if (finished) {
      canvas.drawLine(
        at(winLine.first.$1, winLine.first.$2),
        at(winLine.last.$1, winLine.last.$2),
        Paint()
          ..color = GomokuArt.goldColor.withValues(alpha: 0.95)
          ..strokeWidth = cell * 0.16
          ..strokeCap = StrokeCap.round,
      );
    }

    // 所有棋子的投影合成一条路径一次模糊画出，比逐颗模糊省得多。
    final Path shadows = Path();
    for (int r = 0; r < n; r++) {
      for (int c = 0; c < n; c++) {
        if (board[GomokuLogic.indexOf(r, c)] == 0) continue;
        GomokuArt.addStoneShadow(shadows, at(r, c), cell * 0.455);
      }
    }
    final (int, int)? p = pending;
    if (p != null) GomokuArt.addStoneShadow(shadows, at(p.$1, p.$2), cell * 0.455);
    canvas.drawPath(
      shadows,
      Paint()
        ..color = Colors.black.withValues(alpha: 0.3)
        ..maskFilter = MaskFilter.blur(BlurStyle.normal, cell * 0.1),
    );

    // 棋子：分出胜负后不在连线上的棋子整体变暗，突出获胜的五连。
    final Set<(int, int)> lineCells = winLine.toSet();
    for (int r = 0; r < n; r++) {
      for (int c = 0; c < n; c++) {
        final int index = GomokuLogic.indexOf(r, c);
        final int value = board[index];
        if (value == 0 || index == skipIndex) continue;
        GomokuArt.paintStone(
          canvas,
          at(r, c),
          cell * 0.455,
          value,
          alpha: finished && !lineCells.contains((r, c)) ? 0.42 : 1,
        );
      }
    }

    // 胜利棋子外套金环。
    if (finished) {
      for (final (int r, int c) in winLine) {
        canvas.drawCircle(
          at(r, c),
          cell * 0.5,
          Paint()
            ..color = GomokuArt.goldColor
            ..style = PaintingStyle.stroke
            ..strokeWidth = cell * 0.075,
        );
      }
    }

    // 预放的棋子：半透明的本机棋子加一圈朱红环，提示还没真正落下。
    if (p != null) {
      final Offset center = at(p.$1, p.$2);
      GomokuArt.paintStone(canvas, center, cell * 0.455, pendingStone.code, alpha: 0.55);
      canvas.drawCircle(
        center,
        cell * 0.5,
        Paint()
          ..color = GomokuArt.markColor
          ..style = PaintingStyle.stroke
          ..strokeWidth = math.max(1.2, cell * 0.07),
      );
    }
  }

  @override
  bool shouldRepaint(covariant GomokuBoardPainter oldDelegate) =>
      oldDelegate.board != board ||
      oldDelegate.skipIndex != skipIndex ||
      oldDelegate.winLine != winLine ||
      oldDelegate.pending != pending ||
      oldDelegate.dark != dark;
}
