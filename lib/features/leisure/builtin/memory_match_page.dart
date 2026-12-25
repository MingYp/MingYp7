// ─────────────────────────────────────────────────────────────
// 文件：lib/features/leisure/builtin/memory_match_page.dart
// 职责：记忆翻牌小游戏界面——16 张牌（8 对图标）配对、翻错短暂展示后盖回、步数与最佳成绩。
// 对外入口：MemoryMatchPage。
// 取舍：延时盖牌计时器在重开与 dispose 时必须取消，防止旧定时器把新局刚翻的牌盖回去。
// ─────────────────────────────────────────────────────────────

import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';

import '../leisure_store.dart';
import 'memory_match_domain.dart';

/// 记忆翻牌游戏页。
class MemoryMatchPage extends StatefulWidget {
  /// 无参构造，8 对共 16 张牌。
  const MemoryMatchPage({super.key});

  /// 创建页面状态。
  @override
  State<MemoryMatchPage> createState() => _MemoryMatchPageState();
}

class _MemoryMatchPageState extends State<MemoryMatchPage> {
  // 8 组容易一眼区分的图标；值存索引，展示用对应图标。
  static const List<IconData> _icons = <IconData>[
    Icons.local_florist_outlined,
    Icons.music_note_outlined,
    Icons.anchor,
    Icons.bolt_outlined,
    Icons.eco_outlined,
    Icons.rocket_launch_outlined,
    Icons.cake_outlined,
    Icons.wb_sunny_outlined,
  ];

  final Random _random = Random();
  late List<int> _deck = MemoryDeckLogic.buildDeck(8, _random.nextInt);

  // 当前已翻开的牌下标（最多同时保留 2 张）。
  final List<int> _openIndices = <int>[];
  bool _mismatchShowing = false;
  Timer? _mismatchTimer;
  Timer? _elapsedTimer;
  int _moves = 0;
  int _seconds = 0;
  int? _bestMoves;

  /// 初始化：读取历史最少步数记录。
  @override
  void initState() {
    super.initState();
    unawaited(_loadBest());
  }

  /// 页面销毁时取消所有计时器，避免盖牌回调打到新 State 或已销毁 State。
  @override
  void dispose() {
    _mismatchTimer?.cancel();
    _elapsedTimer?.cancel();
    super.dispose();
  }

  /// 读取最少步数最佳成绩；未通关过或读库失败则保持 null。
  Future<void> _loadBest() async {
    try {
      final int best = await LeisureStore.readInt('memory_best_moves');
      if (mounted) setState(() => _bestMoves = best > 0 ? best : null);
    } catch (_) {
      // 读库失败只影响最佳记录展示。
    }
  }

  /// 第一次翻牌时启动秒表；路由不在顶层或应用退后台时不计秒。
  void _ensureTimer() {
    if (_elapsedTimer != null) return;
    _elapsedTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      if (!(ModalRoute.of(context)?.isCurrent ?? true)) return;
      if (WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) return;
      setState(() => _seconds++);
    });
  }

  /// 开新局：先取消旧的盖牌计时器，再清空翻开列表与计数并重新洗牌。
  void _restart() {
    _mismatchTimer?.cancel();
    _elapsedTimer?.cancel();
    _elapsedTimer = null;
    setState(() {
      _deck = MemoryDeckLogic.buildDeck(8, _random.nextInt);
      _openIndices.clear();
      _matchedSet.clear();
      _mismatchShowing = false;
      _moves = 0;
      _seconds = 0;
    });
  }

  /// 翻开一张牌：忽略已配对/已翻开或正在展示错牌的点击；两张翻齐后判配对。
  void _tapCard(int index) {
    // 正在展示一对未配对的牌时锁住点击，等盖回后再接受下一次操作。
    if (_mismatchShowing) return;
    final bool alreadyMatched = _isMatched(index);
    if (alreadyMatched || _openIndices.contains(index)) return;
    _ensureTimer();
    setState(() {
      // 把新牌加入翻开列表；已有两张说明是第二次点选，计一次尝试步数。
      _openIndices.add(index);
      if (_openIndices.length == 2) _moves++;
    });
    // 翻满两张时判断图案是否一致。
    if (_openIndices.length == 2) {
      final int a = _openIndices[0];
      final int b = _openIndices[1];
      if (_deck[a] == _deck[b]) {
        // 配对成功：两张牌转入已配对集合并清空临时翻开列表，之后检查是否全部配对完成。
        setState(() {
          _matchedSet.addAll(<int>[a, b]);
          _openIndices.clear();
        });
        if (_isAllMatched()) unawaited(_onWin());
      } else {
        // 未配对：标记展示中并在 800ms 后把这两张盖回去。
        _mismatchShowing = true;
        _mismatchTimer?.cancel();
        _mismatchTimer = Timer(const Duration(milliseconds: 800), () {
          if (!mounted) return;
          setState(() {
            _openIndices.clear();
            _mismatchShowing = false;
          });
        });
      }
    }
  }

  /// 判断某张牌是否已配对成功；查已配对集合即可。
  bool _isMatched(int index) => _matchedSet.contains(index);

  /// 已配对成功的牌下标集合；配对成功立即归入此集合保持正面朝上。
  final Set<int> _matchedSet = <int>{};

  /// 判断整副牌是否全部配对完成。
  bool _isAllMatched() => _matchedSet.length == _deck.length;

  /// 通关处理：停秒表、更新并持久化最少步数。
  Future<void> _onWin() async {
    _elapsedTimer?.cancel();
    _elapsedTimer = null;
    if (_bestMoves == null || _moves < _bestMoves!) {
      setState(() => _bestMoves = _moves);
    }
    try {
      final int stored = await LeisureStore.readInt('memory_best_moves');
      if (stored == 0 || _moves < stored) {
        await LeisureStore.writeInt('memory_best_moves', _moves);
      }
    } catch (_) {
      // 成绩保存失败不影响通关界面。
    }
  }

  /// 构建 4×4 卡牌网格与顶部数据栏。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(
        title: const Text('记忆翻牌'),
        actions: <Widget>[
          IconButton(
            tooltip: '重新开始',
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
                mainAxisAlignment: MainAxisAlignment.spaceAround,
                children: <Widget>[
                  Text('步数：$_moves', style: theme.textTheme.titleMedium),
                  Text('用时：$_seconds 秒', style: theme.textTheme.titleMedium),
                  Text(
                    '最少：${_bestMoves ?? '—'}',
                    style: theme.textTheme.titleMedium,
                  ),
                ],
              ),
              const SizedBox(height: 16),
              Expanded(
                child: GridView.builder(
                  physics: const NeverScrollableScrollPhysics(),
                  gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: 4,
                    crossAxisSpacing: 10,
                    mainAxisSpacing: 10,
                  ),
                  itemCount: _deck.length,
                  itemBuilder: (BuildContext context, int index) {
                    // 在 _openIndices 中的牌也属于正面朝上，与已配对集合一起计算展示状态。
                    final bool faceUp = _openIndices.contains(index) || _matchedSet.contains(index);
                    final bool matched = _matchedSet.contains(index);
                    return Material(
                      color: matched
                          ? theme.colorScheme.primaryContainer
                          : faceUp
                          ? theme.colorScheme.surface
                          : theme.colorScheme.primary,
                      borderRadius: BorderRadius.circular(14),
                      child: InkWell(
                        borderRadius: BorderRadius.circular(14),
                        onTap: () => _tapCard(index),
                        child: Center(
                          child: faceUp
                              ? Icon(
                                  _icons[_deck[index]],
                                  size: 32,
                                  color: matched
                                      ? theme.colorScheme.onPrimaryContainer
                                      : theme.colorScheme.primary,
                                )
                              : Icon(
                                  Icons.question_mark,
                                  color: theme.colorScheme.onPrimary,
                                ),
                        ),
                      ),
                    );
                  },
                ),
              ),
              const SizedBox(height: 12),
              if (_isAllMatched())
                FilledButton.icon(
                  onPressed: _restart,
                  icon: const Icon(Icons.replay),
                  label: Text('全部配对！$_moves 步完成，再玩一次'),
                )
              else
                Text(
                  '翻出两张相同图案的牌即可配对消除；记住它们的位置，用最少步数完成全部 8 对。',
                  textAlign: TextAlign.center,
                  style: theme.textTheme.bodySmall,
                ),
            ],
          ),
        ),
      ),
    );
  }
}
