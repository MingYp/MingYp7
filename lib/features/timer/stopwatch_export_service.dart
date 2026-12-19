// ─────────────────────────────────────────────────────────────
// 文件：lib/features/timer/stopwatch_export_service.dart
// 职责：把已冻结的秒表 CSV 交给系统保存器，副作用只限用户选择的输出文件。
// 对外入口：StopwatchExportService.save。
// 取舍：沿用已有 file_picker 的 saveFile(bytes) 适配 Android SAF；不把
//       content URI 当磁盘路径，不读写计时仓库、不发送启动/暂停/复位命令。
//       用户取消返回 null，保存失败向页面抛出；系统可能留下不完整输出文件。
// ─────────────────────────────────────────────────────────────

import 'package:file_picker/file_picker.dart';

import 'stopwatch_export_domain.dart';

// #region 系统保存副作用
/// 只接受已经校验的不可变快照，文件选择期间的新标记或复位不影响本次文件。
abstract final class StopwatchExportService {
  /// 使用显式系统位置选择保存 CSV；成功返回 URI，取消或失败均不回写计时状态。
  static Future<Uri?> save(StopwatchExportSnapshot snapshot) async {
    // 在打开保存器前完成编码，不能在用户选择位置后读取另一份计时状态。
    final bytes = encodeStopwatchCsv(snapshot);
    return FilePicker.saveFile(
      fileName: '本次秒表.csv',
      bytes: bytes,
      mimeType: 'text/csv',
      dialogTitle: '保存本次暂停秒表 CSV',
    );
  }
}
// #endregion
