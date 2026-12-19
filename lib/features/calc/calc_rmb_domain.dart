// ─────────────────────────────────────────────────────────────
// 文件：lib/features/calc/calc_rmb_domain.dart
// 职责：人民币金额原文解析与中文大写转换；纯函数，不依赖界面与系统时钟。
// 对外入口：RmbParseResult、parseRmbAmount、rmbUppercase。
// 取舍：解析阶段直接得到整数分，不让 double 参与金额拆分；
//       大写按常见财务口径输出「零元整」「壹元伍角整」，不省略「零」以免歧义。
// ─────────────────────────────────────────────────────────────

// #region 金额解析
/// 金额原文解析结果：要么有整数分，要么有错误说明，两者互斥。
class RmbParseResult {
  /// 有效金额：原文最多两位小数，这里原样换算为整数分，不做舍入。
  const RmbParseResult.valid(this.fen) : error = null;

  /// 无效原文：保留原因供输入框直接展示，不产生任何大写结果。
  const RmbParseResult.invalid(this.error) : fen = null;

  /// 有效时的整数分金额；无效时为 null。
  final int? fen;

  /// 无效时的中文原因；有效时为 null。
  final String? error;
}

// 金额上限：9999 亿 9999 万 9999 元 99 分，再大就不符合常见票据书写范围。
const int _maxRmbFen = 99999999999999;

/// 把用户输入的元金额原文解析为整数分；拒绝负数、超过两位小数和超限金额。
RmbParseResult parseRmbAmount(String text) {
  // 先去掉首尾空白、货币符号和千分位逗号，方便直接粘贴账单里的金额。
  String normalized = text.trim();
  // 粘贴账单时常带货币符号，先剥掉前缀再按纯数字校验。
  if (normalized.startsWith('¥') || normalized.startsWith('￥')) {
    normalized = normalized.substring(1).trim();
  }
  normalized = normalized.replaceAll(',', '');
  // 空输入代表尚未填写，不能当成零元给出看似有效的大写结果。
  if (normalized.isEmpty) return const RmbParseResult.invalid('请填写金额');
  // 只接受最多两位小数的十进制数；负号单独给出更明确的提示。
  if (normalized.startsWith('-')) {
    return const RmbParseResult.invalid('金额不能为负数');
  }
  // 只接受整数部分加最多两位小数的格式，其他写法一律按格式错误提示。
  if (!RegExp(r'^\+?\d+(?:\.\d{1,2})?$').hasMatch(normalized)) {
    // 带小数点但超过两位时单独说明，其余情况统一提示格式。
    if (RegExp(r'^\+?\d+\.\d{3,}$').hasMatch(normalized)) {
      return const RmbParseResult.invalid('金额最多保留两位小数');
    }
    return const RmbParseResult.invalid('请输入有效的金额，例如 1234.56');
  }
  final List<String> parts = normalized.replaceFirst('+', '').split('.');
  final int integerPart = int.tryParse(parts[0]) ?? -1;
  final String fraction = parts.length > 1 ? parts[1] : '';
  // 小数不足两位时补零到「分」位，例如 .5 视为 50 分。
  final int fractionPart = int.tryParse(fraction.padRight(2, '0')) ?? 0;
  final int? fen = integerPart < 0 ? null : integerPart * 100 + fractionPart;
  // 超长整数或超出约定上限时直接拒绝，避免输出一长串没有意义的大写。
  if (fen == null || fen > _maxRmbFen) {
    return const RmbParseResult.invalid('金额过大，最多支持 9999 亿元');
  }
  return RmbParseResult.valid(fen);
}
// #endregion

// #region 大写转换
// 大写数字与数位：顺序与下标对应，避免用字符串切片制造难以核对的偏移。
const String _digits = '零壹贰叁肆伍陆柒捌玖';
const List<String> _smallUnits = <String>['', '拾', '佰', '仟'];
const List<String> _bigUnits = <String>['', '万', '亿', '兆'];
const List<int> _powersOfTen = <int>[1, 10, 100, 1000];

/// 把一个 1～4 位的分组（如 1005）写成大写；组内连续的零只补一个「零」。
String _groupToChinese(int group) {
  final StringBuffer buffer = StringBuffer();
  bool pendingZero = false;
  // 从千位往个位扫描，高位在前才符合读法；低位在前需要回头拼接。
  for (int position = 3; position >= 0; position--) {
    final int digit = (group ~/ _powersOfTen[position]) % 10;
    // 遇到零先记账，等后面确实还有非零位才补「零」，避免末尾多出零。
    if (digit == 0) {
      // 已有更高位数字时才需要记下待补零，最高位之前的零不输出。
      if (buffer.isNotEmpty) pendingZero = true;
      continue;
    }
    // 跳过了零位后再出现非零位，需要先补一个「零」隔开，例如 1005 → 壹仟零伍。
    if (pendingZero) {
      buffer.write('零');
      pendingZero = false;
    }
    buffer.write('${_digits[digit]}${_smallUnits[position]}');
  }
  return buffer.toString();
}

/// 把正整数元部分按四位分组写成大写，并处理「万/亿/兆」之间的零。
String _integerToChinese(int value) {
  // 先按 10000 分组成低位到高位的数组，便于逐组乘上大单位。
  final List<int> groups = <int>[];
  int remaining = value;
  // 不断除以 10000 取余，从低位到高位得到每个四位分组。
  while (remaining > 0) {
    groups.add(remaining % 10000);
    remaining ~/= 10000;
  }
  final StringBuffer buffer = StringBuffer();
  bool pendingZero = false;
  // 从最高组往最低组拼接，保证读法顺序；最高组前不补零。
  for (int index = groups.length - 1; index >= 0; index--) {
    final int group = groups[index];
    // 整组为零时只记下待补零，不输出「零万」「零亿」这种不读的说法。
    if (group == 0) {
      // 前面已有高位数字时才记下待补零，最高组前不补零。
      if (buffer.isNotEmpty) pendingZero = true;
      continue;
    }
    // 中间有空组，或本组不足四位（如 1 万零 5），都要先补一个「零」。
    if (buffer.isNotEmpty && (pendingZero || group < 1000)) {
      buffer.write('零');
    }
    buffer.write(_groupToChinese(group));
    buffer.write(_bigUnits[index]);
    pendingZero = false;
  }
  return buffer.toString();
}

/// 把整数分金额转换为人民币大写，例如 123456 → 「壹仟贰佰叁拾肆元伍角陆分」。
String rmbUppercase(int fen) {
  // 零元是唯一不需要写角分的情况，直接返回最常见的票据写法。
  if (fen == 0) return '零元整';
  final bool negative = fen < 0;
  final int cents = fen.abs();
  final int integerPart = cents ~/ 100;
  final int jiao = (cents ~/ 10) % 10;
  final int fenDigit = cents % 10;
  final StringBuffer buffer = StringBuffer();
  // 负数虽然不用于票据，但纯函数仍给出可读结果，不让调用方误以为绝对值就是答案。
  if (negative) buffer.write('负');
  // 整数元部分：先把整数写成大写，再按角分情况决定补「整」还是补「零」。
  if (integerPart > 0) {
    buffer.write('${_integerToChinese(integerPart)}元');
    // 角分都为零时以「整」收尾，表示金额到此为止没有零头。
    if (jiao == 0 && fenDigit == 0) {
      buffer.write('整');
    // 有整数元但角位为零、仅有分时，中间必须补一个「零」。
    } else if (jiao == 0) {
      buffer.write('零${_digits[fenDigit]}分');
    // 角位非零时先写角，再根据分位决定写「整」还是具体分数。
    } else {
      buffer.write('${_digits[jiao]}角');
      // 角后有分写「分」；只有角没有分同样用「整」收尾。
      if (fenDigit == 0) {
        buffer.write('整');
      // 分位非零时写出具体分数，不能用「整」省略掉分。
      } else {
        buffer.write('${_digits[fenDigit]}分');
      }
    }
  // 不足一元时仍写「零元」前缀，避免只写角分产生歧义。
  } else {
    // 不足一元：保留「零元」前缀，角位为零时再补一个「零」到分位。
    buffer.write('零元');
    // 角位为零而分位有值时，必须在元与分之间补一个「零」。
    if (jiao == 0) {
      buffer.write('零${_digits[fenDigit]}分');
    // 角位非零时先写角，再处理分位。
    } else {
      buffer.write('${_digits[jiao]}角');
      // 只有角没有分时以「整」收尾，表示没有更小的零头。
      if (fenDigit == 0) {
        buffer.write('整');
      // 角分都有时依次写出，末尾不加「整」。
      } else {
        buffer.write('${_digits[fenDigit]}分');
      }
    }
  }
  return buffer.toString();
}
// #endregion
