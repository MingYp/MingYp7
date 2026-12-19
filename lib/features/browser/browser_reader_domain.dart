// ─────────────────────────────────────────────────────────────
// 职责：长文阅读模式的纯设置值与正文文本清理规则；不读取网页、数据库或平台。
// 对外入口：ReaderSettings、normalizeReaderParagraphs。
// 取舍：静态文章抽取由页面注入脚本完成，本层只做不可变设置与文本规整；
//       动态站点走通用 body 兜底，不针对特定网站写专用规则。
// ─────────────────────────────────────────────────────────────

/// 阅读模式的显示设置；只保存用户选择的数值，不保存网址或正文。
class ReaderSettings {
  /// 默认值走适中正文，不替用户按站点自动改变。
  const ReaderSettings({
    this.fontSize = 18,
    this.lineHeight = 1.7,
    this.background = 0xfff7f4ed,
  });

  /// 字号 sp，范围 12～32。
  final double fontSize;

  /// 行距倍数，范围 1.1～2.4。
  final double lineHeight;

  /// 背景 ARGB 整数；前景色由背景亮度决定，不另存。
  final int background;

  /// 是否深色背景，文字用浅色，避免夜间刺眼。
  bool get isDark =>
      ((background >> 16) & 0xff) * 0.299 +
          ((background >> 8) & 0xff) * 0.587 +
          (background & 0xff) * 0.114 <
      128;

  /// 复制并只改指定字段；越界值由工厂拒绝，不静默夹取。
  ReaderSettings copyWith({
    double? fontSize,
    double? lineHeight,
    int? background,
  }) {
    final double nextSize = fontSize ?? this.fontSize;
    final double nextHeight = lineHeight ?? this.lineHeight;
    final int nextBackground = background ?? this.background;
    // 字号过小或过大都会影响阅读，明确拒绝而不是静默夹到边界。
    if (nextSize < 12 || nextSize > 32) {
      throw ArgumentError('字号需在 12～32 之间');
    }
    // 行距过密过疏都会破坏长文观感，保持与滑杆一致的范围。
    if (nextHeight < 1.1 || nextHeight > 2.4) {
      throw ArgumentError('行距需在 1.1～2.4 之间');
    }
    return ReaderSettings(
      fontSize: nextSize,
      lineHeight: nextHeight,
      background: nextBackground,
    );
  }

  /// 持久化形状，三个字段缺一不可。
  Map<String, Object?> toJson() => <String, Object?>{
    'fontSize': fontSize,
    'lineHeight': lineHeight,
    'background': background,
  };

  /// 旧存档没有阅读设置时用默认值；有值但非法则明确报错，不覆盖用户设置。
  factory ReaderSettings.fromJson(Map<String, Object?> json) {
    final Object? size = json['fontSize'];
    final Object? height = json['lineHeight'];
    final Object? background = json['background'];
    // 三个字段都缺失表示旧存档，返回默认设置而不是把它判为损坏。
    if (size == null && height == null && background == null) {
      return const ReaderSettings();
    }
    // 有值却类型不对时必须报错，防止把用户已选样式悄悄重置。
    if (size is! num || height is! num || background is! int) {
      throw const FormatException('阅读模式设置格式不正确');
    }
    return ReaderSettings(
      fontSize: size.toDouble(),
      lineHeight: height.toDouble(),
      background: background,
    ).copyWith();
  }
}

/// 把脚本抽取的正文按空行切成稳定段落；空文本返回空列表。
List<String> normalizeReaderParagraphs(String text) {
  // 统一换行符，避免 Windows CRLF 造成空段落。
  final List<String> lines = text.replaceAll('\r\n', '\n').split('\n');
  final List<String> paragraphs = <String>[];
  final StringBuffer current = StringBuffer();
  // 连续非空行合并为一段，空行作为显式段落边界。
  for (final String line in lines) {
    final String trimmed = line.trim();
    if (trimmed.isEmpty) {
      // 只有已经收集到文字才结束一段，连续空行不产生空段落。
      if (current.isNotEmpty) {
        paragraphs.add(current.toString().trim());
        current.clear();
      }
      continue;
    }
    // 同一段内的换行以空格连接，保留中文标点不做改写。
    if (current.isNotEmpty) current.write(' ');
    current.write(trimmed);
  }
  // 末尾没有空行时也要收尾，避免丢掉最后一段。
  if (current.isNotEmpty) paragraphs.add(current.toString().trim());
  return List<String>.unmodifiable(paragraphs);
}
