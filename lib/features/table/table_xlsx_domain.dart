// ─────────────────────────────────────────────────────────────
// 文件：lib/features/table/table_xlsx_domain.dart
// 职责：自由表格的 XLSX（Excel 2007+）编码与解码：最小 OOXML 工作簿，读回首个工作表为纯文字表格。
// 对外入口：encodeTableXlsx、decodeTableXlsx。
// 取舍：不引入新依赖：用已有 archive 写/读 ZIP、xml 解析工作簿；导出保留全部单元格原始文本（含公式文本）不写公式；
//       导入只读取首工作表，共享字符串/内联字符串/数字/布尔等文本都按显示内容转为文本，
//       最多 60 行 × 12 列（与编辑器上限一致），超出整批拒绝；空白行/列保留原表格尺寸。
// ─────────────────────────────────────────────────────────────

import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:path/path.dart' as p;
import 'package:xml/xml.dart';

import 'table_domain.dart';
import 'table_batch_domain.dart' show TableTextBlock;

// #region 导出 XLSX
/// 把表格当前快照编码为最小 xlsx 字节：所有单元格文字以内联字符串保存（不执行公式）。
Uint8List encodeTableXlsx(TableDoc doc) {
  final StringBuffer sheet = StringBuffer(
    '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n'
    '<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>',
  );
  // 逐行写出全部单元格（包括空字符串），让导入后仍保留原行列尺寸。
  for (int row = 0; row < doc.rowCount; row++) {
    sheet.write('<row r="${row + 1}">');
    // 每列按 A、B、C… 坐标写入内联字符串；文本做 XML 转义。
    for (int col = 0; col < doc.colCount; col++) {
      final String ref = '${_xlsxColumnName(col)}${row + 1}';
      final String text = _xmlEscape(doc.cellAt(row, col).text);
      sheet.write('<c r="$ref" t="inlineStr"><is><t xml:space="preserve">$text</t></is></c>');
    }
    sheet.write('</row>');
  }
  sheet.write('</sheetData></worksheet>');
  const String head = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n';
  final List<(String, String)> files = <(String, String)>[
    ('[Content_Types].xml', '${head}<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
        '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
        '<Default Extension="xml" ContentType="application/xml"/>'
        '<Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>'
        '<Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>'
        '</Types>'),
    ('_rels/.rels', '${head}<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
        '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>'
        '</Relationships>'),
    ('xl/workbook.xml', '${head}<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" '
        'xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">'
        '<sheets><sheet name="表格" sheetId="1" r:id="rId1"/></sheets></workbook>'),
    ('xl/_rels/workbook.xml.rels', '${head}<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
        '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>'
        '</Relationships>'),
    ('xl/worksheets/sheet1.xml', sheet.toString()),
  ];
  final OutputStream output = OutputStream();
  final ZipEncoder encoder = ZipEncoder()..startEncode(output);
  // 每个 XML 以 UTF-8 写入 ZIP；条目名只含固定 ASCII 路径。
  for (final (String name, String content) in files) {
    final List<int> bytes = utf8.encode(content);
    encoder.addFile(ArchiveFile(name, bytes.length, bytes));
  }
  encoder.endEncode();
  final List<int> encoded = output.getBytes();
  // ZIP 编码失败不应返回空文件让用户以为导出成功。
  if (encoded.isEmpty) throw StateError('XLSX 编码失败');
  return encoded is Uint8List ? encoded : Uint8List.fromList(encoded);
}

/// 列下标转 Excel 列字母：0→A…25→Z、26→AA；与编辑器列字母规则一致。
String _xlsxColumnName(int index) {
  int n = index + 1;
  final StringBuffer buffer = StringBuffer();
  // 按 26 进制逐位取字母，再逆序拼接。
  while (n > 0) {
    final int rem = (n - 1) % 26;
    buffer.write(String.fromCharCode(65 + rem));
    n = (n - 1) ~/ 26;
  }
  return String.fromCharCodes(buffer.toString().codeUnits.reversed);
}

/// XML 文本转义：只处理会破坏标签的五个字符，其余中文/换行原样保留。
String _xmlEscape(String raw) => raw
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;')
    .replaceAll("'", '&apos;');
// #endregion

// #region 导入 XLSX
/// 解析 xlsx 字节的第一个工作表为自由表格；格式错误、超限或缺少工作表抛中文 FormatException。
TableDoc decodeTableXlsx(Uint8List bytes, {required String name}) {
  final Archive archive;
  try {
    archive = ZipDecoder().decodeBytes(bytes);
  } catch (_) {
    throw const FormatException('不是有效的 XLSX（ZIP）文件');
  }
  /// 读取 ZIP 内文本并解析 XML；失败统一转为中文格式错误。
  XmlDocument parsePart(String path) {
    final ArchiveFile? file = archive.findFile(path);
    // 缺少必要部件时说明文件不是完整 xlsx 或已被损坏。
    if (file == null) throw const FormatException('XLSX 文件缺少必要部件');
    try {
      final List<int> data = file.content as List<int>;
      return XmlDocument.parse(utf8.decode(data));
    } catch (_) {
      throw FormatException('XLSX 内部文件无法解析：$path');
    }
  }

  // 解析工作簿与关系，定位第一个工作表路径；缺失时回退惯例路径 sheet1.xml。
  String sheetPath = 'xl/worksheets/sheet1.xml';
  final ArchiveFile? workbookFile = archive.findFile('xl/workbook.xml');
  final ArchiveFile? relsFile = archive.findFile('xl/_rels/workbook.xml.rels');
  if (workbookFile != null && relsFile != null) {
    final XmlDocument workbook = parsePart('xl/workbook.xml');
    final XmlElement? firstSheet = workbook.descendantElements
        .where((XmlElement e) => e.name.local == 'sheet')
        .firstOrNull;
    final String? relId = firstSheet?.attributes
        .where((XmlAttribute a) => a.name.local == 'id')
        .firstOrNull
        ?.value;
    if (relId != null) {
      final XmlDocument rels = parsePart('xl/_rels/workbook.xml.rels');
      final XmlElement? rel = rels.descendantElements
          .where((XmlElement e) => e.name.local == 'Relationship' && e.getAttribute('Id') == relId)
          .firstOrNull;
      final String? target = rel?.getAttribute('Target');
      if (target != null && target.isNotEmpty) {
        final String normalized = target.startsWith('/') ? target.substring(1) : p.posix.join('xl', target);
        sheetPath = p.posix.normalize(normalized);
      }
    }
  }
  final XmlDocument sheet = parsePart(sheetPath);
  // 共享字符串表：每个 si 的多个 t 片段拼接为完整文字。
  final List<String> sharedStrings = <String>[];
  if (archive.findFile('xl/sharedStrings.xml') != null) {
    final XmlDocument shared = parsePart('xl/sharedStrings.xml');
    // 逐个 si 提取文字片段，保持原顺序。
    for (final XmlElement si in shared.descendantElements.where((XmlElement e) => e.name.local == 'si')) {
      sharedStrings.add(
        si.descendantElements
            .where((XmlElement e) => e.name.local == 't')
            .map((XmlElement e) => e.innerText)
            .join(),
      );
    }
  }
  final Map<int, Map<int, String>> grid = <int, Map<int, String>>{};
  int maxRow = 0;
  int maxCol = 0;
  // 逐行逐单元格读取；只读取首工作表，不执行任何公式或外部链接。
  for (final XmlElement row in sheet.descendantElements.where((XmlElement e) => e.name.local == 'row')) {
    for (final XmlElement cell in row.childElements.where((XmlElement e) => e.name.local == 'c')) {
      final String? ref = cell.getAttribute('r');
      // 坐标缺失的单元格无法定位，忽略它不影响其他单元格。
      if (ref == null) continue;
      final RegExpMatch? match = RegExp(r'^([A-Za-z]+)([1-9][0-9]*)$').firstMatch(ref);
      // 非 A1 形式坐标的单元格忽略，避免错误定位。
      if (match == null) continue;
      int col = 0;
      // 列字母转 0 基下标（A=0、Z=25、AA=26）。
      for (final int unit in match.group(1)!.toUpperCase().codeUnits) {
        col = col * 26 + unit - 64;
        // 超长列名提前拒绝，避免整数膨胀。
        if (col > TableTextBlock.maxCols) {
          throw const FormatException('XLSX 超过 60 行 × 12 列上限，请拆分后再导入');
        }
      }
      col -= 1;
      final int rowIndex = int.parse(match.group(2)!) - 1;
      // 超过编辑器行列上限时整批拒绝，不静默截断。
      if (rowIndex < 0 || rowIndex >= TableTextBlock.maxRows || col < 0) {
        throw const FormatException('XLSX 超过 60 行 × 12 列上限，请拆分后再导入');
      }
      final String type = cell.getAttribute('t') ?? '';
      String text = '';
      if (type == 'inlineStr') {
        text = cell.descendantElements
            .where((XmlElement e) => e.name.local == 't')
            .map((XmlElement e) => e.innerText)
            .join();
      } else {
        final String? value = cell.childElements
            .where((XmlElement e) => e.name.local == 'v')
            .firstOrNull
            ?.innerText;
        // 共享字符串按索引取表；索引越界或非数字按空文本处理。
        if (type == 's') {
          final int? index = int.tryParse(value ?? '');
          if (index != null && index >= 0 && index < sharedStrings.length) {
            text = sharedStrings[index];
          }
        } else if (type == 'b') {
          text = value == '1' ? 'TRUE' : 'FALSE';
        } else {
          text = value ?? '';
        }
      }
      (grid[rowIndex] ??= <int, String>{})[col] = text;
      if (rowIndex + 1 > maxRow) maxRow = rowIndex + 1;
      if (col + 1 > maxCol) maxCol = col + 1;
    }
  }
  // 空工作表也生成 1×1 的空自由表格，避免返回 0 行文档。
  final int rows = maxRow < 1 ? 1 : maxRow;
  final int cols = maxCol < 1 ? 1 : maxCol;
  final List<List<TableCellData>> cells = List<List<TableCellData>>.generate(
    rows,
    (int r) => List<TableCellData>.generate(
      cols,
      (int c) => TableCellData(text: grid[r]?[c] ?? ''),
      growable: false,
    ),
    growable: false,
  );
  final String cleanName = name.trim().isEmpty ? '导入的表格' : name.trim();
  return TableDoc(
    name: cleanName,
    kind: TableKind.free,
    rowCount: rows,
    colCount: cols,
    cells: cells,
  );
}
// #endregion
