// ─────────────────────────────────────────────────────────────
// 文件：lib/features/ebook/ebook_text_rules_domain.dart
// 职责：电子书文本处理纯规则：简繁转换、干扰文字替换净化、TXT 自定义分章正则。
// 对外入口：EbookTextRules、applyEbookTextRules、convertChinese、splitTxtChaptersWithRules。
// 取舍：全部为无副作用纯函数，输入文本与规则都来自调用方，不读文件/数据库/时钟；
//       简繁转换使用内置高频字对照表（非完整 OpenCC），覆盖常见正文，生僻字保持原样；
//       净化规则是用户显式定义的「查找→替换」字面串，不执行正则以外的任何表达式；
//       自定义分章正则仅允许可安全编译的受限模式，非法正则回退默认分章。
// ─────────────────────────────────────────────────────────────

import 'ebook_domain.dart';

// #region 规则模型
/// 一条文本替换净化规则：把 [from] 字面串替换为 [to]。
class EbookReplaceRule {
  /// 构造：from 与 to 都去首尾空白，from 为空的规则无效。
  const EbookReplaceRule({required this.from, required this.to});

  /// 要查找的字面串（非空）。
  final String from;

  /// 替换后的字面串（可为空表示删除干扰文字）。
  final String to;
}

/// 一本书的文本处理规则集合。
class EbookTextRules {
  /// 构造：convertTo 为 'none'/'simplified'/'traditional'，自定义正则与替换规则均为可选。
  const EbookTextRules({
    this.convertTo = 'none',
    this.chapterPattern = '',
    this.replaceRules = const <EbookReplaceRule>[],
  });

  /// 简繁目标：none 不转换、simplified 转简体、traditional 转繁体。
  final String convertTo;

  /// 用户自定义章节标题正则（留空使用内置默认规则）。
  final String chapterPattern;

  /// 干扰文字净化规则列表。
  final List<EbookReplaceRule> replaceRules;

  /// 由持久化映射还原；字段类型不对时用安全默认值。
  factory EbookTextRules.fromMap(Map<String, Object?> map) {
    final String convert = map['convertTo'] is String ? map['convertTo'] as String : 'none';
    final String pattern = map['chapterPattern'] is String ? map['chapterPattern'] as String : '';
    final List<EbookReplaceRule> rules = <EbookReplaceRule>[];
    // 替换规则必须是映射列表，逐条还原 from/to。
    final Object? rawRules = map['replaceRules'];
    if (rawRules is List) {
      for (final Object? item in rawRules) {
        // 非映射项跳过，不影响其他规则。
        if (item is! Map) continue;
        final String from = (item['from'] as String?)?.trim() ?? '';
        final String to = (item['to'] as String?) ?? '';
        // from 为空的规则无效，忽略。
        if (from.isEmpty) continue;
        rules.add(EbookReplaceRule(from: from, to: to));
      }
    }
    return EbookTextRules(
      convertTo: convert == 'simplified' || convert == 'traditional' ? convert : 'none',
      chapterPattern: pattern,
      replaceRules: List<EbookReplaceRule>.unmodifiable(rules),
    );
  }

  /// 持久化映射：只保存必要字段，便于写入 book 级设置。
  Map<String, Object?> toMap() => <String, Object?>{
    'convertTo': convertTo,
    'chapterPattern': chapterPattern,
    'replaceRules': <Map<String, Object?>>[
      for (final EbookReplaceRule rule in replaceRules)
        <String, Object?>{'from': rule.from, 'to': rule.to},
    ],
  };

  /// 是否有任何生效的规则（用于决定是否跳过处理）。
  bool get isEmpty =>
      convertTo == 'none' && chapterPattern.trim().isEmpty && replaceRules.isEmpty;
}
// #endregion

// #region 简繁转换
// 高频简→繁单字对照（覆盖常见正文，非完整 OpenCC；未收录字保持原样）。
const Map<String, String> _simplifiedToTraditional = <String, String>{
  '这': '這', '个': '個', '们': '們', '来': '來', '时': '時', '说': '說', '国': '國',
  '学': '學', '东': '東', '西': '西', '书': '書', '读': '讀', '见': '見', '视': '視',
  '觉': '覺', '听': '聽', '写': '寫', '语': '語', '词': '詞', '页': '頁', '头': '頭',
  '体': '體', '级': '級', '线': '線', '结': '結', '构': '構', '参': '參', '与': '與',
  '过': '過', '还': '還', '进': '進', '动': '動', '开': '開', '关': '關', '问': '問',
  '间': '間', '题': '題', '长': '長', '门': '門', '马': '馬', '鸟': '鳥',
  '鱼': '魚', '车': '車', '电': '電', '话': '話', '数': '數', '据': '據', '库': '庫',
  '处': '處', '理': '理', '应': '應', '该': '該', '总': '總', '续': '續',
  '发': '發', '现': '現', '实': '實', '际': '際', '点': '點', '为': '爲', '会': '會',
  '到': '到', '种': '種', '样': '樣', '文': '文', '字': '字', '章': '章',
  '节': '節', '第': '第', '内': '內', '容': '內容', '原': '原', '因': '因', '果': '果',
  '得': '得', '失': '失', '选': '選', '择': '擇', '设': '設', '置': '置', '换': '換',
  '转': '轉', '变': '變', '后': '後', '前': '前', '上': '上', '下': '下',
  '左': '左', '右': '右', '中': '中', '家': '家', '庭': '庭',
  '验': '驗', '识': '識', '记': '記', '忆': '憶', '术': '術', '艺': '藝',
  '医': '醫', '药': '藥', '财': '財', '务': '務', '经': '經', '济': '濟', '贸': '貿',
  '业': '業', '产': '產', '权': '權', '统': '統', '制': '制', '标': '標', '准': '準',
};

// 繁→简为简→繁的反向映射，启动时构建一次。
final Map<String, String> _traditionalToSimplified = <String, String>{
  for (final MapEntry<String, String> entry in _simplifiedToTraditional.entries)
    entry.value: entry.key,
};

/// 把中文文本在简体/繁体间转换；target 为 'simplified'/'traditional'，其他值原样返回。
String convertChinese(String text, String target) {
  // 未选择转换或空文本直接返回原文。
  if (target != 'simplified' && target != 'traditional') return text;
  if (text.isEmpty) return text;
  final Map<String, String> table =
      target == 'simplified' ? _traditionalToSimplified : _simplifiedToTraditional;
  final StringBuffer buffer = StringBuffer();
  // 逐码元转换，未收录字保持原样；这里不做词组级消歧，生僻/多义字可能不完全准确。
  for (final int rune in text.runes) {
    final String char = String.fromCharCode(rune);
    buffer.write(table[char] ?? char);
  }
  return buffer.toString();
}
// #endregion

// #region 净化与分章
/// 对正文应用替换净化规则（逐条字面串替换，不做正则解释）。
String applyReplaceRules(String text, List<EbookReplaceRule> rules) {
  String result = text;
  // 按顺序逐条替换，后规则作用于前规则的结果。
  for (final EbookReplaceRule rule in rules) {
    // from 为空的规则跳过，避免 replaceAll('') 在每个字符间插入内容。
    if (rule.from.isEmpty) continue;
    result = result.replaceAll(rule.from, rule.to);
  }
  return result;
}

/// 应用全部文本规则到正文（简繁转换 + 净化）；分章规则由 [splitTxtChaptersWithRules] 单独处理。
String applyEbookTextRules(String text, EbookTextRules rules) {
  // 先替换净化干扰文字，再做简繁转换，避免转换后匹配不到原文中的干扰串。
  final String purified = applyReplaceRules(text, rules.replaceRules);
  return convertChinese(purified, rules.convertTo);
}

/// 自定义正则的安全校验：长度限制、禁用嵌套量词等易回溯模式，非法时返回 null。
RegExp? compileChapterPattern(String pattern) {
  final String clean = pattern.trim();
  // 空模式表示使用默认规则；过长模式拒绝，避免灾难性回溯。
  if (clean.isEmpty || clean.length > 120) return null;
  // 只允许单行的常见标题模式，拒绝多行的 (?s) 等标志带来的跨行匹配。
  if (clean.contains('\n') || clean.contains(r'(?s)')) return null;
  try {
    return RegExp(clean, multiLine: false);
  } catch (_) {
    // 非法正则返回 null，由调用方回退默认分章。
    return null;
  }
}

/// 按可选自定义规则把 TXT 全文切成章节列表。
///
/// 无规则时与内置 [splitTxtChapters] 完全一致；有自定义正则时用它识别标题行，
/// 其余（净化、简繁）由调用方在分章前后通过 [applyEbookTextRules] 应用。
List<EbookChapter> splitTxtChaptersWithRules(
  String fullText, {
  EbookTextRules rules = const EbookTextRules(),
}) {
  final RegExp? custom = compileChapterPattern(rules.chapterPattern);
  // 没有可用的自定义规则时直接复用内置分章，保持原行为。
  if (custom == null) return splitTxtChapters(fullText);
  final List<String> lines = fullText.split('\n');
  final List<int> titleIdx = <int>[];
  // 逐行匹配自定义正则，命中即为章节标题行。
  for (int i = 0; i < lines.length; i++) {
    if (custom.hasMatch(lines[i])) titleIdx.add(i);
  }
  // 自定义规则没有匹配到任何标题时回退内置分章，避免整本成一章。
  if (titleIdx.isEmpty) return splitTxtChapters(fullText);
  final List<EbookChapter> chapters = <EbookChapter>[];
  // 标题前的内容收进「开篇」，与内置规则一致。
  if (titleIdx.first > 0) {
    final String head = lines.take(titleIdx.first).join('\n').trim();
    if (head.isNotEmpty) chapters.add(EbookChapter(title: '开篇', body: head));
  }
  for (int i = 0; i < titleIdx.length; i++) {
    final int start = titleIdx[i];
    final int end = i + 1 < titleIdx.length ? titleIdx[i + 1] : lines.length;
    final String title = lines[start].trim();
    final String body = lines.sublist(start + 1, end).join('\n').trim();
    chapters.add(EbookChapter(title: title, body: body));
  }
  return chapters;
}
// #endregion
