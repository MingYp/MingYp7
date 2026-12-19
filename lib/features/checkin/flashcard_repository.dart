// ─────────────────────────────────────────────────────────────
// 文件：lib/features/checkin/flashcard_repository.dart
// 职责：记忆卡片的持久化读写，只操作 checkin.db 的 memory_cards 表。
// 对外入口：FlashcardRepository。
// 取舍：新建卡片立即到期；修改正面/背面不重置已有复习进度；记录自测用单条 SQL 原子递增次数。
// ─────────────────────────────────────────────────────────────

import 'package:sqflite/sqflite.dart';

import 'checkin_database.dart';
import 'checkin_domain.dart';
import 'flashcard_domain.dart';

/// 记忆卡片的数据读写入口。
abstract final class FlashcardRepository {
  /// 读取全部卡片，到期日早的排在前面，便于页面直接取「今天待复习」。
  static Future<List<Flashcard>> list() async {
    final Database db = await CheckinDatabase.instance();
    final List<Map<String, Object?>> rows = await db.query(
      'memory_cards',
      orderBy: 'due_date ASC, id ASC',
    );
    return rows
        .map(
          (Map<String, Object?> row) => Flashcard(
            id: row['id'] as int,
            front: row['front'] as String,
            back: row['back'] as String,
            stage: row['stage'] as int,
            dueDate: row['due_date'] as String,
            reviewCount: row['review_count'] as int,
          ),
        )
        .toList(growable: false);
  }

  /// 校验并清理正反面文字：两面都不能为空，单面最多 2000 字符。
  static (String, String) _clean(String front, String back) {
    final String cleanFront = front.trim();
    final String cleanBack = back.trim();
    // 空的问题或答案无法自测，直接拒绝并说明原因。
    if (cleanFront.isEmpty || cleanBack.isEmpty) {
      throw ArgumentError('正面问题和背面答案都不能为空');
    }
    // 限制单面长度，避免超大文本让列表与自测页卡顿。
    if (cleanFront.length > 2000 || cleanBack.length > 2000) {
      throw ArgumentError('单面内容最多 2000 个字符');
    }
    return (cleanFront, cleanBack);
  }

  /// 新建一张卡片：初始连续次数为 0、到期日为今天，创建后立即可复习。
  static Future<int> add({
    required String front,
    required String back,
    required DateTime today,
  }) async {
    final (String cleanFront, String cleanBack) = _clean(front, back);
    final Database db = await CheckinDatabase.instance();
    return db.insert('memory_cards', <String, Object?>{
      'front': cleanFront,
      'back': cleanBack,
      'stage': 0,
      'due_date': dateKey(today),
      'review_count': 0,
      'last_reviewed_at': null,
      'created_at': DateTime.now().millisecondsSinceEpoch,
    });
  }

  /// 修改卡片的正面与背面；保留已有 stage、due_date 与复习次数不变。
  static Future<void> update({
    required int id,
    required String front,
    required String back,
  }) async {
    final (String cleanFront, String cleanBack) = _clean(front, back);
    final Database db = await CheckinDatabase.instance();
    final int changed = await db.update(
      'memory_cards',
      <String, Object?>{'front': cleanFront, 'back': cleanBack},
      where: 'id = ?',
      whereArgs: <Object?>[id],
    );
    // 卡片已被删除时明确报错，让页面提示用户刷新而不是假装保存成功。
    if (changed != 1) throw StateError('卡片已不存在，请刷新');
  }

  /// 删除一张卡片；不存在时同样视为删除完成。
  static Future<void> delete(int id) async {
    final Database db = await CheckinDatabase.instance();
    await db.delete('memory_cards', where: 'id = ?', whereArgs: <Object?>[id]);
  }

  /// 记录一次自测结果：写回新 stage、下次到期日，并把复习次数原子加一。
  static Future<void> recordReview({
    required int id,
    required FlashcardReview review,
  }) async {
    final Database db = await CheckinDatabase.instance();
    // 用单条 UPDATE 自增 review_count，避免读改写之间被另一次提交覆盖。
    final int changed = await db.rawUpdate(
      'UPDATE memory_cards SET stage = ?, due_date = ?, review_count = review_count + 1, last_reviewed_at = ? WHERE id = ?',
      <Object?>[
        review.stage,
        review.nextDueDate,
        DateTime.now().millisecondsSinceEpoch,
        id,
      ],
    );
    // 卡片已被删除时明确报错，页面保留当前自测状态并提示稍后重试。
    if (changed != 1) throw StateError('卡片已不存在，请刷新');
  }
}
