// ─────────────────────────────────────────────────────────────
// 文件：lib/features/leisure/builtin/minesweeper_domain.dart
// 职责：扫雷纯规则——首次点击安全布雷、数字邻接计算、空白连片展开、插旗与胜负判定。
// 对外入口：MinesweeperCell、MinesweeperState、MinesweeperLogic。
// 取舍：不可变值更新，每次操作返回新状态；随机布雷由调用方注入 nextInt，domain 无副作用。
// ─────────────────────────────────────────────────────────────

/// 单个格子的不可变状态。
final class MinesweeperCell {
  /// 构造：格子默认不显示内容，插旗与翻开独立记录。
  const MinesweeperCell({
    required this.hasMine,
    required this.revealed,
    required this.flagged,
    required this.neighborMines,
  });

  /// 地雷是否为真（开局首次点击后才真正分布）。
  final bool hasMine;

  /// 是否已被玩家翻开。
  final bool revealed;

  /// 是否被玩家插上标记旗。
  final bool flagged;

  /// 周围 8 格内的地雷数（0～8）。
  final int neighborMines;

  /// 复制并覆盖指定字段，生成新格子而不改旧棋盘快照。
  MinesweeperCell copyWith({
    bool? hasMine,
    bool? revealed,
    bool? flagged,
    int? neighborMines,
  }) => MinesweeperCell(
    hasMine: hasMine ?? this.hasMine,
    revealed: revealed ?? this.revealed,
    flagged: flagged ?? this.flagged,
    neighborMines: neighborMines ?? this.neighborMines,
  );
}

/// 一盘扫雷的完整不可变快照。
final class MinesweeperState {
  /// 构造：尺寸与雷数在创建时固定，cells 长度必须为 cols × rows。
  const MinesweeperState({
    required this.cols,
    required this.rows,
    required this.mineCount,
    required this.cells,
    required this.started,
    required this.gameOver,
    required this.won,
    required this.explodedIndex,
  });

  /// 列数。
  final int cols;

  /// 行数。
  final int rows;

  /// 地雷总数。
  final int mineCount;

  /// 按行优先排列的所有格子。
  final List<MinesweeperCell> cells;

  /// 是否已在第一次点按后完成布雷。
  final bool started;

  /// 本局是否结束（踩雷胜利或全部安全格展开胜利）。
  final bool gameOver;

  /// 是否胜利；gameOver 为 false 时无意义。
  final bool won;

  /// 导致失败的格子下标；未踩雷为 -1。
  final int explodedIndex;

  /// 当前已插旗数量，供顶部「剩余雷数」展示计算。
  int get flagCount => cells.where((MinesweeperCell c) => c.flagged).length;

  /// 复制状态并替换 cells / 结束标记等字段。
  MinesweeperState copyWith({
    List<MinesweeperCell>? cells,
    bool? started,
    bool? gameOver,
    bool? won,
    int? explodedIndex,
  }) => MinesweeperState(
    cols: cols,
    rows: rows,
    mineCount: mineCount,
    cells: List<MinesweeperCell>.unmodifiable(cells ?? this.cells),
    started: started ?? this.started,
    gameOver: gameOver ?? this.gameOver,
    won: won ?? this.won,
    explodedIndex: explodedIndex ?? this.explodedIndex,
  );
}

/// 扫雷纯逻辑入口。
abstract final class MinesweeperLogic {
  /// 新建一盘未布雷的初始棋盘（所有格子未翻开、未插旗）。
  static MinesweeperState initial({
    required int cols,
    required int rows,
    required int mineCount,
  }) => MinesweeperState(
    cols: cols,
    rows: rows,
    mineCount: mineCount,
    cells: List<MinesweeperCell>.unmodifiable(
      List<MinesweeperCell>.generate(
        cols * rows,
        (int _) => const MinesweeperCell(
          hasMine: false,
          revealed: false,
          flagged: false,
          neighborMines: 0,
        ),
      ),
    ),
    started: false,
    gameOver: false,
    won: false,
    explodedIndex: -1,
  );

  /// 返回与 index 相邻且在棋盘范围内的 8 个格子下标。
  static List<int> neighbors(MinesweeperState state, int index) {
    final int row = index ~/ state.cols;
    final int col = index % state.cols;
    final List<int> result = <int>[];
    for (int dr = -1; dr <= 1; dr++) {
      for (int dc = -1; dc <= 1; dc++) {
        // 跳过格子自身。
        if (dr == 0 && dc == 0) continue;
        final int nr = row + dr;
        final int nc = col + dc;
        // 只收落在棋盘边界内的格子。
        if (nr >= 0 && nr < state.rows && nc >= 0 && nc < state.cols) {
          result.add(nr * state.cols + nc);
        }
      }
    }
    return result;
  }

  /// 首次翻开时布雷：避开目标格及其周围一圈（剩余格子不够时才只避开目标格本身）。
  static MinesweeperState _placeMines(
    MinesweeperState state,
    int safeIndex,
    int Function(int maxExclusive) nextInt,
  ) {
    final int total = state.cols * state.rows;
    final Set<int> safeZone = <int>{
      safeIndex,
      ...neighbors(state, safeIndex),
    };
    // 若雷数太多导致安全区放不下，退化为只保证点击的这一格本身不是雷。
    final Set<int> excluded = total - safeZone.length >= state.mineCount
        ? safeZone
        : <int>{safeIndex};
    final List<int> candidates = <int>[
      for (int i = 0; i < total; i++)
        if (!excluded.contains(i)) i,
    ];
    // Fisher-Yates 洗牌候选池后取前 mineCount 个作为雷位。
    for (int i = candidates.length - 1; i > 0; i--) {
      final int j = nextInt(i + 1);
      final int tmp = candidates[i];
      candidates[i] = candidates[j];
      candidates[j] = tmp;
    }
    final Set<int> mines = candidates.take(state.mineCount).toSet();
    final List<MinesweeperCell> cells = <MinesweeperCell>[
      for (int i = 0; i < total; i++)
        MinesweeperCell(
          hasMine: mines.contains(i),
          revealed: state.cells[i].revealed,
          flagged: state.cells[i].flagged,
          neighborMines: 0,
        ),
    ];
    // 重新统计每个格子的 8 邻雷数。
    for (int i = 0; i < total; i++) {
      int count = 0;
      for (final int n in neighbors(state, i)) {
        if (cells[n].hasMine) count++;
      }
      cells[i] = cells[i].copyWith(neighborMines: count);
    }
    return state.copyWith(cells: cells, started: true);
  }

  /// 翻开指定格子（已翻开的数字格支持双击/连点数字的「快开周围」操作）；返回新状态。
  static MinesweeperState reveal(
    MinesweeperState state,
    int index, {
    required int Function(int maxExclusive) nextInt,
  }) {
    // 对局已结束或点击空格状态时不做任何变化。
    if (state.gameOver || index < 0 || index >= state.cells.length) return state;
    MinesweeperState working = state;
    if (!working.started) working = _placeMines(working, index, nextInt);
    final MinesweeperCell target = working.cells[index];
    // 已插旗的格子不能直接翻开，避免误触拔掉自己的旗。
    if (target.flagged) return working;
    // 已翻开格子的处理：若是数字且邻旗数等于数字，则快开周围未插旗的格子。
    List<int> seeds = <int>[index];
    if (target.revealed) {
      if (target.neighborMines == 0) return working;
      final List<int> adjacent = neighbors(working, index);
      final int flagsAround = adjacent
          .where((int i) => working.cells[i].flagged)
          .length;
      if (flagsAround != target.neighborMines) return working;
      seeds = <int>[
        for (final int i in adjacent)
          if (!working.cells[i].flagged && !working.cells[i].revealed) i,
      ];
      if (seeds.isEmpty) return working;
    }
    final List<MinesweeperCell> cells = List<MinesweeperCell>.of(working.cells);
    final List<int> queue = <int>[...seeds];
    int exploded = -1;
    // 广度优先连片展开 0 雷数字周围的空格，循环直到队列清空或踩雷。
    while (queue.isNotEmpty) {
      final int current = queue.removeLast();
      final MinesweeperCell cell = cells[current];
      if (cell.revealed || cell.flagged) continue;
      if (cell.hasMine) {
        exploded = current;
        cells[current] = cell.copyWith(revealed: true);
        // 踩雷后无需继续扩散其它区域，直接结束本次循环。
        break;
      }
      cells[current] = cell.copyWith(revealed: true);
      // 周围没雷时把未翻开且未插旗的邻居放进队列继续展开。
      if (cell.neighborMines == 0) {
        for (final int n in neighbors(working, current)) {
          if (!cells[n].revealed && !cells[n].flagged) queue.add(n);
        }
      }
    }
    // 若踩雷：翻开全部地雷并标记本局失败结束。
    if (exploded >= 0) {
      for (int i = 0; i < cells.length; i++) {
        if (cells[i].hasMine) cells[i] = cells[i].copyWith(revealed: true);
      }
      return working.copyWith(
        cells: cells,
        gameOver: true,
        won: false,
        explodedIndex: exploded,
      );
    }
    // 胜利判定：所有非雷格都已翻开即胜利，同时自动为剩余地雷插上旗。
    int hiddenSafe = 0;
    for (int i = 0; i < cells.length; i++) {
      final MinesweeperCell cell = cells[i];
      if (!cell.hasMine && !cell.revealed) hiddenSafe++;
      if (cell.hasMine && !cell.flagged) cells[i] = cell.copyWith(flagged: true);
    }
    final bool won = hiddenSafe == 0;
    return working.copyWith(cells: cells, gameOver: won, won: won);
  }

  /// 切换指定格子的插旗状态；已翻开或游戏结束的格子忽略。
  static MinesweeperState toggleFlag(MinesweeperState state, int index) {
    if (state.gameOver || index < 0 || index >= state.cells.length) return state;
    final MinesweeperCell cell = state.cells[index];
    if (cell.revealed) return state;
    final List<MinesweeperCell> cells = List<MinesweeperCell>.of(state.cells);
    cells[index] = cell.copyWith(flagged: !cell.flagged);
    return state.copyWith(cells: cells);
  }
}
