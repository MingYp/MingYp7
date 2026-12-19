// ─────────────────────────────────────────────────────────────
// 文件：lib/features/ebook/ebook_word_translate_service.dart
// 职责：取词翻译的网络调用：请求翻译服务并返回译文，纯 IO 不含界面逻辑。
// 对外入口：EbookWordTranslateService.translate。
// 取舍：只发 GET 请求、只传一个短文本；设置超时并在失败时给出中文原因；
//       不缓存译文（词条重复查询由用户自行决定），不落盘任何翻译内容。
// ─────────────────────────────────────────────────────────────

import 'dart:convert';
import 'dart:io';

import 'ebook_word_translate_domain.dart';

// #region 翻译服务
/// 取词翻译的网络边界。
abstract final class EbookWordTranslateService {
  /// 请求超时时间；超过即判失败，避免界面长时间等待。
  static const Duration _timeout = Duration(seconds: 15);

  /// 翻译一段短文本；成功返回译文，失败抛出带中文原因的异常。
  static Future<String> translate(String text) async {
    // 请求地址为空说明文本不合法（空或超长）。
    final String? url = buildWordTranslateUrl(text);
    if (url == null) {
      throw const FormatException('选中的内容为空或太长，无法取词翻译');
    }
    final HttpClient client = HttpClient()..connectionTimeout = _timeout;
    try {
      final HttpClientRequest request = await client
          .getUrl(Uri.parse(url))
          .timeout(_timeout);
      // 明确要求返回 UTF-8 文本，避免服务端按别的编码返回乱码。
      request.headers.set(HttpHeaders.acceptHeader, 'application/json');
      final HttpClientResponse response = await request.close().timeout(_timeout);
      // 非 2xx 一律判失败，错误正文不展示给用户。
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw HttpException('翻译服务返回 ${response.statusCode}');
      }
      final String body = await response.transform(utf8.decoder).join();
      final String? translated = parseWordTranslateResponse(body);
      // 解析不出译文时给出明确原因，不返回空串冒充成功。
      if (translated == null) {
        throw const FormatException('翻译服务没有返回可用译文');
      }
      return translated;
    } on SocketException catch (error) {
      // 网络不可达是最常见情况，给出可理解的提示。
      throw StateError('无法连接翻译服务（需要联网）：${error.message}');
    } finally {
      // 无论成败都释放连接，避免连接池堆积。
      client.close(force: true);
    }
  }
}
// #endregion
