// 职责：记账常用筛选的纯值与JSON兼容；入口LedgerSavedFilter，不读取时钟或业务库。
// 取舍：当前月是使用时当前所选月，固定范围才保存日期；分类/账户用稳定身份。
import 'ledger_domain.dart';

/// 可复用查询定义，不保存匹配结果或预算汇总。
class LedgerSavedFilter {
  /// 构造不副作用；scope为month/all/range，range两端均包含。
  const LedgerSavedFilter({
    required this.id,
    required this.name,
    required this.scope,
    required this.filter,
  });
  final int id;
  final String name, scope;
  final LedgerFilter filter;

  /// JSON只含可解释的查询字段，版本标记便于将来拒绝无法理解的条件。
  Map<String, Object?> toJson() => {
    'version': 1,
    'scope': scope,
    'query': filter.query,
    'type': filter.type,
    'category': filter.categoryId,
    'account': filter.accountId,
    'unassigned': filter.unassignedOnly,
    'from': scope == 'range' ? filter.fromDate : null,
    'to': scope == 'range' ? filter.toDate : null,
  };

  /// 读取时严格校验，不把损坏条件静默变成“全部账目”。
  factory LedgerSavedFilter.fromJson(
    int id,
    String name,
    Map<String, dynamic> json,
  ) {
    final scope = json['scope'] as String,
        type = json['type'] as int?,
        category = json['category'] as int?,
        account = json['account'] as int?;
    // 版本、范围类型及稳定身份均须可解释，坏定义不能按全部范围查询。
    if (json['version'] != 1 ||
        !{'month', 'all', 'range'}.contains(scope) ||
        (type != null && !{0, 1, 2}.contains(type)) ||
        (category != null && category <= 0) ||
        (account != null && account <= 0))
      throw const FormatException('常用筛选格式不受支持');
    // 固定范围必须有有效两端，年月日归一化不能接受原本不存在的日期。
    if (scope == 'range') {
      final from = json['from'] as String, to = json['to'] as String;
      // 逐个严格校验固定区间两端，不接受不存在日期被自动归一化。
      for (final key in [from, to]) {
        final day = DateTime.tryParse(key);
        // 不合法日期整份拒绝，防止将用户保存的边界静默移动一天。
        if (day == null || ledgerDateKey(day) != key || key.startsWith('0000'))
          throw const FormatException('常用筛选日期无效');
      }
      // 逆序范围不能作为空结果或全部日期应用，要求重新收藏正确条件。
      if (from.compareTo(to) > 0) throw const FormatException('常用筛选日期范围无效');
    }
    return LedgerSavedFilter(
      id: id,
      name: name,
      scope: scope,
      filter: LedgerFilter(
        query: json['query'] as String,
        type: type,
        categoryId: category,
        accountId: account,
        unassignedOnly: json['unassigned'] as bool,
        fromDate: scope == 'range' ? json['from'] as String : null,
        toDate: scope == 'range' ? json['to'] as String : null,
      ),
    );
  }
}
