// ─────────────────────────────────────────────────────────────
// 文件：lib/features/leisure/builtin/slide_puzzle_page.dart
// 职责：数字华容道界面——3×3 / 4×4 规格切换、点相邻块移动、步数/计时与最佳步数记录。
// 对外入口：SlidePuzzlePage。
// 取舍：可解性与规则在纯 slide_domain.dart；页面只管点击、计时和最好成绩落盘。
// ─────────────────────────────────────────────────────────────

import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';

import '../leisure_store.dart';
import 'slide_domain.dart';

/// 数字华容道游戏页。
class SlidePuzzlePage extends StatefulWidget {
  /// 默认 4×4 十五数字开局。
  const SlidePuzzlePage({super.key});

  /// 创建页面状态。
  @override
  State<SlidePuzzlePage> createState() => _SlidePuzzlePageState();
}

class _SlidePuzzlePageState extends State<SlidePuzzlePage> {
  final Random _random = Random();
  int _side = 4;
  late List<int> _tiles = SlideLogic.shuffled(_side, _random.nextInt);
  int _moves = 0;
  int _seconds = 0;
  Timer? _timer;
  int? _bestMoves;

  /// 初始化并读取当前规格最佳步数。
  @override
  void initState() {
    super.initState();
    unawaited(_loadBest());
  }

  /// 销毁计时器防止页面退出后仍触发 setState。
  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  /// 按规格读取最少步数记录（key 按 3×3 与 4×4 分开）。
  String get _bestKey => 'slide_best_moves_${_side}x$_side';

  /// 异步读取最佳步数；失败保持 null 显示占位符。
  Future<void> _loadBest() async {
    try {
      final int best = await LeisureStore.readInt(_bestKey);
      if (mounted) setState(() => _bestMoves = best > 0 ? best : null);
    } catch (_) {
      // 读库失败不阻断开局。
    }
  }

  /// 首次有效移动后启动秒表，切后台或路由不在顶层时暂停累加。
  void _ensureTimer() {
    if (_timer != null) return;
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      if (!(ModalRoute.of(context)?.isCurrent ?? true)) return;
      if (WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) return;
      setState(() => _seconds++);
    });
  }

  /// 切换规格并重新打乱。
  void _changeSide(int side) {
    _timer?.cancel();
    _timer = null;
    setState(() {
      _side = side;
      _tiles = SlideLogic.shuffled(side, _random.nextInt);
      _moves = 0;
      _seconds = 0;
      _bestMoves = null;
    });
    unawaited(_loadBest());
  }

  /// 重开当前规格新局。
  void _restart() => _changeSide(_side);

  /// 点按方块尝试滑动；只有合法相邻块才计步和启动计时，完成后停表并保存最佳步数。
  void _tap(int index) {
    final List<int>? next = SlideLogic.tap(_tiles, index, _side);
    if (next == null) return;
    final int moves = _moves + 1;
    final bool solved = SlideLogic.isSolved(next);
    setState(() {
      // 同步更新棋盘、步数，并在通关时刷新内存最佳步数。
      _tiles = next;
      _moves = moves;
      if (solved && (_bestMoves == null || moves < _bestMoves!)) {
        _bestMoves = moves;
      }
    });
    _ensureTimer();
    if (solved) {
      _timer?.cancel();
      _timer = null;
      unawaited(_saveBest(moves));
    }
  }

  /// 写入最佳步数；仅在新成绩更优时落盘。
  Future<void> _saveBest(int moves) async {
    try {
      final int stored = await LeisureStore.readInt(_bestKey);
      if (stored == 0 || moves < stored) {
        await LeisureStore.writeInt(_bestKey, moves);
      }
    } catch (_) {
      // 存储失败不影响通关提示展示。
    }
  }

  /// 构建页面：规格切换、指标栏、正方形棋盘和通关横幅。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final bool solved = SlideLogic.isSolved(_tiles);
    return Scaffold(
      appBar: AppBar(
        title: const Text('数字华容道'),
        actions: <Widget>[
          IconButton(
            tooltip: '重新打乱',
            onPressed: _restart,
            icon: const Icon(Icons.shuffle),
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
                mainAxisAlignment: MainAxisAlignment.center,
                children: <Widget>[
                  ChoiceChip(
                    label: const Text('3×3 热身'),
                    selected: _side == 3,
                    onSelected: (_) => _changeSide(3),
                  ),
                  const SizedBox(width: 12),
                  ChoiceChip(
                    label: const Text('4×4 经典'),
                    selected: _side == 4,
                    onSelected: (_) => _changeSide(4),
                  ),
                ],
              ),
              const SizedBox(height: 14),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceAround,
                children: <Widget>[
                  _SlideStat(label: '步数', value: '$_moves'),
                  _SlideStat(label: '用时', value: '$_seconds 秒'),
                  _SlideStat(label: '最少步数', value: _bestMoves == null ? '—' : '$_bestMoves'),
                ],
              ),
              const SizedBox(height: 14),
              Expanded(
                child: Center(
                  child: AspectRatio(
                    aspectRatio: 1,
                    child: Container(
                      padding: const EdgeInsets.all(8),
                      decoration: BoxDecoration(
                        color: theme.colorScheme.surfaceContainerHighest,
                        borderRadius: BorderRadius.circular(18),
                      ),
                      child: GridView.builder(
                        physics: const NeverScrollableScrollPhysics(),
                        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                          crossAxisCount: _side,
                          crossAxisSpacing: 8,
                          mainAxisSpacing: 8,
                        ),
                        itemCount: _tiles.length,
                        itemBuilder: (BuildContext context, int index) {
                          final int value = _tiles[index];
                          // 空格渲染为透明占位槽，其余数字块按是否正确归位着色。
                          if (value == 0) return const SizedBox.shrink();
                          final bool inPlace = value == index + 1;
                          return Material(
                            color: inPlace
                                ? theme.colorScheme.primaryContainer
                                : theme.colorScheme.surface,
                            borderRadius: BorderRadius.circular(12),
                            elevation: 1,
                            child: InkWell(
                              borderRadius: BorderRadius.circular(12),
                              onTap: () => _tap(index),
                              child: Center(
                                child: Text(
                                  '$value',
                                  style: theme.textTheme.headlineMedium?.copyWith(
                                    fontWeight: FontWeight.bold,
                                    color: inPlace
                                        ? theme.colorScheme.onPrimaryContainer
                                        : theme.colorScheme.onSurface,
                                  ),
                                ),
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 12),
              if (solved)
                FilledButton.icon(
                  onPressed: _restart,
                  icon: const Icon(Icons.celebration_outlined),
                  label: Text('已复原！共 $_moves 步、$_seconds 秒，再来一局'),
                )
              else
                Text(
                  '点击与空白格相邻的数字块即可滑动；颜色较深表示已经回到正确位置。',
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

/// 指标小列：上方标题、下方数值。
class _SlideStat extends StatelessWidget {
  /// 构造：传入标签和展示文本。
  const _SlideStat({required this.label, required this.value});

  final String label;
  final String value;

  /// 构建标签与数值列。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Column(
      children: <Widget>[
        Text(label, style: theme.textTheme.bodySmall),
        Text(value, style: theme.textTheme.titleLarge?.copyWith(fontWeight: FontWeight.bold)),
      ],
    );
  }
}
