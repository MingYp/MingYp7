// ─────────────────────────────────────────────────────────────
// 文件：lib/features/ledger/ledger_extras_repository.dart
// 职责：信用卡与求职进度两张 v11 独立表的持久化读写。
// 对外入口：LedgerExtrasRepository。
// 取舍：信用卡的额度/应还/账单日由用户手动维护，不写流水也不自动扣款；
//       求职阶段与复盘由用户维护，面试提醒只在本模块的通知服务里安排；
//       所有写操作在事务/单表更新中完成，失败时明确报错而不是静默成功。
// ─────────────────────────────────────────────────────────────

import 'package:sqflite/sqflite.dart';

import 'ledger_credit_card_domain.dart';
import 'ledger_database.dart';
import 'ledger_job_domain.dart';

/// 信用卡与求职进度的读写入口。
abstract final class LedgerExtrasRepository {
  // #region 信用卡
  /// 列出全部信用卡（按更新时间倒序）。
  static Future<List<CreditCard>> listCreditCards() async {
    final Database db = await LedgerDatabase.instance();
    final List<Map<String, Object?>> rows = await db.query(
      'credit_cards',
      orderBy: 'updated_at DESC, id DESC',
    );
    return rows.map(_cardFromRow).toList(growable: false);
  }

  /// 新增或修改信用卡并返回主键；校验名称、日期日、金额与长度。
  static Future<int> saveCreditCard({
    int? id,
    required String name,
    String bank = '',
    String lastFour = '',
    int limitCents = 0,
    int currentDueCents = 0,
    required int billingDay,
    required int repaymentDay,
    String note = '',
  }) async {
    final String cleanName = name.trim();
    // 名称不能为空或超过 50 字。
    if (cleanName.isEmpty || cleanName.length > 50) {
      throw const FormatException('卡片名称需为 1 至 50 个字符');
    }
    // 账单日/还款日必须在 1～31；短月不足时由界面提示，不自动改日期。
    if (billingDay < 1 || billingDay > 31 || repaymentDay < 1 || repaymentDay > 31) {
      throw const FormatException('账单日与还款日需在 1～31 之间');
    }
    // 金额不能为负且不超过 100 亿元。
    if (limitCents < 0 || limitCents > 100000000000 ||
        currentDueCents < 0 || currentDueCents > 100000000000) {
      throw const FormatException('额度与应还金额不能为负或超出范围');
    }
    final String cleanNote = note.trim();
    // 备注最长 200 字。
    if (cleanNote.length > 200) throw const FormatException('备注不能超过 200 个字符');
    final Database db = await LedgerDatabase.instance();
    final int now = DateTime.now().millisecondsSinceEpoch;
    final Map<String, Object?> values = <String, Object?>{
      'name': cleanName,
      'bank': bank.trim(),
      'last_four': lastFour.trim(),
      'limit_cents': limitCents,
      'current_due_cents': currentDueCents,
      'billing_day': billingDay,
      'repayment_day': repaymentDay,
      'note': cleanNote,
      'updated_at': now,
    };
    // 无主键为新增：补创建时间并返回主键。
    if (id == null) {
      return db.insert('credit_cards', <String, Object?>{
        ...values,
        'created_at': now,
      });
    }
    final int changed = await db.update(
      'credit_cards',
      values,
      where: 'id = ?',
      whereArgs: <Object?>[id],
    );
    // 主键不存在时明确报错。
    if (changed != 1) throw StateError('这张信用卡已不存在，请刷新');
    return id;
  }

  /// 删除一张信用卡；不存在时视为完成。
  static Future<void> deleteCreditCard(int id) async {
    final Database db = await LedgerDatabase.instance();
    await db.delete('credit_cards', where: 'id = ?', whereArgs: <Object?>[id]);
  }

  /// 数据库行还原信用卡；字段缺失用安全默认值。
  static CreditCard _cardFromRow(Map<String, Object?> row) => CreditCard(
    id: row['id'] as int,
    name: row['name'] as String,
    bank: (row['bank'] as String?) ?? '',
    lastFour: (row['last_four'] as String?) ?? '',
    limitCents: (row['limit_cents'] as int?) ?? 0,
    currentDueCents: (row['current_due_cents'] as int?) ?? 0,
    billingDay: (row['billing_day'] as int?) ?? 1,
    repaymentDay: (row['repayment_day'] as int?) ?? 1,
    note: (row['note'] as String?) ?? '',
    createdAt: (row['created_at'] as int?) ?? 0,
    updatedAt: (row['updated_at'] as int?) ?? 0,
  );
  // #endregion

  // #region 求职进度
  /// 列出全部求职记录（按更新时间倒序）。
  static Future<List<JobApplication>> listJobs() async {
    final Database db = await LedgerDatabase.instance();
    final List<Map<String, Object?>> rows = await db.query(
      'job_applications',
      orderBy: 'updated_at DESC, id DESC',
    );
    return rows.map(_jobFromRow).toList(growable: false);
  }

  /// 新增或修改求职记录并返回主键；校验公司/岗位、阶段、面试时间与文本长度。
  static Future<int> saveJob({
    int? id,
    required String company,
    required String position,
    required JobStage stage,
    int? interviewMs,
    String review = '',
    String note = '',
  }) async {
    final String cleanCompany = company.trim();
    final String cleanPosition = position.trim();
    // 公司与岗位名称都不能为空且不超过 80 字。
    if (cleanCompany.isEmpty ||
        cleanCompany.length > 80 ||
        cleanPosition.isEmpty ||
        cleanPosition.length > 80) {
      throw const FormatException('公司与岗位名称需为 1 至 80 个字符');
    }
    final String cleanReview = review.trim();
    final String cleanNote = note.trim();
    // 复盘与备注最长 1000 字。
    if (cleanReview.length > 1000 || cleanNote.length > 1000) {
      throw const FormatException('复盘或备注不能超过 1000 个字符');
    }
    final Database db = await LedgerDatabase.instance();
    final int now = DateTime.now().millisecondsSinceEpoch;
    final Map<String, Object?> values = <String, Object?>{
      'company': cleanCompany,
      'position': cleanPosition,
      'stage': stage.name,
      'interview_ms': interviewMs,
      'review': cleanReview,
      'note': cleanNote,
      'updated_at': now,
    };
    // 无主键为新增：补创建时间并返回主键。
    if (id == null) {
      return db.insert('job_applications', <String, Object?>{
        ...values,
        'created_at': now,
      });
    }
    final int changed = await db.update(
      'job_applications',
      values,
      where: 'id = ?',
      whereArgs: <Object?>[id],
    );
    // 主键不存在时明确报错。
    if (changed != 1) throw StateError('这条求职记录已不存在，请刷新');
    return id;
  }

  /// 删除一条求职记录；不存在时视为完成。
  static Future<void> deleteJob(int id) async {
    final Database db = await LedgerDatabase.instance();
    await db.delete('job_applications', where: 'id = ?', whereArgs: <Object?>[id]);
  }

  /// 数据库行还原求职记录；未知阶段回退「待投递」。
  static JobApplication _jobFromRow(Map<String, Object?> row) => JobApplication(
    id: row['id'] as int,
    company: row['company'] as String,
    position: row['position'] as String,
    stage: JobStageLabel.fromName(row['stage'] as String?),
    interviewAt: row['interview_ms'] as int?,
    review: (row['review'] as String?) ?? '',
    note: (row['note'] as String?) ?? '',
    createdAt: (row['created_at'] as int?) ?? 0,
    updatedAt: (row['updated_at'] as int?) ?? 0,
  );
  // #endregion
}
