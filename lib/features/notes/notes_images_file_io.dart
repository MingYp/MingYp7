// ─────────────────────────────────────────────────────────────
// 职责：笔记图片独占暂存、稳定私有副本及明确目标清理；不直接访问数据库。
// 对外入口：NotesImageSession、NotesImagesFileIo；仅由串行仓库调用。
// 取舍：附件目录独立于每次更换的正文目录；路径由校验后的身份生成，
//       不接收正文/原始文件名作磁盘路径，不递归清理已保存图片目录。
// ─────────────────────────────────────────────────────────────

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'notes_images_domain.dart';

// #region 不可伪造的编辑会话
/// 编辑页拥有的暂存句柄；只能由 IO 边界创建，不可指定目录或挪用另一笔记所有权。
class NotesImageSession {
  NotesImageSession._(this._directory, this.noteId);

  final String _directory;
  final Map<String, (NoteImage, String)> _staged =
      <String, (NoteImage, String)>{};
  // 也记录写入失败的独占目标，放弃时能重试清理，不把未成功插入的半文件遗忘。
  final Set<String> _temporaryPaths = <String>{};
  final Map<String, NoteImage> _pendingPermanent = <String, NoteImage>{};
  bool _closed = false;

  /// 创建会话时固定的笔记身份；null 表示尚未保存的新建笔记。
  final int? noteId;

  /// 全部选入图片，不因用户删去正文引用而丢失，保存时全部登记。
  List<NoteImage> get images =>
      List<NoteImage>.unmodifiable(_staged.values.map((entry) => entry.$1));

  /// 本会话明确创建、尚未提交登记的新永久目标；仓库清理前必须复核数据库未登记。
  List<NoteImage> get pendingPermanentImages =>
      List<NoteImage>.unmodifiable(_pendingPermanent.values);

  /// 关闭后禁止继续暂存或重复提交，防止已提交会话被当作另一新笔记附件。
  bool get isClosed => _closed;
}
// #endregion

/// 所有调用由 NotesRepository 队列串行化，文件与数据库之间的补偿由仓库决定。
abstract final class NotesImagesFileIo {
  // 未提交永久目标保持会话独占；即使补偿删了文件，也不允许别的会话重用同身份。
  static final Map<String, NotesImageSession> _pendingOwners =
      <String, NotesImageSession>{};

  // 只解析永久根、不创建目录；提交后清理不能因为目录创建失败误报业务未提交。
  static Future<String> _imagesDir() async {
    final Directory base = await getApplicationDocumentsDirectory();
    return p.join(base.path, 'notes', 'images');
  }

  /// 为一次编辑分配独占临时目录；取消选图或放弃不创建数据库记录。
  static Future<NotesImageSession> beginSession(int? noteId) async {
    final Directory base = await getTemporaryDirectory();
    final Directory root = Directory(p.join(base.path, 'notes_image_staging'));
    await root.create(recursive: true);
    final Directory session = await root.createTemp('session_');
    return NotesImageSession._(session.path, noteId);
  }

  // 句柄构造私有且根固定；会话关闭后不能再写临时目录。
  static void _requireSession(NotesImageSession session) {
    if (session._closed) throw StateError('图片会话已关闭，请重新进入编辑器');
  }

  /// 暂存原始字节；失败只清本次独占目标，不改变其他待保存或已保存图片。
  static Future<NoteImage> stage(
    NotesImageSession session,
    Uint8List bytes,
    String originalName,
  ) async {
    _requireSession(session);
    final String? extension = notesImageExtension(bytes);
    if (extension == null) throw const FormatException('图片格式不支持');
    final Directory imageDir = await Directory(session._directory)
        .createTemp('image_');
    final NoteImage image = NoteImage(
      key: p.basename(imageDir.path),
      extension: extension,
      originalName: originalName,
      byteLength: bytes.length,
  );
  if (!isValidNoteImage(image)) {
    // 身份校验不过就不建立目录，避免留下一个无法被后续读写识别的图片目标。
    await imageDir.delete();
      throw StateError('无法建立安全的图片身份');
    }
    final String path = p.join(imageDir.path, 'image.$extension');
    session._temporaryPaths.add(path);
    try {
      await File(path).writeAsBytes(bytes, flush: true);
      session._staged[image.reference] = (image, path);
      return image;
    } catch (_) {
      await _removeKnown(path, bestEffort: true);
      rethrow;
    }
  }

  // 规范身份生成路径；不信任文件名、百分号编码、相对点段或跨笔记绝对地址。
  static Future<String> _permanentPath(NoteImage image) async {
    if (!isValidNoteImage(image)) throw StateError('图片元数据无效，已停止文件操作');
    return p.join(await _imagesDir(), image.key, 'image.${image.extension}');
  }

  // 先核对大小和原始签名，缺失/截断文件不能伪装成导出成功；像素解码由服务处理。
  static Future<Uint8List> _readChecked(NoteImage image, String path) async {
    final File file = File(path);
    if (!await file.exists()) {
      throw StateError('图片“${image.originalName}”副本已缺失');
  }
  if (await file.length() != image.byteLength) {
    // 副本字节数与身份记录不符说明文件被截断或替换，拒绝读取以免写进坏图片。
    throw StateError('图片“${image.originalName}”副本不完整');
    }
    final Uint8List bytes = await file.readAsBytes();
    if (bytes.length != image.byteLength ||
        notesImageExtension(bytes) != image.extension) {
      throw StateError('图片“${image.originalName}”格式或内容已损坏');
    }
    return bytes;
  }

  /// 读取当前会话的图片；返回 null 表示不在会话中，不能自动借用其他会话。
  static Future<Uint8List?> readStaged(
    NotesImageSession session,
    String reference,
  ) async {
    _requireSession(session);
    final (NoteImage, String)? entry = session._staged[reference];
    if (entry == null) return null;
    return _readChecked(entry.$1, entry.$2);
  }

  /// 读取仓库已复核所有权的永久副本，不接收正文路径作为 File 参数。
  static Future<Uint8List> readImage(NoteImage image) async =>
      _readChecked(image, await _permanentPath(image));

  /// 提交前建立所有新永久副本；本方法失败补偿本次已完成副本，暂存仍可重试。
  static Future<List<NoteImage>> promote(NotesImageSession? session) async {
    if (session == null) return <NoteImage>[];
    _requireSession(session);
    final List<NoteImage> copied = <NoteImage>[];
    try {
      // 仅保存的新副本阶段创建根，路径读取/补偿/永久删除清理均不创建目录。
      if (session._staged.isNotEmpty) {
        await Directory(await _imagesDir()).create(recursive: true);
      }
      for (final (NoteImage, String) entry in session._staged.values) {
        final NoteImage image = entry.$1;
        final String target = await _permanentPath(image);
        final Directory imageDir = Directory(p.dirname(target));
  final NotesImageSession? owner = _pendingOwners[image.key];
  if (owner != null && !identical(owner, session)) {
    // 同一个图片 key 只能由一个编辑会话持有：别会话正在写时覆盖会弄丢它的副本。
    throw StateError('图片身份由其他编辑会话持有，未覆盖其副本');
        }
        // 仓库已复核尚未DB登记；只能重试清理此会话亲自创建的失败永久目标。
        if (identical(owner, session) &&
            session._pendingPermanent.containsKey(image.key)) {
          await _removeKnown(target, bestEffort: false);
          session._pendingPermanent.remove(image.key);
          _pendingOwners.remove(image.key);
        }
        if (await imageDir.exists()) throw StateError('图片身份冲突，未覆盖原副本');
        await imageDir.create();
        session._pendingPermanent[image.key] = image;
        _pendingOwners[image.key] = session;
        copied.add(image);
        final Uint8List bytes = await _readChecked(image, entry.$2);
        await File(target).writeAsBytes(bytes, flush: true);
      }
      return copied;
    } catch (_) {
      await cleanupImages(copied);
      rethrow;
    }
  }

  // 仅删除已计算的文件及其空独占目录；清理失败不能造成其他图片连带损失。
  static Future<void> _removeKnown(
    String path, {
    required bool bestEffort,
  }) async {
    try {
      final File file = File(path);
      if (await file.exists()) await file.delete();
  final Directory parent = Directory(p.dirname(path));
  if (await parent.exists() && await parent.list().isEmpty) {
    // 只删除本次留下的空目录；里面还有文件说明是别的图片，不能顺手清掉。
    await parent.delete();
      }
    } catch (error) {
      if (!bestEffort) rethrow;
      debugPrint('笔记图片清理未完成（不影响已提交操作）：$error');
    }
  }

  /// 提交后清理明确附件或失败补偿新副本；不扫描孤立文件，不触碰用户来源图片。
  static Future<void> cleanupImages(Iterable<NoteImage> images) async {
    for (final NoteImage image in images) {
      try {
        // 路径提供方也可能失败；整张附件清理都属于 best effort，不盖住保存原异常。
        final String path = await _permanentPath(image);
        await _removeKnown(path, bestEffort: true);
      } catch (error) {
        debugPrint('笔记图片清理路径解析失败（仅遗留副本，不影响已提交操作）：$error');
      }
    }
  }

  /// 放弃时先清理再关闭，清理失败保留句柄以便用户重试；提交后允许只报告遗留暂存。
  static Future<void> closeSession(
    NotesImageSession? session, {
    bool committed = false,
  }) async {
    if (session == null || session._closed) return;
    if (committed) {
      // 事务已转移到笔记所有权；先清空未提交集合，dispose绝不能删除已登记图片。
      for (final NoteImage image in session._pendingPermanent.values) {
        if (identical(_pendingOwners[image.key], session)) {
          _pendingOwners.remove(image.key);
        }
      }
      session._pendingPermanent.clear();
      session._closed = true;
    }
  try {
    // 清理失败永久目标：先确认每个 key 都归本会话，再逐个删除，避免误删别的会话文件。
    for (final NoteImage image in session.pendingPermanentImages) {
      // 目标归属不一致说明会话状态已损坏，整批中止而不是继续删。
      if (!identical(_pendingOwners[image.key], session)) {
          throw StateError('未提交图片目标的会话所属异常，禁止清理');
        }
        await _removeKnown(await _permanentPath(image), bestEffort: false);
        session._pendingPermanent.remove(image.key);
        _pendingOwners.remove(image.key);
      }
      for (final String path in session._temporaryPaths) {
        await _removeKnown(path, bestEffort: false);
      }
  final Directory dir = Directory(session._directory);
  if (await dir.exists()) {
    // 关闭会话前确认暂存目录已空；还有文件就拒绝关闭，防止孤儿文件残留。
    if (!await dir.list().isEmpty) throw StateError('图片暂存目录尚未清空，请重试');
        await dir.delete();
      }
      session._closed = true;
    } catch (error) {
      if (!committed) rethrow;
      debugPrint('笔记已保存，图片暂存清理未完成：$error');
    }
  }

  /// 兼容旧正文手写的本地图片，但拒绝整个笔记私有根的绝对/穿越访问。
  static Future<Uint8List> readLegacyLocal(String reference) async {
    final Uri uri = Uri.parse(reference);
    if ((uri.scheme.isNotEmpty && uri.scheme != 'file') ||
        uri.hasQuery ||
        uri.hasFragment) {
      throw StateError('本地图片路径不支持');
    }
    final File file = File.fromUri(uri);
    final String path = p.normalize(p.absolute(file.path));
    final Directory base = await getApplicationDocumentsDirectory();
    final Directory temporary = await getTemporaryDirectory();
    final List<String> protectedRoots = <String>[
      p.normalize(p.join(base.path, 'notes')),
      p.normalize(p.join(temporary.path, 'notes_image_staging')),
    ];
    // 同时保护永久和其他编辑页暂存；符号链接及 Android 路径别名不能绕过所属校验。
    final String resolved = p.normalize(await file.resolveSymbolicLinks());
    for (final String protectedRoot in protectedRoots) {
      final Directory root = Directory(protectedRoot);
      final String canonical = await root.exists()
          ? p.normalize(await root.resolveSymbolicLinks())
          : protectedRoot;
      if (p.equals(protectedRoot, path) ||
          p.isWithin(protectedRoot, path) ||
          p.equals(canonical, resolved) ||
          p.isWithin(canonical, resolved)) {
        throw StateError('私有/暂存图片必须通过当前笔记或会话的规范引用读取');
      }
    }
    return file.readAsBytes();
  }
}
