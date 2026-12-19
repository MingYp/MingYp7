// ─────────────────────────────────────────────────────────────
// 职责：新建、复制草稿或编辑闹钟的当地时分、名称、重复、启停与振动。
// 对外入口：showAlarmEditor；数据库、权限与系统重排只交给 AlarmController。
// 取舍：输入留在独立 StatefulDialog 内；授权失败不写数据、不丢输入。
//       单次不自行推算日期，每周必须明确勾选星期，避免界面暗中决定业务。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import 'alarm_controller.dart';
import 'alarm_domain.dart';
import 'alarm_platform.dart';

// #region 编辑入口与输入生命周期
/// 打开新建或编辑弹窗；复制来源只负责填草稿，保存时绝不传入原 ID。
/// 弹窗自己持有并释放文本控制器，避免退场动画期间提前 dispose。
Future<bool?> showAlarmEditor({
  required BuildContext context,
  AlarmEntry? alarm,
  AlarmEntry? copyFrom,
}) => showDialog<bool>(
  context: context,
  barrierDismissible: false,
  builder: (context) =>
      _AlarmEditor(alarm: copyFrom == null ? alarm : null, copyFrom: copyFrom),
);

// 编辑目标和草稿来源分开保存，复制时不会把原闹钟的启停或稍后当成新闹钟状态。
class _AlarmEditor extends StatefulWidget {
  /// 构造：alarm 是要编辑的原闹钟，copyFrom 是「复制」的来源（二选一）。
  const _AlarmEditor({this.alarm, this.copyFrom});

  final AlarmEntry? alarm;
  final AlarmEntry? copyFrom;

  /// 创建闹钟编辑弹窗状态；表单输入与保存状态都活在下面那个 State 里。
  @override
  State<_AlarmEditor> createState() => _AlarmEditorState();
}

/// 闹钟编辑弹窗的状态：名称、时间、重复日、启停、振动与保存。
///
/// 编辑与复制共用这一个表单，但两者的取值规则不同：
/// 复制只继承时间、名称与重复，**启停和振动沿用新建默认值**——
/// 复制出来的闹钟不该自动继承原闹钟的「已开启/已稍后」状态。
class _AlarmEditorState extends State<_AlarmEditor> {
  final AlarmController _controller = AlarmController.instance;
  late final TextEditingController _label;
  late TimeOfDay _time;
  late int _weekdayMask;
  late bool _weekly;
  late bool _enabled;
  late bool _vibrate;
  // 自定义铃声：URI 为空表示沿用系统默认闹铃；标题只用于界面显示。
  late String _ringtoneUri;
  String _ringtoneTitle = '系统默认闹铃';
  bool _saving = false;
  String? _error;

  /// 首帧前按「编辑原记录」或「复制来源」填充表单。
  @override
  void initState() {
    super.initState();
    final AlarmEntry? original = widget.alarm;
    final AlarmEntry? seed = widget.copyFrom ?? original;
    _label = TextEditingController(text: seed?.label ?? '');
    _time = seed == null
        ? TimeOfDay.now()
        : TimeOfDay(hour: seed.minutes ~/ 60, minute: seed.minutes % 60);
    _weekdayMask = seed?.weekdayMask ?? 0;
    _weekly = _weekdayMask != 0;
    // 草稿只复制时间、名称与重复；启停和振动沿用新建表单的默认值。
    _enabled = original?.enabled ?? true;
    _vibrate = original?.vibrate ?? true;
    // 复制模式不继承铃声：复制出的闹钟沿用系统默认铃声，避免声音意外跟随。
    _ringtoneUri = original?.ringtoneUri ?? '';
    _ringtoneTitle = _ringtoneUri.isEmpty ? '系统默认闹铃' : '自定义铃声';
  }

  /// 释放名称输入控制器；等弹窗完全卸载再释放，避免退场动画期间被读取。
  @override
  void dispose() {
    // 由真正移除弹窗的 State 释放输入资源，不在 showDialog 返回时抢先释放。
    _label.dispose();
    super.dispose();
  }

  // 时分选择器只产生输入，不申请权限，也不提前修改现有提醒。
  Future<void> _chooseTime() async {
    final TimeOfDay? time = await showTimePicker(
      context: context,
      initialTime: _time,
      helpText: '选择闹钟时刻',
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(alwaysUse24HourFormat: true),
        child: child!,
      ),
    );
    if (!mounted || time == null) return;
    setState(() => _time = time);
  }

  /// 打开系统铃声列表供选择；用户选定后只改草稿，保存时才写入配置。
  Future<void> _chooseRingtone() async {
    if (_saving) return; // 保存中不重复打开铃声选择
    try { // 读取系统铃声失败时只提示，不改原设置
      final List<({String title, String uri})> ringtones =
          await AlarmPlatform.listRingtones();
      // 系统没有可用铃声时明确提示，避免用户以为功能坏了。
      if (ringtones.isEmpty) {
        if (mounted) setState(() => _error = '系统没有可用的闹铃铃声，请先在系统设置中添加铃声。'); // 系统没有铃声时提示用户先在系统设置中添加
        return;
      }
      if (!mounted) return; // 读取期间页面已关闭则不再弹选择框
      final ({String title, String uri})? picked = await showDialog<({String title, String uri})>(
        context: context,
        builder: (BuildContext dialogContext) => SimpleDialog(
          title: const Text('选择闹钟铃声'),
          children: <Widget>[
            // 第一项是「系统默认」，对应空 URI。
            SimpleDialogOption(
              onPressed: () => Navigator.of(dialogContext).pop(
                (title: '系统默认闹铃', uri: ''),
              ),
              child: const Text('系统默认闹铃'),
            ),
            for (final ({String title, String uri}) ringtone in ringtones) // 逐个铃声列出可选项
              SimpleDialogOption(
                onPressed: () => Navigator.of(dialogContext).pop(ringtone),
                child: Text(ringtone.title, overflow: TextOverflow.ellipsis),
              ),
          ],
        ),
      );
      // 用户取消时不改变原铃声。
      if (picked == null || !mounted) return;
      setState(() { // 保存用户选中的铃声到草稿
        _ringtoneUri = picked.uri;
        _ringtoneTitle = picked.uri.isEmpty ? '系统默认闹铃' : picked.title;
      });
    } catch (error) {
      // 读取系统铃声失败时保留原设置并提示原因。
      if (mounted) setState(() => _error = '读取系统铃声失败：$error');
    }
  }

  // 仅用户保存启用项时请求调度权限；未授权时保留全部输入供返回后再试。
  Future<void> _save() async {
    if (_saving) return; // 保存中不重复提交
    if (_controller.busy) { // 控制器忙时提示稍后再保存
      setState(() => _error = '闹钟状态正在更新，请稍后再点保存；输入未保存。'); // 状态更新中提示原因，输入保留
      return;
    }
    if (_weekly && _weekdayMask == 0) { // 每周重复至少要选一天
      setState(() => _error = '每周重复至少选择一天；如只提醒一次，请改为“单次”。'); // 重复规则不完整时提示并阻止提交
      return;
  }
  // 提交前锁住按钮并清空旧反馈，避免连点或沿用上一次的错误提示。
  setState(() {
    _saving = true;
      _error = null;
    });
    try { // 提交前锁按钮并清空旧错误
  if (_enabled && !await _controller.ensureSchedulePermissions()) {
    // 启用了闹钟却拿不到权限：保留输入不提交，让用户授权后返回再点保存。
    if (mounted) {
          setState(() { // 进入保存态并清空上一次错误
            _error = '尚未取得通知和精确闹钟权限，输入未保存。若已打开系统设置，请授权后返回再点“保存”；也可关闭“启用闹钟”后保存。';
          });
        }
        return;
      }
      if (!mounted) return; // 授权失败时保留输入不提交
      final String label = _label.text.trim();
      await _controller.save(
        id: widget.alarm?.id,
        label: label.isEmpty ? '闹钟' : label,
        minutes: _time.hour * 60 + _time.minute,
        weekdayMask: _weekly ? _weekdayMask : 0,
        enabled: _enabled,
        vibrate: _vibrate,
        ringtoneUri: _ringtoneUri,
      );
      if (!mounted) return;
      // 控制器在已提交但安排失败时提供 warning；仍以“已保存”返回，不能误报失败。
      setState(() => _saving = false);
      final ModalRoute<dynamic>? route = ModalRoute.of(context);
      final NavigatorState navigator = Navigator.of(context);
      if (route?.isCurrent == true) { // 当前路由在最上层时正常关闭弹窗
        navigator.pop(true);
      } else if (route != null) { // 上方已打开响铃页时只移除本弹窗
        // 保存期间系统可能在上方打开响铃路由，只移除本弹窗，不误 pop 锁屏页。
        navigator.removeRoute(route, true);
      }
    } catch (error) { // 保存失败时保留全部输入
      if (mounted) setState(() => _error = '闹钟未能保存：$error'); // 保存异常时提示原因
    } finally {
      if (mounted) setState(() => _saving = false); // 无论成败都释放保存态
    }
  }
  // #endregion

  // #region 输入与约束提示
  @override
  Widget build(BuildContext context) {
    final String timeLabel =
        '${_time.hour.toString().padLeft(2, '0')}:${_time.minute.toString().padLeft(2, '0')}';
    return PopScope(
      // 保存/授权期间禁止返回，避免异步操作完成后误弹出外层页面。
      canPop: !_saving,
      child: AlertDialog(
        title: Text(
          widget.copyFrom != null
              ? '复制闹钟'
              : (widget.alarm == null ? '新建闹钟' : '编辑闹钟'),
        ),
        content: SizedBox(
          width: 420,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                // 复制模式多一句说明：修改的是副本，保存只新增不改原闹钟。
                if (widget.copyFrom != null) ...<Widget>[
                  const Text('已带入原闹钟的名称、时间和重复设置。保存会新增一项，不会改动原闹钟。'),
                  const SizedBox(height: 12),
                ],
                // 时间按钮：点开系统时间选择器；标签用大号字突出时间本身。
                OutlinedButton.icon(
                  onPressed: _saving ? null : _chooseTime,
                  icon: const Icon(Icons.access_time),
                  label: Text(
                    timeLabel,
                    style: Theme.of(context).textTheme.headlineMedium,
                  ),
                ),
                const SizedBox(height: 12),
                // 名称输入：可留空（留空会用默认「闹钟」）。
                TextField(
                  controller: _label,
                  enabled: !_saving,
                  textInputAction: TextInputAction.done,
                  decoration: const InputDecoration(
                    labelText: '名称',
                    hintText: '留空使用“闹钟”',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 16),
                // 重复模式：单次 / 每周，二选一。
                SegmentedButton<bool>(
                  segments: const <ButtonSegment<bool>>[
                    ButtonSegment<bool>(value: false, label: Text('单次')),
                    ButtonSegment<bool>(value: true, label: Text('每周')),
                  ],
                  selected: <bool>{_weekly},
                  onSelectionChanged: _saving
                      ? null
                      : (selection) =>
                            setState(() => _weekly = selection.single), // 重复方式切换只改草稿
                ),
                const SizedBox(height: 8),
                // 每周模式显示 7 个星期可选；单次模式换成一句口径说明。
                if (_weekly)
                  _buildWeekdays()
                else
                  const Text('只提醒下一次当地这个时刻；响过后自动关闭，已选择的“稍后”仍保留本次。'),
                // 启用开关：关着只保存设置，不排提醒。
                SwitchListTile.adaptive(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('启用闹钟'),
                  subtitle: const Text('关闭时只保存设置，不安排提醒'),
                  value: _enabled,
                  onChanged: _saving
                      ? null
                      : (value) => setState(() => _enabled = value), // 启用开关只改草稿
                ),
                // 振动开关：响铃仍用系统默认声音，振动单独控制。
                SwitchListTile.adaptive(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('振动'),
                  subtitle: const Text('响铃使用系统默认闹铃，可另外开启振动'),
                  value: _vibrate,
                  onChanged: _saving
                      ? null
                      : (value) => setState(() => _vibrate = value), // 振动开关只改草稿
                ),
                // 自定义铃声：点开系统铃声列表选择，保存后按该 URI 播放。
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.music_note_outlined),
                  title: const Text('铃声'),
                  subtitle: Text(_ringtoneTitle),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: _saving ? null : _chooseRingtone,
                ),
                // 两条口径：每项最长响 5 分钟；同时响铃时停止/稍后统一作用于全部。
                const Text('每项最多响 5 分钟。同时响铃合并为一个声音；停止或稍后 10 分钟统一作用于全部当前响铃。'),
                const SizedBox(height: 8),
                const Text(
                  '锁屏全屏权限不是启用必需项；未授权仍可通知提醒和响铃，但无法保证显示锁屏页面。请在闹钟列表中按需授权。',
                ),
                // 编辑已有闹钟时的提醒：保存会重排，并取消当前响铃与稍后。
                if (widget.alarm != null) ...<Widget>[
                  const SizedBox(height: 8),
                  Text(
                    '保存修改会重排提醒，并取消这项当前响铃和稍后提醒。',
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                ],
                // 保存/授权失败的错误提示：保留输入，不关闭弹窗。
                if (_error != null) ...<Widget>[
                  const SizedBox(height: 12),
                  Text(
                    _error!,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
        actions: <Widget>[
          // 取消：不提交任何修改，也不改提醒安排。
          TextButton(
            onPressed: _saving ? null : () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          // 保存：保存中禁用并显示转圈与「处理中…」文案。
          FilledButton.icon(
            onPressed: _saving ? null : _save,
            icon: _saving
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.save_outlined),
            label: Text(_saving ? '处理中…' : '保存'),
          ),
        ],
      ),
    );
  }

  // bit0 至 bit6 固定对应周一到周日；切换单次时保留未提交勾选以免丢输入。
  Widget _buildWeekdays() {
    const List<String> weekdays = <String>[
      '周一',
      '周二',
      '周三',
      '周四',
      '周五',
      '周六',
      '周日',
    ];
    return Wrap(
      spacing: 6,
      runSpacing: 4,
      children: <Widget>[
        for (int index = 0; index < weekdays.length; index++)
          FilterChip(
            label: Text(weekdays[index]),
            selected: (_weekdayMask & (1 << index)) != 0,
            onSelected: _saving
                ? null
                : (selected) => setState(() {
                    final int bit = 1 << index;
                    _weekdayMask = selected
                        ? _weekdayMask | bit
                        : _weekdayMask & ~bit;
                    _error = null;
                  }),
          ),
      ],
    );
  }
  // #endregion
}
