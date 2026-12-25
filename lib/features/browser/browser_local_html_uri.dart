// ─────────────────────────────────────────────────────────────
// 职责：定义上网标签页打开本地 HTML 时使用的应用内地址，只做纯解析与生成。
// 对外入口：browserLocalHtmlScheme、browserLocalHtmlUri、browserLocalHtmlId、isBrowserLocalHtmlUrl。
// 取舍：地址只保存收藏身份和展示名，不暴露应用私有路径；主浏览器据此像普通网页一样加载，
//       同时把 file、content 等真实本地路径协议继续挡在页面之外。
// ─────────────────────────────────────────────────────────────

// #region 应用内本地 HTML 地址
/// 本地 HTML 在上网标签页里的虚拟协议；只由应用解析，不交给系统或网络处理。
const String browserLocalHtmlScheme = 'mingyp-local-html';

// 虚拟地址路径只接受正十进制收藏 ID，防止包含额外段或脚本片段。
final RegExp _localHtmlPath = RegExp(r'^/([1-9][0-9]*)$');

/// 为一条本地 HTML 收藏生成稳定的浏览地址；可带用户文件名作为地址栏展示名。
Uri browserLocalHtmlUri(int id, {String name = ''}) {
  // 非法主键不能生成可播放或可查询的伪地址，尽早暴露调用方状态错误。
  if (id <= 0) {
    throw ArgumentError.value(id, 'id', '本地 HTML 身份必须为正整数');
  }
  return Uri(
    scheme: browserLocalHtmlScheme,
    host: 'html',
    path: '/$id',
    // 展示名放在查询参数中由 Uri 自动转义，不参与收藏身份或私有文件路径。
    queryParameters: name.isEmpty ? null : <String, String>{'name': name},
  );
}

/// 从解析后的地址读取本地 HTML 收藏 ID；不是本应用生成的形状一律返回 null。
int? browserLocalHtmlId(Uri uri) {
  // 只认精确的协议和主机，外部网站不能冒充本地收藏地址。
  if (uri.scheme != browserLocalHtmlScheme ||
      uri.host != 'html' ||
      uri.userInfo.isNotEmpty) {
    return null;
  }
  final RegExpMatch? match = _localHtmlPath.firstMatch(uri.path);
  // 多级路径、零身份或非数字路径不属于本地 HTML 收藏。
  if (match == null) return null;
  // 超出本机整数范围的 ID 无法查询数据库，按无效地址拒绝。
  return int.tryParse(match.group(1)!);
}

/// 判断字符串是否为可交给主浏览器加载的本地 HTML 地址，供历史、会话和入口共用。
bool isBrowserLocalHtmlUrl(String url) => browserLocalHtmlId(Uri.tryParse(url) ?? Uri()) != null;

/// 把有效字符串解析成 Uri 并取出本地 HTML 收藏 ID；空值或外部协议返回 null。
int? browserLocalHtmlIdFromUrl(String? url) {
  // 空地址不属于本地收藏，调用方继续保持普通网页或空白页行为。
  if (url == null || url.trim().isEmpty) return null;
  final Uri? parsed = Uri.tryParse(url.trim());
  // 格式损坏时返回空，不抛给页面导航回调导致主浏览器异常。
  if (parsed == null) return null;
  return browserLocalHtmlId(parsed);
}

/// 取展示文件名用于地址栏；无有效名字时退回不含内部路径的通用标题。
String browserLocalHtmlDisplayName(String url) {
  final Uri? parsed = Uri.tryParse(url);
  // 只有本应用虚拟地址才读取 name 参数，避免把普通网页查询参数当文件名。
  if (parsed == null || browserLocalHtmlId(parsed) == null) {
    return '本地 HTML';
  }
  try {
    // 读取 Uri 查询参数可能因畸形百分号编码抛错，退回通用标题保证地址栏可显示。
    final String name = parsed.queryParameters['name']?.trim() ?? '';
    return name.isEmpty ? '本地 HTML' : name;
  } on FormatException {
    // 名称参数损坏只影响展示，不阻断同一收藏身份的打开与浏览。
    return '本地 HTML';
  }
}

/// 为标签管理、最近关闭和地址栏生成用户可读名称；普通网址保持原文用于识别目标。
String browserLocalHtmlDisplayLabel(String url) {
  final int? id = browserLocalHtmlIdFromUrl(url);
  // 非本地 HTML 的网页保持完整地址，调用方仍能区分相同标题的不同站点。
  if (id == null) return url;
  final String name = browserLocalHtmlDisplayName(url);
  // 旧会话没有带文件名时用收藏编号兜底，不展示应用私有目录或随机副本名。
  return name == '本地 HTML' ? '本地 HTML 收藏 #$id' : '本地 HTML · $name';
}
// #endregion
