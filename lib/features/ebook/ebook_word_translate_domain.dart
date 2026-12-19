// ─────────────────────────────────────────────────────────────
// 文件：lib/features/ebook/ebook_word_translate_domain.dart
// 职责：取词翻译的纯规则：清理选中文本、生成翻译请求地址、解析翻译结果。
// 对外入口：normalizeLookupText、buildWordTranslateUrl、parseWordTranslateResponse。
// 取舍：只处理「短文本取词」场景（单词或短语，上限 200 字符）；
//       请求地址走 Google 翻译公开网页接口，与浏览器模块的翻译代理同一服务商；
//       解析时只取第一段译文，不猜测语言、不做多语种回退。
// ─────────────────────────────────────────────────────────────

import 'dart:convert';

// #region 文本清理
/// 单次取词的最大字符数；超过说明用户选中了整段，超出上限直接拒绝。
const int lookupMaxLength = 200;

/// 清理选中的文本：去掉首尾空白与常见包裹符号，保留中间内容。
String normalizeLookupText(String raw) {
  // 先去掉首尾空白与换行。
  String text = raw.trim().replaceAll(RegExp(r'\s+'), ' ');
  // 去掉常见的包裹引号与括号，它们不是词的一部分。
  text = text.replaceAll(RegExp(r'^["“”‘’\[\]（）()《》<>`]+'), '');
  text = text.replaceAll(RegExp(r'["“”‘’\[\]（）()《》<>`]+$'), '');
  return text.trim();
}

// #endregion

// #region 请求地址
/// 生成翻译请求地址；文本为空或超长时返回 null。
///
/// 目标语言固定中文，源语言自动识别；参数与浏览器翻译代理同源，
/// 需要设备能访问该翻译服务，离线时上层会明确提示。
String? buildWordTranslateUrl(String text) {
  final String clean = normalizeLookupText(text);
  // 空文本没有可翻译内容。
  if (clean.isEmpty) return null;
  // 超长文本不属于「取词」场景，拒绝以免请求体过大。
  if (clean.length > lookupMaxLength) return null;
  return Uri.https('translate.googleapis.com', '/translate_a/single', <String, String>{
    'client': 'gtx',
    'sl': 'auto',
    'tl': 'zh-CN',
    'dt': 't',
    'q': clean,
  }).toString();
}
// #endregion

// #region 结果解析
/// 解析翻译接口返回的 JSON 文本；无法解析或没有译文时返回 null。
///
/// 接口返回形如 `[[["译文","原文",null,null,10]],null,"en",...]`，
/// 这里只取第一组里的译文；结构不符一律返回 null，不猜测含义。
String? parseWordTranslateResponse(String body) {
  // 空响应直接判失败。
  if (body.trim().isEmpty) return null;
  try {
    final Object? decoded = jsonDecode(body);
    // 顶层必须是数组，否则不是本接口的响应格式。
    if (decoded is! List || decoded.isEmpty) return null;
    final Object? first = decoded.first;
    // 第一项也必须是数组。
    if (first is! List || first.isEmpty) return null;
    final Object? segment = first.first;
    // 段内第一项是译文文本。
    if (segment is! List || segment.isEmpty) return null;
    final Object? text = segment.first;
    // 译文必须是字符串且非空。
    if (text is! String || text.trim().isEmpty) return null;
    return text.trim();
  } catch (_) {
    // 响应不是合法 JSON 时按失败处理，交给上层提示。
    return null;
  }
}
// #endregion
