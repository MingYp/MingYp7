// ─────────────────────────────────────────────────────────────
// 职责：TXT与EPUB文字左右分页、图片独占页内竖向查看、选字批注和字符续读。
// 对外入口：ReaderPage；后台朗读只调用speech client，不随Reader离开而停止。
// 取舍：文字锚点唯一使用canonical UTF16；reader写入必须带lease epoch，朗读本书
//       playing时只跟随后台，不保存/抢lease。手动跳转先暂停/seek再取得reader lease。
//       PagerHost仍以布局快照key重建，只在State.dispose释放控制器；全屏保持SafeArea。
//       退出各异步边界复核原路由isCurrent，绝不误pop后来覆盖的响铃页。
//       自动阅读使用路由实时状态；用户确认后下一帧调度，返回前台不擅自解除暂停。
//       正文停留统计独立门禁：仅resumed、当前路由、已显示正文；前台同时朗读仍计停留，
//       不独立累计或额外叠加朗读时间，后台朗读不计；
//       不将前台停留解释为真实阅读量，退出/遮挡收尾不动位置与已读状态。
// ─────────────────────────────────────────────────────────────

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'ebook_annotations_page.dart';
import 'ebook_disk_cache.dart' show EbookReaderChapter;
import 'ebook_domain.dart';
import 'ebook_reader_document.dart';
import 'ebook_compatibility_page.dart';
import 'ebook_features.dart';
import 'ebook_models.dart';
import 'ebook_navigation_pages.dart';
import 'ebook_opening_text.dart';
import 'ebook_pagination.dart';
import 'ebook_reader_settings.dart';
import 'ebook_text_rules_domain.dart';
import 'ebook_reading_controller.dart';
import 'ebook_reading_statistics_page.dart';
import 'ebook_repository.dart';
import 'ebook_rich_view.dart';
import 'ebook_speech_client.dart';
import 'ebook_translation_dialog.dart';
import 'ebook_word_translate_service.dart';
import 'ebook_speech_controls.dart';

/// 单书阅读入口；只读最新数据库和全局偏好，不修改手动已读状态。
class ReaderPage extends StatefulWidget {
  /// 路由仅传书籍身份，不传陈旧进度。
  const ReaderPage({super.key, required this.bookId, this.initialAnnotationId});

  /// 当前私有书籍id。
  final int bookId;

  /// 跨书批注入口仅携带稳定身份，真实范围由本次读取重新确认。
  final int? initialAnnotationId;

  /// 创建阅读页状态；正文、分页、自动翻页与统计的所有状态都活在下面那个 State 里。
  @override
  State<ReaderPage> createState() => _ReaderPageState();
}

// #region 加载、生命周期与位置所有权
/// 单本书的阅读页状态：加载正文、维护分页与位置、驱动自动翻页与停留统计。
///
/// 这个类承担三件事，且必须保持它们的边界清晰：
/// 1. **位置所有权**——当前章节/页/字符偏移只在读取落定后生效，中途换书或跳章要整体换代；
/// 2. **可见性门禁**——只有真正展示正文时才计时阅读，后台、被遮挡、选字、朗读接管都要冻结；
/// 3. **全屏与工具栏**——默认全屏沉浸，工具栏是浮层不占布局，否则一浮现就重排分页跳页。
class _ReaderPageState extends State<ReaderPage> with WidgetsBindingObserver {
  bool _initialAnnotationConsumed = false;
  final EbookSpeechClient _speech = EbookSpeechClient.instance;
  final EbookRichController _richController = EbookRichController();
  BookMeta? _book;
  EbookReaderDocument? _document;
  // 目录与进度只看标题、长度。当前页所需的正文由会话单独读取。
  List<EbookChapterInfo> get _chapters =>
      _document?.chapters ?? const <EbookChapterInfo>[];
  List<EbookChapter>? _legacyChapters;
  List<EbookAnnotation> _annotations = <EbookAnnotation>[];
  BookMeta? _pendingLegacy;
  EbookReaderSettings _settings = const EbookReaderSettings();
  int _chapter = 0, _page = 0, _anchorOffset = 0;
  bool _pendingLastPage = false,
      _hasResolvedPosition = false,
      _richReady = false;
  _ReaderLayout? _layout;
  (int, int, Size, TextStyle, Locale?, BookMeta?)? _queuedLayout;
  int _generation = 0, _loadRevision = 0, _richNavigationRevision = 0;
  int? _positionEpoch;
  int? _latestRichOffset;
  int _manualLeaseRevision = 0;
  // 阅读页默认全屏：系统栏隐藏、上下工具栏只在点屏幕中间时才浮现。
  bool _fullscreen = true,
      _coverExitScheduled = false,
      _leaving = false,
      _allowPop = false,
      _exitTransition = false;
  // 全屏下工具栏是否浮出；默认隐藏，点屏幕中间切换。
  bool _chrome = false;
  // 单击判定用：按下位置与时刻，移动或超时就当作滑动/长按，不切换工具栏。
  Offset? _tapDown;
  int _tapDownMs = 0;
  bool _settingsBusy = false,
      _bookmarkBusy = false,
      _navigating = false,
      _manualBusy = false;
  bool _selectionActive = false, _annotationBusy = false;
  // 取词翻译进行中标记：避免并发弹出多个译文弹窗。
  bool _translationBusy = false;
  int _clearRevision = 0;
  Future<bool>? _selectionPause;
  EbookSearchHit? _searchHit;
  String? _error, _lastSpeechMessage;
  DateTime? _lastSaveErrorAt;
  Timer? _autoTimer;
  bool _autoEnabled = false, _autoPaused = false, _autoTurning = false;
  double _autoSeconds = 5;
  int _autoRevision = 0;
  bool _appActive = true;
  // 音量键翻页：递增代次 + 方向，由 PagerHost 检测后动画翻页。
  int _volumeTurnRevision = 0;
  int _volumeTurnDirection = 0;
  ModalRoute<void>? _readerRoute;
  bool _wasSpeechPlayingHere = false;
  // 停留统计独立于自动翻页和位置 lease；只在真正展示正文的帧后取得计时所有权。
  EbookReadingTracker? _reading;
  bool _readingBodyVisible = false;
  bool _readingRichPresented = false;
  bool _readingSyncScheduled = false;

  /// 按当前真实状态更新「是否在阅读」的判定，交给停留统计决定计时还是冻结。
  ///
  /// 这里把一堆条件全列出来而不偷懒，是因为随便漏一个都会让统计虚高：
  /// 页面已销毁、正在离开、应用进后台、路由被弹窗盖住、正文没真正展示、
  /// 有错误、书还没加载、章节为空、位置还没落定、待迁移的旧书未处理完，
  /// 或者富文本模式下首帧还没呈现——任何一种情况都不该计入阅读时长。
  void _syncReading() {
    final BookMeta? book = _book;
    // 第一次有书对象时才创建统计器；书还没读到就没法记统计。
    if (book != null) {
      _reading ??= EbookReadingTracker(
        bookId: widget.bookId,
        title: book.title,
        onWarning: (String warning) {
          // 统计异常只记日志并轻提示，绝不因为它打断阅读。
          debugPrint(warning);
          if (mounted) _message(warning);
        },
      );
    }
    // 只有全部条件都满足才算「正在阅读」。
    _reading?.setVisible(
      mounted &&
          !_leaving &&
          _appActive &&
          _routeVisible &&
          _readingBodyVisible &&
          _error == null &&
          book != null &&
          _chapters.isNotEmpty &&
          _hasResolvedPosition &&
          _pendingLegacy == null &&
          // 富文本模式要求首帧已呈现；普通分页模式要求布局已算好。
          (_isRich ? _richReady && _readingRichPresented : _layout != null),
    );
  }

  // build 仅提交帧后门禁；生命周期和路由遮挡则同步冻结，不能等下一次计时拍。
  void _scheduleReadingSync() {
    if (_readingSyncScheduled) return;
    _readingSyncScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _readingSyncScheduled = false;
      if (mounted) _syncReading();
    });
    // 正文首帧通知可能来自帧后，不重绘父子树也要确保下一帧能执行门禁同步。
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  /// 打开本书的阅读统计页。
  ///
  /// 进去之前先把当前这段停留时间落盘并停止计时，否则统计页显示的
  /// 会是「还没算上刚才这几分钟」的旧数字；回来后重新开始计时。
  Future<void> _readingStatistics() async {
    // 正在离开或页面已被遮挡时不打开，避免把统计页压在另一个页面上。
    if (_leaving || !_routeVisible) return;
    // 阅读统计页期间不算阅读：暂停自动翻页并冻结计时。
    _pauseAuto();
    _reading?.setVisible(false);
    // 把累积的停留时间刷进数据库，让统计页读到最新值。
    await _reading?.flush();
    // 等待期间状态可能已经变了，再复核一次。
    if (!mounted || _leaving || !_routeVisible) return;
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => EbookReadingStatisticsPage(bookId: widget.bookId),
      ),
    );
    // 回到阅读页后重新评估可见性，恢复计时。
    if (mounted) _scheduleReadingSync();
  }

  // 保存路由身份而非build时的可见性快照；弹窗pop的Future会早于依赖重建完成，
  // 此时必须读取Navigator的实时isCurrent，不能把已返回的阅读页仍判成被遮挡。
  bool get _routeVisible => _readerRoute?.isCurrent ?? true;

  // 自动动作每次执行前与动画完成后都复核，后台/选字/朗读接管不能继续翻旧页。
  bool get _canAutoAdvance =>
      _autoEnabled &&
      !_autoPaused &&
      !_selectionActive &&
      !_manualBusy &&
      !_leaving &&
      _appActive &&
      _routeVisible &&
      !_speech.state.playing &&
      _hasResolvedPosition;

  /// 是否走富文本（EPUB）渲染路径；TXT 走普通分页路径。
  bool get _isRich => _book?.format == 'epub';

  /// 朗读是否正在读**这本书**。
  ///
  /// 必须连书一起判断：朗读服务是全局的，别的书在播时不能算「本书正在朗读」，
  /// 否则自动翻页会被一部不相干的书永久暂停。
  bool get _speechPlayingHere =>
      _speech.state.playing && _speech.state.isForBook(widget.bookId);

  /// 当前阅读位置：章节序号 + 章节内字符偏移。
  /// 页码是排版结果，换字号或换屏宽就会变，所以位置以字符偏移为准。
  EbookLocation get _location =>
      EbookLocation(chapterIndex: _chapter, offset: _anchorOffset);

  /// 当前章节的批注列表，用于在正文上叠加标记。
  List<EbookAnnotation> get _chapterAnnotations => _annotations
      .where((EbookAnnotation a) => a.chapterIndex == _chapter)
      .toList();

  /// 落在当前章节的搜索命中；在别的章节就返回 null，避免高亮错位。
  EbookSearchHit? get _chapterHit =>
      _searchHit?.chapterIndex == _chapter ? _searchHit : null;

  /// 首帧前注册生命周期与朗读监听，并立刻进入默认全屏、开始加载正文。
  ///
  /// 生命周期先取一次真实值：初始化时如果应用已在后台，
  /// 不能乐观地当成前台，否则阅读统计会凭空多算一段。
  @override
  void initState() {
    super.initState();
    // 只有明确 resumed 才计时；初始化不能把未知或后台生命周期当作前台。
    _appActive =
        WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
    WidgetsBinding.instance.addObserver(this);
    // 音量键翻页：注册硬件按键监听，卸载时移除。
    HardwareKeyboard.instance.addHandler(_onHardwareKey);
    _speech.addListener(_speechChanged);
    // 默认全屏要与系统栏状态一致：进入就切沉浸式，退出时统一恢复。
    unawaited(_enterFullscreenMode());
    // 屏幕常亮：按加载出的设置应用，进入阅读页时开启，离开时恢复。
    unawaited(_load());
  }

  /// 按设置保持/恢复屏幕常亮；失败只记日志，不影响阅读本身。
  Future<void> _applyKeepAwake(bool enabled) async {
    try {
      // 通过原生通道设置窗口常亮标志（Flutter 框架无跨版本稳定 API）。
      await const MethodChannel('com.love.mingyp/keep_awake').invokeMethod<void>(
        'set',
        <String, Object?>{'enabled': enabled},
      );
    } catch (error) { // 常亮设置失败只记日志，不影响阅读
      debugPrint('电子书屏幕常亮设置失败：$error');
    }
  }

  /// 硬件按键回调：仅在设置开启且前台阅读时，把音量上/下键转成翻页请求。
  bool _onHardwareKey(KeyEvent event) {
    // 未开启音量键翻页、页面不在前台或正在离页时不处理。
    if (!_settings.volumeKeyPaging || !_appActive || _leaving) {
      return false;
    }
    // 只响应按下事件，长按重复不重复翻页。
    if (event is! KeyDownEvent) return false;
    final int direction = switch (event.logicalKey) {
      LogicalKeyboardKey.audioVolumeUp => 1, // 音量上键向前翻页
      LogicalKeyboardKey.audioVolumeDown => -1, // 音量下键向后翻页
      _ => 0, // 非音量键不处理
    };
    // 非音量键不处理。
    if (direction == 0) return false;
    setState(() { // 按方向递增翻页代次
      _volumeTurnDirection = direction;
      _volumeTurnRevision++;
    });
    // 已消费本次按键，避免系统继续传播。
    return true;
  }

  // 进入沉浸式；失败只记日志，不影响阅读本身。
  Future<void> _enterFullscreenMode() async {
    try {
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    } catch (error) {
      debugPrint('电子书进入全屏失败：$error');
    }
  }

  // 点屏幕中间切换工具栏；左右两侧留给翻页，避免点一下既翻页又弹工具栏。
  void _toggleChrome() {
    if (_leaving || _selectionActive) return;
    setState(() => _chrome = !_chrome);
  }

  // 记录按下位置，供抬起时判定是不是「中间轻点」。
  void _onPointerDown(PointerDownEvent event) {
    _tapDown = event.localPosition;
    _tapDownMs = DateTime.now().millisecondsSinceEpoch;
  }

  // 抬起时校验：位置落在中部纵向区域、横向中间三分之一，且按下没超过 400ms。
  void _onPointerUp(PointerUpEvent event, Size size) {
    final Offset? down = _tapDown;
    _tapDown = null;
    if (down == null) return;
    // 移动超过 20 逻辑像素视为拖动（换页/选字），不触发工具栏。
    if ((event.localPosition - down).distance > 20) return;
    if (DateTime.now().millisecondsSinceEpoch - _tapDownMs > 400) return; // 按下超过400ms不算轻点
    final double x = event.localPosition.dx;
    final double y = event.localPosition.dy;
    // 点击翻页区域宽度由设置决定：四分/三分/半屏，中间区保留唤工具栏。
    final double zone = switch (_settings.tapZone) {
      EbookTapZone.quarter => 0.25, // 四分点击区域
      EbookTapZone.thirds => 1 / 3, // 三分点击区域
      EbookTapZone.halves => 0.5, // 半屏点击区域
    };
    final bool horizontalMiddle = x > size.width * zone && x < size.width * (1 - zone);
    // 半屏模式下 zone=0.5，中间区为空，轻点只由 PageView 自身滑动处理翻页。
    final bool verticalMiddle = y > size.height * 0.2 && y < size.height * 0.8;
    if (horizontalMiddle && verticalMiddle) _toggleChrome(); // 中部轻点唤工具栏
  }

  /// 依赖变化时重新取一次路由身份，并重新评估阅读可见性。
  ///
  /// 这里故意**只保存路由对象**，不保存「当前是否可见」的布尔快照：
  /// 弹窗关闭时，`pop` 的 Future 往往比依赖重建更早完成，
  /// 那时读快照会读到「仍被遮挡」的旧值，把已经回到前台的阅读页判成不可见。
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // 依赖路由身份以响应宿主变化；异步自动动作只读该对象，避免读取陈旧Inherited状态。
    _readerRoute = ModalRoute.of<void>(context);
    // 弹窗和叠页使 isCurrent 改变时立即停计，恢复只允许最新可见正文继续。
    _syncReading();
  }

  /// 销毁时停掉计时与自动翻页，保存最后位置，并恢复系统栏。
  ///
  /// 注意：**不停止后台朗读**——用户离开阅读页继续听书是正常用法。
  /// 位置只在持有有效阅读权时排队写入，避免离页时抢占别的会话。
  @override
  void dispose() {
    // 移除硬件按键监听，避免离页后仍触发翻页。
    HardwareKeyboard.instance.removeHandler(_onHardwareKey);
    // 离开阅读页时恢复屏幕常亮的系统默认（不跟随本书设置）。
    unawaited(_applyKeepAwake(false));
    _reading?.dispose();
    _autoTimer?.cancel();
    _speech.removeListener(_speechChanged);
    WidgetsBinding.instance.removeObserver(this);
    _richController.dispose();
    // 不暂停/停止后台TTS；只有有效reader lease的最后位置才排队写入。
    unawaited(_savePosition());
    unawaited(EbookRepository.flushProgress());
    // 只有主动退出才延后恢复；路由直接移除时这里仍立即还原系统栏，避免留给后页。
    if (!_exitTransition) unawaited(_restoreSystemBars());
    super.dispose();
  }

  /// 应用前后台切换：后台立刻停止计时与自动翻页，并把进度落盘。
  ///
  /// 为什么要当场保存而不是等销毁：应用可能被系统直接杀掉，
  /// 等到 dispose 往往已经来不及，用户下次打开会掉回很早的位置。
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _appActive = state == AppLifecycleState.resumed;
    // 生命周期变了，阅读可见性必须同步重算，否则后台仍在累计时长。
    _syncReading();
    if (!_appActive) {
      // 切到后台时释放常亮锁，回到前台再按设置恢复。
      unawaited(_applyKeepAwake(false));
      // 后台不自动翻页；同时把当前位置和进度队列刷出去。
      _pauseAuto();
      unawaited(_savePosition());
      unawaited(EbookRepository.flushProgress());
      // 切到后台时把工具栏收起来，回来还是干净的阅读界面。
      _chrome = false;
    }
    // 回到前台时按当前设置重新申请常亮。
    if (_appActive) unawaited(_applyKeepAwake(_settings.keepAwake));
  }

  /// 恢复普通系统栏（非沉浸式）。
  ///
  /// 主动退出时由路由转场完成后再调用，避免先退出全屏导致页面卡一下；
  /// 路由直接移除时仍立即恢复，避免隐藏的系统栏留给后面的工具页。
  /// 失败只记日志——系统栏没恢复不该阻断用户返回。
  Future<void> _restoreSystemBars() async {
    try {
      // 恢复系统栏可能触发一次原生布局，放到返回动画完成后不打断当前页的整页滑动。
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    } catch (error) {
      debugPrint('电子书恢复系统栏失败：$error');
    }
  }

  /// 阅读页内的轻提示；页面已销毁时静默丢弃，避免对已卸载的 Scaffold 操作。
  void _message(String value) {
    if (mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(value)));
    }
  }

  /// 加载本书：正文、阅读偏好、批注、朗读会话四路并行取回，再统一落定位置。
  ///
  /// 三个关键取舍：
  /// 1. **整体换代**——开头 `_loadRevision`/`_generation` 自增，让此前所有异步结果作废；
  /// 2. **先验证续读章可读，再取得位置写入权**——避免打开失败或离页时抢占旧朗读会话；
  /// 3. **每个 await 之后都复核 revision**——中途换书或退出时直接放弃这批数据。
  Future<void> _load() async {
    // 加载期间不计阅读时长，也不认为正文已展示。
    _reading?.setVisible(false);
    _readingBodyVisible = false;
    _readingRichPresented = false;
    // 换代：让上一次加载的迟到结果全部失效。
    final int revision = ++_loadRevision;
    _generation++;
    _autoTimer?.cancel();
    // 清空上一本书的所有状态，避免界面上短暂显示两本书混合的内容。
    setState(() {
      _error = null;
      _book = null;
      _document = null;
      _layout = null;
      _queuedLayout = null;
      _hasResolvedPosition = false;
      _richReady = false;
      _positionEpoch = null;
    });
    try {
      // 只读的朗读状态查询和正文、样式、批注同时发出，不等整本取回才开始连通道。
      // 位置写入权仍在确认正文和最新朗读会话以后取得，避免打开失败或离页时抢占旧会话。
      final Future<String?> speechStatus = _attachSpeechForReading();
      // 三份只读数据并行取：正文、阅读设置、批注。
      final List<Object?> values = await Future.wait<Object?>(<Future<Object?>>[
        EbookRepository.loadReaderBook(widget.bookId),
        EbookRepository.getReaderSettings(bookId: widget.bookId),
        EbookRepository.listAnnotations(widget.bookId),
      ]);
      // 等待期间换了书或页面已销毁：这批数据不再属于当前阅读，直接丢弃。
      if (!mounted || revision != _loadRevision) return;
      final opened =
          values[0] as ({BookMeta book, EbookReaderDocument document})?;
      // 书可能已被删除（比如在书架里删掉了），明确提示而不是显示空白。
      if (opened == null) {
        // 源书已删除时显示明确错误，不能呈现一份无来源的空白阅读器。
        setState(() => _error = '书籍不存在，可能已被删除');
        return;
      }
      final BookMeta meta = opened.book;
      // 朗读通道的失败只提示，不阻断阅读本身。
      final String? speechError = await speechStatus;
      // 异步准备后核对加载代次与页面状态，过期读取不再取得阅读资格。
      if (!mounted || revision != _loadRevision) return;
      // 语音准备失败单独说明，正文加载仍可继续，不伪装已恢复朗读。
      if (speechError != null) _message(speechError);
      final EbookReaderDocument document = opened.document;
      // 先验证续读所在章能读到，再取得位置写入权；目录之外不提前读取其他章。
      if (document.chapters.isNotEmpty) {
        // 续读优先用「朗读会话正在读的章」，其次用上次阅读位置，最后退回第一章。
        final EbookSpeechState voice = _speech.state;
        final int first =
            ((voice.hasSession && voice.isForBook(meta.id))
                    ? voice.chapterIndex
                    : meta.anchorChapter ?? meta.lastChapter)
                .clamp(0, document.chapters.length - 1);
        // 该章还没载入时先载入，确保后面排版能拿到正文。
        if (document.available(first) == null) await document.load(first);
      }
      // 每段 await 之后都复核「仍挂载 + 仍是当前加载代次」：
      // 连续换书时旧加载必须停在半路，不能覆盖新书的界面状态。
      if (!mounted || revision != _loadRevision) return;
      final bool speechSession =
          _speech.state.hasSession && _speech.state.isForBook(meta.id);
      // 正在朗读这本书时不抢位置所有权（租约归朗读），否则由阅读器取得。
      final int? epoch = speechSession
          ? null
          : await EbookRepository.acquirePositionLease(
              meta.id,
              owner: 'reader',
            );
      // 正文解析完成再次核对代次，较慢旧书不能覆盖后来打开的目标。
      if (!mounted || revision != _loadRevision) return;
      final EbookSpeechState speech = _speech.state;
      // 重新读一次朗读状态：取租约这段等待期间，用户可能刚开始了朗读。
      final bool speechNow = speech.hasSession && speech.isForBook(meta.id);
      // 书目、设置、批注与原位置整批发布，避免新旧正文和跳转位置混用。
      setState(() {
        // 一次性写入整份状态：书、设置、文档、批注、旧排版、位置与页码。
        _book = meta;
    _settings = values[1]! as EbookReaderSettings;
    // 加载完成后按本书偏好应用屏幕常亮。
    unawaited(_applyKeepAwake(_settings.keepAwake));
        _document = document;
        _annotations = values[2]! as List<EbookAnnotation>;
        // 旧格式的章节数据仅在需要迁移位置时有用。
        _legacyChapters = document.original?.legacyChapters;
        // 需要旧位置迁移时才记 pending；有精确锚点或正在朗读时不需要。
        _pendingLegacy = meta.hasPrecisePosition || speechNow ? null : meta;
        // 朗读持有租约时阅读器不持租约，所以这里置空；否则用刚取得的 epoch。
        _positionEpoch = speechNow ? null : epoch;
        // 起始章节：朗读优先 → 上次阅读 → 第一章，最后夹到合法范围。
        _chapter = _chapters.isEmpty
            ? 0
            : (speechNow
                      ? speech.chapterIndex
                      : meta.anchorChapter ?? meta.lastChapter)
                  .clamp(0, _chapters.length - 1);
        // 起始偏移：朗读位置 → 精确锚点 → 0（旧书需后续迁移）。
        _anchorOffset = speechNow
            ? speech.offset
            : meta.hasPrecisePosition
            ? meta.anchorOffset!
            : 0;
        _page = 0;
        // 标记「还没到过这章末页」，让按下时的末页判断更可靠。
        _pendingLastPage = false;
      });
      // 外部批注选择属于一次明确手动导航，不能直接改库绕过听书暂停与位置租约。
      if (widget.initialAnnotationId != null && !_initialAnnotationConsumed) {
        _initialAnnotationConsumed = true;
        final target = _annotations
            .where((item) => item.id == widget.initialAnnotationId)
            .firstOrNull;
        // 删除或身份变化时只提示，不按引文重复文字猜位置。
        if (target == null ||
            target.chapterIndex < 0 ||
            target.chapterIndex >= _chapters.length) {
          _message('所选批注已变化，请返回批注中心刷新');
        } else { // 目标批注仍有效：走原手动导航并取得写入权
          // 仍由原手动导航校验目标章节并取得写入权，正确协调现有朗读状态。
          await _manualJump(
            EbookLocation(
              chapterIndex: target.chapterIndex,
              offset: target.startOffset,
            ),
          );
        }
      }
    } catch (error) {
      // 加载失败：只显示错误，不把半成品状态写进界面。
      if (mounted && revision == _loadRevision) {
        // 加载错误保留真实原因并停止成功显示，不让空正文覆盖未完成读取。
        setState(() => _error = '内容或设置加载失败：$error');
      }
    }
  }

  // 无论当前书是否读取成功都吸收通道失败；只在当前阅读页需要时显示提示。
  Future<String?> _attachSpeechForReading() async {
    try { // 朗读引擎连接失败时返回提示，不阻断阅读
      await _speech.attach();
      return null;
    } catch (error) {
      return '朗读连接失败，仍可阅读：$error';
    }
  }

  /// 朗读状态变化时的统一处理：同步阅读门禁、提示、暂停自动翻页、跟随朗读位置。
  ///
  /// 这段逻辑容易出错的地方在于「朗读」和「本地阅读」是两条会互相打断的路径：
  /// 朗读开始要暂停自动翻页；用户正在选字时，迟到的朗读位置不能重挂宿主，
  /// 否则会把用户真实的选区毁掉。
  void _speechChanged() {
    if (!mounted) return;
    final EbookSpeechState state = _speech.state;
    // 只关心「是不是本书正在朗读」；别的书在播不影响这一页。
    final bool speechHere = state.playing && state.isForBook(widget.bookId);
    // 朗读快照不额外计时；正文是否继续停留仅由前台、路由与正文就绪门禁决定。
    _syncReading();
    // 记录「是否由别的状态切换成朗读接管」，用于后续只处理这一次切换。
    final bool tookOver = speechHere && !_wasSpeechPlayingHere;
    _wasSpeechPlayingHere = speechHere;
    // 同一条消息只提示一次，避免朗读服务每次状态刷新都弹一遍。
    final String? message = state.error ?? state.warning;
    if (message != null && message != _lastSpeechMessage) {
      _lastSpeechMessage = message;
      _message(message);
    }
    // 朗读接管时暂停自动翻页，两者同时翻页会互相抢位置。
    if (state.playing) _pauseAuto();
    // 这些情况只需要刷新界面，不做位置跟随：书还没读到、没在播、
    // 播的是别的书、或者没有章节可对齐。
    if (_book == null ||
        !state.playing ||
        !state.isForBook(widget.bookId) ||
        _chapters.isEmpty) {
      setState(() {});
      return;
    }
    // 后台发布的位置是internal origin：不seek、不取得reader lease、不触发主UI保存。
    _positionEpoch = null;
    // 用户正在选字或手动拖动：此时的朗读位置是迟到的，跟随它会把选区毁掉。
    if (_selectionActive || _manualBusy) {
      // 用户已选字/拖动并发出暂停，迟到的一句朗读位置不能重挂宿主毁掉真实选区。
      setState(() {});
      return;
    }
    final int chapter = state.chapterIndex.clamp(0, _chapters.length - 1);
    final int offset = state.offset.clamp(0, _chapters[chapter].textLength);
    if (_chapter == chapter && _anchorOffset == offset) {
      setState(() {
        // 图片零字符锚点可能与后面的正文相同，朗读首次接管仍须明确切到正文页。
        if (tookOver && _isRich) _richNavigationRevision++;
      });
      return;
    }
    // 章节切换时重置图文偏移：新章的位置必须从锚点重新计算，不能沿用旧章的值。
    setState(() {
      if (_chapter != chapter) {
        _chapter = chapter;
        _latestRichOffset = null;
        // 未读的章要先等本章真正呈现，不沿用上章的进度就绪状态。
        _hasResolvedPosition = false;
        _invalidateLayout();
        _richReady = false;
      }
      _anchorOffset = offset;
      _pendingLegacy = null;
      _legacyChapters = null;
      _pendingLastPage = false;
      if (_isRich) {
        _richNavigationRevision++;
      } else if (_layout != null) {
        final int target = _layout!.pages.pageForOffset(offset);
        if (target != _page) {
          _page = target;
          _layout = _layout!.copyIdentity();
        }
      }
    });
  }

  // 手动操作先让后台暂停/seek，再取得新epoch；返回错误时不继续跳转或保存。
  Future<bool> _prepareManual([EbookLocation? target]) async {
    final int revision = ++_manualLeaseRevision;
    _pauseAuto();
    try {
      final int? pendingBook = _speech.pendingStartBookId;
      final EbookSpeechState state = _speech.state;
      // 新start优先于旧快照：本书待启动必须取消，另一书待启动不能被全局pause误伤。
      final bool pauseThisBook =
          pendingBook == widget.bookId ||
          (pendingBook == null &&
              state.hasSession &&
              state.isForBook(widget.bookId));
      if (pauseThisBook) {
        bool pauseConfirmed = true;
        try {
          // 朗读与自动翻页互斥：先暂停朗读再推进页面，暂停失败要如实记录。
          await _speech.pause();
        } on PlatformException catch (error) {
          // 启动失败/已取消后确实没有服务属于正常边界；其他平台错误不能假装已暂停。
          if (error.code != 'NO_SPEECH_SESSION') rethrow;
          pauseConfirmed = false;
        }
        if (!mounted || revision != _manualLeaseRevision) return false;
        if (pauseConfirmed && (state.playing || pendingBook == widget.bookId)) {
          _message('已暂停或取消本书朗读，手动阅读不会被后台位置覆盖');
        }
        // pause等待期间可能切书；确认暂停且无pending的本书会话才seek，无服务不再补发seek。
        if (pauseConfirmed &&
            target != null &&
            _speech.pendingStartBookId == null &&
            _speech.state.hasSession &&
            _speech.state.isForBook(widget.bookId)) {
          await _speech.seek(
            bookId: widget.bookId,
            chapterIndex: target.chapterIndex,
            offset: target.offset,
          );
        }
      }
      if (!mounted || revision != _manualLeaseRevision) return false;
      final int epoch = await EbookRepository.acquirePositionLease(
        widget.bookId,
        owner: 'reader',
      );
      // 新手动操作已取代旧操作时，迟到lease不得覆盖当前会话持有的epoch。
      if (!mounted || revision != _manualLeaseRevision) return false;
      if (_speechPlayingHere) {
        _message('朗读已重新开始，请暂停后再操作');
        return false;
      }
      _positionEpoch = epoch;
      return true;
    } catch (error) {
      _message('暂停朗读或取得阅读位置失败：$error');
      return false;
    }
  }
  // #endregion

  // #region 原锚点、旧页迁移与安全布局
  void _captureAnchor() {
    if (!_isRich && !_speechPlayingHere && _layout != null) {
      _anchorOffset = _layout!.pages
          .page(_page.clamp(0, _layout!.pages.pageCount - 1))
          .startOffset;
    }
  }

  /// 作废当前排版并停止计时，等待下一次重新分页。
  ///
  /// 换字号、换边距、旋转屏幕都会让旧分页失效。此时必须先把
  /// 「正文已呈现」标记清零并停止计时——否则排版还没完成就先开始计时，
  /// 用户会看到统计里多出一段根本没在读书的时间。
  void _invalidateLayout() {
    // 图文须等待实际宿主页接受回调再计时，不能把分页失败页面当作正文就绪。
    _readingRichPresented = false;
    _reading?.setVisible(false);
    // 换代并清空排版结果：之后到达的旧分页回调会因为代次不符被丢弃。
    _generation++;
    _layout = null;
    _queuedLayout = null;
  }

  /// 把旧版阅读器的「第几章第几页第几个字符」换算成新版字符锚点。
  ///
  /// 为什么要重排而不是直接换算：旧版只存了页号，而页号依赖当时的字号与屏幕。
  /// 这里用旧版真实的版心尺寸（横 20、纵 16、字号 18、行高 1.6）重新分页，
  /// 找到旧页号对应的起始字符，再映射到新书里。
  /// **绝不把页号直接当成字符位置**——那是两套完全不同的坐标系。
  Future<EbookLocation?> _legacyLocation(
    BookMeta old,
    Size textSize,
    Locale? locale,
    TextStyle style,
    bool Function() isCurrent,
  ) async {
    // 迁移需要完整原书做对照，缺了就无法可靠换算。
    final List<EbookChapter>? original = _document?.original?.chapters;
    if (original == null) throw StateError('旧阅读位置需要完整原书，请重试');
    // 优先用旧版章节快照，没有就退回原书章节。
    final List<EbookChapter> legacy = _legacyChapters ?? original;
    if (legacy.isEmpty) return const EbookLocation(chapterIndex: 0, offset: 0);
    // 旧记录的章节号可能越界（书被换过），夹到合法范围内。
    final int chapter = old.lastChapter.clamp(0, legacy.length - 1);
    // 真实旧横20/纵16，字号未持久化只能以18/1.6尽力恢复，永不把页号当字符。
    final ChapterPages? pages = await paginateChapterInSlices(
      legacy[chapter],
      chapterIndex: chapter,
      // 版心宽度按旧版边距还原：旧版左右各 20，新版用设置里的 margin。
      width: (textSize.width + 2 * (_settings.margin - 20)).clamp(
        1.0,
        double.infinity,
      ),
      // 新旧阅读器都保留页脚，迁移只补回原纵向页边距差，不再重复扣除页脚。
      height: (textSize.height + 2 * (_settings.margin - 16)).clamp(
        1.0,
        double.infinity,
      ),
      textStyle: style.copyWith(fontSize: 18, height: 1.6),
      locale: locale,
      isCurrent: isCurrent,
    );
    // 分页中途被取消（用户翻页或换书）就放弃迁移。
    if (pages == null || !isCurrent()) return null;
    // 用旧页号的起始字符做锚点，再映射到新书结构里。
    return matchLegacyLocation(
      legacy,
      original,
      chapterIndex: chapter,
      offset: pages
          .page(old.lastOffset.clamp(0, pages.pageCount - 1))
          .startOffset,
    ).location;
  }

  // 只有真实字符锚点可以显示片段，旧页迁移及跨章末页不能先显示猜测的位置。
  Widget? _openingText(TextStyle style, Locale? locale) {
    if (_pendingLegacy != null || _pendingLastPage) return null;
    final EbookReaderChapter? loaded = _document?.available(_chapter);
    if (loaded == null) return null;
    final List<EbookRichBlock>? blocks = _isRich ? loaded.blocks : null;
    if (blocks != null && blocks.every((block) => block.isImage)) return null;
    return EbookOpeningText(
      chapter: loaded.chapter,
      offset: _anchorOffset,
      style: style,
      locale: locale,
      margin: _settings.margin,
    );
  }

  /// 请求一次分页：把「尺寸 + 样式 + 章节 + 待迁移位置」打包成一个请求，异步算完再发布。
  ///
  /// 为什么要打包成不可变请求：分页可能耗时几百毫秒，期间用户可能已换章、
  /// 换字号或旋转屏幕。用请求快照 + `current()` 复核，可以把过期结果整体丢弃，
  /// 而不是让旧分页覆盖新排版（那会表现为「翻页错乱、页码乱跳」）。
  void _queuePages(Size outer, Size textSize, TextStyle style, Locale? locale) {
    final EbookReaderDocument? document = _document;
    if (document == null) return;
    // 请求快照：六项任何一项变了，这次分页结果就作废。
    final request = (
      _generation,
      _chapter,
      outer,
      style,
      locale,
      _pendingLegacy,
    );
    // 同一份请求已经排队就不再重复入队（预览重绘会高频触发本方法）。
    if (_queuedLayout == request) return;
    _queuedLayout = request;
    // 保留请求直到结束，避免预览重绘反复入队；缩放、切章和朗读接管都可废弃旧工作。
    bool current() =>
        mounted &&
        !_leaving &&
        _queuedLayout == request &&
        identical(_document, document) &&
        _generation == request.$1 &&
        _chapter == request.$2 &&
        _pendingLegacy == request.$6;
    // 真正的分页工作：先处理旧位置迁移，再载入章节正文，最后按类型分页或置富文本就绪。
    Future<void> work() async {
      // 入队到执行之间状态可能已变，先复核一次。
      if (!current()) return;
      try { // 布局发布失败只提示，不影响阅读
        final BookMeta? pending = request.$6;
        // 有旧书待迁移时先算出新位置；迁移失败（返回 null）就整体放弃这次分页。
        final EbookLocation? migrated = pending == null
            ? null
            : await _legacyLocation(pending, textSize, locale, style, current);
        if (!current() || (pending != null && migrated == null)) return;
        // 迁移结果优先决定章节；没有迁移就用请求里的章节号。
        final int chapter =
            migrated?.chapterIndex.clamp(0, _chapters.length - 1) ?? request.$2;
        final bool rich = _isRich;
        final EbookReaderChapter? available = document.available(chapter);
        // 章节还没载入就先载入（await 之后要再复核一次状态）。
        final EbookReaderChapter loaded =
            available ?? await document.load(chapter);
        if (!current()) return;
        // TXT 新章的原文已经到手，先提交预览帧，再继续原来的分批分页。
        // 这样用户不用干等着分页算完才看到文字。
        if (available == null && migrated == null && !rich) setState(() {});
        // TXT 需要分页；EPUB 走富文本，不需要这一步。
        final ChapterPages? pages = rich
            ? null
            : await paginateChapterInSlices(
                loaded.chapter,
                chapterIndex: chapter,
                width: textSize.width,
                height: textSize.height,
                textStyle: style,
                locale: locale,
                isCurrent: current,
              );
        if (!current() || (!rich && pages == null)) return;
        // 到这里结果可信，一次性发布：章节、锚点、页码、布局全部换新。
        setState(() {
          _queuedLayout = null;
          _chapter = chapter;
          if (migrated != null) _anchorOffset = migrated.offset; // 迁移成功时更新锚点
          if (pages != null) { // 有分页结果才发布布局
            _page =
                (_pendingLastPage
                        ? pages.pageCount - 1
                        : pages.pageForOffset(_anchorOffset))
                    .clamp(0, pages.pageCount - 1);
            if (!_speechPlayingHere) // 朗读接管时不改锚点
              _anchorOffset = pages.page(_page).startOffset;
            _layout = _ReaderLayout(
              pages: pages,
              chapterIndex: chapter,
              outerSize: outer,
              // 四边独立边距由设置决定（旧版统一 margin 作为迁移默认值）。
              padding: EdgeInsets.only(
                top: _settings.insetTop,
                bottom: _settings.insetBottom,
                left: _settings.insetLeft,
                right: _settings.insetRight,
              ),
            );
          } else { // 富文本模式标记就绪
            // 富文本模式：标记就绪并递增导航代数，让正文组件跳到目标位置。
            _richReady = true;
            _richNavigationRevision++;
          }
          // 图文要等宿主确认真实页，预览不能开启读书计时或写入位置。
          _hasResolvedPosition = pages != null;
          _pendingLastPage = false;
          // 迁移成功就清掉旧位置数据，避免下次打开再迁一遍。
          if (migrated != null) {
            _pendingLegacy = null;
            _legacyChapters = null;
          }
        });
        // 迁移是「尽量定位」，必须提示用户确认，不能假装一定准确。
        if (migrated != null) _message('旧进度已按新正文尽量定位，请确认');
        // 只有真正分好页才保存位置并启动自动翻页调度。
        if (pages != null) {
          unawaited(_savePosition());
          _scheduleAuto();
        }
      } catch (error) {
        // 失败时只在自己仍然是当前请求时才报错，过期请求的错误直接丢弃。
        if (current())
          setState(() { // 分页状态一次性发布
            _queuedLayout = null;
            _error = '排版或旧位置匹配失败：$error';
          });
      }
    }

    // 排到帧后执行：分页要读真实尺寸，且不能在 build 期间触发 setState。
    WidgetsBinding.instance.addPostFrameCallback((_) => unawaited(work()));
  }

  /// 把当前阅读位置写进数据库。
  ///
  /// 这些前置条件一个都不能少，否则会写错位置：
  /// 书还没加载、没有拿到位置写入权（epoch 为空）、本书正在朗读（位置由朗读端负责）、
  /// 位置还没落定、有旧书待迁移、或者正在等「最后一页」的排版结果。
  Future<bool> _savePosition() async {
    final BookMeta? book = _book;
    final int? epoch = _positionEpoch;
    // 任一前置条件不满足就当作「无需保存」返回成功，避免调用方误判为失败。
    if (book == null ||
        epoch == null ||
        _speechPlayingHere ||
        !_hasResolvedPosition ||
        _pendingLegacy != null ||
        (_layout == null && _pendingLastPage)) {
      return true;
    }
    // 页码要夹进合法范围：分页结果可能因为字号变化而比旧页码少。
    final int chapter = _chapter;
    final int page = _layout == null
        ? _page
        : _page.clamp(0, _layout!.pages.pageCount - 1);
    // 锚点一律用字符偏移：页码是排版结果，换字号就会变，不能作为权威位置。
    final int offset = _isRich || _layout == null
        ? _anchorOffset
        : _layout!.pages.page(page).startOffset;
    try {
      await EbookRepository.savePosition(
        book.id,
        chapterIndex: chapter,
        offset: offset,
        pageIndex: page,
        // epoch 用于防止过期会话覆盖更新的位置。
        positionEpoch: epoch,
      );
      return true;
    } catch (error) {
      // 保存失败会频繁重试（每次翻页都试），所以限流到 10 秒最多提示一次，
      // 否则用户会被同一条错误反复打断阅读。
      final DateTime now = DateTime.now();
      if (_lastSaveErrorAt == null ||
          now.difference(_lastSaveErrorAt!) >= const Duration(seconds: 10)) {
        _lastSaveErrorAt = now;
        _message('阅读进度保存失败，下次操作会重试：$error');
      }
      return false;
    }
  }

  /// 应用一次跳转（不负责载入章节正文，调用方需先保证目标章可读）。
  ///
  /// 两个分支要分清：
  /// - 同章且富文本宿主已就绪 —— 复用当前宿主，只更新锚点，位置可立即持久化；
  /// - 其它情况（换章、TXT、宿主未就绪）—— 作废排版，等新排版算完再落定位置。
  void _applyJump(EbookLocation location, {bool lastPage = false}) {
    if (_chapters.isEmpty || _leaving) return;
    // 目标章节夹到合法范围：目录可能已变化（书被替换过）。
    final int nextChapter = location.chapterIndex.clamp(
      0,
      _chapters.length - 1,
    );
    // 同章富文本且已就绪时，宿主可以继续用，不必重建。
    final bool keepRichHost = _isRich && _richReady && nextChapter == _chapter;
    setState(() {
      // 跳转前清掉选区与「正在自动翻页」标记，避免残留状态影响新位置。
      _clearSelection();
      _chapter = nextChapter;
      _latestRichOffset = null;
      _autoTurning = false;
      // 锚点夹进本章字符长度内；富文本的「最后一页」用本章末尾作锚点。
      final int limit = _chapters[nextChapter].textLength;
      _anchorOffset = (_isRich && lastPage ? limit : location.offset).clamp(
        0,
        limit,
      );
      _page = 0;
      // TXT 的「最后一页」要等排版算出页数后再定位，先记下这个意图。
      _pendingLastPage = lastPage && !_isRich;
      // 手动跳转后不再需要旧位置迁移数据。
      _pendingLegacy = null;
      _legacyChapters = null;
      // 新章要经过真实页接受才可持久化；已经就绪的同章宿主仍可复用。
      _hasResolvedPosition = keepRichHost && _hasResolvedPosition;
      _richReady = keepRichHost;
      _richNavigationRevision++;
      // 无论如何都要作废旧排版；复用宿主时下面的保存会把新锚点立刻写下去。
      _invalidateLayout();
    });
    // 同章图文可能仍在同一可见块而没有滚动回调，明确新锚点仍要立即持久化。
    if (keepRichHost) unawaited(_savePosition());
  }

  /// 用户主动跳转（目录、进度、搜索命中）：先载入目标章，再应用位置。
  ///
  /// 与 `_applyJump` 的分工：这里负责「把数据准备好并校验」，
  /// `_applyJump` 只负责「把已校验的位置应用到界面」。
  /// 载入失败时保持旧页不动，不会让用户掉到一个空白章节。
  Future<void> _manualJump(
    EbookLocation location, {
    bool lastPage = false,
  }) async {
    final EbookReaderDocument? document = _document;
    // 已有跳转在进行、正在离开、书没加载或没有章节时都拒绝新跳转。
    if (_manualBusy || _leaving || document == null || _chapters.isEmpty)
      return;
    // 上锁：跳转涉及载入与排版，防止用户连点触发多次并发跳转。
    setState(() => _manualBusy = true);
    try {
      final int index = location.chapterIndex.clamp(0, _chapters.length - 1);
      // 先确认目标章可读并修正字符边界；读取失败不打断旧页或取得新的朗读位置。
      final EbookReaderChapter chapter =
          document.available(index) ?? await document.load(index);
      // 载入期间用户可能已退出或换书，这时放弃跳转。
      if (!mounted || _leaving || !identical(document, _document)) return;
      // 把目标偏移修正到本章合法范围内，防止越界读到下一章的开头。
      final target = EbookLocation(
        chapterIndex: index,
        offset: safeChapterOffset(chapter.chapter, location.offset),
      );
      // 准备阶段（取位置写入权等）成功且状态仍然有效，才真正应用跳转。
      if (await _prepareManual(target) &&
          mounted &&
          identical(document, _document)) {
        _applyJump(target, lastPage: lastPage);
      }
    } catch (error) {
      // 只有仍然停留在同一本书时才提示；否则这是过期请求的错误。
      if (mounted && identical(document, _document)) _message('目标章读取失败：$error');
    } finally {
      // 无论成败都解锁，否则一次失败会让目录再也点不动。
      if (mounted) setState(() => _manualBusy = false);
    }
  }

  /// 翻页回调：同步锚点、保存位置，并在自动翻页被收回时回滚到原页。
  ///
  /// `layout` 必须是当前正在展示的那一份，否则说明这是一次过期回调。
  Future<void> _pageChanged(_ReaderLayout layout, int index) async {
    // 离开中、正在手动跳转、或排版已经被换掉：这次翻页回调不再属于当前视图。
    if (_leaving || _manualBusy || !identical(layout, _layout)) return;
    // 记下这次翻页是不是自动翻页触发的，然后立刻清标记（只生效一次）。
    final bool automatic = _autoTurning;
    _autoTurning = false;
    // 自动翻页途中权限被收回（退后台、被遮挡、开始选字、朗读接管）：
    // 把页面回滚到原来的页，不能停在用户没打算翻到的地方。
    if (automatic && !_canAutoAdvance) {
      // 动画期间遮挡、退后台或选字同样会收回自动权限，不只在朗读接管时回滚原页。
      _pauseAuto();
      // copyIdentity 生成一份「同身份」的新布局对象，用来强制重建分页视图并回到原页。
      setState(() => _layout = layout.copyIdentity());
      return;
    }
    // 分页视图在最前面插了一个章节首的哨兵页，所以下标要偏移 1。
    final int offset = layout.chapterIndex > 0 ? 1 : 0;
    final int page = index - offset;
    // 越过首尾哨兵说明要换章：章号 ±1，锚点归零。
    final EbookLocation target = EbookLocation(
      chapterIndex: page < 0
          ? layout.chapterIndex - 1
          : page >= layout.pages.pageCount
          ? layout.chapterIndex + 1
          : layout.chapterIndex,
      offset: page < 0 || page >= layout.pages.pageCount
          ? 0
          : layout.pages.page(page).startOffset,
    );
    // 暂停/seek/lease等待期间锁住宿主，避免连滑把显示页与最后保存页拆开。
    setState(() => _manualBusy = true);
    try {
      // 手动翻页要先取得位置写入权；拿不到就把视图滚回原页，不让显示与保存位置脱节。
      if (!automatic && !await _prepareManual(target)) {
        if (mounted && identical(layout, _layout)) {
          setState(() => _layout = layout.copyIdentity());
        }
        return;
      }
      // 等待期间排版可能已被替换，这次翻页结果就不能再往界面写。
      if (!mounted || !identical(layout, _layout)) return;
      // 越过首尾页 = 跨章，交给 _applyJump 处理（含最后一页的定位逻辑）。
      if (page < 0 || page >= layout.pages.pageCount) {
        _applyJump(target, lastPage: page < 0);
        return;
      }
      // 章内翻页：更新页码与锚点，并立刻保存位置。
      setState(() {
        _clearSelection();
        _page = page;
        _anchorOffset = target.offset;
      });
      unawaited(_savePosition());
    } finally {
      // 无论成功与否都要解锁，并重新安排自动翻页的下一次调度。
      if (mounted) setState(() => _manualBusy = false);
      _scheduleAuto();
    }
  }

  // 图文页同样先确认用户位置所有权，避免翻页刚完成就被上一句后台朗读拉回。
  /// 富文本翻页前的权限确认。
  ///
  /// 自动翻页直接看 `_canAutoAdvance`；手动翻页要先取得位置写入权，
  /// 拿不到就返回 false，调用方据此不执行翻页。
  Future<bool> _beforeRichPageTurn(int offset, bool automatic) async {
    // 这些情况下任何翻页都不该发生：页面没了、正在跳转、正在离开、用户正在选字。
    if (!mounted || _manualBusy || _leaving || _selectionActive) return false;
    // 自动翻页只需检查门禁，不需要额外取得写入权。
    if (automatic) return _canAutoAdvance;
    setState(() => _manualBusy = true);
    try {
      return await _prepareManual(
        EbookLocation(chapterIndex: _chapter, offset: offset),
      );
    } finally {
      if (mounted) setState(() => _manualBusy = false);
    }
  }

  /// 富文本跨章：由首尾哨兵页触发。
  ///
  /// 哨兵页只代表「再往前/往后就是邻章」，它本身没有真实页号，
  /// 所以绝不能把哨兵页号存进数据库——只发一次跨章请求即可。
  /// 自动与手动走不同权限边界：自动只前进不后退，手动可以双向。
  Future<void> _richCrossChapter(bool previous, bool automatic) async {
    // 选字与离开过程中不跨章，避免打断用户正在做的事。
    if (!mounted || _leaving || _selectionActive) return;
    if (automatic) {
      // 自动翻页只允许向后，且必须通过门禁；否则什么都不做。
      if (_canAutoAdvance && !previous) _autoNextChapter();
      return;
    }
    final int nextChapter = _chapter + (previous ? -1 : 1);
    // 已经是首章/末章，没有邻章可去。
    if (nextChapter < 0 || nextChapter >= _chapters.length) return;
    // 后退跨章要落在上一章的最后一页，所以 lastPage 传 true。
    await _manualJump(
      EbookLocation(chapterIndex: nextChapter, offset: 0),
      lastPage: previous,
    );
  }

  // 仅图片页中的手指竖滑会来到这里；正文不再以整章纵向滚动保存块位置。
  /// 富文本页的手动滚动结束：把最新偏移落成锚点并保存。
  ///
  /// 只有图片页会走到这里——正文是分页的不是整章滚动，
  /// 所以不需要（也不应该）按滚动位置保存整章偏移。
  Future<void> _richManualScroll() async {
    // 已有手动操作在进行时不重复处理，避免抢占位置写入权。
    if (_manualBusy) return;
    setState(() => _manualBusy = true);
    // 用户手动滚动意味着接管了位置，自动翻页先暂停。
    _pauseAuto();
    try {
      // 拿到写入权后，把滚动过程中记录的最新偏移固化为锚点。
      if (await _prepareManual() && mounted) {
        if (_latestRichOffset != null) {
          setState(() => _anchorOffset = _latestRichOffset!);
        }
        unawaited(_savePosition());
      }
    } finally {
      // 解锁，让后续翻页与自动翻页调度继续工作。
      if (mounted) setState(() => _manualBusy = false);
    }
  }

  // 独立呈现资格不改位置，不使用 setState；错误/加载同步停表，首帧成功才调度门禁。
  void _richPresented(bool value) {
    if (!mounted || !_isRich) return;
    if (!value) {
      _readingRichPresented = false;
      _reading?.setVisible(false);
      return;
    }
    if (_readingRichPresented) return;
    _readingRichPresented = true;
    _scheduleReadingSync();
  }

  /// 富文本正文报告「当前可见位置的字符偏移」。
  ///
  /// 这是富文本模式下位置的真实来源。要点：
  /// - 朗读正在播这本书时，**位置由朗读端主导**，这里只标记「已呈现」，不覆盖锚点，
  ///   否则用户每滚动一下都会把朗读进度改掉；
  /// - 第一次收到可见位置时才安排自动翻页调度，之前排版还没稳定。
  void _richVisible(int offset) {
    // 非富文本模式或页面已销毁时这个回调没有意义。
    if (!mounted || !_isRich) return;
    _latestRichOffset = offset;
    // 只有正式宿主接受当前页才标记就绪。朗读占有位置时仍可呈现，但不覆盖语音锚点。
    final bool firstPage = !_hasResolvedPosition;
    if (_speechPlayingHere) {
      // 朗读接管期间只补上「位置已落定」，锚点留给朗读端维护。
      if (firstPage) setState(() => _hasResolvedPosition = true);
      return;
    }
    // 普通阅读：把可见偏移作为权威锚点，标记位置已落定并立刻保存。
    setState(() {
      _anchorOffset = offset;
      _hasResolvedPosition = true;
    });
    unawaited(_savePosition());
    // 第一次落定位置后启动自动翻页调度（之前排版可能还在变）。
    if (firstPage) _scheduleAuto();
  }
  // #endregion

  // #region 真实选区批注与前台自动阅读
  /// 清空选区状态并递增选区代数。
  ///
  /// 代数用于让「选区期间挂起的异步操作」在选区已失效后自行放弃。
  void _clearSelection() {
    _selectionActive = false;
    _clearRevision++;
  }

  /// 选区变化：进入选区就暂停自动翻页，并挂起一次位置写入权申请。
  ///
  /// 为什么进入选区要申请写入权：用户选字是明确要操作的信号，
  /// 这时不能让后台的自动翻页或朗读把页面挪走。
  /// 退出选区只清状态，不需要额外动作。
  void _selectionChanged(EbookTextSelection? value) {
    if (!mounted) return;
    // 从「没有选区」变成「有选区」的那一次，才需要挂起写入权申请。
    final bool entering = value != null && !_selectionActive;
    // 选区被清空：复位状态并作废挂起的操作。
    if (value == null && _selectionActive) {
      setState(_clearSelection);
      return;
    }
    // 进入选区：标记、暂停自动翻页、并记住这次写入权申请。
    if (value != null) {
      setState(() => _selectionActive = true);
      _pauseAuto();
      if (entering) _selectionPause = _prepareManual();
    }
  }

  /// 为选区添加批注（纯高亮或带笔记）。
  ///
  /// 关键点：
  /// - 先等选区期间挂起的位置写入权申请完成，避免边选字边被挪位置；
  /// - 带笔记时要等批注编辑弹窗返回，弹窗期间暂停阅读计时；
  /// - 章节号在开始时快照，写完前若换章就放弃，防止批注挂到错误章节。
  Future<void> _annotate(
    EbookTextSelection selection,
    EbookHighlightColor color,
    bool note,
  ) async {
    // 已有批注在写、或书还没加载完时不重复进入。
    if (_annotationBusy || _book == null) return;
    _annotationBusy = true;
    // 快照当前章节：写入是异步的，期间可能已经翻页。
    final int chapter = _chapter;
    try {
      // 等选区期间的写入权申请落定；拿不到就放弃这次批注。
      if (_selectionPause != null && !await _selectionPause!) return;
      if (!mounted) return;
      String text = '';
      if (note) {
        // 弹窗要求本页仍在最前：被别的页面盖住时不该弹出编辑器。
        if (!(ModalRoute.of(context)?.isCurrent ?? false)) return;
        // 编辑弹窗期间暂停阅读计时，回来后恢复。
        _reading?.setVisible(false);
        final (EbookHighlightColor, String)? draft =
            await showEbookAnnotationEditor(
              context,
              quote: selection.quote,
              color: color,
            );
        if (mounted) _scheduleReadingSync();
        // 用户取消编辑就什么都不写。
        if (!mounted || draft == null) return;
        color = draft.$1;
        text = draft.$2;
      }
      try {
        await EbookRepository.addAnnotation(
          widget.bookId,
          chapterIndex: chapter,
          startOffset: selection.startOffset,
          endOffset: selection.endOffset,
          color: color,
          note: text,
          quote: selection.quote,
        );
      } catch (error) {
        // 保存失败保留选区，让用户可以直接重试而不必重新框选。
        _message('高亮或批注保存失败：$error');
        return;
      }
      // 保存成功才清选区，然后重新读一遍批注列表让标记立刻出现在正文上。
      if (mounted) setState(_clearSelection);
      _message('高亮或批注已保存');
      await _reloadAnnotations();
    } finally {
      // 无论成败都要解锁，否则一次失败会让批注功能整体失效。
      _annotationBusy = false;
    }
  }

  /// 取词翻译：对选中的文字请求翻译，并用弹窗展示译文。
  ///
  /// 翻译在后台进行，期间不阻塞阅读；失败时保留选区，用户可直接重试。
  Future<void> _translateSelection(EbookTextSelection selection) async {
    // 已有翻译进行中时不重复进入，避免并发弹出多个译文弹窗。
    if (_translationBusy || _book == null) return;
    // 先清理选中文本：空白或包裹符号不该带进请求。
    final String text = selection.quote.trim();
    // 空选区没有可翻译内容。
    if (text.isEmpty) {
      _message('请先选中要翻译的单词或短语');
      return;
    }
    _translationBusy = true;
    try { // 翻译在后台进行，失败只提示原因，不影响阅读与批注
      final String translated = await EbookWordTranslateService.translate(text);
      // 请求期间页面可能已关闭，此时不再弹窗。
      if (!mounted) return;
      await showEbookTranslationResult(
        context,
        source: text,
        translated: translated,
      );
    } catch (error) {
      // 翻译失败只提示原因，保留选区便于重试。
      if (mounted) _message('翻译失败：$error');
    } finally {
      // 无论成败都解锁，避免一次失败让翻译功能整体失效。
      _translationBusy = false;
    }
  }

  /// 重新从数据库读取批注列表并刷新界面。
  ///
  /// 失败只说「刷新失败」并强调已保存的操作不受影响，
  /// 避免用户以为刚才的批注丢了而重复添加。
  Future<void> _reloadAnnotations() async {
    try {
      final List<EbookAnnotation> items = await EbookRepository.listAnnotations(
        widget.bookId,
      );
      if (mounted) setState(() => _annotations = items);
    } catch (error) {
      _message('批注刷新失败（已保存的操作不受影响）：$error');
    }
  }

  // 暂停保留用户配置但取消当前拍；恢复路由或下一帧本身不能解除用户暂停。
  /// 暂停自动翻页：取消当前这一拍，但保留用户的「已开启」配置。
  ///
  /// 区别很重要：暂停 ≠ 关闭。用户开着自动阅读只是暂时被打断（退后台、选字），
  /// 条件恢复后应该能继续，所以这里只置 `_autoPaused`，不清 `_autoEnabled`。
  void _pauseAuto() {
    _autoTimer?.cancel();
    _autoTimer = null;
    if (_autoEnabled) _autoPaused = true;
  }

  // 调度、执行与页变化确认共用实时门禁，避免一处允许而另一处吞掉controller命令。
  /// 安排下一次自动翻页。
  ///
  /// 每次都先取消旧计时器再重排，保证任何时刻最多只有一个待触发的拍子。
  /// 门禁不通过时直接不排，而不是排一个「到点再判断」的空拍。
  void _scheduleAuto() {
    _autoTimer?.cancel();
    _autoTimer = null;
    if (!mounted || !_canAutoAdvance) return;
    _autoTimer = Timer(
      Duration(milliseconds: (_autoSeconds * 1000).round()),
      () {
        _autoTimer = null;
        _autoStep();
      },
    );
  }

  /// 执行一次自动翻页：富文本交给控制器，TXT 走页码推进或跨章。
  ///
  /// 执行前必须再复核一次门禁，因为计时器触发时状态可能已经变了。
  void _autoStep() {
    // 门禁不通过就什么都不做；下一次调度会在条件恢复时重新安排。
    if (!mounted || !_canAutoAdvance) return;
    if (_isRich) {
      // 富文本由控制器推进一屏，随后立刻安排下一拍。
      _richController.advance();
      _scheduleAuto();
      return;
    }
    final _ReaderLayout? layout = _layout;
    // 排版还没好：直接重排下一拍，等布局就绪再翻。
    if (layout == null) {
      _scheduleAuto();
      return;
    }
    // 章内还有下一页：标记「这是自动翻页」并递增代数，让翻页回调知道要复核权限。
    if (_page + 1 < layout.pages.pageCount) {
      setState(() {
        _autoTurning = true;
        _autoRevision++;
      });
      return;
    }
    // 已经是本章最后一页，走向下一章。
    _autoNextChapter();
  }

  /// 自动翻页跳到下一章；已经是全书末尾就停下并提示。
  ///
  /// 章末回调可能晚于「暂停/被遮挡」发生，所以这里仍要复核实时门禁。
  void _autoNextChapter() {
    // 章末回调可能晚于暂停/遮挡，跨章与章内推进一样必须复核实时前台权限。
    if (!mounted || !_canAutoAdvance) return;
    if (_chapter + 1 < _chapters.length) {
      _applyJump(EbookLocation(chapterIndex: _chapter + 1, offset: 0));
    } else {
      _pauseAuto();
      setState(() {});
      _message('已到全书末尾，自动阅读已暂停；阅读状态仍由你手动设置');
    }
  }

  /// 打开自动阅读设置弹窗（是否开启、几秒一页）。
  ///
  /// 弹窗期间暂停自动翻页并停止计时；关闭后重新评估可见性。
  /// 弹窗返回后再复核一次路由状态——用户可能在弹窗期间切走了。
  Future<void> _configureAuto() async {
    // 正在离开或页面已被遮挡时不弹窗。
    if (_leaving || !_routeVisible) return;
    // 弹窗期间不自动翻页、不计阅读时长。
    _pauseAuto();
    _reading?.setVisible(false);
    final (bool, double)? draft = await showDialog<(bool, double)>(
      context: context,
      builder: (_) =>
          _AutoReadingDialog(enabled: _autoEnabled, seconds: _autoSeconds),
    );
    // 弹窗关闭后恢复统计判定。
    if (mounted) _scheduleReadingSync();
    // pop已把原路由恢复为current；若后来又被其他页覆盖，不接受迟到的继续指令。
    if (!mounted || draft == null || _leaving || !_routeVisible) return;
    setState(() {
      _autoEnabled = draft.$1;
      _autoSeconds = draft.$2;
      _autoPaused = false;
    });
    // 等这一帧让TXT/EPUB宿主收到最新配置与锁定状态，再启动首拍；不依赖重新分页
    // 偶然触发_scheduleAuto，也不在每次build重置倒计时。帧间的新暂停仍由门禁拒绝。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _scheduleAuto();
    });
  }
  // #endregion

  // #region 明确导航、设置、书签与安全退出
  /// 打开一个子页面（目录、书签、批注、搜索），并接受它返回的跳转位置。
  ///
  /// 子页面期间的规则：
  /// - 先暂停自动翻页与阅读计时（用户已经不在正文上）；
  /// - 用 `_navigating` 防止连点叠加打开多个页面；
  /// - 回来后重新读批注，子页面里可能新增或删除了批注。
  Future<void> _navigate(Widget page) async {
    // 正在离开或已经有子页面在开时就忽略。
    if (_leaving || _navigating) return;
    _pauseAuto();
    _reading?.setVisible(false);
    _navigating = true;
    try {
      final EbookLocation? location = await Navigator.of(context)
          .push<EbookLocation>(
            MaterialPageRoute<EbookLocation>(builder: (_) => page),
          );
      if (!mounted) return;
      // 子页面返回了位置就跳过去；返回 null 表示用户只是返回，不跳转。
      if (location != null) await _manualJump(location);
      // 子页面里可能增删了批注，统一刷新一次。
      await _reloadAnnotations();
    } finally {
      // 解锁并恢复阅读统计判定。
      _navigating = false;
      if (mounted) _scheduleReadingSync();
    }
  }

  /// 按全书百分比跳转：滑动选百分比，换算成章节 + 偏移后跳过去。
  Future<void> _progressJump() async {
    // 先把当前阅读位置换算成百分比，作为滑动条的初始值。
    final double current = progressAt(_chapters, _location);
    // 弹窗期间不自动翻页、不计时长。
    _pauseAuto();
    _reading?.setVisible(false);
    final double? value = await showDialog<double>(
      context: context,
      builder: (_) => _ProgressDialog(value: current),
    );
    if (mounted) _scheduleReadingSync();
    // 用户取消（返回 null）就不跳转。
    if (!mounted || value == null) return;
    // 把百分比反算成具体位置再走统一跳转流程。
    await _manualJump(outlineLocationForProgress(_chapters, value));
  }

  /// 打开阅读设置（字号、行距、边距、主题等）。
  ///
  /// 改设置会让排版整体失效，所以流程是：
  /// 记住当前锚点 → 取得位置写入权 → 存设置 → 作废旧排版 → 让新排版按锚点重算。
  /// 这样改完字号后，用户仍然停在原来读到的那句话附近，而不是被打回章首。
  Future<void> _editSettings(BuildContext localContext) async {
    // 设置面板不能重复打开。
    if (_settingsBusy || _leaving) return;
    _settingsBusy = true;
    // 设置期间不自动翻页、不计时长。
    _pauseAuto();
    _reading?.setVisible(false);
    try { // 设置保存失败时提示原因并保留原设置
      final EbookReaderSettingsResult? draft = await showEbookReaderSettings(
        localContext,
        _settings,
      );
      // 用户取消就什么都不改。
      if (!mounted || draft == null) return;
      // 先把当前精确位置记成锚点，再用它去申请位置写入权。
      _captureAnchor();
      if (!await _prepareManual(_location) || !mounted) return; // 取消或取得写入权失败时不保存设置
      try {
        // 每日阅读目标属于这本书设置里的可调项，但按全局目标保存，供统计页统一展示。
        await EbookRepository.saveDailyGoalMinutes(
          draft.settings.dailyGoalMinutes,
        );
        // 恢复全局默认：删除本书覆盖；否则只保存当前这本书的独立设置。
        if (draft.resetToGlobal) {
          await EbookRepository.resetBookReaderSettings(widget.bookId);
        } else { // 非恢复默认：保存本书独立覆盖
          await EbookRepository.saveBookReaderSettings(
            widget.bookId,
            draft.settings,
          );
        }
      } catch (error) {
        // 设置没存上就保持旧设置，避免界面显示新设置但下次打开又变回去。
        _message('阅读设置保存失败：$error');
        return;
      }
      if (!mounted) return; // 重新读取设置期间页面已关闭则放弃
      // 恢复默认后重新读取「全局默认（可能也无覆盖）」，保留设置页其他改动。
      final EbookReaderSettings next = draft.resetToGlobal
          ? await EbookRepository.getReaderSettings(bookId: widget.bookId)
          : draft.settings;
      if (!mounted) return; // 重新读取默认设置期间页面已关闭则放弃应用
      setState(() {
        // 再抓一次锚点：上面几次 await 期间用户可能又翻了一页。
        _captureAnchor();
    _settings = next;
    // 设置保存后立刻应用屏幕常亮开关。
    unawaited(_applyKeepAwake(_settings.keepAwake));
        // 图文宿主内部按新尺寸重排并保留当前图片身份，不销毁同锚点的连续图片页。
        // 只有明确书签/搜索/语音跳转才推进navigationRevision。
        _invalidateLayout();
      });
      _message(draft.resetToGlobal ? '已恢复全局默认阅读设置' : '本书阅读设置已保存');
    } finally {
      // 解锁并恢复统计判定。
      _settingsBusy = false;
      if (mounted) _scheduleReadingSync(); // 解锁后页面仍在才恢复统计同步
    }
  }

  /// 在当前位置添加书签。
  ///
  /// 三个前置条件缺一不可：没有并发操作、位置已落定（否则会记到错地方）、书已加载。
  /// 同一位置重复添加会被拒绝并提示，不产生重复书签。
  Future<void> _addBookmark() async {
    // 位置没落定就加书签会记到章首，所以直接不响应。
    if (_bookmarkBusy || !_hasResolvedPosition || _book == null || _leaving) {
      return;
    }
    _bookmarkBusy = true;
    // 加书签期间暂停自动翻页，否则刚记下的位置立刻失效。
    _pauseAuto();
    // 快照当前位置：后面有 await，页面可能已经翻走。
    final EbookLocation location = _location;
    try {
      final List<EbookBookmark> bookmarks = await EbookRepository.listBookmarks(
        widget.bookId,
      );
      if (!mounted) return;
      // 同一章节同一偏移已有书签：提示而不是重复插入。
      if (bookmarks.any(
        (EbookBookmark b) =>
            b.chapterIndex == location.chapterIndex &&
            b.offset == location.offset,
      )) {
        // 这个位置已经有书签：不重复添加，直接带用户去书签列表看现有的。
        await _navigate(
          EbookBookmarksPage(bookId: widget.bookId, chapters: _chapters),
        );
        return;
      }
      // 输入备注期间暂停阅读计时。
      _reading?.setVisible(false);
      final String? label = await showEbookTextDialog(
        context,
        title: '添加当前文字书签',
        initialValue: _chapters[location.chapterIndex].title,
        label: '备注',
        allowEmpty: true,
      );
      if (mounted) _scheduleReadingSync();
      if (!mounted || label == null) return;
      await EbookRepository.addBookmark(
        widget.bookId,
        chapterIndex: location.chapterIndex,
        offset: location.offset,
        label: label,
      );
      _message('书签已保存');
    } catch (error) {
      _message('书签读取或添加失败：$error');
    } finally {
      _bookmarkBusy = false;
    }
  }

  /// 切换全屏状态。
  ///
  /// 两个细节：
  /// - 切换前先记住锚点：全屏与否会改变可用高度，排版要重算，必须保住阅读位置；
  /// - 退出全屏时强制显示工具栏，否则用户找不到返回按钮。
  Future<void> _setFullscreen(bool next) async {
    if (!mounted || next == _fullscreen) return;
    setState(() {
      _captureAnchor();
      _fullscreen = next;
      // 退出全屏时工具栏必须可见，否则用户会看不到返回按钮。
      if (next) {
        _chrome = false;
      } else {
        _chrome = true;
      }
      // 改变可用高度交给图文宿主重排，长图页不因退出全屏跳到同偏移的正文。
      _invalidateLayout();
    });
    try {
      // 系统栏也跟着切：进入用沉浸式，退出恢复普通显示。
      await SystemChrome.setEnabledSystemUIMode(
        next ? SystemUiMode.immersiveSticky : SystemUiMode.edgeToEdge,
      );
    } catch (error) {
      // 系统栏切换失败只提示，界面状态已经改了，不回滚以免用户困惑。
      _message('系统全屏设置失败：$error');
    }
  }

  /// 退出流程的公共校验：页面还在、且阅读页仍是最前面的路由。
  ///
  /// 每个 await 之后都要调它。退出过程中用户可能点通知跳去别处，
  /// 这时不该继续弹「进度未保存」或恢复系统栏——那些动作会打乱用户的新页面。
  bool _continueExit(ModalRoute<void>? readerRoute) {
    // 页面已销毁：直接失败。
    if (!mounted) return false;
    // 阅读页已经不在最前：复位退出标记，取消这次退出流程。
    if (readerRoute == null || !readerRoute.isCurrent) {
      setState(() {
        _leaving = false;
        _allowPop = false;
      });
      return false;
    }
    return true;
  }

  /// 安全退出阅读页：停计时 → 存位置 → 刷进度 → 必要时询问用户 → 关闭 → 转场后恢复系统栏。
  ///
  /// 为什么这么啰嗦：退出是唯一可能丢进度的时刻。每一步之间都复核路由，
  /// 且位置保存失败时明确询问「取消退出重试」还是「仍然退出」，
  /// 而不是静默吞掉阅读位置。
  Future<void> _exit() async {
    // 已经在退出中就不重复执行（连点返回会触发多次）。
    if (_leaving) return;
    final ModalRoute<void>? readerRoute = ModalRoute.of<void>(context);
    if (!mounted || !_continueExit(readerRoute)) return;
    // 退出期间不再自动翻页，并立刻停止阅读计时。
    _pauseAuto();
    setState(() => _leaving = true);
    _syncReading();
    // 统计收尾独立报告失败，不把它混成位置保存失败或阻塞用户退出。
    await _reading?.flush();
    if (!mounted || !_continueExit(readerRoute)) return;
    // 保存最终位置；失败时下面会问用户要不要仍然退出。
    final bool saved = await _savePosition();
    if (!mounted || !_continueExit(readerRoute)) return;
    await EbookRepository.flushProgress();
    if (!mounted || !_continueExit(readerRoute)) return;
    if (!saved) {
      // 位置没存上：给「取消退出（回去重试）」与「仍然退出」两个选择，
      // 不替用户承担丢进度的后果。
      final bool? leave = await showDialog<bool>(
        context: context,
        builder: (BuildContext dialogContext) => AlertDialog(
          title: const Text('进度尚未保存'),
          content: const Text('退出后可能无法恢复当前位置。可以取消后重试，或仍然退出。'),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('取消退出'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('仍然退出'),
            ),
          ],
        ),
      );
      if (!mounted || !_continueExit(readerRoute)) return;
      // 用户选择取消：复位退出标记，留在阅读页继续读。
      if (leave != true) {
        setState(() {
          _leaving = false;
          _allowPop = false;
        });
        return;
      }
    }
    // 先关闭并完成整页右滑，再恢复系统栏；否则当前页会在转场前退出全屏，看起来卡顿。
    _exitTransition = true;
    // 允许 PopScope 放行，并在帧后执行真正的关闭。
    setState(() => _allowPop = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_continueExit(readerRoute)) return;
      Navigator.of(context).pop();
      // completed 在退场动画结束、路由从栈移除后才完成；此时恢复普通栏位不会打断返回动画。
      unawaited(readerRoute!.completed.then((_) => _restoreSystemBars()));
    });
  }
  // #endregion

  // #region 纸面、工具栏与一致测量
  @override
  Widget build(BuildContext context) {
    // didChangeDependencies已订阅路由变化；重建与异步门禁都读实时状态，
    // 避免弹窗退出时旧Inherited快照把用户刚确认的继续指令再次暂停。
    final bool routeVisible = _routeVisible;
    _readingBodyVisible = false;
    _scheduleReadingSync();
    // 当前页不在最上层（被弹窗或别的页盖住）：
    // 暂停自动阅读并停止计时，避免把「后台挂着」算成阅读时长。
    if (!routeVisible) {
      _pauseAuto();
      _reading?.setVisible(false);
    }
    // 被弹窗或子页盖住时才退出全屏；正常返回转场中保持沉浸，不能提前露出普通栏位。
    // 用 _coverExitScheduled 防重入，避免同一帧排多次。
    if (!routeVisible &&
        !_exitTransition &&
        _fullscreen &&
        !_coverExitScheduled) {
      _coverExitScheduled = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _coverExitScheduled = false;
        // 回调真正执行时才检查：页面仍不可见才退出全屏，避免可见后又误退。
        if (mounted && !_routeVisible) {
          unawaited(_setFullscreen(false));
        }
      });
    }
    final Color background = Color(_settings.theme.backgroundArgb),
        foreground = Color(_settings.theme.textArgb);
    // 阅读页自带一套主题：纸面背景与文字色来自阅读设置，而不是全局主题。
    // 亮度跟着是否夜间模式走，种子色固定为棕，保证控件配色与纸面协调。
    final ThemeData theme = ThemeData(
      useMaterial3: true,
      brightness: _settings.theme == EbookTheme.night
          ? Brightness.dark
          : Brightness.light,
      colorSchemeSeed: Colors.brown,
      scaffoldBackgroundColor: background,
      appBarTheme: AppBarTheme(
        backgroundColor: background,
        foregroundColor: foreground,
      ),
    );
    return PopScope<void>(
      // 是否允许直接返回由 _allowPop 决定（有待保存的进度或正在退出时要拦住）。
      canPop: _allowPop,
      onPopInvokedWithResult: (bool didPop, Object? result) {
        // 被拦住时走统一的退出流程，由它负责保存与确认。
        if (!didPop) unawaited(_exit());
      },
      child: Theme(
        data: theme,
        child: Builder(
          builder: (BuildContext localContext) => Scaffold(
            backgroundColor: background,
            // 全屏时不用 Scaffold 的 appBar/bottomNavigationBar：它们会挤压正文高度，
            // 一浮现就重排分页并改变当前页。改为正文之上的浮层，阅读位置不动。
            appBar: _fullscreen ? null : _topBar(localContext),
            body: SafeArea(
              child: Stack(
                children: <Widget>[
                  Positioned.fill(child: _readerBody(localContext)),
                  // 亮度遮罩只压暗正文区域，忽略指针不拦截选字/翻页；全屏浮条在其上保持可读。
                  if (_settings.dim > 0)
                    Positioned.fill(
                      child: IgnorePointer(
                        child: ColoredBox(
                          color: Colors.black.withValues(alpha: _settings.dim),
                        ),
                      ),
                    ),
                  if (_fullscreen && _chrome) _fullscreenChrome(localContext), // 全屏且工具栏显示时叠加浮层
                ],
              ),
            ),
            bottomNavigationBar: _fullscreen ? null : _bottomBar(localContext),
            floatingActionButton: _chromeFab(background, foreground),
          ),
        ),
      ),
    );
  }

  // #region 顶栏、工具栏与全屏浮层
  // 顶部栏：返回、书名、加书签、全屏切换；全屏时作为浮层复用同一套。
  AppBar _topBar(BuildContext localContext) => AppBar(
    leading: IconButton(
      tooltip: '返回书架',
      onPressed: _leaving ? null : _exit,
      icon: const Icon(Icons.arrow_back),
    ),
    title: Text(
      _book?.title ?? '未命名书籍',
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
    ),
    actions: <Widget>[
      IconButton(
        tooltip: '添加当前文字书签',
        onPressed: !_hasResolvedPosition || _leaving ? null : _addBookmark,
        icon: const Icon(Icons.bookmark_add_outlined),
      ),
      IconButton(
        tooltip: _fullscreen ? '退出全屏' : '全屏',
        onPressed: _leaving ? null : () => _setFullscreen(!_fullscreen),
        icon: Icon(_fullscreen ? Icons.fullscreen_exit : Icons.fullscreen),
      ),
    ],
  );

  // 全屏浮层：顶部与底部两块半透明浮条，叠加在正文之上，不改变正文高度。
  Widget _fullscreenChrome(BuildContext localContext) {
    final Color background = Color(_settings.theme.backgroundArgb);
    return Positioned.fill(
      child: IgnorePointer(
        ignoring: _leaving,
        child: Column(
          children: <Widget>[
            // 顶部浮条自带背景，压在纸面上仍能看清图标。
            Material(
              color: background.withValues(alpha: 0.96),
              child: _topBar(localContext),
            ),
            const Spacer(),
            Material(
              color: background.withValues(alpha: 0.96),
              child: _bottomBar(localContext),
            ),
          ],
        ),
      ),
    );
  }

  // 正文区：错误、加载、章节内容；点中间的判定也挂在这一层。
  Widget _readerBody(BuildContext localContext) {
    // 正文颜色仍取自阅读主题；背景由 Scaffold 承担，这里不需要。
    final Color foreground = Color(_settings.theme.textArgb);
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints bodyConstraints) {
        final Size bodySize = bodyConstraints.biggest;
        return Listener(
          // 用原始指针监听而不是手势识别器：不参与手势竞争，
          // 正文的选字、翻页照旧，轻点只做「浮现/收起工具栏」。
          behavior: HitTestBehavior.translucent,
          onPointerDown: _onPointerDown,
          onPointerUp: (PointerUpEvent event) => _onPointerUp(event, bodySize),
          child: _error != null
              ? _ReaderError(message: _error!, onRetry: _load, onExit: _exit)
              : _book == null
              ? const Center(child: CircularProgressIndicator())
              : _chapters.isEmpty
              ? _ReaderError(
                  message: '未解析出任何章节内容',
                  onRetry: _load,
                  onExit: _exit,
                )
              : Column(
                  children: <Widget>[
                    // 顶部阅读进度条（仅非全屏显示，全屏时为了少占一行高度隐去）。
                    if (!_fullscreen)
                      LinearProgressIndicator(
                        minHeight: 2,
                        value: progressAt(_chapters, _location),
                      ),
                    if (_autoEnabled && !_fullscreen)
                      // 自动阅读状态行：已暂停/朗读接管时明确告知。
                      Text(
                        '自动阅读 ${_autoSeconds.toStringAsFixed(0)}秒 · ${_autoPaused || _speech.state.playing ? '已暂停/朗读接管' : '前台运行'}',
                      ),
                    Expanded(
                      // 离开过程中（_leaving）屏蔽所有点击，防止重复触发退出。
                      child: IgnorePointer(
                        ignoring: _leaving,
                        child: LayoutBuilder(
                          builder:
                              (
                                BuildContext context,
                                BoxConstraints constraints,
                              ) {
                                final Size outer = Size(
                                  constraints.maxWidth,
                                  constraints.maxHeight,
                                );
                                final double footer = _fullscreen
                                    ? 0
                                    : _ChapterPage.footerHeight;
                                final Size textSize = Size(
                                  // 文字区：外框减两侧边距、上下边距，
                                  // 再扣掉页脚高度与 2 像素测量误差余量。
                                  outer.width -
                                      _settings.insetLeft -
                                      _settings.insetRight,
                                  outer.height -
                                      _settings.insetTop -
                                      _settings.insetBottom -
                                      footer -
                                      2,
                                );
                                // 文字区太小（如横屏 + 大边距）：不排版，
                                // 提示用户调整，并把阅读计时停掉。
                                if (textSize.width <= 40 ||
                                    textSize.height <= 40) {
                                  _readingRichPresented = false;
                                  _reading?.setVisible(false);
                                  return const Center(
                                    child: Text('阅读区域过小，请调整屏幕或边距'),
                                  );
                                }
                                final Locale? locale =
                                    Localizations.maybeLocaleOf(localContext);
                                // 不继承主题时，SelectableText要求同时明确字号和基线；
                                // 在共用样式处补齐，确保TXT分页测量与图文选字渲染一致。
                                // 这份样式是分页测量与渲染共用的唯一来源。
                                final TextStyle style = TextStyle(
                                  inherit: false,
                                  fontSize: _settings.fontSize,
                                  textBaseline: TextBaseline.alphabetic,
                                  height: _settings.lineHeight,
                                  color: foreground,
                                  // 字体族由设置决定；技术书可切换等宽字体。
                                  fontFamily: switch (_settings.fontFamily) {
                                    EbookFontFamily.serif => 'serif', // 衬线族字体标识
                                    EbookFontFamily.sans => 'sans-serif', // 无衬线族字体标识
                                    EbookFontFamily.mono => 'monospace', // 等宽族字体标识
                                    EbookFontFamily.system => null, // 系统默认不指定字体族
                                  },
                                );
                                // 图文书（EPUB）：先确认本章已加载且旧位置已迁移，
                                // 否则排队分页并显示开篇过渡文字。
                                if (_isRich) {
                                  final EbookReaderChapter? loaded = _document
                                      ?.available(_chapter);
                                  if (!_richReady || // 富文本未就绪时先显示过渡
                                      _pendingLegacy != null ||
                                      loaded == null) {
                                    _queuePages(outer, textSize, style, locale);
                                    return _openingText(style, locale) ??
                                        const Center(
                                          child: CircularProgressIndicator(),
                                        );
                                  }
                                  // 没有 blocks 时退回整章纯文本，至少让内容可见。
                                  final String fallback = loaded.blocks == null
                                      ? chapterFullText(loaded.chapter)
                                      : '';
                                  final List<EbookRichBlock> blocks =
                                      loaded.blocks ??
                                      <EbookRichBlock>[
                                        EbookRichBlock(
                                          kind: EbookRichBlockKind.text,
                                          startOffset: 0,
                                          endOffset: fallback.length,
                                          text: fallback,
                                        ),
                                      ];
                                  _readingBodyVisible = true;
                                  // 记下「呈现时的章与代次」：异步回调回来时用它判断
                                  // 这次呈现是否仍属于当前这一页，避免旧页的状态串到新页。
                                  final int presentedChapter = _chapter;
                                  final int presentedRevision = _generation;
                                  return EbookRichView(
                                    // key 用章号：换章后整块重建，不残留上一章的状态。
                                    key: ValueKey<int>(_chapter),
                                    fileName: _book!.fileName,
                                    chapterIndex: _chapter,
                                    blocks: blocks,
                                    targetOffset: _anchorOffset,
                                    navigationRevision: _richNavigationRevision,
                                    style: style,
                                    locale: locale,
                                    // EPUB 图文视图也用四边独立边距。
                                    margin: _settings.insetLeft,
                                    paragraphSpacing: _settings.paragraphSpacing,
                                    firstLineIndent: _settings.firstLineIndent,
                                    codeMonospace: _settings.codeMonospace,
                                    fullscreen: _fullscreen,
                                    hasPreviousChapter: _chapter > 0,
                                    hasNextChapter:
                                        _chapter + 1 < _chapters.length,
                                    inputLocked: _manualBusy || _leaving,
                                    selectionActive: _selectionActive,
                                    allowAutoAdvance: _canAutoAdvance,
                                    onBeforePageTurn: _beforeRichPageTurn,
                                    onCrossChapter: _richCrossChapter,
                                    annotations: _chapterAnnotations,
                                    searchHit: _chapterHit,
                                    clearRevision: _clearRevision,
                                    onSelection: _selectionChanged,
                                    onAnnotate: (
                                      EbookTextSelection s,
                                      EbookHighlightColor c,
                                      bool n,
                                    ) => unawaited(_annotate(s, c, n)),
                                    // 取词翻译：把选中文字交给阅读页发起翻译请求。
                                    onTranslate: (EbookTextSelection s) =>
                                        unawaited(_translateSelection(s)),
                                    onVisibleOffset: _richVisible,
                                    onContentPresented: (bool value) {
                                      // 回传的「已呈现」只在仍是同一章同一代次时采纳。
                                      if (!mounted ||
                                          presentedChapter != _chapter ||
                                          presentedRevision != _generation) {
                                        return;
                                      }
                                      _richPresented(value);
                                    },
                                    onUserScroll: () =>
                                        unawaited(_richManualScroll()),
                                    controller: _richController,
                                    openingText: _openingText(style, locale),
                                    onChapterEnd: _autoNextChapter,
                                  );
                                }
                                // 纯文本书：需要一份与当前尺寸/样式匹配的排版结果，
                                // 不匹配就重新排队分页（先给过渡文字）。
                                final _ReaderLayout? layout = _layout;
                                if (layout == null || // 排版未匹配时排队重算
                                    layout.outerSize != outer ||
                                    layout.pages.layoutSize != textSize ||
                                    layout.pages.textStyle != style ||
                                    layout.pages.locale != locale) {
                                  _queuePages(outer, textSize, style, locale);
                                  return _openingText(style, locale) ??
                                      const Center(
                                        child: CircularProgressIndicator(),
                                      );
                                }
                                _readingBodyVisible = true;
                                // 排版就绪：交给分页容器渲染。
                                return _pager(layout);
                              },
                        ),
                      ),
                    ),
                  ],
                ),
        );
      },
    );
  }

  // 清选区用浮层；全屏时不再常驻「退出全屏」按钮，改由工具栏里的按钮控制。
  Widget? _chromeFab(Color background, Color foreground) => _selectionActive
      ? FloatingActionButton.small(
          tooltip: '清除选择后恢复翻页',
          onPressed: () => setState(_clearSelection),
          child: const Icon(Icons.close),
        )
      : null;

  /// 常用动作带文字常驻，低频操作放进更多，窄屏允许自然换行。
  Widget _bottomBar(BuildContext localContext) => SafeArea(
    top: false,
    child: Padding(
      padding: const EdgeInsets.all(4),
      child: Wrap(
        alignment: WrapAlignment.spaceEvenly,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: <Widget>[
          TextButton.icon(
            onPressed: _book == null || _leaving
                ? null
                : () => _navigate(
                    EbookTocPage(chapters: _chapters, currentChapter: _chapter),
                  ),
            icon: const Icon(Icons.list),
            label: const Text('目录'),
          ),
          TextButton.icon(
            onPressed: _chapters.isEmpty || _leaving ? null : _progressJump,
            icon: const Icon(Icons.percent),
            label: const Text('进度'),
          ),
          TextButton.icon(
            onPressed: _leaving ? null : () => _editSettings(localContext),
            icon: const Icon(Icons.tune),
            label: const Text('设置'),
          ),
          // 听书仍由原组件独立订阅后台，不把折叠菜单变成新的朗读状态持有者。
          EbookSpeechControls(
            bookId: widget.bookId,
            location: () => _location,
            onUserAction: _pauseAuto,
          ),
          TextButton.icon(
            onPressed: _leaving ? null : _showMoreTools,
            icon: const Icon(Icons.more_horiz),
            label: const Text('更多'),
          ),
        ],
      ),
    ),
  );

  /// 更多面板只返回动作，退场后再导航，避免子页压到未关闭的弹层上。
  Future<void> _showMoreTools() async {
    // 退出中不再打开新面板，避免保存进度与导航交叉。
    if (_leaving) return;
    final String? action = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      builder: (BuildContext sheetContext) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              // 列表自带文字，不要求用户记忆图标；能力条件仍沿用原阅读器状态。
              for (final (String, IconData, String, bool) item
                  in <(String, IconData, String, bool)>[
                    (
                      'previous',
                      Icons.navigate_before,
                      '上一章',
                      _chapter > 0 && !_selectionActive,
                    ),
                    (
                      'next',
                      Icons.navigate_next,
                      '下一章',
                      _chapter + 1 < _chapters.length && !_selectionActive,
                    ),
                    ('search', Icons.search, '全文搜索', _book != null),
                    (
                      'bookmarks',
                      Icons.bookmarks_outlined,
                      '书签',
                      _book != null,
                    ),
                    ('annotations', Icons.format_quote, '批注列表', _book != null),
                    ('auto', Icons.timer_outlined, '自动翻页（前台）', true),
                    ('statistics', Icons.bar_chart_outlined, '正文停留统计', true),
                    (
                      'compatibility',
                      Icons.info_outline,
                      '缺图与格式兼容摘要',
                      _document != null,
                    ),
                    // 文本处理：净化干扰文字、简繁转换与 TXT 自定义分章（TXT 最常用）。
                    (
                      'text_rules',
                      Icons.text_fields,
                      '文本处理（净化/简繁/分章）',
                      _book != null,
                    ),
                  ])
                ListTile(
                  enabled: item.$4,
                  leading: Icon(item.$2),
                  title: Text(item.$3),
                  onTap: () => Navigator.of(sheetContext).pop(item.$1),
                ),
            ],
          ),
        ),
      ),
    );
    // 用户取消或旧路由失效时不执行迟到动作，也不跳到另一个覆盖页面上。
    if (!mounted ||
        _leaving ||
        action == null ||
        !(ModalRoute.of(context)?.isCurrent ?? false)) {
      return;
    }
    switch (action) {
      // 翻章仍使用原跳转边界，保留位置写入、朗读协调和分页逻辑。
      case 'previous':
        // 未处于选区且确有上一章时才跳转，避免选字菜单误切章节。
        if (_chapter > 0 && !_selectionActive) {
          await _manualJump(
            EbookLocation(chapterIndex: _chapter - 1, offset: 0),
            lastPage: true,
          );
        }
      // 下一章沿用手动跳转入口，统一保存阅读位置。
      case 'next':
        // 末章或选字中保持原页，禁止越界章节定位。
        if (_chapter + 1 < _chapters.length && !_selectionActive) {
          await _manualJump(
            EbookLocation(chapterIndex: _chapter + 1, offset: 0),
          );
        }
      // 搜索需有书籍身份，命中结果返回后只更新本次阅读高亮。
      case 'search':
        // 命中范围只应用到仍挂载的本阅读页，不改变书签或原文。
        if (_book == null) return;
        await _navigate(
          EbookSearchPage(
            book: _book!,
            chapters: _chapters,
            onHitSelected: (EbookSearchHit hit) {
              // 搜索回调只更新仍存活的阅读页，防止已离页结果污染新路由。
              if (mounted) setState(() => _searchHit = hit);
            },
          ),
        );
      // 书签页使用本书身份和章节快照，返回后由统一导航同步位置。
      case 'bookmarks':
        // 书签页返回的位置仍走统一的阅读导航。
        await _navigate(
          EbookBookmarksPage(bookId: widget.bookId, chapters: _chapters),
        );
      // 批注管理仍隔离在本书路由，不让摘要扫描参与正文编辑。
      case 'annotations':
        // 批注页保留原编辑与导出能力，面板只调整入口层级。
        await _navigate(
          EbookAnnotationsPage(bookId: widget.bookId, chapters: _chapters),
        );
      // 自动阅读继续使用原配置入口，兼容摘要不改变自动翻页。
      case 'auto':
        // 继续沿用用户明确设置的自动阅读间隔和暂停规则。
        await _configureAuto();
      // 统计只读取已有阅读数据，不把兼容扫描算作阅读时长。
      case 'statistics':
        // 统计只展示前台正文停留，不把它改称实际阅读量。
        await _readingStatistics();
      // 仅已加载文档才能扫描，复用统一子页导航暂停当前阅读活动。
      case 'compatibility':
        // 只读摘要不改变位置，用户离开摘要后沿用原阅读会话。
        if (_document != null)
          await _navigate(
            EbookCompatibilityPage(document: _document!, rich: _isRich),
          );
      // 文本处理规则：按本书设置净化、简繁与自定义分章，保存后重开阅读生效。
      case 'text_rules':
        await _editTextRules();
    }
  }
  // #endregion

  /// 打开本书文本处理规则弹窗：简繁转换、干扰文字替换净化、TXT 自定义分章正则。
  Future<void> _editTextRules() async {
    final int? bookId = _book?.id;
    // 没有稳定书身份时无法按书保存规则。
    if (bookId == null) return;
    final EbookTextRules initial = await EbookRepository.getTextRules(bookId);
    if (!mounted) return; // 读取规则期间页面已关闭则不再弹窗
    final EbookTextRules? result = await showDialog<EbookTextRules>(
      context: context,
      builder: (_) => _TextRulesDialog(initial: initial),
    );
    // 用户取消时保持原规则不变。
    if (result == null || !mounted) return;
    try { // 保存规则失败时只提示，不影响正文
      await EbookRepository.saveTextRules(bookId, result);
      // 规则变化后当前内存正文仍是旧规则结果，提示重开阅读生效。
      _message('文本处理规则已保存，重新打开本书后生效');
    } catch (error) {
      // 保存失败只提示，原规则与正文不受影响。
      _message('保存文本处理规则失败：$error');
    }
  }

  /// 用当前排版快照构造分页容器。
  ///
  /// 页序上多出两类「过渡页」：上一章的返回提示页（offset=1 时占首项）
  /// 与下一章的前进提示页（末项）。它们让翻到边界时给出明确去处，
  /// 而不是一个翻不动的空白页。
  Widget _pager(_ReaderLayout layout) {
    final ChapterPages pages = layout.pages;
    final List<EbookChapterInfo> chapters = _chapters;
    final int chapter = layout.chapterIndex;
    final bool fullscreen = _fullscreen;
    final int offset = chapter > 0 ? 1 : 0;
    final List<EbookAnnotation> annotations = _chapterAnnotations;
    final EbookSearchHit? hit = _chapterHit;
    return _PagerHost(
      // key 用整份布局：排版一换就重建分页宿主，不残留旧页码。
      key: ValueKey<_ReaderLayout>(layout),
      // 总页数 = 本章页数 + 可选的前一章提示页 + 可选的下一章提示页。
      itemCount:
          pages.pageCount + offset + (chapter + 1 < chapters.length ? 1 : 0),
      initialIndex: offset + _page,
      locked: _selectionActive || _manualBusy,
      autoRevision: _autoRevision,
      animation: _settings.pageTurnAnimation,
      scrollMode: _settings.scrollMode,
      turnRevision: _volumeTurnRevision,
      turnDirection: _volumeTurnDirection,
      onPageChanged: (int index) => unawaited(_pageChanged(layout, index)),
      buildPage: (BuildContext context, int index) {
        // 第 0 项且不是首章：返回上一章的过渡提示页。
        if (offset == 1 && index == 0) {
          return _TransitionHint(text: '返回上一章\n${chapters[chapter - 1].title}');
        }
        final int page = index - offset;
        // 超过本章页数：进入下一章的过渡提示页。
        if (page >= pages.pageCount) {
          return _TransitionHint(text: '进入下一章\n${chapters[chapter + 1].title}');
        }
        // 正常正文页：数据、样式、边距、页码、进度、批注与命中都来自本层快照。
        return _ChapterPage(
          data: pages.page(page),
          style: pages.textStyle,
          locale: pages.locale,
          padding: layout.padding,
          pageNumber: page + 1,
          totalPages: pages.pageCount,
          fullscreen: fullscreen,
          progress: progressAt(
            chapters,
            EbookLocation(
              chapterIndex: chapter,
              offset: pages.page(page).startOffset,
            ),
          ),
          annotations: annotations,
          searchHit: hit,
          clearRevision: _clearRevision,
          onSelection: _selectionChanged,
          onAnnotate: (EbookTextSelection s, EbookHighlightColor c, bool n) =>
              unawaited(_annotate(s, c, n)),
          // 取词翻译：纯文本书同样提供翻译入口。
          onTranslate: (EbookTextSelection s) => unawaited(_translateSelection(s)),
        );
      },
    );
  }
  // #endregion
}

// #region 布局快照与宿主控制器生命周期
class _ReaderLayout {
  const _ReaderLayout({
    required this.pages,
    required this.chapterIndex,
    required this.outerSize,
    required this.padding,
  });
  final ChapterPages pages;
  final int chapterIndex;
  final Size outerSize;
  final EdgeInsets padding;
  // 缓存分页身份可能相同，明确跳页仍需要新宿主initialPage，不复用已挂载控制器。
  _ReaderLayout copyIdentity() => _ReaderLayout(
    pages: pages,
    chapterIndex: chapterIndex,
    outerSize: outerSize,
    padding: padding,
  );
}

/// 分页视图宿主：把「页码控制」与「自动翻页动画」从阅读页里拆出来。
///
/// 拆出去是为了让 PageController 的生命周期跟着这一份排版走：
/// 换章或改字号时整块重建，不会残留上一份排版留下的页码。
class _PagerHost extends StatefulWidget {
  /// 创建分页宿主：控制器与自动翻页动画逻辑在下面那个 State 里。
  const _PagerHost({
    super.key,
    required this.itemCount,
    required this.initialIndex,
    required this.onPageChanged,
    required this.buildPage,
    required this.locked,
    required this.autoRevision,
    required this.animation,
    required this.scrollMode,
    required this.turnRevision,
    required this.turnDirection,
  });
  final int itemCount, initialIndex, autoRevision;
  final ValueChanged<int> onPageChanged;
  final IndexedWidgetBuilder buildPage;
  final bool locked;
  final EbookPageTurnAnimation animation;
  final bool scrollMode;
  final int turnRevision, turnDirection;

  /// 创建翻页宿主状态；PageController 与自动翻页的动画逻辑活在下面那个 State 里。
  @override
  State<_PagerHost> createState() => _PagerHostState();
}

/// 分页视图的宿主状态：持有 PageController，并在「自动翻页代数」变化时动画翻页。
///
/// 为什么用代数而不是直接命令：自动翻页是异步的动画，
/// 用递增代数可以保证每一次自动翻页请求都只被执行一次，
/// 且只有 `autoRevision` 真的变了才动画——普通重建不会让页面乱跳。
class _PagerHostState extends State<_PagerHost> {
  // 页码控制器在字段初始化时创建；初始页由外部传入。
  late final PageController _controller = PageController(
    initialPage: widget.initialIndex,
  );

  /// 组件更新时检查是否需要执行一次自动翻页动画。
  ///
  /// 三个条件都要满足：自动翻页代数变了（是新请求）、当前没有被锁住（用户没在选字/拖动）、
  /// 且控制器已经挂到视图上（否则拿不到当前页码）。
  @override
  void didUpdateWidget(covariant _PagerHost oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 音量键翻页：代次变化且未被锁住时，按方向翻一页。
    if (oldWidget.turnRevision != widget.turnRevision &&
        !widget.locked &&
        _controller.hasClients) {
      final int current = _controller.page?.round() ?? widget.initialIndex;
      final int target =
          (current + widget.turnDirection).clamp(0, widget.itemCount - 1).toInt(); // 目标页变化才动画翻页
      if (target != current) {
        unawaited(
          _controller.animateToPage(
            target,
            duration: const Duration(milliseconds: 250),
            curve: Curves.easeInOut,
          ),
        );
      }
    }
    // 只有代数变化才是新的自动翻页请求；普通重建不触发翻页。
    if (oldWidget.autoRevision != widget.autoRevision &&
        !widget.locked &&
        _controller.hasClients) {
      // 以当前实际页为基准 +1，避免用可能过期的状态页码。
      final int next = (_controller.page?.round() ?? widget.initialIndex) + 1;
      // 已经是最后一页就不再动画（跨章由上层负责）。
      if (next < widget.itemCount) {
        // 翻页动画时长由设置决定；none 用 1ms 等同直接切换。
        final Duration duration = switch (widget.animation) { // 无动画等同直接切换
          EbookPageTurnAnimation.none => const Duration(milliseconds: 1), // 淡入淡出动画时长
          EbookPageTurnAnimation.fade => const Duration(milliseconds: 420), // 滑动动画时长
          EbookPageTurnAnimation.slide => const Duration(milliseconds: 350),
        };
        unawaited(
          _controller.animateToPage(
            next,
            duration: duration,
            curve: widget.animation == EbookPageTurnAnimation.fade
                ? Curves.ease
                : Curves.easeInOut,
          ),
        );
      }
    }
  }

  /// 横向分页视图；被锁住时禁用滚动，防止用户和自动翻页同时挪动页面。
  @override
  Widget build(BuildContext context) => PageView.builder(
    controller: _controller,
    // 上下滚动模式下 PageView 改成纵向；淡入淡出/无动画仍用横向分页。
    scrollDirection: widget.scrollMode ? Axis.vertical : Axis.horizontal,
    clipBehavior: Clip.none,
    // 锁定时用 NeverScrollable 完全禁用滑动，否则用户手指会和动画抢位置。
    physics: widget.locked
        ? const NeverScrollableScrollPhysics()
        : const PageScrollPhysics(),
    itemCount: widget.itemCount,
    onPageChanged: widget.onPageChanged,
    itemBuilder: widget.buildPage,
  );

  /// 释放 PageController；它由本 State 创建，必须自己释放。
  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }
}

/// 单页正文：可选中文本 + 页脚页码。
///
/// 页脚高度由 `footerHeight` 预留，即使全屏隐藏页脚，
/// 上层排版也按同一高度计算行数，保证切全屏不会让正文重新折行。
class _ChapterPage extends StatelessWidget {
  /// 构造：页内容、位置、批注与回调齐备；翻译回调与批注回调同源。
  const _ChapterPage({
    required this.data,
    required this.style,
    required this.locale,
    required this.padding,
    required this.pageNumber,
    required this.totalPages,
    required this.fullscreen,
    required this.progress,
    required this.annotations,
    required this.searchHit,
    required this.clearRevision,
    required this.onSelection,
    required this.onAnnotate,
    required this.onTranslate,
  });
  final EbookPageData data;
  final TextStyle style;
  final Locale? locale;
  final EdgeInsets padding;
  final int pageNumber, totalPages, clearRevision;
  final bool fullscreen;
  final double progress;
  final List<EbookAnnotation> annotations;
  final EbookSearchHit? searchHit;
  final ValueChanged<EbookTextSelection?> onSelection;
  final EbookAnnotateCallback onAnnotate;

  /// 取词翻译回调：与正文页共用同一入口。
  final EbookTranslateCallback onTranslate;
  // 页脚固定高度：预留出来，避免有页脚和无页脚时正文行数变化导致位置跳动。
  static const double footerHeight = 28;

  /// 单页布局：正文 + 页脚页码。
  ///
  /// 页脚在全屏时隐藏，但 `footerHeight` 的预留逻辑仍由上层排版决定，
  /// 所以切换全屏时要作废重排，而不是就地增删页脚（否则正文会重新折行、位置漂移）。
  @override
  Widget build(BuildContext context) => Padding(
    padding: padding,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Expanded(
          child: EbookSelectableText(
            text: data.text,
            startOffset: data.startOffset,
            style: style,
            locale: locale,
            annotations: annotations,
            searchHit: searchHit,
            clearRevision: clearRevision,
            onSelection: onSelection,
            onAnnotate: onAnnotate,
            // 取词翻译：页脚文本页与正文共用同一回调。
            onTranslate: onTranslate,
          ),
        ),
        // 非全屏才显示页码与百分比，全屏时保持纯粹的正文。
        if (!fullscreen)
          SizedBox(
            height: footerHeight,
            child: Center(
              child: Text(
                '$pageNumber / $totalPages · 全书 ${(progress * 100).toStringAsFixed(1)}%',
                textScaler: TextScaler.noScaling,
                style: Theme.of(context).textTheme.labelSmall,
              ),
            ),
          ),
      ],
    ),
  );
}
// #endregion

// #region 文本处理规则弹窗
/// 文本处理规则弹窗：简繁转换、干扰文字替换净化与 TXT 自定义分章正则。
class _TextRulesDialog extends StatefulWidget {
  /// 构造：initial 为本书已有的文本规则。
  const _TextRulesDialog({required this.initial});

  /// 已有规则，用于预填各输入控件。
  final EbookTextRules initial;

  /// 创建弹窗状态。
  @override
  State<_TextRulesDialog> createState() => _TextRulesDialogState();
}

/// 文本规则弹窗状态：简繁选择、分章正则与替换规则输入。
class _TextRulesDialogState extends State<_TextRulesDialog> {
  late String _convertTo = widget.initial.convertTo;
  late final TextEditingController _pattern = TextEditingController(
    text: widget.initial.chapterPattern,
  );
  late final List<TextEditingController> _from = <TextEditingController>[];
  late final List<TextEditingController> _to = <TextEditingController>[];
  String? _error;

  /// 首帧前按已有替换规则建立输入控制器。
  @override
  void initState() {
    super.initState();
    // 至少提供一行空白规则，方便用户直接填写。
    final int count = widget.initial.replaceRules.isEmpty ? 1 : widget.initial.replaceRules.length;
    for (int i = 0; i < count; i++) { // 为每行规则建立输入控制器
      _from.add(
        TextEditingController(
          text: i < widget.initial.replaceRules.length ? widget.initial.replaceRules[i].from : '',
        ),
      );
      _to.add(
        TextEditingController(
          text: i < widget.initial.replaceRules.length ? widget.initial.replaceRules[i].to : '',
        ),
      );
    }
  }

  /// 释放全部输入控制器；它们由本 State 创建。
  @override
  void dispose() {
    _pattern.dispose();
    // 逐项释放替换规则输入控制器。
    for (final TextEditingController controller in _from) {
      controller.dispose();
    }
    for (final TextEditingController controller in _to) { // 逐项释放替换值输入控制器
      controller.dispose();
    }
    super.dispose();
  }

  /// 增加一行替换规则输入。
  void _addRule() {
    setState(() { // 新增一行替换规则输入
      _from.add(TextEditingController());
      _to.add(TextEditingController());
    });
  }

  /// 校验并返回规则；自定义正则非法时提示而不保存。
  void _save() {
    final String pattern = _pattern.text.trim();
    // 非空正则必须可安全编译，否则提示用户修正。
    if (pattern.isNotEmpty && compileChapterPattern(pattern) == null) {
      setState(() => _error = '自定义分章正则无效或过长（≤120 字符、不要用 (?s) 跨行）'); // 正则无效时提示并中止保存
      return;
    }
    final List<EbookReplaceRule> rules = <EbookReplaceRule>[];
    // 逐行收集替换规则，from 为空的行忽略。
    for (int i = 0; i < _from.length; i++) {
      final String from = _from[i].text.trim();
      // 空查找串不保存，避免误替换每个字符间隙。
      if (from.isEmpty) continue;
      rules.add(EbookReplaceRule(from: from, to: _to[i].text));
    }
    Navigator.of(context).pop(
      EbookTextRules(
        convertTo: _convertTo,
        chapterPattern: pattern,
        replaceRules: List<EbookReplaceRule>.unmodifiable(rules),
      ),
    );
  }

  /// 弹窗布局：简繁选择、分章正则与替换规则列表。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return AlertDialog(
      title: const Text('文本处理规则'),
      content: SizedBox(
        width: 480,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              const Text('简繁转换（内置高频字表，生僻字保持原样）'),
              Wrap(
                spacing: 8,
                children: <Widget>[
                  // 三种转换目标各一个选择片。
                  for (final (String, String) option in <(String, String)>[
                    ('none', '不转换'),
                    ('simplified', '转简体'),
                    ('traditional', '转繁体'),
                  ])
                    ChoiceChip(
                      label: Text(option.$2),
                      selected: _convertTo == option.$1,
                      onSelected: (_) => setState(() => _convertTo = option.$1), // 简繁选择只改草稿
                    ),
                ],
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _pattern,
                decoration: const InputDecoration(
                  labelText: 'TXT 自定义分章正则（留空用默认「第X章」）',
                  hintText: r'^第\s*\d+\s*章',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 6),
              Text(
                '只在标题行完整匹配时切章；非法正则不会保存。规则改变后需重新打开本书生效。',
                style: theme.textTheme.bodySmall,
              ),
              const SizedBox(height: 12),
              Row(
                children: <Widget>[
                  Expanded(child: Text('干扰文字净化', style: theme.textTheme.titleSmall)),
                  TextButton.icon(
                    onPressed: _addRule,
                    icon: const Icon(Icons.add, size: 18),
                    label: const Text('加一行'),
                  ),
                ],
              ),
              // 每行一条「查找 → 替换」规则，替换留空表示删除干扰文字。
              for (int i = 0; i < _from.length; i++)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Row(
                    children: <Widget>[
                      Expanded(
                        child: TextField(
                          controller: _from[i],
                          decoration: const InputDecoration(
                            labelText: '要去掉的文字',
                            hintText: '本章未完，点击下一页',
                            isDense: true,
                            border: OutlineInputBorder(),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: TextField(
                          controller: _to[i],
                          decoration: const InputDecoration(
                            labelText: '替换为（留空=删除）',
                            isDense: true,
                            border: OutlineInputBorder(),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              // 有错误时显示原因并保留全部输入。
              if (_error != null)
                Text(
                  _error!,
                  style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.error),
                ),
            ],
          ),
        ),
      ),
      actions: <Widget>[
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('取消')),
        FilledButton(onPressed: _save, child: const Text('保存规则')),
      ],
    );
  }
}
// #endregion

// #region 进度/自动阅读草稿与错误视图
class _ProgressDialog extends StatefulWidget {
  /// 构造：value 是当前阅读位置的百分比（0~1），作为滑动条初始值。
  const _ProgressDialog({required this.value});

  /// 打开弹窗时的初始进度，只在首次构建时使用。
  final double value;

  /// 创建弹窗状态；滑动中的临时值活在下面那个 State 里。
  @override
  State<_ProgressDialog> createState() => _ProgressDialogState();
}

/// 进度跳转弹窗的状态：只持有一个「用户正在选」的临时百分比。
///
/// 取消时不回传任何值（返回 null），跳转时回传当前百分比给调用方换算位置。
class _ProgressDialogState extends State<_ProgressDialog> {
  // 用 widget.value 初始化，之后由滑动条更新；取消不会影响真实阅读位置。
  late double _value = widget.value;

  /// 弹窗布局：百分比文字 + 0~100 的刻度滑动条 + 取消/跳转。
  ///
  /// 分 100 段是刻意的：按全书字符进度跳转，一格 1% 已经足够精细，
  /// 再细的粒度对用户没有实际意义，反而难以点准。
  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('按全书字符进度跳转'),
    content: Column(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Text('${(_value * 100).toStringAsFixed(0)}%'),
        Slider(
          value: _value.clamp(0, 1),
          min: 0,
          max: 1,
          divisions: 100,
          onChanged: (double v) => setState(() => _value = v),
        ),
      ],
    ),
    actions: <Widget>[
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(
        onPressed: () => Navigator.pop(context, _value),
        child: const Text('跳转'),
      ),
    ],
  );
}

/// 前台自动阅读设置弹窗：开关 + 每页停留秒数。
class _AutoReadingDialog extends StatefulWidget {
  /// 构造：enabled 是当前是否开启，seconds 是当前每页等待秒数。
  const _AutoReadingDialog({required this.enabled, required this.seconds});

  /// 打开时的开关初值。
  final bool enabled;

  /// 打开时的间隔秒数初值。
  final double seconds;

  /// 创建弹窗状态；开关与秒数的临时值活在下面那个 State 里。
  @override
  State<_AutoReadingDialog> createState() => _AutoReadingDialogState();
}

/// 自动阅读设置弹窗的状态：持有开关与间隔秒数的临时草稿。
///
/// 取消返回 null（不改变原有设置），确认返回 (开关, 秒数) 二元组。
class _AutoReadingDialogState extends State<_AutoReadingDialog> {
  // 两个草稿值都用传入的当前设置初始化，用户不动就保持原样。
  late bool _enabled = widget.enabled;
  late double _seconds = widget.seconds;

  /// 弹窗布局：开关 + 秒数滑动条 + 说明文字。
  ///
  /// 秒数范围 2~60：太快会来不及读，太慢又失去「自动」的意义。
  /// 底部说明把「什么时候会暂停」写清楚，避免用户以为自动阅读失效了。
  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('前台自动阅读'),
    content: Column(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        SwitchListTile(
          title: const Text('开启（默认关闭）'),
          value: _enabled,
          onChanged: (bool v) => setState(() => _enabled = v),
        ),
        Text('每 ${_seconds.toStringAsFixed(0)} 秒推进一次'),
        Slider(
          value: _seconds,
          min: 2,
          max: 60,
          divisions: 58,
          onChanged: (double v) => setState(() => _seconds = v),
        ),
        const Text('只在前台本页运行；选字/手动操作/后台会暂停，朗读playing时接管导航。'),
      ],
    ),
    actions: <Widget>[
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(
        onPressed: () => Navigator.pop(context, (_enabled, _seconds)),
        child: const Text('应用/继续'),
      ),
    ],
  );
}

/// 阅读页整页错误视图：图标 + 原因 + 「重试」「返回书架」两个出口。
///
/// 两个出口都要给：有些错误重试能恢复（临时读失败），
/// 有些不能（书被删了），用户需要一个明确的退路。
class _ReaderError extends StatelessWidget {
  /// 构造：message 是错误原因，onRetry 重试加载，onExit 返回书架。
  const _ReaderError({
    required this.message,
    required this.onRetry,
    required this.onExit,
  });

  /// 面向用户的错误说明（已经是中文可读文本）。
  final String message;

  /// 重试与返回两个动作；两者都给用户「下一步能做什么」。
  final VoidCallback onRetry, onExit;

  /// 阅读页整页错误视图：图标 + 原因 + 重试/返回。
  ///
  /// 这里必须同时给「重试」和「返回书架」：
  /// 有些错误重试能恢复（临时读失败），有些不能（书被删了），用户需要出口。
  @override
  Widget build(BuildContext context) => Center(
    child: SingleChildScrollView(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          const Icon(Icons.error_outline, size: 48),
          const SizedBox(height: 12),
          Text(message, textAlign: TextAlign.center),
          const SizedBox(height: 16),
          Wrap(
            spacing: 12,
            children: <Widget>[
              FilledButton.icon(
                onPressed: onRetry,
                icon: const Icon(Icons.refresh),
                label: const Text('重试'),
              ),
              TextButton(onPressed: onExit, child: const Text('返回书架')),
            ],
          ),
        ],
      ),
    ),
  );
}

/// 章节切换时的过渡提示：只显示一句文字，不放转圈。
///
/// 这里的等待通常很短（章节已在本机），转圈反而像在下载。
class _TransitionHint extends StatelessWidget {
  /// 构造：text 是要展示的过渡提示（如「正在准备章节…」）。
  const _TransitionHint({required this.text});

  /// 提示文字，用来告诉用户「为什么这页还没出现正文」。
  final String text;

  /// 居中的纯文字过渡页。
  ///
  /// 只放一句话、不放转圈：这里的等待通常很短（章节已在本机），
  /// 转圈反而会让人误以为在下载或网络很慢。
  @override
  Widget build(BuildContext context) => Center(
    child: Padding(
      padding: const EdgeInsets.all(24),
      child: Text(text, textAlign: TextAlign.center),
    ),
  );
}
// #endregion
