// ─────────────────────────────────────────────────────────────
// 文件：lib/features/ledger/ledger_repository.dart
// 职责：记账持久化边界：一致快照、收支/模板编辑、分类管理、账户停用及转账/月预算。
// 对外入口：LedgerRepository 静态方法；字段和纯聚合见 ledger_domain.dart。
// 取舍：所有写入及依赖关联的校验在同一事务完成，完整快照也在一个事务
//       中读取，避免流水、账户与预算来自不同时点。分类仅无引用时可删除，
//       账户仍只停用；历史原关联可保留但不能新选停用项。转账不改收支或预算。
//       金额用整数分，聚合先用 BigInt 并在提交/返回前检查 64 位范围；
//       期初余额可负，不做「余额不足」检查，不凭空建立账户。
//       校验与存储失败均提供中文异常，界面负责保留输入并展示错误。模板仅独立
//       存储可空正金额及关联 ID，不能套用历史停用豁免，也不修改收支与预算。
// ─────────────────────────────────────────────────────────────

import 'package:sqflite/sqflite.dart';

import '../../platform/sqlite_batch_rows.dart';
import 'ledger_database.dart';
import 'ledger_domain.dart';
import 'ledger_recurring_domain.dart';
import 'ledger_csv_import_domain.dart';
import 'ledger_attachment_domain.dart';
import 'ledger_attachment_repository.dart';

// #region 仓库入口与一致读取
/// 模块唯一持久化入口，界面用完整快照进行纯筛选和聚合。
class LedgerRepository {
  // 不保存界面状态，静态接口避免不同页面维护相互冲突的仓库实例。
  LedgerRepository._();

  /// 读取账期起始日偏好（1=自然月，2..31=自定义）；无设置或非法值返回 null。
  static Future<int?> readMonthStartDay() async {
    try { // 偏好读取失败按自然月处理，不影响账本
      final Database db = await LedgerDatabase.instance();
      final List<Map<String, Object?>> rows = await db.query(
        'ledger_prefs',
        columns: <String>['value'],
        where: 'key = ?',
        whereArgs: <Object?>['month_start_day'],
        limit: 1,
      );
      // 没有记录说明用户还没设置账期，保持自然月。
      if (rows.isEmpty) return null;
      return int.tryParse(rows.single['value'] as String? ?? '');
    } catch (_) {
      // 偏好读取失败不影响账本，按自然月处理。
      return null;
    }
  }

  /// 保存账期起始日偏好（1=自然月，2..31=自定义）；只写偏好表，不改任何账目。
  static Future<void> saveMonthStartDay(int day) async {
    // 校验范围，越界直接拒绝，避免异常偏好让账期算不出来。
    if (day < 1 || day > 31) {
      throw const FormatException('账期起始日需在 1～31 之间');
    }
    final Database db = await LedgerDatabase.instance();
    await db.insert(
      'ledger_prefs',
      <String, Object?>{'key': 'month_start_day', 'value': '$day'},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  /// 同一事务读取并校验全部数据；异常旧金额在加载 Future 内失败，不留给界面构建。
  static Future<LedgerSnapshot> loadSnapshot() {
    return _inTransaction<LedgerSnapshot>(
      '读取记账数据',
      (Transaction txn) => _readSnapshot(txn),
    );
  }

  /// 普通主页仅传回指定日期窗的明细；账户及报表另附全历史SQL汇总。
  static Future<LedgerSnapshot> loadWindow({
    String? from,
    String? to,
    int? bookId,
  }) {
    // 日期值只经绑定传入；空值明确表示用户选择了全部日期。
    if (from != null) _validateDate(from);
    // 结束日期独立校验，半开窗口也不能接受无效日期。
    if (to != null) _validateDate(to);
    // 账本 ID 为空表示查看全部账本；非空时只读该账本的流水与统计。
    if (bookId != null) _validateId(bookId, '账本');
    return _inTransaction<LedgerSnapshot>(
      '读取日期范围账目',
      (txn) => _readSnapshot(txn, from: from, to: to, bookId: bookId),
    );
  }

  /// 某自然月的收入/支出，联表取得当前名称，按日期及 ID 倒序展示。
  static Future<List<EntryRecord>> listMonth(String month) {
    _validateMonth(month);
    // 日期格式已在写入边界校验，01~31 的文本区间覆盖整月且能利用日期索引。
    return _withDatabase<List<EntryRecord>>('读取月流水', (Database database) {
      return _queryEntries(
        database,
        where: 'e.date >= ? AND e.date <= ?',
        arguments: <Object?>['$month-01', '$month-31'],
      );
    });
  }

  /// 从指定记账日起（含）读取收入/支出，升序供既有趋势调用使用。
  static Future<List<EntryRecord>> listSince(String fromDateKey) {
    _validateDate(fromDateKey);
    return _withDatabase<List<EntryRecord>>('读取历史流水', (Database database) {
      return _queryEntries(
        database,
        where: 'e.date >= ?',
        arguments: <Object?>[fromDateKey],
        ascending: true,
      );
    });
  }

  /// 按备注、分类名或账户名搜索收入/支出流水；只返回结果页，不读取截图字节。
  static Future<List<EntryRecord>> searchEntries(
    String query, {
    int limit = 50,
    int offset = 0,
  }) {
    final String clean = query.trim();
    // 空关键词没有查询意义，直接返回空列表且不访问数据库。
    if (clean.isEmpty) return Future<List<EntryRecord>>.value(const <EntryRecord>[]);
    return _withDatabase<List<EntryRecord>>('搜索记账流水', (Database db) async {
      final List<Map<String, Object?>> rows = await db.rawQuery('''
        SELECT e.*, COALESCE(c.name, e.category) AS category_name,
               a.name AS account_name,
               (SELECT COUNT(*) FROM ledger_attachments p WHERE p.entry_id=e.id) AS attachment_count
        FROM entries AS e
        LEFT JOIN categories AS c ON c.id = e.category_id
        LEFT JOIN accounts AS a ON a.id = e.account_id
        WHERE instr(lower(e.note), lower(?)) > 0
           OR instr(lower(COALESCE(c.name, e.category)), lower(?)) > 0
           OR instr(lower(COALESCE(a.name, '')), lower(?)) > 0
        ORDER BY e.date DESC, e.id DESC
        LIMIT ? OFFSET ?
      ''', <Object?>[clean, clean, clean, limit, offset]);
      return rows.map(_entryFromRow).toList(growable: false);
    });
  }

  /// 按主键读取单笔真实收入/支出（不退款项），供统一搜索打开前核对身份。
  static Future<EntryRecord?> getEntry(int id) =>
      _withDatabase<EntryRecord?>('读取单笔流水', (Database db) async {
        final List<EntryRecord> rows = await _queryEntries(
          db,
          where: 'e.id = ? AND e.refund_of_id IS NULL',
          arguments: <Object?>[id],
          ascending: true,
        );
        // 记录已被删除时返回 null，由调用方提示失效而不是打开别的流水。
        return rows.isEmpty ? null : rows.first;
      });
  // #endregion

  // #region 收入与支出写入
  /// 预览只查询候选指纹；同文件内重复也默认标记，完全不写入账本。
  static Future<Set<int>> csvDuplicates(List<LedgerCsvRow> rows) =>
      _withDatabase(
        '检查CSV重复',
        (db) => db.transaction((txn) async {
          final Set<int> duplicates = <int>{};
          final Set<String> seen = <String>{};
          // 逐条查存在性，不为一个小CSV加载全部历史备注。
          for (final row in rows) {
            // 错误行只供预览，不参与疑似重复集合。
            if (row.error != null) continue;
            // 文件内重复和现存账目重复统一默认跳过，提交时仍再次复核。
            if (!seen.add(row.fingerprint) || await _csvExists(txn, row))
              duplicates.add(row.line);
          }
          return duplicates;
        }),
      );

  /// 单事务导入明确勾选的有效行；预览后新出现的重复仍跳过，除非用户明确选中过重复行。
  static Future<({int imported, int skipped})> importCsvRows(
    List<LedgerCsvRow> rows, {
    required Set<int> allowDuplicates,
  }) => _inTransaction('导入CSV', (txn) async {
    int imported = 0, skipped = 0;
    // 入库前逐项重查档案及名称；任何一行失效都回滚整批，不把旧预览关联到别处。
    for (final row in rows) {
      // 错误候选进入仓库也拒绝整批，不能绕过预览禁选状态。
      if (row.error != null)
        throw const _LedgerRepositoryException('CSV包含未修正错误，未导入。');
      _validateDate(row.date);
      _validateCents(row.cents, '导入金额');
      // 名称变化需重新预览，不能依靠旧ID静默提交到已改名的档案。
      Future<void> checkAccount(int? id, String expected) async {
        // 未分配账户合法为空，不创建或借用真实账户。
        if (id == null) return;
        final account = await _requireAccount(txn, id);
        _checkAccountSelection(account);
        // 账户改名后旧预览失效，必须重新关联以免导入到意外档案。
        if (account.name != expected)
          throw const _LedgerRepositoryException('账户已变化，请重新预览CSV。');
      }

      // 转账检查两端；收支则检查分类与普通账户，关联规则不可混用。
      if (row.type == 2) {
        // 转账两端缺失或相同时拒绝整批，避免无效资金流。
        if (row.fromId == null || row.toId == null || row.fromId == row.toId)
          throw const _LedgerRepositoryException('CSV转账账户无效。');
        await checkAccount(row.fromId, row.fields[5]);
        await checkAccount(row.toId, row.fields[6]);
      // 收入/支出口径：校验分类与账户，并与转账规则分开处理。
      } else {
        _validateType(row.type);
        final category = await _requireCategory(txn, row.categoryId!);
        _checkCategorySelection(category, type: row.type);
        // 分类名称变化需重新预览，不能只凭旧身份静默导入。
        if (category.name != row.fields[3])
          throw const _LedgerRepositoryException('分类已变化，请重新预览CSV。');
        await checkAccount(row.accountId, row.fields[4]);
      }
      // 复核重复放在同一写事务；默认选择无法因另一个入口写入而变成重复账目。
      if (!allowDuplicates.contains(row.line) && await _csvExists(txn, row)) {
        skipped++;
        continue;
      }
      final values = <String, Object?>{
        'amount_cents': row.cents,
        'date': row.date,
        'note': row.note,
        'created_at': DateTime.now().millisecondsSinceEpoch,
      };
      // 转账与收支写各自表，保留现有余额和报表口径。
      if (row.type == 2) {
        await txn.insert('transfers', <String, Object?>{
          ...values,
          'from_account_id': row.fromId,
          'to_account_id': row.toId,
        });
      // 收入与支出写入 entries 表，分类与账户关联按导入预览重查结果保存。
      } else {
        await txn.insert('entries', <String, Object?>{
          ...values,
          'type': row.type,
          'category': row.fields[3],
          'category_id': row.categoryId,
          'account_id': row.accountId,
        });
      }
      imported++;
    }
    return (imported: imported, skipped: skipped);
  });

  /// 使用IS绑定可空账户，NULL与未分配有明确相等口径，所有文本都不拼入SQL。
  static Future<bool> _csvExists(DatabaseExecutor db, LedgerCsvRow row) async {
    final records = row.type == 2
        ? await db.query(
            'transfers',
            columns: <String>['id'],
            where: 'date = ? AND amount_cents = ? AND from_account_id = ? AND to_account_id = ? AND note = ?',
            whereArgs: <Object?>[
              row.date,
              row.cents,
              row.fromId,
              row.toId,
              row.note,
            ],
            limit: 1,
          )
        : await db.query(
            'entries',
            columns: <String>['id'],
            where: 'date = ? AND type = ? AND amount_cents = ? AND category_id IS ? AND account_id IS ? AND note = ?',
            whereArgs: <Object?>[
              row.date,
              row.type,
              row.cents,
              row.categoryId,
              row.accountId,
              row.note,
            ],
            limit: 1,
          );
    return records.isNotEmpty;
  }

  /// 新增收入/支出；只能选启用分类/账户，未分配账户明确保存为 null。
  static Future<EntryRecord> addEntry({
    required int type,
    required int amountCents,
    required int categoryId,
    int? accountId,
    required String note,
    required String dateKey,
    LedgerAttachmentChanges? attachments,
    int? originalCents,
    List<String> tags = const <String>[],
    bool excludeStats = false,
    int bookId = 1,
  }) {
    _validateEntryInput(
      type: type,
      amountCents: amountCents,
      categoryId: categoryId,
      accountId: accountId,
      dateKey: dateKey,
    );
    // 账本 ID 必须真实存在，避免流水落到不存在的分组里查不出来。
    _validateId(bookId, '账本');
    // 原价只适用于支出且不能低于实付金额，收入或负数原价一律拒绝保存。
    if (originalCents != null &&
        (type != 0 || originalCents < amountCents)) {
      throw const _LedgerRepositoryException('原价只适用于支出，且不能低于实付金额。');
    }
    final List<String> cleanTags = _cleanEntryTags(tags);
    return _inTransaction<EntryRecord>('新增账目', (Transaction txn) async {
      final LedgerCategory category = await _requireCategory(txn, categoryId);
      _checkCategorySelection(category, type: type);
      final LedgerAccount? account = accountId == null
          ? null
          : await _requireAccount(txn, accountId);
      _checkAccountSelection(account);
      // 时钟副作用只在仓库发生，domain 记录的创建时间始终由外部提供。
      final int createdAt = DateTime.now().millisecondsSinceEpoch;
      // 账本必须存在且未停用，否则新流水无法在对应账本里查到。
      await _requireBook(txn, bookId);
      final int id = await txn.insert('entries', <String, Object?>{
        ..._entryValues(
          type: type,
          amountCents: amountCents,
          category: category,
          accountId: accountId,
          note: note,
          dateKey: dateKey,
          originalCents: originalCents,
          excludeStats: excludeStats,
          bookId: bookId,
        ),
        'created_at': createdAt,
      });
      // 图片与金额共用本次事务，任一图片写入失败不留下“账目已存但截图没存”。
      if (attachments != null)
        await LedgerAttachmentRepository.replace(txn, attachments, entryId: id);
      // 标签随账目同一事务写入，任一标签非法都会在写入前整批拒绝。
      await _replaceEntryTags(txn, id, cleanTags);
      return EntryRecord(
        id: id,
        type: type,
        amountCents: amountCents,
        category: category.name,
        categoryId: category.id,
        accountId: accountId,
        accountName: account?.name,
        note: note,
        date: dateKey,
        createdAt: createdAt,
        originalCents: originalCents,
        tags: List<String>.unmodifiable(cleanTags),
        excludeStats: excludeStats,
        bookId: bookId,
      );
    });
  }

  /// 编辑已有账目；原停用关联可保持，新选择仍必须启用，创建时间不改。
  static Future<void> updateEntry({
    required int id,
    required int type,
    required int amountCents,
    required int categoryId,
    int? accountId,
    required String note,
    required String dateKey,
    LedgerAttachmentChanges? attachments,
    int? originalCents,
    List<String> tags = const <String>[],
    bool excludeStats = false,
    int? bookId,
  }) {
    _validateId(id, '账目');
    _validateEntryInput(
      type: type,
      amountCents: amountCents,
      categoryId: categoryId,
      accountId: accountId,
      dateKey: dateKey,
    );
    // 原价只适用于支出且不能低于实付金额，收入或负数原价一律拒绝保存。
    if (originalCents != null &&
        (type != 0 || originalCents < amountCents)) {
      throw const _LedgerRepositoryException('原价只适用于支出，且不能低于实付金额。');
    }
    final List<String> cleanTags = _cleanEntryTags(tags);
    return _inTransaction<void>('修改账目', (Transaction txn) async {
      // 先在事务内重读原记录：分类和账户的停用判定要拿它与新选择比较。
      final Map<String, Object?> original = await _requireRow(
        txn,
        'entries',
        id,
        '账目',
      );
      final refunded =
          Sqflite.firstIntValue(
            await txn.rawQuery(
              'SELECT COALESCE(SUM(amount_cents),0) FROM ledger_refunds WHERE entry_id = ?',
              [id],
            ),
          ) ??
          0;
      // 已有关联退款时不允许改成收入、降低到已退金额以下或把消费挪到退款到账之后。
      if (refunded > 0) {
        final earliest = await txn.rawQuery(
          'SELECT MIN(date) AS date FROM ledger_refunds WHERE entry_id = ?',
          [id],
        );
        // 规则在写事务复核，避免另一入口刚添加退款却仍保存旧表单。
        if (type != 0 ||
            amountCents < refunded ||
            dateKey.compareTo(earliest.single['date'] as String) > 0) {
          throw const _LedgerRepositoryException(
            '该支出已有关联退款，金额不能低于已退合计、不能改收入，消费日期不能晚于退款日期。',
          );
        }
      }
      final LedgerCategory category = await _requireCategory(txn, categoryId);
      // 新选的分类必须启用，且类型与这条账目一致；保持原分类则允许已停用。
      _checkCategorySelection(
        category,
        type: type,
        originalCategoryId: original['category_id'] as int?,
      );
      final LedgerAccount? account = accountId == null
          ? null
          : await _requireAccount(txn, accountId);
      // 账户同理：保持不变可以，改成另一个已停用账户不行。
      _checkAccountSelection(
        account,
        originalAccountId: original['account_id'] as int?,
      );
      // 未指定账本时保留原归属，避免不相关的编辑把流水挪到别的账本。
      final int targetBookId = bookId ?? (original['book_id'] as int?) ?? 1;
      // 目标账本必须存在，否则流水会落到查不到的分组里。
      await _requireBook(txn, targetBookId);
      await txn.update(
        'entries',
        _entryValues(
          type: type,
          amountCents: amountCents,
          category: category,
          accountId: accountId,
          note: note,
          dateKey: dateKey,
          originalCents: originalCents,
          excludeStats: excludeStats,
          bookId: targetBookId,
        ),
        where: 'id = ?',
        whereArgs: <Object?>[id],
      );
      // 未提供附件参数的原调用方保持原图；表单修改则与账目一次提交。
      if (attachments != null)
        await LedgerAttachmentRepository.replace(txn, attachments, entryId: id);
      // 标签整组替换（先删后插），与账目更新同一事务，失败则一起回滚。
      await _replaceEntryTags(txn, id, cleanTags);
    });
  }

  /// 清理并校验流水标签：去空白、去空串、去重，最多 8 个且每个 1～20 字。
  static List<String> _cleanEntryTags(List<String> tags) {
    final List<String> clean = <String>[];
    // 逐项清理用户输入，保持首次出现顺序。
    for (final String raw in tags) {
      final String tag = raw.trim();
      // 空标签不保存，避免无意义数据占位。
      if (tag.isEmpty) continue;
      if (tag.length > 20) { // 单个标签过长时拒绝保存
        throw const _LedgerRepositoryException('单个标签不能超过 20 个字符。');
      }
      // 重复标签只保留第一次出现的。
      if (!clean.contains(tag)) clean.add(tag);
    }
    // 标签数量上限 8，超过时拒绝保存而不是静默丢掉用户输入。
    if (clean.length > 8) {
      throw const _LedgerRepositoryException('一条流水最多 8 个标签。');
    }
    return clean;
  }

  /// 在事务内替换某条流水的全部标签（先删后插，空列表即清除全部标签）。
  static Future<void> _replaceEntryTags(
    Transaction txn,
    int entryId,
    List<String> tags,
  ) async {
    await txn.delete('entry_tags', where: 'entry_id = ?', whereArgs: <Object?>[entryId]);
    // 逐项写入清理后的标签，主键保证同一流水内不重复。
    for (final String tag in tags) {
      await txn.insert(
        'entry_tags',
        <String, Object?>{'entry_id': entryId, 'tag': tag},
        conflictAlgorithm: ConflictAlgorithm.ignore,
      );
    }
  }

  /// 删除指定账目；不存在时提示刷新，不把过期界面操作假装成成功。
  static Future<void> deleteEntry(int id) {
    _validateId(id, '账目');
    return _inTransaction<void>('删除账目', (Transaction txn) async {
      final refunds =
          Sqflite.firstIntValue(
            await txn.rawQuery(
              'SELECT COUNT(*) FROM ledger_refunds WHERE entry_id = ?',
              [id],
            ),
          ) ??
          0;
      // 原支出保留稳定归属，必须在退款管理明确移除退款后才能删除它。
      if (refunds > 0)
        throw const _LedgerRepositoryException('请先在退款管理删除关联退款，再删除原支出。');
      final int changed = await txn.delete(
        'entries',
        where: 'id = ?',
        whereArgs: <Object?>[id],
      );
      // 实际未删到原流水时明确失败，旧列表身份不能被当作成功处理。
      if (changed != 1) throw const _LedgerRepositoryException('账目不存在，请刷新后重试。');
    });
  }
  // #endregion

  // #region 关联退款
  /// 独立退款管理读取原支出、完整退款和账户选择，不依赖当前流水日期筛选。
  static Future<
    ({
      EntryRecord entry,
      List<Map<String, Object?>> refunds,
      List<LedgerAccount> accounts,
    })
  >
  refundDetails(int entryId) => _inTransaction('读取退款', (txn) async {
    final entries = await _queryEntries(
      txn,
      where: 'e.id = ? AND e.refund_of_id IS NULL',
      arguments: [entryId],
    );
    // 必须为真实支出，不能给收入或退款再次关联退款。
    if (entries.isEmpty || entries.single.type != 0)
      throw const _LedgerRepositoryException('原支出不存在，请刷新');
    final refunds = await txn.rawQuery(
      'SELECT r.*, a.name AS account_name FROM ledger_refunds r LEFT JOIN accounts a ON a.id=r.account_id WHERE entry_id = ? ORDER BY r.date DESC,r.id DESC',
      [entryId],
    );
    final accounts = (await txn.query(
      'accounts',
      orderBy: 'is_archived ASC,id ASC',
    )).map(_accountFromRow).toList();
    return (entry: entries.single, refunds: refunds, accounts: accounts);
  });

  /// 退款金额为正，累计不得超过原支出；到账账户明确选择，按到账月冲减原支出分类预算。
  static Future<void> addRefund({
    required int entryId,
    required int amountCents,
    required String date,
    required int? accountId,
    required String note,
  }) {
    _validateCents(amountCents, '退款金额');
    _validateDate(date);
    return _inTransaction('保存退款', (txn) async {
      final original = await _requireRow(txn, 'entries', entryId, '原支出');
      final total =
          Sqflite.firstIntValue(
            await txn.rawQuery(
              'SELECT COALESCE(SUM(amount_cents),0) FROM ledger_refunds WHERE entry_id = ?',
              [entryId],
            ),
          ) ??
          0;
      // 当天及以前到账才记事实，退款不可早于消费或合计超过已付金额。
      if (original['type'] != 0 ||
          date.compareTo(original['date'] as String) < 0 ||
          date.compareTo(ledgerDateKey(DateTime.now())) > 0 ||
          BigInt.from(total) + BigInt.from(amountCents) >
              BigInt.from(original['amount_cents'] as int)) {
        throw const _LedgerRepositoryException('退款日期需在消费日至今天之间，累计退款不能超过原支出。');
      }
      // 到账账户必须明确有效，保留原已停用账户可用于旧消费退款，其他停用账户不可新选。
      if (accountId != null)
        _checkAccountSelection(
          await _requireAccount(txn, accountId),
          originalAccountId: original['account_id'] as int?,
        );
      await txn.insert('ledger_refunds', {
        'entry_id': entryId,
        'amount_cents': amountCents,
        'account_id': accountId,
        'date': date,
        'note': note.trim(),
        'created_at': DateTime.now().millisecondsSinceEpoch,
      });
    });
  }

  /// 只撤销选定退款并反映到账月支出/预算/余额，原消费及其他退款保留。
  static Future<void> deleteRefund(int id) =>
      _inTransaction('删除退款', (txn) async {
        final changed = await txn.delete(
          'ledger_refunds',
          where: 'id = ?',
          whereArgs: [id],
        );
        // 过期行不误报删除成功，用户刷新后再核对。
        if (changed != 1) throw const _LedgerRepositoryException('退款已不存在，请刷新');
      });
  // #endregion

  // #region 独立收支模板
  /// 新增或编辑模板，只写模板表；非空金额必须为正，关联在写事务内重新检查。
  /// 即使编辑既有模板也不豁免停用关联，以免以后使用时暗中套用失效档案。
  static Future<void> saveTemplate({
    int? id,
    required int type,
    required int categoryId,
    int? accountId,
    required String note,
    int? amountCents,
  }) {
    if (id != null) _validateId(id, '模板');
    _validateType(type);
    _validateId(categoryId, '分类');
    if (accountId != null) _validateId(accountId, '账户');
    if (amountCents != null) _validateCents(amountCents, '模板金额');
    return _inTransaction<void>('保存模板', (Transaction txn) async {
      if (id != null) await _requireRow(txn, 'entry_templates', id, '模板');
      final LedgerCategory category = await _requireCategory(txn, categoryId);
      _checkCategorySelection(category, type: type);
      final LedgerAccount? account = accountId == null
          ? null
          : await _requireAccount(txn, accountId);
      _checkAccountSelection(account);
      final Map<String, Object?> values = <String, Object?>{
        'type': type,
        'category_id': categoryId,
        'account_id': accountId,
        'note': note,
        'amount_cents': amountCents,
      };
      // 不复用账目主键或写 entries，存为模板也不会提交当前正在编辑的流水。
      if (id == null) {
        await txn.insert('entry_templates', values);
      } else {
        await txn.update(
          'entry_templates',
          values,
          where: 'id = ?',
          whereArgs: <Object?>[id],
        );
      }
    });
  }

  /// 删除模板只操作独立模板表；不存在时报错，任何流水、预算或账户不受影响。
  static Future<void> deleteTemplate(int id) {
    _validateId(id, '模板');
    return _inTransaction<void>('删除模板', (Transaction txn) async {
      final int changed = await txn.delete(
        'entry_templates',
        where: 'id = ?',
        whereArgs: <Object?>[id],
      );
      if (changed != 1) throw const _LedgerRepositoryException('模板不存在，请刷新后重试。');
    });
  }
  // #endregion

  // #region 分类管理
  /// 创建分类或按 ID 重命名；同类型名称不重复，已有分类不能跨收支改类型。
  static Future<void> saveCategory({
    int? id,
    required int type,
    required String name,
  }) {
    _validateType(type);
    if (id != null) _validateId(id, '分类');
    final String normalizedName = _normalizedName(name, '分类');
    return _inTransaction<void>('保存分类', (Transaction txn) async {
      if (id != null) {
        // 编辑已有分类时先读原记录：收支类型是身份的一部分，改了会让历史统计口径错乱。
        final LedgerCategory original = await _requireCategory(txn, id);
        if (original.type != type) {
          throw const _LedgerRepositoryException('分类创建后不能更改收支类型。');
        }
      }
      final List<Map<String, Object?>> duplicates = await txn.query(
        'categories',
        columns: <String>['id'],
        where: id == null
            ? 'type = ? AND name = ?'
            : 'type = ? AND name = ? AND id <> ?',
        whereArgs: <Object?>[type, normalizedName, ?id],
        limit: 1,
      );
      if (duplicates.isNotEmpty) {
        // 同一收支类型下重名会让用户在账目里分不清选的是哪个分类。
        throw const _LedgerRepositoryException('该收支类型下已有同名分类，请换一个名称。');
      }
      if (id == null) {
        await txn.insert('categories', <String, Object?>{
          'type': type,
          'name': normalizedName,
          'is_archived': 0,
        });
      } else {
        // 只改分类档案；历史按 ID 联表显示新名称，旧文本列不批量改写。
        await txn.update(
          'categories',
          <String, Object?>{'name': normalizedName},
          where: 'id = ?',
          whereArgs: <Object?>[id],
        );
      }
    });
  }

  /// 停用或恢复分类；不删除分类、历史账目或分类预算。
  static Future<void> setCategoryArchived(int id, bool archived) {
    _validateId(id, '分类');
    return _inTransaction<void>('更新分类状态', (Transaction txn) async {
      final int changed = await txn.update(
        'categories',
        <String, Object?>{'is_archived': archived ? 1 : 0},
        where: 'id = ?',
        whereArgs: <Object?>[id],
      );
      if (changed != 1) throw const _LedgerRepositoryException('分类不存在，请刷新后重试。');
    });
  }

  /// 仅删除无流水、无任何月份分类预算引用的分类，不迁移或清除历史数据。
  /// 模板引用按已确认规则不阻止删除；保留模板及失效 ID，使用/编辑必须重新选择。
  static Future<void> deleteCategory(int id) {
    _validateId(id, '分类');
    return _inTransaction<void>('删除分类', (Transaction txn) async {
      await _requireCategory(txn, id);
      // 页面快照只用于提前说明；同一写事务复核全部引用，避免确认期间新增关联。
      final List<Map<String, Object?>> entries = await txn.query(
        'entries',
        columns: <String>['id'],
        where: 'category_id = ?',
        whereArgs: <Object?>[id],
        limit: 1,
      );
      final List<Map<String, Object?>> budgets = await txn.query(
        'category_budgets',
        columns: <String>['month'],
        where: 'category_id = ?',
        whereArgs: <Object?>[id],
        limit: 1,
      );
      if (entries.isNotEmpty || budgets.isNotEmpty) {
        // 分类还被流水或预算引用时直接删会留下孤儿关联，提示改用「停用」保留历史。
        throw const _LedgerRepositoryException(
          '该分类仍有关联流水或分类预算，不能删除。请使用“停用”保留历史。',
        );
      }
      // 流水/预算的外键限制仍作第二道保护；模板分类是普通 ID 列，
      // 用户已确认仅删分类档案并保留失效模板，不级联删模板或自动换分类。
      final int changed = await txn.delete(
        'categories',
        where: 'id = ?',
        whereArgs: <Object?>[id],
      );
      if (changed != 1) {
        // 影响行数不为 1 说明分类已被别处删掉，不把这次删除误报成成功。
        throw const _LedgerRepositoryException('分类不存在，请刷新后重试。');
      }
    });
  }
  // #endregion

  // #region 账户管理
  /// 手动创建/编辑账户；期初余额允许负/零，修改不伪造收入或支出流水。
  static Future<void> saveAccount({
    int? id,
    required String name,
    required int openingBalanceCents,
  }) {
    if (id != null) _validateId(id, '账户');
    final String normalizedName = _normalizedName(name, '账户');
    _validateCents(openingBalanceCents, '期初余额', allowNegative: true);
    return _inTransaction<void>('保存账户', (Transaction txn) async {
      if (id != null) await _requireAccount(txn, id);
      final List<Map<String, Object?>> duplicates = await txn.query(
        'accounts',
        columns: <String>['id'],
        where: id == null ? 'name = ?' : 'name = ? AND id <> ?',
        whereArgs: <Object?>[normalizedName, ?id],
        limit: 1,
      );
      if (duplicates.isNotEmpty) {
        // 账户重名会在转账与账目里造成歧义，写入前先拒绝。
        throw const _LedgerRepositoryException('已有同名账户，请换一个名称。');
      }
      final Map<String, Object?> values = <String, Object?>{
        'name': normalizedName,
        'opening_balance_cents': openingBalanceCents,
      };
      if (id == null) {
        await txn.insert('accounts', <String, Object?>{
          ...values,
          'is_archived': 0,
          'created_at': DateTime.now().millisecondsSinceEpoch,
        });
      } else {
        // 不改停用状态和创建时间；改名后流水与转账自动联表显示当前账户名。
        await txn.update(
          'accounts',
          values,
          where: 'id = ?',
          whereArgs: <Object?>[id],
        );
      }
    });
  }

  /// 停用或恢复账户；既有流水及转账仍参与完整余额，不做清账或删除。
  static Future<void> setAccountArchived(int id, bool archived) {
    _validateId(id, '账户');
    return _inTransaction<void>('更新账户状态', (Transaction txn) async {
      final int changed = await txn.update(
        'accounts',
        <String, Object?>{'is_archived': archived ? 1 : 0},
        where: 'id = ?',
        whereArgs: <Object?>[id],
      );
      if (changed != 1) throw const _LedgerRepositoryException('账户不存在，请刷新后重试。');
    });
  }
  // #endregion

  // #region 独立转账
  /// 新建或编辑转账；两端必须不同，编辑时可保持原端的停用账户关联。
  static Future<void> saveTransfer({
    int? id,
    required int fromAccountId,
    required int toAccountId,
    required int amountCents,
    required String note,
    required String dateKey,
    LedgerAttachmentChanges? attachments,
  }) {
    // 编辑必须有合法稳定主键，不能以截图关联绕过原转账身份校验。
    if (id != null) _validateId(id, '转账');
    _validateId(fromAccountId, '转出账户');
    _validateId(toAccountId, '转入账户');
    // 两端相同不构成转账，也不为无意义记录登记附件。
    if (fromAccountId == toAccountId) {
      // 自己转给自己不改变任何余额，只会产生一笔无意义记录。
      throw const _LedgerRepositoryException('转出和转入账户不能相同。');
    }
    _validateCents(amountCents, '转账金额');
    _validateDate(dateKey);
    return _inTransaction<void>('保存转账', (Transaction txn) async {
      // 编辑时重读原转账，用于判断两端的账户关联能否保持不变。
      final Map<String, Object?>? original = id == null
          ? null
          : await _requireRow(txn, 'transfers', id, '转账');
      final LedgerAccount from = await _requireAccount(txn, fromAccountId);
      final LedgerAccount to = await _requireAccount(txn, toAccountId);
      // 两端都要过停用检查：新建只能用启用账户，编辑可保持原有停用关联。
      _checkAccountSelection(
        from,
        originalAccountId: original?['from_account_id'] as int?,
      );
      _checkAccountSelection(
        to,
        originalAccountId: original?['to_account_id'] as int?,
      );
      final Map<String, Object?> values = <String, Object?>{
        'from_account_id': fromAccountId,
        'to_account_id': toAccountId,
        'amount_cents': amountCents,
        'note': note,
        'date': dateKey,
      };
      // 没有 id 是新建，有 id 是整行更新（含改两端账户与金额）。
      int savedId;
      // 新建获取真实主键再登记图片，编辑沿用原身份不重建转账。
      if (id == null) {
        savedId = await txn.insert('transfers', <String, Object?>{
          ...values,
          'created_at': DateTime.now().millisecondsSinceEpoch,
        });
      } else {
        // 编辑保留原转账身份，截图不得重绑到另一笔流水。
        savedId = id;
        await txn.update(
          'transfers',
          values,
          where: 'id = ?',
          whereArgs: <Object?>[id],
        );
      }
      // 转账截图也参与同一原子事务，失败不改变两端余额构成。
      if (attachments != null)
        await LedgerAttachmentRepository.replace(
          txn,
          attachments,
          transferId: savedId,
        );
      // 不检查余额充足，也不写 entries/budgets；余额由快照中的纯函数计算。
    });
  }

  /// 删除转账只影响账户转入/转出构成，收支与预算表完全不动。
  static Future<void> deleteTransfer(int id) {
    _validateId(id, '转账');
    return _inTransaction<void>('删除转账', (Transaction txn) async {
      final int changed = await txn.delete(
        'transfers',
        where: 'id = ?',
        whereArgs: <Object?>[id],
      );
      if (changed != 1) throw const _LedgerRepositoryException('转账不存在，请刷新后重试。');
    });
  }
  // #endregion

  // #region 独立总月/分类月预算
  /// 设置某月总预算，沿用既有正上限规则；不隐式修改任何分类预算。
  static Future<void> setBudget(String month, int limitCents) {
    _validateMonth(month);
    _validateCents(limitCents, '预算上限');
    return _inTransaction<void>('保存月预算', (Transaction txn) async {
      await txn.insert('budgets', <String, Object?>{
        'month': month,
        'limit_cents': limitCents,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    });
  }

  /// 读取指定月总预算，未设置返回 null，不自动继承上月。
  static Future<int?> getBudget(String month) {
    _validateMonth(month);
    return _withDatabase<int?>('读取月预算', (Database database) async {
      final List<Map<String, Object?>> rows = await database.query(
        'budgets',
        where: 'month = ?',
        whereArgs: <Object?>[month],
        limit: 1,
      );
      return rows.isEmpty ? null : rows.first['limit_cents'] as int;
    });
  }

  /// 清除总月预算；分类预算独立保留，未设置的月份也可安全清除。
  static Future<void> clearBudget(String month) {
    _validateMonth(month);
    return _inTransaction<void>('清除月预算', (Transaction txn) async {
      await txn.delete(
        'budgets',
        where: 'month = ?',
        whereArgs: <Object?>[month],
      );
    });
  }

  /// 设置支出分类的月预算；停用分类既有预算仍可编辑，收支类型必须正确。
  static Future<void> setCategoryBudget(
    String month,
    int categoryId,
    int limitCents,
  ) {
    _validateMonth(month);
    _validateId(categoryId, '分类');
    _validateCents(limitCents, '分类预算上限');
    return _inTransaction<void>('保存分类预算', (Transaction txn) async {
      final LedgerCategory category = await _requireCategory(txn, categoryId);
      _checkExpenseCategory(category);
      await txn.insert('category_budgets', <String, Object?>{
        'month': month,
        'category_id': categoryId,
        'limit_cents': limitCents,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    });
  }

  /// 只清除该月该分类预算，既不删除分类，也不改变总月预算。
  static Future<void> clearCategoryBudget(String month, int categoryId) {
    _validateMonth(month);
    _validateId(categoryId, '分类');
    return _inTransaction<void>('清除分类预算', (Transaction txn) async {
      final LedgerCategory category = await _requireCategory(txn, categoryId);
      _checkExpenseCategory(category);
      await txn.delete(
        'category_budgets',
        where: 'month = ? AND category_id = ?',
        whereArgs: <Object?>[month, categoryId],
      );
    });
  }

  /// 手动把来源月的完整预算覆盖到目标；调用前由界面确认覆盖。
  /// 来源总/分类预算都空时拒绝且不改目标，避免一次误操作清掉现有预算。
  static Future<void> copyBudgets({
    required String fromMonth,
    required String toMonth,
  }) {
    _validateMonth(fromMonth);
    _validateMonth(toMonth);
    return _inTransaction<void>('复制月预算', (Transaction txn) async {
      // 先在同一事务中读完来源，再动目标；来源和目标相同也保持原预算。
      final List<Map<String, Object?>> sourceTotal = await txn.query(
        'budgets',
        where: 'month = ?',
        whereArgs: <Object?>[fromMonth],
      );
      final List<Map<String, Object?>> sourceCategories = await txn.query(
        'category_budgets',
        where: 'month = ?',
        whereArgs: <Object?>[fromMonth],
      );
      if (sourceTotal.isEmpty && sourceCategories.isEmpty) {
        // 来源月份没有预算内容：复制等于把目标预算清空，直接拒绝而不是静默覆盖。
        throw const _LedgerRepositoryException('来源月份没有任何预算，未复制，目标预算保持不变。');
      }
      await txn.delete(
        'budgets',
        where: 'month = ?',
        whereArgs: <Object?>[toMonth],
      );
      await txn.delete(
        'category_budgets',
        where: 'month = ?',
        whereArgs: <Object?>[toMonth],
      );
      for (final Map<String, Object?> row in sourceTotal) {
        await txn.insert('budgets', <String, Object?>{
          'month': toMonth,
          'limit_cents': row['limit_cents'],
        });
      }
      for (final Map<String, Object?> row in sourceCategories) {
        // 保留分类 ID 及停用分类预算，不按当前启用清单删减来源。
        await txn.insert('category_budgets', <String, Object?>{
          'month': toMonth,
          'category_id': row['category_id'],
          'limit_cents': row['limit_cents'],
        });
      }
    });
  }
  // #endregion

  // #region 私有事务与关联读取
  // 把底层插件/存储异常翻译成可展示的中文，不把 SQL 或平台路径直接抛给界面。
  static Future<T> _withDatabase<T>(
    String action,
    Future<T> Function(Database database) work,
  ) async {
    // 统一错误边界：业务校验异常原样上抛（文案已面向用户），
    // 数据库/平台细节转成中文提示，不把 SQL 或路径泄露给界面。
    try {
      final Database database = await LedgerDatabase.instance();
      return await work(database);
    } on _LedgerRepositoryException {
      rethrow;
    } catch (_) {
      throw _LedgerRepositoryException('$action失败，请稍后重试。');
    }
  }

  // 在 callback 返回前检查最终全量状态；失败由 sqflite 回滚，绝不能提交后才发现绕回。
  static Future<T> _inTransaction<T>(
    String action,
    Future<T> Function(Transaction txn) work,
  ) => _withDatabase<T>(action, (Database database) {
    return database.transaction<T>((Transaction txn) async {
      final T result = await work(txn);
      // loadSnapshot 已读出同一事务的快照，可直接复用；写操作则读包含本次修改的状态。
      final LedgerSnapshot snapshot = result is LedgerSnapshot
          ? result
          : await _readSnapshot(txn, aggregateOnly: true);
      _validateSnapshotAmounts(snapshot);
      return result;
    });
  });

  // 明细按需取日期窗；全历史统计在SQL端合并，写入校验无需搬运全部备注与逐笔记录。
  static Future<LedgerSnapshot> _readSnapshot(
    DatabaseExecutor database, {
    String? from,
    String? to,
    bool aggregateOnly = false,
    int? bookId,
  }) async {
    // 报表聚合按账本过滤时需要绑定账本 ID，参数顺序与 SQL 内出现顺序一致。
    final List<Object?> reportArguments = <Object?>[if (bookId != null) bookId];
    final reports = (await database.rawQuery('''
      SELECT MIN(e.id) AS id, e.type, SUM(e.amount_cents) AS amount_cents,
        COUNT(*) AS aggregate_count, e.category_id, e.account_id, MIN(e.refund_of_id) AS refund_of_id,
        COALESCE(c.name,e.category) AS category_name, a.name AS account_name,
        '' AS note, substr(e.date,1,7) || '-01' AS date, 0 AS created_at, MIN(e.book_id) AS book_id
      FROM ledger_effective_entries e LEFT JOIN categories c ON c.id=e.category_id LEFT JOIN accounts a ON a.id=e.account_id
      WHERE COALESCE(e.exclude_stats,0)=0
      ${bookId == null ? '' : 'AND e.book_id = ?'}
      GROUP BY substr(e.date,1,7), e.type, e.category_id, COALESCE(c.name,e.category), e.account_id, (e.refund_of_id IS NOT NULL)
    ''', reportArguments)).map(_entryFromRow).toList();
    // 账户余额专用的全量聚合：包含「不计入统计」的流水，保证真实余额仍按资金流动变化。
    final balanceReports = (await database.rawQuery('''
      SELECT MIN(e.id) AS id, e.type, SUM(e.amount_cents) AS amount_cents,
        COUNT(*) AS aggregate_count, e.category_id, e.account_id, MIN(e.refund_of_id) AS refund_of_id,
        COALESCE(c.name,e.category) AS category_name, a.name AS account_name,
        '' AS note, substr(e.date,1,7) || '-01' AS date, 0 AS created_at, MIN(e.book_id) AS book_id
      FROM ledger_effective_entries e LEFT JOIN categories c ON c.id=e.category_id LEFT JOIN accounts a ON a.id=e.account_id
      GROUP BY substr(e.date,1,7), e.type, e.category_id, COALESCE(c.name,e.category), e.account_id, (e.refund_of_id IS NOT NULL)
    ''')).map(_entryFromRow).toList();
    final balanceTransfers = (await database.rawQuery('''
      SELECT MIN(t.id) AS id, t.from_account_id, t.to_account_id, SUM(t.amount_cents) AS amount_cents,
        f.name AS from_account_name, a.name AS to_account_name, '' AS note, '0001-01-01' AS date, 0 AS created_at
      FROM transfers t LEFT JOIN accounts f ON f.id=t.from_account_id LEFT JOIN accounts a ON a.id=t.to_account_id
      GROUP BY t.from_account_id,t.to_account_id
    ''')).map(_transferFromRow).toList();
    final conditions = <String>[
      // 开始日期存在才添加绑定条件，不拼接用户输入进SQL。
      if (from != null) 'date >= ?',
      // 结束日期独立生成条件，支持完整日期窗口。
      if (to != null) 'date <= ?',
      // 账本条件只在指定账本时生效；全部账本时不加条件。
      if (bookId != null) 'book_id = ?',
    ];
    final arguments = <Object?>[
      // 参数顺序对应上方条件，避免始末日期颠倒。
      if (from != null) from, if (to != null) to,
      // 账本参数同样只经绑定传入，不拼进 SQL 文本。
      if (bookId != null) bookId,
    ];
    final String? where = conditions.isEmpty ? null : conditions.join(' AND ');
    final List<EntryRecord> entries = aggregateOnly
        ? reports
        : await _queryEntries(database, where: where, arguments: arguments);
    final List<TransferRecord> transfers = aggregateOnly
        ? balanceTransfers
        : await _queryTransfers(database, where: where, arguments: arguments);
    // 流水、转账可能很多，仍各自返回；分类/账户/模板/预算在同一事务里批量读取。
    // 既减少平台往返，也不把大段流水、转账强塞在单次应答中。模板失效 ID 原样保留。
    final Batch catalog = database.batch()
      ..query('entry_templates', orderBy: 'id DESC')
      ..query('ledger_books', orderBy: 'is_archived ASC, id ASC')
      ..query('categories', orderBy: 'type ASC, is_archived ASC, id ASC')
      ..query('accounts', orderBy: 'is_archived ASC, id ASC')
      ..query('budgets', orderBy: 'month ASC')
      ..rawQuery('''
        SELECT b.month, b.category_id, b.limit_cents, c.name AS category_name
        FROM category_budgets AS b
        LEFT JOIN categories AS c ON c.id = b.category_id
        ORDER BY b.month ASC, b.category_id ASC
      ''');
    final List<Object?> data = await catalog.apply();
    // 一次批量查询 6 个结果集，按加入 batch 的顺序取回：
    // 模板、账本、分类、账户、月预算、分类预算（带 LEFT JOIN 取分类名）。
    final templateRows = sqliteBatchRows(data, 0);
    final bookRows = sqliteBatchRows(data, 1);
    final categoryRows = sqliteBatchRows(data, 2);
    final accountRows = sqliteBatchRows(data, 3);
    final budgetRows = sqliteBatchRows(data, 4);
    final categoryBudgetRows = sqliteBatchRows(data, 5);
    final Map<String, List<CategoryBudget>> categoryBudgets =
        <String, List<CategoryBudget>>{};
    // 分类预算按月份分组：同一个月可能有多条分类预算。
    // LEFT JOIN 没匹配到分类时名称回落为「分类不存在」，但不丢这条预算。
    for (final Map<String, Object?> row in categoryBudgetRows) {
      categoryBudgets
          .putIfAbsent(row['month'] as String, () => <CategoryBudget>[])
          .add(
            CategoryBudget(
              categoryId: row['category_id'] as int,
              categoryName: (row['category_name'] as String?) ?? '分类不存在',
              limitCents: row['limit_cents'] as int,
            ),
          );
    }
    // 把五个结果集装配成一份不可变快照；排序已在 SQL 里定好，这里不再重排。
    return LedgerSnapshot(
      entries: entries,
      transfers: transfers,
      reportEntries: reports,
      balanceEntries: balanceReports,
      balanceTransfers: balanceTransfers,
      templates: templateRows.map(_templateFromRow).toList(),
      books: bookRows.map(LedgerBook.fromMap).toList(),
      categories: categoryRows.map(_categoryFromRow).toList(),
      accounts: accountRows.map(_accountFromRow).toList(),
      monthBudgets: <String, int>{
        // 月预算按月份身份聚合，不能受主页明细窗口裁剪。
        for (final Map<String, Object?> row in budgetRows)
          (row['month'] as String): row['limit_cents'] as int,
      },
      categoryBudgets: categoryBudgets,
    );
  }

  // 全收入/支出、分类合计与账户各组成/期初合计/总余额都必须在 64 位技术范围内。
  static void _validateSnapshotAmounts(LedgerSnapshot snapshot) {
    // 与写入边界一致的正金额保证任意自然月/年度子集不会大于已检查的全量收支。
    for (final EntryRecord entry in snapshot.reportEntries) {
      _validateType(entry.type);
      // 真实账目仍为正金额；仅关联退款的只读投影允许负支出。
      _validateCents(entry.amountCents, '账目金额', allowNegative: entry.isRefund);
      _validateDate(entry.date);
    }
    // 模板只检查自身字段，不汇总金额，也不因关联停用/删除而阻断整个账本读取。
    for (final LedgerTemplate template in snapshot.templates) {
      _validateType(template.type);
      _validateId(template.categoryId, '模板分类');
      // 模板有账户才校验身份，空账户仍表示未指定。
      if (template.accountId != null) _validateId(template.accountId!, '模板账户');
      // 模板金额可空；有金额时必须符合正常记账范围。
      if (template.amountCents != null) {
        _validateCents(template.amountCents!, '模板金额');
      }
    }
    // 转账汇总也经过金额和日期边界，旧异常不能留到界面才崩溃。
    for (final TransferRecord transfer in snapshot.balanceTransfers) {
      _validateCents(transfer.amountCents, '转账金额');
      _validateDate(transfer.date);
    }
    // 期初可负但不能溢出，避免账户余额运算失真。
    for (final LedgerAccount account in snapshot.accounts) {
      _validateCents(account.openingBalanceCents, '期初余额', allowNegative: true);
    }
    // 所有金额派生结果在仓库返回前校验，事务失败则整批撤销。
    try {
      summarizeEntries(snapshot.reportEntries);
      categoryTotals(snapshot.reportEntries, type: 0);
      categoryTotals(snapshot.reportEntries, type: 1);
      categoryTotalsById(snapshot.reportEntries, type: 0);
      categoryTotalsById(snapshot.reportEntries, type: 1);
      // 账户纯函数返回前已检查每项组成、每个最终余额、期初总额及全转账/账户余额。
      accountBalances(snapshot);
      // 旧总预算表未加正值约束，保留原值；差额若无法表示，也必须在加载内报错。
      final Map<String, List<EntryRecord>> expensesByMonth =
          <String, List<EntryRecord>>{};
      // 按月份收集支出汇总，用于逐月校验预算差额范围。
      for (final EntryRecord entry in snapshot.reportEntries) {
        // 预算只消耗支出，不把收入或转账计入已用。
        if (entry.type == 0) {
          expensesByMonth
              .putIfAbsent(monthKeyOfDate(entry.date), () => <EntryRecord>[])
              .add(entry);
        }
      }
      // 每个月预算独立计算，不能只检查当前打开月份。
      for (final MapEntry<String, int> budget
          in snapshot.monthBudgets.entries) {
        _validateMonth(budget.key);
        final int used = summarizeEntries(
          expensesByMonth[budget.key] ?? const <EntryRecord>[],
        ).expenseCents;
        computeBudget(limitCents: budget.value, usedCents: used);
      }
      // 分类预算按原月份和分类身份校验，不受当前名称影响。
      for (final MapEntry<String, List<CategoryBudget>> month
          in snapshot.categoryBudgets.entries) {
        _validateMonth(month.key);
        final Map<int, int> usedByCategory = categoryTotalsById(
          expensesByMonth[month.key] ?? const <EntryRecord>[],
          type: 0,
        );
        // 逐个限额核对剩余值，防止单项减法溢出被总预算掩盖。
        for (final CategoryBudget budget in month.value) {
          computeBudget(
            limitCents: budget.limitCents,
            usedCents: usedByCategory[budget.categoryId] ?? 0,
          );
        }
      }
    } // 纯金额规则异常转换为仓库中文错误，调用方无需理解聚合实现。
    on Exception catch (error) {
      // domain 的金额异常已经是中文，保留具体哪个合计超范围供用户调整数据。
      throw _LedgerRepositoryException(error.toString());
    }
  }

  /// 左联表保留历史，附件仅取索引计数，不加载BLOB参与报表或流水分页。
  static Future<List<EntryRecord>> _queryEntries(
    DatabaseExecutor database, {
    String? where,
    List<Object?> arguments = const <Object?>[],
    bool ascending = false,
  }) async {
    final String order = ascending ? 'ASC' : 'DESC';
    final List<Map<String, Object?>> rows = await database.rawQuery('''
      SELECT e.*, COALESCE(c.name, e.category) AS category_name,
              a.name AS account_name,
               (SELECT COUNT(*) FROM ledger_attachments p WHERE p.entry_id=e.id AND e.refund_of_id IS NULL) AS attachment_count
      FROM ledger_effective_entries AS e
      LEFT JOIN categories AS c ON c.id = e.category_id
      LEFT JOIN accounts AS a ON a.id = e.account_id
      ${where == null ? '' : 'WHERE $where'}
      ORDER BY e.date $order, e.id $order
    ''', arguments);
    final List<EntryRecord> records = rows.map(_entryFromRow).toList();
    // 没有明细（例如纯汇总查询）时无需读取标签表。
    if (records.isEmpty) return records;
    final List<Map<String, Object?>> tagRows = await database.rawQuery(
      'SELECT entry_id, tag FROM entry_tags ORDER BY tag ASC',
    );
    final Map<int, List<String>> tagsByEntry = <int, List<String>>{};
    // 按流水主键归集标签；标签表很小，一次读取避免 IN 参数上限。
    for (final Map<String, Object?> row in tagRows) {
      (tagsByEntry[row['entry_id'] as int] ??= <String>[]).add(row['tag'] as String);
    }
    // 给真实流水装配标签；退款投影（负 id）和汇总行保持空标签。
    return records
        .map(
          (EntryRecord record) => record.id > 0 && tagsByEntry.containsKey(record.id)
              ? record.withTags(tagsByEntry[record.id]!)
              : record,
        )
        .toList();
  }

  /// 转账两端名称和截图计数一并读取，原图不进入日期窗快照。
  static Future<List<TransferRecord>> _queryTransfers(
    DatabaseExecutor database, {
    String? where,
    List<Object?> arguments = const <Object?>[],
  }) async {
    final List<Map<String, Object?>> rows = await database.rawQuery('''
      SELECT t.*, f.name AS from_account_name, a.name AS to_account_name,
             (SELECT COUNT(*) FROM ledger_attachments p WHERE p.transfer_id=t.id) AS attachment_count
      FROM transfers AS t
      LEFT JOIN accounts AS f ON f.id = t.from_account_id
      LEFT JOIN accounts AS a ON a.id = t.to_account_id
      ${where == null ? '' : 'WHERE $where'}
      ORDER BY t.date DESC, t.id DESC
    ''', arguments);
    return rows.map(_transferFromRow).toList();
  }

  // 所有表名来自私有固定调用，用户值只经参数绑定，避免 SQL 拼接输入。
  static Future<Map<String, Object?>> _requireRow(
    DatabaseExecutor database,
    String table,
    int id,
    String label,
  ) async {
    final List<Map<String, Object?>> rows = await database.query(
      table,
      where: 'id = ?',
      whereArgs: <Object?>[id],
      limit: 1,
    );
    if (rows.isEmpty) throw _LedgerRepositoryException('$label不存在，请刷新后重试。');
    return rows.first;
  }

  // 在写入事务内查档案，不能用可能已过期的界面快照决定是否允许关联。
  static Future<LedgerCategory> _requireCategory(
    DatabaseExecutor database,
    int id,
  ) async =>
      _categoryFromRow(await _requireRow(database, 'categories', id, '分类'));

  // 账户同样以当前事务中的停用状态为准，历史是否保持由调用方提供原 ID。
  static Future<LedgerAccount> _requireAccount(
    DatabaseExecutor database,
    int id,
  ) async => _accountFromRow(await _requireRow(database, 'accounts', id, '账户'));

  // 账本必须真实存在；停用账本仍可读取历史，但新建流水会拒绝。
  static Future<LedgerBook> _requireBook(
    DatabaseExecutor database,
    int id,
  ) async => LedgerBook.fromMap(
    await _requireRow(database, 'ledger_books', id, '账本'),
  );
  // #endregion

  // #region 账本管理
  /// 读取全部账本（含停用），供界面切换与维护。
  static Future<List<LedgerBook>> listBooks() =>
      _withDatabase<List<LedgerBook>>(
        '读取账本列表',
        (Database database) async => (await database.query(
          'ledger_books',
          orderBy: 'is_archived ASC, id ASC',
        )).map(LedgerBook.fromMap).toList(growable: false),
      );

  /// 新建账本；名称为空或与现有账本重名时拒绝，避免同名分组造成混淆。
  static Future<void> createBook(String name) {
    final String clean = name.trim();
    // 名称为空或过长时直接拒绝，不写空账本。
    if (clean.isEmpty || clean.length > 20) {
      throw const _LedgerRepositoryException('账本名称需为 1～20 个字符。');
    }
    return _inTransaction<void>('新建账本', (Transaction txn) async {
      final List<Map<String, Object?>> same = await txn.query(
        'ledger_books',
        where: 'name = ?',
        whereArgs: <Object?>[clean],
        limit: 1,
      );
      // 同名账本已存在时拒绝新建，名字是用户识别账本的主要依据。
      if (same.isNotEmpty) {
        throw const _LedgerRepositoryException('已存在同名账本，请换一个名称。');
      }
      final int now = DateTime.now().millisecondsSinceEpoch;
      await txn.insert('ledger_books', <String, Object?>{
        'name': clean,
        'is_archived': 0,
        'created_at': now,
        'updated_at': now,
      });
    });
  }

  /// 重命名账本；新名与其它账本冲突时拒绝。
  static Future<void> renameBook(int id, String name) {
    _validateId(id, '账本');
    final String clean = name.trim();
    // 名称为空或过长时拒绝改名，保持原名称可用。
    if (clean.isEmpty || clean.length > 20) {
      throw const _LedgerRepositoryException('账本名称需为 1～20 个字符。');
    }
    return _inTransaction<void>('重命名账本', (Transaction txn) async {
      await _requireBook(txn, id);
      final List<Map<String, Object?>> same = await txn.query(
        'ledger_books',
        where: 'name = ? AND id <> ?',
        whereArgs: <Object?>[clean, id],
        limit: 1,
      );
      // 同名账本已存在时拒绝改名，避免两个分组同名。
      if (same.isNotEmpty) {
        throw const _LedgerRepositoryException('已存在同名账本，请换一个名称。');
      }
      await txn.update(
        'ledger_books',
        <String, Object?>{
          'name': clean,
          'updated_at': DateTime.now().millisecondsSinceEpoch,
        },
        where: 'id = ?',
        whereArgs: <Object?>[id],
      );
    });
  }

  /// 删除账本：该账本下没有流水时才允许删除，避免历史记录失去归属。
  static Future<void> deleteBook(int id) {
    _validateId(id, '账本');
    return _inTransaction<void>('删除账本', (Transaction txn) async {
      await _requireBook(txn, id);
      // 默认账本不可删除：旧流水都归它，删掉会让历史流水失去归属。
      if (id == 1) {
        throw const _LedgerRepositoryException('默认账本不能删除。');
      }
      final int used = Sqflite.firstIntValue(
            await txn.rawQuery(
              'SELECT COUNT(*) FROM entries WHERE book_id = ?',
              <Object?>[id],
            ),
          ) ??
          0;
      // 账本下还有流水时拒绝删除，让用户先改归属或保留历史。
      if (used > 0) {
        throw _LedgerRepositoryException(
          '该账本下还有 $used 笔流水，请先把这些流水改到别的账本再删除。',
        );
      }
      await txn.delete(
        'ledger_books',
        where: 'id = ?',
        whereArgs: <Object?>[id],
      );
    });
  }

  /// 把某账本下的全部流水改到目标账本；用于删除前先迁移历史。
  static Future<void> moveEntriesToBook(int fromBookId, int toBookId) {
    _validateId(fromBookId, '账本');
    _validateId(toBookId, '账本');
    return _inTransaction<void>('迁移账本流水', (Transaction txn) async {
      await _requireBook(txn, fromBookId);
      await _requireBook(txn, toBookId);
      // 同账本之间迁移没有意义，直接拒绝以免空转。
      if (fromBookId == toBookId) {
        throw const _LedgerRepositoryException('源账本与目标账本相同。');
      }
      await txn.update(
        'entries',
        <String, Object?>{'book_id': toBookId},
        where: 'book_id = ?',
        whereArgs: <Object?>[fromBookId],
      );
    });
  }
  // #endregion

  // #region 固定收支规则与待确认
  /// 读取全部固定规则（含归档），界面据此生成待确认并管理规则。
  static Future<List<RecurringRule>> listRecurringRules() =>
      _withDatabase<List<RecurringRule>>(
        '读取固定收支规则',
        (Database database) async => (await database.query(
          'recurring_rules',
          orderBy: 'id DESC',
        )).map(_ruleFromRow).toList(growable: false),
      );

  /// 新增或编辑固定规则；分类/账户在事务内复核，停用项不能新选。
  static Future<void> saveRecurringRule({
    int? id,
    required String title,
    required int type,
    required int amountCents,
    required int categoryId,
    int? accountId,
    required String note,
    required int dayOfMonth,
  }) {
    final String name = _normalizedName(title, '固定收支名称');
    _validateType(type);
    _validateCents(amountCents, '固定金额');
    _validateId(categoryId, '分类');
    if (accountId != null) _validateId(accountId, '账户');
    // 日期限定 1～31，短月生成时由纯规则落到当月最后一天。
    if (dayOfMonth < 1 || dayOfMonth > 31) {
      throw const _LedgerRepositoryException('每月日期需在 1～31 之间。');
    }
    return _inTransaction<void>('保存固定收支规则', (Transaction txn) async {
      final LedgerCategory category = await _requireCategory(txn, categoryId);
      _checkCategorySelection(category, type: type);
      final LedgerAccount? account = accountId == null
          ? null
          : await _requireAccount(txn, accountId);
      _checkAccountSelection(account);
      final Map<String, Object?> values = <String, Object?>{
        'title': name,
        'type': type,
        'amount_cents': amountCents,
        'category_id': categoryId,
        'account_id': accountId,
        'note': note.trim(),
        'day_of_month': dayOfMonth,
      };
      // 编辑时先确认规则仍存在，不把过期界面上的删除规则重新插回。
      if (id == null) {
        await txn.insert('recurring_rules', values);
      } else {
        _validateId(id, '固定规则');
        await _requireRow(txn, 'recurring_rules', id, '固定规则');
        await txn.update(
          'recurring_rules',
          values,
          where: 'id = ?',
          whereArgs: <Object?>[id],
        );
      }
    });
  }

  /// 归档只停止生成新待确认项，已生成记录不受影响。
  static Future<void> setRecurringRuleArchived(int id, bool archived) {
    _validateId(id, '固定规则');
    return _inTransaction<void>('更新固定规则状态', (Transaction txn) async {
      await _requireRow(txn, 'recurring_rules', id, '固定规则');
      await txn.update(
        'recurring_rules',
        <String, Object?>{'is_archived': archived ? 1 : 0},
        where: 'id = ?',
        whereArgs: <Object?>[id],
      );
    });
  }

  /// 删除规则；已生成的待确认项保留，避免用户失去尚未处理的记录。
  static Future<void> deleteRecurringRule(int id) {
    _validateId(id, '固定规则');
    return _inTransaction<void>('删除固定规则', (Transaction txn) async {
      await _requireRow(txn, 'recurring_rules', id, '固定规则');
      await txn.delete(
        'recurring_rules',
        where: 'id = ?',
        whereArgs: <Object?>[id],
      );
    });
  }

  /// 读取指定月待确认事项，按计划日期与身份排序。
  static Future<List<RecurringPending>> listRecurringPending(String month) {
    _validateMonth(month);
    return _withDatabase<List<RecurringPending>>(
      '读取待确认事项',
      (Database database) async => (await database.query(
        'recurring_pending',
        where: 'month = ?',
        whereArgs: <Object?>[month],
        orderBy: 'date ASC, id ASC',
      )).map(_pendingFromRow).toList(growable: false),
    );
  }

  /// 为某月生成待确认项；已生成（含已确认/跳过）不会被重复生成或覆盖。
  static Future<int> generateRecurringPending(String month) {
    _validateMonth(month);
    return _inTransaction<int>('生成固定收支待确认', (Transaction txn) async {
      final List<Map<String, Object?>> rules = await txn.query(
        'recurring_rules',
        where: 'is_archived = 0',
        orderBy: 'id ASC',
      );
      int created = 0;
      // 逐条按真实当月天数落位；唯一键保证再次生成不会覆盖用户修改。
      for (final Map<String, Object?> row in rules) {
        final RecurringRule rule = _ruleFromRow(row);
        final DateTime date = recurringDateForMonth(month, rule.dayOfMonth);
        final String dateKey = '$month-${date.day.toString().padLeft(2, '0')}';
        final int inserted = await txn.insert(
          'recurring_pending',
          <String, Object?>{
            'rule_id': rule.id,
            'month': month,
            'date': dateKey,
            'type': rule.type,
            'amount_cents': rule.amountCents,
            'category_id': rule.categoryId,
            'account_id': rule.accountId,
            'note': rule.note,
            'status': 0,
            'entry_id': null,
          },
          conflictAlgorithm: ConflictAlgorithm.ignore,
        );
        // 只统计本次真正新增的项，不把已存在项误报给用户。
        if (inserted > 0) created++;
      }
      return created;
    });
  }

  // #region 待确认事项处理
  /// 修改待确认项；已确认或跳过项不可再改，避免清单与已入账金额不一致。
  static Future<void> updateRecurringPending({
    required int id,
    required int amountCents,
    required int categoryId,
    int? accountId,
    required String note,
    required String dateKey,
  }) {
    _validateId(id, '待确认事项');
    _validateCents(amountCents, '待确认金额');
    _validateId(categoryId, '分类');
    if (accountId != null) _validateId(accountId, '账户');
    _validateDate(dateKey);
    return _inTransaction<void>('修改待确认事项', (Transaction txn) async {
      final Map<String, Object?> row = await _requireRow(
        txn,
        'recurring_pending',
        id,
        '待确认事项',
      );
      // 已处理项若还能改，会造成清单与已入账金额不一致，直接拒绝修改。
      if ((row['status'] as int) != 0) {
        throw const _LedgerRepositoryException('该事项已处理，不能再次修改。');
      }
      // 日期必须仍在原月份，否则会破坏月度唯一约束和报表口径。
      if (!dateKey.startsWith('${row['month'] as String}-')) {
        throw const _LedgerRepositoryException('日期必须仍在原待确认月份内。');
      }
      final int type = row['type'] as int;
      final LedgerCategory category = await _requireCategory(txn, categoryId);
      _checkCategorySelection(category, type: type);
      final LedgerAccount? account = accountId == null
          ? null
          : await _requireAccount(txn, accountId);
      _checkAccountSelection(account);
      await txn.update(
        'recurring_pending',
        <String, Object?>{
          'amount_cents': amountCents,
          'category_id': categoryId,
          'account_id': accountId,
          'note': note.trim(),
          'date': dateKey,
        },
        where: 'id = ?',
        whereArgs: <Object?>[id],
      );
    });
  }

  /// 确认一项并写入流水；入账与标记已确认在同一事务，失败整体回滚。
  static Future<EntryRecord> confirmRecurringPending(int id) {
    _validateId(id, '待确认事项');
    return _inTransaction<EntryRecord>('确认固定收支', (Transaction txn) async {
      final Map<String, Object?> row = await _requireRow(
        txn,
        'recurring_pending',
        id,
        '待确认事项',
      );
      // 二次核对状态，防止两个入口并发时对同一项重复入账。
      if ((row['status'] as int) != 0) {
        throw const _LedgerRepositoryException('该事项已处理，未重复记账。');
      }
      final int type = row['type'] as int;
      final int amountCents = row['amount_cents'] as int;
      final int categoryId = row['category_id'] as int;
      final int? accountId = row['account_id'] as int?;
      final String note = (row['note'] as String?) ?? '';
      final String dateKey = row['date'] as String;
      _validateEntryInput(
        type: type,
        amountCents: amountCents,
        categoryId: categoryId,
        accountId: accountId,
        dateKey: dateKey,
      );
      final LedgerCategory category = await _requireCategory(txn, categoryId);
      _checkCategorySelection(category, type: type);
      final LedgerAccount? account = accountId == null
          ? null
          : await _requireAccount(txn, accountId);
      _checkAccountSelection(account);
      final int createdAt = DateTime.now().millisecondsSinceEpoch;
      // 与手动记账共用 entries 字段，确认后才进入流水与报表。
      final int entryId = await txn.insert('entries', <String, Object?>{
        ..._entryValues(
          type: type,
          amountCents: amountCents,
          category: category,
          accountId: accountId,
          note: note,
          dateKey: dateKey,
        ),
        'created_at': createdAt,
      });
      await txn.update(
        'recurring_pending',
        <String, Object?>{'status': 1, 'entry_id': entryId},
        where: 'id = ?',
        whereArgs: <Object?>[id],
      );
      return EntryRecord(
        id: entryId,
        type: type,
        amountCents: amountCents,
        category: category.name,
        categoryId: categoryId,
        accountId: accountId,
        accountName: account?.name,
        note: note,
        date: dateKey,
        createdAt: createdAt,
      );
    });
  }

  /// 跳过一项；只改待确认状态，不生成任何流水或报表金额。
  static Future<void> skipRecurringPending(int id) {
    _validateId(id, '待确认事项');
    return _inTransaction<void>('跳过待确认事项', (Transaction txn) async {
      final Map<String, Object?> row = await _requireRow(
        txn,
        'recurring_pending',
        id,
        '待确认事项',
      );
      // 已跳过项重复跳过没有意义，也可能遮盖用户后续确认的意图。
      if ((row['status'] as int) != 0) {
        throw const _LedgerRepositoryException('该事项已处理，无需再次跳过。');
      }
      await txn.update(
        'recurring_pending',
        <String, Object?>{'status': 2, 'entry_id': null},
        where: 'id = ?',
        whereArgs: <Object?>[id],
      );
    });
  }
  // #endregion

  // 规则行保留归档状态与全部默认值，界面据此编辑并展示。
  static RecurringRule _ruleFromRow(Map<String, Object?> row) => RecurringRule(
    id: row['id'] as int,
    title: row['title'] as String,
    type: row['type'] as int,
    amountCents: row['amount_cents'] as int,
    categoryId: row['category_id'] as int,
    accountId: row['account_id'] as int?,
    note: (row['note'] as String?) ?? '',
    dayOfMonth: row['day_of_month'] as int,
    isArchived: row['is_archived'] == 1,
  );

  // 待确认行与流水身份分离，entry_id 仅用于已确认后防重复入账。
  static RecurringPending _pendingFromRow(Map<String, Object?> row) =>
      RecurringPending(
        id: row['id'] as int,
        ruleId: row['rule_id'] as int,
        month: row['month'] as String,
        date: row['date'] as String,
        type: row['type'] as int,
        amountCents: row['amount_cents'] as int,
        categoryId: row['category_id'] as int,
        accountId: row['account_id'] as int?,
        note: (row['note'] as String?) ?? '',
        status: row['status'] as int,
        entryId: row['entry_id'] as int?,
      );

  // #endregion

  // 沿用收入/支出正金额及规范日期规则；可空账户与负期初余额不是非法值。
  // #region 私有值校验
  static void _validateEntryInput({
    required int type,
    required int amountCents,
    required int categoryId,
    int? accountId,
    required String dateKey,
  }) {
    _validateType(type);
    _validateCents(amountCents, '账目金额');
    _validateId(categoryId, '分类');
    if (accountId != null) _validateId(accountId, '账户');
    _validateDate(dateKey);
  }

  // 转账另有入口，不能伪装成 type=2 的普通账目进入收支统计。
  static void _validateType(int type) {
    if (type != 0 && type != 1) {
      throw const _LedgerRepositoryException('收支类型无效，请选择收入或支出。');
    }
  }

  // ID 只用于已有档案/记录，不接收零或负数作为特殊账户、分类。
  static void _validateId(int id, String label) {
    if (id <= 0) throw _LedgerRepositoryException('$label标识无效，请刷新后重试。');
  }

  // 上限是 SQLite INTEGER 的技术范围，不引入用户未决定的业务金额上限。
  static void _validateCents(
    int cents,
    String label, {
    bool allowNegative = false,
  }) {
    if (!allowNegative && cents <= 0) {
      // 金额必须为正：零或负数在这种场景没有意义（转账/预算/余额各自另有规则）。
      throw _LedgerRepositoryException('$label必须大于零，请重新输入。');
    }
    final BigInt maximum = BigInt.from(0x7fffffffffffffff);
    final BigInt minimum = -maximum - BigInt.one;
    final BigInt value = BigInt.from(cents);
    if (value < minimum || value > maximum) {
      // 金额以整数分存储，超出 int64 会在写入时溢出，提前夹在可表示范围内。
      throw _LedgerRepositoryException('$label超出可保存的整数金额范围，请缩小金额。');
    }
  }

  // 仅去两端空白并拒绝空名，不擅自限制名称长度或改写名称大小写。
  static String _normalizedName(String name, String label) {
    final String normalized = name.trim();
    if (normalized.isEmpty) throw _LedgerRepositoryException('$label名称不能为空。');
    return normalized;
  }

  // 严格月键才能安全按字典序筛选，避免 13 月或不完整文本落库。
  static void _validateMonth(String month) {
    if (!RegExp(r'^\d{4}-(0[1-9]|1[0-2])$').hasMatch(month) ||
        int.parse(month.substring(0, 4)) == 0) {
      throw const _LedgerRepositoryException('月份无效，请使用 yyyy-MM 格式的有效月份。');
    }
  }

  // DateTime.utc 的归一化结果必须完全相等，防止 2 月 30 日被自动变成 3 月。
  static void _validateDate(String date) {
    if (!RegExp(r'^\d{4}-(0[1-9]|1[0-2])-(0[1-9]|[12]\d|3[01])$')
        .hasMatch(date)) {
      throw const _LedgerRepositoryException('日期无效，请使用 yyyy-MM-dd 格式的有效日期。');
    }
    final int year = int.parse(date.substring(0, 4));
    final int month = int.parse(date.substring(5, 7));
    final int day = int.parse(date.substring(8, 10));
    final DateTime normalized = DateTime.utc(year, month, day);
    if (year == 0 ||
        normalized.year != year ||
        normalized.month != month ||
        normalized.day != day) {
      throw const _LedgerRepositoryException('日期不存在，请重新选择有效日期。');
    }
  }

  // 停用分类只有原 ID 不变时可用；类型仍必须与新账目一致。
  static void _checkCategorySelection(
    LedgerCategory category, {
    required int type,
    int? originalCategoryId,
  }) {
    if (category.type != type) {
      // 账目类型与分类类型不一致会让分类报表混入另一边的金额。
      throw const _LedgerRepositoryException('分类与收支类型不一致，请重新选择分类。');
    }
    if (category.isArchived && category.id != originalCategoryId) {
      // 停用分类只允许被历史记录继续引用，不该被新账目关联。
      throw const _LedgerRepositoryException('该分类已停用，新关联请选择启用分类。');
    }
  }

  // 不检查账户余额；只禁止新关联停用账户，历史原关联或未分配可保留。
  static void _checkAccountSelection(
    LedgerAccount? account, {
    int? originalAccountId,
  }) {
    if (account != null &&
        account.isArchived &&
        account.id != originalAccountId) {
      throw const _LedgerRepositoryException('该账户已停用，新关联请选择启用账户。');
    }
  }

  // 分类预算只限制支出类型；停用不禁止既有预算的维护或手动复制。
  static void _checkExpenseCategory(LedgerCategory category) {
    if (category.type != 0) {
      throw const _LedgerRepositoryException('分类预算只能设置在支出分类上。');
    }
  }
  // #endregion

  // #region 私有行映射
  // 新增和编辑共用字段表；created_at 只在新增时补，编辑不覆盖原创建信息。
  static Map<String, Object?> _entryValues({
    required int type,
    required int amountCents,
    required LedgerCategory category,
    int? accountId,
    required String note,
    required String dateKey,
    int? originalCents,
    bool excludeStats = false,
    int bookId = 1,
  }) => <String, Object?>{
    'type': type,
    'amount_cents': amountCents,
    'category': category.name,
    'category_id': category.id,
    'account_id': accountId,
    'note': note,
    'date': dateKey,
    'original_cents': originalCents,
    'exclude_stats': excludeStats ? 1 : 0,
    'book_id': bookId,
  };

  // 模板原样保留可空金额及关联 ID，不把缺失关联自动映射到其他档案。
  static LedgerTemplate _templateFromRow(Map<String, Object?> row) =>
      LedgerTemplate(
        id: row['id'] as int,
        type: row['type'] as int,
        categoryId: row['category_id'] as int,
        accountId: row['account_id'] as int?,
        note: (row['note'] as String?) ?? '',
        amountCents: row['amount_cents'] as int?,
      );

  /// 可空关联保留原语义，截图数量不进入算式或聚合笔数。
  static EntryRecord _entryFromRow(Map<String, Object?> row) => EntryRecord(
    id: row['id'] as int,
    type: row['type'] as int,
    amountCents: row['amount_cents'] as int,
    category: (row['category_name'] as String?) ?? (row['category'] as String),
    categoryId: row['category_id'] as int?,
    accountId: row['account_id'] as int?,
    accountName: row['account_name'] as String?,
    note: (row['note'] as String?) ?? '',
    date: row['date'] as String,
    createdAt: row['created_at'] as int,
    aggregateCount: (row['aggregate_count'] as int?) ?? 1,
    attachmentCount: (row['attachment_count'] as int?) ?? 0,
    refundOfId: row['refund_of_id'] as int?,
    originalCents: row['original_cents'] as int?,
    excludeStats: (row['exclude_stats'] as int?) == 1,
  bookId: (row['book_id'] as int?) ?? 1,
  );

  // 停用字段仅决定新选择资格，不从快照中过滤档案。
  static LedgerCategory _categoryFromRow(Map<String, Object?> row) =>
      LedgerCategory(
        id: row['id'] as int,
        type: row['type'] as int,
        name: row['name'] as String,
        isArchived: (row['is_archived'] as int) != 0,
      );

  // 直接保留有符号期初余额，不把负值截断，也不生成对应收入。
  static LedgerAccount _accountFromRow(Map<String, Object?> row) =>
      LedgerAccount(
        id: row['id'] as int,
        name: row['name'] as String,
        openingBalanceCents: row['opening_balance_cents'] as int,
        isArchived: (row['is_archived'] as int) != 0,
        createdAt: row['created_at'] as int,
      );

  /// 转账缺关联时保留原流水，附件数量只作提示不修改余额口径。
  static TransferRecord _transferFromRow(Map<String, Object?> row) =>
      TransferRecord(
        id: row['id'] as int,
        fromAccountId: row['from_account_id'] as int,
        toAccountId: row['to_account_id'] as int,
        amountCents: row['amount_cents'] as int,
        fromAccountName: (row['from_account_name'] as String?) ?? '账户不存在',
        toAccountName: (row['to_account_name'] as String?) ?? '账户不存在',
        note: (row['note'] as String?) ?? '',
        date: row['date'] as String,
        createdAt: row['created_at'] as int,
        attachmentCount: (row['attachment_count'] as int?) ?? 0,
      );
  // #endregion
}

// 校验与平台失败共用只含中文消息的异常，toString 不额外添加英文异常前缀。
class _LedgerRepositoryException implements Exception {
  // 仓库内部构造；界面只需要捕获 Exception 并展示可读消息。
  const _LedgerRepositoryException(this.message);

  // 不保存可变状态或底层 SQL，防止把内部实现暴露为业务提示。
  final String message;

  @override
  String toString() => message;
}
