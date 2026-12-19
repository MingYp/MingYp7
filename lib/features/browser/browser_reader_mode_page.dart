// ─────────────────────────────────────────────────────────────
// 职责：纯文本长文阅读、段落查找与选字复制、位置保留、离线保存和显示设置。
// 对外入口：showBrowserReaderMode；页面只读正文快照，不执行网页脚本。
// 取舍：读取完成才允许编辑，滑杆拖动仅预览、松手一次提交，失败回滚到已保存样式。
//       动态站点正文不保证完整，用户可返回原网页，避免为个别站点写专用解析规则。
// ─────────────────────────────────────────────────────────────

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';

import 'browser_reader_domain.dart';
import 'browser_reader_store.dart';
import 'browser_repository.dart';

/// 打开阅读模式；传入标题、网址与已抽取的正文段落。
Future<void> showBrowserReaderMode(
  BuildContext context, {
  required String title,
  required String url,
  required List<String> paragraphs,
}) => Navigator.of(context).push<void>(
  MaterialPageRoute<void>(
    builder: (_) =>
        BrowserReaderModePage(title: title, url: url, paragraphs: paragraphs),
  ),
);

/// 长文阅读页；正文来自调用方快照，设置从浏览器仓库读取。
class BrowserReaderModePage extends StatefulWidget {
  /// 参数均为只读快照，不持有 WebView 控制器。
  const BrowserReaderModePage({
    super.key,
    required this.title,
    required this.url,
    required this.paragraphs,
  });

  /// 网页标题。
  final String title;

  /// 原始网址，仅作说明展示。
  final String url;

  /// 已按空行规整的正文段落。
  final List<String> paragraphs;

  /// 创建页面状态。
  @override
  State<BrowserReaderModePage> createState() => _BrowserReaderModePageState();
}

// #region 设置读取与提交
// 阅读页状态：预览与已保存基线分开，避免滑杆中间值冒充已持久化设置。
class _BrowserReaderModePageState extends State<BrowserReaderModePage>
    with WidgetsBindingObserver {
  ReaderSettings _settings = const ReaderSettings();
  ReaderSettings _savedSettings = const ReaderSettings();
  // initState 会同步进入首次读取；初值空闲使同一读取锁也能挡住重试连点。
  bool _loading = false;
  bool _busy = false;
  bool _dragging = false;
  String? _error;
  final ItemScrollController _scroll = ItemScrollController();
  final ItemPositionsListener _positions = ItemPositionsListener.create();
  int _paragraph = 0;
  int _initialParagraph = 0;
  // 位置读取失败时不把默认段首写回，保护已有进度。
  bool _positionReady = false;
  bool _leaving = false;
  bool _findOpen = false;
  String _query = '';
  List<int> _matches = <int>[];
  int _matchIndex = -1;
  Future<void> _positionWrites = Future<void>.value();

  /// 首帧读取已保存的阅读设置。
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _positions.itemPositions.addListener(_observePosition);
    unawaited(_load());
  }

  /// 页面销毁时只释放观察者，正文位置由显式离页或退后台时提前保存。
  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _positions.itemPositions.removeListener(_observePosition);
    super.dispose();
  }

  /// 退后台时尽力保存位置，不增加自动朗读或后台网页加载。
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 后台或进程挂起前记录最近可见段落；正常返回仍会等待再保存一次。
    if (state == AppLifecycleState.paused) unawaited(_savePosition());
  }

  /// 只取真实可见的第一段，不用滚动像素猜测变更字号后的阅读位置。
  void _observePosition() {
    // 首次位置尚未读回时忽略默认列表，避免零位置覆盖已有进度。
    if (_loading) return;
    final visible = _positions.itemPositions.value.where(
      (item) => item.itemTrailingEdge > 0 && item.itemLeadingEdge < 1,
    );
    // 布局暂时没有可见项时保留最后位置，不误写回段首。
    if (visible.isNotEmpty)
      _paragraph = visible
          .map((item) => item.index)
          .reduce((a, b) => a < b ? a : b);
  }

  /// 保存失败提供反馈但不改变正文；返回键处理会等待本次写入完成。
  Future<void> _savePosition() async {
    // 空正文或尚未初始化的页面没有可靠进度可保存。
    if (!_positionReady || _loading || widget.paragraphs.isEmpty) return;
    final int paragraph = _paragraph;
    // 后台与离页保存按触发顺序排队，旧位置不能因连接等待较慢反过来覆盖新位置。
    _positionWrites = _positionWrites.then((_) async {
      // 队列内部消化失败，后续位置提交仍有机会重试而不会继承失败Future。
      try {
        await BrowserReaderStore.savePosition(widget.url, paragraph);
      } // 位置提交失败不打断队列，稍后离页仍可重试最新进度。
      catch (error) {
        // 只展示通用提示，不把网址或正文放入诊断日志。
        if (mounted)
          ScaffoldMessenger.of(context)
              .showSnackBar(SnackBar(content: Text('阅读位置未保存：$error')));
      }
    });
    await _positionWrites;
  }

  /// 离页先等待位置落盘，再放行当前路由；设置写入期间不穿透返回。
  Future<void> _leave() async {
    // 防止重复返回关闭父路由，拖动和保存期间继续沿用原有锁。
    if (_busy || _dragging || _leaving) return;
    // 先锁离页流程，避免等待位置写入时第二次返回穿透父路由。
    setState(() => _busy = true);
    await _savePosition();
    // 宿主销毁后不再导航，保存完成不代表页面仍存在。
    if (!mounted) return;
    // 位置处理结束后同批放行返回，避免导航和按钮状态失配。
    setState(() {
      _busy = false;
      _leaving = true;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      // 只退出仍然位于顶部的阅读页，避免误关后来的弹窗。
      if (mounted && (ModalRoute.of(context)?.isCurrent ?? false))
        Navigator.of(context).pop();
    });
  }

  /// 读取设置；失败时用默认值展示正文，不阻断阅读。
  Future<void> _load() async {
    // 保存或读取中不重入，禁止迟到的读取覆盖用户已经提交的样式。
    if (!mounted || _loading || _busy) return;
    // 清理旧错误同时关闭编辑入口；失败时仍可用默认样式阅读。
    setState(() {
      _loading = true;
      _error = null;
    });
    // 数据读取与错误提示同属页面，仓库异常不会中断正文展示。
    try {
      final ReaderSettings settings =
          await BrowserRepository.getReaderSettings();
      final int savedParagraph = await BrowserReaderStore.position(widget.url);
      // 页面销毁后不发布异步结果，避免访问已释放的 State。
      if (!mounted) return;
      // 初始样式与保存基线同批发布，后续回滚只能回到真实读出的值。
      setState(() {
        _settings = settings;
        _savedSettings = settings;
        _initialParagraph = widget.paragraphs.isEmpty
            ? 0
            : savedParagraph.clamp(0, widget.paragraphs.length - 1);
        _paragraph = _initialParagraph;
        _positionReady = true;
        _loading = false;
      });
    } // 读取失败保留正文并禁用样式写入，保护尚未读回的设置。
    catch (error) {
      // 读取失败保留默认值，并说明设置未恢复。
      if (mounted) {
        // 错误时保持禁止修改，用户重试成功后再编辑，避免覆盖尚未读出的设置。
        setState(() {
          _loading = false;
          _error = '阅读设置读取失败，暂用默认样式：$error';
        });
      }
    }
  }

  /// 搜索只匹配当前正文，以命中段落导航，不向网络发送关键字。
  void _find(String query) {
    final RegExp pattern = RegExp(
      RegExp.escape(query),
      caseSensitive: false,
      unicode: true,
    );
    // 搜索状态整体更新，清空关键词后不保留旧的命中坐标。
    setState(() {
      _query = query;
      _matches = <int>[
        // 空查询不把每一段都算命中，避免空字符串匹配导致无意义列表。
        if (query.isNotEmpty)
          // 按原段落顺序枚举，命中坐标可直接用于滚动定位。
          for (int index = 0; index < widget.paragraphs.length; index++)
            // 每段只记一个导航坐标，段内全部命中由文本高亮显示。
            if (pattern.hasMatch(widget.paragraphs[index])) index,
      ];
      _matchIndex = -1;
    });
  }

  /// 下一处和上一处按命中段落循环，使用真实段落定位而非估计高度。
  void _nextMatch(int direction) {
    // 尚未布局或没有命中时不尝试滚动，按钮状态之外再做复核。
    if (_matches.isEmpty || !_scroll.isAttached) return;
    // 首次按方向选首尾，以后环绕切换，避免越界或跳过第一项。
    setState(
      () => _matchIndex = _matchIndex < 0
          ? (direction > 0 ? 0 : _matches.length - 1)
          : (_matchIndex + direction) % _matches.length,
    );
    unawaited(
      _scroll.scrollTo(
        index: _matches[_matchIndex],
        duration: const Duration(milliseconds: 200),
        alignment: 0.05,
      ),
    );
  }

  /// 高亮文字仍为可选择原文，复制不含高亮标记或额外 HTML。
  TextSpan _paragraphSpan(String text) {
    // 无查询时直接复用原文，避免为每一段创建不必要的匹配对象。
    if (_query.isEmpty) return TextSpan(text: text);
    final RegExp pattern = RegExp(
      RegExp.escape(_query),
      caseSensitive: false,
      unicode: true,
    );
    final List<InlineSpan> spans = <InlineSpan>[];
    int offset = 0;
    // 按原文偏移切片，不改写大小写或丢掉未匹配部分。
    for (final Match match in pattern.allMatches(text)) {
      spans.add(TextSpan(text: text.substring(offset, match.start)));
      spans.add(
        TextSpan(
          text: text.substring(match.start, match.end),
          style: const TextStyle(
            backgroundColor: Color(0xffffdc78),
            color: Colors.black,
          ),
        ),
      );
      offset = match.end;
    }
    spans.add(TextSpan(text: text.substring(offset)));
    return TextSpan(children: spans);
  }

  /// 复制和离线保存都基于当前不可变正文，不重新抓取网站或下载图片。
  Future<void> _articleAction(String action) async {
    // 设置尚未读取或已有提交时不叠加第二个异步操作。
    if (!_canEdit) return;
    // 正文复制和离线保存互斥，防止大文重复提交。
    setState(() => _busy = true);
    try {
      // 用户主动复制才改剪贴板，选字复制也可通过平台菜单完成。
      if (action == 'copy') {
        await Clipboard.setData(
          ClipboardData(text: widget.paragraphs.join('\n\n')),
        );
      } else {
        // 离线只存已抽取文本，不宣称保存了完整网页和图片。
        await BrowserReaderStore.save(
          url: widget.url,
          title: widget.title,
          paragraphs: widget.paragraphs,
        );
      }
      // 成功反馈仅在页面还在时展示，不让后台写入唤起界面。
      if (mounted)
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(action == 'copy' ? '正文已复制' : '离线纯文本已保存，可从浏览菜单打开'),
          ),
        );
    } // 操作失败保留正文快照，用户可以重试或选择局部复制。
    catch (error) {
      // 失败保留原文，用户可直接重试或使用选字复制。
      if (mounted)
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('操作未完成：$error')));
    } finally {
      // 任何结果都释放锁，避免一次系统剪贴板异常锁死阅读页。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 读取成功且没有提交时才允许改样式，初始化不会与用户操作竞争。
  bool get _canEdit => !_loading && !_busy && _error == null;

  /// 拖动只更新正文预览，不在每个滑杆刻度触发一次数据库写入。
  void _preview(ReaderSettings next) {
    // 保存与失败读取期间不接受预览，保证显示状态和保存基线可解释。
    if (!_canEdit) return;
    setState(() => _settings = next);
  }

  /// 拖动开始时暂缓离页，确保松手产生的最终值不会在路由关闭后丢失。
  void _beginDrag(double value) {
    // 输入已经冻结时不启动第二轮拖动状态。
    if (!_canEdit) return;
    setState(() => _dragging = true);
  }

  /// 滑杆松手或点背景时只提交一次完整样式，失败恢复已保存基线。
  Future<void> _save(ReaderSettings next) async {
    // 读取未完成或已有提交时禁用控件，本方法也复核，挡住迟到回调。
    if (!_canEdit) return;
    // 松手后的最终值、提交锁与拖动结束同批发布，返回键不穿过异步写入。
    setState(() {
      _settings = next;
      _dragging = false;
      _busy = true;
    });
    // 写库成功才推进基线，失败不能回到本次拖动过程中的任意中间值。
    try {
      await BrowserRepository.setReaderSettings(next);
      _savedSettings = next;
    } catch (error) {
      // 页面仍存在时回滚预览并提示，下一次打开不会与当前显示产生假一致。
      if (mounted) {
        setState(() => _settings = _savedSettings);
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('阅读设置未保存：$error')));
      }
    } finally {
      // 无论成功失败都释放设置锁。
      if (mounted) setState(() => _busy = false);
    }
  }
  // #endregion

  // #region 正文与设置控件
  /// 页面布局：设置区 + 正文段落列表。
  @override
  Widget build(BuildContext context) {
    final Color foreground = _settings.isDark ? Colors.white : Colors.black87;
    return PopScope<void>(
      canPop: _leaving,
      onPopInvokedWithResult: (didPop, result) {
        // 系统返回与标题栏返回共用位置提交，实际已退出时不重复处理。
        if (!didPop) unawaited(_leave());
      },
      child: Scaffold(
        backgroundColor: Color(_settings.background),
        appBar: AppBar(
          title: Text(widget.title.isEmpty ? '长文阅读' : widget.title),
          actions: <Widget>[
            IconButton(
              tooltip: '查找正文',
              onPressed: _busy
                  ? null
                  : () {
                      // 查找栏仅影响当前页，关键词不会持久化。
                      setState(() => _findOpen = !_findOpen);
                    },
              icon: const Icon(Icons.search),
            ),
            PopupMenuButton<String>(
              enabled: _canEdit && !_dragging,
              onSelected: (action) => unawaited(_articleAction(action)),
              itemBuilder: (_) => const <PopupMenuEntry<String>>[
                PopupMenuItem(value: 'copy', child: Text('复制全部正文')),
                PopupMenuItem(value: 'offline', child: Text('保存离线正文')),
              ],
            ),
            // 设置面板在页内切换，不叠新路由；正文仍保持滚动位置。
            IconButton(
              tooltip: '字号、行距与背景',
              onPressed: _canEdit && !_dragging ? _toggleSettings : null,
              icon: const Icon(Icons.text_format),
            ),
          ],
        ),
        body: LayoutBuilder(
          builder: (context, constraints) => Column(
            children: <Widget>[
              // 键盘、横屏或大字体压缩高度时，工具区最多占一半并可滚动，正文仍有可用空间。
              ConstrainedBox(
                constraints: BoxConstraints(
                  maxHeight: constraints.maxHeight * 0.55,
                ),
                child: SingleChildScrollView(
                  child: Column(
                    children: <Widget>[
                      // 搜索栏使用段落级命中数，长文定位不会把整篇文本塞进单个编辑框。
                      if (_findOpen)
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 12),
                          child: Row(
                            children: <Widget>[
                              Expanded(
                                child: TextField(
                                  onChanged: _find,
                                  decoration: const InputDecoration(
                                    labelText: '查找正文（忽略大小写）',
                                  ),
                                ),
                              ),
                              Text(
                                '${_matchIndex < 0 ? 0 : _matchIndex + 1}/${_matches.length}段',
                              ),
                              IconButton(
                                tooltip: '上一命中段',
                                onPressed: _matches.isEmpty
                                    ? null
                                    : () => _nextMatch(-1),
                                icon: const Icon(Icons.keyboard_arrow_up),
                              ),
                              IconButton(
                                tooltip: '下一命中段',
                                onPressed: _matches.isEmpty
                                    ? null
                                    : () => _nextMatch(1),
                                icon: const Icon(Icons.keyboard_arrow_down),
                              ),
                            ],
                          ),
                        ),
                      // 设置区展开时占固定高度，正文仍可滚动。
                      if (_settingsOpen) _buildSettings(foreground),
                      // 读取失败给出显式重试；不开放编辑以免默认值覆盖已有用户设置。
                      if (_error != null)
                        Padding(
                          padding: const EdgeInsets.all(8),
                          child: Column(
                            children: <Widget>[
                              Text(
                                _error!,
                                style: TextStyle(color: foreground),
                              ),
                              TextButton(
                                onPressed: _loading ? null : _load,
                                child: const Text('重试读取设置'),
                              ),
                            ],
                          ),
                        ),
                      // 设置读取中给出进度，正文仍可正常显示与滚动。
                      if (_loading) const LinearProgressIndicator(),
                      // 保存状态可见，提交完成前不允许返回或继续修改设置。
                      if (_busy) const LinearProgressIndicator(),
                    ],
                  ),
                ),
              ),
              Expanded(
                child: _loading
                    ? const Center(child: CircularProgressIndicator())
                    : widget.paragraphs.isEmpty
                    ? Center(
                        child: Padding(
                          padding: const EdgeInsets.all(24),
                          child: Text(
                            '未抽取到正文。动态加载的页面可返回原网页查看。',
                            textAlign: TextAlign.center,
                            style: TextStyle(color: foreground),
                          ),
                        ),
                      )
                    : ScrollablePositionedList.builder(
                        itemScrollController: _scroll,
                        itemPositionsListener: _positions,
                        initialScrollIndex: _initialParagraph,
                        padding: const EdgeInsets.fromLTRB(20, 12, 20, 32),
                        itemCount: widget.paragraphs.length,
                        itemBuilder: (BuildContext context, int index) =>
                            Padding(
                              padding: const EdgeInsets.only(bottom: 12),
                              child: SelectableText.rich(
                                _paragraphSpan(widget.paragraphs[index]),
                                style: TextStyle(
                                  color: foreground,
                                  fontSize: _settings.fontSize,
                                  height: _settings.lineHeight,
                                ),
                              ),
                            ),
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  // 设置区是否展开；只影响本页显示，不写入偏好。
  bool _settingsOpen = false;

  // 切换设置区；仅在读取成功且没有拖动或写入时切换，保持操作边界稳定。
  void _toggleSettings() {
    // 异步保存和手势尚未结束时拒绝旧回调，不中断最终值提交。
    if (!_canEdit || _dragging) return;
    setState(() => _settingsOpen = !_settingsOpen);
  }

  // 四档背景点击保存；滑杆拖动仅预览、松手保存，写入期间冻结全部设置。
  Widget _buildSettings(Color foreground) => Container(
    color: Color(_settings.background),
    padding: const EdgeInsets.fromLTRB(20, 8, 20, 12),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        // 字号变化即时预览正文，onChangeEnd 使用松手值执行唯一一次提交。
        Text(
          '字号 ${_settings.fontSize.toStringAsFixed(0)}',
          style: TextStyle(color: foreground),
        ),
        Slider(
          value: _settings.fontSize,
          min: 12,
          max: 32,
          divisions: 20,
          onChangeStart: _canEdit ? _beginDrag : null,
          onChanged: _canEdit
              ? (double value) => _preview(
                  _settings.copyWith(fontSize: value.round().toDouble()),
                )
              : null,
          onChangeEnd: _canEdit
              ? (double value) => _save(
                  _settings.copyWith(fontSize: value.round().toDouble()),
                )
              : null,
        ),
        // 行距按 0.1 步进，避免过密或过疏。
        Text(
          '行距 ${_settings.lineHeight.toStringAsFixed(1)}',
          style: TextStyle(color: foreground),
        ),
        Slider(
          value: _settings.lineHeight,
          min: 1.1,
          max: 2.4,
          divisions: 13,
          onChangeStart: _canEdit ? _beginDrag : null,
          onChanged: _canEdit
              ? (double value) => _preview(
                  _settings.copyWith(lineHeight: (value * 10).round() / 10),
                )
              : null,
          onChangeEnd: _canEdit
              ? (double value) => _save(
                  _settings.copyWith(lineHeight: (value * 10).round() / 10),
                )
              : null,
        ),
        // 背景色只用预设，保证前景文字始终有足够对比。
        Wrap(
          spacing: 8,
          children: <Widget>[
            for (final int color in const <int>[
              0xfff7f4ed,
              0xffffffff,
              0xffe8eef5,
              0xff20242b,
            ])
              ChoiceChip(
                label: Text(color == 0xff20242b ? '夜间' : '日间'),
                selected: _settings.background == color,
                onSelected: _canEdit && !_dragging
                    ? (_) => _save(_settings.copyWith(background: color))
                    : null,
              ),
          ],
        ),
      ],
    ),
  );
  // #endregion
}
