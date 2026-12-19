// 职责：统一搜索的纯结果/分页协议；入口AppSearchSource、AppSearchHit、AppSearchBatch。
// 取舍：跨模块只交换稳定身份和摘要，正文/编辑器状态不进入壳层长期存储。

/// 枚举明确本次搜索范围；不搜索表格单元格、整本书正文或离线文章正文。
enum AppSearchSource {
  notes('笔记正文与标题'),
  books('书名'),
  annotations('批注引文与备注（区分大小写）'),
  calculations('重要计算单'),
  tables('表格名称'),
  bookmarks('浏览收藏标题与网址'),
  offline('离线文章标题与网址'),
  ledgerEntries('记账流水'),
  checkinItems('打卡项目'),
  anniversaries('纪念日与倒数日'),
  alarms('闹钟'),
  countdowns('倒计时预设');

  /// 中文说明固定随类型，不从私人内容生成导航身份。
  const AppSearchSource(this.label);
  final String label;
}

/// 只含检索时摘要，打开时必须回所属仓库按原身份重查。
class AppSearchHit {
  /// 字段均由模块适配器注入，构造不访问时钟/网络/数据库。
  const AppSearchHit({
    required this.source,
    required this.id,
    required this.title,
    required this.excerpt,
    this.ownerId,
  });
  final AppSearchSource source;
  final String id, title, excerpt;
  final int? ownerId;
}

/// next是来源真实分页游标，笔记扫描偏移不能用展示结果数代替。
class AppSearchBatch {
  /// 冻结单批结果，保留部分读取失败说明而不假称完整匹配。
  AppSearchBatch({
    required Iterable<AppSearchHit> hits,
    required this.next,
    required this.more,
    this.notice,
  }) : hits = List.unmodifiable(hits);
  final List<AppSearchHit> hits;
  final int next;
  final bool more;
  final String? notice;
}

/// 摘要按完整Unicode码点限长，只裁展示，不用于保存原正文或定位。
String appSearchExcerpt(String text) {
  final normalized = text.replaceAll(RegExp(r'\s+'), ' ').trim();
  final runes = normalized.runes.toList();
  return runes.length <= 180
      ? normalized
      : '${String.fromCharCodes(runes.take(180))}…';
}
