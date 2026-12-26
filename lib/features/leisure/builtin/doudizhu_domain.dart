// ─────────────────────────────────────────────────────────────
// 文件：lib/features/leisure/builtin/doudizhu_domain.dart
// 职责：斗地主纯规则——54 张牌、牌型识别与大小比较、出牌提示、叫分制计分；以及联机对局状态机
//       （房主洗牌发牌、轮流叫分、定地主与底牌、轮流出牌/不出、炸弹与春天翻倍、累计积分、下一局）。
// 对外入口：DdzCard、DdzComboType、DdzCombo、DdzLogic、DdzPhase、DdzRoundResult、
//           DoudizhuMatch、doudizhuGameId。
// 取舍：纯 Dart 无副作用——不做网络 IO；洗牌随机源由调用方注入；本机动作只返回 LanGameOutgoing
//       由页面发送。房主是洗牌、底牌与开局的唯一权威；叫分与出牌由各家广播，三家按同一套规则
//       各自推进到相同状态。规则为经典叫分制：叫 1/2/3 分，出价最高者当地主并拿 3 张底牌；
//       炸弹、王炸、春天（含反春）各翻一倍，房间内累计积分，下一局由上局赢家先叫分。
// ─────────────────────────────────────────────────────────────

import 'dart:math' as math;

import '../lan/lan_game_session.dart';

/// 本游戏在房间消息信封里的 game 标识。
const String doudizhuGameId = 'doudizhu';

/// 一张扑克牌：0～51 为四种花色的 3～2（id = 花色 × 13 + 点数序），52 小王、53 大王。
final class DdzCard {
  /// 私有构造：54 张牌在类加载时一次性建好，外部只通过 [of] / [ofSuitRank] 取用。
  const DdzCard._(this.id);

  /// 牌的唯一编号，也是网络上传输、手牌排序与选中集合使用的值。
  final int id;

  /// 点数权重：3=3 … 10=10、J=11、Q=12、K=13、A=14、2=15、小王 16、大王 17。
  int get rank => id < 52 ? id % 13 + 3 : (id == 52 ? 16 : 17);

  /// 花色：0 黑桃、1 红心、2 梅花、3 方块；王牌为 -1。
  int get suit => id < 52 ? id ~/ 13 : -1;

  /// 是否王牌（小王或大王）。
  bool get isJoker => id >= 52;

  /// 是否红色：红心、方块与大王。
  bool get isRed => id == 53 || suit == 1 || suit == 3;

  /// 全部 54 张牌，下标即 id。
  static final List<DdzCard> _all = List<DdzCard>.unmodifiable(
    List<DdzCard>.generate(54, DdzCard._),
  );

  /// 按编号取牌；调用方需保证 0 ≤ id < 54。
  static DdzCard of(int id) => _all[id];

  /// 按花色与点数权重取牌。
  static DdzCard ofSuitRank(int suit, int rank) => _all[suit * 13 + (rank - 3)];

  /// 整副牌（54 张）的只读视图。
  static List<DdzCard> get deck => _all;

  /// 把一组编号还原成牌，编号越界的直接丢弃，防止远端脏数据把牌面弄乱。
  static List<DdzCard> fromIds(List<int> ids) => <DdzCard>[
    for (final int id in ids)
      if (id >= 0 && id < 54) _all[id],
  ];

  /// 牌面点数文字；王牌显示「小」「大」。
  String get rankLabel => switch (rank) {
    11 => 'J',
    12 => 'Q',
    13 => 'K',
    14 => 'A',
    15 => '2',
    16 => '小',
    17 => '大',
    _ => '$rank',
  };

  /// 花色符号；王牌没有花色，返回空串。
  String get suitLabel => switch (suit) {
    0 => '♠',
    1 => '♥',
    2 => '♣',
    3 => '♦',
    _ => '',
  };

  @override
  bool operator ==(Object other) => other is DdzCard && other.id == id;

  @override
  int get hashCode => id;
}

/// 牌型种类。
enum DdzComboType {
  /// 占位：表示「不出」，只在比较大小时作为上一手为空的标记。
  none('不出'),
  single('单张'),
  pair('对子'),
  triple('三张'),
  tripleSingle('三带一'),
  triplePair('三带二'),
  straight('顺子'),
  pairStraight('连对'),
  plane('飞机'),
  planeSingles('飞机带单'),
  planePairs('飞机带对'),
  fourSingles('四带二'),
  fourPairs('四带两对'),
  bomb('炸弹'),
  rocket('王炸');

  const DdzComboType(this.label);

  /// 中文名称，出牌时显示在牌下方。
  final String label;

  /// 是否炸弹或王炸（出过即翻倍）。
  bool get isBomb => this == bomb || this == rocket;
}

/// 一次出牌识别出的牌型。
final class DdzCombo {
  /// 构造：由 [DdzLogic.parse] 生成。
  const DdzCombo({
    required this.type,
    required this.mainRank,
    required this.seqLen,
    required this.cards,
  });

  final DdzComboType type;

  /// 比较大小用的主牌点：单张/对子/三张/炸弹为该点数，顺子/连对/飞机为序列里最大的点数。
  final int mainRank;

  /// 序列类牌型的主体长度（顺子张数、连对对数、飞机三张组数），其余为 0。
  final int seqLen;

  /// 组成该牌型的全部牌编号（升序）。
  final List<int> cards;

  /// 是否是会让倍数翻倍的炸弹或王炸。
  bool get doubles => type.isBomb;
}

/// 对局阶段。
enum DdzPhase {
  /// 在房间但未开局。
  idle,

  /// 正在轮流叫分。
  bidding,

  /// 正在轮流出牌。
  playing,

  /// 本局已结束，等待各家点下一局。
  roundEnd,
}

/// 一局结算：谁赢、倍数怎么来的、每家加减多少分。
final class DdzRoundResult {
  /// 构造：由 DoudizhuMatch 在有人出完牌时生成。
  const DdzRoundResult({
    required this.landlord,
    required this.landlordWins,
    required this.winner,
    required this.base,
    required this.bombs,
    required this.spring,
    required this.antiSpring,
    required this.multiplier,
    required this.deltas,
  });

  final int landlord;
  final bool landlordWins;

  /// 最先出完牌的那家。
  final int winner;

  /// 底分（叫分）。
  final int base;

  /// 本局出过的炸弹与王炸次数。
  final int bombs;

  /// 春天：地主赢且农民一手未出。
  final bool spring;

  /// 反春：农民赢且地主只出过第一手。
  final bool antiSpring;

  /// 总倍数 = 2^炸弹次数 ×（春天或反春再 ×2）。
  final int multiplier;

  /// 各家本局积分变化。
  final Map<int, int> deltas;
}

/// 斗地主纯规则计算入口。
abstract final class DdzLogic {
  /// 手牌从大到小排序；同点数按花色顺序排，保证同一手牌每次显示顺序一致。
  static List<DdzCard> sorted(Iterable<DdzCard> cards) {
    final List<DdzCard> list = cards.toList();
    list.sort((DdzCard a, DdzCard b) {
      final int byRank = b.rank.compareTo(a.rank);
      return byRank != 0 ? byRank : a.suit.compareTo(b.suit);
    });
    return list;
  }

  /// 用调用方注入的随机源洗整副牌（Fisher–Yates）。
  static List<DdzCard> shuffledDeck(int Function(int maxExclusive) nextInt) {
    final List<DdzCard> deck = List<DdzCard>.of(DdzCard.deck);
    for (int i = deck.length - 1; i > 0; i--) {
      final int j = nextInt(i + 1);
      final DdzCard tmp = deck[i];
      deck[i] = deck[j];
      deck[j] = tmp;
    }
    return deck;
  }

  /// 把一组牌识别成牌型；不是合法牌型时返回 null。
  static DdzCombo? parse(List<DdzCard> cards) {
    final int n = cards.length;
    // 空选择不是牌型。
    if (n == 0) return null;
    final Map<int, int> counts = <int, int>{};
    for (final DdzCard card in cards) {
      counts[card.rank] = (counts[card.rank] ?? 0) + 1;
    }
    final List<int> ranks = counts.keys.toList()..sort();
    final List<int> ids = cards.map((DdzCard c) => c.id).toList()..sort();
    DdzCombo make(DdzComboType type, int main, [int seqLen = 0]) => DdzCombo(
      type: type,
      mainRank: main,
      seqLen: seqLen,
      cards: List<int>.unmodifiable(ids),
    );

    // 1～4 张的牌型数量固定，直接按张数分派。
    switch (n) {
      case 1:
        return make(DdzComboType.single, ranks[0]);
      case 2:
        if (ranks.length == 1) return make(DdzComboType.pair, ranks[0]);
        if (counts.containsKey(16) && counts.containsKey(17)) {
          return make(DdzComboType.rocket, 17);
        }
        return null;
      case 3:
        if (ranks.length == 1) return make(DdzComboType.triple, ranks[0]);
        return null;
      case 4:
        // 四张同点优先判为炸弹；两种点数时必须恰好是 3+1 才是三带一（两对不是合法牌型）。
        if (ranks.length == 1) return make(DdzComboType.bomb, ranks[0]);
        if (ranks.length == 2) {
          final bool firstIsTriple = counts[ranks[0]] == 3;
          final bool secondIsTriple = counts[ranks[1]] == 3;
          if (firstIsTriple || secondIsTriple) {
            return make(
              DdzComboType.tripleSingle,
              firstIsTriple ? ranks[0] : ranks[1],
            );
          }
        }
        return null;
    }
    // 三带二：5 张且恰好是 3 + 2；4 + 1 的五张不是合法牌型。
    if (n == 5 && ranks.length == 2) {
      final int first = counts[ranks[0]]!;
      final int second = counts[ranks[1]]!;
      if (first == 3 || second == 3) {
        return make(DdzComboType.triplePair, first == 3 ? ranks[0] : ranks[1]);
      }
      return null;
    }
    // 顺子：全部单张、连续、最长到 A、至少 5 张。
    if (n >= 5 && _isRun(counts, 1, n)) return make(DdzComboType.straight, ranks.last, n);
    // 连对：全部对子、连续、最长到 A、至少 3 对。
    if (n.isEven && n ~/ 2 >= 3 && _isRun(counts, 2, n ~/ 2)) {
      return make(DdzComboType.pairStraight, ranks.last, n ~/ 2);
    }
    // 飞机（不带）：全部三张、连续、最长到 A、至少 2 组。
    if (n % 3 == 0 && n ~/ 3 >= 2 && _isRun(counts, 3, n ~/ 3)) {
      return make(DdzComboType.plane, ranks.last, n ~/ 3);
    }
    // 四带二：一张四张带两张单牌（6 张）或带两对（8 张）；多组四张时取点数大的那组。
    for (final int four in ranks.reversed) {
      if (counts[four] != 4) continue;
      if (n == 6) return make(DdzComboType.fourSingles, four);
      if (n == 8) {
        bool allPairs = true;
        for (final MapEntry<int, int> entry in counts.entries) {
          if (entry.key != four && entry.value.isOdd) allPairs = false;
        }
        if (allPairs) return make(DdzComboType.fourPairs, four);
      }
    }
    return _parsePlaneWithWings(counts, n, make);
  }

  /// counts 是否恰好由 [len] 组、每组 [each] 张、点数连续且不超过 A 的牌组成。
  static bool _isRun(Map<int, int> counts, int each, int len) {
    if (counts.length != len) return false;
    for (final int count in counts.values) {
      if (count != each) return false;
    }
    final List<int> ranks = counts.keys.toList()..sort();
    // 2 与王不能进顺子/连对/飞机，序列最大到 A（14）。
    return ranks.last <= 14 && ranks.last - ranks.first == len - 1;
  }

  /// 飞机带翅膀：k 组连续三张 + k 张单牌（共 4k 张），或 + k 组对牌（共 5k 张）。
  static DdzCombo? _parsePlaneWithWings(
    Map<int, int> counts,
    int n,
    DdzCombo Function(DdzComboType, int, [int]) make,
  ) {
    final List<(int groups, bool pairs)> variants = <(int, bool)>[
      if (n % 4 == 0 && n ~/ 4 >= 2) (n ~/ 4, false),
      if (n % 5 == 0 && n ~/ 5 >= 2) (n ~/ 5, true),
    ];
    for (final (int k, bool withPairs) in variants) {
      // 三张组的点数窗口从高往低找，先命中的就是最大的解。
      for (int start = 14 - k + 1; start >= 3; start--) {
        bool enough = true;
        for (int r = start; r < start + k; r++) {
          if ((counts[r] ?? 0) < 3) {
            enough = false;
            break;
          }
        }
        if (!enough) continue;
        // 去掉三张组后剩下的就是翅膀。
        final Map<int, int> rest = <int, int>{...counts};
        for (int r = start; r < start + k; r++) {
          final int left = rest[r]! - 3;
          if (left == 0) {
            rest.remove(r);
          } else {
            rest[r] = left;
          }
        }
        final int restCount = rest.values.fold(0, (int a, int b) => a + b);
        if (withPairs) {
          // 带对：剩余恰好 2k 张且每个点数都是偶数张（同点两对也算两对）。
          if (restCount != 2 * k) continue;
          if (rest.values.any((int c) => c.isOdd)) continue;
          return make(DdzComboType.planePairs, start + k - 1, k);
        }
        // 带单：剩余恰好 k 张；王炸不能拆成两张单牌带出。
        if (restCount != k) continue;
        if (rest.containsKey(16) && rest.containsKey(17)) continue;
        return make(DdzComboType.planeSingles, start + k - 1, k);
      }
    }
    return null;
  }

  /// [a] 能否大过 [b]；b 为 null 或 none 表示新一轮领出，任何合法牌型都能出。
  static bool beats(DdzCombo a, DdzCombo? b) {
    final DdzComboType target = b?.type ?? DdzComboType.none;
    if (target == DdzComboType.none) return a.type != DdzComboType.none;
    if (a.type == DdzComboType.rocket) return true;
    if (target == DdzComboType.rocket) return false;
    if (a.type == DdzComboType.bomb) {
      return target == DdzComboType.bomb ? a.mainRank > b!.mainRank : true;
    }
    if (target == DdzComboType.bomb) return false;
    // 同牌型且主体长度相同才比主牌点。
    return a.type == target && a.seqLen == b!.seqLen && a.mainRank > b.mainRank;
  }

  /// 在手牌里找出能大过 [last] 的出牌方案（从小到大，炸弹与王炸排在最后）；
  /// last 为空表示领出，给出最小的单张、对子、三张。返回每套方案的牌编号。
  static List<List<int>> findBeats(List<DdzCard> hand, DdzCombo? last) {
    final Map<int, List<int>> byRank = <int, List<int>>{};
    for (final DdzCard c in hand) {
      byRank.putIfAbsent(c.rank, () => <int>[]).add(c.id);
    }
    for (final List<int> ids in byRank.values) {
      ids.sort();
    }
    final List<int> ranks = byRank.keys.toList()..sort();
    final List<List<int>> out = <List<int>>[];
    final DdzCombo? target = last;
    if (target == null || target.type == DdzComboType.none) {
      // 领出：依次给出最小的单张、对子、三张，不主动拆炸弹。
      for (final int r in ranks) {
        final List<int> ids = byRank[r]!;
        out.add(ids.sublist(0, 1));
        if (ids.length >= 2 && ids.length != 4) out.add(ids.sublist(0, 2));
        if (ids.length == 3) out.add(ids.sublist(0, 3));
      }
      return out;
    }
    final int main = target.mainRank;
    final int len = target.seqLen;
    switch (target.type) {
      case DdzComboType.single:
        _addSameSize(out, byRank, ranks, main, 1);
      case DdzComboType.pair:
        _addSameSize(out, byRank, ranks, main, 2);
      case DdzComboType.triple:
        _addSameSize(out, byRank, ranks, main, 3);
      case DdzComboType.tripleSingle:
      case DdzComboType.triplePair:
        final bool pairs = target.type == DdzComboType.triplePair;
        for (final int extra in <int>[0, 1]) {
          for (final int r in ranks) {
            final int have = byRank[r]!.length;
            if (r <= main || have != 3 + extra) continue;
            final List<int>? wings = pairs
                ? _pickPairs(byRank, ranks, <int>{r}, 1)
                : _pickSingles(byRank, ranks, <int>{r}, 1);
            if (wings != null) out.add(<int>[...byRank[r]!.sublist(0, 3), ...wings]);
          }
        }
      case DdzComboType.straight:
      case DdzComboType.pairStraight:
      case DdzComboType.plane:
        final int each = switch (target.type) {
          DdzComboType.straight => 1,
          DdzComboType.pairStraight => 2,
          _ => 3,
        };
        // 序列窗口的起点只需从「比目标大一」开始，到 A 为止。
        for (int start = math.max(3, main - len + 2); start <= 14 - len + 1; start++) {
          final List<int>? window = _window(byRank, start, len, each);
          if (window != null) out.add(window);
        }
      case DdzComboType.planeSingles:
      case DdzComboType.planePairs:
        final bool pairs = target.type == DdzComboType.planePairs;
        for (int start = math.max(3, main - len + 2); start <= 14 - len + 1; start++) {
          final List<int>? window = _window(byRank, start, len, 3);
          if (window == null) continue;
          final Set<int> inside = <int>{for (int r = start; r < start + len; r++) r};
          final List<int>? wings = pairs
              ? _pickPairs(byRank, ranks, inside, len)
              : _pickSingles(byRank, ranks, inside, len);
          if (wings != null) out.add(<int>[...window, ...wings]);
        }
      case DdzComboType.fourSingles:
      case DdzComboType.fourPairs:
        final bool pairs = target.type == DdzComboType.fourPairs;
        for (final int r in ranks) {
          if (r <= main || byRank[r]!.length != 4) continue;
          final List<int>? wings = pairs
              ? _pickPairs(byRank, ranks, <int>{r}, 2)
              : _pickSingles(byRank, ranks, <int>{r}, 2);
          if (wings != null) out.add(<int>[...byRank[r]!, ...wings]);
        }
      case DdzComboType.bomb:
        for (final int r in ranks) {
          if (r > main && byRank[r]!.length == 4) out.add(List<int>.of(byRank[r]!));
        }
      case DdzComboType.rocket:
      case DdzComboType.none:
        break;
    }
    // 目标不是炸弹时，末尾统一追加炸弹与王炸作为兜底。
    if (target.type != DdzComboType.bomb && target.type != DdzComboType.rocket) {
      for (final int r in ranks) {
        if (byRank[r]!.length == 4) out.add(List<int>.of(byRank[r]!));
      }
    }
    if (byRank.containsKey(16) && byRank.containsKey(17)) {
      out.add(<int>[byRank[16]!.first, byRank[17]!.first]);
    }
    return out;
  }

  /// 挑 count 张同点数的牌压过 main：先挑张数正好的点数，再挑需要多拆一张的，最后才拆炸弹。
  static void _addSameSize(
    List<List<int>> out,
    Map<int, List<int>> byRank,
    List<int> ranks,
    int main,
    int each,
  ) {
    for (final int extra in <int>[0, 1, 2]) {
      for (final int r in ranks) {
        final int have = byRank[r]!.length;
        if (r > main && have == each + extra && have < 4) {
          out.add(byRank[r]!.sublist(0, each));
        }
      }
    }
    for (final int r in ranks) {
      if (r > main && byRank[r]!.length == 4 && each != 4) {
        out.add(byRank[r]!.sublist(0, each));
      }
    }
  }

  /// 挑 count 张单牌做翅膀：按「落单 → 对子 → 三张 → 炸弹 → 小王 → 大王」的顺序拆，尽量少破坏大牌。
  static List<int>? _pickSingles(
    Map<int, List<int>> byRank,
    List<int> ranks,
    Set<int> exclude,
    int count,
  ) {
    final List<int> picked = <int>[];
    for (final int size in <int>[1, 2, 3, 4]) {
      for (final int r in ranks) {
        if (exclude.contains(r) || r >= 16) continue;
        if (byRank[r]!.length == size && picked.length < count) {
          picked.add(byRank[r]!.first);
        }
      }
      if (picked.length >= count) break;
    }
    // 王最后才考虑；两张王一起带出去等于拆王炸，规则不允许。
    if (picked.length < count) {
      for (final int joker in <int>[16, 17]) {
        if (!exclude.contains(joker) && byRank.containsKey(joker) && picked.length < count) {
          picked.add(byRank[joker]!.first);
        }
      }
    }
    if (picked.length != count) return null;
    if (picked.contains(52) && picked.contains(53)) return null;
    return picked;
  }

  /// 挑 count 组对牌做翅膀：先挑正好是对子的点数，再拆三张，最后拆炸弹（同点两对算两对）。
  static List<int>? _pickPairs(
    Map<int, List<int>> byRank,
    List<int> ranks,
    Set<int> exclude,
    int count,
  ) {
    final List<int> picked = <int>[];
    for (final int size in <int>[2, 3, 4]) {
      for (final int r in ranks) {
        if (exclude.contains(r) || r >= 16) continue;
        if (byRank[r]!.length == size && picked.length < count * 2) {
          picked.addAll(byRank[r]!.sublist(0, 2));
        }
      }
      if (picked.length >= count * 2) break;
    }
    return picked.length == count * 2 ? picked : null;
  }

  /// 取从 start 起 len 个连续点数、每点 each 张的一组牌；任一点数不够时返回 null。
  static List<int>? _window(Map<int, List<int>> byRank, int start, int len, int each) {
    final List<int> ids = <int>[];
    for (int r = start; r < start + len; r++) {
      final List<int>? have = byRank[r];
      if (have == null || have.length < each) return null;
      ids.addAll(have.sublist(0, each));
    }
    return ids;
  }
}

/// 斗地主联机对局状态机（每位玩家各持一份，靠相同消息推进到相同状态）。
final class DoudizhuMatch {
  /// 构造：[nextInt] 是洗牌用的随机源（只在房主发牌时使用）。
  // ignore: prefer_initializing_formals, named_param 私有下划线需保留公开参数名 nextInt
  DoudizhuMatch({required int Function(int maxExclusive) nextInt}) : _nextInt = nextInt;

  final int Function(int maxExclusive) _nextInt;

  /// 本机座位；由 [updateRoom] 从房间状态同步。
  int mySeat = -1;

  List<int> _seats = <int>[];
  final Map<int, String> _names = <int, String>{};

  DdzPhase phase = DdzPhase.idle;

  /// 房主已点开始、手牌还没发到的短暂等待。
  bool awaitingDeal = false;

  /// 三家都不叫、房主重新发牌时置 true，供页面提示；下一次发牌后清除。
  bool redealNotice = false;

  /// 已进行的局数（从 1 起）。
  int roundNumber = 0;

  List<DdzCard> _myHand = <DdzCard>[];
  final Map<int, int> _handCounts = <int, int>{};

  /// 底牌：房主发牌后即知，定地主后三家都知。
  List<int> bottom = <int>[];
  bool bottomRevealed = false;

  int firstBidder = 0;
  int bidTurn = -1;
  int highestBid = 0;
  int? highestBidder;
  int bidsMade = 0;
  final Map<int, int> _bids = <int, int>{};

  int? landlord;
  int baseBid = 0;

  int turnSeat = -1;
  ({int seat, DdzCombo combo})? lastPlay;
  final Map<int, DdzCombo> _shownPlays = <int, DdzCombo>{};
  final Set<int> _shownPasses = <int>{};
  final Map<int, int> _handsPlayed = <int, int>{};
  int bombsPlayed = 0;

  final Map<int, int> totals = <int, int>{};
  DdzRoundResult? lastResult;
  final Set<int> nextReady = <int>{};
  int _lastWinner = 0;

  /// 记牌器开关：房主在大厅里定，随 start 与 counter 消息同步到三家；默认不开。
  bool counterEnabled = false;

  /// 本局已打出的牌编号（三家都算），记牌器据此算各点数剩余张数。
  final Set<int> _playedIds = <int>{};

  // #region 只读视图

  /// 本机手牌（已按大到小排序）。
  List<DdzCard> get myHand => List<DdzCard>.unmodifiable(_myHand);

  /// 本机手牌编号。
  List<int> get myHandIds => <int>[for (final DdzCard c in _myHand) c.id];

  /// 本机是否房主（座位 0）。
  bool get isHost => mySeat == 0;

  /// 当前成员座位（升序）。
  List<int> get seats => List<int>.unmodifiable(_seats);

  /// 某家剩余手牌张数。
  int handCountOf(int seat) => _handCounts[seat] ?? 0;

  /// 某家昵称。
  String nameOf(int seat) => _names[seat] ?? '玩家${seat + 1}';

  /// 某家是否地主。
  bool isLandlord(int seat) => landlord == seat;

  /// 某家这局的叫分：0 不叫；还没轮到为 null。
  int? bidOf(int seat) => _bids[seat];

  /// 桌面上某家最近一次出的牌；没出过或已被新一轮清掉为 null。
  DdzCombo? shownPlay(int seat) => _shownPlays[seat];

  /// 桌面上某家是否显示「不出」。
  bool shownPass(int seat) => _shownPasses.contains(seat);

  /// 是否轮到本机叫分。
  bool get isMyBidTurn => phase == DdzPhase.bidding && bidTurn == mySeat;

  /// 是否轮到本机出牌。
  bool get isMyTurn => phase == DdzPhase.playing && turnSeat == mySeat;

  /// 本机当前能否点「不出」：轮到自己且上一手不是自己出的。
  bool get canPass => isMyTurn && lastPlay != null && lastPlay!.seat != mySeat;

  /// 当前倍数（炸弹与王炸各翻一倍；春天在结算时再翻）。
  int get multiplier => 1 << bombsPlayed;

  /// 记牌器数据：按「大王 小王 2 A K Q J 10 9 8 7 6 5 4 3」的顺序给出每个点数还剩几张——
  /// 总张数减去自己手里的、已打出的与已翻开的底牌（三类可能重叠，按编号去重再数）。
  List<int> remainingByRank() {
    final Set<int> seen = <int>{
      ..._playedIds,
      if (bottomRevealed) ...bottom,
      for (final DdzCard c in _myHand) c.id,
    };
    return <int>[
      for (int r = 17; r >= 3; r--)
        (r >= 16 ? 1 : 4) - seen.where((int id) => DdzCard.of(id).rank == r).length,
    ];
  }

  /// 出牌顺序上的下家。
  int seatAfter(int seat) {
    final int i = _seats.indexOf(seat);
    return _seats.isEmpty ? seat : _seats[(i + 1) % _seats.length];
  }

  /// 出牌顺序上的上家。
  int seatBefore(int seat) {
    final int i = _seats.indexOf(seat);
    return _seats.isEmpty ? seat : _seats[(i - 1 + _seats.length) % _seats.length];
  }

  // #endregion

  /// 用房间快照同步座位与昵称。
  void updateRoom(LanGameRoom room) {
    mySeat = room.mySeat;
    _seats = room.seats;
    _names
      ..clear()
      ..addAll(<int, String>{for (final LanGamePlayer p in room.players) p.seat: p.name});
  }

  /// 对局无法继续（有人离开、房间解散）时回到未开局；[resetScores] 为 true 时连同累计积分清零。
  void abort({bool resetScores = false}) {
    phase = DdzPhase.idle;
    awaitingDeal = false;
    redealNotice = false;
    _myHand = <DdzCard>[];
    _handCounts.clear();
    bottom = <int>[];
    bottomRevealed = false;
    landlord = null;
    baseBid = 0;
    lastPlay = null;
    _shownPlays.clear();
    _shownPasses.clear();
    _bids.clear();
    turnSeat = -1;
    bidTurn = -1;
    lastResult = null;
    nextReady.clear();
    _playedIds.clear();
    if (resetScores) {
      totals.clear();
      roundNumber = 0;
      _lastWinner = 0;
    }
  }

  // #region 开局与发牌

  /// 房主开局：广播 start 让其余两家进牌桌，随后洗牌发牌。返回待发消息。
  List<LanGameOutgoing> startAsHost() {
    if (!isHost || phase != DdzPhase.idle || _seats.length != 3) return const <LanGameOutgoing>[];
    return <LanGameOutgoing>[
      LanGameOutgoing(LanGameWire.pack(doudizhuGameId, 'start', <String, Object?>{'counter': counterEnabled})),
      ..._deal(),
    ];
  }

  /// 收到房主的 start：记下记牌器开关，进入牌桌等待发牌。
  void onStart(Map<String, Object?> msg) {
    counterEnabled = msg['counter'] == true;
    if (phase == DdzPhase.idle || phase == DdzPhase.roundEnd) awaitingDeal = true;
  }

  /// 房主切换记牌器开关并通知其余两家；非房主忽略。返回待发消息。
  List<LanGameOutgoing> setCounter(bool on) {
    if (!isHost) return const <LanGameOutgoing>[];
    counterEnabled = on;
    return <LanGameOutgoing>[
      LanGameOutgoing(LanGameWire.pack(doudizhuGameId, 'counter', <String, Object?>{'on': on})),
    ];
  }

  /// 房主洗牌发牌：每家 17 张私发给本人，最后 3 张留作底牌；本机手牌直接进内存。
  List<LanGameOutgoing> _deal() {
    final List<DdzCard> deck = DdzLogic.shuffledDeck(_nextInt);
    final Map<int, List<int>> hands = <int, List<int>>{};
    // 前 51 张按座位顺序轮流发。
    for (int i = 0; i < 51; i++) {
      hands.putIfAbsent(_seats[i % _seats.length], () => <int>[]).add(deck[i].id);
    }
    final List<int> bottomIds = <int>[deck[51].id, deck[52].id, deck[53].id];
    _beginRound(
      hands[mySeat] ?? const <int>[],
      bottomIds,
      firstBidder: _lastWinner,
      number: roundNumber + 1,
    );
    final List<LanGameOutgoing> out = <LanGameOutgoing>[];
    for (final int seat in _seats) {
      // 手牌只私发给本人，其他家看不到。
      if (seat == mySeat) continue;
      out.add(
        LanGameOutgoing(
          LanGameWire.pack(doudizhuGameId, 'deal', <String, Object?>{
            'hand': hands[seat],
            'first': firstBidder,
            'no': roundNumber,
          }),
          to: seat,
        ),
      );
    }
    return out;
  }

  /// 收到房主私发的手牌（非房主）。
  void onDeal(Map<String, Object?> msg) {
    // 对局进行中或已结算时收到发牌一律忽略，避免把正在打的牌面冲掉。
    if (phase == DdzPhase.playing || phase == DdzPhase.roundEnd) return;
    final List<int> hand = LanGameWire.intListOf(msg, 'hand');
    // 手牌必须是 17 张且编号合法。
    if (hand.length != 17 || hand.any((int id) => id < 0 || id > 53)) return;
    _beginRound(
      hand,
      const <int>[],
      firstBidder: LanGameWire.intOf(msg, 'first', 0),
      number: LanGameWire.intOf(msg, 'no', roundNumber + 1),
    );
  }

  /// 收到房主的「三家都不叫、重新发牌」提示。
  void onRedeal() {
    if (phase == DdzPhase.playing || phase == DdzPhase.roundEnd) return;
    redealNotice = true;
    awaitingDeal = true;
    phase = DdzPhase.idle;
  }

  /// 进入新一局的叫分阶段：清掉上一局桌面，手牌、各家张数与叫分游标归位。
  void _beginRound(List<int> myIds, List<int> bottomIds, {required int firstBidder, required int number}) {
    roundNumber = number;
    _myHand = DdzLogic.sorted(DdzCard.fromIds(myIds));
    _handCounts
      ..clear()
      ..addAll(<int, int>{for (final int seat in _seats) seat: 17});
    bottom = List<int>.of(bottomIds);
    bottomRevealed = false;
    this.firstBidder = firstBidder;
    bidTurn = firstBidder;
    highestBid = 0;
    highestBidder = null;
    bidsMade = 0;
    _bids.clear();
    landlord = null;
    baseBid = 0;
    turnSeat = -1;
    lastPlay = null;
    _shownPlays.clear();
    _shownPasses.clear();
    _handsPlayed.clear();
    _playedIds.clear();
    bombsPlayed = 0;
    nextReady.clear();
    lastResult = null;
    redealNotice = false;
    awaitingDeal = false;
    phase = DdzPhase.bidding;
  }

  // #endregion

  // #region 叫分

  /// 本机叫分（0 表示不叫）；不是轮到本机或分数不合法时忽略。返回要广播的消息。
  List<LanGameOutgoing> bidLocal(int points) {
    if (!isMyBidTurn || !_validBid(points)) return const <LanGameOutgoing>[];
    _applyBid(mySeat, points);
    return <LanGameOutgoing>[
      LanGameOutgoing(LanGameWire.pack(doudizhuGameId, 'bid', <String, Object?>{'points': points})),
      ..._afterBid(),
    ];
  }

  /// 收到某家叫分：必须正是轮到他且分数合法，才推进叫分。
  List<LanGameOutgoing> onRemoteBid(int fromSeat, int points) {
    if (phase != DdzPhase.bidding || fromSeat != bidTurn || !_validBid(points)) {
      return const <LanGameOutgoing>[];
    }
    _applyBid(fromSeat, points);
    return _afterBid();
  }

  /// 叫分合法性：0～3 之间，且叫分必须高于当前最高分。
  bool _validBid(int points) =>
      points >= 0 && points <= 3 && (points == 0 || points > highestBid);

  void _applyBid(int seat, int points) {
    _bids[seat] = points;
    bidsMade++;
    if (points > highestBid) {
      highestBid = points;
      highestBidder = seat;
    }
  }

  /// 一次叫分之后的推进：定地主、轮到下一位或重新发牌。
  List<LanGameOutgoing> _afterBid() {
    // 叫 3 分直接定地主；三家都叫过取最高分者；全不叫重新发牌。
    if (highestBid == 3) return _settleLandlord();
    if (bidsMade >= _seats.length) {
      if (highestBidder != null) return _settleLandlord();
      redealNotice = true;
      bidTurn = -1;
      if (!isHost) return const <LanGameOutgoing>[];
      // 房主广播提示后立刻重新洗牌发牌；发牌会清掉提示标记，所以发完再置回。
      final List<LanGameOutgoing> out = <LanGameOutgoing>[
        LanGameOutgoing(LanGameWire.pack(doudizhuGameId, 'redeal')),
        ..._deal(),
      ];
      redealNotice = true;
      return out;
    }
    bidTurn = seatAfter(bidTurn);
    return const <LanGameOutgoing>[];
  }

  /// 定地主：只有房主公布结果（连同底牌），其余两家等房主的 landlord 消息。
  List<LanGameOutgoing> _settleLandlord() {
    final int? seat = highestBidder;
    if (seat == null || !isHost) return const <LanGameOutgoing>[];
    _applyLandlord(seat, highestBid, bottom);
    return <LanGameOutgoing>[
      LanGameOutgoing(LanGameWire.pack(doudizhuGameId, 'landlord', <String, Object?>{
        'seat': seat,
        'bid': highestBid,
        'bottom': bottom,
      })),
    ];
  }

  /// 收到房主公布的地主、底分与底牌。
  void onLandlord(Map<String, Object?> msg) {
    if (phase != DdzPhase.bidding) return;
    final int seat = LanGameWire.intOf(msg, 'seat', -1);
    final int bid = LanGameWire.intOf(msg, 'bid', 0);
    if (!_seats.contains(seat) || bid <= 0) return;
    _applyLandlord(seat, bid, LanGameWire.intListOf(msg, 'bottom'));
  }

  void _applyLandlord(int seat, int bid, List<int> bottomIds) {
    landlord = seat;
    baseBid = bid;
    bottom = List<int>.of(bottomIds);
    bottomRevealed = true;
    // 地主本人把底牌收进手牌。
    if (seat == mySeat) {
      _myHand = DdzLogic.sorted(<DdzCard>[..._myHand, ...DdzCard.fromIds(bottomIds)]);
    }
    _handCounts[seat] = handCountOf(seat) + bottomIds.length;
    phase = DdzPhase.playing;
    turnSeat = seat;
    lastPlay = null;
    _shownPlays.clear();
    _shownPasses.clear();
    bidTurn = -1;
  }

  // #endregion

  // #region 出牌

  /// 校验本机此刻能否打出 [ids]；能则返回识别出的牌型，否则 null。
  DdzCombo? validatePlay(List<int> ids) {
    if (!isMyTurn || ids.isEmpty) return null;
    final Set<int> hand = myHandIds.toSet();
    if (ids.any((int id) => !hand.contains(id))) return null;
    final DdzCombo? combo = DdzLogic.parse(DdzCard.fromIds(ids));
    if (combo == null) return null;
    final ({int seat, DdzCombo combo})? last = lastPlay;
    if (last != null && last.seat != mySeat && !DdzLogic.beats(combo, last.combo)) {
      return null;
    }
    return combo;
  }

  /// 本机出牌：校验通过才从手里移除并广播。
  List<LanGameOutgoing> playLocal(List<int> ids) {
    final DdzCombo? combo = validatePlay(ids);
    if (combo == null) return const <LanGameOutgoing>[];
    _applyPlay(mySeat, combo);
    // 出完牌可能直接结束本局，否则轮到下家；结算留在本地，消息只有这一条出牌。
    return <LanGameOutgoing>[
      LanGameOutgoing(LanGameWire.pack(doudizhuGameId, 'play', <String, Object?>{'cards': combo.cards})),
      ..._afterPlay(mySeat),
    ];
  }

  /// 本机点「不出」。
  List<LanGameOutgoing> passLocal() {
    if (!canPass) return const <LanGameOutgoing>[];
    _applyPass(mySeat);
    return <LanGameOutgoing>[LanGameOutgoing(LanGameWire.pack(doudizhuGameId, 'pass'))];
  }

  /// 收到某家出牌：轮次、持牌、牌型与大小都校验通过才落到桌面。
  List<LanGameOutgoing> onRemotePlay(int fromSeat, List<int> ids) {
    if (phase != DdzPhase.playing || fromSeat != turnSeat || fromSeat == mySeat) {
      return const <LanGameOutgoing>[];
    }
    if (ids.isEmpty || ids.any((int id) => id < 0 || id > 53)) return const <LanGameOutgoing>[];
    if (ids.length > handCountOf(fromSeat)) return const <LanGameOutgoing>[];
    final DdzCombo? combo = DdzLogic.parse(DdzCard.fromIds(ids));
    if (combo == null) return const <LanGameOutgoing>[];
    final ({int seat, DdzCombo combo})? last = lastPlay;
    if (last != null && last.seat != fromSeat && !DdzLogic.beats(combo, last.combo)) {
      return const <LanGameOutgoing>[];
    }
    _applyPlay(fromSeat, combo);
    return _afterPlay(fromSeat);
  }

  /// 收到某家「不出」：领出的一家不能不出。
  List<LanGameOutgoing> onRemotePass(int fromSeat) {
    if (phase != DdzPhase.playing || fromSeat != turnSeat || fromSeat == mySeat) {
      return const <LanGameOutgoing>[];
    }
    final ({int seat, DdzCombo combo})? last = lastPlay;
    if (last == null || last.seat == fromSeat) return const <LanGameOutgoing>[];
    _applyPass(fromSeat);
    return const <LanGameOutgoing>[];
  }

  void _applyPlay(int seat, DdzCombo combo) {
    if (seat == mySeat) {
      final Set<int> remove = combo.cards.toSet();
      _myHand = <DdzCard>[for (final DdzCard c in _myHand) if (!remove.contains(c.id)) c];
    }
    _handCounts[seat] = handCountOf(seat) - combo.cards.length;
    // 新一轮领出时清掉上一轮桌面的牌，桌面上只保留本轮的出牌记录。
    if (lastPlay == null) {
      _shownPlays.clear();
      _shownPasses.clear();
    }
    _playedIds.addAll(combo.cards);
    lastPlay = (seat: seat, combo: combo);
    _shownPlays[seat] = combo;
    _shownPasses.remove(seat);
    _handsPlayed[seat] = (_handsPlayed[seat] ?? 0) + 1;
    if (combo.doubles) bombsPlayed++;
  }

  List<LanGameOutgoing> _afterPlay(int seat) {
    // 有人出完牌本局结束；否则轮到下家。
    if (handCountOf(seat) == 0) {
      _finishRound(seat);
      return const <LanGameOutgoing>[];
    }
    turnSeat = seatAfter(seat);
    return const <LanGameOutgoing>[];
  }

  void _applyPass(int seat) {
    _shownPasses.add(seat);
    _shownPlays.remove(seat);
    turnSeat = seatAfter(seat);
    // 另外两家都不出后回到出牌者，由他重新领出（可以出任意牌型）。
    if (turnSeat == lastPlay?.seat) lastPlay = null;
  }

  /// 结算：地主赢输按 2 倍农民分数计，炸弹与春天翻倍；累计到各家总分并等待下一局。
  void _finishRound(int winnerSeat) {
    final int lord = landlord ?? winnerSeat;
    final bool lordWins = winnerSeat == lord;
    final List<int> peasants = <int>[for (final int s in _seats) if (s != lord) s];
    // 春天：地主赢且农民一手未出；反春：农民赢且地主只出过第一手。
    final bool spring = lordWins && peasants.every((int s) => (_handsPlayed[s] ?? 0) == 0);
    final bool antiSpring = !lordWins && (_handsPlayed[lord] ?? 0) == 1;
    final int times = (1 << bombsPlayed) * ((spring || antiSpring) ? 2 : 1);
    final int unit = baseBid * times;
    final Map<int, int> deltas = <int, int>{
      for (final int s in _seats)
        s: (s == lord ? (lordWins ? 2 : -2) : (lordWins ? -1 : 1)) * unit,
    };
    for (final MapEntry<int, int> entry in deltas.entries) {
      totals[entry.key] = (totals[entry.key] ?? 0) + entry.value;
    }
    lastResult = DdzRoundResult(
      landlord: lord,
      landlordWins: lordWins,
      winner: winnerSeat,
      base: baseBid,
      bombs: bombsPlayed,
      spring: spring,
      antiSpring: antiSpring,
      multiplier: times,
      deltas: Map<int, int>.unmodifiable(deltas),
    );
    _lastWinner = winnerSeat;
    phase = DdzPhase.roundEnd;
    turnSeat = -1;
    lastPlay = null;
    nextReady.clear();
  }

  // #endregion

  // #region 下一局

  /// 本机点「下一局」：三家都点过后由房主重新发牌。
  List<LanGameOutgoing> pressNext() {
    if (phase != DdzPhase.roundEnd) return const <LanGameOutgoing>[];
    nextReady.add(mySeat);
    final List<LanGameOutgoing> out = <LanGameOutgoing>[
      LanGameOutgoing(LanGameWire.pack(doudizhuGameId, 'next_ready')),
    ];
    if (isHost && nextReady.containsAll(_seats)) out.addAll(_deal());
    return out;
  }

  /// 收到某家「已准备下一局」。
  List<LanGameOutgoing> onNextReady(int fromSeat) {
    if (phase != DdzPhase.roundEnd || !_seats.contains(fromSeat)) {
      return const <LanGameOutgoing>[];
    }
    nextReady.add(fromSeat);
    if (isHost && nextReady.containsAll(_seats)) return _deal();
    return const <LanGameOutgoing>[];
  }

  // #endregion

  /// 统一处理一条来自房间内其他座位的本游戏消息；返回需要随后发出的消息。
  List<LanGameOutgoing> onRemote(int fromSeat, Map<String, Object?> msg) {
    // 自己发的消息房间层不会回传，这里兜底防重；房间外的座位一律忽略。
    if (fromSeat == mySeat || !_seats.contains(fromSeat)) return const <LanGameOutgoing>[];
    final String? type = msg[LanGameWire.typeKey] as String?;
    switch (type) {
      case 'start':
        if (fromSeat == 0) onStart(msg);
      case 'counter':
        // 记牌器开关只认房主发的。
        if (fromSeat == 0) counterEnabled = msg['on'] == true;
      case 'redeal':
        if (fromSeat == 0) onRedeal();
      case 'deal':
        if (fromSeat == 0) onDeal(msg);
      case 'landlord':
        if (fromSeat == 0) onLandlord(msg);
      case 'bid':
        return onRemoteBid(fromSeat, LanGameWire.intOf(msg, 'points', -1));
      case 'play':
        return onRemotePlay(fromSeat, LanGameWire.intListOf(msg, 'cards'));
      case 'pass':
        return onRemotePass(fromSeat);
      case 'next_ready':
        return onNextReady(fromSeat);
    }
    return const <LanGameOutgoing>[];
  }
}
