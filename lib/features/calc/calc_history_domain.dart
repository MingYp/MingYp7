// ─────────────────────────────────────────────────────────────
// 文件：lib/features/calc/calc_history_domain.dart
// 职责：计算历史的纯值对象与时间显示规则，不依赖界面与数据库。
// 对外入口：CalcHistoryEntry。
// 取舍：一条历史只留「算式原文 + 结果文本」，不存中间值或设置；
//       结果按当时的格式化文本保存，重开时不会因为精度格式变化而变样。
// ─────────────────────────────────────────────────────────────

// #region 历史记录
/// 一条计算历史：用户按下等号时的算式与结果。
class CalcHistoryEntry {
  /// 旧调用方无需传备注，升级后原历史仍完整保留且备注默认为空。
  const CalcHistoryEntry({
    this.id = 0,
    required this.expression,
    required this.result,
    required this.createdAt,
    this.note = '',
  });

  /// 数据库主键；0 表示尚未入库。
  final int id;

  /// 算式原文，回填时原样放回输入框。
  final String expression;

  /// 当时的计算结果文本。
  final String result;

  /// 记录时间（毫秒时间戳）。
  final int createdAt;

  /// 用户填写的用途说明；不参与求值、历史排序或算式回填。
  final String note;

  /// 列表里显示的短时间，例如 `12-14 04:20`；时间戳异常时显示「未知时间」。
  String get timeLabel {
    if (createdAt <= 0) return '未知时间';
    final DateTime time = DateTime.fromMillisecondsSinceEpoch(createdAt);
    String two(int value) => value.toString().padLeft(2, '0');
    return '${two(time.month)}-${two(time.day)} '
        '${two(time.hour)}:${two(time.minute)}';
  }
}
// #endregion
