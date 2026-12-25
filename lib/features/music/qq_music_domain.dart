// ─────────────────────────────────────────────────────────────
// 文件：lib/features/music/qq_music_domain.dart
// 职责：QQ 音乐在线搜索、Cookie、g_tk、播放地址与歌词响应的纯数据模型和纯解析函数。
// 对外入口：QqSong、QqSearchResult、QqStreamLink、QqVkeyParseResult、parseQqSearchJson、
//           parseCookieHeader、serializeCookieMap、isQqLoginCookie、qqCookieDisplayLabel、
//           extractQqNumericUin、computeQqGtk、qqMp3VkeyFilenames、qqMediaMidVkeyFilenames、
//           pickBestQqStreamLink、parseQqVkeyJson、decodeQqLyricJson、qqCoverUrlForAlbum、stripHtmlTags。
// 取舍：本文件只做字符串/JSON 变换，不联网、不读写文件或数据库，也不依赖 Flutter；
//       网络请求与封面落盘统一放在 qq_music_api.dart。
// ─────────────────────────────────────────────────────────────

import 'dart:convert';

// #region 搜索与取链模型
/// 一首 QQ 音乐在线搜索结果；只保存元数据，不保存会过期的临时播放地址。
///
/// [songmid] 在接口缺失 songmid 时回退为 `id_<songid>`，保证非空且可用于构建稳定标识。
class QqSong {
  /// 构造在线歌曲元数据。
  const QqSong({
    required this.songmid,
    required this.title,
    required this.artist,
    required this.album,
    required this.albumMid,
    required this.durationMs,
    required this.size320,
    required this.size128,
    required this.payPlay,
    required this.previewSize,
  });

  /// QQ 音乐歌曲 mid（缺失时回退 `id_` 拼接数字 songid），用于取地址和歌词。
  final String songmid;

  /// 歌曲标题。
  final String title;

  /// 歌手名（多位歌手用「 / 」连接）。
  final String artist;

  /// 专辑名。
  final String album;

  /// 专辑 mid，用于拼封面图地址；可为空。
  final String albumMid;

  /// 标称时长毫秒；未拿到时给标称整曲长度做降级判断。
  final int durationMs;

  /// 320k MP3 文件大小（字节）；接口没有时为 0。
  final int size320;

  /// 128k MP3 文件大小（字节）；接口没有时为 0。
  final int size128;

  /// 搜索结果是否标记为付费播放曲目（只作界面提示参考，最终以取地址结果为准）。
  final bool payPlay;

  /// 接口 `preview.trysize` 给出的试听片段字节数；大于 0 说明官方提供试听片段。
  final int previewSize;

  /// 传给原生播放器和本地列表的稳定路径标识；不会随临时 CDN URL 过期而变化。
  String get trackPath => 'qq://$songmid';

  /// 网络封面地址；albumMid 为空时返回空串让上层走占位封面。
  String get coverUrl => qqCoverUrlForAlbum(albumMid);
}

/// 一页 QQ 搜索结果；保存列表与总条数，供界面提示和继续翻页参考。
class QqSearchResult {
  /// 构造一页搜索结果。
  const QqSearchResult({
    required this.songs,
    required this.total,
    required this.page,
  });

  /// 本页歌曲列表。
  final List<QqSong> songs;

  /// 接口报告的总结果数。
  final int total;

  /// 本次请求的页码（从 1 开始）。
  final int page;
}

/// 一条可用的 QQ 播放流链接；url 已拼好 CDN 前缀，可直接交给原生播放器。
class QqStreamLink {
  /// 构造一条可用流链接。
  const QqStreamLink({
    required this.url,
    required this.qualityLabel,
    required this.filename,
  });

  /// 完整 HTTPS/HTTP 播放地址（临时有效）。
  final String url;

  /// 音质展示名，如 `320k`、`128k`、`AAC`。
  final String qualityLabel;

  /// 接口返回的文件名，用于后续排查或识别真实编码格式。
  final String filename;
}

/// `CgiGetVkey` 响应的纯解析结果：可用链接列表 + 无链接时的原因与登录态异常标记。
class QqVkeyParseResult {
  /// 构造取链解析结果。
  const QqVkeyParseResult({
    required this.links,
    required this.reason,
    required this.authError,
  });

  /// 按接口返回顺序排好的可用链接；取第一条即为最高可用优先级。
  final List<QqStreamLink> links;

  /// links 为空时的可读原因（优先取单条 tips，再回落到通用说明）。
  final String reason;

  /// 是否是登录态/Cookie 校验失败（区别于普通无版权或会员限制）。
  final bool authError;
}
// #endregion

// #region 搜索与封面
/// 去掉 QQ 搜索接口可能夹带的 HTML 高亮标签（例如 span 高亮标签）。
String stripHtmlTags(String raw) {
  // 正则只处理标签本身，不改普通文字内容。
  return raw.replaceAll(RegExp(r'<[^>]*>'), '').trim();
}

/// 根据专辑 mid 拼 QQ 音乐 300x300 封面图地址；albumMid 为空返回空串。
String qqCoverUrlForAlbum(String albumMid) {
  // 空 albumMid 拼出来一定是 404 地址，直接返回空让上层省略请求。
  if (albumMid.trim().isEmpty) return '';
  return 'https://y.gtimg.cn/music/photo_new/T002R300x300M000${albumMid.trim()}.jpg';
}

/// 解析 `search_for_qq_cp` 返回的 JSON 文本；接口报错时抛 [FormatException]。
QqSearchResult parseQqSearchJson(String body) {
  final Object? decoded = jsonDecode(body);
  // 顶层不是对象说明返回了非预期结构（如风控 HTML 页被误判成文本），直接判失败。
  if (decoded is! Map<String, dynamic>) {
    throw const FormatException('QQ 搜索返回格式异常，请稍后重试');
  }
  final int code = (decoded['code'] as num?)?.toInt() ?? -1;
  // code 非 0 表示 QQ 接口层拒绝请求，抛出可读错误由界面展示。
  if (code != 0) {
    throw FormatException('QQ 搜索接口返回错误码 $code');
  }
  final Map<String, dynamic> data =
      decoded['data'] is Map<String, dynamic>
      ? decoded['data'] as Map<String, dynamic>
      : const <String, dynamic>{};
  final Map<String, dynamic>? songBlock =
      data['song'] is Map<String, dynamic>
      ? data['song'] as Map<String, dynamic>
      : null;
  final List<Object?> rawList =
      (songBlock?['list'] as List<Object?>?) ??
      (data['list'] as List<Object?>?) ??
      const <Object?>[];
  final int total =
      (songBlock?['totalnum'] as num?)?.toInt() ??
      (data['totalnum'] as num?)?.toInt() ??
      rawList.length;
  final int curPage = (songBlock?['curpage'] as num?)?.toInt() ?? 1;
  final List<QqSong> songs = <QqSong>[];
  // 逐条读取歌曲对象；结构残缺的条目跳过，不影响其余正常歌曲展示。
  for (final Object? item in rawList) {
    // 非 Map 项无法取字段，忽略。
    if (item is! Map<String, dynamic>) continue;
    final String rawMid = _readText(item['songmid']);
    final String songId = _readText(item['songid']);
    final String mid = rawMid.isNotEmpty
        ? rawMid
        : (songId.isNotEmpty ? 'id_$songId' : '');
    // 完全没有可识别 ID 时无法取播放地址与歌词，跳过这一条。
    if (mid.isEmpty) continue;
    final List<String> singers = <String>[];
    final List<Object?> singerList =
        (item['singer'] as List<Object?>?) ?? const <Object?>[];
    // 依次收集歌手名，跳过空名。
    for (final Object? singer in singerList) {
      // 歌手项不是 Map 时无法读 name。
      if (singer is! Map<String, dynamic>) continue;
      final String name = stripHtmlTags(_readText(singer['name']));
      if (name.isNotEmpty) singers.add(name);
    }
    final Map<String, dynamic> albumMap =
        item['album'] is Map<String, dynamic>
        ? item['album'] as Map<String, dynamic>
        : const <String, dynamic>{};
    final Map<String, dynamic> payMap =
        item['pay'] is Map<String, dynamic>
        ? item['pay'] as Map<String, dynamic>
        : const <String, dynamic>{};
    final Map<String, dynamic> previewMap =
        item['preview'] is Map<String, dynamic>
        ? item['preview'] as Map<String, dynamic>
        : const <String, dynamic>{};
    final String title = stripHtmlTags(
      _firstNonEmptyText(<Object?>[
        item['songname'],
        item['title'],
        item['name'],
      ]),
    );
    final int intervalSec =
        (item['interval'] as num?)?.toInt() ??
        (item['duration'] as num?)?.toInt() ??
        0;
    songs.add(
      QqSong(
        songmid: mid,
        title: title.isEmpty ? '未命名歌曲' : title,
        artist: singers.isEmpty ? '未知歌手' : singers.join(' / '),
        album: stripHtmlTags(
          _firstNonEmptyText(<Object?>[
            item['albumname'],
            albumMap['name'],
          ]),
        ),
        albumMid: _firstNonEmptyText(<Object?>[
          item['albummid'],
          albumMap['mid'],
        ]),
        durationMs: intervalSec > 0 ? intervalSec * 1000 : 0,
        size320: (item['size320'] as num?)?.toInt() ?? 0,
        size128: (item['size128'] as num?)?.toInt() ?? 0,
        payPlay: ((payMap['payplay'] as num?)?.toInt() ?? 0) != 0,
        previewSize: (previewMap['trysize'] as num?)?.toInt() ?? 0,
      ),
    );
  }
  return QqSearchResult(songs: songs, total: total, page: curPage);
}
// #endregion

// #region Cookie 与 g_tk
/// 把用户粘贴或 WebView 汇总来的 Cookie 字符串解析为键值 Map。
///
/// 允许粘贴时带上 `Cookie:` 前缀；值内部再含 `=` 时按第一个等号切分，保证值不被截断。
Map<String, String> parseCookieHeader(String raw) {
  String text = raw.trim();
  // 兼容用户从浏览器请求头里整行复制过来的 `Cookie: ...` 写法。
  if (text.toLowerCase().startsWith('cookie:')) {
    text = text.substring(7).trim();
  }
  final Map<String, String> result = <String, String>{};
  // 逐段拆分 cookie 键值；空段和没有等号的碎片忽略。
  for (final String part in text.split(';')) {
    final String trimmed = part.trim();
    if (trimmed.isEmpty) continue;
    final int eq = trimmed.indexOf('=');
    if (eq <= 0) continue;
    final String key = trimmed.substring(0, eq).trim();
    final String value = trimmed.substring(eq + 1).trim();
    if (key.isNotEmpty) result[key] = value;
  }
  return result;
}

/// 把 Cookie 键值 Map 序列化回 `k=v; k2=v2` 请求头格式；按键名排序保证结果稳定。
String serializeCookieMap(Map<String, String> cookies) {
  final List<String> keys = cookies.keys.toList()..sort();
  final List<String> parts = <String>[];
  // 只输出键非空的项，跳过意外空键。
  for (final String key in keys) {
    if (key.isEmpty) continue;
    parts.add('$key=${cookies[key] ?? ''}');
  }
  return parts.join('; ');
}

/// 判断 Cookie 里是否有 QQ 音乐登录凭证（`qqmusic_key` 或新版 `qm_keyst`）。
bool isQqLoginCookie(Map<String, String> cookies) {
  final String musicKey = (cookies['qqmusic_key'] ?? '').trim();
  final String keyst = (cookies['qm_keyst'] ?? '').trim();
  final bool hasKey =
      (musicKey.isNotEmpty && musicKey != '0') ||
      (keyst.isNotEmpty && keyst != '0');
  return hasKey;
}

/// 从 Cookie 中提取纯数字 QQ uin（去掉常见的 `o` 前缀和前导零）；取不到时返回 `'0'`。
String extractQqNumericUin(Map<String, String> cookies) {
  // 不同登录方式写入的 uin 键名不同，按优先级依次尝试。
  final List<String> candidates = <String>[
    cookies['uin'] ?? '',
    cookies['qqmusic_uin'] ?? '',
    cookies['wxuin'] ?? '',
  ];
  // 遍历候选值，只接受解析后大于 0 的整数。
  for (final String raw in candidates) {
    final String digits = raw.trim().replaceFirst(RegExp(r'^[oO]'), '').replaceAll(RegExp(r'[^0-9]'), '');
    if (digits.isEmpty) continue;
    final int? parsed = int.tryParse(digits);
    if (parsed != null && parsed > 0) return parsed.toString();
  }
  return '0';
}

/// 生成 QQ 音乐状态条展示用的账号名（不展示完整 Cookie）。
String qqCookieDisplayLabel(Map<String, String> cookies) {
  final String uin = extractQqNumericUin(cookies);
  // 微信区或缺少数字 uin 时只显示通用登录文案。
  if (uin == '0') return '已获取 QQ 登录凭证';
  return 'QQ $uin';
}

/// 按 QQ 网页端 DJB2 变体算法计算 `g_tk`；seed 取 p_skey 或 qqmusic_key。
int computeQqGtk(String seed) {
  int hash = 5381;
  // 逐字符按 (hash << 5) + hash + code 累加并限制在 31 位正整数范围。
  for (final int unit in seed.codeUnits) {
    hash = ((hash << 5) + hash + unit) & 0x7fffffff;
  }
  return hash;
}
// #endregion

// #region 播放地址与歌词解析
/// 生成按 320k、128k 顺序请求的 MP3 文件名列表（传入的应是真实 media_mid，不一定是 songmid）。
List<String> qqMp3VkeyFilenames(String mediaMid) {
  return <String>['M800$mediaMid.mp3', 'M500$mediaMid.mp3'];
}

/// 从候选链接里挑最优音质的一条：320k 优先，其次 128k，最后服务端默认流；列表为空返回 null。
QqStreamLink? pickBestQqStreamLink(List<QqStreamLink> links) {
  if (links.isEmpty) return null;
  final List<QqStreamLink> sorted = List<QqStreamLink>.of(links)
    ..sort((QqStreamLink a, QqStreamLink b) => _streamQualityRank(a.filename).compareTo(_streamQualityRank(b.filename)));
  return sorted.first;
}

/// 文件名对应的优先级权重：数字越小优先级越高。
int _streamQualityRank(String filename) {
  final String upper = filename.toUpperCase();
  if (upper.startsWith('M800')) return 0;
  if (upper.startsWith('M500')) return 1;
  return 2;
}

/// 从文件名前缀推断音质展示名（如 M800 → 320k、M500 → 128k）。
String qqQualityLabelFromFilename(String filename) {
  final String upper = filename.trim().toUpperCase();
  // 按已知 QQ 文件名前缀映射展示文案；未知编码统一显示标准。
  if (upper.startsWith('M800')) return '320k';
  if (upper.startsWith('M500')) return '128k';
  if (upper.startsWith('C400')) return 'AAC';
  if (upper.startsWith('F000') || upper.startsWith('SQ')) return 'FLAC';
  if (upper.startsWith('O400') || upper.startsWith('O800')) return 'OGG';
  return '标准';
}

/// 解析 `musicu.fcg` 的 `vkey.GetVkeyServer / CgiGetVkey` 响应。
///
/// 只把 `purl` 非空的条目列为可播候选，保持接口返回顺序（对应请求的音质优先顺序）；
/// 全部为空时给出面向用户的 reason，不直接暴露原始 IP/调试串。
QqVkeyParseResult parseQqVkeyJson(String body) {
  final Object? decoded = jsonDecode(body);
  // 顶层不是 Map 视为接口或网关异常响应。
  if (decoded is! Map<String, dynamic>) {
    return const QqVkeyParseResult(
      links: <QqStreamLink>[],
      reason: 'QQ 取链接口返回格式异常',
      authError: false,
    );
  }
  final Map<String, dynamic> req0 =
      decoded['req_0'] is Map<String, dynamic>
      ? decoded['req_0'] as Map<String, dynamic>
      : const <String, dynamic>{};
  final int reqCode = (req0['code'] as num?)?.toInt() ?? -1;
  final Map<String, dynamic> data =
      req0['data'] is Map<String, dynamic>
      ? req0['data'] as Map<String, dynamic>
      : const <String, dynamic>{};
  final int retcode = (data['retcode'] as num?)?.toInt() ?? 0;
  final String msg = _readText(data['msg']);
  // invalidq / 特定 retcode 表示 Cookie 或 g_tk 校验未通过，需要重新登录而不是当作无版权。
  final bool authError =
      msg.contains('invalidq') ||
      retcode == 104009 ||
      retcode == 104002 ||
      retcode == 104005;

  // 从 sip 列表挑一个 https CDN 前缀；列表为空时用通用 QQ 流域名兜底。
  final List<Object?> sipList =
      (data['sip'] as List<Object?>?) ?? const <Object?>[];
  String base = '';
  // 优先使用接口下发的 https 节点。
  for (final Object? item in sipList) {
    final String candidate = _readText(item);
    if (candidate.startsWith('https://')) {
      base = candidate;
      break;
    }
    if (base.isEmpty && candidate.startsWith('http://')) base = candidate;
  }
  if (base.isEmpty) base = 'https://ws.stream.qqmusic.qq.com/';
  if (!base.endsWith('/')) base = '$base/';

  final List<QqStreamLink> links = <QqStreamLink>[];
  final List<String> tips = <String>[];
  final List<Object?> infoList =
      (data['midurlinfo'] as List<Object?>?) ?? const <Object?>[];
  // 逐条检查 midurlinfo；只有 purl 非空才算真正拿到了可播地址。
  for (final Object? raw in infoList) {
    // 非 Map 项跳过。
    if (raw is! Map<String, dynamic>) continue;
    final String purl = _readText(raw['purl']);
    final String filename = _readText(raw['filename']);
    final String tip = _readText(raw['tips']);
    if (tip.isNotEmpty && !tips.contains(tip)) tips.add(tip);
    if (purl.isEmpty) continue;
    // purl 有时是完整 URL，有时只是相对路径，两种情况分别处理。
    final String fullUrl = purl.startsWith('http://') || purl.startsWith('https://')
        ? purl
        : '$base${purl.startsWith('/') ? purl.substring(1) : purl}';
    links.add(
      QqStreamLink(
        url: fullUrl,
        qualityLabel: qqQualityLabelFromFilename(filename),
        filename: filename,
      ),
    );
  }
  if (links.isNotEmpty) {
    return QqVkeyParseResult(
      links: links,
      reason: '',
      authError: false,
    );
  }
  final String reason;
  // 无链接时按「登录失效 → 单条提示 → 会员/版权通用提示」顺序生成可读原因。
  if (authError) {
    reason = 'QQ 登录态校验未通过，请重新登录后再试';
  } else if (tips.isNotEmpty) {
    reason = tips.first;
  } else if (reqCode != 0) {
    reason = 'QQ 取链接口繁忙（错误码 $reqCode），请稍后重试';
  } else {
    reason = '当前歌曲暂无可用播放地址（可能无版权或需要会员权限）';
  }
  return QqVkeyParseResult(
    links: <QqStreamLink>[],
    reason: reason,
    authError: authError,
  );
}

/// 解析 `fcg_query_lyric_new.fcg` 的歌词 JSON，把 base64 歌词解码成 LRC 文本。
///
/// 接口无歌词或解码失败时返回空串，不抛异常阻断歌曲播放。
String decodeQqLyricJson(String body) {
  try {
    final Object? decoded = jsonDecode(body);
    // 顶层结构异常直接视为没有歌词。
    if (decoded is! Map<String, dynamic>) return '';
    final int code = (decoded['code'] as num?)?.toInt() ??
        (decoded['retcode'] as num?)?.toInt() ??
        0;
    if (code != 0) return '';
    final String encoded = _readText(decoded['lyric']);
    if (encoded.isEmpty) return '';
    // 去掉换行空白并补齐 base64 末尾的 `=` 填充，避免长度非 4 倍数时报错。
    String compact = encoded.replaceAll(RegExp(r'\s+'), '');
    final int remainder = compact.length % 4;
    if (remainder != 0) compact = compact.padRight(compact.length + (4 - remainder), '=');
    return utf8.decode(base64.decode(compact), allowMalformed: true).trim();
  } on FormatException {
    // base64 或 JSON 格式损坏时只返回空歌词，不影响音频播放。
    return '';
  }
}
// #endregion

// #region 内部纯函数
/// 安全读取字符串字段并去首尾空白；非字符串返回空串。
String _readText(Object? value) => value is String ? value.trim() : '';

/// 从候选值中取第一个非空字符串。
String _firstNonEmptyText(List<Object?> values) {
  // 依次检查候选值，返回首个非空文本。
  for (final Object? value in values) {
    final String text = _readText(value);
    if (text.isNotEmpty) return text;
  }
  return '';
}
// #endregion
