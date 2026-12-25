// ─────────────────────────────────────────────────────────────
// 文件：lib/features/leisure/builtin/g2048_page.dart
// 职责：2048 小游戏界面——手势滑动棋盘、分数与最高分、单步悔棋、死局提示。
// 对外入口：G2048Page。
// 取舍：规则计算委托纯 domain（g2048_domain.dart），页面只管手势识别、
//       计时器/随机源注入和最好成绩落盘；离开页面不保留未完成局。
// ─────────────────────────────────────────────────────────────

import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';

import '../leisure_store.dart';
import 'g2048_domain.dart';

/// 2048 游戏页，经典 4×4 数字合成玩法。
class G2048Page extends StatefulWidget {
  /// 无参构造，最高分由页面初始化时从 leisure.db 读取。
  const G2048Page({super.key});

  /// 创建页面状态。
  @override
  State<G2048Page> createState() => _G2048PageState();
}

class _G2048PageState extends State<G2048Page> {
  final Random _random = Random();
  // 当前 16 格数字与累计得分；初始棋盘在 State 字段声明时立即生成。
  late List<int> _cells = G2048Logic.newBoard(_random.nextInt);
  int _score = 0;
  int _best = 0;

  // 单步悔棋快照：只记上一步棋盘和分数，覆盖最近一次操作即可。
  List<int>? _previousCells;
  int _previousScore = 0;

  // 本次拖动手势累计位移，用来在松手时按位移最大的轴判定方向（慢拖和快甩都可靠）。
  Offset _dragDelta = Offset.zero;

  // 经典 2048 数字配色（浅色主题友好，数值越大色越深）。
  static const Map<int, Color> _tileColors = <int, Color>{
    2: Color(0xFFEEE4DA),
    4: Color(0xFFEDE0C8),
    8: Color(0xFFF2B179),
    16: Color(0xFFF59563),
    32: Color(0xFFF67C5F),
    64: Color(0xFFF65E3B),
    128: Color(0xFFEDCF72),
    256: Color(0xFFEDCC61),
    512: Color(0xFFEDC850),
    1024: Color(0xFFEDC53F),
    2048: Color(0xFFEDC22E),
  };

  /// 初始化：读取历史最高分，若读取失败保持 0 不影响开局。
  @override
  void initState() {
    super.initState();
    _loadBest();
  }

  /// 异步加载最高分并刷新显示；读取失败静默降级，不弹错阻断游戏。
  Future<void> _loadBest() async {
    try {
      final int best = await LeisureStore.readInt('g2048_best');
      // 读取返回时页面已退出则丢弃结果，不 setState 已销毁 State。
      if (mounted) setState(() => _best = best);
    } catch (_) {
      // 数据库暂不可用时最高分仅本次会话内存展示，不阻断棋盘玩法。
    }
  }

  /// 重开新局并清空悔棋快照；只更新内存状态，不立即写库。
  void _restart() {
    setState(() {
      _cells = G2048Logic.newBoard(_random.nextInt);
      _score = 0;
      _previousCells = null;
      _previousScore = 0;
    });
  }

  /// 悔棋回退一步；没有历史步时按钮禁用不会走到这里。
  void _undo() {
    final List<int>? previous = _previousCells;
    if (previous == null) return;
    setState(() {
      _cells = List<int>.of(previous);
      _score = _previousScore;
      _previousCells = null;
    });
  }

  /// 执行一次指定方向滑动：移动有效才补块、加分、记悔棋和保存最高分。
  void _move(G2048Direction direction) {
    final G2048MoveResult result = G2048Logic.move(_cells, direction);
    // 无效滑动（顶到墙且无合并）不消耗步数也不生成新数字。
    if (!result.moved) return;
    final List<int> spawned = G2048Logic.spawnRandom(result.cells, _random.nextInt);
    final int nextScore = _score + result.gained;
    setState(() {
      // 在 setState 中同步保存旧棋盘供悔棋使用，并原子替换新棋盘和分数。
      _previousCells = List<int>.of(_cells);
      _previousScore = _score;
      _cells = spawned;
      _score = nextScore;
      if (_score > _best) _best = _score;
    });
    // 最高分只在被刷新时写库，避免每次滑动都打开事务。
    if (nextScore > 0 && nextScore >= _best) unawaited(_saveBest(nextScore));
  }

  /// 持久化最高分；写库失败不打断对局，下次破纪录还会再尝试。
  Future<void> _saveBest(int value) async {
    try {
      await LeisureStore.writeInt('g2048_best', value);
    } catch (_) {
      // 分数已保存在内存界面中，磁盘写入失败不弹窗打断操作手感。
    }
  }

  /// 松手时按累计位移主轴换算成方向并触发滑动；位移过短视为误触忽略。
  void _handleDragEnd(DragEndDetails details) {
    final Offset delta = _dragDelta;
    _dragDelta = Offset.zero;
    // 小于 20 逻辑像素的移动多半是点按抖动，不触发方块移动。
    if (delta.distance < 20) return;
    // 横向位移绝对值更大走左右，否则走上下。
    if (delta.dx.abs() > delta.dy.abs()) {
      _move(delta.dx < 0 ? G2048Direction.left : G2048Direction.right);
    } else {
      _move(delta.dy < 0 ? G2048Direction.up : G2048Direction.down);
    }
  }

  /// 页面布局：顶部分数卡、中部 4×4 棋盘（支持滑动）和底部操作按钮。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final bool gameOver = !G2048Logic.canMove(_cells);
    return Scaffold(
      appBar: AppBar(
        title: const Text('2048'),
        actions: <Widget>[
          IconButton(
            tooltip: '悔一步',
            onPressed: _previousCells == null ? null : _undo,
            icon: const Icon(Icons.undo),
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
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Expanded(
                    child: _ScoreCard(label: '当前分数', value: '$_score'),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: _ScoreCard(label: '最高分', value: '$_best'),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              Expanded(
                child: Center(
                  child: AspectRatio(
                    aspectRatio: 1,
                    child: GestureDetector(
                      onPanStart: (DragStartDetails details) {
                        // 每次新手指接触屏幕都清空上一次的累计位移。
                        _dragDelta = Offset.zero;
                      },
                      onPanUpdate: (DragUpdateDetails details) {
                        // 累加位移并同步拦截手势，避免父级滚动视图抢走横向或纵向滑动。
                        _dragDelta += details.delta;
                      },
                      onPanEnd: _handleDragEnd,
                      child: Container(
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: theme.colorScheme.surfaceContainerHighest,
                          borderRadius: BorderRadius.circular(18),
                        ),
                        child: Stack(
                          children: <Widget>[
                            GridView.builder(
                              physics: const NeverScrollableScrollPhysics(),
                              gridDelegate:
                                  const SliverGridDelegateWithFixedCrossAxisCount(
                                    crossAxisCount: 4,
                                    crossAxisSpacing: 10,
                                    mainAxisSpacing: 10,
                                  ),
                              itemCount: 16,
                              itemBuilder: (BuildContext context, int index) {
                                final int value = _cells[index];
                                final Color bg = _tileColors[value] ?? const Color(0xFF3C3A32);
                                final Color fg = value <= 4 ? const Color(0xFF776E65) : Colors.white;
                                return AnimatedContainer(
                                  duration: const Duration(milliseconds: 100),
                                  decoration: BoxDecoration(
                                    color: value == 0 ? theme.colorScheme.surface : bg,
                                    borderRadius: BorderRadius.circular(12),
                                  ),
                                  alignment: Alignment.center,
                                  child: value == 0
                                      ? null
                                      : Text(
                                          '$value',
                                          style: TextStyle(
                                            color: fg,
                                            fontWeight: FontWeight.bold,
                                            fontSize: value >= 1024 ? 24 : 30,
                                          ),
                                        ),
                                );
                              },
                            ),
                            // 死局时叠一层半透明遮罩和再来一局按钮，仍保留悔棋入口可撤回。
                            if (gameOver)
                              Positioned.fill(
                                child: DecoratedBox(
                                  decoration: BoxDecoration(
                                    color: theme.colorScheme.surface.withValues(alpha: 0.86),
                                    borderRadius: BorderRadius.circular(14),
                                  ),
                                  child: Column(
                                    mainAxisAlignment: MainAxisAlignment.center,
                                    children: <Widget>[
                                      Text('本局结束', style: theme.textTheme.headlineSmall),
                                      const SizedBox(height: 12),
                                      Wrap(
                                        spacing: 10,
                                        children: <Widget>[
                                          if (_previousCells != null)
                                            OutlinedButton(
                                              onPressed: _undo,
                                              child: const Text('悔棋继续'),
                                            ),
                                          FilledButton(
                                            onPressed: _restart,
                                            child: const Text('再来一局'),
                                          ),
                                        ],
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 16),
              Text(
                '在棋盘上向上、下、左、右滑动，相同数字相撞会合并；合成 2048 后可以继续冲击更高分。',
                textAlign: TextAlign.center,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 分数展示小卡：标签在上、粗体数字在下，避免两列布局数字对齐不一致。
class _ScoreCard extends StatelessWidget {
  /// 构造：传入卡片标题与已格式化的数值文本。
  const _ScoreCard({required this.label, required this.value});

  final String label;
  final String value;

  /// 卡片渲染：使用主题浅底色块突出数字。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(14),
      ),
      child: Column(
        children: <Widget>[
          Text(label, style: theme.textTheme.bodySmall),
          const SizedBox(height: 2),
          Text(
            value,
            style: theme.textTheme.headlineSmall?.copyWith(fontWeight: FontWeight.bold),
          ),
        ],
      ),
    );
  }
}
