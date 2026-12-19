// ─────────────────────────────────────────────────────────────
// 文件：lib/features/notes/notes_transfer_service.dart
// 职责：集中执行笔记文件选择、读取、原子导入及逐篇系统保存副作用。
// 对外入口：NotesTransferService.pickImportTexts()、importBatch()、exportNotes()。
// 取舍：沿用已有 file_picker/archive；通过平台文件读取 API 和 saveFile(bytes)
//       适配 Android SAF，不把 content URI 当普通路径写入、不绕过系统位置选择。
//       先完整读取整批再提交一次 importTexts；导出互为独立文件，不能跨文件回滚。
// ─────────────────────────────────────────────────────────────

import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:file_picker/file_picker.dart';

import 'notes_domain.dart';
import 'notes_images_domain.dart';
import 'notes_images_service.dart';
import 'notes_repository.dart' show NotesRepository;
import 'notes_transfer_domain.dart';

// #region 文件副作用入口
/// 传输服务不持有 BuildContext，文件及仓库副作用不会散落在页面或纯 domain。
abstract final class NotesTransferService {
  /// 多选 MD/TXT 后完整读取；取消返回 null，任一扩展名/读取/编码错误拒绝整批。
  static Future<NotesImportBatch?> pickImportTexts({
    NotesTextEncoding encoding = NotesTextEncoding.utf8,
  }) async {
    final List<PlatformFile> files;
    try {
      // 13.x 的 pickFiles 本身就是多选入口，无须传旧版本 allowMultiple 参数。
      files = await FilePicker.pickFiles(
        dialogTitle: '选择要新增为笔记的 MD/TXT 文件',
        type: FileType.custom,
        allowedExtensions: const <String>['md', 'txt'],
      );
    } catch (error) {
      throw StateError('文件选择失败；未导入任何笔记。原因：$error');
    }
    if (files.isEmpty) return null;
    // 在读取任何正文前核对全部扩展名，不能信任文件提供方一定遵守筛选。
    for (final PlatformFile file in files) {
      if (!isNotesTextFile(file.name)) {
        throw StateError('“${file.name}”不是 MD/TXT 文件；本批未导入任何笔记。');
      }
    }
    final List<NotesImportDocument> documents = <NotesImportDocument>[];
    for (final PlatformFile file in files) {
      final String content;
      try {
        // 平台文件负责其 URI/缓存路径的读取，不直接用 dart:io 打开 SAF URI。
        final bytes = await file.readAsBytes();
        try {
          content = decodeNotesText(bytes, encoding);
        } on FormatException catch (error) {
          final String encodingHint = encoding == NotesTextEncoding.utf8
              ? '不是有效的 UTF-8。若来源确为 GBK，请在应用中明确选择 GBK 后重新选文件'
              : '不是可完整解码的 GBK（不支持 GB18030 四字节扩展）';
          throw StateError('编码错误：$encodingHint。原因：$error');
        }
      } catch (error) {
        throw StateError('“${file.name}”正文读取失败；本批未导入任何笔记。原因：$error');
      }
      documents.add(NotesImportDocument(name: file.name, content: content));
    }
    return NotesImportBatch(documents);
  }

  /// 只提交已确认的整批正文；仓库一次原子提交，绝不逐篇 create 或覆盖旧笔记。
  static Future<int> importBatch(NotesImportBatch batch, {int? folderId}) {
    return NotesRepository.importTexts(batch.contents, folderId: folderId);
  }

  // 单篇 ZIP 内容与相对引用同构，不改正文、不把网络图当作已导出的附件。
  static Future<Uint8List> _encodeImageZip(Note note) async {
    final List<NoteImage> images = await NotesRepository.imageManifestForExport(
      note,
    );
    final OutputStream output = OutputStream();
    final ZipEncoder encoder = ZipEncoder()..startEncode(output);
    final Uint8List content = encodeNotesExportText(note.content);
    encoder.addFile(ArchiveFile('content.md', content.length, content));
    for (final NoteImage image in images) {
      // 每次只读取/检查/编码一张原图，addFile之后编码器只保留中心目录元数据。
      final NotesImageBytes data = await NotesRepository.readImageForExport(
        note,
        image,
      );
      await NotesImagesService.validateDecodable(data.bytes);
      encoder.addFile(
        ArchiveFile(image.reference, data.bytes.length, data.bytes),
      );
    }
    encoder.endEncode();
    final List<int> encoded = output.getBytes();
    if (encoded.isEmpty) throw StateError('图片 ZIP 编码失败');
    // archive 3.6.1返回已有Uint8List视图，系统保存必须整包bytes，但不额外复制整包。
    return encoded is Uint8List
        ? encoded.asUnmodifiableView()
        : Uint8List.fromList(encoded);
  }

  /// 冻结调用时的篇目后串行保存；取消/失败停止并返回已经确认写出的数量。
  static Future<NotesExportResult> exportNotes({
    required List<Note> notes,
    required NotesExportFormat format,
    void Function(int exportedCount, int totalCount, String fileName)?
    onProgress,
  }) async {
    final List<Note> snapshot = List<Note>.unmodifiable(notes);
    final int total = snapshot.length;
    int exported = 0;
    String? currentName;
    bool savingCurrentFile = false;
    try {
      // 全批先检查正文可用性及字符完整性，不能把读取失败的占位空串写成文件。
      for (final Note note in snapshot) {
        currentName = note.title;
        if (note.contentError != null) {
          throw StateError('正文尚未成功读取：${note.contentError}');
        }
        validateNotesExportText(note.content);
      }
      final List<String> names = notesExportFileNames(
        snapshot.map((note) => note.title),
        format,
      );
      for (int index = 0; index < snapshot.length; index++) {
        final String fileName = names[index];
        currentName = fileName;
        onProgress?.call(exported, total, fileName);
        final Uint8List bytes = format == NotesExportFormat.imageZip
            ? await _encodeImageZip(snapshot[index])
            : encodeNotesExportText(snapshot[index].content);
        // 必须 await 每篇 saveFile：每篇让用户选位置，URI 非 null 才累加成功数。
        savingCurrentFile = true;
        final Uri? savedUri = await FilePicker.saveFile(
          fileName: fileName,
          bytes: bytes,
          mimeType: format.mimeType,
          dialogTitle: '保存第 ${index + 1}/$total 篇：$currentName',
        );
        if (savedUri == null) {
          return NotesExportResult(
            status: NotesExportStatus.cancelled,
            exportedCount: exported,
            totalCount: total,
          );
        }
        exported++;
        savingCurrentFile = false;
      }
      return NotesExportResult(
        status: NotesExportStatus.completed,
        exportedCount: exported,
        totalCount: total,
      );
    } catch (error) {
      return NotesExportResult(
        status: NotesExportStatus.failed,
        exportedCount: exported,
        totalCount: total,
        error:
            '“${currentName ?? '所选笔记'}”未能导出。原因：$error\n'
            '${savingCurrentFile ? '失败位置可能留下不完整文件，请自行检查；它不计入已导出数。' : '本篇尚未交给系统保存器，没有写出本篇文件。'}',
      );
    }
  }
}
// #endregion
