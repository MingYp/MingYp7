// 职责：严格解析本应用八列记账CSV，生成可逐条预览的纯值对象。
// 对外入口：decodeLedgerCsv、ledgerCsvFingerprint；不读文件、数据库或时钟。
import 'dart:convert';

import 'ledger_domain.dart';

/// 一条导入候选；有错误时只能查看，不能被仓库提交。
class LedgerCsvRow {
  /// 保留原行号与显示字段，关联由现有档案精确解析而不自动创建。
  const LedgerCsvRow({
    required this.line,
    required this.fields,
    required this.date,
    required this.type,
    required this.cents,
    required this.note,
    this.categoryId,
    this.accountId,
    this.fromId,
    this.toId,
    this.error,
  });
  final int line;
  final List<String> fields;
  final String date;
  final int type;
  final int cents;
  final String note;
  final int? categoryId, accountId, fromId, toId;
  final String? error;

  /// 不使用拼接分隔符判断重复，JSON数组能区分字段中的任意换行或特殊字符。
  String get fingerprint => ledgerCsvFingerprint(
    date,
    type,
    cents,
    categoryId,
    accountId,
    fromId,
    toId,
    note,
  );
}

/// 日期、类型、金额、分类、账户两端与备注完全一致时标记疑似重复。
String ledgerCsvFingerprint(
  String date,
  int type,
  int cents,
  int? categoryId,
  int? accountId,
  int? fromId,
  int? toId,
  String note,
) => jsonEncode(<Object?>[
  date,
  type,
  cents,
  categoryId,
  accountId,
  fromId,
  toId,
  note,
]);

/// 严格八列且表头完全相同；坏行保留错误让用户逐条查看，不悄悄猜测关联。
List<LedgerCsvRow> decodeLedgerCsv(
  String source,
  LedgerSnapshot catalog, {
  bool restoreFormulaPrefix = true,
}) {
  final rows = _readCsv(
    source.startsWith('\uFEFF') ? source.substring(1) : source,
  );
  const header = <String>[
    '日期',
    '类型',
    '金额（元）',
    '分类',
    '账户',
    '转出账户',
    '转入账户',
    '备注',
  ];
  // 表头不一致时不是当前导出格式，整份拒绝而非按列位置猜测。
  if (rows.isEmpty || jsonEncode(rows.first) != jsonEncode(header))
    throw const FormatException('仅支持本应用导出的八列记账CSV，表头不匹配');
  final result = <LedgerCsvRow>[];
  // 每行独立解析，错误仅进入预览，不生成半条账目。
  for (int i = 1; i < rows.length; i++) {
    final raw = rows[i];
    // 公式防护字符只在用户启用还原时剥去；预览会展示最终文字。
    final fields = raw
        .map(
          (text) =>
              restoreFormulaPrefix &&
                  text.startsWith("'") &&
                  _formulaStart.hasMatch(text.substring(1))
              ? text.substring(1)
              : text,
        )
        .toList(growable: false);
    int type = -1, cents = 0;
    int? category, account, from, to;
    String? error;
    try {
      // 行宽严格检查，缺列、额外分隔符均不能默认为空字段。
      if (fields.length != 8) throw const FormatException('应为8列');
      final String date = fields[0];
      final parsed = DateTime.tryParse(date);
      // DateTime会归一化2月30日，必须反向格式化核对。
      if (!RegExp(r'^[0-9]{4}-[0-9]{2}-[0-9]{2}$').hasMatch(date) ||
          parsed == null ||
          parsed.year < 1 ||
          ledgerDateKey(parsed) != date)
        throw const FormatException('日期无效');
      type = switch (fields[1]) {
        // 支出映射到原有类型码，保持旧文件与现有账目口径一致。
        '支出' => 0,
        // 收入保持独立类型，不能将退款按收入导入以抬高收入统计。
        '收入' => 1,
        // 转账继续进入双账户校验流程，不混入普通收支。
        '转账' => 2,
        // 未知类型使用拒绝标记，后续给逐行错误而不猜测用户意图。
        _ => -1,
      };
      // 未知类型拒绝导入，不猜测为收入或支出。
      if (fields[1] == '退款')
        throw const FormatException(
          '退款需通过完整备份保留原支出关联，CSV退款行仅供核对，不可作为普通收入/支出导入',
        );
      // 未识别类型明确留在错误预览，不能自动当作支出或收入入账。
      if (type < 0) throw const FormatException('类型仅支持收入、支出或转账');
      final amount = parseAmountToCents(fields[2]);
      // 金额必须为合法正分值，零值或精度超限不能默默改写。
      if (amount == null || amount <= 0)
        throw const FormatException('金额须为有效正数，最多两位小数');
      cents = amount;
      // 精确名称解析已存在启用账户；停用或缺失不借用其他账户。
      int resolveAccount(String name) {
        final matches = catalog.accounts
            .where((item) => item.name == name && !item.isArchived)
            .toList();
        // 精确且唯一的启用账户才可关联，禁止借用同名停用档案。
        if (matches.length != 1)
          throw FormatException('账户“$name”不存在、停用或不唯一，请先管理账户再重新导入');
        return matches.single.id;
      }

      // 转账与收支用不同的列，禁止把转账误导成收入或支出。
      if (type == 2) {
        // 转账必须使用专用两端账户列，拒绝混入分类或普通账户。
        if (fields[3].isNotEmpty || fields[4].isNotEmpty)
          throw const FormatException('转账分类、普通账户列应为空');
        from = resolveAccount(fields[5]);
        to = resolveAccount(fields[6]);
        // 同一账户互转没有有效资金移动，需用户修正文件。
        if (from == to) throw const FormatException('转出与转入账户不能相同');
      } else {
        // 收支不得夹带转账两端，避免一行被解释成两种流水。
        if (fields[5].isNotEmpty || fields[6].isNotEmpty)
          throw const FormatException('收支的转出、转入列应为空');
        final matches = catalog.categories
            .where(
              (item) =>
                  item.type == type &&
                  item.name == fields[3] &&
                  !item.isArchived,
            )
            .toList();
        // 分类必须与收支类型一致且唯一，不自动创建缺失分类。
        if (matches.length != 1)
          throw FormatException('分类“${fields[3]}”不存在、停用或不唯一，请先管理分类再重新导入');
        category = matches.single.id;
        // 保留导出格式的未分配哨兵；同名真实账户会有歧义，明确阻止而不猜。
        if (fields[4] == '未分配账户') {
          // 保留字与真实账户冲突时阻止猜测，用户重命名后重新预览。
          if (catalog.accounts.any((a) => a.name == fields[4]))
            throw const FormatException('存在与“未分配账户”同名的真实账户，请先重命名以消除CSV歧义');
        } else {
          // 具名账户必须解析成唯一可用身份，不能把缺失账户静默改成未分配。
          account = resolveAccount(fields[4]);
        }
      }
    } // 坏行只生成预览错误，其他有效行也要经过明确勾选才提交。
    on FormatException catch (e) {
      // 错误行保留原始显示信息，但永远不可选入库。
      error = e.message;
    }
    result.add(
      LedgerCsvRow(
        line: i + 1,
        fields: List<String>.unmodifiable(fields),
        date: fields.isEmpty ? '' : fields[0],
        type: type,
        cents: cents,
        note: fields.length == 8 ? fields[7] : '',
        categoryId: category,
        accountId: account,
        fromId: from,
        toId: to,
        error: error,
      ),
    );
  }
  return List<LedgerCsvRow>.unmodifiable(result);
}

// 和导出器相同的公式起始规则，只用于用户明确选择的单引号还原。
final RegExp _formulaStart = RegExp(
  r'^[\s\u0000-\u001f\u007f-\u009f\u00ad\u061c\u180e\u200b-\u200f\u202a-\u202e\u2060-\u206f\uFEFF]*[=+\-@＝＋－＠\t\r\n]',
);

/// CSV状态机保留引号内换行，拒绝未闭合引号及闭合后夹杂文字。
List<List<String>> _readCsv(String text) {
  final rows = <List<String>>[];
  List<String> row = <String>[];
  StringBuffer cell = StringBuffer();
  bool quoted = false, closed = false, atStart = true, pending = false;
  // 一次扫描每个字符，双引号转义只在引用字段内解释。
  for (int i = 0; i < text.length; i++) {
    final c = text[i];
    pending = true;
    // 引用字段内分隔符和换行都是原文，不能提前截断账目。
    if (quoted) {
      // 双引号只在引用模式解释转义，其他字符原样保留。
      if (c == '"') {
        // 相邻双引号表达一个字面双引号，单个双引号结束引用。
        if (i + 1 < text.length && text[i + 1] == '"') {
          cell.write('"');
          i++;
        } else {
          quoted = false;
          closed = true;
        }
      } else {
        cell.write(c);
      }
      continue;
    }
    // 闭合引用后只允许分隔符或换行，禁止把坏结构吞入正文。
    if (closed && c != ',' && c != '\r' && c != '\n')
      throw const FormatException('CSV闭合引号后含有非法字符');
    // 字段开始才允许开启引用，非法半段引号必须拒绝。
    if (c == '"') {
      // 未引用字段中夹引号是格式损坏，不能通过拼接修补。
      if (!atStart) throw const FormatException('CSV未引用字段中含有双引号');
      quoted = true;
      atStart = false;
    } else // 分隔符提交当前字段，换行再提交整条记录，保留空列。
    if (c == ',' || c == '\r' || c == '\n') {
      row.add(cell.toString());
      cell = StringBuffer();
      atStart = true;
      closed = false;
      // CRLF为一条记录，尾部换行不额外制造空账目。
      if (c != ',') {
        rows.add(row);
        row = <String>[];
        pending = false;
        // CRLF作为一次换行消费，避免生成一条空账目。
        if (c == '\r' && i + 1 < text.length && text[i + 1] == '\n') i++;
      }
    } else {
      cell.write(c);
      atStart = false;
    }
  }
  // 文件结束仍在引用中说明记录残缺，整份拒绝进入预览。
  if (quoted) throw const FormatException('CSV引号未闭合');
  // 无结尾换行的最后一行也完整保留。
  if (pending || row.isNotEmpty) {
    row.add(cell.toString());
    rows.add(row);
  }
  return rows;
}
