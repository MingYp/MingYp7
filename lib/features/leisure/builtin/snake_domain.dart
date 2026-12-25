// ─────────────────────────────────────────────────────────────
// 文件：lib/features/leisure/builtin/snake_domain.dart
// 职责：贪吃蛇的纯规则——方向推进、墙体环绕、自身碰撞、吃食物增长与随机刷食物。
// 对外入口：SnakeDirection、SnakeGameSnapshot、SnakeLogic。
// 取舍：坐标用 (dx, dy) 记录对；随机刷食物由调用方注入 nextInt，domain 不读时钟或全局随机源。
// ─────────────────────────────────────────────────────────────

/// 贪吃蛇四个移动方向；步进向量用 `dx/dy` 表达。
enum SnakeDirection {
  /// 向上移动（y 减小）。
  up(0, -1),

  /// 向右移动（x 增大）。
  right(1, 0),

  /// 向下移动（y 增大）。
  down(0, 1),

  /// 向左移动（x 减小）。
  left(-1, 0);

  /// 枚举常量携带每步位移量，渲染与逻辑共用同一组数值。
  const SnakeDirection(this.dx, this.dy);

  /// 横向位移量（格数）。
  final int dx;

  /// 纵向位移量（格数）。
  final int dy;

  /// 判断另一个方向是否是当前方向的正反向（180 度掉头在贪吃蛇里必须忽略）。
  bool isOppositeOf(SnakeDirection other) =>
      dx + other.dx == 0 && dy + other.dy == 0;
}

/// 某一刻贪吃蛇的不可变快照，供 UI 绘制与判重使用。
final class SnakeGameSnapshot {
  /// 构造时复制蛇身列表并设为只读，防止外部直接改内部坐标。
  SnakeGameSnapshot({
    required List<(int, int)> body,
    required this.food,
    required this.direction,
    required this.score,
    required this.gameOver,
  }) : body = List<(int, int)>.unmodifiable(body);

  /// 蛇身坐标列表，索引 0 为蛇头。
  final List<(int, int)> body;

  /// 当前食物所在格子。
  final (int, int) food;

  /// 当前移动方向（下一帧推进前 UI 可改）。
  final SnakeDirection direction;

  /// 已吃到食物的数量（1 个食物 10 分由 UI 换算或直接乘 10 存分均可，这里直接按个数累计）。
  final int score;

  /// 是否已撞墙或撞自己结束本局。
  final bool gameOver;
}

/// 贪吃蛇纯规则实现。
abstract final class SnakeLogic {
  /// 在指定网格生成初始快照：蛇身 3 节横在中间朝右，食物放在右侧安全位置。
  static SnakeGameSnapshot initial({
    required int width,
    required int height,
    required int Function(int maxExclusive) nextInt,
  }) {
    final int startX = width ~/ 3;
    final int startY = height ~/ 2;
    final List<(int, int)> body = <(int, int)>[
      (startX, startY),
      (startX - 1, startY),
      (startX - 2, startY),
    ];
    // 初始食物避开蛇身区域放置。
    final (int, int) food = spawnFood(
      body,
      width: width,
      height: height,
      nextInt: nextInt,
    );
    return SnakeGameSnapshot(
      body: body,
      food: food,
      direction: SnakeDirection.right,
      score: 0,
      gameOver: false,
    );
  }

  /// 在蛇身之外的空格中随机挑一格放食物；极端情况下棋盘被蛇占满时退回 (0,0)。
  static (int, int) spawnFood(
    List<(int, int)> body, {
    required int width,
    required int height,
    required int Function(int maxExclusive) nextInt,
  }) {
    final int total = width * height;
    final Set<int> occupied = <int>{
      for (final (int x, int y) in body) y * width + x,
    };
    // 棋盘满时游戏本就不可能继续吃食物，返回安全兜底坐标不进入死循环。
    if (occupied.length >= total) return (0, 0);
    // 最多先随机抽 32 次提高效率，仍撞车再顺序扫描第一个空格保证必然找到。
    for (int attempt = 0; attempt < 32; attempt++) {
      final int cell = nextInt(total);
      if (!occupied.contains(cell)) return (cell % width, cell ~/ width);
    }
    // 顺序扫描兜底，保证返回的坐标一定不在蛇身占据的格子上。
    for (int cell = 0; cell < total; cell++) {
      if (!occupied.contains(cell)) return (cell % width, cell ~/ width);
    }
    return (0, 0);
  }

  /// 推进一步：若传入 nextDirection 与当前方向不相反且不为 null 则先转向，再移动蛇头。
  static SnakeGameSnapshot step({
    required SnakeGameSnapshot current,
    required int width,
    required int height,
    required bool wrapWalls,
    required int Function(int maxExclusive) nextInt,
    SnakeDirection? nextDirection,
  }) {
    // 已结束的对局不再推进，保持原快照不变。
    if (current.gameOver) return current;
    SnakeDirection direction = current.direction;
    // 非反向新方向立即生效；反向请求直接忽略防止一头咬到自己脖子。
    if (nextDirection != null && !direction.isOppositeOf(nextDirection)) {
      direction = nextDirection;
    }
    final (int headX, int headY) = current.body.first;
    int nx = headX + direction.dx;
    int ny = headY + direction.dy;
    // 穿墙模式下越界坐标从对侧绕回；不碰墙模式越界即死亡。
    if (wrapWalls) {
      nx = ((nx % width) + width) % width;
      ny = ((ny % height) + height) % height;
    } else if (nx < 0 || nx >= width || ny < 0 || ny >= height) {
      return SnakeGameSnapshot(
        body: current.body,
        food: current.food,
        direction: direction,
        score: current.score,
        gameOver: true,
      );
    }
    final bool eating = nx == current.food.$1 && ny == current.food.$2;
    // 没吃到食物时蛇尾会前进一格让位，所以撞尾尖不算撞自己；吃到食物蛇身变长仍算撞尾尖。
    final int checkLength = current.body.length - (eating ? 0 : 1);
    for (int i = 0; i < checkLength; i++) {
      if (current.body[i].$1 == nx && current.body[i].$2 == ny) {
        return SnakeGameSnapshot(
          body: current.body,
          food: current.food,
          direction: direction,
          score: current.score,
          gameOver: true,
        );
      }
    }
    final List<(int, int)> nextBody = <(int, int)>[(nx, ny), ...current.body];
    // 没吃到食物去掉尾部一节保持长度不变；吃到食物保留整节实现增长。
    if (!eating) nextBody.removeLast();
    final (int, int) nextFood = eating
        ? spawnFood(nextBody, width: width, height: height, nextInt: nextInt)
        : current.food;
    return SnakeGameSnapshot(
      body: nextBody,
      food: nextFood,
      direction: direction,
      score: current.score + (eating ? 1 : 0),
      gameOver: false,
    );
  }
}
