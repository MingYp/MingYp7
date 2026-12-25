// ─────────────────────────────────────────────────────────────
// 文件：lib/features/leisure/builtin/minesweeper_page.dart
// 职责：扫雷小游戏界面——难度切换、点按翻开、长按或插旗模式标记、计时与最佳用时。
// 对外入口：MinesweeperPage。
// 取舍：规则全在 minesweeper_domain.dart 纯函数里；页面只维护当前快照、
//       秒表计时器和难度配置，最佳用时按难度分别存 leisure.db。
// ─────────────────────────────────────────────────────────────

import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';

import '../leisure_store.dart';
import 'minesweeper_domain.dart';

/// 扫雷三档预设：列数、行数、雷数、中文标签与最佳用时存储键。
final class _MinePreset {
  /// 构造：固定尺寸和雷数。
  const _MinePreset(this.cols, this.rows, this.mines, this.label, this.bestKey);

  final int cols;
  final int rows;
  final int mines;
  final String label;
  final String bestKey;
}

/// 扫雷游戏页。
class MinesweeperPage extends StatefulWidget {
  /// 默认初级 9×9 十雷开局。
  const MinesweeperPage({super.key});

  /// 创建页面状态。
  @override
  State<MinesweeperPage> createState() => _MinesweeperPageState();
}

class _MinesweeperPageState extends State<MinesweeperPage> with WidgetsBindingObserver {
  static const List<_MinePreset> _presets = <_MinePreset>[
    _MinePreset(9, 9, 10, '初级 9×9', 'mines_best_easy'),
    _MinePreset(10, 14, 20, '进阶 10×14', 'mines_best_mid'),
    _MinePreset(12, 16, 32, '挑战 12×16', 'mines_best_hard'),
  ];

  final Random _random = Random();
  _MinePreset _preset = _presets.first;
  late MinesweeperState _state = MinesweeperLogic.initial(
    cols: _preset.cols,
    rows: _preset.rows,
    mineCount: _preset.mines,
  );

  Timer? _timer;
  int _seconds = 0;
  bool _flagMode = false;
  int? _bestSeconds;

  /// 初始化：挂上前后台监听，退后台时暂停秒表避免玩家切出去查资料被计时。
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_loadBest());
  }

  /// 销毁：取消秒表计时器与生命周期监听。
  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _timer?.cancel();
    super.dispose();
  }

  /// 退到后台时若本局正在计时则停表，并保留秒数以未开始/暂停样式继续。
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) {
      _stopTimer();
    }
  }

  /// 启动秒表；先取消旧计时器避免重复累加。若退后台暂停过，恢复时由下一次点击或继续自动重启。
  void _startTimerIfNeeded() {
    if (_timer != null || _state.gameOver || !_state.started) return;
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      // 页面被其它路由覆盖或不在前台时不继续累加秒数。
      if (!mounted || !(ModalRoute.of(context)?.isCurrent ?? true)) return;
      setState(() => _seconds++);
    });
  }

  /// 停止秒表计时器并置空引用。
  void _stopTimer() {
    _timer?.cancel();
    _timer = null;
  }

  /// 按当前难度键读取最佳秒数；读库失败保持 null 不展示最佳成绩。
  Future<void> _loadBest() async {
    try {
      final int value = await LeisureStore.readInt(
        _preset.bestKey,
        fallback: 0,
      );
      if (mounted) {
        setState(() => _bestSeconds = value > 0 ? value : null);
      }
    } catch (_) {
      // 无历史成绩或读取失败时不影响游戏。
    }
  }

  /// 切换难度并重开新局；旧计时器取消，成绩按新难度重新读。
  void _selectPreset(_MinePreset preset) {
    setState(() {
      _preset = preset;
      _flagMode = false;
      _seconds = 0;
      _bestSeconds = null;
      _state = MinesweeperLogic.initial(
        cols: preset.cols,
        rows: preset.rows,
        mineCount: preset.mines,
      );
    });
    _stopTimer();
    unawaited(_loadBest());
  }

  /// 重开当前难度新局。
  void _restart() => _selectPreset(_preset);

  /// 点按格子：插旗模式下切换旗子，普通模式翻开格子；触发首雷放置后启动秒表。
  void _tapCell(int index) {
    final MinesweeperState before = _state;
    final MinesweeperState next = _flagMode
        ? MinesweeperLogic.toggleFlag(before, index)
        : MinesweeperLogic.reveal(before, index, nextInt: _random.nextInt);
    if (identical(next, before)) return;
    setState(() => _state = next);
    // 首次翻开成功后秒表才开始走，玩家看棋盘布局不消耗时间。
    if (!before.started && next.started) _startTimerIfNeeded();
    // 本局结束时停表，并在胜利且用时创纪录时持久化最佳秒数。
    if (next.gameOver) {
      _stopTimer();
      if (next.won) unawaited(_recordWinTime(_seconds));
    }
  }

  /// 长按格子切换插旗，方便不用切换模式的老手快速标记。
  void _longPressCell(int index) {
    if (_state.gameOver || _state.cells[index].revealed) return;
    setState(() => _state = MinesweeperLogic.toggleFlag(_state, index));
  }

  /// 胜利成绩落盘：读取已存最佳值，若本次更快（或没有记录）则覆盖。
  Future<void> _recordWinTime(int seconds) async {
    if (seconds <= 0) return;
    try {
      final int stored = await LeisureStore.readInt(_preset.bestKey, fallback: 0);
      if (stored == 0 || seconds < stored) {
        await LeisureStore.writeInt(_preset.bestKey, seconds);
        if (mounted) setState(() => _bestSeconds = seconds);
      }
    } catch (_) {
      // 成绩写盘失败只影响下次展示最佳用时，不弹窗干扰胜利提示。
    }
  }

  /// 页面布局：难度选择片、状态条、自适应方形网格和插旗开关提示。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(
        title: const Text('扫雷'),
        actions: <Widget>[
          IconButton(
            tooltip: '重新开始',
            onPressed: _restart,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Wrap(
                spacing: 8,
                runSpacing: 6,
                alignment: WrapAlignment.center,
                children: <Widget>[
                  // 三档难度芯片，选中项高亮，切换立即重开新棋盘。
                  for (final _MinePreset preset in _presets)
                    ChoiceChip(
                      label: Text(preset.label),
                      selected: preset.label == _preset.label,
                      onSelected: (_) => _selectPreset(preset),
                    ),
                ],
              ),
              const SizedBox(height: 10),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceAround,
                children: <Widget>[
                  _InfoBadge(label: '剩余雷', value: '${_preset.mines - _state.flagCount}'),
                  _InfoBadge(label: '用时', value: '$_seconds 秒'),
                  _InfoBadge(
                    label: '最佳',
                    value: _bestSeconds == null ? '—' : '$_bestSeconds 秒',
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Expanded(
                child: Center(
                  child: AspectRatio(
                    aspectRatio: _preset.cols / _preset.rows,
                    child: Container(
                      padding: const EdgeInsets.all(4),
                      decoration: BoxDecoration(
                        color: theme.colorScheme.surfaceContainerHighest,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: GridView.builder(
                        physics: const NeverScrollableScrollPhysics(),
                        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                          crossAxisCount: _preset.cols,
                        ),
                        itemCount: _state.cells.length,
                        itemBuilder: (BuildContext context, int index) {
                          final MinesweeperCell cell = _state.cells[index];
                          return _MineCellView(
                            cell: cell,
                            exploded: _state.explodedIndex == index,
                            onTap: () => _tapCell(index),
                            onLongPress: () => _longPressCell(index),
                          );
                        },
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 10),
              Row(
                children: <Widget>[
                  Expanded(
                    child: FilterChip(
                      avatar: Icon(
                        _flagMode ? Icons.flag : Icons.touch_app_outlined,
                        size: 18,
                      ),
                      label: Text(_flagMode ? '插旗模式：点格子插旗/拔旗' : '普通模式：长按也可插旗'),
                      selected: _flagMode,
                      onSelected: (bool value) {
                        if (mounted) setState(() => _flagMode = value);
                      },
                    ),
                  ),
                  if (_state.gameOver) ...<Widget>[
                    const SizedBox(width: 8),
                    FilledButton.tonal(
                      onPressed: _restart,
                      child: Text(_state.won ? '赢了！再来' : '踩雷了，重开'),
                    ),
                  ],
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 顶部状态小徽标。
class _InfoBadge extends StatelessWidget {
  /// 构造：传入标题和值。
  const _InfoBadge({required this.label, required this.value});

  final String label;
  final String value;

  /// 渲染上下两行小字标签和粗体数值。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Column(
      children: <Widget>[
        Text(label, style: theme.textTheme.bodySmall),
        Text(value, style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold)),
      ],
    );
  }
}

/// 单个扫雷格渲染：未翻开凸起灰色方块，翻开浅底显示彩色数字或雷。
class _MineCellView extends StatelessWidget {
  /// 构造：传入格子快照、是否爆炸点与交互回调。
  const _MineCellView({
    required this.cell,
    required this.exploded,
    required this.onTap,
    required this.onLongPress,
  });

  final MinesweeperCell cell;
  final bool exploded;
  final VoidCallback onTap;
  final VoidCallback onLongPress;

  // 经典扫雷 1～8 数字配色。
  static const List<Color> _numberColors = <Color>[
    Colors.transparent,
    Color(0xFF2B5CB8),
    Color(0xFF2B8656),
    Color(0xFFC83737),
    Color(0xFF5D3BA8),
    Color(0xFF9C3B2B),
    Color(0xFF1F8489),
    Color(0xFF333333),
    Color(0xFF777777),
  ];

  /// 构建格子按钮；使用 InkWell 支持鼠标与手指点按，外接 GestureDetector 支持长按。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    Widget? child;
    Color background;
    if (cell.revealed) {
      background = exploded ? const Color(0xFFE56B6F) : theme.colorScheme.surface;
      if (cell.hasMine) {
        child = const Icon(Icons.brightness_2, size: 18, color: Colors.black87);
      } else if (cell.neighborMines > 0) {
        child = Text(
          '${cell.neighborMines}',
          style: TextStyle(
            fontWeight: FontWeight.bold,
            fontSize: 15,
            color: _numberColors[cell.neighborMines],
          ),
        );
      } else {
        child = const SizedBox.shrink();
      }
    } else {
      background = theme.colorScheme.secondaryContainer;
      child = cell.flagged
          ? const Icon(Icons.flag, size: 16, color: Color(0xFFC83737))
          : null;
    }
    return Padding(
      padding: const EdgeInsets.all(1),
      child: Material(
        color: background,
        borderRadius: BorderRadius.circular(3),
        child: InkWell(
          onTap: onTap,
          onLongPress: onLongPress,
          borderRadius: BorderRadius.circular(3),
          child: Center(child: child),
        ),
      ),
    );
  }
}
