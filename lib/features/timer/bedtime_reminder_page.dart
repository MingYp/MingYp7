// ─────────────────────────────────────────────────────────────
// 文件：lib/features/timer/bedtime_reminder_page.dart
// 职责：就寝提醒设置页：开关、选择每日时间、申请权限并保存/撤销提醒。
// 对外入口：BedtimeReminderPage。
// 取舍：设置只在用户点击保存后落盘并重新安排通知；权限被拒绝也保存设置但明确提示可能不送达，
//       不假装提醒已经成功安排。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import 'bedtime_reminder.dart';

// #region 页面
/// 就寝提醒设置页。
class BedtimeReminderPage extends StatefulWidget {
  /// 构造：页面无外部参数，开关与时间由本页状态持有。
  const BedtimeReminderPage({super.key});

  /// 创建设置状态，打开后异步读取已保存的就寝提醒设置。
  @override
  State<BedtimeReminderPage> createState() => _BedtimeReminderPageState();
}

/// 就寝提醒页的状态：加载标记、保存互斥标记、开关与时间。
class _BedtimeReminderPageState extends State<BedtimeReminderPage> {
  bool _loading = true;
  bool _busy = false;
  bool _enabled = false;
  TimeOfDay _time = const TimeOfDay(hour: 22, minute: 30);

  /// 页面创建后读取本机保存的设置。
  @override
  void initState() {
    super.initState();
    _load();
  }

  /// 读取已保存的设置并回填开关与时间；失败时保留默认值并提示。
  Future<void> _load() async {
    // 读取失败时结束加载并提示用户，保留默认开关与时间供重新设置。
    try {
      final BedtimeSettings settings = await BedtimeReminder.load();
      // 读取期间页面可能已关闭，此时不再更新 State。
      if (!mounted) return;
      // 读取成功后回填开关与时间，并结束加载提示。
      setState(() {
        _enabled = settings.enabled;
        _time = TimeOfDay(
          hour: settings.minutes ~/ 60,
          minute: settings.minutes % 60,
        );
        _loading = false;
      });
    } catch (_) {
      // 读取失败时结束加载并提示用户，保留默认开关与时间供重新设置。
      if (!mounted) return;
      // 结束加载提示，用户可稍后重新进入页面重试读取。
      setState(() => _loading = false);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('就寝提醒设置读取失败，请稍后重试')),
      );
    }
  }

  /// 打开系统时间选择器；确认后只改草稿，点保存才生效。
  Future<void> _pickTime() async {
    final TimeOfDay? picked = await showTimePicker(
      context: context,
      initialTime: _time,
    );
    // 用户取消选择时保留原时间，不把取消当成选了当前时间。
    if (picked == null) return;
    // 确认后更新草稿时间并刷新显示。
    setState(() => _time = picked);
  }

  /// 保存设置：开启时先申请通知权限，再落盘并按新时间重新安排每日提醒。
  Future<void> _save() async {
    // 保存进行中不重复提交，避免重复调度同一条提醒。
    if (_busy) return;
    // 标记正在保存，禁用开关、时间与保存按钮防止重复调度。
    setState(() => _busy = true);
    try {
      // 只有开启提醒时才申请通知权限，关闭时不必打扰用户。
      if (_enabled) {
        final bool granted = await BedtimeReminder.requestPermissionIfNeeded();
        // 权限被拒绝仍保存设置，但明确提示系统可能不会送达提醒。
        if (!granted && mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('系统通知权限未开启，提醒可能不会送达')),
          );
        }
      }
      await BedtimeReminder.save(
        BedtimeSettings(enabled: _enabled, minutes: _time.hour * 60 + _time.minute),
      );
      // 保存期间页面可能已关闭，此时不再使用失效的 context。
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            _enabled
                ? '已保存：每天 ${_time.format(context)} 提醒就寝'
                : '已关闭就寝提醒',
          ),
        ),
      );
    } catch (_) {
      // 保存或调度失败时恢复按钮可用状态并提示用户稍后重试。
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('保存就寝提醒失败，请稍后重试')),
      );
    } finally {
      // 无论成功失败都恢复保存按钮可用状态。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 页面布局：开关与时间卡片 + 保存按钮 + 口径说明。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(title: const Text('就寝提醒')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: <Widget>[
          // 读取本机设置期间显示细进度条，不阻塞页面框架展示。
          if (_loading) const LinearProgressIndicator(),
          Card(
            margin: const EdgeInsets.only(bottom: 12),
            child: Column(
              children: <Widget>[
                SwitchListTile(
                  title: const Text('开启就寝提醒'),
                  subtitle: const Text('每天到点发一条本地通知，提醒放下手机准备睡觉'),
                  // 开关只改草稿，保存后才写入偏好并安排通知。
                  value: _enabled,
                  onChanged: _busy
                      ? null
                      : (bool value) {
                          // 用户切换开关后刷新界面，尚未保存前不改变实际提醒。
                          setState(() => _enabled = value);
                        },
                ),
                const Divider(height: 1),
                ListTile(
                  leading: const Icon(Icons.bedtime_outlined),
                  title: const Text('提醒时间'),
                  trailing: Text(
                    _time.format(context),
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  // 保存进行中不允许修改时间，避免表单与正在调度的设置不一致。
                  onTap: _busy ? null : _pickTime,
                ),
              ],
            ),
          ),
          FilledButton.icon(
            // 保存进行中禁用按钮，防止重复写入与重复调度。
            onPressed: _busy ? null : _save,
            icon: const Icon(Icons.save_outlined),
            label: const Text('保存并安排提醒'),
          ),
          const SizedBox(height: 12),
          Text(
            '说明：按本机时区每天重复的本地通知，不联网；系统可能延迟送达，'
            '关闭通知权限或强行停止应用后可能收不到。关闭开关并保存即可撤销本提醒，'
            '不影响打卡、计时与闹钟。',
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}
// #endregion
