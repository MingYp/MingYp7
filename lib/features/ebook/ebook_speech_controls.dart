// ─────────────────────────────────────────────────────────────
// 职责：离线声音/语速、权限说明、播放控制、原文回听与后台定时/章末停止入口。
// 对外入口：EbookSpeechControls；只发client命令，不在UI推进朗读位置。
// 取舍：打开页面不发声，切书确认停旧；焦点打断后必须手动继续，离开Reader不停止后台。
// ─────────────────────────────────────────────────────────────

import 'dart:async';

import 'package:flutter/material.dart';

import 'ebook_domain.dart';
import 'ebook_speech_client.dart';

/// 阅读器朗读按钮；后台会话与Reader路由生命周期分离。
class EbookSpeechControls extends StatelessWidget {
  /// location读取当前文字锚点，onUserAction只暂停前台自动阅读，不擅自停止后台。
  const EbookSpeechControls({
    super.key,
    required this.bookId,
    required this.location,
    required this.onUserAction,
  });

  /// 当前阅读书身份，切换朗读书前需要用户确认。
  final int bookId;

  /// 点击开始时取得最新原文位置。
  final EbookLocation Function() location;

  /// 用户控制朗读时暂停独立自动导航。
  final VoidCallback onUserAction;

  /// 朗读入口按钮：点击打开底部朗读控制面板。
  ///
  /// 打开面板前先通知阅读页「用户要操作朗读」，
  /// 让自动翻页先停下，避免面板还开着页面就自己翻走了。
  @override
  Widget build(BuildContext context) => TextButton.icon(
    label: const Text('听书'),
    icon: const Icon(Icons.record_voice_over),
    onPressed: () {
      onUserAction();
      showModalBottomSheet<void>(
        context: context,
        useSafeArea: true,
        isScrollControlled: true,
        builder: (_) => _SpeechPanel(
          bookId: bookId,
          location: location,
          onUserAction: onUserAction,
        ),
      );
    },
  );
}

// #region 仅已安装离线声音与显式平台操作
class _SpeechPanel extends StatefulWidget {
  /// 构造：bookId 是当前书，location 取当前位置，onUserAction 通知阅读页暂停。
  const _SpeechPanel({
    required this.bookId,
    required this.location,
    required this.onUserAction,
  });

  /// 要朗读的书籍 ID。
  final int bookId;

  /// 取当前阅读位置的函数：开始朗读时用它告诉服务从哪里读起。
  final EbookLocation Function() location;

  /// 用户操作朗读时回调，用于暂停独立自动导航。
  final VoidCallback onUserAction;

  /// 创建朗读面板状态；声音列表与各项设置都活在下面那个 State 里。
  @override
  State<_SpeechPanel> createState() => _SpeechPanelState();
}

/// 离线朗读控制面板的状态：声音选择、语速、开始/暂停/停止。
///
/// 一条硬边界：**只用系统已安装的离线声音**，应用不联网下载任何语音包。
/// 所以声音列表为空时只提示用户去系统 TTS 设置安装，不提供「在线获取」。
class _SpeechPanelState extends State<_SpeechPanel> {
  // 朗读服务客户端与可选声音列表。
  final EbookSpeechClient _client = EbookSpeechClient.instance;
  List<EbookSpeechVoice> _voices = <EbookSpeechVoice>[];
  // 当前选中的声音与语速。
  String? _voiceId;
  double _rate = 1;
  // 错误提示、加载中与操作中标志。
  String? _error;
  bool _loading = true;
  bool _busy = false;

  /// 首帧前挂上客户端监听并开始加载声音列表。
  @override
  void initState() {
    super.initState();
    _client.addListener(_updated);
    unawaited(_load());
  }

  /// 销毁时摘掉监听，避免对已关闭的面板 setState。
  @override
  void dispose() {
    _client.removeListener(_updated);
    super.dispose();
  }

  /// 朗读服务状态变化时刷新界面（进度、播放状态等）。
  void _updated() {
    if (mounted) setState(() {});
  }

  /// 连接服务并读取可选声音；同时把已保存的声音/语速回填到面板。
  ///
  /// 已保存的声音可能已被系统卸载，所以这里会校验它是否还在列表里，
  /// 不在就退回第一个可用声音，避免下拉框显示一个不存在的声音。
  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      await _client.attach();
      final List<EbookSpeechVoice> voices = await _client.voices();
      if (!mounted) return;
      // 声音列表到达：页面还在才更新，并检查已选声音是否仍存在。
      setState(() {
        _voices = voices;
        final String? current = _client.state.voiceId;
        // 校验已保存声音是否仍然存在，不存在就退回第一个。
        _voiceId = voices.any((EbookSpeechVoice v) => v.id == current)
            ? current
            : voices.firstOrNull?.id;
        // 语速夹到合理区间，防止旧数据里存了极值。
        _rate = _client.state.rate.clamp(0.5, 2.0);
        // 没有任何离线声音时给出明确的下一步，而不是一个空下拉框。
        if (voices.isEmpty) _error = '没有已安装的离线声音，请在系统TTS设置中安装；本应用不会联网下载声音。';
      });
    } catch (error) {
      if (mounted) setState(() => _error = '离线语音初始化失败：$error');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  /// 执行一次朗读操作：先通知阅读页、上锁、再调用服务。
  ///
  /// 统一外壳保证：所有操作都会暂停自动导航、都会防重复点击、
  /// 失败都会显示原因并解锁。
  Future<void> _perform(Future<void> Function() action) async {
    // 已有操作在进行时不并发执行。
    if (_busy) return;
    // 先通知阅读页用户接管了朗读，让自动翻页停下。
    widget.onUserAction();
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action();
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 检查通知权限；后台朗读是前台服务，没有通知权限就无法启动。
  ///
  /// 这里不主动申请权限，只检查并提示用户手动允许——
  /// 权限申请应由用户明确操作触发，而不是打开面板就弹。
  Future<bool> _permission() async {
    if (await _client.ensurePermission()) return true;
    if (mounted) setState(() => _error = '未授予通知权限，不能启动后台朗读服务；请允许后再手动开始。');
    return false;
  }

  /// 开始朗读当前书。
  ///
  /// 如果服务正在读**另一本书**，必须先征得同意：
  /// 直接切换会让用户以为只是暂停，实际把另一本书的进度也停掉了。
  Future<void> _start() async {
    // 没有可用声音或还在操作中，都不能开始。
    if (_busy || _voices.isEmpty || _voiceId == null) return;
    final EbookSpeechState state = _client.state;
    // 正在读别的书：弹窗确认后才停止旧书并切换。
    if (state.hasSession && !state.isForBook(widget.bookId)) {
      final bool? yes = await showDialog<bool>(
        context: context,
        builder: (BuildContext dialogContext) => AlertDialog(
          title: const Text('切换朗读书籍？'),
          content: Text('将停止「${state.bookTitle}」的后台朗读，再开始当前书。'),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('取消'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('停止旧书并切换'),
            ),
          ],
        ),
      );
      if (!mounted || yes != true) return;
    }
    await _perform(() async {
      if (!await _permission()) return;
      final EbookSpeechState current = _client.state;
      if (current.hasSession && !current.isForBook(widget.bookId)) {
        // 确认/权限等待期间可能已有另一会话，不能停掉用户没有确认的后来新书。
        if (!state.hasSession ||
            current.bookId != state.bookId ||
            current.epoch != state.epoch) {
          throw StateError('后台朗读会话已经变化，请重新确认切换书籍');
        }
        await _client.stop();
      }
      final EbookLocation location = widget.location();
      await _client.start(
        bookId: widget.bookId,
        chapterIndex: location.chapterIndex,
        offset: location.offset,
        rate: _rate,
        voiceId: _voiceId,
      );
    });
  }

  /// 从暂停处继续朗读；继续前同样要确认通知权限仍在。
  Future<void> _resume() => _perform(() async {
    if (await _permission()) await _client.resume();
  });

  // 回听会主动发声，沿用继续按钮的权限检查；只对当前阅读书的后台会话开放。
  Future<void> _previousParagraph() => _perform(() async {
    final EbookSpeechState requested = _client.state;
    // 面板状态可能因通知或另一阅读器改变，发命令前再次核对目标书籍。
    if (!requested.isForBook(widget.bookId)) {
      throw StateError('当前书没有听书会话，请先开始');
    }
    // 只在用户明确点击回听后检查通知权限，不在打开面板时请求。
    if (await _permission()) {
      await _client.previousParagraph(
        bookId: widget.bookId,
        epoch: requested.epoch,
      );
    }
  });

  // 仅展示后台发布的整数秒，不在前台根据本地时钟猜剩余时间。
  String _sleepDescription(EbookSpeechState state) {
    final int? seconds = state.sleepRemainingSeconds;
    final List<String> conditions = <String>[];
    // 已设分钟定时才显示秒数；没有定时不显示虚假的零秒倒计时。
    if (seconds != null) {
      conditions.add(
        '定时剩余 ${(seconds ~/ 60).toString().padLeft(2, '0')}:${(seconds % 60).toString().padLeft(2, '0')}',
      );
    }
    // 章末条件显示固定目标章号，回听或定位后不会误称新位置仍是原来的“本章”。
    if (state.stopAfterChapter != null) {
      conditions.add('第 ${state.stopAfterChapter! + 1} 章读完停止');
    }
    return conditions.isEmpty ? '未设置自动停止' : conditions.join(' · ');
  }

  // 停止条件配置只改后台元数据，不让面板先假显示已经设定成功。
  Widget _sleepControls(EbookSpeechState state) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: <Widget>[
      const Divider(),
      Text(
        _sleepDescription(state),
        style: Theme.of(context).textTheme.titleSmall,
      ),
      const SizedBox(height: 6),
      const Text('倒计时从设定起经过，包含暂停时间；两种条件先到先停。到点保留暂停位置，需手动继续；结束会话或切书后清除。'),
      // 三档定时是互斥的分钟倒计时；点击某档会替换旧分钟数并保留章末开关。
      Wrap(
        spacing: 8,
        runSpacing: 4,
        children: <Widget>[
          // 只提供清单约定的三档；重复选择从点击成功时重新计时。
          for (final int minutes in const <int>[15, 30, 60])
            OutlinedButton(
              onPressed: _busy
                  ? null
                  : () => _perform(
                      () => _client.setSleep(
                        mode: 'minutes',
                        minutes: minutes,
                        bookId: widget.bookId,
                        epoch: state.epoch,
                      ),
                    ),
              child: Text('$minutes 分钟后停止'),
            ),
          // 没有任何条件时不提供取消，避免用户误以为撤销了看不见的设置。
          TextButton(
            onPressed:
                _busy ||
                    (state.sleepRemainingSeconds == null &&
                        state.stopAfterChapter == null)
                ? null
                : () => _perform(
                    () => _client.setSleep(
                      mode: 'cancel',
                      bookId: widget.bookId,
                      epoch: state.epoch,
                    ),
                  ),
            child: const Text('取消自动停止'),
          ),
        ],
      ),
      // 章末条件固定开启时的朗读章节，不跟随阅读器翻页或跨章定位漂移。
      SwitchListTile.adaptive(
        contentPadding: EdgeInsets.zero,
        title: const Text('读完当前听书章节停止'),
        subtitle: const Text('开启时固定当前朗读章节；跨章回听或手动定位将取消此项。'),
        value: state.stopAfterChapter != null,
        onChanged: _busy
            ? null
            : (enabled) => _perform(
                () => _client.setSleep(
                  mode: 'chapter',
                  enabled: enabled,
                  bookId: widget.bookId,
                  epoch: state.epoch,
                ),
              ),
      ),
    ],
  );

  /// 面板布局：进度摘要 + 声音选择 + 语速 + 开始/暂停/停止按钮。
  ///
  /// 底部内边距要加上键盘高度：面板里有语速输入类控件，
  /// 不加的话弹出键盘会把按钮顶出可视区。
  @override
  Widget build(BuildContext context) {
    final EbookSpeechState state = _client.state;
    return SingleChildScrollView(
      // 底部内边距加键盘高度：语速是滑杆，弹出键盘时按钮才不会被顶出可视区。
      padding: EdgeInsets.fromLTRB(
        20,
        16,
        20,
        20 + MediaQuery.viewInsetsOf(context).bottom,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          // 标题与说明：讲清后台朗读的行为边界（焦点打断不自动恢复）。
          Text('离线后台朗读', style: Theme.of(context).textTheme.titleLarge),
          const SizedBox(height: 8),
          const Text('离开阅读器仍可后台朗读；通知可暂停/继续/停止。焦点打断后不会自动恢复。'),
          // 有会话时显示当前书名与播放/暂停状态。
          if (state.hasSession)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Text(
                '${state.bookTitle} · ${state.playing ? '正在朗读' : '已暂停'}',
              ),
            ),
          // 新停止条件只管理当前阅读书，不在别的书面板中误改已有后台会话。
          if (state.isForBook(widget.bookId)) _sleepControls(state),
          // 正在读取声音列表时的细进度条。
          if (_loading) const LinearProgressIndicator(),
          // 声音选择器：每项显示「名称 · 语言区域」；空列表时整条不显示。
          if (!_loading && _voices.isNotEmpty)
            DropdownButton<String>(
              value: _voiceId,
              isExpanded: true,
              items: <DropdownMenuItem<String>>[
                for (final EbookSpeechVoice voice in _voices)
                  DropdownMenuItem(
                    value: voice.id,
                    child: Text(
                      '${voice.name} · ${voice.locale}',
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
              ],
              onChanged: _busy
                  ? null
                  : (String? value) => setState(() => _voiceId = value),
            ),
          // 语速：0.5~2.0，步进 0.1。
          Text('开始时语速：${_rate.toStringAsFixed(1)}×'),
          Slider(
            value: _rate,
            min: 0.5,
            max: 2,
            divisions: 15,
            onChanged: _busy
                ? null
                : (double value) => setState(() => _rate = value),
          ),
          // 错误/警告区：来自本页操作、客户端错误或客户端警告，取第一个非空的显示。
          if (_error != null || state.error != null || state.warning != null)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Text(_error ?? state.error ?? state.warning!),
            ),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: <Widget>[
              // 开始朗读：需要声音列表已加载完（没声音没法开始）。
              FilledButton.icon(
                onPressed: _busy || _loading || _voices.isEmpty ? null : _start,
                icon: const Icon(Icons.play_arrow),
                label: const Text('从当前文字开始'),
              ),
              // 有会话时才有暂停/继续：按当前是否在播决定文案与动作。
              if (state.hasSession)
                TextButton(
                  onPressed: _busy
                      ? null
                      : state.playing
                      ? () => _perform(_client.pause)
                      : _resume,
                  child: Text(state.playing ? '暂停' : '手动继续'),
                ),
              // 回听只作用于当前阅读书，不能把另一本后台会话的段落回退。
              if (state.isForBook(widget.bookId))
                TextButton.icon(
                  onPressed: _busy ? null : _previousParagraph,
                  icon: const Icon(Icons.replay),
                  label: const Text('回听上一段'),
                ),
              // 停止仍结束整个后台会话，与定时到点保留暂停位置的行为明确区分。
              if (state.hasSession)
                TextButton(
                  onPressed: _busy ? null : () => _perform(_client.stop),
                  child: const Text('停止后台朗读'),
                ),
              // 声音列表读取失败时给「重试」入口。
              if (_error != null)
                TextButton(
                  onPressed: _busy ? null : _load,
                  child: const Text('重试声音列表'),
                ),
            ],
          ),
        ],
      ),
    );
  }
}
// #endregion
