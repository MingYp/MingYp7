// ─────────────────────────────────────────────────────────────
// 文件：lib/features/music/lyrics_timing_page.dart
// 职责：纯文本歌词逐句时间校准页面：手动填写「分:秒.百分秒」或取当前播放位置，保存为标准 LRC。
// 对外入口：LyricsTimingPage。
// 取舍：页面只负责编辑与校验时间，数据库写入和原生队列同步交给 MusicController；
//       不自动平均分配时间，避免把未对齐的歌词伪装成已校准。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import 'lrc_domain.dart';
import 'music_controller.dart';
import 'music_domain.dart';

/// 歌词时间校准页：逐句保留原文，为每句填写开始时间。
class LyricsTimingPage extends StatefulWidget {
  /// 构造校准页；[track] 是正在编辑歌词的那首歌。
  const LyricsTimingPage({super.key, required this.track});

  /// 要校准歌词的歌曲。
  final MusicTrack track;

  /// 创建编辑状态；每次打开独立一份文本控制器，关闭时释放。
  @override
  State<LyricsTimingPage> createState() => _LyricsTimingPageState();
}

/// 校准页状态：原文行、每句时间输入框和保存中标志。
class _LyricsTimingPageState extends State<LyricsTimingPage> {
  /// 共享音乐控制器；用它读取当前播放位置并保存校准结果。
  final MusicController _controller = MusicController.instance;

  /// 每句歌词原文；顺序与时间输入框一一对应。
  late final List<String> _lines;

  /// 每句时间输入框；内容格式为「分:秒.百分秒」。
  late final List<TextEditingController> _timeControllers;

  /// 保存请求进行中时禁用按钮，避免重复写入。
  bool _saving = false;

  /// 整体偏移秒数输入框；输入一次后可用于所有歌词句子的统一提前或延后。
  final TextEditingController _shiftController = TextEditingController(
    text: '1',
  );

  /// 初始化输入框：已有时间轴的歌词回填原时间，纯文本歌词的时间留空等待校准。
  @override
  void initState() {
    super.initState();
    final LrcDocument? timed = LrcDocument.parse(widget.track.lrc);
    // 有时间轴时按原时间回填，让用户能在已有结果上微调而不是从零重填。
    if (timed != null) {
      _lines = timed.lines.map((LrcLine line) => line.text).toList();
      _timeControllers = timed.lines
          .map(
            (LrcLine line) =>
                TextEditingController(text: formatLyricTimestamp(line.timeMs)),
          )
          .toList();
    } else {
      // 纯文本歌词只拆出可读行，时间全部留空，不替用户猜时间。
      _lines = plainLyricLines(widget.track.lrc);
      _timeControllers = List<TextEditingController>.generate(
        _lines.length,
        (_) => TextEditingController(),
      );
    }
  }

  /// 释放每句时间输入框；页面销毁后文本控制器不再需要。
  @override
  void dispose() {
    // 释放整体偏移输入框的控制器，页面关闭后不再保留文本监听。
    _shiftController.dispose();
    // 释放所有时间输入框持有的控制器，避免编辑页反复打开后泄漏。
    for (final TextEditingController controller in _timeControllers) {
      controller.dispose();
    }
    super.dispose();
  }

  /// 判断当前播放的是否正是这首歌；只有它才能用「用当前」取到正确的播放时间。
  bool get _isCurrentTrack => _controller.currentTrack?.id == widget.track.id;

  /// 把当前播放进度填入第 [index] 句的时间框；不是当前歌曲时提示先播放。
  void _useCurrentPosition(int index) {
    // 其它歌曲正在播放时当前进度没有意义，不把错误时间写进这首歌的歌词。
    if (!_isCurrentTrack) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('请先在音乐页播放这首歌，再用「用当前」取时间')),
      );
      return;
    }
    final int position = _controller.positionMs;
    _timeControllers[index].text = formatLyricTimestamp(position);
    // 光标移到末尾，方便用户接着微调数字。
    _timeControllers[index].selection = TextSelection.collapsed(
      offset: _timeControllers[index].text.length,
    );
  }

  /// 把所有已填时间整体提前或延后：direction=-1 提前，1 延后，偏移量取自秒数输入框。
  void _shiftAll(int direction) {
    final double? seconds = double.tryParse(_shiftController.text.trim());
    // 秒数必须是大于 0 的有限数字，否则无法得到统一的毫秒偏移量。
    if (seconds == null || !seconds.isFinite || seconds <= 0) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('请输入大于 0 的整体偏移秒数，例如 1 或 0.5')),
      );
      return;
    }
    final List<int> shiftedTimes = <int>[];
    // 先解析全部句子的时间；任一句未填或格式错误都整体放弃，避免只改一部分。
    for (int index = 0; index < _timeControllers.length; index++) {
      final int? current = parseLyricTimestamp(_timeControllers[index].text);
      // 空白或格式错误时提示具体句号，用户补全后再整体平移。
      if (current == null) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('第 ${index + 1} 句还没有有效时间，请先填好再整体调整')),
        );
        return;
      }
      final int shifted = current + (seconds * 1000 * direction).round();
      // 时间不能变成负数；发现会越过 0 秒时提示减小偏移量，不做部分修改。
      if (shifted < 0) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('第 ${index + 1} 句提前后会小于 0，请减小整体偏移秒数'),
          ),
        );
        return;
      }
      shiftedTimes.add(shifted);
    }
    // 所有句子都通过校验后才统一写回输入框，保证整组歌词保持相对时间差。
    for (int index = 0; index < _timeControllers.length; index++) {
      _timeControllers[index].text = formatLyricTimestamp(shiftedTimes[index]);
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          '已将所有歌词${direction < 0 ? '提前' : '延后'} ${seconds.toString()} 秒，请检查后保存',
        ),
      ),
    );
  }

  /// 校验并保存校准结果；成功时带 true 返回音乐页。
  Future<void> _save() async {
    // 已有保存请求在进行时直接忽略，防止重复写入数据库。
    if (_saving) return;
    // 没有任何可校准的歌词行时提示返回音乐页重新导入歌词。
    if (_lines.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('没有可校准的歌词行，请先导入歌词文件')),
      );
      return;
    }
    final List<int> times = <int>[];
    // 逐句解析时间：格式错误或时间倒退时立即提示并停止保存。
    for (int index = 0; index < _lines.length; index++) {
      final int? time = parseLyricTimestamp(_timeControllers[index].text);
      // 任意一句时间不合法都不能保存半成品，避免后续句被错位高亮。
      if (time == null) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              '第 ${index + 1} 句时间格式不对，请写成 分:秒.百分秒，例如 00:12.34',
            ),
          ),
        );
        return;
      }
      // 时间必须不早于上一句，否则解析排序后会与界面顺序不一致。
      if (index > 0 && time < times[index - 1]) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('第 ${index + 1} 句时间早于上一句，请按播放顺序填写')),
        );
        return;
      }
      times.add(time);
    }
    setState(() => _saving = true);
    // 保存过程放在 try/finally 中，无论成功失败都恢复按钮状态。
    try {
      final String timedLrc = buildTimedLrc(_lines, times);
      final bool saved = await _controller.saveTimedLyrics(
        widget.track,
        timedLrc,
      );
      // 页面已经关闭时不再导航或显示提示。
      if (!mounted) return;
      // 保存成功才回到音乐页，并通知调用方刷新已校准歌词。
      if (saved) {
        Navigator.of(context).pop(true);
        return;
      }
      // 保存失败保留当前编辑内容，让用户修正后可以再次提交。
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(_controller.error ?? '保存歌词时间失败')),
      );
    } finally {
      // 页面还挂载时恢复保存按钮；已退出页面则无需再 setState。
      if (mounted) {
        setState(() => _saving = false);
      }
    }
  }

  /// 构建页面：顶部说明与当前播放时间，中间逐句编辑，底部保存按钮。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(title: const Text('校准歌词时间')),
      body: SafeArea(
        child: Column(
          children: <Widget>[
            // 说明区：告诉用户时间格式、当前是否在播放这首歌，并提供实时播放时间。
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
              child: AnimatedBuilder(
                animation: _controller,
                builder: (BuildContext context, Widget? child) => Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      '每句填写开始时间，格式为 分:秒.百分秒（例如 00:12.34）；播放这首歌时可点「用当前」填入当前进度。',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      _isCurrentTrack
                          ? '当前播放：${formatMusicDuration(_controller.positionMs)}'
                          : '当前播放的不是这首歌；手动填写仍可用，想用「用当前」请先回到音乐页播放它。',
                      style: theme.textTheme.labelMedium?.copyWith(
                        color: _isCurrentTrack
                            ? theme.colorScheme.primary
                            : theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            // 整体偏移区：输入秒数后一键提前/延后所有歌词，适合整首歌统一错位时微调。
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
              child: Row(
                children: <Widget>[
                  // 秒数输入框占满按钮以外空间，窄屏也能完整放下标签与两个操作按钮。
                  Expanded(
                    child: TextField(
                      controller: _shiftController,
                      keyboardType: const TextInputType.numberWithOptions(
                        decimal: true,
                      ),
                      decoration: const InputDecoration(
                        labelText: '整体偏移（秒）',
                        hintText: '1',
                        isDense: true,
                        border: OutlineInputBorder(),
                        contentPadding: EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 10,
                        ),
                      ),
                      style: theme.textTheme.bodySmall,
                    ),
                  ),
                  const SizedBox(width: 8),
                  // 提前按钮把全部时间减去偏移秒数，允许一次跨多句统一校准。
                  OutlinedButton(
                    onPressed: () => _shiftAll(-1),
                    style: OutlinedButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      minimumSize: const Size(0, 36),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    child: const Text('提前 −'),
                  ),
                  const SizedBox(width: 6),
                  // 延后按钮把全部时间加上偏移秒数，适合整体慢了的情况。
                  FilledButton.tonal(
                    onPressed: () => _shiftAll(1),
                    style: FilledButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      minimumSize: const Size(0, 36),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    child: const Text('延后 +'),
                  ),
                ],
              ),
            ),
            // 歌词列表：逐句显示原文、时间输入框和「用当前」按钮，长歌词可滚动。
            Expanded(
              child: ListView.separated(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
                itemCount: _lines.length,
                separatorBuilder: (BuildContext context, int index) =>
                    const Divider(height: 1),
                itemBuilder: (BuildContext context, int index) => Padding(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  child: Row(
                    children: <Widget>[
                      SizedBox(
                        width: 30,
                        child: Text(
                          '${index + 1}',
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                      Expanded(
                        child: Text(
                          _lines[index],
                          style: theme.textTheme.bodyMedium,
                        ),
                      ),
                      const SizedBox(width: 8),
                      SizedBox(
                        width: 104,
                        child: TextField(
                          controller: _timeControllers[index],
                          keyboardType: TextInputType.datetime,
                          decoration: const InputDecoration(
                            hintText: '00:00.00',
                            isDense: true,
                            border: OutlineInputBorder(),
                          ),
                          style: theme.textTheme.bodySmall,
                        ),
                      ),
                      TextButton(
                        onPressed: () => _useCurrentPosition(index),
                        child: const Text('用当前'),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            // 底部保存区：保存时禁用按钮，防止重复提交同一份校准结果。
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
              child: SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  onPressed: _saving ? null : _save,
                  icon: _saving
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.check),
                  label: Text(_saving ? '正在保存…' : '保存校准'),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
