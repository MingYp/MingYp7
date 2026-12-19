// 职责：离线长文摘要、完整正文分块与按网址保存的段落位置。
// 对外入口：BrowserReaderStore；仅访问浏览器私库，不保存网页脚本、Cookie 或登录状态。
// 取舍：显式保存当前已抽取纯文本；全文分块写入同一事务，读取逐块校验，损坏不伪装成空文。

import 'dart:convert';
import 'dart:typed_data';

import 'package:sqflite/sqflite.dart';

import 'browser_database.dart';

// #region 摘要与正文
/// 离线列表只读取小字段，避免展开全部文章正文。
class BrowserOfflineArticle {
  /// 所有字段由仓库注入，不产生时钟或文件副作用。
  const BrowserOfflineArticle({
    required this.url,
    required this.title,
    required this.savedAt,
  });

  final String url;
  final String title;
  final int savedAt;
}

/// 浏览器独立的阅读存储边界；段落位置与收藏、历史互不覆盖。
abstract final class BrowserReaderStore {
  /// 读取摘要，按保存时间降序展示，不拉取正文块。
  static Future<List<BrowserOfflineArticle>> list({
    String query = '',
    int? limit,
    int? offset,
  }) async {
    final Database db = await BrowserDatabase.instance();
    final rows = await db.query(
      'reader_documents',
      columns: <String>['url', 'title', 'saved_at'],
      orderBy: 'saved_at DESC, url ASC',
      where: query.trim().isEmpty
          ? null
          : 'instr(lower(title || char(10) || url), lower(?)) > 0',
      whereArgs: query.trim().isEmpty ? null : [query.trim()],
      limit: limit,
      offset: offset,
    );
    return rows
        .map(
          (row) => BrowserOfflineArticle(
            url: row['url'] as String,
            title: row['title'] as String,
            savedAt: row['saved_at'] as int,
          ),
        )
        .toList(growable: false);
  }

  /// 按真实网址重取摘要，离线副本消失时返回null，不自动重新联网抓取。
  static Future<BrowserOfflineArticle?> summary(String url) async {
    final db = await BrowserDatabase.instance();
    final rows = await db.query(
      'reader_documents',
      columns: ['url', 'title', 'saved_at'],
      where: 'url = ?',
      whereArgs: [url],
      limit: 1,
    );
    return rows.isEmpty
        ? null
        : BrowserOfflineArticle(
            url: url,
            title: rows.single['title'] as String,
            savedAt: rows.single['saved_at'] as int,
          );
  }

  /// 保存纯文本快照；同网址显式重存时整体替换，不混用旧文章块。
  static Future<void> save({
    required String url,
    required String title,
    required List<String> paragraphs,
  }) async {
    final Uri? uri = Uri.tryParse(url);
    // 无有效网页身份或空正文不能存成无法定位的离线文章。
    if (uri == null ||
        !<String>['http', 'https'].contains(uri.scheme) ||
        uri.host.isEmpty ||
        paragraphs.isEmpty) {
      throw const FormatException('正文为空或网址无效，未保存离线文章');
    }
    final Uint8List bytes = Uint8List.fromList(
      utf8.encode(jsonEncode(paragraphs)),
    );
    // 限制单篇快照体积，避免超大网页一次占满内存；用户原网页保持不变。
    if (bytes.length > 16 * 1024 * 1024) {
      throw const FormatException('离线正文超过 16 MiB，请缩小内容范围');
    }
    const int chunkSize = 256 * 1024;
    final int count = (bytes.length + chunkSize - 1) ~/ chunkSize;
    final Database db = await BrowserDatabase.instance();
    // 元数据和所有内容块必须一起提交，失败整体保留原有离线副本。
    await db.transaction((txn) async {
      await txn.delete(
        'reader_chunks',
        where: 'url = ?',
        whereArgs: <Object?>[url],
      );
      await txn.insert('reader_documents', <String, Object?>{
        'url': url,
        'title': title,
        'saved_at': DateTime.now().millisecondsSinceEpoch,
        'byte_length': bytes.length,
        'chunk_count': count,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      // 按原始 UTF-8 字节分块，重组后再解码，不会在代理对中间切坏文字。
      for (int index = 0; index < count; index++) {
        final int start = index * chunkSize;
        final int end = (start + chunkSize).clamp(0, bytes.length);
        await txn.insert('reader_chunks', <String, Object?>{
          'url': url,
          'chunk_index': index,
          'bytes': Uint8List.sublistView(bytes, start, end),
        });
      }
    });
  }

  /// 在同一只读快照重组正文；缺块、截断、错误编码均明确失败。
  static Future<List<String>> read(String url) async {
    final Database db = await BrowserDatabase.instance();
    return db.transaction((txn) async {
      final rows = await txn.query(
        'reader_documents',
        where: 'url = ?',
        whereArgs: <Object?>[url],
      );
      // 列表失效时不打开空白文章，提示用户返回刷新。
      if (rows.isEmpty) throw StateError('离线文章已不存在，请刷新');
      final chunks = await txn.query(
        'reader_chunks',
        where: 'url = ?',
        whereArgs: <Object?>[url],
        orderBy: 'chunk_index ASC',
      );
      // 数量与序号双重校验，不能跳过缺块继续展示残缺正文。
      if (chunks.length != rows.single['chunk_count'])
        throw StateError('离线正文缺块，无法完整读取');
      final BytesBuilder bytes = BytesBuilder(copy: false);
      // 顺序逐块重组原字节，缺失索引必须明确失败。
      for (int index = 0; index < chunks.length; index++) {
        // 块身份必须连续，防止错误顺序拼出无法察觉的错文。
        if (chunks[index]['chunk_index'] != index)
          throw StateError('离线正文块顺序异常');
        bytes.add(chunks[index]['bytes'] as Uint8List);
      }
      // 先核对完整字节数，再严格解码和恢复段落。
      if (bytes.length != rows.single['byte_length'])
        throw StateError('离线正文已截断');
      final Object? decoded = jsonDecode(utf8.decode(bytes.takeBytes()));
      // 只接受字符串段落列表，损坏JSON不能被当作正文显示。
      if (decoded is! List || decoded.any((item) => item is! String))
        throw const FormatException('离线正文格式异常');
      return List<String>.unmodifiable(decoded.cast<String>());
    });
  }

  /// 删除用户确认的离线副本，保留原网页、收藏与该网址的阅读位置。
  static Future<void> delete(String url) async {
    final Database db = await BrowserDatabase.instance();
    await db.transaction((txn) async {
      await txn.delete(
        'reader_chunks',
        where: 'url = ?',
        whereArgs: <Object?>[url],
      );
      await txn.delete(
        'reader_documents',
        where: 'url = ?',
        whereArgs: <Object?>[url],
      );
    });
  }
  // #endregion

  // #region 段落位置
  /// 按网址读取上次可见段落，正文变化后的边界由页面按当前段落数限制。
  static Future<int> position(String url) async {
    final Database db = await BrowserDatabase.instance();
    final rows = await db.query(
      'reader_positions',
      where: 'url = ?',
      whereArgs: <Object?>[url],
    );
    return rows.isEmpty ? 0 : rows.single['paragraph_index'] as int;
  }

  /// 保存当前首个可见段落；只存位置，不记录用户选字或搜索文本。
  static Future<void> savePosition(String url, int index) async {
    // 空网址没有稳定身份，不创建无意义进度；合法位置不得为负。
    if (url.isEmpty || index < 0) return;
    final Database db = await BrowserDatabase.instance();
    await db.insert('reader_positions', <String, Object?>{
      'url': url,
      'paragraph_index': index,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }
  // #endregion
}
