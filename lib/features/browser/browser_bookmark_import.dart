// ─────────────────────────────────────────────────────────────
// 职责：从浏览器书签 HTML 提取纯值，并按已有网址与文件夹生成只新增的导入清单。
// 对外入口：parseBrowserBookmarksHtml、planBrowserBookmarkImport、导入值对象。
// 取舍：DOM 仅在本地作为文本数据解析；不执行 HTML、不加载资源、不做任何写入。
//       只认根目录与单层分组；遇到多层目录则明确拒绝，不替用户改变归属。
// ─────────────────────────────────────────────────────────────

import 'dart:convert';

import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html;

import 'browser_domain.dart';

// #region 不可变的文件与预览清单
/// 从用户选中的单个文件解析出的内容，不包含 DOM 或任何可执行数据。
final class BrowserBookmarkImportFile {
  BrowserBookmarkImportFile._(
    Map<String, int?> folders,
    List<BrowserImportBookmark> bookmarks,
    this.invalidLinks,
  ) : folders = Map<String, int?>.unmodifiable(folders),
      bookmarks = List<BrowserImportBookmark>.unmodifiable(bookmarks);

  /// 单层文件夹名称与可用的原始创建时间；保留文件明确列出的空文件夹。
  final Map<String, int?> folders;

  /// 已校验的绝对 HTTP(S) 网址，按文件顺序保留以便预览与确定查重优先级。
  final List<BrowserImportBookmark> bookmarks;

  /// 非 HTTP(S)、不可解析或超过单字段限制的条目数，对用户明示而不悄悄入库。
  final int invalidLinks;
}

/// 唯一由本模块解析器产生的候选；不保存网页内容或隐式继承文件以外的目录。
final class BrowserImportBookmark {
  const BrowserImportBookmark._({
    required this.url,
    required this.urlKey,
    required this.title,
    required this.folderName,
    required this.createdAtMillis,
  });

  /// 保留原始、已校验的绝对网址，查重规范化不写回原网址。
  final String url;

  /// 只用于比较的规范键，路径、查询及片段不主动合并。
  final String urlKey;

  /// 由 HTML 实体解码的纯文本标题，不是可渲染的网页源码。
  final String title;

  /// 文件中的单层文件夹；根部书签固定为默认收藏，不随当前筛选而变。
  final String? folderName;

  /// 文件有效日期可保留；缺失时由执行导入的仓库提供当前时间。
  final int? createdAtMillis;
}

/// 对本地收藏的一次预览；提交时从同一文件复核清单，确认前无数据库写入。
final class BrowserBookmarkImportPreview {
  BrowserBookmarkImportPreview._({
    required this.file,
    required List<BrowserImportBookmark> bookmarksToAdd,
    required List<String> foldersToAdd,
    required this.duplicates,
  }) : bookmarksToAdd = List<BrowserImportBookmark>.unmodifiable(
         bookmarksToAdd,
       ),
       foldersToAdd = List<String>.unmodifiable(foldersToAdd);

  /// 绑定同一份已选文件，避免确认后重新读取可能已经变化的磁盘内容。
  final BrowserBookmarkImportFile file;

  /// 将新增的书签；不含文件内后来出现的同网址，也不含任何旧收藏。
  final List<BrowserImportBookmark> bookmarksToAdd;

  /// 只包含本地不存在的文件夹名称，同名旧文件夹只复用，不改其记录。
  final List<String> foldersToAdd;

  /// 与旧收藏冲突或在文件中重复的网址总数。
  final int duplicates;

  /// 已存在而将复用的同名文件夹数。
  int get reusedFolders => file.folders.length - foldersToAdd.length;

  /// 清单为空时不提供提交按钮，不能把全部跳过误报成写入成功。
  bool get hasChanges => bookmarksToAdd.isNotEmpty || foldersToAdd.isNotEmpty;

  /// 同一份文件的候选实例不可变，按顺序检查身份避免只比较条数而漏掉变化的条目。
  bool sameChangesAs(BrowserBookmarkImportPreview other) {
    if (!identical(file, other.file) ||
        duplicates != other.duplicates ||
        bookmarksToAdd.length != other.bookmarksToAdd.length ||
        foldersToAdd.length != other.foldersToAdd.length) {
      return false;
    }
    for (int i = 0; i < bookmarksToAdd.length; i++) {
      if (!identical(bookmarksToAdd[i], other.bookmarksToAdd[i])) return false;
    }
    for (int i = 0; i < foldersToAdd.length; i++) {
      if (foldersToAdd[i] != other.foldersToAdd[i]) return false;
    }
    return true;
  }
}
// #endregion

// #region 文件解析
/// 导入只针对适合手机预览的文件，选取端也按此上界停止读取。
const int maxBrowserBookmarkImportBytes = 4 * 1024 * 1024;

// 网址只校验明确的绝对协议；不把文件中的相对路径或其他协议补成 HTTPS。
final RegExp _absoluteHttp = RegExp(r'^https?://', caseSensitive: false);
final RegExp _decimal = RegExp(r'^[0-9]+$');

/// 读取 UTF-8 Netscape 书签格式（包括本应用导出的结构），只识别列表中的条目。
BrowserBookmarkImportFile parseBrowserBookmarksHtml(List<int> bytes) {
  if (bytes.length > maxBrowserBookmarkImportBytes) {
    throw const FormatException('书签文件超过 4 MiB，请分成较小文件后再导入');
  }
  final String source;
  try {
    // 书签 HTML 必须是 UTF-8；解码失败就明确要求重新导出，不猜编码。
    source = utf8.decode(bytes);
  } on FormatException {
    throw const FormatException('书签文件不是有效的 UTF-8，请重新导出为 UTF-8 HTML');
  }
  final dom.Document document = html.parse(source);
  final List<dom.Element> roots = (document.body?.children ?? <dom.Element>[])
      .where((dom.Element element) => element.localName == 'dl')
    .toList(growable: false);
  if (roots.length != 1) {
    // 标准书签文件只有一个根目录；多个或零个说明文件结构不符合预期，拒绝解析。
    throw const FormatException('未找到标准书签列表，请选择浏览器导出的书签 HTML');
  }
  return _BookmarkListReader().read(roots.single);
}

// 补根路径斜线、统一协议/主机规范形式，但保留非根路径、查询和片段的区别。
Uri? _importUri(String url) => url.length <= 8192 && _absoluteHttp.hasMatch(url)
    ? parseHttpAddress(url)
    : null;

String _urlKey(Uri uri) =>
    (uri.path.isEmpty ? uri.replace(path: '/') : uri).toString();

// Netscape ADD_DATE 为秒；限制支持的公历年份，损坏或缺失时回退到导入时间。
int? _readAddedDate(dom.Element element) {
  final String? raw = element.attributes['add_date']?.trim();
  if (raw == null || raw.length > 12 || !_decimal.hasMatch(raw)) return null;
  final int? seconds = int.tryParse(raw);
  return seconds != null && seconds <= 253402300799 ? seconds * 1000 : null;
}

// 树遍历最多递归一层；显式/省略 </DT> 的文件都可识别，不任意猜测隐藏的链接。
final class _BookmarkListReader {
  final Map<String, int?> _folders = <String, int?>{};
  final List<BrowserImportBookmark> _bookmarks = <BrowserImportBookmark>[];
  final Set<dom.Element> _lists = <dom.Element>{};
  int _invalidLinks = 0;
  int _count = 0;

  /// 读取整个书签文件：解析成「文件夹 + 书签 + 无效链接数」三部分。
  ///
  /// 关键校验：解析完后检查是否有 `dl` 没被访问到。
  /// 有说明文件的目录结构与预期不符（比如藏在描述标签里），
  /// 这时宁可整体拒绝导入，也不静默丢掉或压平——否则预览和用户的书签树对不上。
  BrowserBookmarkImportFile read(dom.Element root) {
    _readList(root, null);
    // 描述/其他标签里的列表不能悄悄丢弃或扁平化，否则预览与原书签树不一致。
    if (root
        .querySelectorAll('dl')
        .any((dom.Element list) => !_lists.contains(list))) {
      throw const FormatException('书签文件包含无法识别的目录结构，本次未导入');
    }
    return BrowserBookmarkImportFile._(_folders, _bookmarks, _invalidLinks);
  }

  /// 读取一层目录：逐个 `dt` 判断是书签还是子文件夹，递归下去。
  ///
  /// 为什么限制递归深度为一层：浏览器导出的书签 HTML 本身就是扁平的
  /// 「dt 里放 h3 + dl」结构，超过一层说明文件不是标准导出格式，猜下去只会出错。
  /// 同时限制总条数（10000），避免超大文件把解析卡死。
  void _readList(dom.Element list, String? folderName) {
    _lists.add(list);
    final List<dom.Element> children = list.children;
    for (int index = 0; index < children.length; index++) {
      final dom.Element row = children[index];
      // 只有 dt 才是条目；dd 是描述，不参与书签结构。
      if (row.localName != 'dt') continue;
      // 每个 dt 里找它自己的 a（书签）或 h3（文件夹标题）。
      final List<dom.Element> fields = row.children
          .where(
            (dom.Element child) =>
                child.localName == 'a' || child.localName == 'h3',
          )
          .toList(growable: false);
      if (fields.isEmpty) continue; // 描述用的分隔行并不代表一个书签。
      // 同时出现 a 和 h3 说明这一条结构有歧义，无法判断是书签还是文件夹，直接拒绝。
      if (fields.length != 1) {
        throw const FormatException('书签条目的标题或目录不明确，本次未导入');
      }
      // 计数上限：超过就整份拒绝，避免部分导入造成用户以为成功。
      if (++_count > 10000) {
        throw const FormatException('书签和文件夹合计超过 10000 条，请拆分文件后再导入');
      }
      final dom.Element field = fields.single;
      if (field.localName == 'a') {
        final String url = field.attributes['href']?.trim() ?? '';
        final Uri? parsed = _importUri(url);
        final String title = field.text.trim();
        if (parsed == null || title.length > 4096) {
          _invalidLinks++;
          continue;
        }
        _bookmarks.add(
          BrowserImportBookmark._(
            url: url,
            urlKey: _urlKey(parsed),
            title: title,
            folderName: folderName,
            createdAtMillis: _readAddedDate(field),
          ),
        );
        continue;
  }
  if (folderName != null) {
    // 本应用只支持一层文件夹；嵌套目录无法扁平对应，拒绝而不是丢掉层级信息。
    throw const FormatException('仅支持单层文件夹，请整理多层目录后重新导出书签');
  }
  final String name = field.text.trim();
  if (name.isEmpty || name.length > 256) {
    // 文件夹名要在应用内可显示且可建库，空名或超长名直接拒绝整批导入。
    throw const FormatException('文件夹名称须非空且不超过 256 个字符，本次未导入');
      }
      _folders.putIfAbsent(name, () => _readAddedDate(field));

      // 标准导出省略 </DT> 时 DL 在行内；显式关闭时 DL 是下一兄弟节点。
      final List<dom.Element> nested = row.children
          .where((dom.Element child) => child.localName == 'dl')
    .toList(growable: false);
  if (nested.length > 1) {
    // 同一文件夹挂多个书签列表含义不明，宁可不导入也不要随机合并。
    throw const FormatException('同一文件夹关联了多个书签列表，本次未导入');
      }
      if (nested.isNotEmpty) {
        _readList(nested.single, name);
      } else {
        int next = index + 1;
        while (next < children.length &&
            (children[next].localName == 'p' ||
                children[next].localName == 'dd')) {
          next++;
        }
        if (next < children.length && children[next].localName == 'dl') {
          _readList(children[next], name);
          index = next;
        }
      }
    }
  }
}
// #endregion

// #region 只新增的纯合并规则
/// 将同网址留给原收藏，文件内同网址以先出现的条目为准；文件夹仅按原有名称规则复用。
BrowserBookmarkImportPreview planBrowserBookmarkImport({
  required BrowserBookmarkImportFile file,
  required Iterable<String> existingUrls,
  required Set<String> existingFolderNames,
}) {
  final Set<String> seen = <String>{};
  for (final String url in existingUrls) {
    // 已有超长 URL 不能不参与查重；保留原记录不规范化或重建。
    final String trimmed = url.trim();
    final Uri? parsed = _absoluteHttp.hasMatch(trimmed)
        ? parseHttpAddress(trimmed)
        : null;
    if (parsed != null) seen.add(_urlKey(parsed));
  }
  final List<BrowserImportBookmark> added = <BrowserImportBookmark>[];
  for (final BrowserImportBookmark bookmark in file.bookmarks) {
    if (seen.add(bookmark.urlKey)) added.add(bookmark);
  }
  return BrowserBookmarkImportPreview._(
    file: file,
    bookmarksToAdd: added,
    foldersToAdd: file.folders.keys
        .where((String name) => !existingFolderNames.contains(name))
        .toList(growable: false),
    duplicates: file.bookmarks.length - added.length,
  );
}
// #endregion
