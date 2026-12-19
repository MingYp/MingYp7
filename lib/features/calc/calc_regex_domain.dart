// ─────────────────────────────────────────────────────────────
// 文件：lib/features/calc/calc_regex_domain.dart
// 职责：正则表达式测试的纯函数：编译、匹配并返回位置与分组。
// 对外入口：RegexMatchInfo、RegexTestResult、testRegex。
// 取舍：使用 Dart 自带 RegExp（语法接近 JavaScript）；为防极端输入卡住界面，
//       限制表达式长度与测试文本长度，并最多返回前 200 条匹配。
// ─────────────────────────────────────────────────────────────

// #region 结果模型
/// 一条正则匹配：整体匹配文本、起止偏移（UTF-16 码元）与各捕获分组。
class RegexMatchInfo {
  /// 构造：分组列表中 null 表示该可选分组未参与匹配。
  const RegexMatchInfo({
    required this.text,
    required this.start,
    required this.end,
    required this.groups,
  });

  /// 整体匹配到的文本；空匹配时为空串。
  final String text;

  /// 匹配起点，从 0 开始计数（Dart 字符串偏移）。
  final int start;

  /// 匹配终点（不含），从 0 开始计数。
  final int end;

  /// 捕获分组 1 开始的内容；未参与匹配的分组为 null。
  final List<String?> groups;
}

/// 正则测试结果：成功时给匹配列表，失败时给表达式错误原因。
class RegexTestResult {
  /// 有效结果：[truncated] 为 true 表示超过上限、只返回了前 200 条。
  const RegexTestResult.valid({required this.matches, required this.truncated})
    : error = null;

  /// 无效结果：表达式不合法或输入过长，不返回任何匹配。
  const RegexTestResult.invalid(this.error)
    : matches = const <RegexMatchInfo>[],
      truncated = false;

  /// 匹配结果列表，最多 200 条。
  final List<RegexMatchInfo> matches;

  /// 是否因超过 200 条而截断；为 true 时提示用户缩小范围。
  final bool truncated;

  /// 失败时的中文说明；成功时为 null。
  final String? error;
}
// #endregion

// #region 匹配
// 上限集中定义：避免用户在界面里粘贴超长文本或复杂表达式让主线程长时间卡住。
const int _maxPatternLength = 1000;
const int _maxTextLength = 50000;
const int _maxMatches = 200;

/// 在 [text] 中测试 [pattern]，返回前 200 条匹配与是否截断；不读写任何存储。
RegexTestResult testRegex({
  required String pattern,
  required String text,
  bool caseSensitive = true,
  bool multiLine = false,
  bool dotAll = false,
}) {
  // 空表达式没有测试意义，直接提示用户填写。
  if (pattern.isEmpty) return const RegexTestResult.invalid('请填写正则表达式');
  // 表达式过长可能极慢，先拒绝并说明上限。
  if (pattern.length > _maxPatternLength) {
    return const RegexTestResult.invalid('正则表达式过长，最多 $_maxPatternLength 个字符');
  }
  // 测试文本过长同样限制，避免一次匹配占用过长时间。
  if (text.length > _maxTextLength) {
    return const RegexTestResult.invalid('测试文本过长，最多 $_maxTextLength 个字符');
  }
  // RegExp 对非法语法抛 FormatException，这里统一转成带原因的结果对象。
  try {
    final RegExp regex = RegExp(
      pattern,
      caseSensitive: caseSensitive,
      multiLine: multiLine,
      dotAll: dotAll,
    );
    final List<RegexMatchInfo> matches = <RegexMatchInfo>[];
    bool truncated = false;
    // allMatches 自己会处理零宽匹配，不会死循环；这里只统计前 200 条。
    for (final RegExpMatch match in regex.allMatches(text)) {
      // 达到展示上限就停止收集并标记截断，避免一次返回过多结果拖慢界面。
      if (matches.length >= _maxMatches) {
        truncated = true;
        break;
      }
      matches.add(
        RegexMatchInfo(
          text: match.group(0) ?? '',
          start: match.start,
          end: match.end,
          groups: List<String?>.unmodifiable(
            List<String?>.generate(
              match.groupCount,
              (int index) => match.group(index + 1),
            ),
          ),
        ),
      );
    }
    return RegexTestResult.valid(
      matches: List<RegexMatchInfo>.unmodifiable(matches),
      truncated: truncated,
    );
  } on FormatException catch (error) {
    // Dart 的 RegExp 对非法语法抛 FormatException，转成中文提示供页面直接展示。
    return RegexTestResult.invalid('正则表达式无效：${error.message}');
  }
}
// #endregion
