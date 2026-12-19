// ─────────────────────────────────────────────────────────────
// 职责：通过 Android 文件选择器读本地书签，显示确认前的只读导入预览。
// 对外入口：pickBrowserBookmarkImport、showBrowserBookmarkImportPreview。
// 取舍：按流限制体积，将解析移出 UI isolate；预览只用 Flutter 文本展示，不打开网页。
//       文件选择和确认都可以取消；本文件不拥有数据库，也不执行实际导入。
// ─────────────────────────────────────────────────────────────

import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show compute;
import 'package:flutter/material.dart';

import 'browser_bookmark_import.dart';

// #region 文件选择与流读取
/// 只读取用户选中的单个 HTML 文件；取消时返回 null，任何错误都还未写库。
Future<({String name, BrowserBookmarkImportFile file})?>
pickBrowserBookmarkImport() async {
  final PlatformFile? selected = await FilePicker.pickFile(
    dialogTitle: '选择浏览器导出的书签 HTML',
    type: FileType.custom,
    allowedExtensions: const <String>['html', 'htm'],
  );
  if (selected == null) return null;
  final String? extension = selected.extension?.toLowerCase();
  if ((extension != 'html' && extension != 'htm') ||
      !const <String>{'content', 'file'}.contains(selected.uri.scheme)) {
    throw const FormatException('请选择本地 .html 或 .htm 书签文件');
  }

  // 元数据可能缺失或不准确，已知大小与实际读取的累计字节数都要限制。
  const FormatException tooLarge = FormatException('书签文件超过 4 MiB，请分成较小文件后再导入');
  final int? knownLength = selected.lengthSync();
  if (knownLength != null && knownLength > maxBrowserBookmarkImportBytes) {
    throw tooLarge;
  }
  final BytesBuilder bytes = BytesBuilder(copy: false);
  // 流式读取并在每块到达时检查总量，超限立即中止，避免大文件耗尽内存。
  try {
    await for (final Uint8List chunk in selected.readAsByteStream()) {
      // 用剩余额度判断而不是累加后再比，避免先分配一个大缓冲区。
      if (chunk.length > maxBrowserBookmarkImportBytes - bytes.length) {
        throw tooLarge;
      }
      bytes.add(chunk);
    }
  } on FormatException {
    rethrow;
  } catch (_) {
    throw const FormatException('无法读取所选文件，请重新选择可访问的本地文件');
  }
  final BrowserBookmarkImportFile file = await compute(
    parseBrowserBookmarksHtml,
    bytes.takeBytes(),
  );
  return (name: selected.name, file: file);
}
// #endregion

// #region 只读预览路由
/// 展示将新增与将跳过的范围；只有按下确认按钮才返回 true 给调用页。
Future<bool?> showBrowserBookmarkImportPreview({
  required BuildContext context,
  required String fileName,
  required BrowserBookmarkImportPreview preview,
}) => Navigator.of(context).push<bool>(
  MaterialPageRoute<bool>(
    builder: (_) =>
        _BrowserBookmarkPreview(fileName: fileName, preview: preview),
  ),
);

// 用懒构建的列表展示每条待新增记录，长清单不创建上千个界面元素。
class _BrowserBookmarkPreview extends StatelessWidget {
  const _BrowserBookmarkPreview({
    required this.fileName,
    required this.preview,
  });

  /// 用户选中的文件名，显示在预览页里确认「导的是哪一份」。
  final String fileName;

  /// 解析结果：将新增的文件夹与书签，以及被跳过的无效链接数。
  final BrowserBookmarkImportPreview preview;

  /// 预览页布局：顶部摘要 + 将新增的文件夹 + 将新增的书签。
  ///
  /// 这个页面是写入前的最后确认关卡，所以只展示「将要发生什么」，
  /// 不做任何写入；用户点确认后才会真正落库。
  @override
  Widget build(BuildContext context) {
    final List<String> folders = preview.foldersToAdd;
    final List<BrowserImportBookmark> bookmarks = preview.bookmarksToAdd;
    return Scaffold(
      appBar: AppBar(title: const Text('导入书签预览')),
      body: SafeArea(
        bottom: false,
        child: ListView.builder(
          padding: const EdgeInsets.symmetric(vertical: 12),
          itemCount: 1 + folders.length + bookmarks.length,
          itemBuilder: (BuildContext context, int index) {
            if (index == 0) return _summary(context);
            if (index <= folders.length) {
              return ListTile(
                leading: const Icon(Icons.create_new_folder_outlined),
                title: Text(folders[index - 1]),
                subtitle: const Text('新增文件夹'),
              );
            }
            final BrowserImportBookmark bookmark =
                bookmarks[index - folders.length - 1];
            return ListTile(
              leading: const Icon(Icons.bookmark_add_outlined),
              title: Text(
                bookmark.title.isEmpty ? bookmark.url : bookmark.title,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              subtitle: Text(
                '${bookmark.folderName ?? '默认收藏'}\n${bookmark.url}',
                maxLines: 4,
                overflow: TextOverflow.ellipsis,
              ),
              // 不挂导航回调，预览任何一行都不会访问网址或改浏览历史。
            );
          },
        ),
      ),
      bottomNavigationBar: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: OverflowBar(
            spacing: 8,
            alignment: MainAxisAlignment.end,
            children: <Widget>[
              TextButton(
                onPressed: () => Navigator.of(context).pop(false),
                child: Text(preview.hasChanges ? '取消' : '返回'),
              ),
              if (preview.hasChanges)
                FilledButton(
                  onPressed: () => Navigator.of(context).pop(true),
                  child: const Text('确认导入'),
                ),
            ],
          ),
        ),
      ),
    );
  }

  // 单独说明跳过与复用范围，避免把同名目录的合并误解成覆盖旧数据。
  Widget _summary(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(fileName, style: Theme.of(context).textTheme.titleMedium),
        const SizedBox(height: 8),
        Text(
          '新增 ${preview.bookmarksToAdd.length} 条书签、${preview.foldersToAdd.length} 个文件夹；'
          '复用 ${preview.reusedFolders} 个同名文件夹。',
        ),
        Text(
          '跳过 ${preview.duplicates} 条重复网址和 ${preview.file.invalidLinks} 条无效或不支持的书签。',
        ),
        const SizedBox(height: 8),
        Text(
          preview.hasChanges
              ? '只新增下列内容。已有收藏的标题、日期和归属不变；确认后仍会复核。'
              : '没有需要新增的书签或文件夹，未修改已有数据。',
        ),
      ],
    ),
  );
}
// #endregion
