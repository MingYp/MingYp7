// ─────────────────────────────────────────────────────────────
// 职责：签到项目独立编辑弹窗，收集单层分类、名称、网址、App、周期及提醒。
// 对外入口：showCheckinEditor、CheckinEditorResult；可选 onSave 由页面注入事务。
// 入口兼容：旧调用仍只返回结果；新版等待 onSave 成功才退场，失败保留输入。
// 取舍：控制器由弹窗 State 持有并在退场后释放，避免关闭动画读取已释放对象；
//       权限拒绝保留所有输入，不静默关闭提醒，也不提交新开启的提醒。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import 'checkin_app_picker.dart';
import 'checkin_apps.dart';
import 'checkin_domain.dart';
import 'checkin_notifications.dart';
import 'checkin_repository.dart';

// #region 对外入口与表单结果
/// 经过校验与用户确认的编辑结果，交给页面统一保存及同步提醒。
class CheckinEditorResult {
  /// 保存已确认输入的只读结果，避免页面依赖弹窗控制器生命周期。
  const CheckinEditorResult({
    required this.name,
    required this.url,
    required this.schedule,
    required this.reminderMinutes,
    this.appPackage,
    this.appName,
    this.categoryId,
  });

  /// 名称已去掉首尾空白，避免空名称落库。
  final String name;

  /// 空网址归一为 null，允许普通项目与网站项目相互转换。
  final String? url;

  /// 列表选择的目标包名；null 表示主动清除，不提供手填入口。
  final String? appPackage;

  /// 选择时的应用名称用于展示，避免项目加载依赖实时应用查询。
  final String? appName;

  /// 周期由纯领域对象承载，避免界面另写一套统计规则。
  final CheckinSchedule schedule;

  /// 用户选择的单层分类；null 表示明确保存为未分类。
  final int? categoryId;

  /// null 表示关闭提醒，其余为本地一天内的分钟数。
  final int? reminderMinutes;
}

/// 打开创建或编辑弹窗；取消不返回结果，因此不会触发持久化。
Future<CheckinEditorResult?> showCheckinEditor(
  BuildContext context, {
  CheckinItem? item,
  List<CheckinCategory> categories = const <CheckinCategory>[],
  Future<void> Function(CheckinEditorResult result)? onSave,
}) => showDialog<CheckinEditorResult>(
  context: context,
  barrierDismissible: false,
  builder: (BuildContext context) =>
      _CheckinEditorDialog(item: item, categories: categories, onSave: onSave),
);
// #endregion

// #region 有生命周期的编辑弹窗
class _CheckinEditorDialog extends StatefulWidget {
  const _CheckinEditorDialog({
    this.item,
    required this.categories,
    this.onSave,
  });

  // 原项目用于默认值、周期变更确认及归档提醒说明。
  final CheckinItem? item;
  // 分类使用页面同事务快照；弹窗内不另读数据库，避免默认关联被陈旧列表清除。
  final List<CheckinCategory> categories;
  // 可选保存回调兼容旧入口；新版在弹窗内等持久化成功才退场，失败保留输入。
  final Future<void> Function(CheckinEditorResult result)? onSave;

  /// 创建记忆编辑弹窗状态；表单输入与提交状态都活在下面那个 State 里。
  @override
  State<_CheckinEditorDialog> createState() => _CheckinEditorDialogState();
}

/// 记忆项目编辑弹窗的状态：名称、网址、目标 App、分类、周期与提醒时间。
///
/// 所有输入都先只存在这个弹窗里，**未确认前不动任何数据也不排提醒**。
/// 新版在弹窗内等待持久化成功才退场；失败保留全部输入，用户改完可重试。
class _CheckinEditorDialogState extends State<_CheckinEditorDialog> {
  // 输入只保存在弹窗 State，未确认前不会改项目，也不会安排提醒。
  final GlobalKey<FormState> _formKey = GlobalKey<FormState>();
  late final TextEditingController _nameController;
  late final TextEditingController _urlController;
  // 目标 App 只从选择器返回，不把包名暴露为可编辑文本。
  String? _appPackage;
  String? _appName;
  // 零只作表单的未分类哨兵，持久化一律还原 null，不创建虚假分类身份。
  late int _categoryValue;
  late CheckinScheduleType _type;
  late int _weekdayMask;
  late int _weeklyTarget;
  late bool _reminderEnabled;
  late TimeOfDay _reminderTime;
  // 异步 App/时间选择、规则确认和权限请求共用锁，避免重复提交与弹窗叠加。
  bool _submitting = false;
  String? _feedback;

  /// 首帧前按「原项目 → 默认值」填充全部输入。
  @override
  void initState() {
    super.initState();
    final CheckinItem? item = widget.item;
    final CheckinSchedule schedule = item?.schedule ?? const CheckinSchedule();
    _nameController = TextEditingController(text: item?.name ?? '');
    _urlController = TextEditingController(text: item?.url ?? '');
    _appPackage = item?.appPackage;
    _appName = item?.appName;
    _categoryValue = item?.categoryId ?? 0;
    _type = schedule.type;
    _weekdayMask = schedule.weekdayMask;
    _weeklyTarget = schedule.weeklyTarget;
    _reminderEnabled = item?.reminderMinutes != null;
    // 关闭提醒时只是准备默认选择时间，并不创建通知或开启开关。
    final int minutes = item?.reminderMinutes ?? 9 * 60;
    _reminderTime = TimeOfDay(hour: minutes ~/ 60, minute: minutes % 60);
  }

  /// 释放两个输入控制器；等弹窗完全卸载再释放，避免退场动画期间还被读取。
  @override
  void dispose() {
    // 弹窗完全卸载才释放，避免 Navigator 退场动画继续访问控制器。
    _nameController.dispose();
    _urlController.dispose();
    super.dispose();
  }

  // #region 校验与确认
  Future<void> _chooseApp() async {
    if (_submitting) return;
    setState(() => _submitting = true);
    try {
      final CheckinApp? app = await showCheckinAppPicker(
        context,
        selectedPackage: _appPackage,
      );
      // 取消不覆盖原选择；保存项目之前仍只修改弹窗内的临时配置。
      if (!mounted || app == null) return;
      setState(() {
        _appPackage = app.packageName;
        _appName = app.name;
        _feedback = null;
      });
    } catch (error) {
      if (mounted) setState(() => _feedback = '选择目标 App 失败：$error');
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  /// 清除已选择的目标 App（只改弹窗内的临时值，提交前不影响任何数据）。
  void _clearApp() {
    if (_submitting) return;
    setState(() {
      _appPackage = null;
      _appName = null;
      _feedback = null;
    });
  }

  Future<void> _chooseTime({bool enabling = false}) async {
    if (_submitting) return;
    setState(() => _submitting = true);
    try {
      final TimeOfDay? time = await showTimePicker(
        context: context,
        initialTime: _reminderTime,
        helpText: '选择每日提醒时间',
        cancelText: '取消',
        confirmText: '确定',
      );
  if (!mounted || time == null) return;
  // 用户实际选了时间才更新；取消时间选择时不悄悄启用提醒。
  setState(() {
        _reminderTime = time;
        // 新开启必须实际选择时间；取消时间选择保持关闭，而不是默默使用默认值。
        if (enabling) _reminderEnabled = true;
        _feedback = null;
      });
    } catch (error) {
      if (mounted) setState(() => _feedback = '选择提醒时间失败：$error');
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  /// 提交表单：校验 → 必要时确认 → 持久化；成功才退场。
  ///
  /// 两类校验前置：表单字段校验、以及周次模式下「至少选一天」。
  /// 提交期间加锁，避免连点造成重复保存或叠出多个确认弹窗。
  Future<void> _submit() async {
    if (_submitting || !_formKey.currentState!.validate()) return;
    if (_type == CheckinScheduleType.weekdays && _weekdayMask == 0) {
      setState(() => _feedback = '请至少选择一个应签日。');
      return;
  }
  // 提交前锁住界面并清掉旧反馈，避免连点或沿用上一次的错误提示。
  setState(() {
    _submitting = true;
      _feedback = null;
    });
    try {
      final CheckinSchedule schedule = CheckinSchedule(
        type: _type,
        // 非指定日周期不使用掩码；空选择只在指定日模式拒绝，其他模式归一默认值。
        weekdayMask: _weekdayMask == 0 ? 127 : _weekdayMask,
        weeklyTarget: _weeklyTarget,
      );
      final CheckinItem? item = widget.item;
      if (item != null && !item.schedule.sameRule(schedule)) {
        final bool? confirmed = await showDialog<bool>(
          context: context,
          builder: (BuildContext context) => AlertDialog(
            title: const Text('更改打卡周期？'),
            content: const Text('历史打卡记录会保留，但连续记录和月完成率将按新规则重新计算。补签也计入新目标。'),
            actions: <Widget>[
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('返回修改'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: const Text('确认更改'),
              ),
            ],
          ),
        );
        if (!mounted || confirmed != true) return;
      }
      final int? minutes = _reminderEnabled
          ? _reminderTime.hour * 60 + _reminderTime.minute
          : null;
      // 归档编辑只保存配置不调度；活跃项目新开或改时间必须先获得权限。
      if (minutes != null &&
          item?.isArchived != true &&
          (item?.reminderMinutes == null || item?.reminderMinutes != minutes)) {
        final bool allowed =
            await CheckinNotifications.requestPermissionIfNeeded();
        if (!mounted) return;
        if (!allowed) {
          setState(
            () =>
                _feedback = '未获得通知权限，本次尚未保存。请到系统设置允许通知后重试，或主动关闭提醒再保存；已填内容不会丢失。',
          );
          return;
        }
      }
      if (!mounted) return;
      final String url = _urlController.text.trim();
      final result = CheckinEditorResult(
        name: _nameController.text.trim(),
        url: url.isEmpty ? null : url,
        appPackage: _appPackage,
        appName: _appName,
        schedule: schedule,
        reminderMinutes: minutes,
        categoryId: _categoryValue == 0 ? null : _categoryValue,
      );
      // 持久化成功才关闭；失败沿用当前表单，取消从不触发此回调。
      await widget.onSave?.call(result);
      if (mounted) Navigator.pop(context, result);
    } catch (error) {
      // 权限或事务失败保留全部输入；通知同步不在回调中，已提交数据不会误报失败。
      if (mounted) setState(() => _feedback = '尚未保存，输入已保留：$error');
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }
  // #endregion

  @override
  Widget build(BuildContext context) {
    final bool archived = widget.item?.isArchived == true;
    return PopScope(
      canPop: !_submitting,
      child: AlertDialog(
        title: Text(widget.item == null ? '新建打卡项目' : '编辑打卡项目'),
        content: SizedBox(
          width: 440,
          child: SingleChildScrollView(
            child: Form(
              key: _formKey,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  TextFormField(
                    controller: _nameController,
                    autofocus: true,
                    enabled: !_submitting,
                    decoration: const InputDecoration(labelText: '名称'),
                    validator: (String? value) =>
                        (value ?? '').trim().isEmpty ? '请输入项目名称' : null,
                  ),
                  const SizedBox(height: 12),
                  // 只提供一层分类；未分类是合法显式选择，不强迫新旧项目归组。
                  // 分类下拉：0 是「未分类」的哨兵值，其余是分类 ID。
                  // 若原分类已不在列表中，仍保留一个占位项，避免悄悄改掉归属。
                  DropdownButtonFormField<int>(
                    initialValue: _categoryValue,
                    isExpanded: true,
                    decoration: const InputDecoration(labelText: '分类（可选）'),
                    items: <DropdownMenuItem<int>>[
                      // 固定项：未分类。
                      const DropdownMenuItem(value: 0, child: Text('未分类')),
                      for (final category in widget.categories)
                        DropdownMenuItem(
                          value: category.id,
                          child: Text(category.name),
                        ),
                      if (_categoryValue != 0 &&
                          !widget.categories.any(
                            (category) => category.id == _categoryValue,
                          ))
                        DropdownMenuItem(
                          value: _categoryValue,
                          child: const Text('原分类（请在主页刷新后检查）'),
                        ),
                    ],
                    onChanged: _submitting
                        ? null
                        : (value) {
                            // 提交期间不可改；选中值直接写入 _categoryValue。
                            if (value != null) {
                              setState(() => _categoryValue = value);
                            }
                          },
                  ),
                  const SizedBox(height: 12),
                  // 网址（可选）：填了之后可从浏览器入口打开，与目标 App 互不干扰。
                  TextFormField(
                    controller: _urlController,
                    enabled: !_submitting,
                    keyboardType: TextInputType.url,
                    decoration: const InputDecoration(
                      labelText: '网址（可选）',
                      helperText: '填写后可通过现有浏览器入口打开，可与目标 App 同时使用。',
                      helperMaxLines: 3,
                    ),
                  ),
                  const SizedBox(height: 16),
                  // 目标 App 区：只展示，不可手填包名（只能从已安装列表选）。
                  Text(
                    '目标 App（可选）',
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                  const SizedBox(height: 6),
                  // 当前选择：未选提示「尚未选择」；已选优先显示应用名，否则包名。
                  Text(
                    _appPackage == null
                        ? '尚未选择'
                        : (_appName?.trim().isNotEmpty == true
                              ? _appName!
                              : _appPackage!),
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                  ),
                  // 选择/更换与清除两个入口。
                  Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    children: <Widget>[
                      // 选择按钮：已选过则文案变「更换 App」。
                      OutlinedButton.icon(
                        onPressed: _submitting ? null : _chooseApp,
                        icon: const Icon(Icons.apps),
                        label: Text(
                          _appPackage == null ? '从已安装 App 中选择' : '更换 App',
                        ),
                      ),
                      // 清除只在已选时出现。
                      if (_appPackage != null)
                        TextButton.icon(
                          onPressed: _submitting ? null : _clearApp,
                          icon: const Icon(Icons.clear),
                          label: const Text('清除选择'),
                        ),
                    ],
                  ),
                  // 口径说明：网址与 App 都是独立入口，打开不会自动打卡。
                  const Text(
                    '网址与 App 是独立打开入口，打开任一都不会自动打卡；请完成后返回手动打卡。目标卸载或不可启动时会提示重新选择，不会自动清除设置。',
                    style: TextStyle(fontSize: 12),
                  ),
                  const SizedBox(height: 16),
                  // 周期选择采用下拉，避免窄屏三种长中文标签挤在一行。
                  // 周期下拉：每天 / 每周指定日期 / 每周 N 次。
                  DropdownButtonFormField<CheckinScheduleType>(
                    initialValue: _type,
                    decoration: const InputDecoration(labelText: '打卡周期'),
                    items: const <DropdownMenuItem<CheckinScheduleType>>[
                      DropdownMenuItem(
                        value: CheckinScheduleType.daily,
                        child: Text('每天'),
                      ),
                      DropdownMenuItem(
                        value: CheckinScheduleType.weekdays,
                        child: Text('每周指定日期'),
                      ),
                      DropdownMenuItem(
                        value: CheckinScheduleType.weeklyCount,
                        child: Text('每周 N 次'),
                      ),
                    ],
                    onChanged: _submitting
                        ? null
                        : (CheckinScheduleType? type) {
                            // 换周期时清掉上一次的反馈提示。
                            if (type != null) {
                              setState(() {
                                _type = type;
                                _feedback = null;
                              });
                            }
                          },
                  ),
                  // 每周指定日期模式：7 个星期可选片，按位掩码存储。
                  if (_type == CheckinScheduleType.weekdays) ...<Widget>[
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 6,
                      children: <Widget>[
                        // 一周七天：bit0 周一 … bit6 周日，勾选就把对应位打开或清掉。
                        for (int day = 0; day < 7; day++)
                          FilterChip(
                            label: Text(
                              '周${const <String>['一', '二', '三', '四', '五', '六', '日'][day]}',
                            ),
                            selected: (_weekdayMask & (1 << day)) != 0,
                            onSelected: _submitting
                                ? null
                                : (bool selected) {
                                    setState(() {
                                      _feedback = null;
                                      if (selected) {
                                        _weekdayMask |= 1 << day;
                                      } else {
                                        _weekdayMask &= ~(1 << day);
                                      }
                                    });
                                  },
                          ),
                      ],
                    ),
                    // 口径：只有「应签日」参与连续计算，非应签日打卡不加也不断。
                    const Text('只按应签日计算连续；非应签日额外打卡不会打断或增加连续。'),
                  ],
                  // 每周 N 次模式：目标次数 1~7 的下拉。
                  if (_type == CheckinScheduleType.weeklyCount) ...<Widget>[
                    const SizedBox(height: 12),
                    DropdownButtonFormField<int>(
                      initialValue: _weeklyTarget,
                      decoration: const InputDecoration(labelText: '每周目标次数'),
                      items: <DropdownMenuItem<int>>[
                        for (int count = 1; count <= 7; count++)
                          DropdownMenuItem(
                            value: count,
                            child: Text('$count 次'),
                          ),
                      ],
                      onChanged: _submitting
                          ? null
                          : (int? count) {
  if (count != null) {
    // 周目标次数变更直接写回临时表单状态，不触发任何保存。
    setState(() {
                                  _weeklyTarget = count;
                                  _feedback = null;
                                });
                              }
                            },
                    ),
                    const SizedBox(height: 8),
                    // 口径：按周计达标，未结束且未达标的本周不算断。
                    const Text('周一开始，一天最多一次；连续以达标周计，尚未结束且未达标的本周不会算断。'),
                  ],
                  const Divider(height: 28),
                  // 提醒开关：开启会先走时间选择（不选时间不算开）；关闭只是清开关。
                  // 归档期间即使开着也只保存设置、不安排提醒。
                  SwitchListTile.adaptive(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('启用提醒'),
                    subtitle: Text(
                      archived ? '归档期间仅保存设置，不安排提醒' : '默认关闭，开启时需允许系统通知',
                    ),
                    value: _reminderEnabled,
                    onChanged: _submitting
                        ? null
                        : (bool enabled) async {
                            // 打开：必须实际选一个时间，取消时间选择则保持关闭。
                            if (enabled) {
                              await _chooseTime(enabling: true);
                            } else {
                              // 关闭：只把开关置假并清掉上次反馈。
                              setState(() {
                                _reminderEnabled = false;
                                _feedback = null;
                              });
                            }
                          },
                  ),
                  // 提醒时间按钮：只在开关打开时出现，点开可改时间。
                  if (_reminderEnabled)
                    OutlinedButton.icon(
                      onPressed: _submitting ? null : _chooseTime,
                      icon: const Icon(Icons.schedule),
                      label: Text('提醒时间：${_reminderTime.format(context)}'),
                    ),
                  const SizedBox(height: 8),
                  // 提醒口径：同日合并、系统可能延迟、重启恢复、不承诺自动停。
                  const Text(
                    '相同时间的当日适用项目合并为一条提醒。系统可能延迟通知，重启后会恢复安排；不承诺已打卡自动停止提醒，也不承诺强行停止应用后仍送达。',
                    style: TextStyle(fontSize: 12),
                  ),
                  // 归档项目的特殊说明：能编辑查看，但不能打卡。
                  if (archived)
                    const Padding(
                      padding: EdgeInsets.only(top: 8),
                      child: Text('归档项目可以编辑、查看记录，但不能打卡；恢复后才重新安排提醒。'),
                  ),
                  // 校验或保存失败的原因：以错误色显示在底部。
                  if (_feedback != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 12),
                      child: Text(
                        _feedback!,
                        style: TextStyle(
                          color: Theme.of(context).colorScheme.error,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: _submitting ? null : () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: _submitting ? null : _submit,
            child: Text(_submitting ? '处理中…' : '保存'),
          ),
        ],
      ),
    );
  }
}
// #endregion
