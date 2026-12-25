// ─────────────────────────────────────────────────────────────
// 文件：lib/features/leisure/builtin/slide_domain.dart
// 职责：数字华容道纯规则——可解洗牌（由已完成局面随机合法移动生成）、点块移动与胜负判定。
// 对外入口：SlideLogic。
// 取舍：棋盘用 1..side*side-1 加 0（空格）表示；纯函数返回新列表，随机步进由 nextInt 注入。
// ─────────────────────────────────────────────────────────────

/// 数字华容道纯函数集合。
abstract final class SlideLogic {
  /// 生成完成态列表：[1, 2, ..., n-1, 0]，最后一格为空格（0）。
  static List<int> solved(int side) => <int>[
    for (int i = 1; i < side * side; i++) i,
    0,
  ];

  /// 判断当前列表是否已经是完成顺序。
  static bool isSolved(List<int> tiles) {
    for (int i = 0; i < tiles.length - 1; i++) {
      if (tiles[i] != i + 1) return false;
    }
    return tiles.isNotEmpty && tiles.last == 0;
  }

  /// 从完成态出发做大量随机合法移动打乱，保证结果一定可还原（数学上必为偶置换可达集）。
  static List<int> shuffled(int side, int Function(int maxExclusive) nextInt) {
    final List<int> tiles = solved(side);
    // 8×N 步随机游走对 3×3/4×4 足以充分打散；若最后恰好回到完成态则再走一步。
    final int steps = side * side * 80;
    for (int s = 0; s < steps; s++) {
      final List<int> options = movableIndices(tiles, side);
      final int pick = options[nextInt(options.length)];
      _swapWithBlank(tiles, pick);
    }
    // 极小概率打乱后仍是完成态，再走一步保证开局未完成。
    if (isSolved(tiles)) {
      _swapWithBlank(tiles, movableIndices(tiles, side).first);
    }
    return List<int>.unmodifiable(tiles);
  }

  /// 找出与空格上下左右相邻、可以点击滑入空格的下标列表。
  static List<int> movableIndices(List<int> tiles, int side) {
    final int blank = tiles.indexOf(0);
    final int row = blank ~/ side;
    final int col = blank % side;
    final List<int> result = <int>[];
    // 只检查四个方向在边界内的邻居位置。
    for (final (int dr, int dc) in const <(int, int)>[(0, -1), (0, 1), (-1, 0), (1, 0)]) {
      final int nr = row + dr;
      final int nc = col + dc;
      if (nr >= 0 && nr < side && nc >= 0 && nc < side) {
        result.add(nr * side + nc);
      }
    }
    return result;
  }

  /// 点击 index 位置：若该块与空格相邻则交换并返回新列表，否则返回 null 表示无效点击。
  static List<int>? tap(List<int> tiles, int index, int side) {
    if (index < 0 || index >= tiles.length) return null;
    if (!movableIndices(tiles, side).contains(index)) return null;
    final List<int> next = List<int>.of(tiles);
    _swapWithBlank(next, index);
    return next;
  }

  /// 原地交换空格与目标位置块（仅内部在新建副本上调用）。
  static void _swapWithBlank(List<int> tiles, int targetIndex) {
    final int blank = tiles.indexOf(0);
    tiles[blank] = tiles[targetIndex];
    tiles[targetIndex] = 0;
  }
}
