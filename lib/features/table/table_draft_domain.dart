// 职责：表格独立恢复草稿的纯值对象；对外入口TableRecoveryDraft。
// 取舍：草稿保留完整正文与存档基线，不持有数据库、时钟或页面状态。

import 'table_domain.dart';

/// 一次成功暂存的完整文档，恢复只填编辑器，不自动提交正式存档。
class TableRecoveryDraft {
  /// 时间与比较基线由持久化边界传入，领域模型不产生任何副作用。
  const TableRecoveryDraft({
    required this.document,
    required this.baseContent,
    required this.baseUpdatedAt,
    required this.capturedAt,
  });

  final TableDoc document;
  final String baseContent;
  final int baseUpdatedAt;
  final int capturedAt;
}
