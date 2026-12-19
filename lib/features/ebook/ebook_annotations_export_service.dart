// ─────────────────────────────────────────────────────────────
// 职责：把已冻结的单本书高亮/批注 Markdown 交给 Android 系统保存器。
// 对外入口：EbookAnnotationsExportService.saveMarkdown；取消返回 null，失败抛出。
// 取舍：只写用户选定的导出文件，绝不更新批注、进度或朗读会话；复用现有
//       file_picker 的 saveFile(bytes)，不将 SAF content URI 当普通磁盘路径。
// ─────────────────────────────────────────────────────────────

import 'dart:convert';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';

import 'ebook_annotations_export_domain.dart';

// #region 独立文件副作用
/// 保存入口不持有页面或仓库，系统位置选择期间业务快照保持不变。
abstract final class EbookAnnotationsExportService {
  /// 先完整生成 UTF-8 再调用 SAF；null 仅表示取消，不能显示保存成功。
  static Future<Uri?> saveMarkdown({
    required EbookAnnotationsExportSnapshot snapshot,
    required List<String> chapterTitles,
  }) async {
    final String markdown = ebookAnnotationsMarkdown(
      snapshot: snapshot,
      chapterTitles: List<String>.unmodifiable(chapterTitles),
    );
    final Uint8List bytes = Uint8List.fromList(utf8.encode(markdown));
    return FilePicker.saveFile(
      fileName: ebookAnnotationsExportFileName(snapshot.title),
      bytes: bytes,
      mimeType: 'text/markdown',
      dialogTitle: '保存当前书全部高亮与批注（明文 Markdown）',
    );
  }
}
// #endregion
