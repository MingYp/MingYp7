// ─────────────────────────────────────────────────────────────
// 文件：lib/features/leisure/builtin/doudizhu_page.dart
// 职责：斗地主页面——整页横屏。未开局时显示联机大厅（建房/加入/准备/开始），开局后显示绿绒牌桌，
//       构图参照欢乐斗地主：两位对手的头像块在左上/右上角，底牌在顶部居中，三家出的牌围在桌面
//       中部，叫分/出牌按钮在手牌上方居中，大手牌整屏居中贴底，左下角是自己的头像块，
//       右下角是局数与倍数；
//       本机动作经 LanRoomManager 广播。
// 对外入口：DoudizhuPage。
// 取舍：规则与消息翻译全在 doudizhu_domain.dart，本页只管订阅房间事件、发送待发消息和渲染；
//       页面退出即离开/解散当前房间，与 HTML 游戏页的约定一致；仅联机，不提供电脑对手。
//       进入页面请求横屏、退出恢复竖屏，做法与上网「整页横屏全屏」一致；系统拒绝转屏时
//       按宽高自适应退回竖屏排布。牌桌是「实物」，配色固定不随主题翻转；大厅沿用全局主题。
//       牌桌上不放标题栏，返回与联机面板是浮在顶角的两个圆钮，把整屏留给牌桌。
// ─────────────────────────────────────────────────────────────

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../lan/lan_game_lobby.dart';
import '../lan/lan_game_session.dart';
import '../lan/lan_panel.dart';
import '../lan/lan_room_manager.dart';
import 'doudizhu_domain.dart';
import 'leisure_game_art.dart';
import 'playing_card.dart';

/// 三个座位的头像色（下标即座位号），在绿绒上互相区分。
const List<Color> _seatColors = <Color>[
  Color(0xFF4F8FD8),
  Color(0xFFE0784A),
  Color(0xFFA47AE3),
];

/// 取某座位的头像色；座位越界时退回第一个颜色。
Color _seatColor(int seat) =>
    _seatColors[seat >= 0 && seat < _seatColors.length ? seat : 0];

/// 带正负号的积分文字。
String _signed(int value) => value > 0 ? '+$value' : '$value';

/// 比较两个座位列表是否相同（顺序无关）。
bool _sameSeats(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  final Set<int> set = a.toSet();
  return set.length == b.length && set.containsAll(b);
}

/// 斗地主页面；仅联机，三人房间才能开局，整页横屏。
class DoudizhuPage extends StatefulWidget {
  /// 无参构造，页面自行订阅房间事件。
  const DoudizhuPage({super.key});

  @override
  State<DoudizhuPage> createState() => _DoudizhuPageState();
}

class _DoudizhuPageState extends State<DoudizhuPage> {
  final LanRoomManager _manager = LanRoomManager.instance;
  StreamSubscription<Map<String, Object?>>? _stateSub;
  StreamSubscription<LanIncomingMessage>? _msgSub;
  LanGameRoom _room = LanGameRoom.empty;

  // 洗牌随机源只在房主发牌时用到。
  final DoudizhuMatch _match = DoudizhuMatch(nextInt: math.Random.secure().nextInt);

  // 当前点选的手牌编号。
  final Set<int> _selected = <int>{};

  // 提示轮换：记上一次提示的牌与序号，连点「提示」依次换下一套。
  List<int>? _hintCards;
  int _hintIndex = -1;

  // 面板或准备等房间操作进行中，禁用会再次触发网络操作的按钮。
  bool _busy = false;

  /// 订阅房间状态与消息、读一次房间快照，并请求横屏。
  @override
  void initState() {
    super.initState();
    // 斗地主整页横屏：进入即请求，退出在 dispose 里恢复竖屏。
    unawaited(_setLandscape(true));
    _stateSub = _manager.stateChanges.listen(_onRoomState);
    _msgSub = _manager.messages.listen(_onMessage);
    _onRoomState(_manager.getState());
  }

  /// 取消订阅、恢复竖屏并离开/解散当前房间。
  @override
  void dispose() {
    unawaited(_stateSub?.cancel());
    unawaited(_msgSub?.cancel());
    unawaited(_setLandscape(false));
    // 退出页面即离开房间，与 HTML 游戏页的约定一致。
    unawaited(_manager.leaveRoom());
    super.dispose();
  }

  /// 请求横屏或恢复竖屏；系统不允许改方向时忽略，页面按实际宽高自适应排布。
  Future<void> _setLandscape(bool on) async {
    try {
      await SystemChrome.setPreferredOrientations(
        on
            ? const <DeviceOrientation>[DeviceOrientation.landscapeLeft, DeviceOrientation.landscapeRight]
            : const <DeviceOrientation>[DeviceOrientation.portraitUp],
      );
    } catch (_) {
      // 拿不到方向控制权时保持当前方向，布局会按宽高自行选择横屏或竖屏排法。
    }
  }

  /// 房间变化：同步快照；对局中若成员变动或房间没了，对局作废回到大厅。
  void _onRoomState(Map<String, Object?> state) {
    final LanGameRoom next = LanGameRoom.fromState(state);
    final LanGameRoom prev = _room;
    final bool inGame = _match.phase != DdzPhase.idle || _match.awaitingDeal;
    final bool seatsChanged = !_sameSeats(prev.seats, next.seats);
    String? notice;
    if (inGame && (!next.inRoom || seatsChanged || next.mySeat != prev.mySeat)) {
      // 成员变了（或已不在房间里）累计积分作废；仅自己换座位且成员不变时保留。
      _match.abort(resetScores: seatsChanged || !next.inRoom);
      _clearSelection();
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
    final Map<String, Object?>? msg = LanGameWire.unpack(message.data, doudizhuGameId);
    if (msg == null) return;
    final int roundBefore = _match.roundNumber;
    _flush(_match.onRemote(message.fromSeat, msg));
    // 新一局发牌后清掉上一局残留的选牌与提示。
    if (_match.roundNumber != roundBefore) _clearSelection();
    if (!mounted) return;
    setState(() {});
  }

  /// 清空点选与提示轮换状态。
  void _clearSelection() {
    _selected.clear();
    _hintCards = null;
    _hintIndex = -1;
  }

  /// 把状态机返回的消息交给房间层发出；定向消息按座位私发。
  void _flush(List<LanGameOutgoing> messages) {
    for (final LanGameOutgoing m in messages) {
      _manager.send(m.data, to: m.to);
    }
  }

  /// 打开局域网面板：斗地主固定三人房，昵称留空时按座位自动编号。
  Future<void> _openPanel() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await LanRoomPanel.show(context, maxPlayers: 3, initialName: '');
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

  /// 房主开始对战：广播开局并发牌。
  void _start() {
    final List<LanGameOutgoing> out = _match.startAsHost();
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

  /// 点一张手牌：选中或取消选中；只在对局出牌阶段可点。
  void _toggleCard(int id) {
    if (_match.phase != DdzPhase.playing) return;
    setState(() {
      if (!_selected.remove(id)) _selected.add(id);
    });
  }

  /// 叫分（0 表示不叫）。
  void _bid(int points) {
    final List<LanGameOutgoing> out = _match.bidLocal(points);
    if (out.isEmpty) return;
    _flush(out);
    setState(() {});
  }

  /// 出牌：按手牌顺序取出生效的选牌，校验不过就说明原因。
  void _play() {
    if (!_match.isMyTurn) {
      _toast('还没轮到你出牌');
      return;
    }
    final List<int> ids = <int>[
      for (final DdzCard c in _match.myHand)
        if (_selected.contains(c.id)) c.id,
    ];
    final List<LanGameOutgoing> out = _match.playLocal(ids);
    if (out.isEmpty) {
      _toast(_match.lastPlay == null ? '选中的牌不是合法牌型' : '这手牌压不过上家，换一手试试');
      return;
    }
    _flush(out);
    setState(_clearSelection);
  }

  /// 不出。
  void _pass() {
    final List<LanGameOutgoing> out = _match.passLocal();
    if (out.isEmpty) return;
    _flush(out);
    setState(_clearSelection);
  }

  /// 提示：列出能大过上家的方案，连点依次轮换并自动选牌。
  void _hint() {
    if (!_match.isMyTurn) {
      _toast('还没轮到你出牌');
      return;
    }
    final List<List<int>> options = DdzLogic.findBeats(_match.myHand, _match.lastPlay?.combo);
    if (options.isEmpty) {
      _toast('没有能大过的牌，只能不出');
      return;
    }
    // 上次的提示还留在手里就连点换下一套；玩家自己改过选牌则从头提示。
    final List<int>? lastHint = _hintCards;
    final bool unchanged =
        lastHint != null && _selected.length == lastHint.length && _selected.containsAll(lastHint);
    _hintIndex = unchanged ? (_hintIndex + 1) % options.length : 0;
    _hintCards = options[_hintIndex];
    setState(() {
      _selected
        ..clear()
        ..addAll(_hintCards!);
    });
  }

  /// 下一局：三家都点过后由房主重新发牌。
  void _next() {
    _flush(_match.pressNext());
    setState(() {});
  }

  /// 底部简短提示；页面已卸载时忽略。
  void _toast(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  /// 页面：大厅沿用全局主题与标题栏；上桌后不放标题栏，整屏是绿绒牌桌，返回与联机面板浮在顶角。
  @override
  Widget build(BuildContext context) {
    final bool atTable = _match.phase != DdzPhase.idle || _match.awaitingDeal;
    return Scaffold(
      backgroundColor: atTable ? DoudizhuFelt.bottom : null,
      appBar: atTable
          ? null
          : AppBar(
              title: const Text('斗地主'),
              actions: <Widget>[
                IconButton(
                  tooltip: '联机面板',
                  onPressed: _openPanel,
                  icon: const Icon(Icons.wifi_tethering),
                ),
              ],
            ),
      body: AnimatedSwitcher(
        duration: const Duration(milliseconds: 260),
        child: atTable
            ? AnnotatedRegion<SystemUiOverlayStyle>(
                key: const ValueKey<String>('table'),
                // 牌桌是深绿底，状态栏与导航栏图标用浅色。
                value: SystemUiOverlayStyle.light.copyWith(
                  statusBarColor: Colors.transparent,
                  systemNavigationBarColor: Colors.transparent,
                  systemNavigationBarIconBrightness: Brightness.light,
                ),
                child: CustomPaint(
                  painter: const DoudizhuFeltPainter(),
                  child: _buildTable(context),
                ),
              )
            : LanGameLobby(
                key: const ValueKey<String>('lobby'),
                gameTitle: '斗地主',
                tagline: '三人局域网对战 · 经典叫分制',
                requiredPlayers: 3,
                room: _room,
                cover: const DoudizhuCoverPainter(),
                seatColors: const <Color>[Color(0xFF4F6F96), Color(0xFF2B8656), Color(0xFFB26A34)],
                rules: const <String>[
                  '房主建房后发邀请给两位好友，人到齐并准备后开局',
                  '依次叫 1 / 2 / 3 分或不叫，最高者当地主并拿 3 张底牌',
                  '三家都不叫则重新发牌；每局由上局赢家先叫分',
                  '炸弹、王炸、春天各翻一倍；地主按农民两倍结算',
                  '三家都点「下一局」后重新发牌，积分在房间内累计',
                ],
                busy: _busy,
                settings: _buildCounterSetting(context),
                onOpenPanel: _openPanel,
                onStart: _start,
                onReady: _toggleReady,
                onCopyInvite: _copyInvite,
              ),
      ),
    );
  }

  /// 大厅里的「记牌器」设置：房主可开关（随开局同步到三家，牌桌上三家一致），其余人只看到房主的选择。
  Widget _buildCounterSetting(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final bool on = _match.counterEnabled;
    final BoxDecoration decoration = BoxDecoration(
      color: theme.colorScheme.surface,
      borderRadius: BorderRadius.circular(14),
      border: Border.all(color: theme.colorScheme.outlineVariant),
    );
    if (!_match.isHost) {
      return Container(
        decoration: decoration,
        child: ListTile(
          dense: true,
          contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 2),
          leading: const Icon(Icons.calculate_outlined),
          title: const Text('记牌器', style: TextStyle(fontWeight: FontWeight.w700)),
          subtitle: Text(on ? '房主已开启：顶部显示各点数还剩几张' : '房主未开启'),
          trailing: Icon(
            on ? Icons.toggle_on_outlined : Icons.toggle_off_outlined,
            color: on ? theme.colorScheme.primary : theme.colorScheme.outline,
          ),
        ),
      );
    }
    return Container(
      decoration: decoration,
      child: SwitchListTile(
        dense: true,
        contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 2),
        secondary: const Icon(Icons.calculate_outlined),
        title: const Text('记牌器', style: TextStyle(fontWeight: FontWeight.w700)),
        subtitle: const Text('顶部显示各点数还剩几张，三家一致'),
        value: on,
        onChanged: (bool value) => setState(() => _flush(_match.setCounter(value))),
      ),
    );
  }

  /// 牌桌：整屏绒面。横屏按欢乐斗地主的构图定位各元素，竖屏（系统没转过来时）上下排布兜底；
  /// 结算时盖一张结算卡。
  Widget _buildTable(BuildContext context) {
    final DoudizhuMatch m = _match;
    return SafeArea(
      child: LayoutBuilder(
        builder: (BuildContext context, BoxConstraints constraints) {
          final Size size = constraints.biggest;
          final bool landscape = size.width > size.height;
          return Stack(
            children: <Widget>[
              if (landscape) _buildTableLandscape(m, size) else _buildTablePortrait(m),
              if (landscape) _buildCornerButtons(),
              if (m.phase == DdzPhase.roundEnd) _buildResultOverlay(m, landscape: landscape),
            ],
          );
        },
      ),
    );
  }

  /// 浮在顶角的两个玻璃圆钮：返回（退出即离开房间）与联机面板。
  Widget _buildCornerButtons() {
    return Positioned(
      left: 6,
      right: 6,
      top: 0,
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: <Widget>[
          _GlassIconButton(
            tooltip: '返回',
            icon: Icons.arrow_back,
            onTap: () => Navigator.of(context).maybePop(),
          ),
          _GlassIconButton(tooltip: '联机面板', icon: Icons.wifi_tethering, onTap: _openPanel),
        ],
      ),
    );
  }

  /// 横屏牌桌（构图参照欢乐斗地主）：顶部一行是记牌器（房主开了才有）与底牌；两位对手的头像块在
  /// 左上/右上角、出的牌紧挨着头像块向桌面中央延伸；自己的出牌在桌面中央，操作按钮（叫分 / 出牌）
  /// 紧贴手牌上方居中；大手牌整屏居中贴底，左下角是自己的头像块，底部一行中间是等待说明、
  /// 右下角是局数与倍数。
  Widget _buildTableLandscape(DoudizhuMatch m, Size size) {
    final int me = m.mySeat;
    // 出牌顺序逆时针：下家在右、上家在左。
    final int right = m.seatAfter(me);
    final int left = m.seatBefore(me);
    final double w = size.width;
    final double h = size.height;
    final bool shortTable = h < 360;
    // 手牌高度约占牌桌高度 29%，限制在 92～124 之间。
    final double handH = (h * 0.29).clamp(92.0, 124.0);
    final double cardW = handH / PlayingCard.aspect;
    final double rise = cardW * 0.26;
    // 底部一行（头像块、等待说明、倍数）占最下面 48～54，手牌底边离牌桌底 54，与按钮之间留一道空隙。
    final double handTop = h - 54 - handH;
    // 竖向自上而下：顶部一行（0～44）、自己的出牌、操作按钮位（44 高，紧贴手牌上浮区之上）。
    const double topRow = 44;
    final double buttonsBottom = handTop - rise - 6;
    final double playsBottom = buttonsBottom - 44 - 4;
    final double playsRoom = playsBottom - topRow - 2;
    // 出牌的牌宽先按手牌缩放，再按竖向余量收紧；连牌型标签都放不下时就不标。
    double playW = (handH * 0.38).clamp(34.0, 46.0);
    final bool showLabel = playW * PlayingCard.aspect + 22 <= playsRoom;
    if (!showLabel) playW = math.min(playW, playsRoom / PlayingCard.aspect);
    final double seatTop = shortTable ? 46 : 54;
    final double blockWidth = w * 0.27;
    final double sideWidth = w * 0.3;
    final bool dealing = m.phase == DdzPhase.idle;
    final bool myBid = m.phase == DdzPhase.bidding && m.isMyBidTurn;
    final bool myPlay = m.phase == DdzPhase.playing && m.isMyTurn;
    final bool counter = m.counterEnabled && !dealing;
    return Stack(
      children: <Widget>[
        // 顶部一行：记牌器与底牌并排居中（记牌器开着时底牌不再带说明文字，省出宽度）。
        Positioned(
          top: 4,
          left: 0,
          right: 0,
          child: Center(
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                if (counter) ...<Widget>[
                  _CardCounter(match: m),
                  const SizedBox(width: 12),
                ],
                _BottomCards(match: m, cardWidth: (h * 0.08).clamp(24.0, 32.0), showCaption: !shortTable && !counter),
              ],
            ),
          ),
        ),
        // 上家：头像块在左上角，出的牌（或叫分气泡、不出）紧挨着向桌面中央延伸。
        Positioned(
          left: 14,
          top: seatTop,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              _SeatBlock(seat: left, match: m, maxWidth: blockWidth),
              const SizedBox(width: 10),
              ConstrainedBox(
                constraints: BoxConstraints(maxWidth: sideWidth),
                child: _SeatShow(seat: left, match: m, cardWidth: playW, maxWidth: sideWidth, showLabel: showLabel),
              ),
            ],
          ),
        ),
        // 下家：镜像，头像块在右上角，出的牌向左延伸。
        Positioned(
          right: 14,
          top: seatTop,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              ConstrainedBox(
                constraints: BoxConstraints(maxWidth: sideWidth),
                child: _SeatShow(
                  seat: right,
                  match: m,
                  cardWidth: playW,
                  maxWidth: sideWidth,
                  fromRight: true,
                  showLabel: showLabel,
                ),
              ),
              const SizedBox(width: 10),
              _SeatBlock(seat: right, match: m, maxWidth: blockWidth, mirror: true),
            ],
          ),
        ),
        // 自己的出牌：桌面中央，固定在按钮位上方（按钮位常驻，出牌位置就不会随着轮次上下跳）。
        Positioned(
          left: 0,
          right: 0,
          bottom: h - playsBottom,
          child: Center(
            child: _SeatShow(seat: me, match: m, cardWidth: playW, maxWidth: w * 0.36, showLabel: showLabel),
          ),
        ),
        // 操作按钮（叫分或出牌）紧贴手牌上方居中，与欢乐斗地主一致。
        if (myBid || myPlay)
          Positioned(
            left: 0,
            right: 0,
            bottom: h - buttonsBottom,
            height: 44,
            child: Center(child: myBid ? _buildBidButtons(m) : _buildPlayButtons(m)),
          ),
        // 手牌：整屏居中贴底，上方留出一个上浮量给选中的牌。
        Positioned(left: 0, right: 0, bottom: 54, height: handH + rise, child: _buildHand(m, cardWidth: cardW)),
        Positioned(left: 14, right: 14, bottom: 2, height: 48, child: _buildBottomRow(m)),
        if (dealing) const Positioned.fill(child: Center(child: _Bubble(text: '正在发牌…', emphasize: true))),
      ],
    );
  }

  /// 竖屏牌桌（兜底，系统没转过来时才会看到）：顶部一行是返回、上家、底牌、下家、面板，
  /// 中部是三家出牌与叫分按钮，底部是手牌与操作行。
  Widget _buildTablePortrait(DoudizhuMatch m) {
    final int me = m.mySeat;
    final int right = m.seatAfter(me);
    final int left = m.seatBefore(me);
    return Column(
      children: <Widget>[
        // 记牌器（房主开了才有），压在顶部一行上方。
        if (m.counterEnabled && m.phase != DdzPhase.idle)
          Padding(padding: const EdgeInsets.only(top: 4), child: Center(child: _CardCounter(match: m))),
        SizedBox(
          height: 112,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6),
            child: Row(
              children: <Widget>[
                _GlassIconButton(
                  tooltip: '返回',
                  icon: Icons.arrow_back,
                  onTap: () => Navigator.of(context).maybePop(),
                ),
                Expanded(child: Center(child: _SeatBlock(seat: left, match: m, maxWidth: 108))),
                _BottomCards(match: m, cardWidth: 24),
                Expanded(child: Center(child: _SeatBlock(seat: right, match: m, maxWidth: 108, mirror: true))),
                _GlassIconButton(tooltip: '联机面板', icon: Icons.wifi_tethering, onTap: _openPanel),
              ],
            ),
          ),
        ),
        Expanded(
          child: Stack(
            children: <Widget>[
              Positioned(left: 12, top: 6, child: _SeatShow(seat: left, match: m, cardWidth: 38, maxWidth: 140)),
              Positioned(
                right: 12,
                top: 6,
                child: _SeatShow(seat: right, match: m, cardWidth: 38, maxWidth: 140, fromRight: true),
              ),
              Positioned(
                left: 0,
                right: 0,
                bottom: 8,
                child: Center(child: _SeatShow(seat: me, match: m, cardWidth: 42, maxWidth: 300)),
              ),
              if (m.phase == DdzPhase.idle)
                const Center(child: _Bubble(text: '正在发牌…', emphasize: true)),
            ],
          ),
        ),
        _buildHand(m, cardWidth: 56),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
          child: SizedBox(height: 48, child: _buildBottomRow(m, buttons: true)),
        ),
      ],
    );
  }

  /// 手牌区：发牌中显示提示，否则是大手牌（整屏居中、贴底）。
  Widget _buildHand(DoudizhuMatch m, {required double cardWidth}) {
    if (m.phase == DdzPhase.idle) return const SizedBox.shrink();
    return _HandRow(
      round: m.roundNumber,
      cards: m.myHand,
      selected: _selected,
      onTap: _toggleCard,
      cardWidth: cardWidth,
    );
  }

  /// 底部一行：左下角自己的头像块，中间是等待说明，右下角是局数与倍数。
  /// [buttons] 为 true（竖屏兜底排法）时轮到自己则改放叫分/出牌按钮。
  Widget _buildBottomRow(DoudizhuMatch m, {bool buttons = false}) {
    final Widget center;
    if (m.phase == DdzPhase.bidding) {
      center = m.isMyBidTurn
          ? (buttons ? _buildBidButtons(m) : const SizedBox.shrink())
          : _Bubble(
              text: m.redealNotice ? '三家都不叫，重新发牌…' : '等待 ${m.nameOf(m.bidTurn)} 叫分…',
              emphasize: true,
            );
    } else if (m.phase == DdzPhase.playing) {
      center = m.isMyTurn
          ? (buttons ? _buildPlayButtons(m) : const SizedBox.shrink())
          : _Bubble(text: '等待 ${m.nameOf(m.turnSeat)} 出牌…', emphasize: true);
    } else {
      center = const SizedBox.shrink();
    }
    return Stack(
      children: <Widget>[
        Positioned(left: 0, bottom: 0, child: _SeatBlock(seat: m.mySeat, match: m, maxWidth: 220, me: true)),
        Positioned(left: 0, right: 0, bottom: 0, top: 0, child: Center(child: center)),
        Positioned(right: 0, bottom: 0, child: _RoundInfo(match: m)),
      ],
    );
  }

  /// 叫分按钮：不叫 + 1/2/3 分，不高于当前最高分的按钮禁用。
  Widget _buildBidButtons(DoudizhuMatch m) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        _PillButton(label: '不叫', onTap: () => _bid(0)),
        const SizedBox(width: 12),
        for (int p = 1; p <= 3; p++) ...<Widget>[
          if (p > 1) const SizedBox(width: 10),
          _AmberButton(label: '$p 分', onTap: p > m.highestBid ? () => _bid(p) : null),
        ],
      ],
    );
  }

  /// 出牌按钮：不出 / 提示 / 出牌。
  Widget _buildPlayButtons(DoudizhuMatch m) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        _PillButton(label: '不出', onTap: m.canPass ? _pass : null),
        const SizedBox(width: 12),
        _PillButton(label: '提示', onTap: _hint),
        const SizedBox(width: 12),
        _AmberButton(label: '出牌', onTap: _selected.isNotEmpty ? _play : null),
      ],
    );
  }

  /// 结算卡：胜负、倍数来源、三家本局得分与累计积分、下一局按钮与各家准备状态。
  /// 横屏时左右分两栏压低高度，竖屏时上下排。
  Widget _buildResultOverlay(DoudizhuMatch m, {required bool landscape}) {
    final DdzRoundResult? result = m.lastResult;
    if (result == null) return const SizedBox.shrink();
    final int me = m.mySeat;
    final bool iWon = (result.deltas[me] ?? 0) > 0;
    final bool ready = m.nextReady.contains(me);
    // 自己排第一行，其余按座位顺序。
    final List<int> order = <int>[me, ...m.seats.where((int s) => s != me)];
    final StringBuffer breakdown = StringBuffer('底分 ${result.base}');
    if (result.bombs > 0) breakdown.write(' × 炸弹 ${result.bombs} 次');
    if (result.spring) breakdown.write(' × 春天');
    if (result.antiSpring) breakdown.write(' × 反春');
    breakdown.write(' ＝ ×${result.multiplier}');

    // 左栏：结果与倍数来源、下一局按钮、各家准备状态。
    final List<Widget> headline = <Widget>[
      Icon(
        iWon ? Icons.emoji_events_outlined : Icons.sentiment_neutral_outlined,
        color: iWon ? DoudizhuFelt.gold : Colors.white70,
        size: 38,
      ),
      const SizedBox(height: 6),
      Text(
        iWon ? '你赢了' : '你输了',
        style: TextStyle(
          fontSize: 24,
          fontWeight: FontWeight.w800,
          color: iWon ? DoudizhuFelt.gold : Colors.white,
        ),
      ),
      const SizedBox(height: 2),
      Text(
        '${result.landlordWins ? '地主' : '农民'}获胜 · ${m.nameOf(result.winner)} 先出完',
        style: const TextStyle(color: Colors.white70, fontSize: 13),
      ),
      const SizedBox(height: 10),
      Text(
        breakdown.toString(),
        style: const TextStyle(
          color: DoudizhuFelt.gold,
          fontSize: 13,
          fontWeight: FontWeight.w600,
        ),
      ),
      const SizedBox(height: 14),
      SizedBox(
        width: double.infinity,
        child: _AmberButton(
          label: ready ? '等待其他玩家点下一局…' : '下一局',
          onTap: ready ? null : _next,
        ),
      ),
      const SizedBox(height: 10),
      Wrap(
        alignment: WrapAlignment.center,
        spacing: 6,
        runSpacing: 4,
        children: <Widget>[
          for (final int seat in order)
            _Tag(
              text: m.nextReady.contains(seat) ? '${m.nameOf(seat)} 已准备' : '${m.nameOf(seat)} 等待中',
              foreground: m.nextReady.contains(seat) ? DoudizhuFelt.gold : Colors.white60,
              background: m.nextReady.contains(seat)
                  ? DoudizhuFelt.gold.withValues(alpha: 0.14)
                  : Colors.white.withValues(alpha: 0.08),
            ),
        ],
      ),
    ];
    // 右栏：三家本局得分与累计积分。
    final List<Widget> scoreRows = <Widget>[
      for (final int seat in order) _ResultRow(seat: seat, match: m, result: result),
      const SizedBox(height: 8),
      Text(
        '累计：${order.map((int s) => '${m.nameOf(s)} ${_signed(m.totals[s] ?? 0)}').join(' · ')}',
        style: const TextStyle(color: Colors.white60, fontSize: 12),
        textAlign: TextAlign.center,
      ),
    ];
    final BoxDecoration cardDecoration = BoxDecoration(
      color: DoudizhuFelt.card,
      borderRadius: BorderRadius.circular(20),
      border: Border.all(color: DoudizhuFelt.gold.withValues(alpha: 0.7), width: 1.2),
      boxShadow: const <BoxShadow>[BoxShadow(blurRadius: 28, color: Color(0x66000000))],
    );
    final Widget card = landscape
        ? Container(
            width: 620,
            padding: const EdgeInsets.fromLTRB(22, 18, 22, 16),
            decoration: cardDecoration,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: <Widget>[
                Expanded(
                  flex: 5,
                  child: Column(mainAxisSize: MainAxisSize.min, children: headline),
                ),
                Container(
                  width: 1,
                  height: 200,
                  margin: const EdgeInsets.symmetric(horizontal: 18),
                  color: DoudizhuFelt.gold.withValues(alpha: 0.28),
                ),
                Expanded(
                  flex: 4,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: scoreRows,
                  ),
                ),
              ],
            ),
          )
        : Container(
            width: 332,
            padding: const EdgeInsets.fromLTRB(20, 22, 20, 18),
            decoration: cardDecoration,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                ...headline,
                const SizedBox(height: 12),
                ...scoreRows,
              ],
            ),
          );
    return Positioned.fill(
      child: ColoredBox(
        color: const Color(0x73000000),
        child: Center(child: card),
      ),
    );
  }
}

/// 浮在牌桌顶角的玻璃圆钮（返回、联机面板）。
class _GlassIconButton extends StatelessWidget {
  /// 构造：传入提示文字、图标与点击回调。
  const _GlassIconButton({required this.tooltip, required this.icon, required this.onTap});

  final String tooltip;
  final IconData icon;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: Material(
        color: Colors.white.withValues(alpha: 0.14),
        shape: CircleBorder(side: BorderSide(color: Colors.white.withValues(alpha: 0.34))),
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: onTap,
          child: SizedBox(width: 44, height: 44, child: Icon(icon, color: Colors.white, size: 24)),
        ),
      ),
    );
  }
}

/// 该座位此刻是否正在行动：叫分阶段轮到叫分，出牌阶段轮到出牌。
bool _seatActive(DoudizhuMatch match, int seat) => match.phase == DdzPhase.bidding
    ? match.bidTurn == seat
    : (match.phase == DdzPhase.playing && match.turnSeat == seat);

/// 座位块：圆形头像（地主时金色描边、轮到他时发金光）+ 昵称 + 牌数与身份标签。
/// 对手的块放顶角（右侧那块镜像，文字在头像左边），自己的块放左下角（不显示牌数，改显示累计积分）。
class _SeatBlock extends StatelessWidget {
  /// 构造：[mirror] 为右侧那块；[me] 为本机座位。
  const _SeatBlock({
    required this.seat,
    required this.match,
    required this.maxWidth,
    this.mirror = false,
    this.me = false,
  });

  final int seat;
  final DoudizhuMatch match;
  final double maxWidth;
  final bool mirror;
  final bool me;

  @override
  Widget build(BuildContext context) {
    final String name = match.nameOf(seat);
    final bool landlord = match.isLandlord(seat);
    final bool decided = match.landlord != null;
    final double avatarSize = me ? 46 : 50;
    final List<Widget> tags = <Widget>[
      // 对手显示剩余牌数；自己不显示。
      if (!me) ...<Widget>[
        _CountBadge(count: match.handCountOf(seat)),
        const SizedBox(width: 6),
      ],
      // 地主确定后各家显示身份。
      if (decided)
        _Tag(
          text: landlord ? '地主' : '农民',
          foreground: landlord ? DoudizhuFelt.amberInk : Colors.white,
          background: landlord ? DoudizhuFelt.gold : const Color(0xAA2E7D4F),
          strong: landlord,
        ),
      // 自己的累计积分。
      if (me) ...<Widget>[
        if (decided) const SizedBox(width: 6),
        _Tag(
          text: '积分 ${_signed(match.totals[seat] ?? 0)}',
          foreground: Colors.white.withValues(alpha: 0.92),
          background: Colors.white.withValues(alpha: 0.16),
        ),
      ],
    ];
    final Widget text = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: mirror ? CrossAxisAlignment.end : CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          name,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(
            color: Colors.white,
            fontSize: 13,
            fontWeight: FontWeight.w700,
            shadows: <Shadow>[Shadow(blurRadius: 4, color: Color(0x66000000))],
          ),
        ),
        const SizedBox(height: 4),
        Row(mainAxisSize: MainAxisSize.min, children: tags),
      ],
    );
    final Widget avatar = _Avatar(seat: seat, name: name, match: match, size: avatarSize);
    return ConstrainedBox(
      constraints: BoxConstraints(maxWidth: maxWidth),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: mirror
            ? <Widget>[Flexible(child: text), const SizedBox(width: 8), avatar]
            : <Widget>[avatar, const SizedBox(width: 8), Flexible(child: text)],
      ),
    );
  }
}

/// 圆形头像：座位色渐变底 + 首字；地主时金色描边，轮到他时外圈发金光。
class _Avatar extends StatelessWidget {
  /// 构造：传入座位、昵称、对局状态与直径。
  const _Avatar({required this.seat, required this.name, required this.match, this.size = 50});

  final int seat;
  final String name;
  final DoudizhuMatch match;
  final double size;

  @override
  Widget build(BuildContext context) {
    final Color base = _seatColor(seat);
    final bool active = _seatActive(match, seat);
    final bool landlord = match.isLandlord(seat);
    return AnimatedContainer(
      duration: const Duration(milliseconds: 260),
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: <Color>[
            Color.lerp(base, Colors.white, 0.28)!,
            Color.lerp(base, Colors.black, 0.22)!,
          ],
        ),
        border: Border.all(
          color: active || landlord ? DoudizhuFelt.gold : Colors.white.withValues(alpha: 0.75),
          width: active ? 3 : (landlord ? 2.2 : 1.6),
        ),
        boxShadow: <BoxShadow>[
          BoxShadow(
            color: DoudizhuFelt.gold.withValues(alpha: active ? 0.65 : 0),
            blurRadius: active ? 14 : 0,
            spreadRadius: 1,
          ),
        ],
      ),
      child: Text(
        name.isEmpty ? '玩' : String.fromCharCode(name.runes.first),
        style: TextStyle(
          color: Colors.white,
          fontSize: size * 0.4,
          fontWeight: FontWeight.w800,
          shadows: const <Shadow>[Shadow(blurRadius: 4, color: Color(0x66000000))],
        ),
      ),
    );
  }
}

/// 剩余牌数：像一张小盖牌的圆角方块，白色粗体数字。
class _CountBadge extends StatelessWidget {
  /// 构造：[count] 为剩余手牌张数。
  const _CountBadge({required this.count});

  final int count;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 28,
      height: 34,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.18),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: Colors.white.withValues(alpha: 0.45), width: 1),
      ),
      child: Text(
        '$count',
        style: const TextStyle(
          color: Colors.white,
          fontSize: 14,
          fontWeight: FontWeight.w800,
          fontFeatures: <FontFeature>[FontFeature.tabularFigures()],
        ),
      ),
    );
  }
}

/// 记牌器：顶部居中的白条，15 列依次是大王、小王、2、A、K、Q、J、10、9、8、7、6、5、4、3，
/// 每列上方点数、下方剩余张数（为 0 时变灰）。
class _CardCounter extends StatelessWidget {
  /// 构造：传入对局状态以取剩余张数。
  const _CardCounter({required this.match});

  final DoudizhuMatch match;

  /// 各列的点数文字，顺序与 [DoudizhuMatch.remainingByRank] 一致。
  static const List<String> _labels = <String>[
    '大王', '小王', '2', 'A', 'K', 'Q', 'J', '10', '9', '8', '7', '6', '5', '4', '3',
  ];

  @override
  Widget build(BuildContext context) {
    final List<int> counts = match.remainingByRank();
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.94),
        borderRadius: BorderRadius.circular(10),
        boxShadow: const <BoxShadow>[BoxShadow(blurRadius: 8, color: Color(0x40000000))],
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          for (int i = 0; i < _labels.length; i++)
            SizedBox(
              width: 28,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Text(
                    _labels[i],
                    style: TextStyle(
                      color: const Color(0xFF222222),
                      fontSize: _labels[i].length > 2 ? 9 : 10.5,
                      height: 1.1,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    '${counts[i]}',
                    style: TextStyle(
                      color: counts[i] > 0 ? const Color(0xFF2F6FD6) : const Color(0xFFB8B8B8),
                      fontSize: 12.5,
                      height: 1.1,
                      fontWeight: FontWeight.w800,
                      fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

/// 底牌区：三张底牌（定地主前盖着）与右侧一行小字（定地主前写「底牌」，之后写底分与倍数）。
class _BottomCards extends StatelessWidget {
  /// 构造：[cardWidth] 为底牌宽度；矮屏放不下说明时 [showCaption] 置 false。
  const _BottomCards({required this.match, required this.cardWidth, this.showCaption = true});

  final DoudizhuMatch match;
  final double cardWidth;
  final bool showCaption;

  @override
  Widget build(BuildContext context) {
    final bool revealed = match.bottomRevealed;
    final List<int> bottom = match.bottom;
    final double gap = cardWidth * 0.14;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        for (int i = 0; i < 3; i++)
          Padding(
            padding: EdgeInsets.only(right: i < 2 ? gap : 0),
            child: AnimatedSwitcher(
              duration: const Duration(milliseconds: 260),
              child: PlayingCard(
                key: ValueKey<bool>(revealed && i < bottom.length),
                card: revealed && i < bottom.length ? DdzCard.of(bottom[i]) : null,
                faceUp: revealed && i < bottom.length,
                width: cardWidth,
              ),
            ),
          ),
        if (showCaption) ...<Widget>[
          const SizedBox(width: 10),
          Text(
            match.baseBid > 0 ? '底分 ${match.baseBid} · 倍数 ×${match.multiplier}' : '底牌',
            style: const TextStyle(
              color: DoudizhuFelt.gold,
              fontSize: 12,
              fontWeight: FontWeight.w700,
              shadows: <Shadow>[Shadow(blurRadius: 4, color: Color(0x66000000))],
            ),
          ),
        ],
      ],
    );
  }
}

/// 右下角的局数与倍数。
class _RoundInfo extends StatelessWidget {
  /// 构造：传入对局状态。
  const _RoundInfo({required this.match});

  final DoudizhuMatch match;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Text(
          '第 ${match.roundNumber} 局',
          style: const TextStyle(
            color: Colors.white70,
            fontSize: 13,
            fontWeight: FontWeight.w600,
            shadows: <Shadow>[Shadow(blurRadius: 4, color: Color(0x66000000))],
          ),
        ),
        const SizedBox(width: 8),
        _Tag(
          text: '底分 ${match.baseBid > 0 ? match.baseBid : '-'} · 倍数 ×${match.multiplier}',
          foreground: DoudizhuFelt.amberInk,
          background: DoudizhuFelt.amber,
          strong: true,
        ),
      ],
    );
  }
}

/// 某个座位在桌面上的展示：叫分气泡、出的牌（下方标牌型）或「不出」。
class _SeatShow extends StatelessWidget {
  /// 构造：[fromRight] 让右侧槽位的牌向右对齐；[cardWidth] 为出牌的牌宽，[maxWidth] 超出则压缩重叠间距；
  /// [showLabel] 为 false 时不标牌型（矮屏竖向不够时）。
  const _SeatShow({
    required this.seat,
    required this.match,
    required this.cardWidth,
    required this.maxWidth,
    this.fromRight = false,
    this.showLabel = true,
  });

  final int seat;
  final DoudizhuMatch match;
  final double cardWidth;
  final double maxWidth;
  final bool fromRight;
  final bool showLabel;

  @override
  Widget build(BuildContext context) {
    // 叫分阶段显示叫分气泡；出牌阶段显示出的牌或「不出」。
    if (match.phase == DdzPhase.bidding) {
      final int? bid = match.bidOf(seat);
      if (bid == null) return const SizedBox.shrink();
      return _Bubble(text: bid == 0 ? '不叫' : '$bid 分', emphasize: bid != 0);
    }
    final DdzCombo? combo = match.shownPlay(seat);
    if (combo != null) {
      return _CardGroup(
        combo: combo,
        cardWidth: cardWidth,
        maxWidth: maxWidth,
        fromRight: fromRight,
        showLabel: showLabel,
      );
    }
    if (match.shownPass(seat)) return const _Bubble(text: '不出');
    return const SizedBox.shrink();
  }
}

/// 出牌组：从大到小重叠的小牌，下方标牌型（炸弹、王炸标红并注明翻倍）。
class _CardGroup extends StatelessWidget {
  /// 构造：牌数多时压缩重叠间距以塞进 [maxWidth]；[showLabel] 为 false 时不标牌型。
  const _CardGroup({
    required this.combo,
    required this.cardWidth,
    required this.maxWidth,
    required this.fromRight,
    this.showLabel = true,
  });

  final DdzCombo combo;
  final double cardWidth;
  final double maxWidth;
  final bool fromRight;
  final bool showLabel;

  @override
  Widget build(BuildContext context) {
    // 牌按编号升序存着，展示时从大到小从左往右排。
    final List<int> cards = combo.cards.reversed.toList();
    final int n = cards.length;
    final double cardHeight = cardWidth * PlayingCard.aspect;
    final double step = n <= 1 ? 0 : math.min(cardWidth * 0.52, (maxWidth - cardWidth) / (n - 1));
    final double total = cardWidth + step * math.max(0, n - 1);
    final bool bomb = combo.doubles;
    final bool plane =
        combo.type == DdzComboType.plane || combo.type == DdzComboType.planeSingles || combo.type == DdzComboType.planePairs;
    final String label = bomb
        ? '${combo.type.label} · 倍数 ×2'
        : (plane ? '${combo.type.label} ${combo.seqLen} 组' : combo.type.label);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: fromRight ? CrossAxisAlignment.end : CrossAxisAlignment.start,
      children: <Widget>[
        SizedBox(
          width: total,
          height: cardHeight,
          child: Stack(
            children: <Widget>[
              for (int i = 0; i < n; i++)
                Positioned(
                  left: i * step,
                  child: PlayingCard(card: DdzCard.of(cards[i]), width: cardWidth, covered: i != n - 1),
                ),
            ],
          ),
        ),
        if (showLabel) ...<Widget>[
          const SizedBox(height: 5),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
            decoration: BoxDecoration(
              color: bomb ? const Color(0xCCB4232F) : Colors.black.withValues(alpha: 0.32),
              borderRadius: BorderRadius.circular(999),
            ),
            child: Text(
              label,
              style: TextStyle(color: bomb ? Colors.white : DoudizhuFelt.gold, fontSize: 11, fontWeight: FontWeight.w700),
            ),
          ),
        ],
      ],
    );
  }
}

/// 气泡：半透明白底深字；[emphasize] 为 true 时更亮，用于叫分与等待提示。
class _Bubble extends StatelessWidget {
  /// 构造：传入文字。
  const _Bubble({required this.text, this.emphasize = false});

  final String text;
  final bool emphasize;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: emphasize ? 0.95 : 0.82),
        borderRadius: BorderRadius.circular(999),
        boxShadow: const <BoxShadow>[BoxShadow(blurRadius: 8, color: Color(0x40000000))],
      ),
      child: Text(
        text,
        style: TextStyle(
          color: const Color(0xFF1F2A24),
          fontSize: 13,
          fontWeight: emphasize ? FontWeight.w700 : FontWeight.w600,
        ),
      ),
    );
  }
}

/// 小标签胶囊；[strong] 为 true 时字更粗并加一道白边。
class _Tag extends StatelessWidget {
  /// 构造：传入文字与前景/底色。
  const _Tag({required this.text, required this.foreground, required this.background, this.strong = false});

  final String text;
  final Color foreground;
  final Color background;
  final bool strong;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: EdgeInsets.symmetric(horizontal: strong ? 7 : 6, vertical: 2),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(999),
        border: strong ? Border.all(color: Colors.white.withValues(alpha: 0.7), width: 1) : null,
      ),
      child: Text(
        text,
        style: TextStyle(fontSize: strong ? 10.5 : 11, fontWeight: FontWeight.w800, color: foreground),
      ),
    );
  }
}

/// 半透明药丸按钮（不出 / 提示 / 不叫）；[onTap] 为 null 时呈禁用态。
class _PillButton extends StatelessWidget {
  /// 构造：传入文字与点击回调。
  const _PillButton({required this.label, this.onTap});

  final String label;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final bool enabled = onTap != null;
    return Opacity(
      opacity: enabled ? 1 : 0.45,
      child: Material(
        color: Colors.white.withValues(alpha: 0.16),
        shape: StadiumBorder(side: BorderSide(color: Colors.white.withValues(alpha: 0.32))),
        child: InkWell(
          customBorder: const StadiumBorder(),
          onTap: onTap,
          child: SizedBox(
            width: 96,
            height: 44,
            child: Center(
              child: Text(
                label,
                style: const TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.w700),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 琥珀色主按钮（出牌 / 叫分 / 下一局）；[onTap] 为 null 时呈禁用态。
class _AmberButton extends StatelessWidget {
  /// 构造：传入文字与点击回调。
  const _AmberButton({required this.label, this.onTap});

  final String label;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final bool enabled = onTap != null;
    return Opacity(
      opacity: enabled ? 1 : 0.4,
      child: Material(
        color: DoudizhuFelt.amber,
        borderRadius: BorderRadius.circular(999),
        shadowColor: DoudizhuFelt.amber.withValues(alpha: 0.5),
        elevation: enabled ? 4 : 0,
        child: InkWell(
          borderRadius: BorderRadius.circular(999),
          onTap: onTap,
          child: SizedBox(
            height: 44,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 26),
              child: Center(
                child: Text(
                  label,
                  style: const TextStyle(color: DoudizhuFelt.amberInk, fontSize: 16, fontWeight: FontWeight.w800),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 手牌行：整屏居中的重叠大牌（下一张压上一张，只露左上角一列），牌多到放不下时才可横向滚动；
/// 点一张选中/取消，选中的牌上浮。
class _HandRow extends StatelessWidget {
  /// 构造：[round] 变化时重新播放发牌入场动画；[cardWidth] 由牌桌按屏幕高度定。
  const _HandRow({
    required this.round,
    required this.cards,
    required this.selected,
    required this.onTap,
    required this.cardWidth,
  });

  final int round;
  final List<DdzCard> cards;
  final Set<int> selected;
  final ValueChanged<int> onTap;
  final double cardWidth;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final double cardW = cardWidth;
        final double cardH = cardW * PlayingCard.aspect;
        final double rise = cardW * 0.26;
        final int n = cards.length;
        const double horizontal = 12;
        final double available = constraints.maxWidth - horizontal * 2;
        // 常规露出约一半牌面（0.54 倍牌宽），牌多时再压紧，保证 20 张也能在一屏内摊开。
        final double step = n <= 1 ? 0 : math.min(cardW * 0.54, (available - cardW) / (n - 1));
        final double total = cardW + step * math.max(0, n - 1);
        final double contentWidth = math.max(available, total) + horizontal * 2;
        // 内容比可用宽度窄时居中摆放。
        final double originX = (contentWidth - total) / 2;
        return TweenAnimationBuilder<double>(
          key: ValueKey<int>(round),
          tween: Tween<double>(begin: 0, end: 1),
          duration: const Duration(milliseconds: 520),
          curve: Curves.easeOutCubic,
          builder: (BuildContext context, double t, Widget? _) {
            // 按顺序铺：下一张压住上一张（与欢乐斗地主一致）。选中的牌只上浮、不改变叠放顺序，
            // 否则整张盖到右边那张上，会把它的点数遮住。
            final List<int> order = <int>[for (int i = 0; i < n; i++) i];
            return SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: SizedBox(
                width: contentWidth,
                height: cardH + rise,
                child: Stack(
                  clipBehavior: Clip.none,
                  children: <Widget>[
                    for (final int i in order)
                      Positioned(
                        left: originX + i * step,
                        bottom: 0,
                        // 只有最后一张给整张牌的宽度，其余只给露出来的窄条作为点击区。
                        width: i == n - 1 ? cardW : step,
                        height: cardH + rise,
                        child: Align(
                          alignment: Alignment.bottomLeft,
                          child: GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: () => onTap(cards[i].id),
                            // 发牌入场：每张牌按顺序从左侧滑入淡入。
                            child: Transform.translate(
                              offset: Offset(-(1 - _stagger(t, i, n)) * 24, 0),
                              child: Opacity(
                                opacity: _stagger(t, i, n),
                                child: AnimatedContainer(
                                  duration: const Duration(milliseconds: 120),
                                  transform: Matrix4.translationValues(0, selected.contains(cards[i].id) ? -rise : 0, 0),
                                  child: PlayingCard(
                                    card: cards[i],
                                    width: cardW,
                                    selected: selected.contains(cards[i].id),
                                    covered: i != n - 1,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  /// 发牌入场的逐张进度：第 i 张在整体进度里错开一点开始。
  static double _stagger(double t, int i, int n) {
    if (n <= 1) return t;
    final double local = (t * (n + 4) - i) / 5;
    return local.clamp(0.0, 1.0);
  }
}

/// 结算卡里的一行：头像、昵称、身份与本局得分。
class _ResultRow extends StatelessWidget {
  /// 构造：传入座位、对局与结算数据。
  const _ResultRow({required this.seat, required this.match, required this.result});

  final int seat;
  final DoudizhuMatch match;
  final DdzRoundResult result;

  @override
  Widget build(BuildContext context) {
    final int delta = result.deltas[seat] ?? 0;
    final bool lord = seat == result.landlord;
    final Color base = _seatColor(seat);
    final String name = match.nameOf(seat);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: <Widget>[
          Container(
            width: 34,
            height: 34,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: <Color>[
                  Color.lerp(base, Colors.white, 0.28)!,
                  Color.lerp(base, Colors.black, 0.22)!,
                ],
              ),
              border: Border.all(
                color: lord ? DoudizhuFelt.gold : Colors.white.withValues(alpha: 0.75),
                width: lord ? 2 : 1.4,
              ),
            ),
            child: Text(
              name.isEmpty ? '玩' : String.fromCharCode(name.runes.first),
              style: const TextStyle(color: Colors.white, fontSize: 13, fontWeight: FontWeight.w800),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              '${match.nameOf(seat)}${seat == match.mySeat ? '（我）' : ''}',
              style: const TextStyle(color: Colors.white, fontSize: 14, fontWeight: FontWeight.w600),
            ),
          ),
          _Tag(
            text: lord ? '地主' : '农民',
            foreground: lord ? const Color(0xFF3A2400) : Colors.white,
            background: lord ? DoudizhuFelt.gold : Colors.white.withValues(alpha: 0.14),
          ),
          const SizedBox(width: 10),
          Text(
            _signed(delta),
            style: TextStyle(
              color: delta >= 0 ? DoudizhuFelt.gold : const Color(0xFFFF8A80),
              fontSize: 17,
              fontWeight: FontWeight.w800,
              fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
            ),
          ),
        ],
      ),
    );
  }
}
