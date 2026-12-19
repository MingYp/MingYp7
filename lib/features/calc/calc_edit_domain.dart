// 职责：计算器算式的纯文本选区替换与退格，不依赖 Flutter 或剪贴板。
// 对外入口：CalcExpressionEdit、replaceCalcSelection、deleteCalcSelection。
// 取舍：选区统一使用 UTF16 偏移，与文本控件一致；异常偏移回落末尾，退格保留完整代理对。

// #region 编辑结果
/// 返回文本与新光标位置，页面一次性应用，避免先改文字再改光标的中间态。
class CalcExpressionEdit {
  /// 两个结果属于同一次编辑，不携带页面或输入法对象。
  const CalcExpressionEdit(this.text, this.cursor);

  /// 编辑后的完整算式，交由文本控制器一次性替换。
  final String text;

  /// 下一次输入应落在的 UTF16 偏移。
  final int cursor;
}
// #endregion

/// 用新内容替换选区，倒向选区也按实际起止位置处理。
CalcExpressionEdit replaceCalcSelection(
  String text,
  String inserted,
  int start,
  int end,
) {
  final int a = start < 0 ? text.length : start.clamp(0, text.length);
  final int b = end < 0 ? text.length : end.clamp(0, text.length);
  final int first = a < b ? a : b;
  final int last = a > b ? a : b;
  return CalcExpressionEdit(
    text.replaceRange(first, last, inserted),
    first + inserted.length,
  );
}

/// 有选区时删除选区，否则删除光标前一个完整字符，末尾退格行为保持兼容。
CalcExpressionEdit deleteCalcSelection(String text, int start, int end) {
  // 非折叠选区与插入使用同一个边界修正，不能漏删倒向选择。
  if (start != end) return replaceCalcSelection(text, '', start, end);
  final int cursor = start < 0 ? text.length : start.clamp(0, text.length);
  // 已在开头时保持光标与文本，不误删首字符。
  if (cursor == 0) return CalcExpressionEdit(text, 0);
  int previous = cursor - 1;
  // 粘贴的非 BMP 字符以代理对保存，不能只退掉低代理留下损坏文本。
  if (previous > 0 &&
      text.codeUnitAt(previous) >= 0xDC00 &&
      text.codeUnitAt(previous) <= 0xDFFF &&
      text.codeUnitAt(previous - 1) >= 0xD800 &&
      text.codeUnitAt(previous - 1) <= 0xDBFF) {
    previous--;
  }
  return replaceCalcSelection(text, '', previous, cursor);
}
