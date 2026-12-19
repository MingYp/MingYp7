// 职责：计时实际运行片段按自然日拆分；入口splitTimerHistoryDuration。
// 取舍：时钟与运行毫秒由调用方提供，不读当前时间；暂停不产生片段，跨日不全归结束日。

/// 将一段确定的运行毫秒按本地自然日分配，末段保留整数余量避免累计丢毫秒。
Map<String, int> splitTimerHistoryDuration(DateTime start, int durationMs) {
  final result = <String, int>{};
  var cursor = start.toLocal();
  int remaining = durationMs;
  // 只处理真实正时长，系统校时形成的负区间由调用方忽略。
  while (remaining > 0) {
    final midnight = DateTime(cursor.year, cursor.month, cursor.day + 1);
    final capacity = midnight.difference(cursor).inMilliseconds;
    // 当地日期异常时拒绝无限循环，不把数据静默分到错误一天。
    if (capacity <= 0) throw StateError('计时历史的本地日期边界无效');
    final take = remaining < capacity ? remaining : capacity;
    final day =
        '${cursor.year.toString().padLeft(4, '0')}-${cursor.month.toString().padLeft(2, '0')}-${cursor.day.toString().padLeft(2, '0')}';
    result[day] = (result[day] ?? 0) + take;
    remaining -= take;
    cursor = midnight;
    // 超长异常计时仍拒绝无界分日工作量，不裁掉后续时长伪称完整。
    if (result.length > 36600) throw StateError('计时历史超过100年范围，请缩短计时');
  }
  return Map.unmodifiable(result);
}

/// 简洁展示保留小时/分钟；不足一分钟显示秒，详细记录另保留毫秒核对。
String compactTimerDuration(int ms) {
  // 没有负时长语义，展示异常输入时明确零而不形成负时间标签。
  if (ms <= 0) return '0分钟';
  // 不足一分钟以秒表达，避免真实短片段都显示成零分钟。
  if (ms < 60000)
    return '${(ms / 1000).toStringAsFixed(ms % 1000 == 0 ? 0 : 1)}秒';
  final hours = ms ~/ 3600000, minutes = ms ~/ 60000 % 60;
  return '${hours == 0 ? '' : '$hours小时'}${minutes == 0 && hours > 0 ? '' : '$minutes分钟'}';
}
