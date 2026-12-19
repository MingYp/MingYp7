// ─────────────────────────────────────────────────────────────
// 职责：仅在显式开启的发布型诊断包内记录启动和首次读取的阶段时刻。
// 对外入口：ColdEntryProbe.mark / ColdEntryProbe.measure。
// 取舍：只输出固定阶段名与单调微秒数，不记录数据、路径、正文或异常详情。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/foundation.dart' show debugPrintSynchronously;

/// 普通构建不计时也不写日志，保持现有读取和调度行为。
class ColdEntryProbe {
  ColdEntryProbe._();

  /// 只有本次独立诊断构建才启用；正式发布默认关闭。
  static const bool enabled = bool.fromEnvironment('MINGYP_COLD_ENTRY_PROBE');
  static final Stopwatch _clock = Stopwatch()..start();

  /// 记录同一主 isolate 的阶段事件，避免用系统墙钟或截图估算。
  static void mark(String name) {
    if (!enabled) return;
    debugPrintSynchronously(
      'MINGYP_BOOT_PROBE|$name|${_clock.elapsedMicroseconds}',
    );
  }

  /// 不改变失败传播；普通版本直接返回原操作的 Future，不额外等待一帧。
  static Future<T> measure<T>(String name, Future<T> Function() work) =>
      enabled ? _measure(name, work) : work();

  static Future<T> _measure<T>(String name, Future<T> Function() work) async {
    mark('$name.begin');
    try {
      final T result = await work();
      mark('$name.end');
      return result;
    } catch (_) {
      mark('$name.error');
      rethrow;
    }
  }
}
