// ─────────────────────────────────────────────────────────────
// 文件：lib/features/ebook/ebook_epub_parser.dart
// 职责：单次解包 EPUB，按 spine 提取标准纯文本；按需旁路图文引用或旧章节用于迁移。
// 对外入口：ParsedEpub、parseEpubBytes()；输入字节，输出纯 Dart 值，可供 compute isolate 使用。
// 取舍：图文模式也不读图片字节/CSS；只记基础格式与本地图片引用，不执行脚本/联网/写文件。
//       includeRich=false 保持原纯文本路径；图文绝不改变既有章节顺序/title/body/canonical。
//       epubx 4.0 公共 openBook 强制目录成功且 readBook 还会读图片，故固定使用其
//       4.0 内部 Root/Package/Navigation/Content Reader；不反射、不修改缓存库。
//       旧章节标题/正文保留原 DFS + strip 字符串，增强正文按真实资源及片段去重。
// ─────────────────────────────────────────────────────────────

import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:epubx/epubx.dart' as epub;
// 公共入口无法绕过强制 TOC/图片读取；已读缓存并固定 4.0 Reader API，局部豁免内部导入。
// ignore: implementation_imports
import 'package:epubx/src/readers/content_reader.dart';
// ignore: implementation_imports
import 'package:epubx/src/readers/navigation_reader.dart';
// ignore: implementation_imports
import 'package:epubx/src/readers/package_reader.dart';
// ignore: implementation_imports
import 'package:epubx/src/readers/root_file_path_reader.dart';
import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html;
import 'package:path/path.dart' as p;
import 'package:xml/xml.dart' as xml;

import 'ebook_domain.dart';
import 'ebook_features.dart';
import 'ebook_rich_parser.dart';

// #region 公开解析入口
/// 可跨 isolate 传递的不可变纯文本快照，不带 DOM、ZIP 句柄或外部资源。
class ParsedEpub {
  /// 旧章节只在迁移请求时复制列表，普通导入不额外保留一套正文。
  ParsedEpub({
    required this.title,
    required List<EbookChapter> chapters,
    List<EbookChapter>? legacyChapters,
    Map<int, List<EbookRichBlock>>? richChapters,
  }) : chapters = List<EbookChapter>.unmodifiable(chapters),
       legacyChapters = legacyChapters == null
           ? null
           : List<EbookChapter>.unmodifiable(legacyChapters),
       richChapters = richChapters == null
           ? null
           : Map<int, List<EbookRichBlock>>.unmodifiable(
               richChapters.map(
                 (int index, List<EbookRichBlock> blocks) =>
                     MapEntry<int, List<EbookRichBlock>>(
                       index,
                       List<EbookRichBlock>.unmodifiable(blocks),
                     ),
               ),
             );

  /// EPUB 元数据书名；空值交给仓库用用户文件名兜底。
  final String title;

  /// 按实际阅读顺序提取的章节；没有可读正文时入口抛错而不伪造成功。
  final List<EbookChapter> chapters;

  /// 与旧仓库字符串语义一致的章节序列，仅 includeLegacy 为真时提供。
  final List<EbookChapter>? legacyChapters;

  /// 图文旁路快照，文字块严格覆盖同章 canonical；未请求图文时为空，不读图片。
  final Map<int, List<EbookRichBlock>>? richChapters;
}

/// 单次解包纯文本 EPUB；损坏容器/资源/空正文抛 FormatException 供用户查看原因。
/// 缺失或不合法 spine 使用实际 HTML 资源顺序；图文只增旁路块，不重拆已有正文书章节。
Future<ParsedEpub> parseEpubBytes(
  Uint8List bytes, {
  bool includeLegacy = false,
  bool includeRich = false,
}) async {
try {
  final Archive archive = ZipDecoder().decodeBytes(bytes);
  final String? root = await RootFilePathReader.getRootFilePath(archive);
  // OPF 路径缺失就没有章节清单可依，整本无法解析，直接拒绝。
  if (root == null || root.trim().isEmpty) {
      throw const FormatException('EPUB 未声明内容包位置');
    }
    final String rootPath = _packagePath('', root)!;
    final String directory = p.posix.dirname(rootPath);
    final Map<String, ArchiveFile> files = <String, ArchiveFile>{};
    for (final ArchiveFile file in archive.files) {
      // ZIP 条目名是原始路径，不是 URI；不能再次解码百分号或把文件名 # 当片段。
      final String? path = _archivePath(file.name);
      if (path != null && file.isFile) files[path] = file;
    }
    final ArchiveFile? packageFile = files[rootPath];
    if (packageFile == null) throw const FormatException('EPUB 内容包文件不存在');
    // OPF 是带命名空间的 XML，不能用 HTML 的纠错规则冒充包结构验证。
    final xml.XmlDocument opf = xml.XmlDocument.parse(_readUtf8(packageFile));
    final xml.XmlElement packageNode = opf.rootElement;
    if (packageNode.name.local != 'package' ||
        packageNode.namespaceUri != _opfNamespace) {
      throw const FormatException('EPUB 内容包命名空间或根节点无效');
    }
    epub.EpubPackage package;
    try {
      package = await PackageReader.readPackage(archive, root);
    } catch (_) {
      // 只放宽无关 guide 和 spine；版本、metadata、manifest 仍严格解析并可报错。
      package = _minimalPackage(packageNode);
    }
    // epubx 4.0 readSpine 的 IsLinear 对 yes/no 有反向实现，按 XML 原属性修正。
    // 老目录解析不依赖此字段，因此不影响有效旧书的章节字符串和顺序。
    package.Spine = _readSpine(packageNode);
    final epub.EpubSchema schema = epub.EpubSchema()
      ..Package = package
      ..ContentDirectoryPath = directory == '.' ? '' : directory;
    try {
      schema.Navigation = await NavigationReader.readNavigation(
        archive,
        schema.ContentDirectoryPath!,
        package,
      );
    } catch (_) {
      // TOC 是导航而不是正文顺序的权威；失效目录不得让有效 spine 正文丢失。
      schema.Navigation = null;
    }
    final epub.EpubBookRef book = epub.EpubBookRef(archive)..Schema = schema;
    book.Content = ContentReader.parseContentMap(book);
    final Map<String, _Resource> resources = <String, _Resource>{};
    final Map<String, _Resource> byHref = <String, _Resource>{};
    // 旧全文 fallback 必须保留原 Html.values 顺序及路径别名重复，不能用增强去重顺序。
    final List<_Resource> legacyResourceOrder = <_Resource>[];
    // 建立「包内路径 → 资源」映射，同时记下按 href 反查的别名：
    // 同一个资源可能通过原始 href 与解析后的文件名两种方式被引用。
    for (final entry in book.Content!.Html!.entries) {
      final String? path = _packagePath(directory, entry.key);
      if (path == null) throw FormatException('EPUB HTML 路径无效：${entry.key}');
      final _Resource resource = resources.putIfAbsent(
        path,
        () => _Resource(path, files[path]),
      );
      byHref[entry.key] = resource;
      byHref[entry.value.FileName ?? entry.key] = resource;
      // 旧全文模式还要额外保存一份「按原顺序」的列表，供旧读取路径使用。
      if (includeLegacy) legacyResourceOrder.add(resource);
    }
    if (resources.isEmpty) throw const FormatException('EPUB 未包含可读 HTML 资源');
    final List<_NavItem> navigation = _enhancedNavigation(
      package,
      resources,
      files,
      directory,
      _navigationItems(schema, directory),
    );
    final List<_Resource> ordered = _readingOrder(
      package,
      resources,
      directory,
    );
    final List<EbookChapter> chapters = <EbookChapter>[];
    final Map<int, List<EbookRichBlock>>? richChapters = includeRich
        ? <int, List<EbookRichBlock>>{}
        : null;
    // 无正文的图片资源（封面/插页）先攒着，等下一章正文出现时并进去，
    // 避免为了几张图凭空多出章节、改变已保存的 chapterIndex。
    final List<EbookRichBlock> deferredImages = <EbookRichBlock>[];
    String? imageOnlySource;
    // 按阅读顺序逐份 HTML 抽章节；每份可能抽出一章，也可能抽出多章。
    for (final _Resource resource in ordered) {
      final int firstChapter = chapters.length;
      final EbookRichSource? rich = includeRich
          ? EbookRichSource(
              htmlPath: resource.path,
              imageExists: (String path) => files.containsKey(path),
            )
          : null;
      final List<EbookChapter> extracted = _extractChapters(
        resource,
        navigation,
        firstChapter,
        rich: rich,
        richChapters: richChapters,
      );
      if (extracted.isEmpty && rich != null) {
        // 这份 HTML 没有正文但有图：先暂存，等下一个真正有正文的章节。
        final List<EbookRichBlock> images = rich.imageBlocks();
        if (images.isNotEmpty) imageOnlySource ??= resource.path;
        deferredImages.addAll(images);
      } else if (extracted.isNotEmpty &&
          deferredImages.isNotEmpty &&
          richChapters != null) {
        // 无正文封面/插图资源并入下一既有章，不在正文书中插章改变保存的 chapterIndex。
        richChapters[firstChapter] = <EbookRichBlock>[
          ...deferredImages,
          ...richChapters[firstChapter]!,
        ];
        deferredImages.clear();
      }
      chapters.addAll(extracted);
    }
    if (chapters.isEmpty && includeRich && deferredImages.isNotEmpty) {
      // 只有旧版本无法阅读的纯图片书才新建一章；普通正文书仍沿用原章节序列。
      final List<String>? names = package.Metadata?.Titles;
      final String name = names == null || names.isEmpty
          ? ''
          : names.first.trim();
      final EbookChapter chapter = EbookChapter(
        title: name.isEmpty ? '图片' : name,
        body: '',
        sourceId: imageOnlySource == null
            ? null
            : _sourceId(imageOnlySource, null),
      );
      chapters.add(chapter);
      richChapters![0] = <EbookRichBlock>[
        EbookRichBlock(
          kind: EbookRichBlockKind.text,
          startOffset: 0,
          endOffset: chapter.title.length,
          text: chapter.title,
        ),
        ...deferredImages.map(
          (EbookRichBlock image) => EbookRichBlock(
            kind: EbookRichBlockKind.image,
            startOffset: chapter.title.length,
            endOffset: chapter.title.length,
            imagePath: image.imagePath,
            imageAlt: image.imageAlt,
          ),
        ),
      ];
      deferredImages.clear();
    }
    if (chapters.isEmpty) throw const FormatException('EPUB 未解析出正文，可能仅含图片或目录');
    if (richChapters != null && deferredImages.isNotEmpty) {
      // 书尾纯图片资源并入最后既有章末尾，所有图片仍是零字符引用。
      final int last = chapters.length - 1;
      final int end = chapterFullText(chapters.last).length;
      richChapters[last] = <EbookRichBlock>[
        ...richChapters[last]!,
        ...deferredImages.map(
          (EbookRichBlock image) => EbookRichBlock(
            kind: EbookRichBlockKind.image,
            startOffset: end,
            endOffset: end,
            imagePath: image.imagePath,
            imageAlt: image.imageAlt,
          ),
        ),
      ];
    }
    if (richChapters != null) {
      // 构建后核对图文与标准原文协议，不能让格式旁路静默污染批注或续读位置。
      for (int i = 0; i < chapters.length; i++) {
        final String joined = richChapters[i]!
            .where((EbookRichBlock block) => !block.isImage)
            .map((EbookRichBlock block) => block.text)
    .join();
  if (joined != chapterFullText(chapters[i])) {
    // 图文块拼回的正文必须与章节原文一致，否则选字/批注的字符位置会错位。
    throw StateError('EPUB 图文块与标准章节原文不一致');
        }
      }
    }
    final List<EbookChapter>? legacy = includeLegacy
        ? await _legacyChapters(
            book,
            resources,
            byHref,
            legacyResourceOrder,
            directory,
          )
        : null;
    final List<String>? titles = package.Metadata?.Titles;
    return ParsedEpub(
      title: titles == null || titles.isEmpty ? '' : titles.first.trim(),
      chapters: chapters,
      legacyChapters: legacy,
      richChapters: richChapters,
    );
  } on FormatException {
    rethrow;
  } catch (error) {
    // 保留具体解析原因给仓库/UI，不把坏书包装成一章占位文字。
    throw FormatException('EPUB 解析失败：$error');
  }
}
// #endregion

// #region 包结构与阅读顺序
const String _opfNamespace = 'http://www.idpf.org/2007/opf';

// 只在原 Reader 失败时接管最小结构；保留标准 XML 和原 metadata/manifest 解析。
epub.EpubPackage _minimalPackage(xml.XmlElement node) {
  final String? version = node.getAttribute('version');
  if (version != '2.0' && version != '3.0') {
    throw FormatException('不支持的 EPUB 版本：$version');
  }
  final List<xml.XmlElement> metadata = node
      .findElements('metadata', namespace: _opfNamespace)
      .toList();
  final List<xml.XmlElement> manifest = node
      .findElements('manifest', namespace: _opfNamespace)
    .toList();
  if (metadata.isEmpty || manifest.isEmpty) {
    // 元数据与清单是 EPUB 内容包的基本结构，缺任一项后续无法定位章节与资源。
    throw const FormatException('EPUB 内容包缺少 metadata 或 manifest');
  }
  final epub.EpubPackage result = epub.EpubPackage()
    ..Version = version == '2.0'
        ? epub.EpubVersion.Epub2
        : epub.EpubVersion.Epub3;
  result.Metadata = PackageReader.readMetadata(metadata.first, result.Version);
  result.Manifest = PackageReader.readManifest(manifest.first);
  return result;
}

// 缺 spine/缺 idref 的条目不伪造顺序；剩余缺引用由阅读顺序函数统一降级。
epub.EpubSpine _readSpine(xml.XmlElement packageNode) {
  final epub.EpubSpine result = epub.EpubSpine()
    ..Items = <epub.EpubSpineItemRef>[];
  final List<xml.XmlElement> nodes = packageNode
      .findElements('spine', namespace: _opfNamespace)
      .toList();
  if (nodes.isEmpty) return result;
  final xml.XmlElement node = nodes.first;
  result.TableOfContents = node.getAttribute('toc');
  result.ltr = node.getAttribute('page-progression-direction') != 'rtl';
  for (final xml.XmlElement child in node.findElements(
    'itemref',
    namespace: _opfNamespace,
  )) {
    result.Items!.add(
      epub.EpubSpineItemRef()
        ..IdRef = child.getAttribute('idref')
        ..IsLinear = child.getAttribute('linear')?.toLowerCase() != 'no',
    );
  }
  return result;
}

// spine 是主阅读顺序，目录父子只是同一资源中的导航片段，不能重复整份 HTML。
List<_Resource> _readingOrder(
  epub.EpubPackage package,
  Map<String, _Resource> resources,
  String directory,
) {
  final Map<String, epub.EpubManifestItem> manifest =
      <String, epub.EpubManifestItem>{};
  final Set<String> navigationPaths = <String>{};
  for (final epub.EpubManifestItem item
      in package.Manifest?.Items ?? const <epub.EpubManifestItem>[]) {
    if (item.Id != null) manifest[item.Id!] = item;
    if ((item.Properties ?? '').split(RegExp(r'\s+')).contains('nav')) {
      final String? path = _packagePath(directory, item.Href ?? '');
      if (path != null) navigationPaths.add(path);
    }
  }
  final List<_Resource> order = <_Resource>[];
  final Set<String> seen = <String>{};
  bool invalid = false;
  for (final epub.EpubSpineItemRef reference
      in package.Spine?.Items ?? const <epub.EpubSpineItemRef>[]) {
    if (reference.IsLinear == false) continue;
    epub.EpubManifestItem? item = manifest[reference.IdRef];
    if (item == null) {
      invalid = true;
      continue;
    }
    final Set<String> fallbackIds = <String>{};
    while (item != null) {
      final String? path = _packagePath(directory, item.Href ?? '');
      final _Resource? resource = resources[path];
      if (resource != null) {
        if (!navigationPaths.contains(path) && seen.add(resource.path)) {
          order.add(resource);
        }
        break;
      }
      // 非 HTML 的主资源只沿标准 fallback 寻找文字；不读取图片，更不无限循环。
      final String? fallback = item.Fallback;
      if (fallback == null || !fallbackIds.add(fallback)) break;
      item = manifest[fallback];
    }
  }
  if (!invalid && order.isNotEmpty) return order;
  // 坏 spine 不保留半截顺序导致正文漏章；以实际 HTML 的 manifest 插入顺序兜底。
  return resources.values
      .where((_Resource resource) => !navigationPaths.contains(resource.path))
      .toList();
}

// 包内路径保留大小写，解码 URI 并消解点段；任何远程/越界路径都不会请求或打开。
String? _packagePath(String directory, String href) {
  final String raw = href
      .split('#')
      .first
      .split('?')
      .first
      .replaceAll('\\', '/');
  if (raw.isEmpty) return null;
  final Uri? uri = Uri.tryParse(raw);
  if (uri == null || uri.hasScheme || uri.hasAuthority || raw.startsWith('/')) {
    // 包内 href 只允许相对路径；绝对 URL 或根路径会指向包外资源，不能解析。
    return null;
  }
  String decoded;
  try {
    // href 里的百分号编码可能损坏，解不出来就当这个资源不存在。
    decoded = Uri.decodeComponent(raw);
  } on FormatException {
    return null;
  }
  final String path = p.posix.normalize(p.posix.join(directory, decoded));
  if (path == '.' ||
      path == '..' ||
      path.startsWith('../') ||
      p.posix.isAbsolute(path)) {
    return null;
  }
  return path;
}

// ZIP 原始路径只消解点段；解码是 manifest href 的职责，避免同名资源错配。
String? _archivePath(String name) {
  final String raw = name.replaceAll('\\', '/');
  final String path = p.posix.normalize(raw);
  if (raw.isEmpty ||
      p.posix.isAbsolute(path) ||
      path == '.' ||
      path == '..' ||
      path.startsWith('../')) {
    return null;
  }
  return path;
}

String _sourceId(String path, String? anchor) {
  // 编码路径中的分隔符，书内真实文件名含 # 时也能与导航片段可靠区分。
  final String source = path
      .replaceAll('%', '%25')
      .replaceAll('#', '%23')
      .replaceAll('?', '%3F');
  if (anchor == null || anchor.isEmpty) return source;
  try {
    return '$source#${Uri.decodeComponent(anchor)}';
  } on FormatException {
    return '$source#$anchor';
  }
}

String _readUtf8(ArchiveFile file) => utf8.decode(file.content as List<int>);

// 每份 HTML 只解码一次；legacy 和增强分支共享原字符串，不解图片与 CSS。
class _Resource {
  _Resource(this.path, this.file);
  final String path;
  final ArchiveFile? file;
  String? _content;

  String get content {
    final ArchiveFile? entry = file;
    if (entry == null) throw FormatException('EPUB 正文资源不存在：$path');
    return _content ??= _readUtf8(entry);
  }
}
// #endregion

// #region DOM 正文与片段
class _NavItem {
  /// 构造：path 是目标文件路径，anchor 是片段名（可空），title 是目录标题。
  const _NavItem(this.path, this.anchor, this.title);

  /// 目标文件在书籍包内的路径。
  final String path;

  /// 片段名（# 后面的部分）；没有则为空。
  final String? anchor;

  /// 目录标题，用作章节名或片段切分的依据。
  final String title;
}

// 保留目录标题用于命名和片段切分，不让目录层级决定整书正文顺序。
List<_NavItem> _navigationItems(epub.EpubSchema schema, String directory) {
  final List<_NavItem> items = <_NavItem>[];

  /// 递归遍历导航点；每一层都先处理自己再进子项，保持目录顺序。
  ///
  /// 目录层级只决定**标题与切分**，不影响整书正文的阅读顺序，
  /// 所以这里只收集条目，不构造嵌套结构。
  void walk(List<epub.EpubNavigationPoint> points) {
    for (final epub.EpubNavigationPoint point in points) {
      final String? source = point.Content?.Source;
      if (source != null) {
        final String? path = _packagePath(directory, source);
        if (path != null) {
          final int hash = source.indexOf('#');
          final String? anchor = hash < 0 ? null : source.substring(hash + 1);
          final String title = point.NavigationLabels?.isNotEmpty == true
              ? (point.NavigationLabels!.first.Text ?? '').trim()
              : '';
          items.add(_NavItem(path, anchor, title));
        }
      }
      walk(point.ChildNavigationPoints ?? const <epub.EpubNavigationPoint>[]);
    }
  }

  walk(schema.Navigation?.NavMap?.Points ?? const <epub.EpubNavigationPoint>[]);
  return items;
}

// 新解析按真实导航文件所在目录解相对 URI，补足 epubx 4.0 的 nav 属性多值/嵌套路径限制。
// 旧分支仍只用原 Reader 结果，不能让这项增强改变旧目录文字与章节编号。
List<_NavItem> _enhancedNavigation(
  epub.EpubPackage package,
  Map<String, _Resource> resources,
  Map<String, ArchiveFile> files,
  String directory,
  List<_NavItem> original,
) {
  final List<epub.EpubManifestItem> manifest =
      package.Manifest?.Items ?? const <epub.EpubManifestItem>[];
  final List<_NavItem> enhanced = <_NavItem>[];
  for (final epub.EpubManifestItem item in manifest) {
    if (!(item.Properties ?? '').split(RegExp(r'\s+')).contains('nav')) {
      continue;
    }
    final String? path = _packagePath(directory, item.Href ?? '');
    final _Resource? resource = resources[path];
    if (resource == null || resource.file == null) continue;
    dom.Document document;
    try {
      document = html.parse(resource.content);
    } catch (_) {
      // 缺损导航不能覆盖主 spine 的有效正文；真正正文解码仍保持严格错误。
      continue;
    }
    final List<dom.Element> navs = document.querySelectorAll('nav');
    dom.Element? selected;
    for (final dom.Element nav in navs) {
      final String kind =
          nav.attributes['epub:type'] ?? nav.attributes['type'] ?? '';
      if (kind.split(RegExp(r'\s+')).contains('toc') ||
          nav.attributes['role'] == 'doc-toc') {
        selected = nav;
        break;
      }
    }
    selected ??= navs.isEmpty ? null : navs.first;
    if (selected == null) continue;
    final String navDirectory = p.posix.dirname(resource.path);
    for (final dom.Element link in selected.querySelectorAll('a[href]')) {
      final String href = link.attributes['href']!;
      final String? target = _packagePath(navDirectory, href);
      if (target == null || !resources.containsKey(target)) continue;
      final _BodyText label = _BodyText()..visit(link);
      final int hash = href.indexOf('#');
      enhanced.add(
        _NavItem(
          target,
          hash < 0 ? null : href.substring(hash + 1),
          label.text.replaceAll('\n', ' '),
        ),
      );
    }
  }
  if (enhanced.isNotEmpty) return enhanced;
  // NCX 也按自身目录解析来源；只读 XML 文字，不遍历任何非正文资源。
  epub.EpubManifestItem? ncx;
  // 先按 spine 里声明的 toc id 找，找不到再退回按媒体类型找唯一的 NCX。
  for (final epub.EpubManifestItem item in manifest) {
    if (item.Id == package.Spine?.TableOfContents && item.Id != null) {
      ncx = item;
      break;
    }
    if (ncx == null && item.MediaType == 'application/x-dtbncx+xml') ncx = item;
  }
  final String? ncxPath = ncx == null
      ? null
      : _packagePath(directory, ncx.Href ?? '');
  final ArchiveFile? ncxFile = files[ncxPath];
  if (ncxFile != null) {
    try {
      const String namespace = 'http://www.daisy.org/z3986/2005/ncx/';
      final xml.XmlDocument document = xml.XmlDocument.parse(
        _readUtf8(ncxFile),
      );
      final String ncxDirectory = p.posix.dirname(ncxPath!);
      // 遍历 navPoint：每个点读 content/src 与 navLabel 文字，
      // 解析相对路径并按 # 拆出锚点。
      for (final xml.XmlElement point in document.findAllElements(
        'navPoint',
        namespace: namespace,
      )) {
        final List<xml.XmlElement> content = point
            .findElements('content', namespace: namespace)
            .toList();
        // 没有 content 就没有目标文件，跳过这一条。
        if (content.isEmpty) continue;
        final String? href = content.first.getAttribute('src');
        if (href == null) continue;
        final String? target = _packagePath(ncxDirectory, href);
        // 目标不在资源表里说明它指向非正文文件，跳过而不是留一个坏链接。
        if (target == null || !resources.containsKey(target)) continue;
        final List<xml.XmlElement> labels = point
            .findElements('navLabel', namespace: namespace)
            .toList();
        final String title = labels.isEmpty
            ? ''
            : labels.first.innerText.trim();
        final int hash = href.indexOf('#');
        enhanced.add(
          _NavItem(target, hash < 0 ? null : href.substring(hash + 1), title),
        );
      }
    } catch (_) {
      // 导航 XML 失效只退回原目录/章节标题；正文错误仍由主解析入口向用户报告。
    }
  }
  // 一条都没解析出来就退回原目录结果，不让目录增强把可用目录清空。
  return enhanced.isEmpty ? original : enhanced;
}

// anchor 对应当前纯文本偏移，目录重叠片段只保留一处，内容严格连续且不重放父节点。
List<EbookChapter> _extractChapters(
  _Resource resource,
  List<_NavItem> navigation,
  int chapterCount, {
  EbookRichSource? rich,
  Map<int, List<EbookRichBlock>>? richChapters,
}) {
  final dom.Document document = html.parse(resource.content);
  final dom.Element? root = document.body;
  // 没有 body 就没有正文可读，返回空列表由上层跳过这份资源。
  if (root == null) return <EbookChapter>[];
  final _BodyText body = _BodyText(rich: rich)..visit(root);
  final String text = body.text;
  // 抽完发现正文是空的（例如纯图片页），同样返回空。
  if (text.isEmpty) return <EbookChapter>[];
  // 只取「指向这份 HTML 的目录条目」，别文件的目录项跟这份内容无关。
  final List<_NavItem> items = navigation
      .where((_NavItem item) => item.path == resource.path)
      .toList();
  final String heading = body.firstHeading ?? '';
  final String headTitle =
      document.head?.querySelector('title')?.text.trim() ?? '';
  final String defaultTitle = items.isNotEmpty && items.first.title.isNotEmpty
      ? items.first.title
      : heading.isNotEmpty
      ? heading
      : headTitle.isNotEmpty
      ? headTitle
      : '第 ${chapterCount + 1} 章';
  // 把目录里的锚点解析成正文偏移；相同偏移只保留第一条，避免重复切分。
  final Map<int, _NavItem> boundaries = <int, _NavItem>{};
  for (final _NavItem item in items) {
    if (item.anchor == null || item.anchor!.isEmpty) continue;
    final String decoded = _sourceId('', item.anchor).substring(1);
    final int? at = body.anchors[decoded];
    // 锚点找不到对应偏移、或落在正文末尾（空片段）时都不作为边界。
    if (at != null && at < text.length) boundaries.putIfAbsent(at, () => item);
  }
  // 切分点：0、所有锚点偏移、以及正文长度（作为最后一段的结束）。
  final List<int> starts = <int>{0, ...boundaries.keys}.toList()..sort();
  starts.add(text.length);
  final List<EbookChapter> result = <EbookChapter>[];
  // 每个切分区间生成一章；同时记下裁剪前后的偏移，供格式投影使用。
  final List<({int rawStart, int bodyStart})> richRanges =
      <({int rawStart, int bodyStart})>[];
  for (int i = 0; i < starts.length - 1; i++) {
    final String raw = text.substring(starts[i], starts[i + 1]);
    final String slice = raw.trim();
    // 去掉首尾空白后为空说明这段只有空白，不成章。
    if (slice.isEmpty) continue;
    final _NavItem? item = boundaries[starts[i]];
    if (rich != null) {
      // 只记旧 trim 的位移用于格式投影，绝不换一个字符串或另拆章节。
      // bodyStart 对应 trimLeft 之后的位置，右侧空白则不影响起点。
      richRanges.add((
        rawStart: starts[i],
        bodyStart: starts[i] + raw.length - raw.trimLeft().length,
      ));
    }
    result.add(
      EbookChapter(
        title: item?.title.isNotEmpty == true ? item!.title : defaultTitle,
        body: slice,
        sourceId: _sourceId(resource.path, item?.anchor),
      ),
    );
  }
  if (rich != null && richChapters != null) {
    for (int i = 0; i < result.length; i++) {
      richChapters[chapterCount + i] = rich.chapterBlocks(
        result[i],
        bodyStart: richRanges[i].bodyStart,
        imageStart: i == 0 ? 0 : richRanges[i].rawStart,
        imageEnd: i + 1 < result.length
            ? richRanges[i + 1].rawStart
            : text.length,
        last: i == result.length - 1,
      );
    }
  }
  return result;
}

// 不正文的可执行/样式/外部与交互节点直接忽略；不根据整套 CSS 猜测页面布局。
// 被排除的标签：脚本、样式、文档头、模板与表单控件（不是正文）。
// img/svg/canvas 也在这里——它们在图片通路里单独解析，不参与文字抽取。
// rt/rp 是注音用的，抽出来会把假名混进正文。
const Set<String> _excludedTags = <String>{
  'script',
  'style',
  'head',
  'template',
  'noscript',
  'nav',
  'iframe',
  'object',
  'embed',
  'img',
  'svg',
  'canvas',
  'audio',
  'video',
  'source',
  'form',
  'input',
  'button',
  'select',
  'textarea',
  'rt',
  'rp',
};
// 这些标签在被忽略的集合之外另有含义：它们会在文字前后插入段落分隔，
// 所以即使不在上面的黑名单里，也要单独当作「块级」处理。
const Set<String> _paragraphTags = <String>{
  'p',
  'div',
  'section',
  'article',
  'blockquote',
  'pre',
  'li',
  'ul',
  'ol',
  'h1',
  'h2',
  'h3',
  'h4',
  'h5',
  'h6',
  'header',
  'footer',
  'aside',
  'figure',
  'figcaption',
  'dl',
  'dt',
  'dd',
  'table',
  'tr',
  'hr',
};
// 一个「词」= 连续的非空白 UTF-16 单元（unicode 模式保证不会把代理对切开）。
final RegExp _wordRe = RegExp(r'\S+', unicode: true);
// 行内样式里声明 display:none 或 visibility:hidden 的节点，其文字不可见。
// 只认这两种显式写法，不推断 CSS 选择器或继承来的隐藏规则。
final RegExp _hiddenInlineRe = RegExp(
  r'(?:^|;)\s*(?:display\s*:\s*none|visibility\s*:\s*hidden)\s*(?:!important\s*)?(?:;|$)',
  caseSensitive: false,
);

// 逐节点收集正文，段落和 br 分隔独立于 HTML 源码缩进；实体由 DOM 正常解码。
class _BodyText {
  _BodyText({this.rich});
  // 可选旁路不参与原文分隔策略；后台语音不请求图文时也不收集格式/图片。
  final EbookRichSource? rich;
  final StringBuffer _buffer = StringBuffer();
  final Map<String, int> anchors = <String, int>{};
  String? firstHeading;
  int _pendingBreak = 0;
  int _trailingBreaks = 0;
  bool _pendingSpace = false;

  String get text => _buffer.toString().trimRight();

  /// 把之前累积的「待处理分隔」真正写进输出。
  ///
  /// 两种分隔互斥且有优先顺序：换行优先于空格；
  /// 换行只补到 `_pendingBreak` 指定的数量，避免相邻空容器叠出多组空行。
  /// 调用后清空两个待处理标记。
  void _separator() {
    if (_buffer.isNotEmpty) {
      if (_pendingBreak > _trailingBreaks) {
        // 相邻空容器/锚点不叠出多组空段落，但显式 br 仍能保留一行分隔。
        _buffer.write('\n' * (_pendingBreak - _trailingBreaks));
        _trailingBreaks = _pendingBreak;
      } else if (_pendingSpace && _trailingBreaks == 0) {
        _buffer.write(' ');
      }
    }
    _pendingBreak = 0;
    _pendingSpace = false;
  }

  /// 请求一个换行分隔（数量取历史最大值，不叠加）。
  void _break(int count) {
    if (count > _pendingBreak) _pendingBreak = count;
    _pendingSpace = false;
  }

  /// 把一段文字里的所有「词」写进输出，并记录每个词的字符范围。
  ///
  /// 只认词（非空白串）而不是整段：
  /// - 词与词之间的空白按待处理空格/换行规则统一决定；
  /// - 每个词单独记一次格式范围，粗斜体才不会被空白吞掉。
  void _append(String value, {bool bold = false, bool italic = false}) {
    int end = 0;
    for (final RegExpMatch word in _wordRe.allMatches(value)) {
      // 两个词之间隔着空白，并且当前没有待处理换行 → 记一个待处理空格。
      if (word.start > end && _pendingBreak == 0) _pendingSpace = true;
      _separator();
      final int start = _buffer.length;
      _buffer.write(word.group(0));
      // 只有图文通路需要记录格式范围；纯文本阅读不收集。
      rich?.recordText(start, _buffer.length, bold: bold, italic: italic);
      // 写入了非空白内容，之前的行尾换行计数清零。
      _trailingBreaks = 0;
      end = word.end;
    }
    // 结尾若有空白，同样记为待处理空格（除非已经有一个待处理的换行）。
    if (end < value.length && _pendingBreak == 0) _pendingSpace = true;
  }

  /// 递归访问 DOM 节点，把可见文字按阅读顺序写进输出。
  ///
  /// 规则：文本节点按 pre 与否分别处理；元素节点先判隐藏、再判排除标签，
  /// 然后按块级/行内区别对待，最后递归子节点。
  /// 粗斜体沿递归向下传递（父级已粗则子级默认继承）。
  void visit(
    dom.Node node, {
    bool pre = false,
    bool bold = false,
    bool italic = false,
  }) {
    if (node is dom.Text) {
      // pre 保留原始换行：按行切成多段，行间插一个换行分隔。
      if (pre) {
        final List<String> lines = node.data
            .replaceAll('\r\n', '\n')
            .split('\n');
        for (int i = 0; i < lines.length; i++) {
          if (i > 0) _break(1);
          _append(lines[i], bold: bold, italic: italic);
        }
      } else {
        // 普通文本节点交给 _append 统一处理空白与分词。
        _append(node.data, bold: bold, italic: italic);
      }
      return;
    }
    // 注释、文档类型等非元素节点不参与正文抽取。
    if (node is! dom.Element) return;
    final String tag = node.localName ?? '';
    // 三种隐藏标记都跳过：hidden 属性、aria-hidden="true"、行内样式里显式隐藏。
    if (node.attributes.containsKey('hidden') ||
        node.attributes['aria-hidden']?.toLowerCase() == 'true' ||
        _hiddenInlineRe.hasMatch(node.attributes['style'] ?? '')) {
      return;
    }
    // 排除标签：样式/脚本/表单等不是正文，图片只旁路记录位置。
    if (_excludedTags.contains(tag)) {
      // 图片仍按旧规则不占正文；图文旁路记录字符位置，SVG 与内嵌矢量图由 recordImage 统一处理。
      if (tag == 'img' || tag == 'svg') rich?.recordImage(node, _buffer.length);
      return;
    }
    // 计算本节点的粗斜体标记；图文通路未启用时沿用继承值。
    final ({bool bold, bool italic}) flags =
        rich?.styleFor(node, bold: bold, italic: italic) ??
        (bold: bold, italic: italic);
    final bool paragraph = _paragraphTags.contains(tag);
    // 块级元素前后各留一个换行（_break(2) 表示最多两个换行）。
    if (paragraph) _break(2);
    final String? id =
        node.attributes['id'] ?? (tag == 'a' ? node.attributes['name'] : null);
    if (id != null && id.isNotEmpty) {
      // 标记前先落实段落分隔，偏移才指向目标正文而不是前章尾部空白。
      _separator();
      anchors.putIfAbsent(id, () => _buffer.length);
    }
    if (tag == 'br') {
      // 连续 br 至多保留一个空行，不把 HTML 源码缩进误当排版行。
      _break((_pendingBreak + 1).clamp(1, 2));
      return;
    }
    if (tag == 'td' || tag == 'th') _pendingSpace = true;
    if (firstHeading == null && RegExp(r'^h[1-6]$').hasMatch(tag)) {
      final _BodyText label = _BodyText();
      for (final dom.Node child in node.nodes) {
        label.visit(child);
      }
      if (label.text.isNotEmpty) {
        firstHeading = label.text.replaceAll('\n', ' ');
      }
    }
    for (final dom.Node child in node.nodes) {
      visit(
        child,
        pre: pre || tag == 'pre',
        bold: flags.bold,
        italic: flags.italic,
      );
    }
    if (paragraph) _break(2);
  }
}
// #endregion

// #region 旧章节精确字符串兼容
// 有效旧书仍用 epubx 原目录引用 DFS，复用同份原 HTML，绝不让增强 DOM 改写旧文字。
Future<List<EbookChapter>> _legacyChapters(
  epub.EpubBookRef book,
  Map<String, _Resource> resources,
  Map<String, _Resource> byHref,
  List<_Resource> legacyResourceOrder,
  String directory,
) async {
  List<epub.EpubChapterRef> roots;
  try {
    roots = await book.getChapters();
  } catch (_) {
    // 旧版本本来拒绝的目录不承诺旧定位；增强解析可继续使用全文 fallback。
    roots = <epub.EpubChapterRef>[];
  }
  final List<EbookChapter> output = <EbookChapter>[];
  /// 递归处理 EPUB 的章节引用列表，按顺序把每章正文交给提取器。
  ///
  /// 同样只收集顺序不构造嵌套：整书正文按引用顺序排列，
  /// 目录里的层级关系由导航项单独记录。
  void walk(List<epub.EpubChapterRef> chapters) {
    for (final epub.EpubChapterRef chapter in chapters) {
      final String? href = chapter.ContentFileName;
      final String? path = href == null ? null : _packagePath(directory, href);
      final _Resource? resource = byHref[href] ?? resources[path];
      final String text = _stripLegacyHtml(resource?.content ?? '');
      if (text.isNotEmpty) {
        final String title = (chapter.Title ?? '').trim();
        output.add(
          EbookChapter(
            title: title.isEmpty ? '未命名章节' : title,
            body: text,
            sourceId: path == null ? null : _sourceId(path, chapter.Anchor),
          ),
        );
      }
      walk(chapter.SubChapters ?? const <epub.EpubChapterRef>[]);
    }
  }

  walk(roots);
  if (output.isNotEmpty) return output;
  // 与旧 Repo 无目录/无正文分支完全相同：各份 strip 后 writeln，保留末尾换行。
  final StringBuffer all = StringBuffer();
  for (final _Resource resource in legacyResourceOrder) {
    final String text = _stripLegacyHtml(resource.content);
    if (text.isNotEmpty) all.writeln(text);
  }
  return <EbookChapter>[
    EbookChapter(title: '全文', body: all.isEmpty ? '（未解析出正文）' : all.toString()),
  ];
}

// 旧剥标签算法一字不变，包括脚本/样式和未解码实体，避免旧页号转原文漂移。
String _stripLegacyHtml(String html) {
  final String noTags = html.replaceAll(RegExp(r'<[^>]*>'), ' ');
  return noTags
      .replaceAll(RegExp(r'[ \t]+'), ' ')
      .replaceAll(RegExp(r'\n{3,}'), '\n\n')
      .trim();
}
// #endregion
