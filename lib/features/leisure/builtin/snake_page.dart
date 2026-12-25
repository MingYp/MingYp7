// ─────────────────────────────────────────────────────────────
// 文件：lib/features/leisure/builtin/snake_page.dart
// 职责：贪吃蛇小游戏界面——定时步进、棋盘绘制、屏幕方向键与滑动转向、穿墙开关与最高分。
// 对外入口：SnakePage。
// 取舍：切后台或退到路由下层时自动暂停计时器，避免回来时蛇已经撞死；
//       移动规则交给纯 snake_domain.dart，本页只管理计时器与渲染。
// ─────────────────────────────────────────────────────────────

import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';

import '../leisure_store.dart';
import 'snake_domain.dart';

/// 贪吃蛇游戏页。
class SnakePage extends StatefulWidget {
  /// 无参构造；最高分在初始化时异步读取。
  const SnakePage({super.key});

  /// 创建页面状态。
  @override
  State<SnakePage> createState() => _SnakePageState();
}

class _SnakePageState extends State<SnakePage> with WidgetsBindingObserver {
  static const int _width = 18;
  static const int _height = 24;

  final Random _random = Random();
  Timer? _timer;
  late SnakeGameSnapshot _snapshot;

  // 方向缓冲：同一帧连按两个方向时只排队一步，下一拍立即消费，减少误操作。
  SnakeDirection? _queuedDirection;
  bool _paused = false;
  bool _wrapWalls = false;
  int _best = 0;

  // 已写入数据库的最高分，只有内存最高分超过它时才真正落盘，避免每帧写库。
  int _savedBest = 0;

  // 棋盘滑动手势累计位移，松手后换算为转向请求。
  Offset _panDelta = Offset.zero;

  /// 初始化：建初始蛇、启动步进计时器并异步读取最高分；监听前后台以便退后台自动暂停。
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _snapshot = SnakeLogic.initial(
      width: _width,
      height: _height,
      nextInt: _random.nextInt,
    );
    _startTimer();
    unawaited(_loadBest());
  }

  /// 释放计时器与生命周期监听，避免页面销毁后回调访问 State。
  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _timer?.cancel();
    super.dispose();
  }

  /// 应用进入后台或隐藏时暂停蛇步进（若尚未结束），恢复前台仍保持暂停等用户点继续。
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed && !_paused && !_snapshot.gameOver) {
      _pause();
    }
  }

  /// 读取持久化最高分；失败时只保留本次会话内的最高记录。
  Future<void> _loadBest() async {
    try {
      final int best = await LeisureStore.readInt('snake_best');
      if (mounted) {
        setState(() {
          _best = max(_best, best);
          _savedBest = max(_savedBest, best);
        });
      }
    } catch (_) {
      // 读库失败不影响蛇正常移动。
    }
  }

  /// 启动周期计时器；周期随分数提高略微缩短（最快 95ms），蛇越长越紧张。
  void _startTimer() {
    _timer?.cancel();
    final int milliseconds = max(95, 170 - _snapshot.score * 2);
    _timer = Timer.periodic(Duration(milliseconds: milliseconds), (_) => _tick());
  }

  /// 单次定时推进：暂停、游戏结束或路由不在栈顶时直接跳过本拍。
  void _tick() {
    // 页面被其它全屏路由盖住时 ModalRoute.isCurrent 为 false，蛇不应偷跑。
    final bool routeCurrent = ModalRoute.of(context)?.isCurrent ?? true;
    if (!mounted || _paused || _snapshot.gameOver || !routeCurrent) return;
    final int oldScore = _snapshot.score;
    final SnakeGameSnapshot next = SnakeLogic.step(
      current: _snapshot,
      width: _width,
      height: _height,
      wrapWalls: _wrapWalls,
      nextInt: _random.nextInt,
      nextDirection: _queuedDirection,
    );
    _queuedDirection = null;
    final int nextBest = max(_best, next.score * 10);
    setState(() {
      // 更新蛇、食物与内存最高分；HUD 上的得分与最高分同帧变化。
      _snapshot = next;
      _best = nextBest;
    });
    // 吃到食物后步进周期缩短，重启计时器应用新节奏；撞死则立即停表。
    if (next.gameOver) {
      _timer?.cancel();
    } else if (next.score != oldScore) {
      _startTimer();
    }
    // 内存最高分超过已落盘值时才异步写库，失败不标记已存以便后续重试。
    if (nextBest > _savedBest) {
      _savedBest = nextBest;
      unawaited(_saveBest(nextBest));
    }
  }

  /// 保存最高分；写库异常时回退已存标记，下一次创纪录或结算时还能重试。
  Future<void> _saveBest(int points) async {
    try {
      await LeisureStore.writeInt('snake_best', points);
    } catch (_) {
      // 写库失败允许后续重试，不中断游戏节奏。
      if (points <= _savedBest) _savedBest = 0;
    }
  }

  /// 请求转向：反向输入直接丢弃，其余进入缓冲队列在下一拍生效。
  void _turn(SnakeDirection direction) {
    // 游戏结束后点击方向键无反应，需先点「再来一局」。
    if (_snapshot.gameOver) return;
    if (_snapshot.direction.isOppositeOf(direction)) return;
    setState(() {
      _queuedDirection = direction;
      // 用户点方向键也算操作意图，若处于暂停状态则顺便继续让蛇立即响应。
      if (_paused) _paused = false;
    });
  }

  /// 进入暂停态并取消计时器（退后台自动调用）；已经暂停时不重复 setState。
  void _pause() {
    if (_paused || _snapshot.gameOver) return;
    setState(() => _paused = true);
    _timer?.cancel();
  }

  /// 暂停或继续切换；继续时重置计时器起点避免恢复瞬间连跳多格。
  void _togglePause() {
    if (_snapshot.gameOver) return;
    setState(() => _paused = !_paused);
    if (_paused) {
      _timer?.cancel();
    } else {
      _startTimer();
    }
  }

  /// 切换穿墙模式并重开一局，避免半途中切换改变玩家对当前局的预期。
  void _toggleWrap(bool value) {
    setState(() => _wrapWalls = value);
    _restart();
  }

  /// 重新开始新局并恢复自动计时。
  void _restart() {
    setState(() {
      _snapshot = SnakeLogic.initial(
        width: _width,
        height: _height,
        nextInt: _random.nextInt,
      );
      _queuedDirection = null;
      _paused = false;
    });
    _startTimer();
  }

  /// 滑动手势结束：根据累计位移主轴转为上/下/左/右转向。
  void _finishPan(DragEndDetails details) {
    final Offset delta = _panDelta;
    _panDelta = Offset.zero;
    if (delta.distance < 18) return;
    if (delta.dx.abs() > delta.dy.abs()) {
      _turn(delta.dx > 0 ? SnakeDirection.right : SnakeDirection.left);
    } else {
      _turn(delta.dy > 0 ? SnakeDirection.down : SnakeDirection.up);
    }
  }

  /// 页面布局：分数与开关栏、自适应方形偏长网格画布、方向控制键盘。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(
        title: const Text('贪吃蛇'),
        actions: <Widget>[
          IconButton(
            tooltip: _paused ? '继续' : '暂停',
            onPressed: _togglePause,
            icon: Icon(_paused ? Icons.play_arrow : Icons.pause),
          ),
          IconButton(
            tooltip: '重新开始',
            onPressed: _restart,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
          child: Column(
            children: <Widget>[
              Row(
                children: <Widget>[
                  Expanded(
                    child: Text('得分：${_snapshot.score * 10}  最高：$_best', style: theme.textTheme.titleMedium),
                  ),
                  const Text('穿墙'),
                  Switch(value: _wrapWalls, onChanged: _toggleWrap),
                ],
              ),
              Expanded(
                child: Center(
                  child: AspectRatio(
                    aspectRatio: _width / _height,
                    child: GestureDetector(
                      onPanStart: (_) => _panDelta = Offset.zero,
                      onPanUpdate: (DragUpdateDetails details) {
                        // 手势过程中实时转向比等松手更灵敏，但加阈值避免原地抖动连转。
                        _panDelta += details.delta;
                        if (_panDelta.distance >= 26) {
                          _turnFromDelta(_panDelta);
                          _panDelta = Offset.zero;
                        }
                      },
                      onPanEnd: _finishPan,
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(16),
                        child: CustomPaint(
                          painter: _SnakePainter(
                            snapshot: _snapshot,
                            width: _width,
                            height: _height,
                            gridLine: theme.dividerColor.withValues(alpha: 0.35),
                            background: theme.brightness == Brightness.dark
                                ? const Color(0xFF16231C)
                                : const Color(0xFFEEF6EE),
                            snakeColor: const Color(0xFF2B8656),
                            headColor: const Color(0xFF1D5C3B),
                            foodColor: const Color(0xFFD9534F),
                          ),
                          child: const SizedBox.expand(),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              if (_snapshot.gameOver)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: FilledButton.icon(
                    onPressed: _restart,
                    icon: const Icon(Icons.replay),
                    label: Text('游戏结束 · 得分 ${_snapshot.score * 10}，再来一局'),
                  ),
                )
              else
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                    _paused ? '已暂停，点击右上角继续或点方向键恢复' : '滑动棋盘或点击下方方向键转向',
                    style: theme.textTheme.bodySmall,
                  ),
                ),
              const SizedBox(height: 8),
              _DirectionPad(onDirection: _turn),
            ],
          ),
        ),
      ),
    );
  }

  /// 手势过程中按当前位移方向立即触发一次转向。
  void _turnFromDelta(Offset delta) {
    if (delta.dx.abs() > delta.dy.abs()) {
      _turn(delta.dx > 0 ? SnakeDirection.right : SnakeDirection.left);
    } else {
      _turn(delta.dy > 0 ? SnakeDirection.down : SnakeDirection.up);
    }
  }
}

/// 屏幕方向键十字键盘：中心留空，四向圆角按钮便于单手拇指操作。
class _DirectionPad extends StatelessWidget {
  /// 构造：传入转向回调。
  const _DirectionPad({required this.onDirection});

  final void Function(SnakeDirection direction) onDirection;

  /// 构建十字方向键布局。
  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 126,
      child: Center(
        child: SizedBox(
          width: 210,
          child: Stack(
            alignment: Alignment.center,
            children: <Widget>[
              Positioned(
                top: 0,
                child: _PadButton(
                  icon: Icons.keyboard_arrow_up,
                  onTap: () => onDirection(SnakeDirection.up),
                ),
              ),
              Positioned(
                left: 0,
                child: _PadButton(
                  icon: Icons.keyboard_arrow_left,
                  onTap: () => onDirection(SnakeDirection.left),
                ),
              ),
              Positioned(
                right: 0,
                child: _PadButton(
                  icon: Icons.keyboard_arrow_right,
                  onTap: () => onDirection(SnakeDirection.right),
                ),
              ),
              Positioned(
                bottom: 0,
                child: _PadButton(
                  icon: Icons.keyboard_arrow_down,
                  onTap: () => onDirection(SnakeDirection.down),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 单个方向按钮。
class _PadButton extends StatelessWidget {
  /// 构造：传入方向图标与点击回调。
  const _PadButton({required this.icon, required this.onTap});

  final IconData icon;
  final VoidCallback onTap;

  /// 渲染 52dp 方形圆角按钮。
  @override
  Widget build(BuildContext context) => SizedBox(
    width: 58,
    height: 58,
    child: FilledButton.tonal(
      style: FilledButton.styleFrom(padding: EdgeInsets.zero),
      onPressed: onTap,
      child: Icon(icon, size: 30),
    ),
  );
}

/// 贪吃蛇棋盘绘制器：画浅网格、蛇身圆角块、蛇头圆眼和圆形食物。
class _SnakePainter extends CustomPainter {
  /// 构造：所有绘制所需快照与颜色由外部注入，不在 paint 里改游戏状态。
  const _SnakePainter({
    required this.snapshot,
    required this.width,
    required this.height,
    required this.gridLine,
    required this.background,
    required this.snakeColor,
    required this.headColor,
    required this.foodColor,
  });

  final SnakeGameSnapshot snapshot;
  final int width;
  final int height;
  final Color gridLine;
  final Color background;
  final Color snakeColor;
  final Color headColor;
  final Color foodColor;

  /// 执行绘制；先铺背景与网格，再画食物和蛇身。
  @override
  void paint(Canvas canvas, Size size) {
    final Paint paint = Paint();
    canvas.drawRect(Offset.zero & size, paint..color = background);
    final double cellW = size.width / width;
    final double cellH = size.height / height;
    // 网格线帮助玩家目测距离与对齐，透明度压低不抢主体。
    paint
      ..color = gridLine
      ..strokeWidth = 1;
    for (int x = 1; x < width; x++) {
      canvas.drawLine(Offset(x * cellW, 0), Offset(x * cellW, size.height), paint);
    }
    for (int y = 1; y < height; y++) {
      canvas.drawLine(Offset(0, y * cellH), Offset(size.width, y * cellH), paint);
    }
    // 食物画成鲜红色圆点并留一点内边距。
    final (int fx, int fy) = snapshot.food;
    paint.color = foodColor;
    canvas.drawCircle(
      Offset((fx + 0.5) * cellW, (fy + 0.5) * cellH),
      min(cellW, cellH) * 0.38,
      paint,
    );
    // 蛇身从尾到头依次画圆角矩形，蛇头用更深颜色区分方向感。
    for (int i = snapshot.body.length - 1; i >= 0; i--) {
      final (int x, int y) = snapshot.body[i];
      paint.color = i == 0 ? headColor : snakeColor;
      final Rect rect = Rect.fromLTWH(x * cellW + 1, y * cellH + 1, cellW - 2, cellH - 2);
      canvas.drawRRect(RRect.fromRectAndRadius(rect, const Radius.circular(4)), paint);
    }
  }

  /// 只有快照或尺寸颜色变化才重绘，避免无意义刷新。
  @override
  bool shouldRepaint(covariant _SnakePainter oldDelegate) =>
      oldDelegate.snapshot != snapshot ||
      oldDelegate.background != background ||
      oldDelegate.width != width ||
      oldDelegate.height != height;
}
