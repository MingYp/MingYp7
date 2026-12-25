// ─────────────────────────────────────────────────────────────
// 文件：lib/features/leisure/builtin/g2048_domain.dart
// 职责：2048 小游戏的纯棋盘规则——四方向滑动合并、随机补块、死局判定。
// 对外入口：G2048Logic、G2048MoveResult、G2048Direction。
// 取舍：纯 Dart 无副作用；随机数由调用方以回调注入，不在 domain 里持有随机源或计时器。
// ─────────────────────────────────────────────────────────────

/// 2048 的四个滑动方向。
enum G2048Direction {
  /// 向左合并。
  left,

  /// 向右合并。
  right,

  /// 向上合并。
  up,

  /// 向下合并。
  down,
}

/// 一次滑动尝试的结果：新棋盘、本次得分增量以及是否真的发生了移动。
final class G2048MoveResult {
  /// 构造：冻结 16 格列表，避免外部修改棋盘缓存。
  G2048MoveResult({
    required List<int> cells,
    required this.gained,
    required this.moved,
  }) : cells = List<int>.unmodifiable(cells);

  /// 长度为 16 的新棋盘，空格为 0。
  final List<int> cells;

  /// 本次合并产生的分数总和。
  final int gained;

  /// 是否有任何方块移动或合并；false 时调用方不应补块也不应加分。
  final bool moved;
}

/// 2048 纯规则计算入口，所有方法不修改传入列表。
abstract final class G2048Logic {
  /// 标准 4×4 棋盘格数。
  static const int size = 4;

  /// 新建空棋盘；若给了 nextInt 则立即随机补两块开局。
  static List<int> newBoard(int Function(int maxExclusive) nextInt) =>
      spawnRandom(spawnRandom(List<int>.filled(size * size, 0), nextInt), nextInt);

  /// 对单行（从左到右语义，右/下方向由调用方反转）执行压缩与相邻等值合并。
  static ({List<int> line, int gained}) slideLine(List<int> line) {
    // 先剔除 0，让非零方块紧挨着再判断合并。
    final List<int> compact = <int>[
      for (final int value in line)
        if (value != 0) value,
    ];
    final List<int> merged = <int>[];
    int gained = 0;
    // 相邻两个相同数字合成两倍并跳过一个，不能二次连锁合并。
    for (int i = 0; i < compact.length; i++) {
      if (i + 1 < compact.length && compact[i] == compact[i + 1]) {
        final int value = compact[i] * 2;
        merged.add(value);
        gained += value;
        i++;
      } else {
        merged.add(compact[i]);
      }
    }
    // 尾部补 0 回 4 格，保持棋盘形状不变。
    while (merged.length < size) {
      merged.add(0);
    }
    return (line: merged, gained: gained);
  }

  /// 按指定方向滑动整块棋盘；不补新块，由调用方在 moved 为 true 时调用 spawnRandom。
  static G2048MoveResult move(List<int> cells, G2048Direction direction) {
    final List<int> next = List<int>.filled(size * size, 0);
    int gained = 0;
    // 逐行或逐列抽出 4 格，统一交给 slideLine 处理左向合并语义。
    for (int lineIndex = 0; lineIndex < size; lineIndex++) {
      final List<int> raw = <int>[];
      for (int offset = 0; offset < size; offset++) {
        final int row = switch (direction) {
          G2048Direction.left || G2048Direction.right => lineIndex,
          G2048Direction.up || G2048Direction.down => offset,
        };
        final int col = switch (direction) {
          G2048Direction.left || G2048Direction.right => offset,
          G2048Direction.up || G2048Direction.down => lineIndex,
        };
        raw.add(cells[row * size + col]);
      }
      // 向右或向下时把行/列翻转成左向顺序，算完再翻回去。
      final List<int> oriented = direction == G2048Direction.right || direction == G2048Direction.down
          ? raw.reversed.toList()
          : raw;
      final result = slideLine(oriented);
      // 累加当前行/列的合并得分；局部变量不能与外层 gained 同名导致重复赋值 final。
      final int lineScore = result.gained;
      gained += lineScore;
      final List<int> restored = direction == G2048Direction.right || direction == G2048Direction.down
          ? result.line.reversed.toList()
          : result.line;
      // 把算好的 4 格写回对应的行/列位置。
      for (int offset = 0; offset < size; offset++) {
        final int row = switch (direction) {
          G2048Direction.left || G2048Direction.right => lineIndex,
          G2048Direction.up || G2048Direction.down => offset,
        };
        final int col = switch (direction) {
          G2048Direction.left || G2048Direction.right => offset,
          G2048Direction.up || G2048Direction.down => lineIndex,
        };
        next[row * size + col] = restored[offset];
      }
    }
    // 与原棋盘逐格对比确认是否产生位移，避免无效滑动也生成新块。
    bool changed = false;
    for (int i = 0; i < next.length; i++) {
      if (next[i] != cells[i]) {
        changed = true;
        break;
      }
    }
    return G2048MoveResult(cells: next, gained: gained, moved: changed);
  }

  /// 在随机空格补一个数字：90% 概率为 2，10% 为 4；棋盘已满时原样返回。
  static List<int> spawnRandom(
    List<int> cells,
    int Function(int maxExclusive) nextInt,
  ) {
    final List<int> empty = <int>[
      for (int i = 0; i < cells.length; i++)
        if (cells[i] == 0) i,
    ];
    // 没有空格时不能继续抽取，原样返回避免越界或覆盖已有数字。
    if (empty.isEmpty) return List<int>.unmodifiable(cells);
    final int index = empty[nextInt(empty.length)];
    final int value = nextInt(10) == 0 ? 4 : 2;
    final List<int> next = List<int>.of(cells);
    next[index] = value;
    return next;
  }

  /// 判断棋盘是否还有合法移动：存在空格或相邻同值即可继续。
  static bool canMove(List<int> cells) {
    // 有空格说明至少能移动或落子。
    if (cells.contains(0)) return true;
    // 检查每个非末行末列格子的右邻和下邻是否有相等值。
    for (int r = 0; r < size; r++) {
      for (int c = 0; c < size; c++) {
        final int value = cells[r * size + c];
        if (c + 1 < size && cells[r * size + c + 1] == value) return true;
        if (r + 1 < size && cells[(r + 1) * size + c] == value) return true;
      }
    }
    return false;
  }
}
