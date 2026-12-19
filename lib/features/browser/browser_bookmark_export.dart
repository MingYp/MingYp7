// ─────────────────────────────────────────────────────────────
// 职责：冻结书签与文件夹的纯快照，生成可供其他浏览器读取的标准书签 HTML。
// 对外入口：BrowserBookmarkExportSnapshot、encodeBrowserBookmarksHtml。
// 取舍：只使用给定值，不读时钟/数据库/网页；标题与网址必须转义，旧危险地址宁可报错，
//       不把历史、Cookie 或网页正文带出应用，也不把导出误称为完整恢复备份。
// ─────────────────────────────────────────────────────────────

import 'dart:convert';

import 'browser_domain.dart';

// #region 不可变导出快照
/// 同一数据库事务取得的全部收藏与文件夹，保存器开启后不再随列表变更漂移。
class BrowserBookmarkExportSnapshot {
  /// 固定集合顺序与内容，防止调用方改列表导致保存时漏项或变更文件夹。
  BrowserBookmarkExportSnapshot({
    required Iterable<BookmarkItem> bookmarks,
    required Iterable<BookmarkFolder> folders,
  }) : bookmarks = List<BookmarkItem>.unmodifiable(bookmarks),
       folders = List<BookmarkFolder>.unmodifiable(folders);

  /// 全部原始收藏，不应用搜索或当前文件夹筛选。
  final List<BookmarkItem> bookmarks;

  /// 全部单层文件夹，包括空文件夹，以保留用户整理的结构。
  final List<BookmarkFolder> folders;
}
// #endregion

// #region 标准 HTML 的纯编码
/// 生成 Netscape 书签格式；原时间使用秒级 ADD_DATE，数据库毫秒值保持不变。
/// 仅改变文件中的格式与转义，不规范化原网址、不修改标题或业务记录。
String encodeBrowserBookmarksHtml(BrowserBookmarkExportSnapshot snapshot) {
  const HtmlEscape escape = HtmlEscape(HtmlEscapeMode.element);
  const HtmlEscape attributeEscape = HtmlEscape(HtmlEscapeMode.attribute);
  final Set<int> folderIds = snapshot.folders
      .map((BookmarkFolder folder) => folder.id)
      .toSet();
  final Map<int, List<BookmarkItem>> grouped = <int, List<BookmarkItem>>{};
  final List<BookmarkItem> unfiled = <BookmarkItem>[];

  // 校验整份快照后才生成文件，不能将旧的 javascript 等地址导出成可点击链接。
  for (final BookmarkItem item in snapshot.bookmarks) {
    final Uri? uri = Uri.tryParse(item.url.trim());
    if (uri == null ||
        (uri.scheme.toLowerCase() != 'http' &&
            uri.scheme.toLowerCase() != 'https') ||
        parseHttpAddress(item.url) == null) {
      throw FormatException(
        '收藏“${item.title.isEmpty ? item.url : item.title}”的网址无效，请先编辑后再导出',
      );
    }
    final int? folderId = item.folderId;
    // 即使旧库出现失效关联也不丢收藏，按无文件夹输出；不会回写或修复数据库。
    if (folderId == null || !folderIds.contains(folderId)) {
      unfiled.add(item);
    } else {
      (grouped[folderId] ??= <BookmarkItem>[]).add(item);
    }
  }

  final StringBuffer html = StringBuffer()
    ..writeln('<!DOCTYPE NETSCAPE-Bookmark-file-1>')
    ..writeln('<!-- 此文件是含网址的明文书签导出，不是应用完整备份。 -->')
    ..writeln(
      '<META HTTP-EQUIV="Content-Type" CONTENT="text/html; charset=UTF-8">',
    )
    ..writeln('<TITLE>MingYp 书签</TITLE>')
    ..writeln('<H1>MingYp 书签</H1>')
    ..writeln('<DL><p>');

  // 默认收藏直接置于根目录，不凭空添加会与用户同名的“默认收藏”文件夹。
  void appendBookmark(BookmarkItem item, String indent) {
    final int seconds = item.createdAt.millisecondsSinceEpoch ~/ 1000;
    html.writeln(
      '$indent<DT><A HREF="${attributeEscape.convert(item.url)}" '
      'ADD_DATE="$seconds">${escape.convert(item.title)}</A>',
    );
  }

  for (final BookmarkItem item in unfiled) {
    appendBookmark(item, '    ');
  }
  for (final BookmarkFolder folder in snapshot.folders) {
    final int seconds = folder.createdAt.millisecondsSinceEpoch ~/ 1000;
    html
      ..writeln(
        '    <DT><H3 ADD_DATE="$seconds">${escape.convert(folder.name)}</H3>',
      )
      ..writeln('    <DL><p>');
    for (final BookmarkItem item in grouped[folder.id] ?? <BookmarkItem>[]) {
      appendBookmark(item, '        ');
    }
    html.writeln('    </DL><p>');
  }
  html.writeln('</DL><p>');
  return html.toString();
}
// #endregion
