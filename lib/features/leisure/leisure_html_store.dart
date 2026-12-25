// ─────────────────────────────────────────────────────────────
// 文件：lib/features/leisure/leisure_html_store.dart
// 职责：HTML 小游戏的导入校验（UTF-8/GBK 转 UTF-8）、私有目录落盘、leisure.db 索引读写、
//       重命名、记录游玩与删除清理（含关闭本地回环端口）。
// 对外入口：LeisureHtmlStore。
// 取舍：HTML 游戏独立于上网 local_html_documents，文件放 app_flutter/leisure/html_games/<token>/，
//       随休闲工具独立管理与备份；游戏运行时的 localStorage 存档由 WebView 按固定回环端口自动落盘。
// ─────────────────────────────────────────────────────────────

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:fast_gbk/fast_gbk.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

import '../browser/browser_local_html_store.dart' show maxBrowserLocalHtmlBytes;
import 'leisure_database.dart';
import 'leisure_domain.dart';
import 'leisure_game_server.dart';

/// HTML 小游戏索引与私有文件仓库。
abstract final class LeisureHtmlStore {
  // 私有目录随机名只允许 32 位小写十六进制，删除时据此确认绝不越出游戏根目录。
  static final RegExp _tokenPattern = RegExp(r'^[a-f0-9]{32}$');
  static final Random _random = Random.secure();

  /// 生成不冲突的 32 位十六进制目录令牌。
  static String _newToken() => List<String>.generate(
    16,
    (int _) => _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();

  /// 列出全部已导入 HTML 游戏（可选按标题字面子串过滤）；不读取文件正文。
  static Future<List<LeisureHtmlGame>> list({String query = ''}) async {
    final Database database = await LeisureDatabase.instance();
    final List<Map<String, Object?>> rows = await database.query(
      'leisure_html_games',
      orderBy: 'imported_at DESC, id DESC',
    );
    final String needle = query.trim().toLowerCase();
    final List<LeisureHtmlGame> games = <LeisureHtmlGame>[];
    for (final Map<String, Object?> row in rows) {
      final LeisureHtmlGame game = LeisureHtmlGame.fromMap(row);
      // 空搜索返回全部；非空搜索只保留标题包含关键词的条目。
      if (needle.isEmpty || game.title.toLowerCase().contains(needle)) {
        games.add(game);
      }
    }
    return List<LeisureHtmlGame>.unmodifiable(games);
  }

  /// 导入单个 `.html`/`.htm` 小游戏：UTF-8 原文保留，GBK 转 UTF-8 并修正 meta charset；写入私有目录后登记索引。
  static Future<LeisureHtmlGame> importHtml({
    required String fileName,
    required Uint8List bytes,
  }) async {
    final String base = p.basename(fileName.trim());
    if (!isLeisureHtmlFileName(base) || base.length > 512) {
      throw const FormatException('请选择 .html 或 .htm 格式的 HTML 小游戏文件');
    }
    if (bytes.isEmpty) throw const FormatException('HTML 文件为空，未导入');
    if (bytes.length > maxBrowserLocalHtmlBytes) {
      throw const FormatException('HTML 游戏超过 16 MiB 上限，请精简后再导入');
    }
    final Uint8List utf8Bytes = _toUtf8Bytes(base, bytes);
    final String token = _newToken();
    final int port = await LeisureGameServers.allocatePort();
    final Directory root = await leisureHtmlGamesRootDirectory(create: true);
    final Directory gameDir = Directory(p.join(root.path, token));
    await gameDir.create(recursive: true);
    final File target = File(p.join(gameDir.path, 'index.html'));
    try {
      // 先完整写盘落盘（flush）再写数据库索引，保证库里的每条记录都有真实文件可读。
      await target.writeAsBytes(utf8Bytes, flush: true);
      final Database database = await LeisureDatabase.instance();
      final DateTime importedAt = DateTime.now().toUtc();
      final String title = leisureDisplayTitle(base);
      final int id = await database.insert('leisure_html_games', <String, Object?>{
        'title': title,
        'dir_token': token,
        'entry_name': 'index.html',
        'server_port': port,
        'imported_at': importedAt.millisecondsSinceEpoch,
        'byte_size': utf8Bytes.length,
        'play_count': 0,
      });
      return LeisureHtmlGame(
        id: id,
        title: title,
        dirToken: token,
        entryName: 'index.html',
        serverPort: port,
        importedAt: importedAt,
        byteSize: utf8Bytes.length,
        playCount: 0,
      );
    } catch (_) {
      // 数据库插入失败时回收刚建好的目录与半成品文件，不留不可见孤儿数据。
      try {
        if (await gameDir.exists()) await gameDir.delete(recursive: true);
      } catch (_) {
        // 回收失败不掩盖原始写入异常。
      }
      rethrow;
    }
  }

  /// 重命名展示标题（忽略用户重复输入的后缀）；只改索引标题不动磁盘文件和存档来源。
  static Future<LeisureHtmlGame> rename(LeisureHtmlGame game, String newTitle) async {
    final String clean = leisureDisplayTitle(newTitle).trim();
    if (clean.isEmpty || clean.length > 80) {
      throw const FormatException('游戏名称长度需在 1～80 个字符之间');
    }
    final Database database = await LeisureDatabase.instance();
    await database.update(
      'leisure_html_games',
      <String, Object?>{'title': clean},
      where: 'id = ?',
      whereArgs: <Object?>[game.id],
    );
    return game.copyWith(title: clean);
  }

  /// 记录一次打开游玩：自增 play_count 并写入当前 UTC 时刻，返回最新对象供排序展示。
  static Future<LeisureHtmlGame> markPlayed(LeisureHtmlGame game) async {
    final DateTime now = DateTime.now().toUtc();
    final int nextCount = game.playCount + 1;
    final Database database = await LeisureDatabase.instance();
    await database.update(
      'leisure_html_games',
      <String, Object?>{
        'play_count': nextCount,
        'last_played_at': now.millisecondsSinceEpoch,
      },
      where: 'id = ?',
      whereArgs: <Object?>[game.id],
    );
    return game.copyWith(playCount: nextCount, lastPlayedAt: now);
  }

  /// 删除游戏索引与私有 HTML 副本；原始来源文件（用户手机里的 .html）绝不触碰。
  /// 注意：只删文件副本，WebView 下该固定端口的 localStorage 仍保留在同一 App 存储中；
  /// 若用户重导同款游戏分到新端口即全新开始，符合「删除副本」语义。
  static Future<void> delete(LeisureHtmlGame game) async {
    final Database database = await LeisureDatabase.instance();
    final int removed = await database.delete(
      'leisure_html_games',
      where: 'id = ?',
      whereArgs: <Object?>[game.id],
    );
    // 数据库里没有这条记录时不假装删除成功，避免重复点删报错或误删文件。
    if (removed == 0) throw StateError('这款游戏已不在列表中，请刷新');
    // 顺手清理这款游戏绑定的自定义联机端口键，避免残留无用偏好。
    await database.delete(
      'leisure_prefs',
      where: 'key = ?',
      whereArgs: <Object?>['html_lan_port_${game.id}'],
    );
    await LeisureGameServers.stopFor(game.id);
    // 删除磁盘副本前核对 dir_token 形状，损坏记录也不能把删除扩展到其它目录。
    if (_tokenPattern.hasMatch(game.dirToken)) {
      try {
        final Directory root = await leisureHtmlGamesRootDirectory();
        final Directory gameDir = Directory(p.join(root.path, game.dirToken));
        final String canonicalRoot = p.canonicalize(root.absolute.path);
        if (p.canonicalize(gameDir.absolute.path).startsWith('$canonicalRoot${p.separator}') &&
            await gameDir.exists()) {
          await gameDir.delete(recursive: true);
        }
      } catch (_) {
        // 磁盘清理失败时索引已删除，残留目录不在列表展示；不反报整次删除失败。
      }
    }
  }

  /// 严格按 UTF-8 优先、GBK 次选解码 HTML；GBK 文件转成 UTF-8 字节并把 meta 里的 gbk/gb2312 改为 utf-8。
  static Uint8List _toUtf8Bytes(String fileName, Uint8List bytes) {
    try {
      // 标准 UTF-8 文件原字节不动，保留所有原始编码细节。
      utf8.decode(bytes);
      return bytes;
    } on FormatException {
      // 非 UTF-8 时尝试 GBK 解码；下面用严格双字节边界校验防止 fast_gbk 静默丢非法字节。
    }
    for (int i = 0; i < bytes.length; i++) {
      final int lead = bytes[i];
      if (lead <= 0x7f) continue;
      if (lead < 0x81 || lead > 0xfe || i + 1 >= bytes.length) {
        throw const FormatException('本地 HTML 不是有效的 UTF-8 或 GBK 文本');
      }
      final int trail = bytes[++i];
      if (trail < 0x40 || trail > 0xfe || trail == 0x7f) {
        throw const FormatException('本地 HTML 不是有效的 UTF-8 或 GBK 文本');
      }
    }
    try {
      final String text = gbk.decode(bytes, allowMalformed: false);
      // 本地服务器响应头固定 charset=utf-8，转换编码后同步把声明替换成 utf-8 防止中文乱码。
      final String fixed = text.replaceAll(
        RegExp('charset\\s*=\\s*["\']?(gb2312|gbk)', caseSensitive: false),
        'charset=utf-8',
      );
      return Uint8List.fromList(utf8.encode(fixed));
    } on FormatException {
      throw const FormatException('本地 HTML 不是有效的 UTF-8 或 GBK 文本');
    }
  }
}
