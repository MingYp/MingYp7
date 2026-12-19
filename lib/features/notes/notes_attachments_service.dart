// ─────────────────────────────────────────────────────────────
// 文件：lib/features/notes/notes_attachments_service.dart
// 职责：笔记附件的系统选择、私有副本暂存与提交后的读取/导出；只处理非图片文件。
// 对外入口：NotesAttachmentsService、NotesAttachmentSession。
// 取舍：沿用 file_picker 的 SAF 读法（不把 content URI 当磁盘路径）；
//       暂存目录在临时区，保存笔记时提升为私有副本；单文件 ≤20 MiB；
//       不解析文件内容，只按扩展名与大小校验；读取与导出都由仓库复核归属后才给字节。
// ─────────────────────────────────────────────────────────────

import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'notes_attachments_domain.dart';

// #region 附件会话
/// 附件暂存会话：编辑器持有，保存笔记时提交，放弃时清理。
class NotesAttachmentSession {
  NotesAttachmentSession._(this._directory, this.noteId);

  /// 会话私有暂存目录。
  final String _directory;

  /// 暂存身份 → (附件信息, 临时文件路径)。
  final Map<String, (NoteAttachment, String)> _staged = <String, (NoteAttachment, String)>{};

  /// 提交时已写出、尚未登记进数据库的永久副本。
  final Set<String> _pendingPermanent = <String>{};

  /// 会话绑定的笔记身份；null 表示尚未保存的新笔记。
  final int? noteId;

  /// 已关闭的会话不能再暂存或提交。
  bool _closed = false;

  /// 会话是否已关闭。
  bool get isClosed => _closed;

  /// 本次暂存的所有附件。
  List<NoteAttachment> get attachments => List<NoteAttachment>.unmodifiable(
    _staged.values.map((entry) => entry.$1),
  );
}
// #endregion

// #region 附件服务
/// 笔记附件的读写边界；所有数据库交互由 NotesRepository 完成。
abstract final class NotesAttachmentsService {
  /// 附件私有根目录（只解析路径，不创建）。
  static Future<String> _root() async {
    final Directory base = await getApplicationDocumentsDirectory();
    return p.join(base.path, 'notes', 'attachments');
  }

  /// 为一次编辑创建独占暂存会话。
  static Future<NotesAttachmentSession> beginSession(int? noteId) async {
    final Directory base = await getTemporaryDirectory();
    final Directory root = Directory(p.join(base.path, 'notes_attachment_staging'));
    await root.create(recursive: true);
    final Directory session = await root.createTemp('session_');
    return NotesAttachmentSession._(session.path, noteId);
  }

  /// 选择一个附件文件并暂存；用户取消返回 null，超限或扩展名不支持时抛出中文错误。
  static Future<NoteAttachment?> pickAndStage(NotesAttachmentSession session) async {
    final PlatformFile? file = await FilePicker.pickFile(
      dialogTitle: '选择笔记附件（保存私有副本）',
      type: FileType.custom,
      allowedExtensions: notesAllowedAttachmentExtensions,
    );
    // 系统选择取消即结束，不创建任何附件。
    if (file == null) return null;
    final String? extension = notesAttachmentExtension(file.name);
    // 白名单外的扩展名明确拒绝，不把未知文件放进私有目录。
    if (extension == null) {
      throw const FormatException('暂不支持该文件类型，可插入 PDF、压缩包、Office 文档、代码与常见文本文件');
    }
    final Uint8List bytes = await file.readAsBytes();
    // 空文件不是有效附件。
    if (bytes.isEmpty) throw const FormatException('所选文件是空文件');
    // 超过上限直接拒绝，不截断文件内容。
    if (bytes.length > notesMaxAttachmentBytes) {
      throw const FormatException('附件超过 20 MiB，请压缩后再插入');
    }
    return _stage(session, bytes, file.name, extension);
  }

  /// 暂存指定字节为附件（供导入/其它入口复用）。
  static NoteAttachment _stage(
    NotesAttachmentSession session,
    Uint8List bytes,
    String originalName,
    String extension,
  ) {
    // 已关闭的会话不能再写暂存目录。
    if (session._closed) throw StateError('附件会话已关闭，请重新进入编辑器');
    final math.Random random = math.Random();
    final String key = 'att_${DateTime.now().millisecondsSinceEpoch}_'
        '${random.nextInt(1 << 20).toRadixString(36)}';
    final NoteAttachment attachment = NoteAttachment(
      key: key,
      extension: extension,
      originalName: originalName,
      byteLength: bytes.length,
    );
    final String path = p.join(session._directory, attachment.reference.split('/').last);
    File(path).writeAsBytesSync(bytes, flush: true);
    session._staged[attachment.reference] = (attachment, path);
    return attachment;
  }

  /// 把暂存附件写出为私有永久副本；返回可登记的附件列表。
  ///
  /// 失败时回滚本次已写出的副本，不留半截文件。
  static Future<List<NoteAttachment>> promote(NotesAttachmentSession? session) async {
    // 空会话表示没有新增附件，直接返回空列表。
    if (session == null) return const <NoteAttachment>[];
    if (session._staged.isEmpty) return const <NoteAttachment>[];
    final String root = await _root();
    await Directory(root).create(recursive: true);
    final List<NoteAttachment> copied = <NoteAttachment>[];
    try {
      for (final (NoteAttachment, String) entry in session._staged.values) {
        final NoteAttachment attachment = entry.$1;
        final Directory dir = Directory(p.join(root, attachment.key));
        // 目录已存在说明身份冲突，不覆盖别人的副本。
        if (await dir.exists()) throw StateError('附件身份冲突，未覆盖原副本');
        await dir.create();
        session._pendingPermanent.add(attachment.key);
        copied.add(attachment);
        final File source = File(entry.$2);
        final File target = File(p.join(dir.path, 'file.${attachment.extension}'));
        await source.copy(target.path);
      }
      return copied;
    } catch (_) {
      await cleanup(copied);
      rethrow;
    }
  }

  /// 读取会话内暂存的附件字节；不在会话中返回 null。
  static Future<Uint8List?> readStaged(
    NotesAttachmentSession session,
    String reference,
  ) async {
    // 已关闭的会话不再提供暂存内容。
    if (session._closed) return null;
    final (NoteAttachment, String)? entry = session._staged[reference];
    // 不在本次会话中返回 null，不借用其他会话或已保存附件。
    if (entry == null) return null;
    final File file = File(entry.$2);
    // 暂存文件缺失时返回 null，调用方按「附件不可用」处理。
    if (!await file.exists()) return null;
    return file.readAsBytes();
  }

  /// 读取已保存附件的字节；路径由附件身份生成，不接受外部路径。
  static Future<Uint8List> readSaved(NoteAttachment attachment) async {
    final String path = p.join(
      await _root(),
      attachment.key,
      'file.${attachment.extension}',
    );
    final File file = File(path);
    // 副本缺失时明确报错，不返回空内容冒充成功。
    if (!await file.exists()) throw StateError('附件“${attachment.originalName}”副本已缺失');
    final Uint8List bytes = await file.readAsBytes();
    // 字节数与登记不符说明副本被截断或替换，拒绝读取。
    if (bytes.length != attachment.byteLength) {
      throw StateError('附件“${attachment.originalName}”副本不完整');
    }
    return bytes;
  }

  /// 清理指定附件的永久副本（best effort，不影响其它附件）。
  static Future<void> cleanup(Iterable<NoteAttachment> attachments) async {
    final String root = await _root();
    for (final NoteAttachment attachment in attachments) {
      try {
        final Directory dir = Directory(p.join(root, attachment.key));
        // 只删除本次附件自己的目录，非空目录说明还有别的文件，不强行删除。
        if (await dir.exists()) {
          if (await dir.list().isEmpty) {
            await dir.delete();
          }
        }
      } catch (_) {
        // 清理失败只遗留副本，不影响已提交操作。
      }
    }
  }

  /// 关闭会话：已提交时只释放待登记集合，未提交时清理暂存目录。
  static Future<void> closeSession(
    NotesAttachmentSession? session, {
    bool committed = false,
  }) async {
    // 空会话或已关闭会话直接返回。
    if (session == null || session._closed) return;
    if (committed) {
      // 事务已接管所有权，dispose 不得删除已登记附件。
      session._pendingPermanent.clear();
      session._closed = true;
      return;
    }
    // 放弃时删除暂存目录，失败保留句柄供用户重试。
    try {
      final Directory dir = Directory(session._directory);
      if (await dir.exists()) await dir.delete(recursive: true);
    } catch (_) {
      // 清理失败不影响放弃语义，下次进入编辑器会新建会话。
    }
    session._closed = true;
  }
}
// #endregion
