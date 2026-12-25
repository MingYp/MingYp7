// ─────────────────────────────────────────────────────────────
// 职责：本地 HTML 收藏的纯值、应用私有副本与元数据读写，供上网收藏页和查看器共用。
// 对外入口：BrowserLocalHtmlDocument、BrowserLocalHtmlStore、isLocalHtmlFileName、maxBrowserLocalHtmlBytes。
// 取舍：原始字节复制到应用私有目录，数据库只存索引，避免大文件撑破 SQLite 单行游标；
//       不改原文件、不访问网络，仅接受 UTF-8 或 GBK 编码的 .html/.htm 文件。
// ─────────────────────────────────────────────────────────────

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:fast_gbk/fast_gbk.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';

import 'browser_database.dart';

// #region 常量与不可变值
/// 单个 HTML 文件的读取上限，避免误选大型归档或耗尽手机内存。
const int maxBrowserLocalHtmlBytes = 16 * 1024 * 1024;

// 副本由应用随机命名；从库回读时校验形状，不让损坏的元数据越过私有目录边界。
final RegExp _storedHtmlName = RegExp(r'^[a-f0-9]{32}\.html$');

/// 应用内随机副本的随机源；只生成文件名，不承担内容加密职责。
final Random _storedHtmlRandom = Random.secure();

/// 是否为允许导入的本地 HTML 文件扩展名；系统选择器结果仍须二次核对。
bool isLocalHtmlFileName(String fileName) {
  final String extension = p.extension(fileName.trim()).toLowerCase();
  return extension == '.html' || extension == '.htm';
}

/// 收藏页展示的本地 HTML 条目；值对象不携带文件正文或平台对象。
final class BrowserLocalHtmlDocument {
  /// 接受数据库已确认的身份、时间与大小，不在值对象内读取时钟或文件系统。
  const BrowserLocalHtmlDocument({
    required this.id,
    required this.name,
    required this.storedName,
    required this.importedAt,
    required this.byteSize,
  });

  /// 数据库自增身份，用来在同一文件名多次导入时准确删除所选副本。
  final int id;

  /// 用户选择时的文件名，只作展示，不参与私有路径拼接。
  final String name;

  /// 应用私有目录内的随机文件名，与用户文件名解耦以隔离重名和路径字符。
  final String storedName;

  /// 导入时刻的 UTC 快照；展示本地日期时由界面显式转换。
  final DateTime importedAt;

  /// 原始 HTML 字节数，用于列表说明和异常副本的体积核对。
  final int byteSize;

  /// 从 SQLite 行还原值对象；字段缺失或类型异常时直接抛错，不能伪装成空文件。
  factory BrowserLocalHtmlDocument.fromMap(Map<String, Object?> row) =>
      BrowserLocalHtmlDocument(
        id: row['id'] as int,
        name: row['name'] as String,
        storedName: row['stored_name'] as String,
        importedAt: DateTime.fromMillisecondsSinceEpoch(
          row['imported_at'] as int,
          isUtc: true,
        ),
        byteSize: row['byte_size'] as int,
      );
}
// #endregion

// #region 本地副本与持久化
/// 管理本地 HTML 收藏的导入、检索、读取和删除；不修改原文件，也不联网获取资源。
abstract final class BrowserLocalHtmlStore {
  /// 取得本地 HTML 副本目录；导入前才创建，纯列表读取不制造空目录。
  static Future<Directory> _directory({bool create = false}) async {
    final Directory documents = await getApplicationDocumentsDirectory();
    final Directory directory = Directory(
      p.join(documents.path, 'browser', 'local_html'),
    );
    // 只有真正写入副本时才建目录，卸载后随应用文档目录一同清理。
    if (create && !await directory.exists()) {
      await directory.create(recursive: true);
    }
    return directory;
  }

  /// 生成不会与用户文件名冲突的随机私有文件名；32 位十六进制保留足够随机空间。
  static String _newStoredName() {
    // 每份副本都独立取随机名，同名文件再次导入也不会覆盖旧收藏的正文。
    final String token = List<String>.generate(16, (_) {
      return _storedHtmlRandom.nextInt(256).toRadixString(16).padLeft(2, '0');
    }).join();
    return '$token.html';
  }

  /// 将库中副本名限制在私有目录的直接子文件；异常元数据不能变成任意路径读取。
  static Future<File> _fileFor(String storedName) async {
    // 写入与读取都先验证名字形状，防止损坏记录中的斜线或目录穿越。
    if (!_storedHtmlName.hasMatch(storedName)) {
      throw StateError('本地 HTML 副本记录无效，请重新导入');
    }
    final Directory directory = await _directory();
    return File(p.join(directory.path, storedName));
  }

  /// 严格识别 UTF-8 或 GBK 文本；不是文本、为空或两种编码都无法还原时整份拒绝。
  static String _decodeHtml(Uint8List bytes) {
    // 空文件无法在查看器呈现，也不应留下让用户误以为成功的收藏条目。
    if (bytes.isEmpty) {
      throw const FormatException('HTML 文件是空的，未导入');
    }
    try {
      // 先按严格 UTF-8 解码；成功就保持原文本，不用 GBK 猜测改变内容。
      return utf8.decode(bytes);
    } on FormatException {
      // UTF-8 不可用时尝试 GBK；旧本地网页常见此编码，仍须严格验证而非替换丢字。
      for (int index = 0; index < bytes.length; index++) {
        final int lead = bytes[index];
        // ASCII 字节不参与双字节配对，跳过即可。
        if (lead <= 0x7f) continue;
        // GBK 首字节必须在 0x81～0xFE 且后面还有尾字节，否则不是完整双字节字符。
        if (lead < 0x81 || lead > 0xfe || index + 1 >= bytes.length) {
          throw const FormatException('本地 HTML 不是有效的 UTF-8 或 GBK 文本');
        }
        final int trail = bytes[++index];
        // 尾字节越界或为保留值 0x7F 时拒绝，fast_gbk 会在这里静默跳过。
        if (trail < 0x40 || trail > 0xfe || trail == 0x7f) {
          throw const FormatException('本地 HTML 不是有效的 UTF-8 或 GBK 文本');
        }
      }
      try {
        // 只接受无非法替换的 GBK 解码，损坏文本不能用问号冒充完整页面。
        return gbk.decode(bytes, allowMalformed: false);
      } on FormatException {
        throw const FormatException('本地 HTML 不是有效的 UTF-8 或 GBK 文本');
      }
    }
  }

  /// 按导入时间倒序列出本地 HTML，并可按文件名做字面子串筛选；不读取文件内容。
  static Future<List<BrowserLocalHtmlDocument>> list({
    String query = '',
  }) async {
    final Database database = await BrowserDatabase.instance();
    final List<Map<String, Object?>> rows = await database.query(
      'local_html_documents',
      orderBy: 'imported_at DESC, id DESC',
    );
    final String needle = query.trim().toLowerCase();
    final List<BrowserLocalHtmlDocument> documents =
        <BrowserLocalHtmlDocument>[];
    // 逐行还原并过滤；名称只作纯文本比较，% 和 _ 不会被当成 SQL 通配符。
    for (final Map<String, Object?> row in rows) {
      final BrowserLocalHtmlDocument document =
          BrowserLocalHtmlDocument.fromMap(row);
      // 空搜索保留全部；有搜索词只保留文件名包含关键词的条目。
      if (needle.isEmpty || document.name.toLowerCase().contains(needle)) {
        documents.add(document);
      }
    }
    return List<BrowserLocalHtmlDocument>.unmodifiable(documents);
  }

  /// 按收藏身份读取一条本地 HTML 元数据；不存在时返回 null，由导航方提示重新导入。
  static Future<BrowserLocalHtmlDocument?> getById(int id) async {
    // 非正身份不可能来自合法地址，直接拒绝以免把无效查询当未找到。
    if (id <= 0) {
      throw ArgumentError.value(id, 'id', '本地 HTML 身份必须为正整数');
    }
    final Database database = await BrowserDatabase.instance();
    final List<Map<String, Object?>> rows = await database.query(
      'local_html_documents',
      where: 'id = ?',
      whereArgs: <Object?>[id],
      limit: 1,
    );
    // 记录被删除或旧会话恢复时可能找不到，返回空让页面展示明确错误。
    if (rows.isEmpty) return null;
    return BrowserLocalHtmlDocument.fromMap(rows.single);
  }

  /// 验证并导入用户选中的单个 HTML 文件；先写私有副本再登记，登记失败会回收副本。
  static Future<BrowserLocalHtmlDocument> importHtml({
    required String fileName,
    required Uint8List bytes,
  }) async {
    final String name = p.basename(fileName.trim());
    // 文件选择器之外再核对扩展名和名称上限，系统提供方的类型提示不是安全边界。
    if (!isLocalHtmlFileName(name) || name.length > 512) {
      throw const FormatException('请选择文件名不超过 512 个字符的 .html 或 .htm 本地文件');
    }
    // 在落盘前检查体积和内容编码，失败时不会留下半成品或收藏索引。
    if (bytes.length > maxBrowserLocalHtmlBytes) {
      throw const FormatException('本地 HTML 文件超过 16 MiB，请精简后再导入');
    }
    _decodeHtml(bytes);
    final String storedName = _newStoredName();
    final Directory directory = await _directory(create: true);
    final File target = File(p.join(directory.path, storedName));
    await target.writeAsBytes(bytes, flush: true);
    final DateTime importedAt = DateTime.now().toUtc();
    try {
      // 文件和数据库分开保存：私有文件承载大正文，索引只保留小型元数据。
      final Database database = await BrowserDatabase.instance();
      final int id = await database.insert('local_html_documents', {
        'name': name,
        'stored_name': storedName,
        'imported_at': importedAt.millisecondsSinceEpoch,
        'byte_size': bytes.length,
      });
      return BrowserLocalHtmlDocument(
        id: id,
        name: name,
        storedName: storedName,
        importedAt: importedAt,
        byteSize: bytes.length,
      );
    } catch (_) {
      // 元数据未写成时回收刚写入的副本，收藏页消失的孤儿文件不应留在私有目录。
      try {
        // 只有本方法明确创建的路径才清理，删除失败仍保留原始写入异常。
        if (await target.exists()) await target.delete();
      } catch (_) {
        // 回收失败不能掩盖真正的登记错误，残留文件不在收藏列表中显示。
      }
      rethrow;
    }
  }

  /// 读取并解码私有副本供查看器展示；缺失、超限或编码错误都明确抛错而不是显示空白。
  static Future<String> readHtml(BrowserLocalHtmlDocument document) async {
    final File file = await _fileFor(document.storedName);
    // 备份或外部损坏可能移走文件，明确提示重新导入而非悄悄创建空页面。
    if (!await file.exists()) {
      throw StateError('本地 HTML 副本已丢失，请重新导入');
    }
    // 实际文件体积也受限，防止磁盘上的副本被替换后绕过导入时的体积边界。
    if (await file.length() > maxBrowserLocalHtmlBytes) {
      throw StateError('本地 HTML 副本超过 16 MiB，无法打开，请重新导入');
    }
    final Uint8List bytes = await file.readAsBytes();
    return _decodeHtml(bytes);
  }

  /// 删除所选收藏及其私有副本；原文件不归应用管理，绝不尝试删除。
  static Future<void> delete(BrowserLocalHtmlDocument document) async {
    final File file = await _fileFor(document.storedName);
    final Database database = await BrowserDatabase.instance();
    // 同时匹配身份和副本名，迟到的旧行不能误删同一文件名的另一份导入。
    final int removed = await database.delete(
      'local_html_documents',
      where: 'id = ? AND stored_name = ?',
      whereArgs: <Object?>[document.id, document.storedName],
    );
    // 记录已不在库中时提示刷新，不把一次空删除报告成成功。
    if (removed == 0) {
      throw StateError('这个本地 HTML 已不在收藏中，请刷新列表');
    }
    try {
      // 收藏记录已经成功删除；副本清理失败只留下不可见文件，不能反报整次操作失败。
      if (await file.exists()) await file.delete();
    } catch (_) {
      // 私有目录清理失败不还原已删除的收藏，避免用户看到已删条目又复活。
    }
  }
}
// #endregion
