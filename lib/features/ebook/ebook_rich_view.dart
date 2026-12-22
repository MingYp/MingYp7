// ─────────────────────────────────────────────────────────────
// 职责：保留TXT真实选区与背景高亮，提供EPUB文字/图片混合左右翻页和长图页内纵滚。
// 对外入口：EbookSelectableText、EbookTextSelection、buildEbookTextSpan、
//       EbookRichView、EbookRichController；混合分页的纯测量另由helper负责。
// 取舍：canonical和选区UTF16绝不改写；每图独占页且不请求网络、不把ALT拼入正文；
//       当前章布局快照拥有分页宿主，Controller只在所属State.dispose释放。
// ─────────────────────────────────────────────────────────────

import 'dart:async';
import 'dart:math' as math;
import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:xml/xml.dart';

import 'ebook_domain.dart';
import 'ebook_features.dart';
import 'ebook_mixed_pagination.dart';
import 'ebook_repository.dart';

/// 用户实际选区的整章UTF16范围及原文快照，不通过重复文本反向猜测位置。
class EbookTextSelection {
  /// 范围由SelectableText本地偏移加块/page起点得到。
  const EbookTextSelection({
    required this.startOffset,
    required this.endOffset,
    required this.quote,
  });

  /// 整章包含的起点。
  final int startOffset;

  /// 整章不包含的终点。
  final int endOffset;

  /// 当时的真实选区文字，保存批注用。
  final String quote;
}

/// 高亮或批注菜单动作；note为真才打开备注框，不自动复制选中文字。
typedef EbookAnnotateCallback = void Function(
  EbookTextSelection selection,
  EbookHighlightColor color,
  bool note,
);

/// 取词翻译菜单动作；传入选中的真实文字，由阅读页发起翻译请求。
typedef EbookTranslateCallback = void Function(EbookTextSelection selection);

// #region 一致文字样式与真实选区
/// 按整章范围切分Span；委托纯helper共用粗斜体规则，TXT背景仍不改变字宽。
TextSpan buildEbookTextSpan({
  required String text,
  required int startOffset,
  required TextStyle style,
  List<EbookAnnotation> annotations = const <EbookAnnotation>[],
  List<EbookStyleRange> styles = const <EbookStyleRange>[],
  EbookSearchHit? searchHit,
}) => buildMixedTextSpan(
  text: text,
  startOffset: startOffset,
  style: style,
  annotations: annotations,
  styles: styles,
  searchHit: searchHit,
);

/// 单页/单段选字组件；正文禁系统缩放，操作菜单仍正常缩放。
class EbookSelectableText extends StatefulWidget {
  /// startOffset必须来自page或rich block，禁止以indexOf寻找同样文字。
  const EbookSelectableText({
    super.key,
    required this.text,
    required this.startOffset,
    required this.style,
    required this.locale,
    required this.onSelection,
    required this.onAnnotate,
    required this.onTranslate,
    required this.clearRevision,
    this.annotations = const <EbookAnnotation>[],
    this.styles = const <EbookStyleRange>[],
    this.searchHit,
  });

  /// 当前页/块原文。
  final String text;

  /// 当前片段整章起点。
  final int startOffset;

  /// 与TXT测量端相同的完整基样式，不继承时保留Reader提供的字号和基线。
  final TextStyle style;

  /// 与测量端相同的语言环境。
  final Locale? locale;

  /// 当前章批注，不包含其他章节。
  final List<EbookAnnotation> annotations;

  /// EPUB基础格式，TXT传空保持原字宽。
  final List<EbookStyleRange> styles;

  /// 当前章全文命中范围。
  final EbookSearchHit? searchHit;

  /// 真实选区变化，空表示选择已清除。
  final ValueChanged<EbookTextSelection?> onSelection;

  /// 菜单请求添加颜色高亮或备注。
  final EbookAnnotateCallback onAnnotate;

  /// 菜单请求翻译选中文字（取词翻译）。
  final EbookTranslateCallback onTranslate;

  /// 外部显式清选区时改变，重建EditableText而不销毁PageHost。
  final int clearRevision;

  /// 创建可选中文本的状态；选区与偏移换算都活在下面那个 State 里。
  @override
  State<EbookSelectableText> createState() => _EbookSelectableTextState();
}

/// 单页可选中文本的状态：维护选区，并把「页内偏移」换算成「全章偏移」。
///
/// 为什么必须换算：正文按页切开展示，每页只知道自己页内的偏移；
/// 而批注、书签、搜索命中的坐标都是**全章**的，不换算就会批注到别处。
class _EbookSelectableTextState extends State<EbookSelectableText> {
  /// 当前选区，用于点击菜单时判断用户到底选了什么。
  EbookTextSelection? _selection;

  /// 选区变化回调：把页内选区换算成全章坐标后上报。
  ///
  /// 两种「没有真实选区」的情况都按清除处理：选区无效、或选区已折叠成光标。
  void _changed(TextSelection value, SelectionChangedCause? cause) {
    if (!value.isValid || value.isCollapsed) {
      _selection = null;
      widget.onSelection(null);
      return;
    }
    final int begin = math
        .min(value.baseOffset, value.extentOffset)
        .clamp(0, widget.text.length);
    final int end = math
        .max(value.baseOffset, value.extentOffset)
        .clamp(0, widget.text.length);
    _selection = EbookTextSelection(
      startOffset: widget.startOffset + begin,
      endOffset: widget.startOffset + end,
      quote: widget.text.substring(begin, end),
    );
    widget.onSelection(_selection);
  }

  /// 渲染可选中正文，并把系统菜单替换成「高亮/批注」入口。
  ///
  /// 三个刻意的设置：
  /// - `clearRevision` 作为 key：外部要清选区时换 key 重建，不影响外层翻页宿主；
  /// - `NeverScrollableScrollPhysics`：正文不滚动，翻页由外层 PageView 负责；
  /// - `TextScaler.noScaling`：字号由阅读设置统一控制，不跟随系统字体缩放，
  ///   否则同一份设置在系统改了字号后会排成不同的页数。
  @override
  Widget build(BuildContext context) => Localizations.override(
    context: context,
    locale: widget.locale,
    child: SelectableText.rich(
      buildEbookTextSpan(
        text: widget.text,
        startOffset: widget.startOffset,
        style: widget.style,
        annotations: widget.annotations,
        styles: widget.styles,
        searchHit: widget.searchHit,
      ),
      key: ValueKey<int>(widget.clearRevision),
      style: widget.style,
      textDirection: TextDirection.ltr,
      textScaler: TextScaler.noScaling,
      scrollPhysics: const NeverScrollableScrollPhysics(),
      onSelectionChanged: _changed,
      contextMenuBuilder: (BuildContext context, EditableTextState editable) {
        final EbookTextSelection? selection = _selection;
        return AdaptiveTextSelectionToolbar.buttonItems(
          anchors: editable.contextMenuAnchors,
          buttonItems: <ContextMenuButtonItem>[
            // 默认复制也是显式按钮动作；不在长按或添加批注时偷偷写剪贴板。
            ...editable.contextMenuButtonItems,
            if (selection != null) ...<ContextMenuButtonItem>[
              // 逐个高亮颜色生成按钮，颜色枚举顺序即按钮顺序。
              for (final EbookHighlightColor color
                  in EbookHighlightColor.values)
                ContextMenuButtonItem(
                  label: '${color.label}高亮',
                  onPressed: () {
                    editable.hideToolbar();
                    widget.onAnnotate(selection, color, false);
                  },
                ),
              // 取词翻译：对当前选中的文字发起翻译，成功后由阅读页展示译文。
              ContextMenuButtonItem(
                label: '翻译选中文字',
                onPressed: () {
                  editable.hideToolbar();
                  widget.onTranslate(selection);
                },
              ),
              ContextMenuButtonItem(
                label: '添加批注',
                onPressed: () {
                  editable.hideToolbar();
                  widget.onAnnotate(
                    selection,
                    EbookHighlightColor.yellow,
                    true,
                  );
                },
              ),
              ContextMenuButtonItem(
                label: '清除选择',
                onPressed: () {
                  editable.hideToolbar();
                  widget.onSelection(null);
                },
              ),
            ],
          ],
        );
      },
    ),
  );
}
// #endregion

// #region 外部协议与单章布局快照
/// 只发送前台自动导航命令，不拥有分页位置、纵向控制器或图片资源。
class EbookRichController extends ChangeNotifier {
  int _advanceRevision = 0;

  /// 宿主按新代次推进一页或长图的0.9视口，未挂载时不操作Controller。
  int get advanceRevision => _advanceRevision;

  /// 保留原自动阅读入口；是否允许前进由当前宿主与Reader双重复核。
  void advance() {
    _advanceRevision++;
    notifyListeners();
  }
}

/// EPUB当前章水平分页：文字左右翻，每张图片独占一页且长图可在页内上下查看。
/// 位置接受与正文首帧呈现独立报告，错误、加载和旧布局均不能取得停留计时资格。
class EbookRichView extends StatefulWidget {
  /// 原参数全部保留；手动/自动翻页交给Reader区分位置lease和后台朗读所有权。
  const EbookRichView({
    super.key,
    required this.fileName,
    required this.chapterIndex,
    required this.blocks,
    required this.targetOffset,
    required this.navigationRevision,
    required this.style,
    required this.locale,
    required this.margin,
    this.paragraphSpacing = 0,
    this.firstLineIndent = false,
    this.codeMonospace = true,
    required this.annotations,
    required this.searchHit,
    required this.clearRevision,
    required this.onSelection,
    required this.onAnnotate,
    required this.onTranslate,
    required this.onVisibleOffset,
    this.onContentPresented,
    this.openingText,
    required this.onUserScroll,
    required this.controller,
    required this.onChapterEnd,
    required this.hasPreviousChapter,
    required this.hasNextChapter,
    required this.inputLocked,
    required this.selectionActive,
    required this.allowAutoAdvance,
    required this.fullscreen,
    required this.onBeforePageTurn,
    required this.onCrossChapter,
  });

  /// 仓库私有副本身份，不是外部源文件或网络地址。
  final String fileName;

  /// 当前章身份，缓存与旧回调不得跨章复用。
  final int chapterIndex;

  /// 原始canonical图文块，只测当前章、不重新解析或修改offset。
  final List<EbookRichBlock> blocks;

  /// 显式导航的UTF16目标，重复offset不继续向后选择同位图片。
  final int targetOffset;

  /// 书签/进度/TTS跳转时递增；普通位置保存和设置重排不能冒充显式跳转。
  final int navigationRevision;

  /// 与混合分页TextPainter完全相同的完整基样式。
  final TextStyle style;

  /// 与混合分页相同的字体回退语言。
  final Locale? locale;

  /// 四周真实留白；测量与页内padding都减去同一份边距。
  final double margin;

  /// 段前间距（逻辑像素 0..24），仅影响富文本段落。
  final double paragraphSpacing;

  /// 是否首行缩进两个字符。
  final bool firstLineIndent;

  /// 技术书 pre/code 段落是否用等宽字体，与正文区分。
  final bool codeMonospace;

  /// 当前章批注只改变背景，不触发布局缓存失效。
  final List<EbookAnnotation> annotations;

  /// 当前章全文命中范围，不用搜索文本反向定位。
  final EbookSearchHit? searchHit;

  /// 外部显式清除选区代次。
  final int clearRevision;

  /// 真实选区由Reader负责暂停自动阅读及本书朗读。
  final ValueChanged<EbookTextSelection?> onSelection;

  /// 保存高亮或备注请求，不在组件内修改数据库。
  final EbookAnnotateCallback onAnnotate;

  /// 取词翻译回调：把选区交给阅读页处理。
  final EbookTranslateCallback onTranslate;

  /// 只报告已接受页或有效程序定位；图片零字符，不报告非法哨兵位置。
  final ValueChanged<int> onVisibleOffset;

  /// 独立报告已接受页的正文呈现资格；图片至少首帧可用，错误/加载立即撤销。
  /// 可选以保留旧调用兼容，不改变位置上报、lease、选字或自动翻页决策。
  final ValueChanged<bool>? onContentPresented;

  /// 正式页尚未生成时可展示已确认位置的原文，不报告进度或接管翻页。
  final Widget? openingText;

  /// 仅图片页内真实纵向拖动触发；程序定位/自动推进/横向翻页均不触发。
  final VoidCallback onUserScroll;

  /// 保持现有advance自动阅读入口。
  final EbookRichController controller;

  /// 仅自动阅读已到当前章末尾且没有下一章时触发，不修改手动已读状态。
  final VoidCallback onChapterEnd;

  /// 是否构建上一章哨兵，交给Reader进入上一章最后一页。
  final bool hasPreviousChapter;

  /// 是否构建下一章哨兵，交给Reader进入下一章。
  final bool hasNextChapter;

  /// Reader正在手动异步导航或离开时禁横滑，不因此重建PageController。
  final bool inputLocked;

  /// 真实选区存在时禁横滑，长按选择不能变成翻页手势。
  final bool selectionActive;

  /// 前台自动推进总开关；关闭后废弃旧异步动画，不能抢回TTS导航。
  final bool allowAutoAdvance;

  /// 全屏不占28px页脚，仍由Reader的SafeArea保护系统边缘。
  final bool fullscreen;

  /// 章内页变化后先等待确认；false或抛错回滚原页且不报告新位置。
  /// automatic为false时Reader才pause/seek并取lease，true时只核对自动开关。
  final Future<bool> Function(int offset, bool automatic) onBeforePageTurn;

  /// 首尾哨兵只走这个入口，不重复onBeforePageTurn；previous为真定位上一章末页。
  /// Reader自行处理manual/auto，失败保留原章；组件不递归请求Reader自动推进。
  final Future<void> Function(bool previous, bool automatic) onCrossChapter;

  /// 创建富文本视图状态；排版结果与「正文是否已呈现」都活在下面那个 State 里。
  @override
  State<EbookRichView> createState() => _EbookRichViewState();
}

/// 富文本（EPUB）章节视图的状态：负责按块排版成页，并向阅读页报告呈现资格。
///
/// 两个核心概念：
/// - **排版请求**（_RichLayoutRequest）——把「尺寸 + 样式 + 章节内容」打包成不可变快照，
///   异步算完后用 `matches` 复核，过期结果直接丢弃；
/// - **呈现资格**（_contentPresented）——只有真正把一页画到屏幕上才算「正文已呈现」，
///   阅读计时与位置保存都以它为前提，避免把排版中的空白页当成在读。
class _EbookRichViewState extends State<EbookRichView> {
  // 当前生效的排版结果；null 表示还没排好或已作废。
  _RichLayout? _layout;
  // 正在进行的排版请求快照，用于「同一份请求不重复入队」和事后复核。
  _RichLayoutRequest? _requestedLayout;
  // 排版失败原因，显示在页面上而不是静默空白。
  String? _layoutError;
  // 已经被宿主页接受的那一页，用于避免重复上报同一页。
  EbookMixedPage? _acceptedPage;
  // 是否属于「明确的导航」（换章、跳转、书签），影响是否重建翻页宿主。
  bool _explicitNavigation = true;
  // 正文是否已经真实呈现在屏幕上。
  bool _contentPresented = false;
  // 呈现代数：作废时自增，让旧的异步回调无法恢复新的呈现资格。
  int _presentationRevision = 0;

  // 只传呈现资格，不触发父子 setState；旧布局或旧异步消息永远不能恢复新正文资格。
  /// 上报「正文是否已呈现」给阅读页，不在这里触发重建。
  ///
  /// 用回调而不是 setState，是为了避免父子组件在同一帧互相触发重建；
  /// 阅读页收到后自行决定是否更新计时门禁。
  void _reportPresentation(bool value) {
    _contentPresented = value;
    widget.onContentPresented?.call(value);
  }

  /// 作废当前呈现资格；可选择同时丢掉排版结果。
  ///
  /// 代数自增是关键：之后到达的旧回调即使带着「可呈现」也会因为代数不符被忽略，
  /// 否则会出现「新章节还没排好，旧章节的可见通知却把它标成就绪」。
  void _invalidatePresentation({bool discardLayout = false}) {
    _presentationRevision++;
    if (discardLayout) {
      _layout = null;
      _requestedLayout = null;
      _layoutError = null;
    }
    _reportPresentation(false);
  }

  /// 销毁时作废一切并丢弃排版，避免向已销毁的父组件回调。
  @override
  void dispose() {
    _invalidatePresentation(discardLayout: true);
    super.dispose();
  }

  /// 换章、换书或明确导航时作废排版与呈现资格。
  ///
  /// 只作废呈现、不丢弃排版：换章时旧排版本来就用不上了，
  /// 由随后的 `_queueLayout` 统一丢弃并重排。
  @override
  void didUpdateWidget(covariant EbookRichView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.navigationRevision != widget.navigationRevision ||
        oldWidget.chapterIndex != widget.chapterIndex ||
        oldWidget.fileName != widget.fileName) {
      _explicitNavigation = true;
      _invalidatePresentation();
    }
  }

  /// 请求一次富文本排版。
  ///
  /// 与 TXT 分页同样的思路：把条件打包成请求快照，异步算完用 `current()` 复核。
  /// 差别在于富文本要按「块」（段落、图片）排版，而不是按纯文本切片。
  void _queueLayout(Size outer, Size content) {
    // 已经有同一份请求在跑就不重复入队（尺寸变化会频繁触发本方法）。
    if (_requestedLayout?.matches(widget, outer) ?? false) return;
    // 新请求要作废旧排版，否则界面会短暂显示上一次的页。
    _invalidatePresentation(discardLayout: true);
    final request = _RichLayoutRequest(widget, outer, content);
    _requestedLayout = request;
    // 导航目标可在度量期间更新，只有章、内容区或样式变化才废弃这次排版。
    bool current() =>
        mounted &&
        identical(request, _requestedLayout) &&
        request.matches(widget, request.outer);

    /// 异步执行的排版工作：算完后复核并发布结果。
    Future<void> work() async {
      // 入队到执行之间状态可能已变，先复核一次。
      if (!current()) return;
      try {
        // 按块分批排版；isCurrent 让排版过程本身可以中途放弃。
        final EbookMixedPages? pages = await paginateMixedChapterInSlices(
          request.view.blocks,
          width: request.content.width,
          height: request.content.height,
          textStyle: request.view.style,
          locale: request.view.locale,
          isCurrent: current,
        );
        // 排版被取消（用户已换章）或已完成但状态变了：丢弃结果。
        if (pages == null || !current()) return;
        // 本章没有任何内容：明确提示，而不是显示一张空白页。
        if (pages.pages.isEmpty) {
          setState(() => _layoutError = '当前章没有图文内容');
          return;
        }
        // 普通重排保留已接受的图片/文字页，显式跳转仍使用最新的字符锚点。
        // 这样改字号、转屏之后，用户还停在原来那张图上，不会被打回章首。
        final EbookMixedPage? previous = _explicitNavigation
            ? null
            : _acceptedPage;
        // 用字符偏移定位初始页；图片页额外用 imageBlock 保证定位到同一张图。
        final int target = previous?.startOffset ?? widget.targetOffset;
        setState(
          () => _layout = _RichLayout(
            view: widget,
            outer: request.outer,
            pages: pages,
            initialPage: pages.pageForOffset(
              target,
              imageBlock: previous?.imageBlock,
            ),
            initialOffset: target,
          ),
        );
      } catch (error) {
        // 只有仍是当前请求才报错；过期请求的错误静默丢弃。
        if (current()) setState(() => _layoutError = '图文分页失败：$error');
      }
    }

    // 排到帧后执行：排版要读真实约束，且不能在 build 期间 setState。
    WidgetsBinding.instance.addPostFrameCallback((_) => unawaited(work()));
  }

  /// 富文本视图布局：先按约束算出内容区尺寸，再决定渲染排版结果还是提示。
  ///
  /// 内容区高度要减掉页脚（非全屏时），与分页时的计算保持一致，
  /// 否则「排版用它算行数、渲染用另一个高度」会导致最后一页被截断。
  /// 图片页布局：按可用尺寸解码并按比例显示，解码未完成时显示占位。
  ///
  /// 可用区域非正时直接收缩为空白，并作废呈现资格——
  /// 这种尺寸下解码出来的图必然是 0 尺寸，不该被当作「已呈现」。
  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (BuildContext context, BoxConstraints constraints) {
      final Size outer = Size(constraints.maxWidth, constraints.maxHeight);
      // 全屏没有页脚；非全屏要预留页脚高度。
      final double footer = widget.fullscreen
          ? 0
          : _MixedPagerHost.footerHeight;
      final Size content = Size(
        outer.width - widget.margin * 2,
        outer.height - widget.margin * 2 - footer,
      );
      // 可用区域非正（极窄屏或边距过大）：直接提示，继续算会得到无意义的页。
      if (content.width <= 0 || content.height <= 0) {
        _invalidatePresentation(discardLayout: true);
        return const Center(child: Text('阅读区域过小，请调整屏幕或边距'));
      }
      try {
        final _RichLayout? layout = _layout;
        if (layout == null || !layout.matches(widget, outer)) {
          _queueLayout(outer, content);
          final String? error = _layoutError;
          if (error != null)
            return Center(child: Text(error, textAlign: TextAlign.center));
          return widget.openingText ??
              const Center(child: CircularProgressIndicator());
        }
        _explicitNavigation = false;
        final int presentationRevision = _presentationRevision;
        // 复用已呈现布局时只重报 flags，不要求父页重绘；Reader 自己做前台/路由门禁。
        _reportPresentation(_contentPresented);
        return _MixedPagerHost(
          key: ValueKey<_RichLayout>(layout),
          layout: layout,
          view: widget,
          onPresented: (bool value) {
            if (!mounted ||
                !identical(layout, _layout) ||
                presentationRevision != _presentationRevision) {
              return;
            }
            _reportPresentation(value);
          },
          onAccepted: (EbookMixedPage page, int offset) {
            if (!mounted || !identical(layout, _layout)) return;
            _acceptedPage = page;
            widget.onVisibleOffset(offset);
          },
        );
      } catch (error) {
        _invalidatePresentation(discardLayout: true);
        return Center(
          child: Text('图文分页失败：$error', textAlign: TextAlign.center),
        );
      }
    },
  );
}

// 排版只依赖内容与视口；等候期间的进度、批注和按钮状态不作废同一请求。
/// 一次富文本排版请求的不可变快照。
///
/// 只包含真正影响排版结果的信息：视图内容、外层尺寸、内容区尺寸。
/// 刻意**不**包含进度、批注、按钮状态——这些在排版过程中变化时，
/// 不该导致整章重新排一遍。
class _RichLayoutRequest {
  /// 构造：三个字段一经创建就不再改变，作为本次排版的唯一依据。
  const _RichLayoutRequest(this.view, this.outer, this.content);

  /// 触发这次排版的视图（含章节块、样式、边距等）。
  final EbookRichView view;

  /// 外层可用尺寸，用于复核「同一次请求」。
  final Size outer;

  /// 扣除边距与页脚后的内容区尺寸，排版实际使用的尺寸。
  final Size content;

  /// 判断新视图与新尺寸是否仍与本次请求等价。
  ///
  /// 用 `identical` 先短路：同一个视图对象无需逐字段比。
  /// 否则逐项比较影响排版的所有字段；块列表按内容比较，
  /// 因为上层可能每次 build 都新建一个等价集合。
  bool matches(EbookRichView next, Size size) =>
      outer == size &&
      (identical(view, next) ||
          (view.style == next.style &&
              view.locale == next.locale &&
              view.margin == next.margin &&
              view.fullscreen == next.fullscreen &&
              view.hasPreviousChapter == next.hasPreviousChapter &&
              view.hasNextChapter == next.hasNextChapter &&
              view.fileName == next.fileName &&
              view.chapterIndex == next.chapterIndex &&
              _sameBlocks(view.blocks, next.blocks)));
}

// 一份快照对应一个宿主State；仅布局字段参与匹配，inputLocked不触发Controller换代。
/// 一次排版完成后的结果快照：页面切分 + 初始定位 + 当时的布局条件。
///
/// 与请求快照的区别：请求是「打算怎么排」，这里是「排出来的结果」。
/// `matches` 用于判断这份结果在当前条件下是否还能继续使用。
class _RichLayout {
  /// 构造：从视图里拷出所有影响布局的字段，并把排版结果一并固定下来。
  _RichLayout({
    required EbookRichView view,
    required this.outer,
    required this.pages,
    required this.initialPage,
    required this.initialOffset,
  }) : blocks = view.blocks,
       fileName = view.fileName,
       chapterIndex = view.chapterIndex,
       margin = view.margin,
       fullscreen = view.fullscreen,
       previous = view.hasPreviousChapter,
       next = view.hasNextChapter;

  /// 排版时的章节块列表，用于判断内容是否变化。
  final List<EbookRichBlock> blocks;

  /// 所属文件名，用于区分换书。
  final String fileName;

  /// 章节序号，换章即失效。
  final int chapterIndex;

  /// 排版时的外层尺寸。
  final Size outer;

  /// 实际的分页结果。
  final EbookMixedPages pages;

  /// 边距与全屏状态：两者都会改变可用高度，属于排版条件。
  final double margin;
  final bool fullscreen, previous, next;

  /// 初始页与初始字符偏移，用于宿主首次定位。
  final int initialPage, initialOffset;

  /// 判断这份排版结果在当前视图与尺寸下是否仍然有效。
  ///
  /// 任何一项排版条件变化都要重排：样式、语言、边距、全屏、首尾章、
  /// 文件名、章节号、或块内容本身。
  bool matches(EbookRichView view, Size size) =>
      outer == size &&
      pages.textStyle == view.style &&
      pages.locale == view.locale &&
      margin == view.margin &&
      fullscreen == view.fullscreen &&
      previous == view.hasPreviousChapter &&
      next == view.hasNextChapter &&
      fileName == view.fileName &&
      chapterIndex == view.chapterIndex &&
      _sameBlocks(blocks, view.blocks);
}

// Reader降级文本块可能每次build新建集合，按内容比较避免位置回调触发无休止重排。
bool _sameBlocks(List<EbookRichBlock> left, List<EbookRichBlock> right) {
  if (identical(left, right)) return true;
  if (left.length != right.length) return false;
  for (int index = 0; index < left.length; index++) {
    final EbookRichBlock a = left[index], b = right[index];
    if (identical(a, b)) continue;
    if (a.kind != b.kind ||
        a.startOffset != b.startOffset ||
        a.endOffset != b.endOffset ||
        a.text != b.text ||
        a.imagePath != b.imagePath ||
        a.imageAlt != b.imageAlt ||
        a.styles.length != b.styles.length) {
      return false;
    }
    for (int style = 0; style < a.styles.length; style++) {
      final EbookStyleRange x = a.styles[style], y = b.styles[style];
      if (x.startOffset != y.startOffset ||
          x.endOffset != y.endOffset ||
          x.bold != y.bold ||
          x.italic != y.italic) {
        return false;
      }
    }
  }
  return true;
}
// #endregion

// #region 水平分页、异步确认与自动推进代次
class _MixedPagerHost extends StatefulWidget {
  const _MixedPagerHost({
    super.key,
    required this.layout,
    required this.view,
    required this.onAccepted,
    required this.onPresented,
  });
  // 固定页脚在Column内先留位，再用Expanded给内容，长图不会把页脚挤到屏幕外。
  static const double footerHeight = 28;
  final _RichLayout layout;
  final EbookRichView view;
  final void Function(EbookMixedPage page, int offset) onAccepted;
  // 独立呈现通知不能代替位置接受回调，邻页预加载只缓存本页状态。
  final ValueChanged<bool> onPresented;

  /// 创建翻页宿主状态；PageController、图片全局键与翻页决策都活在下面那个 State 里。
  @override
  State<_MixedPagerHost> createState() => _MixedPagerHostState();
}

/// 图文混排的翻页宿主状态：管理 PageView、图片页解码、翻页决策与「呈现资格」。
///
/// 三套相互独立的代次，各自防一种错误：
/// - `_generation`：排版整体换代，换章后旧的翻页请求必须失效；
/// - `_presentationRevision`：呈现代次，长图纵向推进不该让已解码图片丢资格；
/// - `_jumpRevision`：程序化跳转代次，避免连跳时旧目标覆盖新目标。
class _MixedPagerHostState extends State<_MixedPagerHost> {
  // 页码控制器：首尾各可能有一个哨兵页，初始页由布局给出。
  late final PageController _controller;
  // 每个图片页一个 GlobalKey，用于直接操作该页状态（例如纵向滚动位置）。
  final Map<int, GlobalKey<_EpubImagePageState>> _imageKeys =
      <int, GlobalKey<_EpubImagePageState>>{};
  // 当前已接受的页下标、自动推进代次；以及排版/跳转代次与各类进行中的标记。
  late int _accepted, _advanceRevision;
  int _generation = 0, _jumpRevision = 0;
  // 被忽略的页、正在处理的页、自动翻页的目标页，用于防止重复处理同一页。
  int? _ignoredIndex, _processingIndex, _automaticTarget;
  // 是否正在翻页动画中、是否有自动翻页决策在途。
  bool _turning = false, _automaticInFlight = false;
  Future<void>? _automaticDecision;
  // 每一页是否已经真实呈现（图片解码完成 + 位于屏幕中央）。
  final Map<int, bool> _pagePresented = <int, bool>{};
  // 呈现代次，与自动动作代次分开。
  int _presentationRevision = 0;
  // 已经排过后帧确认的「代数 + 页」，避免同一状态重复排。
  (int, int)? _scheduledPresentation;

  // 呈现代次独立于自动动作代次：长图纵向推进不应使已解码图片失去资格。
  /// 撤掉当前呈现资格（页面切走、被遮挡、图片重新解码等）。
  void _revokePresentation() {
    _presentationRevision++;
    widget.onPresented(false);
  }

  /// 某一页报告自己的呈现状态变化。
  ///
  /// 两道过滤：
  /// - 页下标越界或页对象已被换掉 —— 这是过期回调，忽略；
  /// - 不是当前已接受页 —— 邻页预加载可以缓存，但绝不能让它开启阅读计时。
  void _pagePresentation(int pageIndex, EbookMixedPage page, bool value) {
    if (!mounted ||
        pageIndex < 0 ||
        pageIndex >= _pages.length ||
        !identical(page, _pages[pageIndex])) {
      return;
    }
    _pagePresented[pageIndex] = value;
    // 邻页解码可缓存，但只有当前已接受页可以开停留计时。
    if (pageIndex != _accepted) return;
    // 当前页失去呈现：立刻撤销资格。
    if (!value) {
      _revokePresentation();
    } else {
      // 当前页已呈现：排到帧后确认它确实位于屏幕中央，再正式开启计时。
      _schedulePresentation();
    }
  }

  /// 排一次「帧后确认」：核对页面确实居中且已呈现，才向阅读页报告可计时。
  ///
  /// 为什么要等帧后：图片解码完成与 PageView 真正停稳不是同一时刻。
  /// 只有等这一帧画完，`_controller.page` 才是可信的当前位置。
  void _schedulePresentation() {
    // 同一个「代数 + 页」只排一次，避免重复回调把状态反复刷新。
    final (int, int) scheduled = (_presentationRevision, _accepted);
    if (_scheduledPresentation == scheduled) return;
    _scheduledPresentation = scheduled;
    final int revision = _presentationRevision;
    final int accepted = _accepted;
    final EbookMixedPage page = _pages[accepted];
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scheduledPresentation == scheduled) _scheduledPresentation = null;
      // 帧后复核：页面还在、代次没变、接受页没变、页对象也没被替换。
      if (!mounted ||
          revision != _presentationRevision ||
          accepted != _accepted ||
          !identical(page, _pages[_accepted])) {
        return;
      }
      // 必须真正停在接受页上（偏差小于千分之一页）才算「居中呈现」。
      final double? visible = _controller.hasClients ? _controller.page : null;
      final bool centered =
          visible != null && (visible - _acceptedIndex).abs() < 0.001;
      widget.onPresented(centered && _pagePresented[_accepted] == true);
    });
    // 后帧确认本身不 setState；从图片首帧回调进入时仍须保证下一帧有机会结算门禁。
    // 图片首帧回调可能发生在帧尾，不主动请求一次视觉更新可能等不到下一帧。
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  /// 当前视图、页列表、首尾哨兵偏移与「是否允许自动翻页」的便捷取值。
  EbookRichView get _view => widget.view;
  List<EbookMixedPage> get _pages => widget.layout.pages.pages;
  int get _leading => widget.layout.previous ? 1 : 0;
  int get _acceptedIndex => _leading + _accepted;
  bool get _autoAllowed =>
      _view.allowAutoAdvance && !_view.inputLocked && !_view.selectionActive;
  bool _valid(int generation) => mounted && generation == _generation;

  /// 首帧前建好 PageController，挂上自动推进监听，并在帧后上报初始位置。
  ///
  /// `keepPage: false` 是刻意的：章节切换时必须由初始页决定位置，
  /// 不能让 PageView 记住上一次的页码，否则换章后会停在错误的一页。
  @override
  void initState() {
    super.initState();
    _accepted = widget.layout.initialPage;
    _controller = PageController(initialPage: _acceptedIndex, keepPage: false);
    // 记录当前自动推进代数，之后只有代数变化才执行推进。
    _advanceRevision = _view.controller.advanceRevision;
    _view.controller.addListener(_advance);
    // 帧后上报初始位置：要等 PageView 真正挂到树上才知道布局是否成立。
    final int generation = _generation;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_valid(generation)) _reportProgrammatic(widget.layout.initialOffset);
    });
  }

  /// 组件更新时处理两类变化：控制器被替换、或发生了明确导航。
  ///
  /// 控制器换人时必须摘掉旧监听再挂新的，否则会同时收到两套推进指令；
  /// 导航代次变化时跳转目标位置；自动翻页进行中却失去权限则取消它。
  @override
  void didUpdateWidget(covariant _MixedPagerHost oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 控制器实例变了：换监听，并同步新的推进代数。
    if (oldWidget.view.controller != _view.controller) {
      oldWidget.view.controller.removeListener(_advance);
      _view.controller.addListener(_advance);
      _advanceRevision = _view.controller.advanceRevision;
    }
    // 明确导航（书签/搜索/目录）优先于自动翻页：直接跳目标位置。
    if (oldWidget.view.navigationRevision != _view.navigationRevision) {
      _queueProgrammatic(_view.targetOffset);
    } else if (_automaticInFlight && !_autoAllowed) {
      // manual pause仅取消自动动画并留在已接受页；最新TTS显式导航由上面的代次优先处理。
      // 注意这里是「取消动画并留在原页」，不是回滚——用户手动暂停时不该被弹回去。
      _cancelAutomatic();
    }
  }

  /// 销毁时撤销呈现资格、作废代次，并摘监听、释放控制器。
  @override
  void dispose() {
    _revokePresentation();
    _generation++;
    _view.controller.removeListener(_advance);
    _controller.dispose();
    super.dispose();
  }

  /// 程序化定位后上报「已接受这一页」，并按页类型修正偏移。
  ///
  /// 图片页没有「页内字符偏移」的概念，统一用它的起始偏移；
  /// 文字页则把传入偏移夹进本页范围内，防止越界到邻页。
  void _reportProgrammatic(int offset) {
    final EbookMixedPage page = _pages[_accepted];
    widget.onAccepted(
      page,
      page.isImage
          ? page.startOffset
          : offset.clamp(page.startOffset, page.endOffset),
    );
    // 上报后还要走一次帧后确认，才能正式开启阅读计时。
    _schedulePresentation();
  }

  // jump产生的PageView通知不属于用户翻页；仅屏蔽对应页，不吞掉下一次真实横滑。
  /// 程序化跳页并屏蔽它引发的那一次「翻页」通知。
  ///
  /// `jumpToPage` 会触发 `onPageChanged`，但这不是用户翻页。
  /// 只屏蔽目标页那一次，且只屏蔽到下一帧为止——
  /// 这样不会吞掉用户紧接着的真实横滑。
  void _jumpRaw(int index) {
    if (!_controller.hasClients) return;
    final int revision = ++_jumpRevision;
    // 记下要忽略的下标，帧后清掉，避免长期屏蔽同一页。
    _ignoredIndex = index;
    _controller.jumpToPage(index);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && revision == _jumpRevision) _ignoredIndex = null;
    });
    _schedulePresentation();
  }

  /// 排队一次程序化跳转：作废当前呈现与在途自动动作，帧后再执行。
  ///
  /// 跳转是「高优先级意图」，必须先把自动翻页、图片推进等全部清零，
  /// 否则跳完之后可能立刻被一个迟到的自动动作再挪走。
  void _queueProgrammatic(int offset) {
    _revokePresentation();
    // 换代：让此前所有在途的翻页/推进决策失效。
    final int generation = ++_generation;
    // 让当前图片页取消它自己的纵向推进。
    _imageKeys[_accepted]?.currentState?.cancelAdvance();
    _automaticInFlight = false;
    _automaticTarget = null;
    _automaticDecision = null;
    _processingIndex = null;
    _turning = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_valid(generation)) return;
      _accepted = widget.layout.pages.pageForOffset(offset);
      _jumpRaw(_acceptedIndex);
      _reportProgrammatic(offset);
      if (mounted) setState(() => _turning = false);
    });
  }

  /// 取消正在进行的自动翻页：撤销呈现资格、作废代次，并把视图弹回已接受页。
  ///
  /// 为什么要换代：取消之后可能还有动画回调在路上，
  /// 代次一变它们就全部失效，不会在取消之后又把页面挪走。
  void _cancelAutomatic() {
    _revokePresentation();
    final int generation = ++_generation;
    _imageKeys[_accepted]?.currentState?.cancelAdvance();
    _automaticInFlight = false;
    _automaticTarget = null;
    _automaticDecision = null;
    _processingIndex = null;
    _turning = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      // 帧后复核代次：期间若有更新的跳转，这次就不再执行。
      if (!_valid(generation)) return;
      _jumpRaw(_acceptedIndex);
      _schedulePresentation();
      setState(() => _turning = false);
    });
  }

  /// PageView 翻页通知的统一入口：区分「被忽略的跳页」「自动翻页」「用户翻页」。
  ///
  /// 三种情况处理完全不同，混在一起会导致位置错乱：
  /// - 程序化跳页引发的通知：直接忽略；
  /// - 自动翻页引发的通知：走自动决策，不再重复请求阅读页权限；
  /// - 用户翻页：先过一遍权限，再真正接受新页。
  void _pageChanged(int index) {
    // 自己跳的页、或还停在已接受页上，都不算翻页。
    if (!mounted || index == _ignoredIndex || index == _acceptedIndex) return;
    // 任何翻页动作都先撤销当前呈现资格，等新页确认呈现后再恢复。
    _revokePresentation();
    // 自动翻页到达目标页：走自动决策分支，避免重复申请位置写入权。
    if (_automaticInFlight && index == _automaticTarget) {
      // 自动动画也只在真实onPageChanged确认一次，不在advance中再次调用Reader。
      _automaticTarget = null;
      _processingIndex = index;
      _automaticDecision = _decideTurn(index, true, _generation);
      return;
    }
    // 正在翻页动画中、输入被锁、或用户正在选字：把视图弹回原页，不接受这次翻页。
    if (_turning || _view.inputLocked || _view.selectionActive) {
      _jumpRaw(_processingIndex ?? _acceptedIndex);
      _schedulePresentation();
      return;
    }
    // 正常用户翻页：换代上锁，再异步决策（要申请位置写入权）。
    final int generation = ++_generation;
    setState(() {
      _turning = true;
      _processingIndex = index;
    });
    unawaited(_manualTurn(index, generation));
  }

  /// 用户手动翻页：执行决策，并在结束后（仍是当前代次时）解锁。
  Future<void> _manualTurn(int index, int generation) async {
    try {
      await _decideTurn(index, false, generation);
    } finally {
      // 只有代次仍然匹配才解锁，否则新一次翻页已经接管，不该被旧请求解开。
      if (_valid(generation)) {
        setState(() {
          _turning = false;
          _processingIndex = null;
        });
      }
    }
  }

  /// 翻页决策：判断目标页是真实页还是跨章哨兵，再决定接受还是回弹。
  ///
  /// 这是整个富文本翻页的核心，顺序不能乱：
  /// 1. 复核代次与自动权限；
  /// 2. 哨兵页 → 交给阅读页处理跨章，然后弹回原页；
  /// 3. 真实页 → 先问阅读页「能不能翻」（取位置写入权）；
  /// 4. 被拒绝 → 弹回原页，绝不修改已保存的位置；
  /// 5. 接受 → 更新已接受页、上报、跳页、排呈现确认。
  Future<void> _decideTurn(int index, bool automatic, int generation) async {
    // 去掉首尾哨兵偏移，得到真实页下标。
    final int pageIndex = index - _leading;
    try {
      // 代次已变或自动权限被收回：直接放弃这次翻页。
      if (!_valid(generation) || (automatic && !_autoAllowed)) return;
      if (pageIndex < 0 || pageIndex >= _pages.length) {
        // 跨章哨兵没有canonical位置，不能先报告-1页或重复取得本章lease。
        // 所以先交给阅读页处理跨章，再把视图弹回已接受页。
        await _view.onCrossChapter(pageIndex < 0, automatic);
        if (_valid(generation)) _jumpRaw(_acceptedIndex);
        return;
      }
      final EbookMixedPage page = _pages[pageIndex];
      // 申请位置写入权：自动翻页只核对开关，手动翻页会真正取 lease。
      final bool accepted = await _view.onBeforePageTurn(
        page.startOffset,
        automatic,
      );
      // 等待期间状态可能变了：代次不符或自动权限被收回，都要放弃。
      if (!_valid(generation)) return;
      if (!accepted || (automatic && !_autoAllowed)) {
        // 被拒绝：把视图弹回原页，保持界面与保存位置一致。
        _jumpRaw(_acceptedIndex);
        return;
      }
      _accepted = pageIndex;
      // 先确认/暂停/取lease，再报告页首；失败路径绝不修改Reader保存的位置。
      // 这是刻意的顺序：先拿到权限再上报，失败时数据库里的位置根本没动过。
      widget.onAccepted(page, page.startOffset);
      _jumpRaw(_acceptedIndex);
      _schedulePresentation();
    } catch (error) {
      // 只有仍是当前代次才提示并回弹，过期请求的错误不打扰用户。
      if (mounted && generation == _generation) {
        _jumpRaw(_acceptedIndex);
        ScaffoldMessenger.maybeOf(context)
            ?.showSnackBar(SnackBar(content: Text('图文翻页失败，已保留原位置：$error')));
      }
    }
  }

  /// 自动推进监听：阅读页发出「推进」请求时执行一次自动翻页。
  ///
  /// 用代数判断是否是新请求，避免同一拍被重复执行；
  /// 执行前复核自动权限、翻页状态与控制器挂载情况。
  void _advance() {
    // 代数没变说明不是新请求，直接返回。
    if (!mounted || _advanceRevision == _view.controller.advanceRevision) {
      return;
    }
    _advanceRevision = _view.controller.advanceRevision;
    // 失去自动权限、正在翻页、或控制器还没挂上，都不能推进。
    if (!_autoAllowed || _turning || !_controller.hasClients) return;
    // 换代上锁，并标记「自动翻页在途」，让翻页通知走自动分支。
    final int generation = ++_generation;
    setState(() {
      _turning = true;
      _automaticInFlight = true;
    });
    unawaited(_advanceOnce(generation));
  }

  /// 执行一次自动推进：图片页先尝试纵向推进，否则翻到下一页。
  ///
  /// 长图页有纵向滚动，自动阅读应该先把这一张长图滚完再翻页；
  /// 图片还在加载时保留这一拍，不要因为还没量到高度就直接跳过。
  Future<void> _advanceOnce(int generation) async {
    try {
      if (_pages[_accepted].isImage) {
        final _EpubImagePageState? image = _imageKeys[_accepted]?.currentState;
        // 正在加载的图片保留这一拍，避免尚未知晓长图高度就被自动跳过。
        if (image == null || await image.advance()) return;
      }
      // 图片推进可能耗时，之后必须重新复核代次与权限。
      if (!_valid(generation) || !_autoAllowed || !_controller.hasClients) {
        return;
      }
      // 已经是本章最后一页且没有下一章：通知阅读页「到章末」并停下。
      if (_accepted == _pages.length - 1 && !widget.layout.next) {
        _view.onChapterEnd();
        return;
      }
      // 设好目标页并动画过去；翻页通知到达后由自动分支确认接受。
      _automaticTarget = _acceptedIndex + 1;
      _automaticDecision = null;
      await _controller.animateToPage(
        _automaticTarget!,
        duration: const Duration(milliseconds: 300),
        curve: Curves.easeInOut,
      );
      final Future<void>? decision = _automaticDecision;
      if (decision != null) await decision;
    } catch (error) {
      // 自动推进失败只在仍是当前代次时提示；换代说明已经翻到别的页，旧错误不再相关。
      if (mounted && generation == _generation) {
        _jumpRaw(_acceptedIndex);
        ScaffoldMessenger.maybeOf(context)
            ?.showSnackBar(SnackBar(content: Text('图文自动推进失败：$error')));
      }
    } finally {
      // 无论推进成败都要解除翻页锁；换代后由新页面自己管理状态，不再写旧页。
      if (_valid(generation)) {
        setState(() {
          _turning = false;
          _automaticInFlight = false;
          _automaticTarget = null;
          _automaticDecision = null;
          _processingIndex = null;
        });
      }
    }
  }

  /// 图片页被用户纵向拖动时调用：取消在途的自动推进，并把位置控制权交还用户。
  ///
  /// 必须在本地先取消自动动画，不能等阅读页异步 pause 返回：
  /// 那段等待窗口里旧自动动作可能已经把页面推走了，用户会看到自己刚拖的位置被抢回。
  void _imageDragged() {
    // 本地先取消旧动画，Reader异步pause的返回不能给旧自动操作继续前进的窗口。
    if (_automaticInFlight) _cancelAutomatic();
    // 通知阅读页「用户接管了位置」，让它暂停自动阅读并保存新位置。
    _view.onUserScroll();
  }

  /// 翻页视图：首尾各可能插一个跨章哨兵页，中间是真实页。
  ///
  /// `itemCount` 的三个组成部分：
  /// `_leading`（是否有上一章）+ 本章实际页数 + 是否还有下一章。
  /// 滚动在翻页动画中、输入被锁、或用户选字时被禁用，避免手势与动画互相抢。
  @override
  Widget build(BuildContext context) => PageView.builder(
    controller: _controller,
    scrollDirection: Axis.horizontal,
    physics: _turning || _view.inputLocked || _view.selectionActive
        ? const NeverScrollableScrollPhysics()
        : const ClampingScrollPhysics(),
    itemCount: _leading + _pages.length + (widget.layout.next ? 1 : 0),
    onPageChanged: _pageChanged,
    itemBuilder: (BuildContext context, int index) {
      final int pageIndex = index - _leading;
      // 负数下标 = 上一章哨兵页：本身没有正文，只作为「再往前翻」的触发器。
      if (pageIndex < 0) {
        return const Center(
          child: Text('返回上一章末页', textAlign: TextAlign.center),
        );
      }
      // 超出页数 = 下一章哨兵页，同理。
      if (pageIndex >= _pages.length) {
        return const Center(child: Text('进入下一章', textAlign: TextAlign.center));
      }
      final EbookMixedPage page = _pages[pageIndex];
      if (!page.isImage) {
        // 文字子树将在本帧呈现；资格只在帧后且页已接受、居中时发布。
        // 这里先乐观上报「已呈现」，真正的门禁由 _schedulePresentation 的帧后确认把关。
        _pagePresentation(pageIndex, page, true);
      }
      return Column(
        children: <Widget>[
          Expanded(
            child: Padding(
              padding: EdgeInsets.all(widget.layout.margin),
              child: page.isImage
                  // 图片页：用 GlobalKey 让宿主能直接操作它的纵向滚动状态。
                  ? _EpubImagePage(
                      key: _imageKeys.putIfAbsent(
                        pageIndex,
                        () => GlobalKey<_EpubImagePageState>(),
                      ),
                      fileName: _view.fileName,
                      block: page.imageBlock!,
                      onUserScroll: _imageDragged,
                      onPresented: (bool value) =>
                          _pagePresentation(pageIndex, page, value),
                    )
                  // 文字页：左上对齐，行高与排版时使用的样式保持一致。
                  : SizedBox.expand(
                      child: Align(
                        alignment: Alignment.topLeft,
                        child: EbookSelectableText(
                          text: page.text,
                          startOffset: page.startOffset,
                          style: widget.layout.pages.textStyle,
                          locale: widget.layout.pages.locale,
                          annotations: _view.annotations,
                          styles: page.styles,
                          searchHit: _view.searchHit,
                          clearRevision: _view.clearRevision,
                          onSelection: _view.onSelection,
                          onAnnotate: _view.onAnnotate,
        onTranslate: _view.onTranslate,
                        ),
                      ),
                    ),
            ),
          ),
          // 非全屏时才显示这层全屏遮罩；全屏下不留空白层。
          if (!widget.layout.fullscreen)
            SizedBox(
              height: _MixedPagerHost.footerHeight,
              child: Center(
                child: Text(
                  page.isImage
                      ? '图片 第${pageIndex + 1}/${_pages.length}页·上下查看，左右翻页'
                      : '文字 第${pageIndex + 1}/${_pages.length}页·左右翻页',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textScaler: TextScaler.noScaling,
                  style: TextStyle(fontSize: 12, color: _view.style.color),
                ),
              ),
            ),
        ],
      );
    },
  );
}
// #endregion

// #region 独立图片页、本地元数据及受限解码
// 元数据先读尺寸再决定解码上限，避免为长图先分配原始巨像素位图。
class _LocalImageData {
  /// 构造：isSvg 为真时表示这是矢量图，尺寸来自 SVG 声明而非位图解码。
  const _LocalImageData(
    this.bytes,
    this.width,
    this.height, {
    this.isSvg = false,
  });
  final Uint8List bytes;
  final int width, height;

  /// 是否为 SVG 矢量图；位图为 false。
  final bool isSvg;
}

/// 单张 EPUB 图片页：负责解码、纵向滚动与「已呈现」上报。
///
/// 图片和文字的关键差别是长图可以纵向滚动，
/// 所以自动阅读推进时要先把这张图滚完再翻页。
class _EpubImagePage extends StatefulWidget {
  const _EpubImagePage({
    super.key,
    required this.fileName,
    required this.block,
    required this.onUserScroll,
    this.onPresented,
  });
  final String fileName;

  /// 本页对应的图片块（含包内路径）。
  final EbookRichBlock block;

  /// 用户纵向拖动图片时回调，用来把位置控制权交还用户。
  final VoidCallback onUserScroll;

  // 首帧资格与原 _loading 自动推进语义分离，不改变图片滚动/自动推进行为。
  /// 图片是否已解码并呈现在屏幕上；与「是否加载中」是两件事。
  final ValueChanged<bool>? onPresented;

  /// 创建图片页状态；滚动控制器与解码缓存都活在下面那个 State 里。
  @override
  State<_EpubImagePage> createState() => _EpubImagePageState();
}

/// 单张 EPUB 图片页的状态：负责解码、纵向滚动与「已呈现」上报。
///
/// 图片和文字的关键差别：图片有纵向滚动（长图），所以「呈现」不仅要解码完成，
/// 还要在屏幕上看得到；自动阅读推进时也要先把长图滚完再翻页。
class _EpubImagePageState extends State<_EpubImagePage> {
  // 长图纵向滚动控制器。
  final ScrollController _scroll = ScrollController();
  // 当前图片的解码 Future；null 表示这一块没有可用本地图片。
  late Future<_LocalImageData>? _data = _load();
  // 是否还在解码、是否已经通知过用户拖动。
  bool _loading = true, _userDragNotified = false;
  // 是否已经真实呈现（用于避免重复上报同一状态）。
  bool _contentPresented = false;
  // 解码代次与身份：换图后旧解码结果不能恢复新的呈现资格。
  int _decodeRevision = 0;
  (Future<_LocalImageData>?, int, int)? _decodeIdentity;

  /// 上报呈现状态，状态没变就不重复通知父级。
  void _presented(bool value) {
    if (_contentPresented == value) return;
    _contentPresented = value;
    widget.onPresented?.call(value);
  }

  /// 作废当前解码结果与呈现资格。
  ///
  /// 换图、重排、销毁时都要调用：否则旧图片解码完成后可能把
  /// 「已呈现」错误地标到新图片上。
  void _invalidateDecodedPresentation() {
    _decodeRevision++;
    _decodeIdentity = null;
    _presented(false);
  }

  /// 开始加载本页图片。
  ///
  /// 安全边界：只接受包内相对路径。空路径、协议相对地址（`//host/x`）、
  /// 以及任何带 scheme 的地址（http、file、data 等）一律拒绝，
  /// 保证阅读器**永远不会去下载网络图片**。
  Future<_LocalImageData>? _load() {
    // 每次（重）加载都先作废上一次的解码资格。
    _invalidateDecodedPresentation();
    final String? path = widget.block.imagePath;
    final bool inlineSvg = path != null && path.startsWith(inlineSvgPathPrefix);
    // 仓库再次校验包内路径和大小；UI也拒绝所有scheme及协议相对地址，绝不下载网络图。
    // 内嵌 SVG 伪路径不是网络地址，单独放行后由本地解码函数还原源码字节。
    if (path == null ||
        path.isEmpty ||
        (!inlineSvg &&
            (path.startsWith('//') ||
                (Uri.tryParse(path)?.hasScheme ?? true)))) {
      _loading = false;
      return null;
    }
    _loading = true;
    return _readImage(path);
  }

  /// 真正读取并解码图片：先从书籍包里取字节，再交给 Flutter 解码。
  ///
  /// 解码前校验宽高必须为正：损坏的图片文件可能解出 0×0，
  /// 直接交给渲染层会得到一张看不见的图，用户会以为图片丢了。
  Future<_LocalImageData> _readImage(String path) async {
    final bool inlineSvg = path.startsWith(inlineSvgPathPrefix);
    final Uint8List bytes;
    // 内嵌 SVG 伪路径直接还原序列化源码，不访问 EPUB 压缩包；普通图片仍走仓库按路径读取。
    if (inlineSvg) {
      final Uint8List? decoded = decodeInlineSvgPath(path);
      // 伪路径损坏说明缓存不可信，抛出格式错误由外层显示占位与重试。
      if (decoded == null) throw const FormatException('内嵌 SVG 图片数据损坏');
      bytes = decoded;
    } else {
      bytes = await EbookRepository.loadEpubImage(widget.fileName, path);
    }
    // SVG 是矢量图：包内 .svg 与内嵌 SVG 伪路径都没有位图头，交给 SVG 渲染器按声明尺寸处理。
    if (inlineSvg || path.toLowerCase().endsWith('.svg')) {
      final _LocalImageData? svg = _readSvg(bytes);
      // SVG 解析失败时抛出格式错误，由外层降级为占位提示。
      if (svg == null) throw const FormatException('SVG 图片解析失败');
      return svg;
    }
    final ui.ImmutableBuffer buffer = await ui.ImmutableBuffer.fromUint8List(
      bytes,
    );
  ui.ImageDescriptor? descriptor;
  try {
    // 先让 Flutter 解析图片头拿到真实尺寸；坏字节会在这里抛异常，由外层降级为占位。
    descriptor = await ui.ImageDescriptor.encoded(buffer);
    if (descriptor.width <= 0 || descriptor.height <= 0) {
      // 尺寸非正说明图片数据无效，不能拿去做解码尺寸计算。
      throw const FormatException('图片尺寸无效');
      }
      return _LocalImageData(bytes, descriptor.width, descriptor.height);
    } finally {
      descriptor?.dispose();
      buffer.dispose();
    }
  }

  /// 解析 SVG 字节并取出声明尺寸；解析失败或根元素不是 svg 时返回 null。
  ///
  /// 用 XML 解析器读取属性而不再用正则猜引号顺序：单引号、换行属性、无单位或 px 的
  /// width/height 以及 viewBox 都能正确识别；真正的绘制仍交给 flutter_svg。
  _LocalImageData? _readSvg(Uint8List bytes) {
    try {
      // EPUB 的 SVG 以 UTF-8 为主；容错解码避免单个坏字节让整张矢量图无法显示。
      String text = utf8.decode(bytes, allowMalformed: true);
      // 去掉可能存在的 BOM，XML 解析器要求文档以 < 或空白开始。
      if (text.startsWith('\uFEFF')) text = text.substring(1);
      final XmlDocument document = XmlDocument.parse(text);
      final XmlElement root = document.rootElement;
      // 只接受根元素是 svg（允许命名空间前缀），避免把任意 XML 当成矢量图。
      if (root.name.local.toLowerCase() != 'svg') return null;
      double width = _svgLength(root.getAttribute('width'));
      double height = _svgLength(root.getAttribute('height'));
      // width/height 缺失、是百分比或只有一方可用时，用 viewBox 的宽高作为显示比例。
      if (width <= 0 || height <= 0) {
        final List<double>? box = _svgViewBox(root.getAttribute('viewBox'));
        if (box != null) {
          width = box[0];
          height = box[1];
        }
      }
      // 两者都拿不到时按 4:3 兜底，至少让图能显示出来。
      if (width <= 0 || height <= 0) {
        width = 4;
        height = 3;
      }
      return _LocalImageData(
        bytes,
        math.max(1, width.round()),
        math.max(1, height.round()),
        isSvg: true,
      );
    } catch (_) {
      // 不是合法 XML 或不是 SVG 时按解析失败处理，由外层降级为占位提示。
      return null;
    }
  }

  /// 读取 SVG 的绝对长度值：支持无单位数字与 px；百分比等相对单位返回 0 交给 viewBox。
  double _svgLength(String? raw) {
    final String value = (raw ?? '').trim();
    // 空值无法确定尺寸，返回 0 表示未知。
    if (value.isEmpty) return 0;
    final String normalized = value.toLowerCase().endsWith('px')
        ? value.substring(0, value.length - 2).trim()
        : value;
    // 带 %、em、pt 等相对单位的值不能直接当像素使用，返回 0 交给 viewBox。
    if (RegExp(r'[a-z%]', caseSensitive: false).hasMatch(normalized)) return 0;
    final double parsed = double.tryParse(normalized) ?? 0;
    // 负数或 0 对 SVG 显示无意义，按未知处理。
    return parsed > 0 ? parsed : 0;
  }

  /// 解析 viewBox 的宽高（第 3、4 个数）；格式不合法或尺寸非正时返回 null。
  List<double>? _svgViewBox(String? raw) {
    final List<String> parts = (raw ?? '')
        .trim()
        .split(RegExp(r'[\s,]+'))
        .where((String part) => part.isNotEmpty)
        .toList();
    // viewBox 固定四个数；缺少或多余都按无法识别处理。
    if (parts.length != 4) return null;
    final double width = double.tryParse(parts[2]) ?? 0;
    final double height = double.tryParse(parts[3]) ?? 0;
    // viewBox 的宽高必须为正，否则回退到默认 4:3。
    if (width <= 0 || height <= 0) return null;
    return <double>[width, height];
  }

  // 图片自身拥有纵向Controller，只在State真正卸载时释放，横翻宿主不代为dispose。
  @override
  void dispose() {
    _invalidateDecodedPresentation();
    _scroll.dispose();
    super.dispose();
  }

  // 返回true表示本拍仍停留图片：未加载完或刚推进0.9视口；到底后下一拍才左右换页。
  Future<bool> advance() async {
    if (_loading) return true;
    if (!_scroll.hasClients) return false;
    final ScrollPosition position = _scroll.position;
    if (position.pixels >= position.maxScrollExtent - 1) return false;
    final double target = math.min(
      position.maxScrollExtent,
      position.pixels + position.viewportDimension * 0.9,
    );
    await _scroll.animateTo(
      target,
      duration: const Duration(milliseconds: 350),
      curve: Curves.easeInOut,
    );
    return true;
  }

  // 停在当前纵向位置，不把用户正在拖动的图退回顶部，也不触发手动滚动回调。
  void cancelAdvance() {
    if (_scroll.hasClients) _scroll.jumpTo(_scroll.offset);
  }

  /// 图片页布局：按可用尺寸解码并按比例显示，解码未完成时显示占位。
  ///
  /// 可用区域非正时直接收缩为空白，并作废呈现资格——
  /// 这种尺寸下解码出来的图必然是 0 尺寸，不该被当作「已呈现」。
  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (BuildContext context, BoxConstraints constraints) {
      // 可用宽高非正（还没拿到尺寸）：直接收缩，并作废呈现资格。
      // 这种尺寸解码出来是 0×0 的图，不能被当成「已呈现」。
      if (constraints.maxWidth <= 0 || constraints.maxHeight <= 0) {
        _invalidateDecodedPresentation();
        return const SizedBox.shrink();
      }
      // 图片数据还没开始/没准备：显示占位（有限度地用替代文字）。
      // 注意这里也作废呈现资格，因为图根本没解出来。
      if (_data == null) {
        _invalidateDecodedPresentation();
        return Center(
          child: _placeholder(
            widget.block.imageAlt.isEmpty
                ? '不支持或无效的本地图片'
                : widget.block.imageAlt,
          ),
        );
      }
      return FutureBuilder<_LocalImageData>(
        future: _data,
        builder:
            (BuildContext context, AsyncSnapshot<_LocalImageData> snapshot) {
              // 解码中：标记为加载态并上报「未呈现」，免得自动阅读以为这页看完了。
              _loading = snapshot.connectionState != ConnectionState.done;
              if (_loading) _presented(false);
              // 解码失败：给出原因与「重试图片」按钮，让用户可以就地重试。
              if (snapshot.hasError) {
                _invalidateDecodedPresentation();
                return Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Flexible(child: _placeholder('图片读取失败：${snapshot.error}')),
                      TextButton(
                        onPressed: () => setState(() => _data = _load()), // 重试时重新读取这张图
                        child: const Text('重试图片'),
                      ),
                    ],
                  ),
                );
              }
              // 既没出错也没数据（刚挂载那一瞬间）：显示转圈。
              if (!snapshot.hasData) {
                _invalidateDecodedPresentation();
                return const Center(child: CircularProgressIndicator());
              }
              final _LocalImageData data = snapshot.data!;
              final double width = constraints.maxWidth;
              // 高度按原图比例算：长图就是高，不压缩成方形缩略图。
              final double height = width * data.height / data.width;
              final double physicalWidth = math.min(
                2048,
                width * MediaQuery.devicePixelRatioOf(context),
              );
              // 宽按物理屏幕且<=2048；高<=8192、总量<=8M像素，双尺寸按同一比例缩放。
              // 显示高度仍取原图比例，解码采样不会把长图挤成一屏或截去下面内容。
              final double scale = math.min(
                1,
                math.min(
                  physicalWidth / data.width,
                  math.min(
                    8192 / data.height,
                    math.sqrt(8 * 1024 * 1024 / (data.width * data.height)),
                  ),
                ),
              );
              final int cacheWidth = math.max(1, (data.width * scale).floor());
              final int cacheHeight = math.max(
                1,
                (data.height * scale).floor(),
              );
              final (Future<_LocalImageData>?, int, int) decodeIdentity = (
                _data,
                cacheWidth,
                cacheHeight,
              );
              if (_decodeIdentity != decodeIdentity) {
                // 字节源或采样尺寸改变需等新 Image 首帧，旧帧/旧 error 不能复活资格。
                _invalidateDecodedPresentation();
                _decodeIdentity = decodeIdentity;
              }
              final int decodeRevision = _decodeRevision;
              return NotificationListener<ScrollNotification>(
                onNotification: (ScrollNotification notification) {
                  if (notification.metrics.axis != Axis.vertical) return false; // 只处理纵向滚动手势
                  if (notification is ScrollStartNotification || // 起止滚动时清掉拖动标记
                      notification is ScrollEndNotification) {
                    _userDragNotified = false;
                  }
                  if (notification is ScrollUpdateNotification && // 用户主动拖动时上报一次
                      notification.dragDetails != null &&
                      (notification.scrollDelta ?? 0).abs() > 0 &&
                      !_userDragNotified) {
                    _userDragNotified = true;
                    widget.onUserScroll();
                  }
                  return false;
                },
                child: SingleChildScrollView(
                  controller: _scroll,
                  scrollDirection: Axis.vertical,
                  physics: const ClampingScrollPhysics(),
                  child: ConstrainedBox(
                    constraints: BoxConstraints(
                      minHeight: constraints.maxHeight,
                    ),
                    child: Center(
                      child: data.isSvg
                          // SVG 是矢量图：按声明尺寸直接绘制，不需要位图采样。
                          ? SvgPicture.memory(
                              data.bytes,
                              width: width,
                              height: height,
                              fit: BoxFit.fill,
                              semanticsLabel: widget.block.imageAlt.isEmpty
                                  ? '本地矢量插图'
                                  : widget.block.imageAlt,
                              placeholderBuilder: (BuildContext context) =>
                                  const Center(
                                    child: CircularProgressIndicator(),
                                  ),
                              imageBuilder:
                                  (BuildContext context, Widget child) {
                                    // SVG 成功解析后下一帧才上报已呈现，自动阅读据此继续翻页。
                                    WidgetsBinding.instance.addPostFrameCallback(
                                      (_) {
                                        if (mounted &&
                                            decodeRevision == _decodeRevision) {
                                          _presented(!_loading);
                                        }
                                      },
                                    );
                                    return child;
                                  },
                              errorBuilder:
                                  (
                                    BuildContext context,
                                    Object error,
                                    StackTrace stack,
                                  ) {
                                    // 解析失败只作废当前这代图的呈现资格，并退回带原因的占位。
                                    if (mounted &&
                                        decodeRevision == _decodeRevision) {
                                      _invalidateDecodedPresentation();
                                    }
                                    return _placeholder('无法解码图片：$error');
                                  },
                            )
                          : Image.memory(
                        data.bytes,
                        width: width,
                        height: height,
                        // 容器已按原图比例width-fit；fill仅消除解码整数取整的比例误差，
                        // 不让fitWidth依据采样后比例偷偷裁掉极长图的顶部或底部。
                        fit: BoxFit.fill,
                        cacheWidth: cacheWidth,
                        cacheHeight: cacheHeight,
                        semanticLabel: widget.block.imageAlt.isEmpty
                            ? '本地插图'
                            : widget.block.imageAlt,
                        frameBuilder:
                            (
                              _,
                              Widget child,
                              int? frame,
                              bool synchronouslyLoaded,
                            ) {
                              if (mounted && // 同一代次才恢复呈现资格
                                  decodeRevision == _decodeRevision) {
                                _presented(
                                  !_loading &&
                                      (synchronouslyLoaded || frame != null),
                                );
                              }
                              return child;
                            },
    errorBuilder: (_, Object error, StackTrace? stack) {
      // 解码失败时作废旧「已呈现」资格；换代后的错误属于别的图，不再影响当前页。
      if (mounted && decodeRevision == _decodeRevision) {
                            _invalidateDecodedPresentation();
                          }
                          return _placeholder('无法解码图片：$error');
                        },
                      ),
                    ),
                  ),
                ),
              );
            },
      );
    },
  );

  /// 图片不可用时的占位提示（解码失败、路径不安全、正在加载等）。
  ///
  /// 统一用行内说明而不是整页错误：一张图挂了不该影响这一章其余内容。
  Widget _placeholder(String text) => Padding(
    padding: const EdgeInsets.all(16),
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        const Icon(Icons.image_not_supported_outlined),
        const SizedBox(height: 8),
        Text(
          text,
          textAlign: TextAlign.center,
          maxLines: 5,
          overflow: TextOverflow.ellipsis,
        ),
      ],
    ),
  );
}
// #endregion
