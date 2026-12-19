// ─────────────────────────────────────────────────────────────
// 文件：lib/features/checkin/wishlist_repository.dart
// 职责：心愿单（积分兑换）模型与 checkin.db v14 wish_items 表的读写。
// 对外入口：WishItem、WishlistRepository。
// 取舍：积分按「已保存的打卡次数」计算（含补签，每打卡一次 1 分），不另存积分流水；
//       心愿单只存名称、所需积分、可选备注与兑换时间；可用积分 = 累计打卡次数 − 已兑换心愿的积分合计。
//       兑换只标记 redeemed_at，不删除记录；取消兑换可释放积分，删除心愿单不改变打卡记录。
// ─────────────────────────────────────────────────────────────

import 'package:sqflite/sqflite.dart';

import 'checkin_database.dart';

// #region 模型
/// 一个心愿单条目：名称、所需积分、备注、创建与兑换时间。
class WishItem {
  /// 构造：id 为空表示尚未落库；redeemedAt 为空表示未兑换。
  const WishItem({
    this.id,
    required this.name,
    required this.costPoints,
    this.note = '',
    this.createdAt = 0,
    this.redeemedAt,
  });

  /// 数据库主键；为空表示尚未保存。
  final int? id;

  /// 心愿名称，例如「喝一杯奶茶」。
  final String name;

  /// 兑换所需积分（正整数）。
  final int costPoints;

  /// 可选备注。
  final String note;

  /// 创建时间毫秒时间戳。
  final int createdAt;

  /// 兑换时间毫秒时间戳；null 表示尚未兑换。
  final int? redeemedAt;

  /// 是否已兑换。
  bool get isRedeemed => redeemedAt != null;
}

/// 心愿单列表与积分概况的快照。
class WishlistSnapshot {
  /// 构造：所有字段来自同一次读取，页面不会混用两批数据。
  const WishlistSnapshot({
    required this.items,
    required this.totalPoints,
    required this.spentPoints,
    required this.checkinCount,
  });

  /// 全部心愿（未兑换在前）。
  final List<WishItem> items;

  /// 累计获得积分（= 打卡记录总次数）。
  final int totalPoints;

  /// 已兑换心愿消耗的积分。
  final int spentPoints;

  /// 全部打卡记录条数（含补签）。
  final int checkinCount;

  /// 当前可用积分（不会小于 0）。
  int get availablePoints =>
      totalPoints - spentPoints < 0 ? 0 : totalPoints - spentPoints;
}
// #endregion

// #region 仓库
/// 心愿单数据读写入口；积分本身不落库，由打卡记录实时汇总。
abstract final class WishlistRepository {
  /// 读取心愿单快照：全部未归档/归档项目的打卡记录都计入累计次数。
  static Future<WishlistSnapshot> load() async {
    final Database db = await CheckinDatabase.instance();
    final List<Map<String, Object?>> rows = await db.query(
      'wish_items',
      orderBy: 'CASE WHEN redeemed_at IS NULL THEN 0 ELSE 1 END, id DESC',
    );
    final List<WishItem> items = rows
        .map(
          (Map<String, Object?> row) => WishItem(
            id: row['id'] as int,
            name: row['name'] as String,
            costPoints: row['cost_points'] as int,
            note: (row['note'] as String?) ?? '',
            createdAt: (row['created_at'] as int?) ?? 0,
            redeemedAt: row['redeemed_at'] as int?,
          ),
        )
        .toList(growable: false);
    final int count =
        Sqflite.firstIntValue(await db.rawQuery('SELECT COUNT(*) FROM records')) ?? 0;
    int spent = 0;
    // 已兑换心愿累加其积分消耗，作为可用积分的扣减项。
    for (final WishItem item in items) {
      if (item.isRedeemed) spent += item.costPoints;
    }
    return WishlistSnapshot(
      items: items,
      totalPoints: count,
      spentPoints: spent,
      checkinCount: count,
    );
  }

  /// 新增心愿：名称 1～50 字、所需积分为 1～100000 的整数、备注最长 100 字。
  static Future<int> add({
    required String name,
    required int costPoints,
    String note = '',
  }) async {
    final String cleanName = name.trim();
    final String cleanNote = note.trim();
    // 名称不能为空或过长，便于在列表区分。
    if (cleanName.isEmpty || cleanName.length > 50) {
      throw const FormatException('心愿名称需为 1 至 50 个字符');
    }
    // 所需积分必须为正整数且不过大，避免统计溢出。
    if (costPoints <= 0 || costPoints > 100000) {
      throw const FormatException('所需积分需为 1 至 100000 的整数');
    }
    // 备注长度限制 100 字。
    if (cleanNote.length > 100) throw const FormatException('备注不能超过 100 个字符');
    final Database db = await CheckinDatabase.instance();
    return db.insert('wish_items', <String, Object?>{
      'name': cleanName,
      'cost_points': costPoints,
      'note': cleanNote,
      'created_at': DateTime.now().millisecondsSinceEpoch,
      'redeemed_at': null,
    });
  }

  /// 标记/取消心愿兑换；兑换前在同一事务内复核可用积分足够。
  static Future<void> setRedeemed(int id, bool redeemed) async {
    final Database db = await CheckinDatabase.instance();
    await db.transaction((Transaction txn) async {
      final List<Map<String, Object?>> rows = await txn.query(
        'wish_items',
        where: 'id = ?',
        whereArgs: <Object?>[id],
        limit: 1,
      );
      // 心愿已被删除时明确报错，不把 0 行更新当作成功。
      if (rows.isEmpty) throw StateError('心愿已不存在，请刷新');
      final WishItem item = WishItem(
        id: id,
        name: rows.single['name'] as String,
        costPoints: rows.single['cost_points'] as int,
        redeemedAt: rows.single['redeemed_at'] as int?,
      );
      // 当前状态与请求一致时不重复修改（幂等）。
      if (item.isRedeemed == redeemed) return;
      if (redeemed) {
        final List<Map<String, Object?>> all = await txn.query(
          'wish_items',
          columns: <String>['cost_points', 'redeemed_at'],
        );
        int spent = 0;
        // 累加其他已兑换心愿的消耗。
        for (final Map<String, Object?> row in all) {
          if (row['redeemed_at'] != null && row['cost_points'] is int) {
            spent += row['cost_points'] as int;
          }
        }
        final int count =
            Sqflite.firstIntValue(await txn.rawQuery('SELECT COUNT(*) FROM records')) ?? 0;
        final int available = count - spent < 0 ? 0 : count - spent;
        // 可用积分不足时拒绝兑换，不出现负积分。
        if (available < item.costPoints) {
          throw StateError('可用积分不足：需要 ${item.costPoints} 分，当前只有 $available 分');
        }
      }
      await txn.update(
        'wish_items',
        <String, Object?>{
          'redeemed_at': redeemed ? DateTime.now().millisecondsSinceEpoch : null,
        },
        where: 'id = ?',
        whereArgs: <Object?>[id],
      );
    });
  }

  /// 删除心愿（不改变任何打卡记录与积分累计）。
  static Future<void> delete(int id) async {
    final Database db = await CheckinDatabase.instance();
    await db.delete('wish_items', where: 'id = ?', whereArgs: <Object?>[id]);
  }
}
// #endregion
