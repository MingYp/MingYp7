// ─────────────────────────────────────────────────────────────
// 文件：lib/features/browser/browser_translate_domain.dart
// 职责：把普通 http(s) 网页地址转换为 Google 翻译代理（*.translate.goog）地址的纯规则。
// 对外入口：buildBrowserTranslateUrl。
// 取舍：只做 URL 重写，不读取网页内容、不发起网络请求；只接受 http/https 且无自定义端口的主机；
//       主机名中的 '-' 先双写再 '.' 换 '-'，路径/查询/片段原样保留后追加翻译参数（_x_tr_sl/_x_tr_tl/_x_tr_hl）。
//       最终中文翻译页由 Google 翻译服务提供，需要设备能访问该服务；原网页不变、不改收藏/历史。
// ─────────────────────────────────────────────────────────────

// #region 翻译地址
/// 生成中文翻译代理地址；不是标准 http/https 主机或带自定义端口时返回 null。
String? buildBrowserTranslateUrl(
  String rawUrl, {
  String targetLanguage = 'zh-CN',
}) {
  final Uri? uri = Uri.tryParse(rawUrl.trim());
  // 只有 http/https 且有主机名的网页才能走翻译代理。
  if (uri == null || uri.host.isEmpty) return null;
  if (uri.scheme != 'http' && uri.scheme != 'https') return null;
  // 自定义端口（非默认 80/443）无法由 translate.goog 主机名表达，直接拒绝。
  if (uri.hasPort) return null;
  // translate.goog 主机规则：原主机中的 '-' 双写为 '--'，'.' 换 '-'，再加 .translate.goog。
  final String encodedHost = uri.host.replaceAll('-', '--').replaceAll('.', '-');
  final String proxyHost = '$encodedHost.translate.goog';
  // 保留原路径与查询，翻译参数放在原查询之后（同名参数覆盖/追加均可被服务识别）。
  final Map<String, String> query = <String, String>{
    ...uri.queryParameters,
    '_x_tr_sl': 'auto',
    '_x_tr_tl': targetLanguage,
    '_x_tr_hl': 'zh-CN',
  };
  return Uri(
    scheme: 'https',
    host: proxyHost,
    path: uri.path.isEmpty ? '/' : uri.path,
    queryParameters: query,
    fragment: uri.hasFragment ? uri.fragment : null,
  ).toString();
}
// #endregion
