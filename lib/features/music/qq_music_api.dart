// ─────────────────────────────────────────────────────────────
// 文件：lib/features/music/qq_music_api.dart
// 职责：QQ 音乐在线接口网络封装与文件下载：关键词搜索、真实 media_mid 解析、按 320k→128k 顺序解析播放流、
//       获取在线歌词、下载音频到临时文件（供导入本地库）与下载封面缓存。
// 对外入口：QqMusicApi.searchSongs / resolvePlayStream / resolveMediaMid / fetchLyrics /
//           downloadStreamAudio / cacheCoverImage、QqResolvedStream、QqApiException。
// 取舍：直接使用 dart:io HttpClient，不新增第三方 HTTP 依赖；Cookie 只发给 QQ 接口域名；
//       传给原生 MediaPlayer 的流请求头只保留 Referer，下载流另带标准 UA；JSON 解析交给纯 domain。
// ─────────────────────────────────────────────────────────────

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'music_domain.dart';
import 'qq_music_domain.dart';

/// 可供原生播放器直接播放的已解析在线流；url 为临时地址，不持久化到数据库。
class QqResolvedStream {
  /// 构造解析后的在线流。
  const QqResolvedStream({
    required this.url,
    required this.headers,
    required this.qualityLabel,
    required this.filename,
  });

  /// 完整临时播放地址。
  final String url;

  /// 原生 MediaPlayer 拉流时附带的请求头（Referer / User-Agent）。
  final Map<String, String> headers;

  /// 音质展示名（320k、128k 或接口默认编码名）。
  final String qualityLabel;

  /// 对应文件名。
  final String filename;
}

/// QQ 接口业务异常；message 已整理为可直接展示给用户的中文说明。
class QqApiException implements Exception {
  /// 构造接口异常；[authError] 表示需要重新登录。
  const QqApiException(this.message, {this.authError = false});

  /// 可读错误说明。
  final String message;

  /// 是否为登录态/Cookie 校验失败。
  final bool authError;

  /// 直接返回中文说明，避免默认 `Instance of` 前缀。
  @override
  String toString() => message;
}

/// QQ 音乐接口客户端；全部方法无实例状态，共享一个 HttpClient 连接池。
class QqMusicApi {
  /// 私有构造，禁止实例化。
  QqMusicApi._();

  /// 桌面浏览器 UA：QQ 网页接口和 CDN 防盗链对浏览器 UA 兼容性最好。
  static const String userAgent =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36';

  /// QQ 音乐网页来源头；歌词与取链接口都会校验 Referer。
  static const String referer = 'https://y.qq.com/';

  /// 封面缓存单文件上限 8 MiB，防止异常响应把磁盘写满。
  static const int _maxCoverBytes = 8 * 1024 * 1024;

  /// 共享 HttpClient；不启用全局 Cookie 管理，所有 Cookie 按请求显式传入。
  static final HttpClient _client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 12)
    ..idleTimeout = const Duration(seconds: 20)
    ..maxConnectionsPerHost = 4;

  /// 搜索 QQ 音乐歌曲；[page] 从 1 开始，默认每页 30 条。
  static Future<QqSearchResult> searchSongs(
    String keyword, {
    int page = 1,
    int pageSize = 30,
    String cookie = '',
  }) async {
    final String query = keyword.trim();
    // 空关键词不发起网络请求，直接返回空结果页。
    if (query.isEmpty) {
      return QqSearchResult(
        songs: const <QqSong>[],
        total: 0,
        page: page < 1 ? 1 : page,
      );
    }
    final Uri uri = Uri.https('c.y.qq.com', '/soso/fcgi-bin/search_for_qq_cp', <String, String>{
      'w': query,
      'p': '${page < 1 ? 1 : page}',
      'n': '$pageSize',
      'format': 'json',
      'inCharset': 'utf8',
      'outCharset': 'utf-8',
      'notice': '0',
      'platform': 'yqq.json',
      'needNewCode': '0',
    });
    try {
      final String body = await _getString(uri, cookie: cookie);
      return parseQqSearchJson(body);
    } on QqApiException {
      // 已经是整理好的接口异常，原样抛出让界面直接展示 message。
      rethrow;
    } on FormatException catch (error) {
      throw QqApiException(error.message.toString());
    } catch (error) {
      throw QqApiException('搜索失败：请检查网络连接（$error）');
    }
  }

  /// songmid → 真实 media_mid 内存缓存；QQ 的列表 songmid 与文件名用 media_mid 经常不同，不能混用。
  static final Map<String, String> _mediaMidCache = <String, String>{};

  /// 查询歌曲详情拿到真实 `media_mid`（用于拼 M800/M500 文件名）；失败回退 songmid 本身。
  static Future<String> resolveMediaMid(
    String songmid, {
    String cookie = '',
  }) async {
    final String mid = songmid.trim();
    final String? cached = _mediaMidCache[mid];
    if (cached != null && cached.isNotEmpty) return cached;
    final Uri uri = Uri.https('u.y.qq.com', '/cgi-bin/musicu.fcg', <String, String>{
      'format': 'json',
      'inCharset': 'utf8',
      'outCharset': 'utf-8',
      'notice': '0',
      'platform': 'yqq.json',
      'needNewCode': '0',
    });
    final Map<String, Object?> payload = <String, Object?>{
      'comm': <String, Object?>{
        'ct': 24,
        'cv': 0,
        'format': 'json',
        'platform': 'yqq.json',
      },
      'req_0': <String, Object?>{
        'module': 'music.pf_song_detail_svr',
        'method': 'get_song_detail_yqq',
        'param': <String, Object?>{'song_type': 0, 'song_mid': mid},
      },
    };
    // 详情查询失败不抛异常，回退 songmid 再尝试取链，保证网络抖动时仍有兜底。
    try {
      final HttpClientRequest request = await _client
          .postUrl(uri)
          .timeout(const Duration(seconds: 10));
      _applyHeaders(
        request,
        cookie: cookie,
        extra: const <String, String>{
          'Content-Type': 'application/json; charset=utf-8',
          'Origin': 'https://y.qq.com',
        },
      );
      request.write(jsonEncode(payload));
      final HttpClientResponse response = await request.close().timeout(
        const Duration(seconds: 12),
      );
      final List<int> bytes = await _readResponseBytes(response);
      if (response.statusCode != HttpStatus.ok) return mid;
      final Object? decoded = jsonDecode(utf8.decode(bytes, allowMalformed: true));
      if (decoded is Map<String, dynamic>) {
        final Map<String, dynamic> req0 =
            decoded['req_0'] is Map<String, dynamic>
            ? decoded['req_0'] as Map<String, dynamic>
            : const <String, dynamic>{};
        final Map<String, dynamic> data =
            req0['data'] is Map<String, dynamic>
            ? req0['data'] as Map<String, dynamic>
            : const <String, dynamic>{};
        final Map<String, dynamic> track =
            data['track_info'] is Map<String, dynamic>
            ? data['track_info'] as Map<String, dynamic>
            : const <String, dynamic>{};
        final Map<String, dynamic> file =
            track['file'] is Map<String, dynamic>
            ? track['file'] as Map<String, dynamic>
            : const <String, dynamic>{};
        final String mediaMid = (file['media_mid'] as String?)?.trim() ?? '';
        if (mediaMid.isNotEmpty) {
          _mediaMidCache[mid] = mediaMid;
          return mediaMid;
        }
      }
      return mid;
    } catch (_) {
      return mid;
    }
  }

  /// 计算 QQ 网页官方顺序的 g_tk 种子：qqmusic_key 优先，其次 p_skey、skey、qm_keyst。
  static String _gtkSeed(Map<String, String> cookies) {
    // 顺序与 QQ 网页 vendor 脚本保持一致；写反成 p_skey 优先会导致 musicu 报 invalidq。
    final List<String> order = <String>[
      cookies['qqmusic_key'] ?? '',
      cookies['p_skey'] ?? '',
      cookies['skey'] ?? '',
      cookies['qm_keyst'] ?? '',
    ];
    for (final String candidate in order) {
      if (candidate.trim().isNotEmpty) return candidate.trim();
    }
    return '';
  }

  /// 解析一首歌的在线播放流；优先 320k MP3，其次 128k MP3，最后让服务端返回默认可播流。
  ///
  /// 未拿到任何地址时抛 [QqApiException]，其中包含「无版权/需会员」或「重新登录」原因。
  static Future<QqResolvedStream> resolvePlayStream(
    String songmid, {
    required String cookie,
  }) async {
    final String mid = songmid.trim();
    // 缺少 songmid 无法向取链接口定位歌曲，直接判失败。
    if (mid.isEmpty || mid.startsWith('id_')) {
      throw const QqApiException('这首歌缺少 QQ 歌曲 mid，无法获取播放地址');
    }
    final Map<String, String> cookies = parseCookieHeader(cookie);
    final String uin = extractQqNumericUin(cookies);
    final int gtk = computeQqGtk(_gtkSeed(cookies));
    // 先拿真实 media_mid 再拼文件名，避免用 songmid 拼出不存在或无法播放的文件。
    final String mediaMid = await resolveMediaMid(mid, cookie: cookie);
    final List<String> filenames = qqMp3VkeyFilenames(mediaMid);

    // 第一轮按明确的 M800 / M500 文件名请求，对应 320k → 128k 自动降级顺序。
    final QqVkeyParseResult first = await _requestVkey(
      songmid: mid,
      filenames: filenames,
      cookie: cookie,
      uin: uin,
      gtk: gtk,
    );
    final QqStreamLink? firstBest = pickBestQqStreamLink(first.links);
    if (firstBest != null) {
      return _toResolvedStream(firstBest);
    }

    // 第一轮为空且非登录态错误时，再请求一次服务端默认流（有时 MP3 文件名规则与实际 media_mid 不同）。
    QqVkeyParseResult second = first;
    if (first.links.isEmpty && !first.authError) {
      // 第二轮异常只记录为 second，不阻断下面统一的错误原因整理。
      try {
        second = await _requestVkey(
          songmid: mid,
          filenames: const <String>[],
          cookie: cookie,
          uin: uin,
          gtk: gtk,
        );
        final QqStreamLink? secondBest = pickBestQqStreamLink(second.links);
        if (secondBest != null) {
          return _toResolvedStream(secondBest);
        }
      } on QqApiException catch (error) {
        // 兜底请求网络失败时把失败信息转成无链接原因继续走下方提示。
        second = QqVkeyParseResult(
          links: const <QqStreamLink>[],
          reason: error.message,
          authError: error.authError,
        );
      }
    }

    // 仍未拿到播放地址：Cookie 为空或鉴权失败时优先提示登录，其它情况展示会员/版权原因。
    final bool authFailed =
        first.authError || second.authError || cookie.trim().isEmpty;
    final String reason = authFailed
        ? (cookie.trim().isEmpty
              ? '尚未登录 QQ 音乐账号，或登录态已失效，请先点上方「登录 QQ」'
              : 'QQ 登录态校验未通过，请重新登录后再试')
        : (second.reason.isNotEmpty ? second.reason : first.reason);
    throw QqApiException(reason, authError: authFailed);
  }

  /// 获取在线歌词并转成 LRC 文本；没有歌词或请求失败都返回空串，绝不阻断播放。
  static Future<String> fetchLyrics(String songmid, {String cookie = ''}) async {
    final String mid = songmid.trim();
    if (mid.isEmpty || mid.startsWith('id_')) return '';
    final Map<String, String> cookies = parseCookieHeader(cookie);
    // 与取链保持同一套官方 g_tk 种子优先级，避免部分带歌词接口也误判登录态。
    final int gtk = computeQqGtk(_gtkSeed(cookies));
    final Uri uri = Uri.https('c.y.qq.com', '/lyric/fcgi-bin/fcg_query_lyric_new.fcg', <String, String>{
      'songmid': mid,
      'g_tk': '$gtk',
      'loginUin': extractQqNumericUin(cookies),
      'hostUin': '0',
      'format': 'json',
      'inCharset': 'utf8',
      'outCharset': 'utf-8',
      'notice': '0',
      'platform': 'yqq.json',
      'needNewCode': '0',
    });
    try {
      final String body = await _getString(uri, cookie: cookie);
      return decodeQqLyricJson(body);
    } catch (_) {
      // 歌词属于附加信息，接口超时、限流或解析异常一律静默降级为「暂无歌词」。
      return '';
    }
  }

  /// 把专辑封面下载到私有 `files/music_covers` 目录并返回本地绝对路径。
  ///
  /// 已缓存且文件非空时直接复用；下载失败或图片过大时返回 null，界面用占位封面兜底。
  static Future<String?> cacheCoverImage(String albumMid) async {
    final String url = qqCoverUrlForAlbum(albumMid);
    if (url.isEmpty) return null;
    final String safeMid = albumMid.replaceAll(RegExp(r'[^A-Za-z0-9]'), '');
    if (safeMid.isEmpty) return null;
    // 网络或文件系统异常都不向外抛，封面失败不影响听歌。
    try {
      final Directory support = await getApplicationSupportDirectory();
      final Directory dir = Directory(p.join(support.path, 'music_covers'));
      if (!await dir.exists()) await dir.create(recursive: true);
      final File target = File(p.join(dir.path, 'qq_$safeMid.jpg'));
      // 命中已有缓存时直接复用本地路径，避免每次切歌重复下载。
      if (await target.exists() && await target.length() > 0) {
        return target.path;
      }
      final List<int> bytes = await _getBytes(
        Uri.parse(url),
        timeout: const Duration(seconds: 15),
        maxBytes: _maxCoverBytes,
      );
      if (bytes.isEmpty || bytes.length > _maxCoverBytes) return null;
      await target.writeAsBytes(bytes, flush: true);
      return target.path;
    } catch (_) {
      return null;
    }
  }

  // ---------------- 内部请求实现 ----------------

  /// 发起一次 CgiGetVkey POST 请求并解析响应；网络或 HTTP 状态异常时抛 [QqApiException]。
  static Future<QqVkeyParseResult> _requestVkey({
    required String songmid,
    required List<String> filenames,
    required String cookie,
    required String uin,
    required int gtk,
  }) async {
    final Uri uri = Uri.https('u.y.qq.com', '/cgi-bin/musicu.fcg', <String, String>{
      'format': 'json',
      'inCharset': 'utf8',
      'outCharset': 'utf-8',
      'notice': '0',
      'platform': 'yqq.json',
      'needNewCode': '0',
      'g_tk': '$gtk',
    });
    // 组装取链接口参数；filenames 非空时 songmid/songtype 数组保持与 filename 等长对齐。
    final Map<String, Object?> param = <String, Object?>{
      'guid': '${DateTime.now().millisecondsSinceEpoch.remainder(10000000000)}',
      'uin': uin,
      'songmid': List<String>.filled(filenames.isEmpty ? 1 : filenames.length, songmid),
      'songtype': List<int>.filled(filenames.isEmpty ? 1 : filenames.length, 0),
      'ctx': 0,
    };
    if (filenames.isNotEmpty) param['filename'] = filenames;
    final Map<String, Object?> payload = <String, Object?>{
      'comm': <String, Object?>{
        'ct': 24,
        'cv': 0,
        'uin': uin,
        'format': 'json',
        'platform': 'yqq.json',
        'g_tk': gtk,
      },
      'req_0': <String, Object?>{
        'module': 'vkey.GetVkeyServer',
        'method': 'CgiGetVkey',
        'param': param,
      },
    };
    // 网络与状态码检查统一在 try 内完成，超时/连接失败转成中文异常。
    try {
      final HttpClientRequest request = await _client
          .postUrl(uri)
          .timeout(const Duration(seconds: 12));
      _applyHeaders(
        request,
        cookie: cookie,
        extra: const <String, String>{
          'Content-Type': 'application/json; charset=utf-8',
          'Origin': 'https://y.qq.com',
        },
      );
      request.write(jsonEncode(payload));
      final HttpClientResponse response = await request.close().timeout(
        const Duration(seconds: 15),
      );
      final List<int> bytes = await _readResponseBytes(response);
      if (response.statusCode != HttpStatus.ok) {
        throw QqApiException('QQ 取链接口 HTTP ${response.statusCode}');
      }
      return parseQqVkeyJson(utf8.decode(bytes, allowMalformed: true));
    } on QqApiException {
      rethrow;
    } catch (error) {
      throw QqApiException('获取播放地址失败：请检查网络（$error）');
    }
  }

  /// 把 domain 解析出的链接包装成带拉流请求头的结果；原生 MediaPlayer 只带 Referer，避免自定义 UA 头冲突。
  static QqResolvedStream _toResolvedStream(QqStreamLink link) {
    return QqResolvedStream(
      url: link.url,
      headers: const <String, String>{'Referer': referer},
      qualityLabel: link.qualityLabel,
      filename: link.filename,
    );
  }

  /// 把一条已解析在线流完整下载到临时目录文件（带标准 UA 与 Referer），返回文件路径与真实扩展名。
  ///
  /// 非 200、内容过小或扩展名不在本地导入白名单时删除半成品并抛 [QqApiException]；临时文件由调用方清理。
  static Future<({String path, String extension})> downloadStreamAudio(
    QqResolvedStream stream,
    String songmid,
  ) async {
    // 用接口返回的文件名推断扩展名；没有时按 mp3 兜底。
    final String rawExt = p.extension(stream.filename).replaceFirst('.', '').toLowerCase();
    final String ext = rawExt.isEmpty ? 'mp3' : rawExt;
    if (!allowedMusicExtensions.contains(ext)) {
      throw QqApiException('接口返回了暂不支持的音频格式 .$ext，无法导入本地库');
    }
    final Directory tempDir = await getTemporaryDirectory();
    final File target = File(
      p.join(tempDir.path, 'qq_dl_${DateTime.now().microsecondsSinceEpoch}_${songmid.hashCode.abs()}.$ext'),
    );
    // 网络与文件写入异常统一清理临时半成品后再抛出可读错误。
    try {
      final HttpClientRequest request = await _client
          .getUrl(Uri.parse(stream.url))
          .timeout(const Duration(seconds: 15));
      // 下载流同时携带标准 UA 与 Referer（Cookie 不发给 CDN 域名）。
      request.headers.set(HttpHeaders.userAgentHeader, userAgent);
      request.headers.set(
        HttpHeaders.refererHeader,
        stream.headers['Referer'] ?? referer,
      );
      final HttpClientResponse response = await request.close().timeout(
        const Duration(seconds: 20),
      );
      if (response.statusCode != HttpStatus.ok) {
        await response.drain<void>();
        throw QqApiException('音频下载被拒（HTTP ${response.statusCode}），可能是链接已过期或无下载权限');
      }
      // 以流方式直接落盘，避免整首无损或大文件全量驻留内存；单段空闲超 45 秒判超时。
      final IOSink sink = target.openWrite();
      try {
        await response.timeout(const Duration(seconds: 45)).pipe(sink);
      } finally {
        await sink.close();
      }
      final int length = await target.length();
      // 真实歌曲（哪怕 30 秒试听）也有几百 KB，过小文件视为错误页或空流。
      if (length < 10 * 1024) {
        throw QqApiException('下载到的音频文件异常过小（$length 字节），可能被防盗链拦截');
      }
      return (path: target.path, extension: ext);
    } on QqApiException {
      await _deleteQuietly(target);
      rethrow;
    } catch (error) {
      await _deleteQuietly(target);
      throw QqApiException('下载音频失败：请检查网络（$error）');
    }
  }

  /// 尽力删除临时文件；删除失败只忽略，不影响主流程结果或错误返回。
  static Future<void> _deleteQuietly(File file) async {
    // 清理动作独立捕获异常。
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {
      // 系统后续会自动清理临时目录残留。
    }
  }

  /// 发送 GET 请求并把 UTF-8 文本返回；非 200 状态码抛 QqApiException。
  static Future<String> _getString(
    Uri uri, {
    String cookie = '',
  }) async {
    final HttpClientRequest request = await _client
        .getUrl(uri)
        .timeout(const Duration(seconds: 12));
    _applyHeaders(request, cookie: cookie, extra: null);
    final HttpClientResponse response = await request.close().timeout(
      const Duration(seconds: 15),
    );
    final List<int> bytes = await _readResponseBytes(response);
    if (response.statusCode != HttpStatus.ok) {
      throw QqApiException('QQ 接口 HTTP ${response.statusCode}');
    }
    return utf8.decode(bytes, allowMalformed: true);
  }

  /// 读取二进制响应（用于封面下载），支持最大字节数限制和超时。
  static Future<List<int>> _getBytes(
    Uri uri, {
    required Duration timeout,
    required int maxBytes,
  }) async {
    final HttpClientRequest request = await _client.getUrl(uri).timeout(timeout);
    _applyHeaders(request, cookie: '', extra: null);
    final HttpClientResponse response = await request.close().timeout(timeout);
    if (response.statusCode != HttpStatus.ok) {
      await response.drain<void>();
      throw QqApiException('封面下载 HTTP ${response.statusCode}');
    }
    return _readResponseBytes(response, maxBytes: maxBytes);
  }

  /// 从响应流累积字节；超过 [maxBytes] 立即中断并抛异常，避免大文件占满内存。
  static Future<List<int>> _readResponseBytes(
    HttpClientResponse response, {
    int maxBytes = 4 * 1024 * 1024,
  }) async {
    final BytesBuilder builder = BytesBuilder(copy: false);
    int total = 0;
    await for (final List<int> chunk in response) {
      total += chunk.length;
      if (total > maxBytes) {
        throw const QqApiException('接口返回内容过大，已中止读取');
      }
      builder.add(chunk);
    }
    return builder.takeBytes();
  }

  /// 给 HttpClientRequest 统一写入 UA、Referer 与可选 Cookie 请求头。
  static void _applyHeaders(
    HttpClientRequest request, {
    required String cookie,
    required Map<String, String>? extra,
  }) {
    request.headers.set(HttpHeaders.userAgentHeader, userAgent);
    request.headers.set(HttpHeaders.refererHeader, referer);
    request.headers.set(HttpHeaders.acceptHeader, '*/*');
    // 只有 QQ 接口调用才携带登录 Cookie；封面 CDN 下载 cookie 为空自然不会带。
    if (cookie.trim().isNotEmpty) {
      request.headers.set(HttpHeaders.cookieHeader, cookie.trim());
    }
    // 附加的 POST Content-Type 等头逐个写入。
    if (extra != null) {
      extra.forEach(request.headers.set);
    }
  }
}
