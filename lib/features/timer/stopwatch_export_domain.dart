// ─────────────────────────────────────────────────────────────
// 文件：lib/features/timer/stopwatch_export_domain.dart
// 职责：暂停秒表导出的不可变快照校验及 CSV 纯编码，不读取时钟或执行 IO。
// 对外入口：StopwatchExportSnapshot.fromState、encodeStopwatchCsv。
// 取舍：仅接受后台返回的已暂停、非零读数；标记按会话递增身份还原先后，
//       不按可被校时改变的系统时刻排序。每段是相邻累计读数之差，末段补齐
//       最后标记至暂停的耗时；无标记时末段等于总时长，不制造虚假标记。
//       保留毫秒整数与中文列名，UTF-8 BOM 方便常用表格软件辨认中文。
// ─────────────────────────────────────────────────────────────

import 'dart:convert';
import 'dart:typed_data';

import 'timer_domain.dart';

// #region 冻结导出值
/// 一次后台暂停快照的导出值，之后收到新状态也不能改写已冻结的内容。
class StopwatchExportSnapshot {
  // 私有入口保证公开构造都经过暂停及累计值校验，避免运行插值混入输出。
  StopwatchExportSnapshot._({
    required this.total,
    required List<TimerMark> marks,
  }) : marks = List<TimerMark>.unmodifiable(marks);

  /// 后台快照里的累计总时长，不取 TimerClient 的显示插值。
  final Duration total;

  /// 当前秒表标记，按实际记录顺序排列；不包含任何倒计时标记。
  final List<TimerMark> marks;

  /// 校验明确传入的状态；运行中拒绝导出，不隐式替用户暂停或启动秒表。
  factory StopwatchExportSnapshot.fromState(TimerViewState state) {
    if (state.stopwatchRunning) {
      throw StateError('秒表正在运行，请先暂停后再导出');
    }
    if (state.stopwatchElapsed <= Duration.zero) {
      // 没有有效计时就没有可导出的行，拒绝而不是生成空 CSV 误导用户。
      throw StateError('本次秒表尚无有效时长，请先启动并暂停后再导出');
    }
    final List<TimerMark> marks =
        state.marks.where((mark) => mark.kind == 'stopwatch').toList()
          ..sort((a, b) => a.id.compareTo(b.id));
    Duration previous = Duration.zero;
    int? previousId;
    for (final TimerMark mark in marks) {
      // 暂停时重复标记可产生零耗时段，合法保留；异常回退/超总时长不能静默修正。
      if (mark.id == previousId ||
          mark.reading < previous ||
          mark.reading > state.stopwatchElapsed) {
        throw StateError('秒表快照中的标记读数不一致，请重新同步后再导出');
      }
      previous = mark.reading;
      previousId = mark.id;
    }
    return StopwatchExportSnapshot._(
      total: state.stopwatchElapsed,
      marks: marks,
    );
  }
}
// #endregion

// #region 纯 CSV 编码
/// 输出总时长、各次累计标记和末段；只由传入快照计算，毫秒值不被显示格式舍入。
Uint8List encodeStopwatchCsv(StopwatchExportSnapshot snapshot) {
  final StringBuffer csv = StringBuffer('\uFEFF');
  _writeCsvRow(csv, <String>['类型', '序号', '累计时长（毫秒）', '本段耗时（毫秒）', '标记时刻（设备本地）']);
  _writeCsvRow(csv, <String>[
    '总时长',
    '',
    snapshot.total.inMilliseconds.toString(),
    '',
    '',
  ]);
  Duration previous = Duration.zero;
  for (int index = 0; index < snapshot.marks.length; index++) {
    final TimerMark mark = snapshot.marks[index];
    _writeCsvRow(csv, <String>[
      '标记',
      (index + 1).toString(),
      mark.reading.inMilliseconds.toString(),
      (mark.reading - previous).inMilliseconds.toString(),
      mark.recordedAt.toIso8601String(),
    ]);
    previous = mark.reading;
  }
  // 最后一次标记不一定就是暂停时刻，单列末段才能让各段之和等于总时长。
  _writeCsvRow(csv, <String>[
    '末段（至暂停）',
    (snapshot.marks.length + 1).toString(),
    snapshot.total.inMilliseconds.toString(),
    (snapshot.total - previous).inMilliseconds.toString(),
    '',
  ]);
  return Uint8List.fromList(utf8.encode(csv.toString()));
}

// 所有字段统一加引号并转义，CRLF 保持通用 CSV 行格式，避免列内字符拆列。
void _writeCsvRow(StringBuffer csv, List<String> fields) {
  csv.write(
    fields.map((field) => '"${field.replaceAll('"', '""')}"').join(','),
  );
  csv.write('\r\n');
}
// #endregion
