// ─────────────────────────────────────────────────────────────
// 职责：浏览器的不可变值对象、地址/关键词判别、搜索与纯展示转换。
// 对外入口：收藏/文件夹/历史/分页/查找值对象，以及 parseHttpAddress、
// resolveBrowserAddress、搜索引擎转换、browserVisitKey、browserDayKey。
// 取舍：只依赖 Dart 核心值；不读时钟、不联网、不碰数据库或平台状态，
//       地址专用入口绝不搜索，只有地址栏显式提交才能把关键词转成搜索网址。
// ─────────────────────────────────────────────────────────────

// #region 不可变存储值
/// 收藏快照；网址仍是唯一键，文件夹为空时归默认收藏而非隐式建文件夹。
class BookmarkItem {
  /// 保留旧 const 构造参数，新增可空文件夹不影响旧调用方。
  const BookmarkItem({
    required this.url,
    required this.title,
    required this.createdAt,
    this.id,
    this.folderId,
  });

  /// 自增主键；未入库的旧调用方仍可省略，不用网址代替编辑身份。
  final int? id;

  /// 原始收藏网址；迁移和页面元数据回调均不得自动替换它。
  final String url;

  /// 收藏标题，允许为空；自动再次收藏不能覆盖用户显式编辑的标题。
  final String title;

  /// 收藏时刻的值；数据库转换统一为 UTC，显示本地时间由 UI 决定。
  final DateTime createdAt;

  /// 单层文件夹身份；null 表示默认收藏，旧行自然保留此值。
  final int? folderId;

  /// 只转换给定行，显式 UTC 避免依赖运行机器的本地时区。
  factory BookmarkItem.fromMap(Map<String, Object?> map) => BookmarkItem(
    id: map['id'] as int?,
    url: map['url'] as String,
    title: (map['title'] as String?) ?? '',
    createdAt: DateTime.fromMillisecondsSinceEpoch(
      map['created_at'] as int,
      isUtc: true,
    ),
    folderId: map['folder_id'] as int?,
  );
}

/// 单层文件夹快照；不设置父节点，避免把本次管理范围扩成目录树。
class BookmarkFolder {
  /// 接收已确定的身份和时间，不在值对象内产生 ID 或读取时钟。
  const BookmarkFolder({
    required this.id,
    required this.name,
    required this.createdAt,
  });

  /// 文件夹自增身份；改名不改变引用该身份的收藏。
  final int id;

  /// 用户手动设置的唯一名称；空白及重名校验由事务仓库负责。
  final String name;

  /// 初次创建时刻；改名仅改名称而不改此值。
  final DateTime createdAt;

  /// 将给定数据库行转换为 UTC 快照，不读取环境或补当前时间。
  factory BookmarkFolder.fromMap(Map<String, Object?> map) => BookmarkFolder(
    id: map['id'] as int,
    name: map['name'] as String,
    createdAt: DateTime.fromMillisecondsSinceEpoch(
      map['created_at'] as int,
      isUtc: true,
    ),
  );
}

/// 一次访问的快照；同网址可以重复出现，值对象不自行去重历史。
class HistoryItem {
  /// 保留旧 const 参数，时间和身份始终由持久化调用方提供。
  const HistoryItem({
    required this.id,
    required this.url,
    required this.title,
    required this.visitedAt,
  });

  /// 单条访问身份；用于同毫秒排序和准确删除，不以网址批量删除。
  final int id;

  /// 完成访问的最终 HTTP(s) 网址；是否完成由浏览器外壳判断。
  final String url;

  /// 当次页面标题，允许为空；后续访问不会反改旧历史标题。
  final String title;

  /// 访问时刻的 UTC 快照；本地日分组需由 UI 先调用 toLocal。
  final DateTime visitedAt;

  /// 显式 UTC 的纯转换，不依赖本地时区或当前时间。
  factory HistoryItem.fromMap(Map<String, Object?> map) => HistoryItem(
    id: map['id'] as int,
    url: map['url'] as String,
    title: (map['title'] as String?) ?? '',
    visitedAt: DateTime.fromMillisecondsSinceEpoch(
      map['visited_at'] as int,
      isUtc: true,
    ),
  );
}

/// 历史降序分页锚点；时间与 ID 配对可避免同毫秒访问丢行或重复。
class HistoryCursor {
  /// 仅保存上一页最后一行的位置，不保存可因新增/删除漂移的 offset。
  const HistoryCursor({required this.id, required this.visitedAtMillis});

  /// 锚点访问的身份，与毫秒值一起参与严格“小于”分页条件。
  final int id;

  /// 锚点的绝对毫秒值；不在这里转换时区或读取时钟。
  final int visitedAtMillis;

  /// 由现有历史条目提取纯锚点，方便界面复用同一排序口径。
  factory HistoryCursor.fromItem(HistoryItem item) => HistoryCursor(
    id: item.id,
    visitedAtMillis: item.visitedAt.millisecondsSinceEpoch,
  );
}
// #endregion

// #region 搜索引擎与地址栏结果
/// 用户主动搜索时使用的引擎；枚举值名称也是持久化值，避免保存展示文案。
enum BrowserSearchEngine {
  /// 已确认的默认引擎；默认值本身不会触发网络访问。
  bing,

  /// 百度搜索，使用其关键词参数而不手工拼接转义字符串。
  baidu,

  /// Google 搜索；是否能连接交给正常网络错误处理，不切换用户选择。
  google,

  /// DuckDuckGo 搜索；不因此增加独立隐私设置或自动清理数据。
  duckduckgo,
}

/// 将稳定枚举映射为菜单文案；不把展示名称写回数据库。
String searchEngineLabel(BrowserSearchEngine engine) => switch (engine) {
  BrowserSearchEngine.bing => 'Bing',
  BrowserSearchEngine.baidu => '百度',
  BrowserSearchEngine.google => 'Google',
  BrowserSearchEngine.duckduckgo => 'DuckDuckGo',
};

/// 安全编码完整关键词，避免关键词中的 &, # 等变成额外参数或脚本。
Uri buildSearchUri(BrowserSearchEngine engine, String query) {
  final String value = query.trim();
  return switch (engine) {
    BrowserSearchEngine.bing => Uri.https(
      'www.bing.com',
      '/search',
      <String, String>{'q': value},
    ),
    BrowserSearchEngine.baidu => Uri.https(
      'www.baidu.com',
      '/s',
      <String, String>{'wd': value},
    ),
    BrowserSearchEngine.google => Uri.https(
      'www.google.com',
      '/search',
      <String, String>{'q': value},
    ),
    BrowserSearchEngine.duckduckgo => Uri.https(
      'duckduckgo.com',
      '/',
      <String, String>{'q': value},
    ),
  };
}

/// 缺失或未知的设置回到用户已选 Bing，不推断其它默认引擎。
BrowserSearchEngine parseSearchEngine(String? value) =>
    switch (value?.trim().toLowerCase()) {
      'baidu' => BrowserSearchEngine.baidu,
      'google' => BrowserSearchEngine.google,
      'duckduckgo' => BrowserSearchEngine.duckduckgo,
      _ => BrowserSearchEngine.bing,
    };

/// 一次地址栏解析的纯结果；成功仅含 HTTP(s) URI，错误不夹带可执行地址。
class BrowserAddressResult {
  /// 提供兼容且可 const 的值构造；正常调用使用 resolveBrowserAddress 保证一致性。
  const BrowserAddressResult({this.uri, this.isSearch = false, this.error});

  /// 可加载的 HTTP(s) 地址；非法输入时为空，调用方不能继续导航。
  final Uri? uri;

  /// 仅真正关键词的主动提交为 true，不把收藏/初始网址误作搜索。
  final bool isSearch;

  /// 面向用户的中文错误；错误分支不生成搜索引擎网络请求。
  final String? error;
}
// #endregion

// #region 地址判别的纯规则
// 只缓存不可变正则，不读取 DNS、环境或时钟；协议必须在校验后才用于导航。
final RegExp _httpPrefix = RegExp(r'^https?://', caseSensitive: false);
final RegExp _schemePrefix = RegExp(r'^[a-zA-Z][a-zA-Z0-9+.-]*:');
final RegExp _whiteSpace = RegExp(r'\s', unicode: true);
final RegExp _unsafeCharacters = RegExp(
  r'[\x00-\x1f\x7f-\x9f\u200b-\u200f\u2028-\u202e\u2060-\u206f\ufeff]',
);
final RegExp _badPercentEscape = RegExp(r'%(?![0-9a-fA-F]{2})');
final RegExp _digits = RegExp(r'^[0-9]+$');
final RegExp _dnsLabel = RegExp(r'^[a-zA-Z0-9\u00a1-\uffff-]+$', unicode: true);

/// 地址专用解析；接受域名、标准 IP/IPv6、localhost、端口及原有路径/参数。
/// 省略协议补 HTTPS，显式 HTTP/HTTPS 不区分大小写；无协议单词和危险 scheme
/// 一律返回 null。空格需按 URL 编码，既不删用户参数也不猜测或修复错误地址。
Uri? parseHttpAddress(String input) {
  final String text = input.trim();
  if (text.isEmpty ||
      _unsafeCharacters.hasMatch(text) ||
      _whiteSpace.hasMatch(text) ||
      text.contains('\\') ||
      _badPercentEscape.hasMatch(text)) {
    return null;
  }

  // 裸 IPv6 仅在整个输入是完整地址时补括号，端口/路径形式使用标准方括号。
  // 先判断它可避免把合法的 dead:beef::1 错当外部应用 scheme。
  if (_isIpv6(text)) return Uri(scheme: 'https', host: text);

  final bool explicitHttp = _httpPrefix.hasMatch(text);
  final String candidate = explicitHttp
      ? text
      : 'https://${text.startsWith('//') ? text.substring(2) : text}';
  try {
    final Uri uri = Uri.parse(candidate);
    final String scheme = uri.scheme.toLowerCase();
    if ((scheme != 'http' && scheme != 'https') ||
        !uri.hasAuthority ||
        uri.host.isEmpty ||
        !_isHttpHost(uri.host, allowSingleLabel: explicitHttp)) {
      return null;
    }

    // 无协议的邮箱/账号@域名不能被误当网站；显式 HTTP 的合法 userInfo 不删除。
    if (!explicitHttp && uri.userInfo.isNotEmpty) return null;
    final String authority = candidate
        .substring(candidate.indexOf('://') + 3)
        .split(RegExp(r'[/?#]'))
        .first;
    final String hostPort = authority.substring(authority.lastIndexOf('@') + 1);
    // 直接核验原端口文本，拒绝空值/符号；不能因 Uri 规范化默认端口而漏校验。
    // 方括号里的 IPv6 冒号不是端口；只采用括号外最后一个冒号，不截断长输入。
    final int portStart = hostPort.lastIndexOf(':');
    if (portStart > hostPort.lastIndexOf(']')) {
      final String portText = hostPort.substring(portStart + 1);
      final int? port = _digits.hasMatch(portText)
          ? int.tryParse(portText)
          : null;
      if (port == null || port > 65535) return null;
    }
    return uri;
  } on FormatException {
    return null;
  }
}

/// 地址栏唯一的关键词搜索入口；明显坏地址和任何显式非 HTTP(s) scheme 报错。
/// 先尝试地址可区分 example.com:8080 / localhost:8080 与 javascript:...；
/// 不含地址意图的单词或多词文本才编码为用户选择的搜索请求。
BrowserAddressResult resolveBrowserAddress(
  String input, {
  required BrowserSearchEngine engine,
}) {
  final String text = input.trim();
  if (text.isEmpty) {
    // 空输入既不是网址也没法当关键词搜，直接要求用户重新输入。
    return const BrowserAddressResult(error: '请输入网址或搜索关键词');
  }
  if (_unsafeCharacters.hasMatch(text) || text.contains('\\')) {
    // 控制字符与反斜杠可能被浏览器或系统层层解释，先拒绝以免绕过协议校验。
    return const BrowserAddressResult(error: '输入包含无效字符，请检查网址或关键词');
  }

  final Uri? address = parseHttpAddress(text);
  if (address != null) return BrowserAddressResult(uri: address);
  if (_schemePrefix.hasMatch(text)) {
    // 带协议前缀却不是 http(s)：可能是外部应用链接，浏览器不应代劳打开。
    return const BrowserAddressResult(
      error: '仅支持有效的 HTTP 或 HTTPS 网页地址，不能打开外部应用链接',
    );
  }
  if (_looksLikeAddress(text)) {
    // 看起来像网址但解析失败：明确报错，不能悄悄把它当关键词搜索，否则用户找不到原因。
    return const BrowserAddressResult(error: '网址格式不正确，请检查主机、端口和协议；空格请使用网址编码');
  }
  return BrowserAddressResult(
    uri: buildSearchUri(engine, text),
    isSearch: true,
  );
}

// 仅验证主机结构，不做 DNS 查询或强行规定输入长度；国际域名交给 WebView 编码。
bool _isHttpHost(String source, {required bool allowSingleLabel}) {
  String host;
  try {
    host = Uri.decodeComponent(source);
  } on FormatException {
    return false;
  }
  if (host.startsWith('[') && host.endsWith(']')) {
    // IPv6 字面量在 URI 里用方括号包裹，校验时先去掉括号再按地址规则处理。
    host = host.substring(1, host.length - 1);
  }
  if (_unsafeCharacters.hasMatch(host) || _whiteSpace.hasMatch(host)) {
    // 主机名里带控制字符或空白会导致解析结果与显示不一致，直接判为无效。
    return false;
  }
  if (host.contains(':')) return _isIpv6(host);
  // DNS 末尾的根点只在校验视图移除，返回 URI 和保存的数据均不因此被重写。
  final String name = host.endsWith('.')
      ? host.substring(0, host.length - 1)
      : host;
  if (name.isEmpty) return false;
  final List<String> labels = name.split('.');
  if (labels.any((String label) => label.isEmpty)) return false;
  if (labels.every(_digits.hasMatch)) return _isIpv4(name);
  if (_digits.hasMatch(labels.last)) return false;
  if (!allowSingleLabel &&
      labels.length == 1 &&
      name.toLowerCase() != 'localhost') {
    return false;
  }
  return labels.every(
    (String label) =>
        _dnsLabel.hasMatch(label) &&
        !label.startsWith('-') &&
        !label.endsWith('-'),
  );
}

// 只接受四段标准十进制，拒绝八进制/短格式，避免浏览器悄悄解释成另一台主机。
bool _isIpv4(String host) {
  final List<String> parts = host.split('.');
  if (parts.length != 4) return false;
  for (final String part in parts) {
    // 四段都要是 0~255 的十进制：拒绝八进制/短格式，避免被解释成另一台主机。
    if (!_digits.hasMatch(part) || (part.length > 1 && part.startsWith('0'))) {
      return false;
    }
    final int? value = int.tryParse(part);
    if (value == null || value < 0 || value > 255) return false;
  }
  return true;
}

// 使用 Dart 核心解析完整 IPv6，包括 IPv4 映射格式，不引入网络或平台依赖。
bool _isIpv6(String host) {
  if (!host.contains(':')) return false;
  try {
    return Uri.parseIPv6Address(host).length == 16;
  } on FormatException {
    return false;
  }
}

// 多词的“dart.dev 教程”仍是关键词；无空格的主机/地址前缀错误不偷偷发到搜索引擎。
bool _looksLikeAddress(String text) {
  if (text.startsWith('/') ||
      text.startsWith('?') ||
      text.startsWith('#') ||
      text.startsWith('[') ||
      RegExp(r'^https?[/\\]', caseSensitive: false).hasMatch(text)) {
    return true;
  }
  final String head = text.split(RegExp(r'[/?#]')).first;
  if (_whiteSpace.hasMatch(head)) return false;
  return head.contains('.') || head.toLowerCase() == 'localhost';
}
// #endregion

// #region 访问去锚点与纯展示
/// 生成同文档比较键：规范 HTTP(s) 的协议/主机并去掉 fragment，保留所有查询参数。
/// 空路径视为 /；仅供外壳避免纯锚点重复回调，不合并或删除数据库里的旧历史。
String browserVisitKey(String url) {
  final Uri? parsed = parseHttpAddress(url);
  if (parsed == null) return url.trim();
  final Uri withoutFragment = parsed.removeFragment();
  return (withoutFragment.path.isEmpty
          ? withoutFragment.replace(path: '/')
          : withoutFragment)
      .toString();
}

/// 依据传入日期字段生成 yyyy-MM-dd；需要本地日时由调用方先 toLocal，不读时区环境。
String browserDayKey(DateTime date) =>
    '${date.year.toString().padLeft(4, '0')}-'
    '${date.month.toString().padLeft(2, '0')}-'
    '${date.day.toString().padLeft(2, '0')}';

/// 原生页内查找快照；请求身份用于外壳忽略旧回调，不在纯值中操作 WebView。
class BrowserFindResult {
  /// 只承载平台给定的数据，不自行发起查找或保存界面状态。
  const BrowserFindResult({
    required this.requestId,
    required this.activeIndex,
    required this.total,
    required this.done,
  });

  /// 对应外壳本次查找代数，旧请求的结果由外壳丢弃。
  final int requestId;

  /// 保留 Android activeMatchOrdinal 的 0 基索引；-1 表示尚未定位。
  final int activeIndex;

  /// 平台报告的命中总数，不在 domain 遍历页面或猜测匹配数量。
  final int total;

  /// 是否完成本次统计，区分“正在查找”与确实没有匹配。
  final bool done;
}

/// 将平台 0 基序号转换为中文/1 基文案；非法索引不伪装成已有命中。
String findResultLabel(BrowserFindResult result) {
  if (result.total <= 0) return result.done ? '无匹配' : '正在查找…';
  final int current =
      result.activeIndex >= 0 && result.activeIndex < result.total
      ? result.activeIndex + 1
      : 0;
  return '$current/${result.total}';
}
// #endregion
