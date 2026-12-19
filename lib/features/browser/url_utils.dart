// ─────────────────────────────────────────────────────────────
// 职责：保留旧网址工具入口，并兼容导出浏览器纯 domain 的新地址/搜索 API。
// 对外入口：normalizeUrl、isValidHttpUrl，以及导出的 parseHttpAddress 等。
// 取舍：安全规则只有 domain 一份；这里不搜索、不联网，也不把危险 scheme
//       伪装成补了 HTTPS 的地址。显式 HTTP 已获允许，不能继续沿用旧版拒绝理由。
// ─────────────────────────────────────────────────────────────

import 'browser_domain.dart';

export 'browser_domain.dart';

// #region 旧入口兼容
/// 为合法的无协议主机补 HTTPS，并保留合法 HTTP；旧调用方仍接收 String。
/// 空值/关键词/坏地址保持输入文本，让随后的合法性校验拒绝，而非自动搜索。
String normalizeUrl(String input) {
  final String text = input.trim();
  return parseHttpAddress(text)?.toString() ?? text;
}

/// 仅判断已经有 HTTP(s) 协议的完整地址；无协议主机先用 normalizeUrl 补全。
/// 使用同一严格解析规则，避免旧回调把 javascript、外部深链或坏端口当网页。
bool isValidHttpUrl(String url) {
  final String text = url.trim();
  final Uri? uri = Uri.tryParse(text);
  if (uri == null) return false;
  final String scheme = uri.scheme.toLowerCase();
  return (scheme == 'https' || scheme == 'http') &&
      parseHttpAddress(text) != null;
}
// #endregion
