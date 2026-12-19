// 职责：自由表格基础公式的纯求值与显示；入口TableFormulaEvaluator。
// 取舍：仅主动设为公式的单元格计算，坐标引用始终指向当前坐标；精确分数运算，最终最多8位小数。
// 支持普通十进制、四则、括号、A1引用与SUM/AVERAGE/MIN/MAX/COUNT/ROUND；不执行Dart/JS或外部数据表达式。
import 'table_domain.dart';

/// 一份不可变表格对应一套求值缓存，编辑后由调用方创建新实例。
class TableFormulaEvaluator {
  /// 只接受调用方传入的表格快照，不读取数据库、系统时间或其他表。
  TableFormulaEvaluator(this.document);
  final TableDoc document;
  final Map<int, _Fraction> _values = {};
  final Map<int, String> _errors = {};
  final Set<int> _visiting = {};

  /// 普通文字原样展示，公式失败显示明确错误码，不伪造为零或空白。
  String textAt(int row, int col) {
    final cell = document.cellAt(row, col);
    // 旧表没有主动公式标记，即使文字以等号开头也继续作为原文。
    if (!cell.isFormula) return cell.text;
    // 公式求值错误转为固定可修正错误码，原公式原文保留，不按零值掩盖错误。
    try {
      return _formula(row, col).format();
    } on _FormulaFailure catch (error) {
      // 错误码只影响计算显示，原公式文本始终完整保留供编辑修正。
      return error.message;
    }
  }

  /// 统计与导出可先检查公式错误，避免把错误格忽略后仍宣称得到完整数值结果。
  String? errorAt(int row, int col) {
    // 普通文字不属于公式错误，不改变既有文本统计规则。
    if (!document.cellAt(row, col).isFormula) return null;
    final value = textAt(row, col);
    return value.startsWith('#') ? value : null;
  }

  /// 将坐标解析到本表真实边界，超出A1:L60也不夹取成另一个合法单元格。
  (int, int) _address(String token) {
    final match = RegExp(r'^([A-Za-z]+)([1-9][0-9]*)$').firstMatch(token);
    // 坐标必须完整匹配，函数名或不完整地址不能误当单元格。
    if (match == null) throw const _FormulaFailure('#引用无效');
    int col = 0;
    // 字母按电子表格坐标转换，实际列仍必须属于当前文档。
    for (final unit in match.group(1)!.toUpperCase().codeUnits) {
      col = col * 26 + unit - 64;
      // 过长列名提前拒绝，避免无意义大整数或整数溢出。
      if (col > document.colCount) throw const _FormulaFailure('#引用越界');
    }
    final line = int.tryParse(match.group(2)!);
    // 只读真实表内格子，不能利用cellAt的越界空值容错制造零结果。
    if (line == null || line < 1 || line > document.rowCount || col < 1)
      throw const _FormulaFailure('#引用越界');
    return (line - 1, col - 1);
  }

  /// 范围函数忽略文字与空白；直接四则引用空白按零、引用非数字文字报错。
  _Fraction? _number(int row, int col, {bool ignoreText = false}) {
    final cell = document.cellAt(row, col);
    // 公式引用必须递归求值，不能把算式本身当普通文字忽略。
    if (cell.isFormula) return _formula(row, col);
    final text = cell.text.trim();
    // 范围里的空白不参与平均数分母，直接空引用则沿用常见的零语义。
    if (text.isEmpty) return ignoreText ? null : _Fraction.zero;
    final value = _Fraction.parse(text);
    // 非数字文字只在函数引用中忽略，普通四则不得悄悄按零计算。
    if (value == null && !ignoreText) throw const _FormulaFailure('#引用非数字');
    return value;
  }

  /// 递归缓存依赖结果并拒绝循环，引用深度和数值复杂度均有明确技术预算。
  _Fraction _formula(int row, int col) {
    final key = row * document.colCount + col;
    // 已成功或已失败的公式均复用同一快照结果，避免重复解析整个依赖图。
    if (_values.containsKey(key)) return _values[key]!;
    // 缓存错误同样保留可解释原因，不把失败重新计算成另一种结果。
    if (_errors.containsKey(key)) throw _FormulaFailure(_errors[key]!);
    // 当前依赖链出现相同格子说明循环引用，宁可拒绝也不能无限递归。
    if (_visiting.contains(key)) throw const _FormulaFailure('#循环引用');
    // 异常长依赖链提前停止，防止用户公式耗尽移动端调用栈。
    if (_visiting.length >= 128) throw const _FormulaFailure('#引用过深');
    _visiting.add(key);
    try {
      final source = document.cellAt(row, col).text.trim();
      // 主动公式必须以等号开头，空算式或超过编辑器预算时给明确错误。
      if (!source.startsWith('=') || source.length <= 1 || source.length > 1000)
        throw const _FormulaFailure('#公式格式错误');
      final parser = _FormulaParser(
        source.substring(1),
        reference: (address, ignore) {
          final (r, c) = _address(address);
          return _number(r, c, ignoreText: ignore);
        },
        range: (first, last) {
          final (r1, c1) = _address(first);
          final (r2, c2) = _address(last);
          // 范围必须从左上到右下，反向范围不静默交换用户写法。
          if (r1 > r2 || c1 > c2) throw const _FormulaFailure('#范围无效');
          final values = <_Fraction>[];
          // 范围只读本表内已经验证的矩形，不跨表或访问外部资源。
          for (int r = r1; r <= r2; r++) {
            // 文字格不进入SUM/AVERAGE，公式错误则整体传播。
            for (int c = c1; c <= c2; c++) {
              final value = _number(r, c, ignoreText: true);
              // 只收真实数字，空格不会增加平均值分母。
              if (value != null) values.add(value);
            }
          }
          return values;
        },
      );
      final result = parser.evaluate();
      _values[key] = result;
      return result;
    } on _FormulaFailure catch (error) {
      // 当前快照依赖不变，错误也缓存；修正单元格后新实例重新求值。
      _errors[key] = error.message;
      rethrow;
    } finally {
      // 结束当前依赖访问，不让一个错误污染后续无关格子的循环判断。
      _visiting.remove(key);
    }
  }
}

/// 仅承载固定中文错误码，纯层不依赖界面或原始平台异常。
class _FormulaFailure implements Exception {
  /// 错误码直接对应用户可修正的公式问题。
  const _FormulaFailure(this.message);
  final String message;
}

/// 精确有理数使小数相加与连续除法不提前经过二进制浮点舍入。
class _Fraction {
  /// 统一约分和符号，限制异常巨量运算，防止表格求值无限占用资源。
  factory _Fraction(BigInt numerator, BigInt denominator) {
    // 除零必须传播错误，不把无穷数当普通单元格值保存。
    if (denominator == BigInt.zero) throw const _FormulaFailure('#除数为零');
    // 运算预算独立于显示精度，超限整式拒绝而非截断大整数。
    if (numerator.bitLength > 8192 || denominator.bitLength > 8192)
      throw const _FormulaFailure('#数字过大');
    final divisor = numerator.gcd(denominator);
    final sign = denominator.isNegative ? -BigInt.one : BigInt.one;
    return _Fraction._(
      numerator ~/ divisor * sign,
      denominator ~/ divisor * sign,
    );
  }

  /// 私有构造只接收已经归一化的分子分母。
  const _Fraction._(this.numerator, this.denominator);
  final BigInt numerator, denominator;
  static final zero = _Fraction._(BigInt.zero, BigInt.one);

  /// 普通十进制以整数系数解析，文字返回空供范围函数忽略。
  static _Fraction? parse(String text) {
    // 不自动识别千分位、科学计数法或带单位文字，保持原表统计的十进制口径。
    if (!RegExp(r'^[+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)$').hasMatch(text))
      return null;
    // 超长数字明确拒绝，避免先构造巨量BigInt再判断大小。
    if (text.length > 1000) throw const _FormulaFailure('#数字过长');
    final dot = text.indexOf('.');
    final scale = dot < 0 ? 0 : text.length - dot - 1;
    return _Fraction(
      BigInt.parse(text.replaceAll('.', '').replaceFirst('+', '')),
      BigInt.from(10).pow(scale),
    );
  }

  /// 加法保持精确分母，归一化在结果构造时统一处理。
  _Fraction add(_Fraction other) => _Fraction(
    numerator * other.denominator + other.numerator * denominator,
    denominator * other.denominator,
  );

  /// 乘法不提前按显示位数舍入，后续依赖仍使用精确值。
  _Fraction multiply(_Fraction other) =>
      _Fraction(numerator * other.numerator, denominator * other.denominator);

  /// 除法交统一构造拒绝零分母，不返回NaN或Infinity。
  _Fraction divide(_Fraction other) =>
      _Fraction(numerator * other.denominator, denominator * other.numerator);

  /// 一元负号只翻分子，避免与减法优先级混淆。
  _Fraction get negative => _Fraction._(-numerator, denominator);

  /// 最终显示四舍五入到最多8位小数，与现有表格平均值精度一致。
  String format() {
    const scale = 100000000;
    final scaled = numerator.abs() * BigInt.from(scale);
    BigInt value = scaled ~/ denominator;
    // 对绝对值进行半入舍入后恢复符号，正负数使用相同边界。
    if (scaled.remainder(denominator) * BigInt.two >= denominator)
      value += BigInt.one;
    // 舍入为零时不显示负零，方便后续复制和统计。
    if (value == BigInt.zero) return '0';
    final digits = value.toString().padLeft(9, '0');
    final split = digits.length - 8;
    final tail = digits.substring(split).replaceFirst(RegExp(r'0+$'), '');
    return '${numerator.isNegative ? '-' : ''}${digits.substring(0, split)}${tail.isEmpty ? '' : '.$tail'}';
  }
}

/// 小型白名单语法解析器，不使用动态执行或把输入传给其他语言解释。
class _FormulaParser {
  /// 引用回调由同一表格求值器注入，解析器本身只处理语法和算术。
  _FormulaParser(
    String source, {
    required this.reference,
    required this.range,
  }) {
    final pattern = RegExp(
      r'\s+|(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)|[A-Za-z]+[0-9]*|[+\-*/(),:]',
    );
    int end = 0;
    // 全部字符必须被白名单token覆盖，未知字符不能静默跳过。
    for (final match in pattern.allMatches(source)) {
      // 匹配之间的空洞代表非法字符，整式立即拒绝。
      if (match.start != end) throw const _FormulaFailure('#未知公式字符');
      end = match.end;
      final token = match.group(0)!.trim();
      // 空白不进入语法token列表，其他文字按原样保存后统一识别。
      if (token.isNotEmpty) _tokens.add(token);
    }
    // 末尾无法识别的字符也必须拒绝，不能截掉后半条算式。
    if (end != source.length || _tokens.isEmpty)
      throw const _FormulaFailure('#公式格式错误');
  }
  final _Fraction? Function(String address, bool ignoreText) reference;
  final List<_Fraction> Function(String first, String last) range;
  final List<String> _tokens = [];
  int _index = 0, _depth = 0;

  /// 读取当前token，结束使用空串哨兵而非访问越界。
  String get _current => _index < _tokens.length ? _tokens[_index] : '';

  /// 完整消费且没有多余token才接受结果，避免把残缺表达式当成成功计算。
  _Fraction evaluate() {
    final result = _expression();
    // 尾部多余数字、坐标或括号说明用户输入不完整。
    if (_index != _tokens.length) throw const _FormulaFailure('#公式格式错误');
    return result;
  }

  /// 精确消费标点，不把缺失右括号或分隔符自动补成另一条公式。
  void _expect(String token) {
    // 显式要求当前token，失败时保持完整原式供用户修正。
    if (_current != token) throw const _FormulaFailure('#公式格式错误');
    _index++;
  }

  /// 加减的优先级低于乘除，循环只消费本层操作符。
  _Fraction _expression() {
    var value = _term();
    // 函数参数逗号或右括号自然结束当前表达式。
    while (_current == '+' || _current == '-') {
      final subtract = _current == '-';
      _index++;
      final right = _term();
      value = value.add(subtract ? right.negative : right);
    }
    return value;
  }

  /// 同级乘除从左到右求值，与普通算术输入保持一致。
  _Fraction _term() {
    var value = _factor();
    // 先完成每段乘除，再把结果交上层加减。
    while (_current == '*' || _current == '/') {
      final divide = _current == '/';
      _index++;
      final right = _factor();
      value = divide ? value.divide(right) : value.multiply(right);
    }
    return value;
  }

  /// 因子仅允许一元符号、括号、数字、坐标或两种白名单函数。
  _Fraction _factor() {
    _depth++;
    // 防止大量嵌套括号或一元符号耗尽调用栈。
    if (_depth > 128) throw const _FormulaFailure('#公式嵌套过深');
    // 无论解析成功还是抛错都要在 finally 里释放深度预算。
    try {
      final token = _current;
      // 一元符号递归绑定下一因子，不影响后面的乘除优先级。
      if (token == '+' || token == '-') {
        _index++;
        final value = _factor();
        return token == '-' ? value.negative : value;
      }
      // 括号内完整按四则规则处理，必须有匹配的右括号。
      if (token == '(') {
        _index++;
        final value = _expression();
        _expect(')');
        return value;
      }
      final number = _Fraction.parse(token);
      // 完整十进制数字直接成为精确常数。
      if (number != null) {
        _index++;
        return number;
      }
      // 字母加行号只能是本表坐标，不支持跨表、命名范围或外部链接。
      if (RegExp(r'^[A-Za-z]+[1-9][0-9]*$').hasMatch(token)) {
        _index++;
        return reference(token, false)!;
      }
      final name = token.toUpperCase();
      // 仅开放明确的白名单函数，未知函数不能被解释为代码或常量。
      if (name == 'SUM' ||
          name == 'AVERAGE' ||
          name == 'MIN' ||
          name == 'MAX' ||
          name == 'COUNT' ||
          name == 'ROUND') {
        return _function(name);
      }
      throw const _FormulaFailure('#未知公式或函数');
    } finally {
      // 每个因子完成后释放深度预算，不把同层长算式误当递归过深。
      _depth--;
    }
  }

  /// 范围和单引用忽略普通文字，表达式参数必须产生有效数字，错误公式整式传播。
  ///
  /// 支持 SUM/AVERAGE/MIN/MAX/COUNT/ROUND；ROUND 第一个参数为数值或表达式，第二个为 0～8 的整数位数。
  _Fraction _function(String name) {
    _index++;
    _expect('(');
    final values = <_Fraction>[];
    int? roundDigits;
    // 允许空SUM但不允许空平均数，参数间必须使用英文逗号。
    if (_current != ')') {
      // 每轮至少消费一个参数，损坏语法会抛错而非无限循环。
      while (true) {
        final first = _current;
        final next = _index + 1 < _tokens.length ? _tokens[_index + 1] : '';
        final address = RegExp(r'^[A-Za-z]+[1-9][0-9]*$').hasMatch(first);
        // 两个地址用冒号连接时只在函数参数位置解释为范围。
        if (address && next == ':') {
          _index += 2;
          final last = _current;
          _index++;
          values.addAll(range(first, last));
        // ROUND 的第二个参数允许是纯整数常量，表示保留小数位数。
        } else if (name == 'ROUND' && values.isNotEmpty && RegExp(r'^[0-9]+$').hasMatch(first)) {
          final int digits = int.parse(first);
          // 位数只接受 0～8，超出时明确报错而不截断。
          if (digits < 0 || digits > 8) {
            throw const _FormulaFailure('#保留位数需为0到8');
          }
          roundDigits = digits;
          _index++;
        // 单地址参数：只取该格数字，文字与空白不参与 COUNT/AVERAGE 等统计。
        } else if (address && (next == ',' || next == ')')) {
          // 单地址函数参数与范围使用相同的忽略文字/空白规则。
          _index++;
          final value = reference(first, true);
          // 无数字单引用不增加平均值分母。
          if (value != null) values.add(value);
        // 其他参数按表达式求值，支持嵌套函数与四则运算。
        } else {
          // 普通参数允许四则与嵌套函数，必须完整得到一个数值。
          values.add(_expression());
        }
        // 只有逗号继续下一个参数，其他token交右括号校验明确拒绝。
        if (_current != ',') break;
        _index++;
      }
    }
    _expect(')');
    var sum = _Fraction.zero;
    // 使用精确加法聚合所有已确认数字，显示舍入仅发生在最终单元格。
    for (final value in values) {
      sum = sum.add(value);
    }
    // SUM、COUNT 对空集合有明确结果：SUM 为零，COUNT 为零个数字。
    if (name == 'SUM') return sum;
    if (name == 'COUNT') return _Fraction(BigInt.from(values.length), BigInt.one);
    // 没有数字时不把平均值、最值或舍入结果伪造为零。
    if (values.isEmpty) {
      if (name == 'ROUND') {
        // ROUND 只有一个数值参数，缺失时按没有数字报错。
        throw const _FormulaFailure('#没有可舍入的数字');
      }
      throw const _FormulaFailure('#没有可计算数字');
    }
    // ROUND 只使用第一个数值参数与位数，按精确分数做四舍五入。
    if (name == 'ROUND') {
    final int digits = roundDigits ?? 0;
    final _Fraction value = values.first;
    final BigInt factor = BigInt.from(10).pow(digits);
    // 直接以「分子 × 10^位数 ÷ 分母」做半入舍入，避免中间分母膨胀。
    final BigInt scaledNumerator = value.numerator * factor;
    final BigInt quotient = scaledNumerator.abs() ~/ value.denominator;
    final BigInt remainder = scaledNumerator.abs().remainder(value.denominator);
    // 余数达到分母一半时进位，负数在最后恢复符号。
    final BigInt magnitude =
        remainder * BigInt.two >= value.denominator ? quotient + BigInt.one : quotient;
    final BigInt rounded = scaledNumerator.isNegative ? -magnitude : magnitude;
    return _Fraction(rounded, factor);
    }
    // MIN/MAX 取集合中的最小值或最大值，均基于精确分数比较。
    if (name == 'MIN' || name == 'MAX') {
      _Fraction best = values.first;
      // 逐个与当前最值比较，交叉相乘避免浮点误差。
      for (final _Fraction value in values.skip(1)) {
        final bool less = value.numerator * best.denominator <
            best.numerator * value.denominator;
        // MIN 取更小值，MAX 取更大值。
        if (name == 'MIN' ? less : !less) best = value;
      }
      return best;
    }
    // 其余只有 AVERAGE：用总和除以真实数字个数。
    return sum.divide(_Fraction(BigInt.from(values.length), BigInt.one));
  }

}
