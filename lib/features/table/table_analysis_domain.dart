// 职责：自由表格矩形选区统计、十进制精确计算和按列整行排序，全部为无副作用纯逻辑。
// 对外入口：TableRange、summarizeTableRange、sortTableRows。
// 取舍：只接受不带单位/千分位的普通十进制数字，求和不经 double，平均值四舍五入到八位小数。
//       排序让整行连同排版一起移动；空值总在末尾，同值保留原顺序，不自动识别表头。

import 'table_domain.dart';
import 'table_formula_domain.dart';

// #region 范围与十进制
/// 闭区间坐标；界面与纯逻辑共用同一份范围，防止统计和排序使用不同的行端点。
class TableRange {
  /// 坐标由调用方选择，使用前统一校验，不静默夹取为另一块数据。
  const TableRange({
    required this.firstRow,
    required this.lastRow,
    required this.firstCol,
    required this.lastCol,
  });

  /// 零基行列端点，均包含在范围内。
  final int firstRow;
  final int lastRow;
  final int firstCol;
  final int lastCol;

  /// 地址采用与编辑器相同的列字母，用户能核对实际范围。
  String get label =>
      '${String.fromCharCode(65 + firstCol)}${firstRow + 1}'
      ':${String.fromCharCode(65 + lastCol)}${lastRow + 1}';

  /// 拒绝反向、越界或课程表范围，避免无效选区显示似乎可信的结果。
  void validate(TableDoc doc) {
    // 自由表格文字才适合通用统计，课程数据有独立语义。
    if (doc.kind != TableKind.free) throw ArgumentError('此操作仅适用于自由表格');
    // 所有端点都必须在原表内且按先后排列，不能遗漏最后一行或一列。
    if (firstRow < 0 ||
        firstCol < 0 ||
        lastRow < firstRow ||
        lastCol < firstCol ||
        lastRow >= doc.rowCount ||
        lastCol >= doc.colCount) {
      throw const FormatException('请选择表内有效的起止行列');
    }
  }
}

/// 十进制整数系数与小数位数，计算时避免二进制浮点舍入影响求和和排序。
class _Decimal {
  // 数据只在完成数字解析后创建，小数位始终非负。
  const _Decimal(this.coefficient, this.scale);
  final BigInt coefficient;
  final int scale;

  // 对齐小数位后比较整数，不能用字符串比较把 10 排到 2 前面。
  int compareTo(_Decimal other) {
    final int common = scale > other.scale ? scale : other.scale;
    return (coefficient * BigInt.from(10).pow(common - scale)).compareTo(
      other.coefficient * BigInt.from(10).pow(common - other.scale),
    );
  }
}

// 正负号、小数点和数字组成完整普通十进制；拒绝公式、科学计数法、货币和千分位。
final RegExp _numberPattern = RegExp(
  r'^[+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)$',
);

// 非数字返回 null 供统计忽略；过长数字明确拒绝，避免大整数工作量无上限。
_Decimal? _parseNumber(String source) {
  final String text = source.trim();
  // 空格和文字不成为零；只有完整的数字才进入算术。
  if (!_numberPattern.hasMatch(text)) return null;
  // 远高于常用金额/计数精度的上限只用于资源保护，不截短数字产生错误答案。
  if (text.length > 1000) {
    throw const FormatException('单格数字超过 1000 字符，请缩短后再计算或排序');
  }
  final int dot = text.indexOf('.');
  final int scale = dot < 0 ? 0 : text.length - dot - 1;
  final String digits = text.replaceAll('.', '').replaceFirst('+', '');
  return _Decimal(BigInt.parse(digits), scale);
}

// 输出精确十进制并去掉小数末尾零，不转换成可能溢出的 double。
String _decimalText(BigInt coefficient, int scale) {
  // 零无需保留符号或小数尾零，便于复制到其他工具继续计算。
  if (coefficient == BigInt.zero) return '0';
  final String sign = coefficient.isNegative ? '-' : '';
  final String digits = coefficient.abs().toString().padLeft(scale + 1, '0');
  // 整数没有小数点，不能为显示补出无意义的 .0。
  if (scale == 0) return '$sign$digits';
  final int split = digits.length - scale;
  final String fraction = digits
      .substring(split)
      .replaceFirst(RegExp(r'0+$'), '');
  return fraction.isEmpty
      ? '$sign${digits.substring(0, split)}'
      : '$sign${digits.substring(0, split)}.$fraction';
}
// #endregion

// #region 统计
/// 冻结选区的格数与算术文本；没有数字时求和/平均为空，不冒充零结果。
class TableRangeSummary {
  /// 统计由纯函数一次生成，展示与复制共用相同的口径。
  const TableRangeSummary({
    required this.total,
    required this.nonEmpty,
    required this.numbers,
    required this.sum,
    required this.average,
  });
  final int total;
  final int nonEmpty;
  final int numbers;
  final String? sum;
  final String? average;
}

/// 只读取范围内文字；文字与空格分开计数，数字精确求和，平均值最多八位小数。
TableRangeSummary summarizeTableRange(TableDoc doc, TableRange range) {
  range.validate(doc);
  int nonEmpty = 0;
  final List<_Decimal> values = <_Decimal>[];
  int scale = 0;
  final formulas = TableFormulaEvaluator(doc);
  // 遍历用户明确选择的矩形，排版和未保存状态不影响算术口径。
  for (int row = range.firstRow; row <= range.lastRow; row++) {
    // 逐列统计，空白不按数字零处理。
    for (int col = range.firstCol; col <= range.lastCol; col++) {
      // 求值失败时整份统计拒绝，不能忽略错误格后给出看似完整的数值合计。
      if (formulas.errorAt(row, col) != null)
        throw FormatException(
          '${String.fromCharCode(65 + col)}${row + 1} 公式错误，请修正后统计',
        );
      final String text = formulas.textAt(row, col).trim();
      // 非空计数包括文字，数字计数只包含完整十进制。
      if (text.isNotEmpty) nonEmpty++;
      final _Decimal? value = _parseNumber(text);
      // 文字不参加求和，保留数字项供统一对齐精度。
      if (value != null) {
        values.add(value);
        // 使用最高小数位避免把低精度格强行舍入后累加。
        if (value.scale > scale) scale = value.scale;
      }
    }
  }
  BigInt sum = BigInt.zero;
  // 系数全部提升到相同精度后相加，0.1 + 0.2 能精确显示 0.3。
  for (final _Decimal value in values) {
    sum += value.coefficient * BigInt.from(10).pow(scale - value.scale);
  }
  String? average;
  // 无数字时不除零，也不把一块文字表报成平均值零。
  if (values.isNotEmpty) {
    final BigInt numerator = sum.abs() * BigInt.from(10).pow(8);
    final BigInt denominator =
        BigInt.from(values.length) * BigInt.from(10).pow(scale);
    BigInt rounded = numerator ~/ denominator;
    // 使用绝对值四舍五入后恢复符号，正负数按相同规则处理一半的边界。
    if ((numerator % denominator) * BigInt.two >= denominator) {
      rounded += BigInt.one;
    }
    average = _decimalText(sum.isNegative ? -rounded : rounded, 8);
  }
  return TableRangeSummary(
    total:
        (range.lastRow - range.firstRow + 1) *
        (range.lastCol - range.firstCol + 1),
    nonEmpty: nonEmpty,
    numbers: values.length,
    sum: values.isEmpty ? null : _decimalText(sum, scale),
    average: average,
  );
}
// #endregion

// #region 排序
/// 根据选定列排序行范围，所有列和格子排版一同移动；同值稳定，空值始终最后。
TableDoc sortTableRows(
  TableDoc doc,
  TableRange range, {
  required int column,
  required bool numeric,
  required bool descending,
  required bool keepFirstRow,
}) {
  range.validate(doc);
  // 排序列必须属于选区，防止菜单残留另一个列号而排序了错误字段。
  if (column < range.firstCol || column > range.lastCol) {
    throw const FormatException('请选择范围内的一列作为排序依据');
  }
  final int first = range.firstRow + (keepFirstRow ? 1 : 0);
  final List<int> order = <int>[];
  final Map<int, String> keys = <int, String>{};
  final Map<int, _Decimal> numbers = <int, _Decimal>{};
  final formulas = TableFormulaEvaluator(doc);
  // 一次解析所有排序键，数值模式遇到非数字整批拒绝，不能私自混排成另一口径。
  for (int row = first; row <= range.lastRow; row++) {
    order.add(row);
    // 排序键取当前快照显示值，排序后坐标引用按用户选定规则重新计算且不改写地址。
    if (formulas.errorAt(row, column) != null)
      throw const FormatException('排序列含错误公式，请先修正');
    final String text = formulas.textAt(row, column).trim();
    keys[row] = text;
    // 空值在两种方向都放最后；非空数字先完成严格解析。
    if (numeric && text.isNotEmpty) {
      final _Decimal? number = _parseNumber(text);
      // 非数字明确给出地址，用户可修正或主动切换文本排序。
      if (number == null) {
        throw FormatException(
          '${String.fromCharCode(65 + column)}${row + 1} 不是纯十进制数字，请修正或改用文本排序',
        );
      }
      numbers[row] = number;
    }
  }
  // 补入原始行号作为最终比较键，避免 Dart 的非稳定 sort 改变同值行的顺序。
  order.sort((int a, int b) {
    final String left = keys[a]!;
    final String right = keys[b]!;
    // 两空值按原序排列，一空值固定排末，不随降序反转。
    if (left.isEmpty || right.isEmpty) {
      return left.isEmpty == right.isEmpty
          ? a.compareTo(b)
          : (left.isEmpty ? 1 : -1);
    }
    final int comparison = numeric
        ? numbers[a]!.compareTo(numbers[b]!)
        : left.compareTo(right);
    // 同值保留原行次序，表头与范围外行不参与。
    if (comparison == 0) return a.compareTo(b);
    return descending ? -comparison : comparison;
  });
  return doc.copyWith(
    cells: List<List<TableCellData>>.unmodifiable(<List<TableCellData>>[
      // 整行移动保持字段关联；范围外的行、表头及其他设置原样保留。
      for (int row = 0; row < doc.rowCount; row++)
        List<TableCellData>.unmodifiable(
          doc.cells[row >= first && row <= range.lastRow
              ? order[row - first]
              : row],
        ),
    ]),
  );
}
// #endregion
