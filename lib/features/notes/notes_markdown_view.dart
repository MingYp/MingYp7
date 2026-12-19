// ─────────────────────────────────────────────────────────────
// 职责：统一笔记 Markdown 图片渲染，限制私有所有权、按挂载读取并给出可见失败态。
// 对外入口：NotesMarkdownView；新建仅能读取当前图片会话，回收站仍为只读。
// 取舍：AST 构建只创建图片子控件，真正挂载才读本地字节；不根级缓存全篇原图。
//       私有图按视口物理宽/像素预算降采样，永久原字节不动；网络图保持原行为。
// ─────────────────────────────────────────────────────────────

import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown/flutter_markdown.dart';
import 'package:markdown/markdown.dart' as md;

import 'notes_images_domain.dart';
import 'notes_images_service.dart';
import 'notes_code_highlight_domain.dart';
import 'notes_html_preview_page.dart';
import 'notes_math_domain.dart';
import 'notes_repository.dart';
import 'notes_task_domain.dart';

/// 全部笔记预览共用入口；不在 Markdown AST 遍历时执行本地图片 IO。
class NotesMarkdownView extends StatelessWidget {
  /// 会话仅由编辑页持有；只读页不传会话，不能看到未保存图片。
  const NotesMarkdownView({
    super.key,
    required this.content,
    this.noteId,
    this.session,
    this.controller,
    this.onTaskChanged,
  });

  /// 当前 Markdown 原文，显示不会提交正文或元数据。
  final String content;

  /// 已保存笔记身份，包括回收站只读读取；所有权由仓库复核。
  final int? noteId;

  /// 当前编辑页的未提交图片，不能挪用另一笔记会话。
  final NotesImageSession? session;

  /// 页面拥有阅读位置，不因切换预览销毁原文控制器。
  final ScrollController? controller;

  /// 只由调用方决定保存或草稿；回收站不传回调，永远只读。
  final void Function(int offset, bool checked)? onTaskChanged;

  /// 按图片地址的协议分派到不同的加载方式。
  ///
  /// 四类分支：
  /// - http/https：保留原来的网络图请求；
  /// - resource：打包资源；
  /// - data：内联的图片数据；
  /// - 其余：当作笔记的本地图片，交给 `_NotesLocalImage`。
  /// 这里**不创建 Future**：远处还没挂载的块不该提前排队读图。
  Widget _image(BuildContext context, MarkdownImageConfig config) {
    final Uri uri = config.uri;
    // 协议统一小写再判断，避免大写 HTTP 被漏判。
    final String scheme = uri.scheme.toLowerCase();
    // 网络图：保留原有请求行为，图片 ZIP 不会下载外部图片。
    if (scheme == 'http' || scheme == 'https') {
      // 网络图保留原有请求行为；图片 ZIP 不下载外部图片。
      return Image.network(
        uri.toString(),
        width: config.width,
        height: config.height,
        errorBuilder: (_, error, stack) =>
            _notesImageError(context, '网络图片加载失败'),
      );
    }
    // 打包资源图：直接用 asset 加载。
    if (scheme == 'resource') {
      return Image.asset(
        uri.path,
        width: config.width,
        height: config.height,
        errorBuilder: (_, error, stack) => _notesImageError(context, '资源图片不可用'),
      );
    }
    // 内联 data URL：先校验 MIME 确实是图片，再解码显示。
    if (scheme == 'data') {
      try {
        final UriData? data = uri.data;
        // 不是 image/* 的 data 不能当图片显示，直接提示而不是抛异常。
        if (data == null || !data.mimeType.startsWith('image/')) {
          return _notesImageError(context, '不是可显示的图片数据');
        }
        return Image.memory(
          data.contentAsBytes(),
          width: config.width,
          height: config.height,
          errorBuilder: (_, error, stack) =>
              _notesImageError(context, '图片格式不支持或内容损坏'),
        );
      } catch (_) {
        return _notesImageError(context, '图片数据无法读取');
      }
    }
    // 此处不创建 Future；Markdown ListView 尚未挂载的远处块不会排队读图。
    // 本地图片：延迟到真正挂载时才读，避免一次性把整篇的图都读进内存。
    return _NotesLocalImage(
      noteId: noteId,
      session: session,
      reference: uri.toString(),
      width: config.width,
      height: config.height,
      alt: config.alt,
    );
  }

  /// 预览视图：可选中、保留软换行、支持自定义图片块。
  ///
  /// `softLineBreak: true` 是关键：默认会把单个换行合并成空格，
  /// 用户手写的分行会全部消失。
  @override
  Widget build(BuildContext context) {
    final markers = onTaskChanged == null
        ? <NotesTaskMarker?>[]
        : notesTaskMarkers(content);
    int counter = 0;
    return Markdown(
      // 新样式实例让渲染器重建可操作状态，但保留Markdown自身的滚动State。
      styleSheet: MarkdownStyleSheet.fromTheme(Theme.of(context)),
      data: content.isEmpty ? '（空笔记）' : content,
      controller: controller,
      selectable: true,
      // 原文里一个换行在预览里也要换行：默认把软换行合并成空格，
      // 用户手写的分行会全部消失，看起来像「原文换行了预览没换」。
      softLineBreak: true,
      extensionSet: notesMarkdownExtensionSet,
      // 数学公式：把 $...$ / $$...$$ 识别为自定义 math 元素，再交给专用构建器渲染。
      inlineSyntaxes: <md.InlineSyntax>[NotesMathSyntax()],
      checkboxBuilder: (checked) {
        final index = markers.isEmpty ? -1 : counter++ % markers.length;
        final marker = index < 0 ? null : markers[index];
        // 解析顺序或状态不一致时保留只读框，不能按猜测偏移修改原文。
        final enabled =
            marker != null &&
            marker.checked == checked &&
            onTaskChanged != null;
        return Checkbox(
          value: checked,
          onChanged: !enabled
              ? null
              : (value) {
                  // 回调同时携带稳定源字符偏移，由页面锁与仓库再次复核。
                  if (value != null) onTaskChanged!(marker.offset, value);
                },
        );
      },
      sizedImageBuilder: (config) => _image(context, config),
      // 自定义 pre 渲染：在默认等宽代码块上加「一键复制整段代码」按钮。
      builders: <String, MarkdownElementBuilder>{
        'pre': _NotesCodeBlockBuilder(),
        'math': NotesMathBuilder(),
      },
    );
  }
}

// 代码块构建器：把 <pre><code> 内容渲染成带语言标签与复制按钮的等宽块。
class _NotesCodeBlockBuilder extends MarkdownElementBuilder {
  /// 块级元素必须返回 true，让 Markdown 用本构建器替换默认 pre 渲染。
  @override
  bool isBlockElement() => true;

  /// 访问完 pre 元素后创建代码块控件；只读取文本，不改原文或保存笔记。
  @override
  Widget? visitElementAfterWithContext(
    BuildContext context,
    md.Element element,
    TextStyle? preferredStyle,
    TextStyle? parentStyle,
  ) {
    String? language;
    final List<md.Node>? children = element.children;
    // 取第一个子元素的 language-xxx 类名作为语言标签，没有则显示「代码」。
    if (children != null && children.isNotEmpty) {
      final md.Node first = children.first;
      // 只有 code 元素才带 class 属性，其他节点忽略即可。
      if (first is md.Element) {
        final String? className = first.attributes['class'];
        // 只接受 language- 前缀的类名，避免把其他样式类当成语言展示。
        if (className != null && className.startsWith('language-')) {
          language = className.substring('language-'.length);
        }
      }
    }
    return _NotesCodeBlock(code: element.textContent, language: language);
  }
}

// 可复制的代码块：顶部一行显示语言与复制按钮，下方等宽可横向滚动。
class _NotesCodeBlock extends StatelessWidget {
  /// 构造：code 是完整代码文本，language 为空时标签显示「代码」。
  const _NotesCodeBlock({required this.code, this.language});

  /// 完整代码文本（不含围栏标记）。
  final String code;

  /// 可选语言标识，例如 dart、python。
  final String? language;

  /// 把整段代码写入剪贴板并提示，页面已关闭时不再使用失效的 context。
  Future<void> _copy(BuildContext context) async {
    await Clipboard.setData(ClipboardData(text: code));
    // 异步写入期间页面可能已关闭，此时不再提示。
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('已复制整段代码')),
    );
  }

  /// 打开 HTML 代码预览页；只对 html/htm 代码块提供入口，不改原笔记。
  void _previewHtml(BuildContext context) {
    Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => NotesHtmlPreviewPage(html: code),
      ),
    );
  }

  /// 按片段类型返回着色样式；颜色由主题推导，深浅色模式都可读。
  TextStyle _tokenStyle(ThemeData theme, NotesCodeTokenKind kind) {
    final ColorScheme colors = theme.colorScheme;
    // 不同片段类型用固定语义色区分：关键字主色、字符串绿、注释次要色、数字橙。
    switch (kind) {
      // 关键字用主色加粗，突出语法结构。
      case NotesCodeTokenKind.keyword:
        return TextStyle(color: colors.primary, fontWeight: FontWeight.w600);
      // 字符串用绿色，和普通标识符区分。
      case NotesCodeTokenKind.string:
        return TextStyle(color: Colors.green.shade700);
      // 注释用次要文字色并倾斜，降低视觉权重但仍可读。
      case NotesCodeTokenKind.comment:
        return TextStyle(
          color: colors.onSurfaceVariant,
          fontStyle: FontStyle.italic,
        );
      // 数字字面量用橙色，便于在算式中扫读。
      case NotesCodeTokenKind.number:
        return TextStyle(color: Colors.orange.shade800);
      // 普通文本不附加样式，沿用代码块基础等宽样式。
      case NotesCodeTokenKind.plain:
        return const TextStyle();
    }
  }

  /// 构建带语言标签与复制按钮的代码块；只读展示，不执行代码。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final TextStyle baseStyle = theme.textTheme.bodyMedium!.copyWith(
      fontFamily: 'monospace',
      height: 1.4,
    );
    final List<NotesCodeSpan> spans = highlightNotesCode(code, language ?? '');
    // 只有 HTML 语言标签的代码块才显示「预览网页」按钮，避免误把普通代码当网页运行。
    final bool isHtml = normalizeNotesCodeLanguage(language ?? '') == 'html';
    return Container(
      margin: const EdgeInsets.symmetric(vertical: 6),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: theme.colorScheme.outlineVariant),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.only(left: 12),
                  child: Text(
                    (language == null || language!.isEmpty) ? '代码' : language!,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ),
              // 仅 HTML 代码块提供网页预览入口，点击进入隔离 WebView 运行用户代码。
              if (isHtml)
                TextButton.icon(
                  onPressed: () => _previewHtml(context),
                  icon: const Icon(Icons.play_arrow, size: 18),
                  label: const Text('预览网页'),
                ),
              IconButton(
                tooltip: '复制整段代码',
                iconSize: 18,
                visualDensity: VisualDensity.compact,
                onPressed: () => _copy(context),
                icon: const Icon(Icons.copy),
              ),
            ],
          ),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
              child: SelectableText.rich(
                TextSpan(
                  style: baseStyle,
                  children: <InlineSpan>[
                    // 每个词法片段保持原文文本，仅按类型附加颜色样式。
                    for (final NotesCodeSpan span in spans)
                      TextSpan(
                        text: span.text,
                        style: _tokenStyle(theme, span.kind),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

// 错误使用可换行说明，不沿用默认空控件掩盖缺图/损坏/未知所属。
Widget _notesImageError(BuildContext context, String message) => Padding(
  padding: const EdgeInsets.all(8),
  child: Row(
    mainAxisSize: MainAxisSize.min,
    children: <Widget>[
      const Icon(Icons.broken_image_outlined, size: 20),
      const SizedBox(width: 6),
      Flexible(
        child: Text(message, style: Theme.of(context).textTheme.bodySmall),
      ),
    ],
  ),
);

// 本地图子 State 仅缓存自己的 Future，销毁时不留下全篇原字节缓存。
class _NotesLocalImage extends StatefulWidget {
  /// 构造：noteId/session 标识图片来源，reference 是引用地址，宽高可选。
  const _NotesLocalImage({
    required this.noteId,
    required this.session,
    required this.reference,
    this.width,
    this.height,
    this.alt,
  });

  /// 笔记 ID；用于从已保存的笔记里取私有图片。
  final int? noteId;

  /// 编辑中的图片会话；用于取尚未保存的新图片。
  final NotesImageSession? session;

  /// 图片引用地址（Markdown 里写的那个原始字符串）。
  final String reference;

  /// 显示宽度；为空时由高度或原始比例决定。
  final double? width;

  /// 显示高度；为空时由宽度或原始比例决定。
  final double? height;

  /// 替代文字，图片加载失败时可用于说明。
  final String? alt;

  /// 创建本地图片状态；预读结果与视口尺寸都活在下面那个 State 里。
  @override
  State<_NotesLocalImage> createState() => _NotesLocalImageState();
}

/// 一张已解码的本地图片预览：缩放后的图片源 + 宽高比。
///
/// 用 ResizeImage 按显示尺寸缩放，而不是保留原图：
/// 笔记里的照片可能很大，全尺寸解码在滚动时很吃内存。
class _NotesPreviewData {
  _NotesPreviewData(Uint8List bytes, int width, int height, this.aspectRatio)
    : provider = ResizeImage(MemoryImage(bytes), width: width, height: height);
  final ImageProvider<Object> provider;
  final double aspectRatio;
}

/// 本地图片的状态：按视口宽度读取、解码并上报「已呈现」。
///
/// 只在真正挂载到列表时才读图（远处还没滚到的块不排队读），
/// 销毁时主动驱逐图片缓存，因为 MemoryImage 的 key 持有原始字节。
class _NotesLocalImageState extends State<_NotesLocalImage> {
  // 当前正在等待的读取；null 表示还没开始读。
  Future<_NotesPreviewData?>? _read;
  // 视口宽度（物理像素），用于决定解码尺寸上限。
  int _viewportPixels = 0;
  // 读取代次；销毁或换图后，旧读取结果作废。
  int _revision = 0;
  // 已解码的数据，销毁时要主动驱逐它的图片缓存。
  _NotesPreviewData? _data;

  /// 销毁时驱逐图片缓存并作废在途读取。
  ///
  /// 为什么要主动 evict：Flutter 的图片缓存以 MemoryImage 为 key，
  /// key 持有原始字节；离开屏幕后不驱逐，这份字节会一直留在缓存里。
  @override
  void dispose() {
    // Flutter 图片缓存的 MemoryImage key 也持有原字节；离屏销毁时同步请求逐图驱逐。
    _revision++;
    final _NotesPreviewData? data = _data;
    if (data != null) unawaited(data.provider.evict());
    _data = null;
    _read = null;
    super.dispose();
  }

  /// 首次实际挂载时取得视口宽度与像素比，并据此开始读取。
  ///
  /// 这里只约束「显示解码峰值」，不是业务上的图片大小限制。
  /// 视口变化（如转屏）时也会重新按新宽度读一次。
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // 首次实际挂载才可获得视口/DPR；不是业务图片大小限制，只约束显示解码峰值。
    final double logicalWidth = MediaQuery.sizeOf(context).width;
    final int pixels = (logicalWidth * MediaQuery.devicePixelRatioOf(context))
        .ceil();
    // 只有还没读过、或视口宽度变了，才重新读取。
    if (_read == null || pixels != _viewportPixels) {
      _viewportPixels = pixels;
      _read = _load();
    }
  }

  /// 组件更新时，只要图片来源变了就重新读一次。
  ///
  /// 三种变化都意味着「这已经不是同一张图」：笔记换了、编辑中的会话换了、
  /// 或者引用地址变了。
  @override
  void didUpdateWidget(covariant _NotesLocalImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.noteId != widget.noteId ||
        oldWidget.session != widget.session ||
        oldWidget.reference != widget.reference) {
      _read = _load();
    }
  }

  /// 读取并解码本地图片，失败时返回 null 交给界面显示占位。
  ///
  /// 两次 await 之后都复核代次：读取期间组件可能已销毁或换了图，
  /// 这时旧结果不能再往界面写。
  /// 新数据就位时顺手驱逐旧的那份图片缓存，避免重复占内存。
  Future<_NotesPreviewData?> _load() async {
    final int revision = ++_revision;
    final int pixels = _viewportPixels;
    final Uint8List bytes = await NotesRepository.readPreviewImage(
      noteId: widget.noteId,
      session: widget.session,
      reference: widget.reference,
    );
    // 等待期间已销毁或已换图：丢弃结果。
    if (!mounted || revision != _revision) return null;
    final (int, int, double) dimensions =
        await NotesImagesService.previewDecodeSize(
          bytes,
          viewportPixels: pixels,
        );
    if (!mounted || revision != _revision) return null;
    // 驱逐上一份数据的图片缓存，避免同一张图的两份字节同时留在内存里。
    final _NotesPreviewData? oldData = _data;
    if (oldData != null) unawaited(oldData.provider.evict());
    final _NotesPreviewData data = _NotesPreviewData(
      bytes,
      dimensions.$1,
      dimensions.$2,
      dimensions.$3,
    );
    _data = data;
    return data;
  }

  /// 本地图片布局：加载中显示小转圈，失败显示错误说明，成功按比例显示。
  @override
  Widget build(BuildContext context) => FutureBuilder<_NotesPreviewData?>(
    future: _read,
    builder: (context, snapshot) {
      if (snapshot.hasError) {
        return _notesImageError(context, '图片不可用：${snapshot.error}');
      }
      final _NotesPreviewData? data = snapshot.data;
      if (data == null) {
        // 没有解码数据时显示一个最小占位，避免图片位置完全空白导致布局跳动。
        return const Padding(
          padding: EdgeInsets.all(8),
          child: SizedBox(
            width: 20,
            height: 20,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
        );
      }
      final Image image = Image(
        image: data.provider,
        width: widget.width != null && widget.width! > 0 ? widget.width : null,
        height: widget.height != null && widget.height! > 0
            ? widget.height
            : null,
        fit: BoxFit.fill,
        semanticLabel: widget.alt,
        errorBuilder: (_, error, stack) =>
            _notesImageError(context, '图片格式不支持或内容损坏'),
      );
      // 默认显示仍按原图比例；整数降采样造成的细长图像素舍入不改变视觉长宽比。
      return widget.width == null && widget.height == null
          ? AspectRatio(aspectRatio: data.aspectRatio, child: image)
          : image;
    },
  );
}
