// ─────────────────────────────────────────────────────────────
// 文件：lib/features/calc/calc_expression.dart
// 职责：算式分词、递归下降求值、公式参数识别与结果格式化；纯函数无副作用。
// 对外入口：CalcException、CalcAngleMode、evaluateExpression、formatCalcNumber、calcExpressionVariables。
// 取舍：不引入第三方表达式库——语法范围小，错误信息需要全中文且能指出原因；
//       角度制与弧度制作为入参显式传入，模块内不保存可变全局状态。
// ─────────────────────────────────────────────────────────────

import 'dart:math' as math;

// #region 异常与角度制
/// 算式错误：消息直接面向用户，页面原样展示，不吞掉原因。
class CalcException implements Exception {
  /// 只保存可读中文说明，不携带内部堆栈。
  const CalcException(this.message);

  /// 出错原因，例如「不能除以零」。
  final String message;

  @override
  String toString() => message;
}

/// 三角函数按角度制还是弧度制解释；默认角度制，符合日常计算器习惯。
enum CalcAngleMode {
  /// 输入 30 表示 30°。
  degree,

  /// 输入 30 表示 30 弧度。
  radian,
}
// #endregion

// #region 词法分析
// 词法单元类型；括号和阶乘单独成类，便于语法层直接判断。
enum _TokenKind {
  number,
  identifier,
  operator,
  leftParen,
  rightParen,
  factorial,
}

// 一个词法单元；数值型直接带出 double，避免后续重复解析。
class _Token {
  const _Token(this.kind, this.text, {this.value = 0});

  final _TokenKind kind;
  final String text;
  final double value;
}

// 单个字符是否为十进制数字。
bool _isDigit(String char) {
  final int code = char.codeUnitAt(0);
  return code >= 48 && code <= 57;
}

// 标识符只认英文字母和圆周率符号，函数名与常量都用它。
bool _isLetter(String char) =>
    (char.codeUnitAt(0) >= 65 && char.codeUnitAt(0) <= 90) ||
    (char.codeUnitAt(0) >= 97 && char.codeUnitAt(0) <= 122) ||
    char == 'π';

// 把源码切成词法单元；无法识别的字符立即报错，不猜用户意图。
List<_Token> _tokenize(String source) {
  final List<_Token> tokens = <_Token>[];
  int index = 0;
  while (index < source.length) {
    final String char = source[index];
    if (char == ' ' || char == '\t') {
      index++;
      continue;
    }
    // 数字：允许一个小数点，不解析科学计数法，避免和乘方符号混淆。
    if (_isDigit(char) || char == '.') {
      final int start = index;
      bool seenDot = false;
      while (index < source.length) {
        final String next = source[index];
        if (_isDigit(next)) {
          index++;
          continue;
        }
        if (next == '.' && !seenDot) {
          seenDot = true;
          index++;
          continue;
        }
        break;
      }
      // 科学计数法：数字后紧跟 e/E 且后面确实是整数指数时才并入数字。
      // 这样结果回填的 1.2e+12 能继续参与运算，而单独输入 2e 仍按 2×e 解释。
      if (index < source.length &&
          (source[index] == 'e' || source[index] == 'E')) {
        int look = index + 1;
        if (look < source.length &&
            (source[look] == '+' || source[look] == '-')) {
          look++;
        }
        if (look < source.length && _isDigit(source[look])) {
          index++; // 跳过 e/E
          if (source[index] == '+' || source[index] == '-') index++;
          while (index < source.length && _isDigit(source[index])) {
            index++;
          }
        }
      }
      final String text = source.substring(start, index);
      final double? value = double.tryParse(text);
      if (value == null) throw CalcException('数字格式不正确：$text');
      tokens.add(_Token(_TokenKind.number, text, value: value));
      continue;
    }
    if (_isLetter(char)) {
      final int start = index;
      while (index < source.length && _isLetter(source[index])) {
        index++;
      }
      tokens.add(
        _Token(
          _TokenKind.identifier,
          source.substring(start, index).toLowerCase(),
        ),
      );
      continue;
    }
    // 全角运算符号按半角处理，键盘和输入法给的符号都能用。
    switch (char) {
      case '+':
      case '-':
      case '*':
      case '/':
      case '%':
      case '^':
        tokens.add(_Token(_TokenKind.operator, char));
        index++;
      case '×':
        tokens.add(const _Token(_TokenKind.operator, '*'));
        index++;
      case '÷':
        tokens.add(const _Token(_TokenKind.operator, '/'));
        index++;
      case '−':
        tokens.add(const _Token(_TokenKind.operator, '-'));
        index++;
      case '(':
        tokens.add(const _Token(_TokenKind.leftParen, '('));
        index++;
      case ')':
        tokens.add(const _Token(_TokenKind.rightParen, ')'));
        index++;
      // 后缀阶乘单独成类：它与一元正负、幂都不属于同一优先级。
      case '!':
        tokens.add(const _Token(_TokenKind.factorial, '!'));
        index++;
      default:
        throw CalcException('无法识别的字符「$char」');
    }
  }
  return tokens;
}
// #endregion

// #region 语法分析与求值
// 递归下降解析器。
// 优先级由内向外：原子 → 阶乘 → 幂（右结合）→ 一元正负 → 乘除取余（含隐式乘法）→ 加减。
class _Parser {
  // 变量映射由调用方传入；null 时保持原来的常量-only 规则。
  _Parser(this._tokens, this._angle, this._variables);

  final List<_Token> _tokens;
  final CalcAngleMode _angle;
  // 命名公式填写的参数；只读，不在求值过程中修改。
  final Map<String, double>? _variables;
  int _index = 0;

  // 当前待处理单元；已到末尾返回 null。
  _Token? get _peek => _index < _tokens.length ? _tokens[_index] : null;

  // 消费一个单元；调用方负责先确认类型。
  _Token _advance() => _tokens[_index++];

  // 求值并确认没有多余内容，避免「1+2)」这类只算前半段仍返回结果。
  double parseAll() {
    final double value = _parseExpression();
    if (_index < _tokens.length) {
      throw CalcException('算式不完整或有多余内容：${_tokens[_index].text}');
    }
    return value;
  }

  /// 解析加减表达式（优先级最低的一层）。
  ///
  /// 递归下降的入口：先取一个项，然后不断吃掉 `+`/`-` 与后面的项。
  /// 左结合由循环实现，所以 `1-2-3` 正确算成 `(1-2)-3`。
  double _parseExpression() {
    double value = _parseTerm();
    // 只要下一个记号还是加减，就继续取项并累加/累减。
    while (true) {
      final _Token? token = _peek;
      if (token == null || token.kind != _TokenKind.operator) break;
      // 加减左结合：每取一个右项就立刻并入累积值，不先收集再算。
      if (token.text == '+') {
        _advance();
        value += _parseTerm();
        // 减号与加号同一层优先级，左结合地减去后面的项。
      } else if (token.text == '-') {
        _advance();
        value -= _parseTerm();
      } else {
        break;
      }
    }
    return value;
  }

  /// 解析乘除、取余与隐式乘法。
  ///
  /// 三条规则按顺序尝试：
  /// 1. 显式 `*` `/` `%`，左结合；
  /// 2. 隐式乘法（`2(3+4)`、`3π`、`2sin(30)`）；
  /// 3. 都不是就结束这一层。
  double _parseTerm() {
    double value = _parseUnary();
    while (true) {
      final _Token? token = _peek;
      if (token == null) break;
      // 二元乘除与取余，向左结合。
      if (token.kind == _TokenKind.operator &&
          (token.text == '*' || token.text == '/' || token.text == '%')) {
        _advance();
        final double right = _parseUnary();
        // 三种二元运算同优先级、左结合；除零与零取余直接拒绝，不产生 Infinity/NaN。
        switch (token.text) {
          case '*':
            value *= right;
          // 除法：除零直接拒绝，避免得到 Infinity 再参与后续运算。
          case '/':
            if (right == 0) throw const CalcException('不能除以零');
            value /= right;
          // 取余同样不允许除数为零。
          case '%':
            if (right == 0) throw const CalcException('不能对零取余');
            value %= right;
        }
        continue;
      }
      // 隐式乘法：2(3+4)、3π、2sin(30)。
      // 不把负号算作原子，否则 2-3 会被误读成 2×(−3)。
      if (_startsAtom(token)) {
        value *= _parseUnary();
        continue;
      }
      break;
    }
    return value;
  }

  // 该单元能否开始一个原子（数字、常量/函数名、左括号）。
  bool _startsAtom(_Token token) =>
      token.kind == _TokenKind.number ||
      token.kind == _TokenKind.identifier ||
      token.kind == _TokenKind.leftParen;

  /// 解析一元正负号，递归处理连续符号（如 `--2`）。
  ///
  /// 负号解为「取反」而不是让底层吞掉符号，保证 `-2^2` 这类写法
  /// 仍按「先算幂再取负」的数学惯例处理。
  double _parseUnary() {
    final _Token? token = _peek;
    // 只有运算符位置的一元正负号进入这里；其余交给幂层处理。
    if (token != null && token.kind == _TokenKind.operator) {
      // 负号按「取反」处理，配合递归让 -2^2 得到 -(2^2)。
      if (token.text == '-') {
        _advance();
        return -_parseUnary();
      }
      // 一元正号只是占位，递归取后面的实际值，不改变优先级。
      if (token.text == '+') {
        _advance();
        return _parseUnary();
      }
    }
    return _parsePower();
  }

  /// 解析幂运算（右结合）。
  ///
  /// 右结合是靠递归 `_parseUnary()` 实现的：
  /// `2^3^2` 会先算右边的 `3^2`，得到 `2^9`，而不是 `(2^3)^2`。
  double _parsePower() {
    final double base = _parsePostfix();
    final _Token? token = _peek;
    // 幂右结合：2^3^2 按 2^(3^2) 解释。
    if (token != null &&
        token.kind == _TokenKind.operator &&
        token.text == '^') {
      _advance();
      return math.pow(base, _parseUnary()).toDouble();
    }
    return base;
  }

  /// 解析后缀阶乘；可以连续出现多个 `!`，从左到右依次应用。
  double _parsePostfix() {
    double value = _parsePrimary();
    while (true) {
      final _Token? token = _peek;
      if (token == null || token.kind != _TokenKind.factorial) break;
      _advance();
      value = _factorial(value);
    }
    return value;
  }

  /// 解析最基本的「原子」：数字、括号表达式、函数调用、常量。
  ///
  /// 括号里递归回 `_parseExpression`，所以任意嵌套括号都能正确解析。
  /// 缺少操作数、括号不匹配、函数缺右括号都会抛出带中文说明的异常。
  double _parsePrimary() {
    final _Token? token = _peek;
    if (token == null) throw const CalcException('算式不完整：缺少操作数');
    // 按记号种类分派：只有数字、左括号与标识符能作为原子。
    switch (token.kind) {
      case _TokenKind.number:
        _advance();
        return token.value;
      case _TokenKind.leftParen:
        _advance();
        final double inner = _parseExpression();
        final _Token? close = _peek;
        // 括号必须成对：缺右括号时报错，不默默用已有内容继续算。
        if (close == null || close.kind != _TokenKind.rightParen) {
          throw const CalcException('括号不匹配');
        }
        _advance();
        return inner;
      case _TokenKind.identifier:
        _advance();
        final _Token? next = _peek;
        // 标识符后紧跟左括号就是函数调用，否则按常量解释。
        if (next != null && next.kind == _TokenKind.leftParen) {
          _advance();
          final double argument = _parseExpression();
          final _Token? close = _peek;
          // 函数调用也必须成对；否则用户可能漏写右括号却得到错误结果。
          if (close == null || close.kind != _TokenKind.rightParen) {
            throw CalcException('函数 ${token.text} 缺少右括号');
          }
          _advance();
          return _applyFunction(token.text, argument);
        }
        return _constant(token.text);
      default:
        throw CalcException('算式不完整：${token.text}');
    }
  }

  // 先在用户提供的参数中查找，再回退内置常量；没有匹配才报错。
  double _constant(String name) {
    // 参数值必须已由界面解析为有限数字；这里只读，不修改调用方映射。
    final double? value = _variables?[name];
    if (value != null) return value;
    return switch (name) {
      'π' || 'pi' => math.pi,
      'e' => math.e,
      _ => throw CalcException('未知的名称：$name'),
    };
  }

  // 角度制下三角函数按度换算，反三角函数再把结果换回度。
  double _toRadians(double value) =>
      _angle == CalcAngleMode.degree ? value * math.pi / 180 : value;

  /// 弧度转角度（仅在角度制下需要）；弧度制原样返回。
  double _fromRadians(double value) =>
      _angle == CalcAngleMode.degree ? value * 180 / math.pi : value;

  /// 按函数名求值；输入超出定义域时抛出中文异常而不是返回 NaN。
  ///
  /// 三角函数与反三角函数的输入/输出按当前角度/弧度制换算；
  /// sqrt 拒绝负数、ln 拒绝非正数，这些都不会静默返回 NaN，
  /// 而是让用户看到明确的错误提示。
  double _applyFunction(String name, double argument) {
    // 按函数名分派到具体数学函数；未知名字直接报错，不静默返回 0。
    switch (name) {
      case 'sin':
        return math.sin(_toRadians(argument));
      // cos/tan 与 sin 同一套角度换算，只是取不同三角比。
      case 'cos':
        return math.cos(_toRadians(argument));
      case 'tan':
        return math.tan(_toRadians(argument));
      // 反三角函数定义域是 [-1,1]，越界会返回 NaN，先拦下来给中文提示。
      case 'asin':
        if (argument < -1 || argument > 1) {
          throw const CalcException('反正弦只接受 -1 到 1 之间的数');
        }
        return _fromRadians(math.asin(argument));
      // acos 与 asin 同理由，越界无实数解。
      case 'acos':
        if (argument < -1 || argument > 1) {
          throw const CalcException('反余弦只接受 -1 到 1 之间的数');
        }
        return _fromRadians(math.acos(argument));
      // atan 定义域是全体实数，无需边界检查。
      case 'atan':
        return _fromRadians(math.atan(argument));
      // 实数范围内负数不能开平方，报错好过返回 NaN。
      case 'sqrt':
        if (argument < 0) throw const CalcException('负数不能开平方');
        return math.sqrt(argument);
      // 自然对数只在正数上有定义。
      case 'ln':
        if (argument <= 0) throw const CalcException('对数只接受正数');
        return math.log(argument);
      // 常用对数同样拒绝非正数，用换底公式换算。
      case 'log':
        if (argument <= 0) throw const CalcException('对数只接受正数');
        return math.log(argument) / math.ln10;
      // 绝对值与指数函数没有定义域限制，直接调用。
      case 'abs':
        return argument.abs();
      case 'exp':
        return math.exp(argument);
      default:
        throw CalcException('未知的函数：$name');
    }
  }

  // 阶乘只接受 0~170 的整数：再大就超出 double 的精确范围。
  double _factorial(double value) {
    if (value < 0 || value != value.roundToDouble() || value > 170) {
      throw const CalcException('阶乘只支持 0~170 的整数');
    }
    double result = 1;
    for (int i = 2; i <= value.toInt(); i++) {
      result *= i;
    }
    return result;
  }
}
// #endregion

// #region 对外入口
/// 求值入口；非法输入抛 [CalcException]，调用方负责把消息显示给用户。
double evaluateExpression(
  String source, {
  CalcAngleMode angle = CalcAngleMode.degree,
  Map<String, double>? variables,
}) {
  final List<_Token> tokens = _tokenize(source);
  if (tokens.isEmpty) throw const CalcException('算式为空');
  final double value = _Parser(tokens, angle, variables).parseAll();
  // 除零、超出范围等情况统一在这里拦下，页面不必各自判断。
  if (value.isNaN) throw const CalcException('结果无意义');
  if (value.isInfinite) throw const CalcException('结果超出可计算范围');
  return value;
}

// 内置函数与常量名不算公式参数；它们由求值器直接解释。
const Set<String> _builtinNames = <String>{
  'pi',
  'π',
  'e',
  'sin',
  'cos',
  'tan',
  'asin',
  'acos',
  'atan',
  'sqrt',
  'ln',
  'log',
  'abs',
  'exp',
};

/// 按出现顺序提取算式中的自定义参数名；不读取变量值，也不修改算式。
///
/// 只有不在内置函数和常量里的标识符才算参数；同名参数只返回一次，
/// 便于公式编辑页为每个参数生成唯一输入框。
List<String> calcExpressionVariables(String source) {
  final List<String> names = <String>[];
  // 分词失败会让保存公式前立刻得到中文错误，不把坏算式写进收藏。
  for (final _Token token in _tokenize(source)) {
    // 数字、运算符等都不是参数；只看已规范为小写的标识符。
    if (token.kind != _TokenKind.identifier) continue;
    if (_builtinNames.contains(token.text)) continue;
    // 重复出现的同一参数只登记一次，保持首次出现顺序。
    if (!names.contains(token.text)) names.add(token.text);
  }
  return List<String>.unmodifiable(names);
}

/// 结果格式化：整数不带小数点，过小或过大改用科学计数法，其余最多保留 8 位小数。
String formatCalcNumber(double value) {
  if (value.isNaN) return '无意义';
  if (value.isInfinite) return '超出范围';
  // 整数结果直接显示，避免 12345.0000 这种多余尾巴。
  if (value == value.roundToDouble() && value.abs() < 1e15) {
    return value.toStringAsFixed(0);
  }
  final double abs = value.abs();
  if (abs >= 1e12 || (abs > 0 && abs < 1e-6)) {
    return _trimExponential(value.toStringAsExponential(6));
  }
  String text = value.toStringAsFixed(8);
  if (text.contains('.')) {
    text = text.replaceAll(RegExp(r'0+$'), '');
    if (text.endsWith('.')) text = text.substring(0, text.length - 1);
  }
  return text;
}

// 科学计数法只去掉尾数部分的零，指数部分保持原样。
String _trimExponential(String text) {
  final int eIndex = text.indexOf('e');
  if (eIndex < 0) return text;
  String mantissa = text.substring(0, eIndex);
  final String exponent = text.substring(eIndex);
  if (mantissa.contains('.')) {
    mantissa = mantissa.replaceAll(RegExp(r'0+$'), '');
    if (mantissa.endsWith('.')) {
      mantissa = mantissa.substring(0, mantissa.length - 1);
    }
  }
  return '$mantissa$exponent';
}
// #endregion
