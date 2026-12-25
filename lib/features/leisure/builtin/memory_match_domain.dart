// ─────────────────────────────────────────────────────────────
// 文件：lib/features/leisure/builtin/memory_match_domain.dart
// 职责：记忆翻牌卡组的纯生成规则——成对图案编号与 Fisher-Yates 洗牌。
// 对外入口：MemoryDeckLogic.buildDeck。
// 取舍：只返回打乱后的编号数组，翻开配对流程与延时由页面管理；随机源由参数注入。
// ─────────────────────────────────────────────────────────────

/// 记忆翻牌卡组纯逻辑。
abstract final class MemoryDeckLogic {
  /// 生成包含 pairCount 对相同编号（编号 0..pairCount-1 各两张）的乱序牌堆。
  static List<int> buildDeck(int pairCount, int Function(int maxExclusive) nextInt) {
    final List<int> deck = <int>[
      for (int i = 0; i < pairCount; i++) ...<int>[i, i],
    ];
    // 从末尾向前随机交换，标准均匀洗牌。
    for (int i = deck.length - 1; i > 0; i--) {
      final int j = nextInt(i + 1);
      final int tmp = deck[i];
      deck[i] = deck[j];
      deck[j] = tmp;
    }
    return List<int>.unmodifiable(deck);
  }
}
