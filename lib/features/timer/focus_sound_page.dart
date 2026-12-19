// ─────────────────────────────────────────────────────────────
// 文件：lib/features/timer/focus_sound_page.dart
// 职责：专注背景音页面：选择雨声/咖啡馆/海浪/白噪音，调节音量，开始或停止播放。
// 对外入口：FocusSoundPage。
// 取舍：声音由原生实时合成，不下载不联网；页面离开时自动停止，避免后台无人察觉地继续播放；
//       不申请录音权限，不做闹钟式提醒；界面说明声音会持续到手动停止或离开本页。
// ─────────────────────────────────────────────────────────────

import 'dart:async';

import 'package:flutter/material.dart';

import 'focus_sound_service.dart';

// #region 页面
/// 专注背景音页。
class FocusSoundPage extends StatefulWidget {
  /// 构造：无业务参数，播放状态由本页持有。
  const FocusSoundPage({super.key});

  /// 创建背景音页状态。
  @override
  State<FocusSoundPage> createState() => _FocusSoundPageState();
}

/// 背景音页状态：当前声音、音量、播放标记与错误提示。
class _FocusSoundPageState extends State<FocusSoundPage> {
  FocusSoundKind? _playing;
  double _volume = 0.6;
  bool _busy = false;
  String? _error;

  /// 首帧后查询原生当前播放状态，重进页面也能看到真实状态。
  @override
  void initState() {
    super.initState();
    unawaited(_restore());
  }

  /// 离开页面时停止播放，避免声音在后台无人察觉地继续。
  @override
  void dispose() {
    unawaited(FocusSoundService.stop());
    super.dispose();
  }

  /// 读取原生播放状态并同步到界面。
  Future<void> _restore() async {
    final ({FocusSoundKind? kind, double volume})? state =
        await FocusSoundService.status();
    // 读取期间页面可能已关闭，此时不再更新 State。
    if (!mounted || state == null) return;
    setState(() {
      _playing = state.kind;
      _volume = state.volume;
    });
  }

  /// 开始播放所选声音；同一声音重复点击视为重新开始。
  Future<void> _play(FocusSoundKind kind) async {
    // 播放中不重复触发，避免多个合成线程叠加。
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await FocusSoundService.start(kind, volume: _volume);
      if (!mounted) return;
      setState(() => _playing = kind);
    } catch (error) {
      // 播放失败时提示原因，界面回到未播放状态。
      if (mounted) {
        setState(() {
          _playing = null;
          _error = '无法播放背景音：$error';
        });
      }
    } finally {
      // 无论成败都释放按钮锁。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 停止播放。
  Future<void> _stop() async {
    // 播放中才允许停止。
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await FocusSoundService.stop();
      if (!mounted) return;
      setState(() => _playing = null);
    } catch (error) {
      // 停止失败提示原因。
      if (mounted) setState(() => _error = '停止背景音失败：$error');
    } finally {
      // 无论成败都释放按钮锁。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 调整音量；播放中会立即生效。
  Future<void> _changeVolume(double value) async {
    setState(() => _volume = value);
    try {
      await FocusSoundService.setVolume(value);
    } catch (_) {
      // 音量同步失败不影响界面显示，后续操作会再次同步。
    }
  }

  /// 页面布局：四种声音卡片 + 音量滑杆 + 停止按钮 + 口径说明。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(title: const Text('专注背景音')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: <Widget>[
          const Text(
            '声音由本机实时合成（雨声、咖啡馆、海浪、白噪音），不下载素材也不联网；'
            '播放会一直持续到手动停止或离开本页，请注意音量。',
            style: TextStyle(fontSize: 12),
          ),
          const SizedBox(height: 12),
          for (final FocusSoundKind kind in FocusSoundKind.values)
            Card(
              margin: const EdgeInsets.only(bottom: 8),
              child: ListTile(
                leading: Icon(
                  _playing == kind ? Icons.graphic_eq : Icons.music_note_outlined,
                  color: _playing == kind ? theme.colorScheme.primary : null,
                ),
                title: Text(kind.label),
                subtitle: Text(
                  _playing == kind ? '正在播放' : '点击开始播放',
                  style: theme.textTheme.bodySmall,
                ),
                trailing: _playing == kind
                    ? IconButton(
                        tooltip: '停止',
                        onPressed: _busy ? null : _stop,
                        icon: const Icon(Icons.stop_circle_outlined),
                      )
                    : null,
                onTap: _busy ? null : () => _play(kind),
              ),
            ),
          const SizedBox(height: 8),
          Card(
            margin: const EdgeInsets.only(bottom: 12),
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Text('音量：${(_volume * 100).round()}%', style: theme.textTheme.bodySmall),
                  Slider(
                    value: _volume,
                    min: 0,
                    max: 1,
                    divisions: 20,
                    label: '${(_volume * 100).round()}%',
                    onChanged: _busy ? null : _changeVolume,
                  ),
                  // 正在播放时才显示统一停止按钮。
                  if (_playing != null)
                    OutlinedButton.icon(
                      onPressed: _busy ? null : _stop,
                      icon: const Icon(Icons.stop),
                      label: const Text('停止播放'),
                    ),
                ],
              ),
            ),
          ),
          // 有错误时显示原因。
          if (_error != null)
            Text(
              _error!,
              style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.error),
            ),
        ],
      ),
    );
  }
}
// #endregion
