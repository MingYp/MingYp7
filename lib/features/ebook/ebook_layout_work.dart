// 职责：按短时间片推进原分页步骤，给界面绘制、触控和离页状态留出处理机会。
// 入口：collectEbookLayout；分页仍由 Flutter 的原测量算法决定，不在 isolate 假造字体度量。

/// 发布零个或多个完整页，`null` 表示尚在测量行边界的安全让出点。
/// 即使调用方已过期也让迭代器自行退出，确保其中的 TextPainter 有机会释放。
Future<List<T>?> collectEbookLayout<T>(
  Iterable<T?> steps, {
  required bool Function() isCurrent,
}) async {
  if (!isCurrent()) return null;
  // 首个正文占位帧已提交；先退回事件队列，不在同一轮后帧回调继续堵住界面。
  await Future<void>.delayed(Duration.zero);
  if (!isCurrent()) return null;
  final List<T> result = <T>[];
  final Stopwatch slice = Stopwatch()..start();
  for (final T? page in steps) {
    if (page != null) result.add(page);
    if (slice.elapsedMicroseconds >= 6000 && isCurrent()) {
      await Future<void>.delayed(Duration.zero);
      slice.reset();
    }
  }
  return isCurrent() ? result : null;
}
