// ─────────────────────────────────────────────────────────────
// 文件：lib/features/leisure/lan/lan_game_lobby.dart
// 职责：原生内置联机小游戏共用的「联机大厅」界面——顶部封面、对战席位（已加入成员与空位）、
//       开局提示与规则说明，以及创建/加入房间、准备、开始对战、复制邀请等入口。
// 对外入口：LanGameLobby。
// 取舍：不含对局规则，只根据传入的 LanGameRoom 快照决定各按钮是否可用；建房、加入、准备、
//       开始等动作全部经回调交给页面处理，本组件不直接访问 LanRoomManager。
//       内置游戏仅联机，没有真人对手时不开局，所以大厅就是每款游戏的默认首页。
// ─────────────────────────────────────────────────────────────

import 'dart:math' as math;
import 'dart:ui' show PathMetric;

import 'package:flutter/material.dart';

import 'lan_game_session.dart';

/// 联机大厅；游戏页面在尚未开局时展示它。
class LanGameLobby extends StatelessWidget {
  /// 构造：[cover] 为顶部封面画，[seatColors] 给每个座位一个头像色，[rules] 为规则说明行，
  /// [settings] 为可选的对战设置部件。
  const LanGameLobby({
    super.key,
    required this.gameTitle,
    required this.tagline,
    required this.requiredPlayers,
    required this.room,
    required this.cover,
    required this.seatColors,
    required this.rules,
    required this.busy,
    required this.onOpenPanel,
    required this.onStart,
    required this.onReady,
    required this.onCopyInvite,
    this.settings,
  });

  /// 游戏名，叠在封面左下角。
  final String gameTitle;

  /// 一句话副标题，例如「双人局域网对战」。
  final String tagline;

  /// 开局需要的人数，也是房间的人数上限。
  final int requiredPlayers;

  /// 当前房间快照。
  final LanGameRoom room;

  /// 顶部封面画。
  final CustomPainter cover;

  /// 各座位头像底色，下标即座位号。
  final List<Color> seatColors;

  /// 规则说明，逐行展示在「规则」卡里。
  final List<String> rules;

  /// 房间操作进行中（建房/加入/开始）时禁用会触发网络操作的按钮。
  final bool busy;

  /// 打开局域网面板（创建或加入房间、复制邀请、离开房间）。
  final VoidCallback onOpenPanel;

  /// 房主点击「开始对战」。
  final VoidCallback onStart;

  /// 非房主切换准备状态。
  final VoidCallback onReady;

  /// 房主复制邀请文本。
  final VoidCallback onCopyInvite;

  /// 对战设置（可选），放在主操作按钮上方，例如斗地主的记牌器开关。
  final Widget? settings;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final bool inRoom = room.inRoom;
    final bool full = room.isFull(requiredPlayers);
    final bool iAmHost = room.isHost;
    final bool canStart = iAmHost && full && room.allGuestsReady;
    final bool disabled = busy || room.connecting;
    final LanGamePlayer? me = room.me;

    // 主操作按钮：不在房间里是「创建 / 加入房间」，在房间里是「联机面板 + 开始对战 / 准备」。
    final Widget actions = !inRoom
        ? FilledButton.icon(
            onPressed: disabled ? null : onOpenPanel,
            icon: const Icon(Icons.wifi_tethering),
            label: const Text('创建 / 加入房间'),
          )
        : Row(
            children: <Widget>[
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: onOpenPanel,
                  icon: const Icon(Icons.hub_outlined, size: 18),
                  label: const Text('联机面板'),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: iAmHost
                    ? FilledButton.icon(
                        onPressed: canStart && !disabled ? onStart : null,
                        icon: const Icon(Icons.play_arrow),
                        label: const Text('开始对战'),
                      )
                    : FilledButton.tonalIcon(
                        onPressed: disabled ? null : onReady,
                        icon: Icon(
                          me?.ready == true
                              ? Icons.check_circle
                              : Icons.radio_button_unchecked,
                          size: 18,
                        ),
                        label: Text(me?.ready == true ? '取消准备' : '准备'),
                      ),
              ),
            ],
          );

    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        // 横屏（宽明显大于高）时改双列：左列封面 + 规则，右列席位 + 提示 + 按钮，一屏放完不用来回滚。
        final bool wide = constraints.maxWidth > 560 && constraints.maxWidth > constraints.maxHeight * 1.2;
        if (wide) {
          return ListView(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
            children: <Widget>[
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Expanded(
                    flex: 5,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        _CoverHeader(cover: cover, title: gameTitle, tagline: tagline, height: 150),
                        const SizedBox(height: 10),
                        _buildRules(theme),
                      ],
                    ),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    flex: 4,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: <Widget>[
                        _buildSeats(theme, full, compact: true),
                        const SizedBox(height: 8),
                        ..._buildHints(theme, inRoom: inRoom, full: full, iAmHost: iAmHost),
                        if (settings != null) ...<Widget>[const SizedBox(height: 8), settings!],
                        const SizedBox(height: 12),
                        actions,
                      ],
                    ),
                  ),
                ],
              ),
            ],
          );
        }
        // 竖屏：单列自上而下。
        return ListView(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
          children: <Widget>[
            _CoverHeader(cover: cover, title: gameTitle, tagline: tagline),
            const SizedBox(height: 14),
            _buildSeats(theme, full),
            const SizedBox(height: 12),
            ..._buildHints(theme, inRoom: inRoom, full: full, iAmHost: iAmHost),
            if (settings != null) ...<Widget>[const SizedBox(height: 12), settings!],
            const SizedBox(height: 14),
            _buildRules(theme),
            const SizedBox(height: 18),
            actions,
          ],
        );
      },
    );
  }

  /// 对战席位卡：按座位号列出成员，空位画虚线框等待加入；[compact] 为 true（横屏单屏排布）时压紧上下留白。
  Widget _buildSeats(ThemeData theme, bool full, {bool compact = false}) {
    final ColorScheme colors = theme.colorScheme;
    final List<Widget> tiles = <Widget>[];
    for (int seat = 0; seat < requiredPlayers; seat++) {
      // 座位之间留等宽间隔，保证席位卡在任意人数下都等宽排布。
      if (seat > 0) tiles.add(const SizedBox(width: 10));
      tiles.add(
        Expanded(
          child: _SeatTile(
            player: room.playerAt(seat),
            color: seat < seatColors.length
                ? seatColors[seat]
                : colors.primary,
            highlight: seat == room.mySeat,
            compact: compact,
          ),
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Row(
          children: <Widget>[
            Text(
              '对战席位',
              style: theme.textTheme.titleSmall?.copyWith(
                fontWeight: FontWeight.w600,
                color: colors.onSurfaceVariant,
              ),
            ),
            const SizedBox(width: 8),
            _Tag(
              text: full ? '人已到齐' : '${room.players.length}/$requiredPlayers',
              foreground: full ? const Color(0xFF2B8656) : colors.onSurfaceVariant,
              background: (full ? const Color(0xFF2B8656) : colors.onSurfaceVariant)
                  .withValues(alpha: 0.12),
            ),
          ],
        ),
        const SizedBox(height: 8),
        IntrinsicHeight(
          child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: tiles),
        ),
      ],
    );
  }

  /// 席位下方的状态说明：不在房间时讲怎么开局，在房间时按人齐/准备情况提示下一步。
  List<Widget> _buildHints(
    ThemeData theme, {
    required bool inRoom,
    required bool full,
    required bool iAmHost,
  }) {
    final ColorScheme colors = theme.colorScheme;
    final TextStyle? style = theme.textTheme.bodySmall?.copyWith(
      color: colors.onSurfaceVariant,
    );
    final String? error = room.error;
    final List<Widget> widgets = <Widget>[];
    if (!inRoom) {
      widgets.add(
        Text(
          '连同一个 Wi-Fi 或热点：一人创建房间，其他人加入即可开局。',
          style: style,
        ),
      );
    } else if (!full) {
      widgets.add(
        Row(
          children: <Widget>[
            Expanded(
              child: Text(
                iAmHost ? '房间未满：把邀请发给好友，对方加入后即可开局。' : '房间未满，等待其他玩家加入…',
                style: style,
              ),
            ),
            if (iAmHost)
              TextButton.icon(
                onPressed: onCopyInvite,
                icon: const Icon(Icons.copy, size: 16),
                label: const Text('复制邀请'),
              ),
          ],
        ),
      );
    } else if (!room.allGuestsReady) {
      widgets.add(
        Text(
          iAmHost ? '人已到齐，等对方点「准备」后即可开始。' : '人已到齐，点「准备」通知房主开局。',
          style: style,
        ),
      );
    } else {
      widgets.add(
        Text(
          iAmHost ? '人已到齐且都已准备，可以开始对战。' : '你已准备，等待房主开始对战…',
          style: style,
        ),
      );
    }
    // 房间层报错（连接失败、被移出等）单独用错误色显示，不淹没在上面的引导文字里。
    if (error != null && error.isNotEmpty) {
      widgets.add(const SizedBox(height: 6));
      widgets.add(
        Text(error, style: style?.copyWith(color: colors.error)),
      );
    }
    return widgets;
  }

  /// 规则卡：逐行带对勾的规则说明。
  Widget _buildRules(ThemeData theme) {
    final ColorScheme colors = theme.colorScheme;
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            for (int i = 0; i < rules.length; i++) ...<Widget>[
              if (i > 0) const SizedBox(height: 6),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Padding(
                    padding: const EdgeInsets.only(top: 3),
                    child: Icon(
                      Icons.check_circle_outline,
                      size: 14,
                      color: const Color(0xFF2B8656),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      rules[i],
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// 封面标题区：插画铺满，底部压一层暗渐变，左下角叠游戏名与副标题。
class _CoverHeader extends StatelessWidget {
  /// 构造：传入封面画、要叠放的文字与封面高度（横屏时压低一些）。
  const _CoverHeader({
    required this.cover,
    required this.title,
    required this.tagline,
    this.height = 196,
  });

  final CustomPainter cover;
  final String title;
  final String tagline;
  final double height;

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(18),
      child: SizedBox(
        height: height,
        width: double.infinity,
        child: Stack(
          fit: StackFit.expand,
          children: <Widget>[
            CustomPaint(painter: cover),
            // 暗渐变只压在下半部分，既保证白字可读，又不会把插画整体压暗。
            const DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  stops: <double>[0.35, 1],
                  colors: <Color>[Color(0x00000000), Color(0xB3000000)],
                ),
              ),
            ),
            Positioned(
              left: 16,
              right: 16,
              bottom: 14,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    title,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 24,
                      fontWeight: FontWeight.w800,
                      letterSpacing: 1,
                      shadows: <Shadow>[
                        Shadow(blurRadius: 8, color: Color(0x66000000)),
                      ],
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    tagline,
                    style: TextStyle(
                      color: Colors.white.withValues(alpha: 0.88),
                      fontSize: 13,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 一个对战席位：有人时显示头像、昵称与身份标签，没人时显示虚线空位。
class _SeatTile extends StatelessWidget {
  /// 构造：[player] 为 null 表示空位。
  const _SeatTile({
    required this.player,
    required this.color,
    required this.highlight,
    this.compact = false,
  });

  final LanGamePlayer? player;
  final Color color;

  /// 是否为本机所在席位，用主色描边突出。
  final bool highlight;

  /// 横屏单屏排布时压紧上下留白。
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme colors = theme.colorScheme;
    final LanGamePlayer? seated = player;
    final bool filled = seated != null;
    final BorderRadius radius = BorderRadius.circular(12);
    return AnimatedContainer(
      duration: const Duration(milliseconds: 200),
      padding: EdgeInsets.symmetric(vertical: compact ? 8 : 14, horizontal: 6),
      decoration: BoxDecoration(
        color: filled ? colors.surfaceContainerLow : Colors.transparent,
        borderRadius: radius,
        border: filled && highlight
            ? Border.all(color: colors.primary, width: 1.4)
            : null,
      ),
      // 空位用虚线框表示「还没有人」，与已坐人的实底席位一眼区分。
      foregroundDecoration: filled
          ? null
          : BoxDecoration(
              borderRadius: radius,
              border: _DashedBorder(color: colors.outline),
            ),
      child: filled
          ? _buildSeated(theme, colors, seated)
          : _buildEmpty(theme, colors),
    );
  }

  /// 已有成员：彩色首字头像、昵称与「我 / 房主 / 已准备」标签。
  Widget _buildSeated(ThemeData theme, ColorScheme colors, LanGamePlayer seated) {
    final List<Widget> tags = <Widget>[
      if (seated.isMe)
        _Tag(
          text: '我',
          foreground: colors.onPrimaryContainer,
          background: colors.primaryContainer,
        ),
      if (seated.isHost)
        const _Tag(
          text: '房主',
          foreground: Color(0xFF8A4B12),
          background: Color(0x1AB26A34),
        ),
      if (!seated.isHost)
        _Tag(
          text: seated.ready ? '已准备' : '未准备',
          foreground: seated.ready ? const Color(0xFF2B8656) : colors.onSurfaceVariant,
          background: (seated.ready ? const Color(0xFF2B8656) : colors.onSurfaceVariant)
              .withValues(alpha: 0.12),
        ),
    ];
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        _Avatar(initial: seated.initial, color: color, size: 44),
        const SizedBox(height: 8),
        Text(
          seated.name,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          textAlign: TextAlign.center,
          style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 6),
        Wrap(spacing: 4, runSpacing: 4, alignment: WrapAlignment.center, children: tags),
      ],
    );
  }

  /// 空位：虚线框里的「等待加入」。
  Widget _buildEmpty(ThemeData theme, ColorScheme colors) {
    final TextStyle? small = theme.textTheme.bodySmall?.copyWith(
      color: colors.onSurfaceVariant,
    );
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Container(
          width: 44,
          height: 44,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: colors.onSurface.withValues(alpha: 0.05),
          ),
          child: Icon(Icons.person_add_alt_1_outlined, size: 20, color: colors.outline),
        ),
        const SizedBox(height: 8),
        Text('空位', style: theme.textTheme.bodyMedium?.copyWith(color: colors.onSurfaceVariant)),
        const SizedBox(height: 2),
        Text('等待加入', style: small),
      ],
    );
  }
}

/// 圆形首字头像：淡色底 + 同色粗体字。
class _Avatar extends StatelessWidget {
  /// 构造：[size] 为直径。
  const _Avatar({required this.initial, required this.color, required this.size});

  final String initial;
  final Color color;
  final double size;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: color.withValues(alpha: 0.16),
        border: Border.all(color: color.withValues(alpha: 0.9), width: 2),
      ),
      child: Text(
        initial,
        style: TextStyle(
          color: color,
          fontSize: size * 0.42,
          fontWeight: FontWeight.w800,
        ),
      ),
    );
  }
}

/// 小标签胶囊：淡底 + 同色深字。
class _Tag extends StatelessWidget {
  /// 构造：传入文字与前景/底色。
  const _Tag({required this.text, required this.foreground, required this.background});

  final String text;
  final Color foreground;
  final Color background;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        text,
        style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: foreground),
      ),
    );
  }
}

/// 虚线圆角边框；Flutter 没有自带的虚线 BoxBorder，这里沿轮廓交替画短线实现。
class _DashedBorder extends BoxBorder {
  /// 构造：传入虚线颜色，线宽与间距固定。
  const _DashedBorder({required this.color});

  final Color color;

  /// 四边不单独取色，虚线只有一种颜色，上下边按无边返回。
  @override
  BorderSide get top => BorderSide.none;

  @override
  BorderSide get bottom => BorderSide.none;

  @override
  EdgeInsetsGeometry get dimensions => const EdgeInsets.all(1.2);

  @override
  ShapeBorder scale(double t) => this;

  @override
  bool get isUniform => true;

  @override
  void paint(
    Canvas canvas,
    Rect rect, {
    TextDirection? textDirection,
    Offset offset = Offset.zero,
    BoxShape shape = BoxShape.rectangle,
    BorderRadius? borderRadius,
  }) {
    final Paint paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.2;
    final Path path = Path()
      ..addRRect(
        (borderRadius ?? BorderRadius.zero).toRRect(rect.deflate(0.6)),
      );
    // 每 6 像素画一段、空 4 像素，得到均匀的虚线框。
    const double dash = 6;
    const double gap = 4;
    double distance = 0;
    bool drawing = true;
    for (final PathMetric metric in path.computeMetrics()) {
      distance = 0;
      drawing = true;
      while (distance < metric.length) {
        final double next = distance + (drawing ? dash : gap);
        if (drawing) {
          canvas.drawPath(
            metric.extractPath(distance, math.min(next, metric.length)),
            paint,
          );
        }
        distance = next;
        drawing = !drawing;
      }
    }
  }
}
