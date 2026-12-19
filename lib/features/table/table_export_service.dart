// ─────────────────────────────────────────────────────────────
// 文件：lib/features/table/table_export_service.dart
// 职责：把表格导出为 CSV、把 CSV 读回自由表格的系统文件交互，副作用只限用户选择的文件。
// 对外入口：TableExportService.saveCsv、TableExportService.pickCsv。
// 取舍：沿用 file_picker 的 saveFile(bytes) 与 readAsByteStream() 适配 Android SAF，
//       不把 content URI 当磁盘路径；导入只建自由表格，因为课程表的周次/单双周
//       无法用一张扁平 CSV 无损表达。编码、结构或容量异常整批拒绝，不猜测或截断。
// ─────────────────────────────────────────────────────────────

import 'dart:convert';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';

import 'table_domain.dart';
import 'table_xlsx_domain.dart';

// #region 导入导出
/// 表格文件交互；不带任何界面状态。
abstract final class TableExportService {
  /// 单次导入上限：课表/课程表 CSV 远小于此值，超过就提示拆分。
  static const int maxImportBytes = 2 * 1024 * 1024;

  /// CSV保留原公式文本以便核对；重新导入仍按普通文字，不自动执行外部表格公式。
  static Future<Uri?> saveCsv(TableDoc doc) => FilePicker.saveFile(
    fileName: '${_safeFileName(doc.name)}.csv',
    bytes: encodeTableCsv(doc),
    mimeType: 'text/csv',
    dialogTitle: '保存表格 CSV',
  );

  /// 导出自由表格为 xlsx（Excel/WPS 可直接打开）；只支持自由表格，课程表请用 CSV/图片导出。
  static Future<Uri?> saveXlsx(TableDoc doc) {
    // 课程表的课程列表不是普通文字矩阵，不能无损写入单张 xlsx 工作表。
    if (doc.kind != TableKind.free) {
      throw const FormatException('仅自由表格支持导出 xlsx；课程表请导出 CSV 或图片');
    }
    return FilePicker.saveFile(
      fileName: '${_safeFileName(doc.name)}.xlsx',
      bytes: encodeTableXlsx(doc),
      mimeType: 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
      dialogTitle: '保存表格 Excel（.xlsx）',
    );
  }

  /// 选择并解码 xlsx 文件的首个工作表为自由表格；取消返回 null，超限/损坏整批拒绝。
  static Future<({String name, TableDoc doc})?> pickXlsx() async {
    final PlatformFile? selected = await FilePicker.pickFile(
      dialogTitle: '选择 Excel 表格文件（.xlsx）',
      type: FileType.custom,
      allowedExtensions: const <String>['xlsx'],
    );
    // 系统选择器取消不属于失败，也不能创建空白表格。
    if (selected == null) return null;
    // 逐块读取并累计字节，超过 5 MiB 直接拒绝，避免超大文件占满内存。
    final BytesBuilder bytes = BytesBuilder(copy: false);
    try { // 读取异常统一转为可行动的文件访问提示
      await for (final Uint8List chunk in selected.readAsByteStream()) {
        // 实际字节超限立刻终止，整个流程还没有写入数据库。
        if (bytes.length + chunk.length > 5 * 1024 * 1024) {
          throw const FormatException('XLSX 文件超过 5 MiB，请拆分后再导入');
        }
        bytes.add(chunk);
      }
    } on FormatException {
      // 业务容量错误原样传出，避免被笼统读文件错误掩盖。
      rethrow;
    } catch (_) {
      // 系统文件不可访问时建议重新选择，不把空内容送去解析。
      throw const FormatException('无法读取所选文件，请重新选择可访问的本地 xlsx');
    }
    final String name = _stripExtension(selected.name);
    final String tableName = name.trim().isEmpty ? '导入的表格' : name.trim();
    return (
      name: tableName,
      doc: decodeTableXlsx(bytes.takeBytes(), name: tableName),
    );
  }

  /// 选择并严格解码完整 CSV；只返回预览数据，真正入库要等页面确认。
  static Future<({String name, TableDoc doc})?> pickCsv() async {
    final PlatformFile? selected = await FilePicker.pickFile(
      dialogTitle: '选择 CSV 表格文件',
      type: FileType.custom,
      allowedExtensions: const <String>['csv'],
    );
    // 系统选择器取消不属于失败，也不能创建空白表格。
    if (selected == null) return null;
    // 逐块读取并按累计字节限流，不信任元数据里的长度。
    final BytesBuilder bytes = BytesBuilder(copy: false);
    // 文件 URI 或提供方可能在读取时失效，统一保留可行动的中文错误。
    try {
      // 不信任文件声明的大小，逐块累计以免超大输入先占满内存。
      await for (final Uint8List chunk in selected.readAsByteStream()) {
        // 实际字节超限立刻终止，整个流程还没有写入数据库。
        if (bytes.length + chunk.length > maxImportBytes) {
          throw const FormatException('CSV 文件超过 2 MiB，请拆分后再导入');
        }
        bytes.add(chunk);
      }
    } on FormatException {
      // 业务容量错误原样传出，避免被笼统读文件错误掩盖。
      rethrow;
    } catch (_) {
      // 系统文件不可访问时建议重新选择，不把空内容送去解析。
      throw const FormatException('无法读取所选文件，请重新选择可访问的本地 CSV');
    }
    String text;
    // 编码错误必须显式失败，不能用替换字符破坏原文后再提示导入成功。
    try {
      text = utf8.decode(bytes.takeBytes());
    } on FormatException {
      // 不猜 GBK 等编码，保留用户在源软件里明确转换的机会。
      throw const FormatException('CSV 不是有效的 UTF-8 编码；未导入，请另存为 UTF-8 CSV 后重试');
    }
    final String name = _stripExtension(selected.name);
    final String tableName = name.trim().isEmpty ? '导入的表格' : name.trim();
    return (name: tableName, doc: decodeFreeTableCsv(text, name: tableName));
  }

  // 文件名去掉系统不允许的字符，避免保存对话框给出非法名称。
  static String _safeFileName(String name) {
    final String cleaned = name.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_').trim();
    return cleaned.isEmpty ? '表格' : cleaned;
  }

  // 去掉扩展名，用作新表名称。
  static String _stripExtension(String fileName) {
    final int dot = fileName.lastIndexOf('.');
    return dot <= 0 ? fileName : fileName.substring(0, dot);
  }
}
// #endregion
