// ─────────────────────────────────────────────────────────────
// 文件：lib/features/leisure/leisure_game_server.dart
// 职责：为每款本地 HTML 小游戏提供只绑定在 127.0.0.1 回环地址的专属本地 HTTP 服务，
//       使用持久化固定端口让每款游戏拥有稳定且互相隔离的 `http://127.0.0.1:<port>` 来源，
//       使 WebView 原生 localStorage / IndexedDB 能够跨重开页面、跨重启 App 持久保存存档。
// 对外入口：LeisureGameServers.acquire、release、allocatePort、stopFor。
// 取舍：只绑 IPv4 回环地址（不对局域网/WiFi 暴露任何端口），只读本游戏私有目录内文件；
//       不修改 HTML 正文逻辑，浏览器渲染与交互仍交给上网 BrowserTabPage 的 WebView。
// ─────────────────────────────────────────────────────────────

import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';

import 'leisure_database.dart';
import 'leisure_domain.dart';

/// 单个正在运行的游戏本地 HTTP 服务及其引用计数。
final class _RunningServer {
  /// 构造：持有真实 HttpServer 实例与绑定端口。
  _RunningServer({required this.server, required this.port, required this.gameDir});

  final HttpServer server;
  final int port;
  final Directory gameDir;

  /// 当前正在展示这款游戏的页面引用数；归零时关闭端口。
  int refs = 0;
}

/// 管理休闲 HTML 游戏本机回环 HTTP 服务的单例静态入口。
abstract final class LeisureGameServers {
  static final Map<int, _RunningServer> _servers = <int, _RunningServer>{};

  // 常见本地静态资源 MIME 对照；保证 JS/CSS/WASM/字体/图片在 http 来源下按正确类型被浏览器解析。
  static const Map<String, String> _mimeTypes = <String, String>{
    '.html': 'text/html; charset=utf-8',
    '.htm': 'text/html; charset=utf-8',
    '.js': 'application/javascript; charset=utf-8',
    '.mjs': 'application/javascript; charset=utf-8',
    '.css': 'text/css; charset=utf-8',
    '.json': 'application/json; charset=utf-8',
    '.wasm': 'application/wasm',
    '.xml': 'application/xml; charset=utf-8',
    '.svg': 'image/svg+xml',
    '.png': 'image/png',
    '.jpg': 'image/jpeg',
    '.jpeg': 'image/jpeg',
    '.gif': 'image/gif',
    '.webp': 'image/webp',
    '.ico': 'image/x-icon',
    '.bmp': 'image/bmp',
    '.mp3': 'audio/mpeg',
    '.ogg': 'audio/ogg',
    '.wav': 'audio/wav',
    '.m4a': 'audio/mp4',
    '.mp4': 'video/mp4',
    '.webm': 'video/webm',
    '.woff': 'font/woff',
    '.woff2': 'font/woff2',
    '.ttf': 'font/ttf',
    '.otf': 'font/otf',
    '.txt': 'text/plain; charset=utf-8',
  };

  /// 申请一个当前空闲的本机回环随机端口，供新导入游戏分配固定存档来源使用。
  static Future<int> allocatePort() async {
    final HttpServer probe = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final int port = probe.port;
    await probe.close(force: true);
    return port;
  }

  /// 为指定游戏启动（或复用）专属本地服务并增加引用计数，返回游戏入口 URL。
  static Future<Uri> acquire(LeisureHtmlGame game) async {
    // 游戏私有目录固定为 html_games/<dirToken>，所有资源请求都只在这个目录内查找。
    final Directory gameDir = Directory(
      p.join((await leisureHtmlGamesRootDirectory()).path, game.dirToken),
    );
    final _RunningServer? existing = _servers[game.id];
    if (existing != null && existing.server.port == game.serverPort) {
      // 已有同端口服务在跑时直接复用并加引用，不重复监听端口。
      existing.refs++;
      return Uri.parse(
        'http://127.0.0.1:${existing.port}/${Uri.encodeComponent(game.entryName)}',
      );
    }
    // 端口引用已断开但表里换过端口时先清掉旧实例再按最新配置绑定。
    if (existing != null) {
      await existing.server.close(force: true);
      _servers.remove(game.id);
    }
    // 优先绑定导入时记下的固定端口保证 localStorage 来源不变；若极端情况下被其它程序抢占则换端口并更新表。
    int port = game.serverPort;
    HttpServer server;
    try {
      server = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        port,
        shared: true,
      );
    } on SocketException {
      // 原固定端口被外部占用时退回系统分配新端口，并写回 leisure.db 保持后续打开稳定。
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0, shared: true);
      port = server.port;
      final Database database = await LeisureDatabase.instance();
      await database.update(
        'leisure_html_games',
        <String, Object?>{'server_port': port},
        where: 'id = ?',
        whereArgs: <Object?>[game.id],
      );
    }
    final _RunningServer running = _RunningServer(
      server: server,
      port: port,
      gameDir: gameDir,
    )..refs = 1;
    _servers[game.id] = running;
    // 为每个请求启动独立异步处理并捕获异常，任何单文件错误都不能让整台本地服务器崩溃退出。
    server.listen((HttpRequest request) {
      // 单请求异常只关闭该次响应连接，不能让异常变成未捕获 Future 打断本地服务器主循环。
      unawaited(
        _handleRequest(request, gameDir, game.entryName).catchError((Object _) async {
          try {
            await request.response.close();
          } catch (_) {
            // 客户端已提前断开时忽略二次关闭错误。
          }
        }),
      );
    });
    return Uri.parse(
      'http://127.0.0.1:$port/${Uri.encodeComponent(game.entryName)}',
    );
  }

  /// 释放一次游戏页面引用；引用数归零时关闭本地 HTTP 服务端口（不影响 WebView 已落盘的 localStorage）。
  static Future<void> release(int gameId) async {
    final _RunningServer? running = _servers[gameId];
    if (running == null) return;
    running.refs--;
    if (running.refs <= 0) {
      _servers.remove(gameId);
      await running.server.close(force: true);
    }
  }

  /// 立即关闭指定游戏的本地服务（删除游戏副本前调用，防止继续读取已删文件）。
  static Future<void> stopFor(int gameId) async {
    final _RunningServer? running = _servers.remove(gameId);
    if (running != null) await running.server.close(force: true);
  }

  /// 处理单个 GET/HEAD 请求：严格限制在游戏私有目录内，防目录穿越，支持常见媒体 Range 分段读取。
  static Future<void> _handleRequest(
    HttpRequest request,
    Directory gameDir,
    String entryName,
  ) async {
    final HttpResponse response = request.response;
    // 只提供静态读取；其它方法拒绝，防止异常写入。
    if (request.method != 'GET' && request.method != 'HEAD') {
      response.statusCode = HttpStatus.methodNotAllowed;
      await response.close();
      return;
    }
    // 去掉前导斜杠并切分路径段，逐段校验不允许 .. 或反斜杠或 NUL。
    final String rawPath = request.uri.path.replaceAll(RegExp(r'^/+'), '');
    final List<String> parts = rawPath.isEmpty
        ? <String>[entryName]
        : rawPath.split('/');
    final List<String> safeParts = <String>[];
    for (final String part in parts) {
      // 过滤空段但拒绝目录逃逸字符，确保只能读游戏目录内普通文件。
      if (part.isEmpty) continue;
      if (part == '.' || part == '..' || part.contains('\\') || part.contains('\u0000')) {
        response.statusCode = HttpStatus.forbidden;
        await response.close();
        return;
      }
      safeParts.add(part);
    }
    if (safeParts.isEmpty) safeParts.add(entryName);
    final File file = File(p.joinAll(<String>[gameDir.path, ...safeParts]));
    final String canonicalRoot = p.canonicalize(gameDir.absolute.path);
    final String canonicalFile = p.canonicalize(file.absolute.path);
    // 规范路径必须仍落在本游戏目录内，否则直接拒绝访问。
    if (!canonicalFile.startsWith('$canonicalRoot${p.separator}') || !await file.exists()) {
      response.statusCode = HttpStatus.notFound;
      await response.close();
      return;
    }
    final int length = await file.length();
    final String extension = p.extension(file.path).toLowerCase();
    response.headers.contentType = _mimeTypes[extension] != null
        ? ContentType.parse(_mimeTypes[extension]!)
        : ContentType('application', 'octet-stream');
    response.headers.set('Cache-Control', 'no-cache');
    response.headers.set('Access-Control-Allow-Origin', '*');
    response.headers.set('Accept-Ranges', 'bytes');
    int start = 0;
    int end = length;
    // 音频视频常见的单段 Range 请求支持，避免某些 HTML5 游戏音频无法拉流播放。
    final String? rangeHeader = request.headers.value('range');
    if (rangeHeader != null && rangeHeader.startsWith('bytes=')) {
      final List<String> rangeParts = rangeHeader.substring(6).split('-');
      if (rangeParts.isNotEmpty) {
        final int? reqStart = int.tryParse(rangeParts[0].trim());
        final int? reqEnd = rangeParts.length > 1 ? int.tryParse(rangeParts[1].trim()) : null;
        if (reqStart != null && reqStart >= 0 && reqStart < length) {
          start = reqStart;
          end = reqEnd != null && reqEnd >= reqStart && reqEnd < length ? reqEnd + 1 : length;
          response.statusCode = HttpStatus.partialContent;
          response.headers.set('Content-Range', 'bytes $start-${end - 1}/$length');
        }
      }
    }
    response.headers.contentLength = end - start;
    if (request.method == 'HEAD') {
      await response.close();
      return;
    }
    // 用文件流分段输出而不是整份读进内存，大音频或图片也不会占用额外 RAM。
    await response.addStream(file.openRead(start, end));
    await response.close();
  }
}

/// 获取 HTML 小游戏私有根目录（`getApplicationDocumentsDirectory()/leisure/html_games`），导入前才创建。
Future<Directory> leisureHtmlGamesRootDirectory({bool create = false}) async {
  final Directory documents = await getApplicationDocumentsDirectory();
  final Directory root = Directory(p.join(documents.path, 'leisure', 'html_games'));
  if (create && !await root.exists()) {
    await root.create(recursive: true);
  }
  return root;
}
