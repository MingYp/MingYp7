// ─────────────────────────────────────────────────────────────
// 文件：lib/features/timer/timer_work_report.dart
// 职责：把月度工时会话编码成可被 Excel/WPS 直接打开的 .xlsx（最小 OOXML 工作簿，内联字符串）。
// 对外入口：encodeWorkReportXlsx、workReportFileName。
// 取舍：不引入新依赖，使用已有 archive 包手写最小 xlsx 结构；不写公式、样式或宏，
//       数值单元格保留数字类型便于求和；备注做 XML 转义，防止用户文本破坏文件结构。
// ─────────────────────────────────────────────────────────────

import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';

import 'timer_work_domain.dart';

// #region 公共入口
/// 生成某月工时报表的 xlsx 字节；sessions 可以是全部会话，只导出该月已结算的。
Uint8List encodeWorkReportXlsx(
  Iterable<WorkSession> sessions,
  String month,
) {
  final WorkMonthSummary summary = buildWorkMonthSummary(sessions, month);
  final List<List<Object?>> rows = <List<Object?>>[
    <Object?>[
      '日期', '星期', '上班', '下班', '跨日', '毛时长(分)', '午休扣除(分)',
      '净工时(分)', '净工时(小时)', '备注',
    ],
  ];
  // 逐条已结算会话展开为一行，日期取上班打卡的本地日期归属。
  for (final WorkSession session in summary.closedSessions) {
    final DateTime start = session.start;
    final DateTime? end = session.end;
    rows.add(<Object?>[
      workDateKey(start),
      weekdayLabel(start),
      formatWorkClock(session.startMs),
      end == null ? '' : formatWorkClock(session.endMs!),
      session.crossesMidnight ? '是' : '',
      session.grossMinutes ?? 0,
      session.breakMinutes,
      session.netMinutes,
      (session.netMinutes / 60).toStringAsFixed(2),
      session.note,
    ]);
  }
  // 空月份也写出合计行，用户能确认导出的是该月空的工时数据。
  rows.add(<Object?>[
    '合计', '工作日 ${summary.workedDays} 天', '', '', '',
    summary.totalGrossMinutes, summary.totalBreakMinutes,
    summary.totalNetMinutes,
    (summary.totalNetMinutes / 60).toStringAsFixed(2),
    '共 ${summary.closedSessions.length} 条',
  ]);
  // 组装最小 xlsx：内容类型、根关系、工作簿、工作簿关系、工作表。
  final List<(String, String)> files = <(String, String)>[
    ('[Content_Types].xml', _contentTypesXml),
    ('_rels/.rels', _rootRelsXml),
    ('xl/workbook.xml', _workbookXml),
    ('xl/_rels/workbook.xml.rels', _workbookRelsXml),
    ('xl/worksheets/sheet1.xml', _sheetXml(rows)),
  ];
  final OutputStream output = OutputStream();
  final ZipEncoder encoder = ZipEncoder()..startEncode(output);
  // 每个 XML 以 UTF-8 编码写入 ZIP；条目名只含固定 ASCII 路径。
  for (final (String name, String content) in files) {
    final List<int> bytes = utf8.encode(content);
    encoder.addFile(ArchiveFile(name, bytes.length, bytes));
  }
  encoder.endEncode();
  final List<int> encoded = output.getBytes();
  // ZIP 编码失败不应返回空文件，明确报错让调用方不提示已保存。
  if (encoded.isEmpty) throw StateError('工时 XLSX 编码失败');
  return encoded is Uint8List ? encoded : Uint8List.fromList(encoded);
}

/// 生成保存对话框默认文件名：MingYp-work-hours-2026-12.xlsx。
String workReportFileName(String month) => 'MingYp-work-hours-$month.xlsx';
// #endregion

// #region OOXML 模板
const String _xmlHead =
    '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n';
const String _mainNs = 'http://schemas.openxmlformats.org/spreadsheetml/2006/main';
const String _relNs = 'http://schemas.openxmlformats.org/officeDocument/2006/relationships';

const String _contentTypesXml = '$_xmlHead'
    '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
    '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
    '<Default Extension="xml" ContentType="application/xml"/>'
    '<Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>'
    '<Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>'
    '</Types>';

const String _rootRelsXml = '$_xmlHead'
    '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
    '<Relationship Id="rId1" Type="$_relNs/officeDocument" Target="xl/workbook.xml"/>'
    '</Relationships>';

const String _workbookXml = '$_xmlHead'
    '<workbook xmlns="$_mainNs" xmlns:r="$_relNs">'
    '<sheets><sheet name="工时报表" sheetId="1" r:id="rId1"/></sheets>'
    '</workbook>';

const String _workbookRelsXml = '$_xmlHead'
    '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
    '<Relationship Id="rId1" Type="$_relNs/worksheet" Target="worksheets/sheet1.xml"/>'
    '</Relationships>';
// #endregion

// #region 工作表与单元格
/// 把二维行数据编码成 sheet1.xml：字符串用内联字符串，数字用数值单元格。
String _sheetXml(List<List<Object?>> rows) {
  final StringBuffer buffer = StringBuffer('$_xmlHead<worksheet xmlns="$_mainNs"><sheetData>');
  // 行号从 1 开始，逐行写出单元格。
  for (int r = 0; r < rows.length; r++) {
    buffer.write('<row r="${r + 1}">');
    // 每列按序号映射 A、B、C…，空值不写单元格。
    for (int c = 0; c < rows[r].length; c++) {
      final Object? value = rows[r][c];
      // 空值或空串不写单元格，导出文件更小且不影响阅读。
      if (value == null || (value is String && value.isEmpty)) continue;
      final String ref = '${_columnName(c)}${r + 1}';
      // 数字写入数值单元格，方便在 Excel 中直接求和计算。
      if (value is num) {
        buffer.write('<c r="$ref"><v>$value</v></c>');
      } else {
        final String text = _xmlEscape(value.toString());
        buffer.write('<c r="$ref" t="inlineStr"><is><t xml:space="preserve">$text</t></is></c>');
      }
    }
    buffer.write('</row>');
  }
  buffer.write('</sheetData></worksheet>');
  return buffer.toString();
}

/// 列序号转 Excel 列字母：0→A、25→Z、26→AA；工作表最多 10 列，但保持通用。
String _columnName(int index) {
  int n = index + 1;
  final StringBuffer buffer = StringBuffer();
  // 按 26 进制逐位取字母并逆序拼接。
  while (n > 0) {
    final int rem = (n - 1) % 26;
    buffer.write(String.fromCharCode(65 + rem));
    n = (n - 1) ~/ 26;
  }
  return String.fromCharCodes(buffer.toString().codeUnits.reversed);
}

/// XML 文本转义：只处理会破坏标签的五个字符，其余中文原样保留。
String _xmlEscape(String raw) => raw
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;')
    .replaceAll("'", '&apos;');
// #endregion
