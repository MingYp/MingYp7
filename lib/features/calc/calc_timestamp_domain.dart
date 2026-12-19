// ─────────────────────────────────────────────────────────────
// 文件：lib/features/calc/calc_timestamp_domain.dart
// 职责：Unix 秒/毫秒时间戳与日期时间的互转纯函数，支持本地时间与 UTC 显示。
// 对外入口：TimestampConversion、parseTimestamp、formatTimestampDateTime、timestampText。
// 取舍：时间戳输入按整数字符串解析，先校验位数范围再转 int，避免溢出静默出错；
//       DateTime 只表示时刻，本地/UTC 只是显示口径，互转不会改变同一时刻。
// ─────────────────────────────────────────────────────────────

// #region 解析
/// 时间戳解析结果：有效时给出本地 DateTime，无效时给出原因。
class TimestampConversion {
  /// 有效结果：DateTime 已经是本地时间，同时可随时 toUtc() 得到 UTC。
  const TimestampConversion.valid(this.dateTime) : error = null;

  /// 无效结果：不返回任何时刻，避免沿用旧日期。
  const TimestampConversion.invalid(this.error) : dateTime = null;

  /// 解析得到的本地 DateTime；无效时为 null。
  final DateTime? dateTime;

  /// 无效时的中文原因；有效时为 null。
  final String? error;
}

// DateTime 可表示的范围约为 ±8.64e15 毫秒（前后各一亿天），超出会抛异常。
const int _maxTimestampMilliseconds = 8640000000000000;

/// 把用户输入的整数时间戳解析为本地时间；[milliseconds] 为 true 按毫秒，否则按秒。
TimestampConversion parseTimestamp(String text, {required bool milliseconds}) {
  final String trimmed = text.trim();
  // 空输入代表尚未填写，不能当成 1970 年元旦返回。
  if (trimmed.isEmpty) return const TimestampConversion.invalid('请填写时间戳');
  // 只接受可选正负号加纯数字，小数或字母都不是合法的 Unix 时间戳。
  if (!RegExp(r'^[+-]?\d+$').hasMatch(trimmed)) {
    return const TimestampConversion.invalid('请输入整数时间戳，例如 1700000000 或 1700000000000');
  }
  final BigInt? raw = BigInt.tryParse(trimmed);
  // 理论上纯数字不会解析失败，这里仍做防御，避免对 null 调用运算。
  if (raw == null) return const TimestampConversion.invalid('时间戳格式无效');
  final BigInt millis = milliseconds ? raw : raw * BigInt.from(1000);
  // 先按毫秒比较范围，避免 toInt() 截断后悄悄变成另一个日期。
  if (millis.abs() > BigInt.from(_maxTimestampMilliseconds)) {
    return const TimestampConversion.invalid('时间戳超出可换算范围（约公元 ±275760 年）');
  }
  return TimestampConversion.valid(
    DateTime.fromMillisecondsSinceEpoch(millis.toInt(), isUtc: false),
  );
}
// #endregion

// #region 格式化与反向转换
/// 把时刻格式化为「yyyy-MM-dd HH:mm:ss」；[utc] 为 true 显示 UTC，否则显示本地时间。
String formatTimestampDateTime(DateTime dateTime, {required bool utc}) {
  final DateTime value = utc ? dateTime.toUtc() : dateTime.toLocal();
  /// 把单个数字补成两位文本，保证月日时分秒在固定宽度下对齐。
  String two(int number) => number.toString().padLeft(2, '0');
  return '${value.year.toString().padLeft(4, '0')}-${two(value.month)}-${two(value.day)} '
      '${two(value.hour)}:${two(value.minute)}:${two(value.second)}';
}

/// 把时刻转成时间戳文本；[milliseconds] 为 true 输出毫秒，否则输出整秒。
String timestampText(DateTime dateTime, {required bool milliseconds}) {
  final int millis = dateTime.millisecondsSinceEpoch;
  // 毫秒模式直接返回；秒模式需要向下取整，负时间戳不能向零截断。
  if (milliseconds) return millis.toString();
  return _floorSeconds(millis).toString();
}

/// 把毫秒时间戳向下取整为整秒：1970 年之前的负数也必须向更早的秒取整。
int _floorSeconds(int milliseconds) {
  // 非负毫秒直接整除即可；负数需先调整到上一个完整秒，避免向零截断差一秒。
  if (milliseconds >= 0) return milliseconds ~/ 1000;
  return -((-milliseconds + 999) ~/ 1000);
}
// #endregion
