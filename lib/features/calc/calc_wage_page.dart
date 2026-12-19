// ─────────────────────────────────────────────────────────────
// 文件：lib/features/calc/calc_wage_page.dart
// 职责：工资估算工具页：支持月薪/时薪/日薪、三类加班、夜班补贴、全勤与扣款，
//       并可保存多份工作随时切换。
// 对外入口：CalcWagePage。
// 取舍：表单控件全部用文本控制器保存原文，统一走 parseCalcNumber 校验；
//       只有全部输入有效时才给出估算结果，保存时同样复核，避免把非法值写成零。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import 'calc_fields.dart';
import 'calc_input_domain.dart';
import 'calc_money.dart';
import 'calc_extras_repository.dart';
import 'calc_tool_scaffold.dart';
import 'calc_wage_domain.dart';

// 底薪字段标签随计薪方式变化，集中成表避免在 build 中散落 switch 分支。
const Map<WagePayMode, String> _baseAmountLabels = <WagePayMode, String>{
  WagePayMode.monthly: '月薪（底薪）',
  WagePayMode.hourly: '时薪',
  WagePayMode.daily: '日薪',
};

// #region 页面
/// 工资估算工具页。
class CalcWagePage extends StatefulWidget {
  /// 构造：页面无外部参数，已保存工作与当前表单由本页状态持有。
  const CalcWagePage({super.key});

  /// 创建工资估算状态，先填一份示例月薪，再异步读取本机保存的工作。
  @override
  State<CalcWagePage> createState() => _CalcWagePageState();
}

/// 工资估算页的状态：当前表单、已保存工作列表与加载/保存标记。
class _CalcWagePageState extends State<CalcWagePage> {
  final TextEditingController _name = TextEditingController(text: '示例工作');
  final TextEditingController _baseAmount = TextEditingController(text: '5000');
  final TextEditingController _normalUnits = TextEditingController(text: '174');
  final TextEditingController _weekdayHours = TextEditingController(text: '0');
  final TextEditingController _weekendHours = TextEditingController(text: '0');
  final TextEditingController _holidayHours = TextEditingController(text: '0');
  final TextEditingController _weekdayRate = TextEditingController(text: '1.5');
  final TextEditingController _weekendRate = TextEditingController(text: '2');
  final TextEditingController _holidayRate = TextEditingController(text: '3');
  final TextEditingController _nightShifts = TextEditingController(text: '0');
  final TextEditingController _nightAllowance = TextEditingController(text: '0');
  final TextEditingController _attendanceBonus = TextEditingController(text: '0');
  final TextEditingController _insurance = TextEditingController(text: '0');
  final TextEditingController _otherDeduction = TextEditingController(text: '0');
  WagePayMode _mode = WagePayMode.monthly;
  bool _fullAttendance = true;
  List<WageJob> _jobs = <WageJob>[];
  int? _selectedId;
  bool _loading = true;
  bool _busy = false;

  /// 释放全部输入控制器；它们由本 State 创建，离开页面时必须自己释放。
  @override
  void dispose() {
    // 逐个释放全部输入控制器，每个控制器只释放一次。
    for (final TextEditingController controller in <TextEditingController>[
      _name,
      _baseAmount,
      _normalUnits,
      _weekdayHours,
      _weekendHours,
      _holidayHours,
      _weekdayRate,
      _weekendRate,
      _holidayRate,
      _nightShifts,
      _nightAllowance,
      _attendanceBonus,
      _insurance,
      _otherDeduction,
    ]) {
      controller.dispose();
    }
    super.dispose();
  }

  /// 页面创建后读取本机保存的工作；失败时保留示例表单并结束加载提示。
  @override
  void initState() {
    super.initState();
    _loadJobs();
  }

  /// 从数据库重新读取已保存工作列表并刷新界面。
  Future<void> _loadJobs() async {
    // 读库异常时仍允许用户继续估算，只提示已保存工作读取失败。
    try {
      final List<WageJob> jobs = await CalcExtrasRepository.listWageJobs();
      // 读取期间页面可能已关闭，此时不再更新 State。
      if (!mounted) return;
      // 读取成功后写入列表并结束加载提示。
      setState(() {
        _jobs = jobs;
        _loading = false;
      });
    } catch (_) {
      // 数据库异常不应阻止用户使用计算器，保留空列表并提示加载结束。
      if (!mounted) return;
      // 结束加载提示，用户可稍后重试读取已保存的工作。
      setState(() => _loading = false);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('已保存的工作读取失败，可继续估算但暂不能保存')),
      );
    }
  }

  /// 把数字写成不带多余尾零的文本，用于回填输入框。
  String _plainNumber(double value) {
    // 整数直接显示整数，避免「21.75」以外的值被写成「2.0」。
    if (value == value.roundToDouble()) return value.toStringAsFixed(0);
    return value.toString();
  }

  /// 解析一个非负数值输入框；上界防止极端输入让结果显示无穷。
  CalcNumberInput _nonNegative(TextEditingController controller, {double max = 100000000}) =>
      parseCalcNumber(controller.text, min: 0, max: max);

  /// 解析一个倍率输入框；允许 0（不付加班费）到 10 倍。
  CalcNumberInput _multiplier(TextEditingController controller) =>
      parseCalcNumber(controller.text, min: 0, max: 10);

  /// 当前表单是否全部有效；任一输入框为空或非法都会让结果为 null。
  WageJob? _readForm() {
    final CalcNumberInput baseAmount = _nonNegative(_baseAmount);
    final CalcNumberInput normalUnits = _nonNegative(_normalUnits, max: 1000000);
    final CalcNumberInput weekdayHours = _nonNegative(_weekdayHours, max: 10000);
    final CalcNumberInput weekendHours = _nonNegative(_weekendHours, max: 10000);
    final CalcNumberInput holidayHours = _nonNegative(_holidayHours, max: 10000);
    final CalcNumberInput weekdayRate = _multiplier(_weekdayRate);
    final CalcNumberInput weekendRate = _multiplier(_weekendRate);
    final CalcNumberInput holidayRate = _multiplier(_holidayRate);
    final CalcNumberInput nightShifts = _nonNegative(_nightShifts, max: 10000);
    final CalcNumberInput nightAllowance = _nonNegative(_nightAllowance);
    final CalcNumberInput attendanceBonus = _nonNegative(_attendanceBonus);
    final CalcNumberInput insurance = _nonNegative(_insurance);
    final CalcNumberInput otherDeduction = _nonNegative(_otherDeduction);
    // 逐项检查：任何一项校验失败都不构造 WageJob，避免把空值当成零参与计算。
    for (final CalcNumberInput input in <CalcNumberInput>[
      baseAmount,
      normalUnits,
      weekdayHours,
      weekendHours,
      holidayHours,
      weekdayRate,
      weekendRate,
      holidayRate,
      nightShifts,
      nightAllowance,
      attendanceBonus,
      insurance,
      otherDeduction,
    ]) {
      // 任一输入非法就返回 null，不把空值当零参与计算或保存。
      if (input.error != null) return null;
    }
    return WageJob(
      id: _selectedId,
      name: _name.text.trim(),
      mode: _mode,
      baseAmount: baseAmount.value!,
      normalUnits: normalUnits.value!,
      weekdayOvertimeHours: weekdayHours.value!,
      weekendOvertimeHours: weekendHours.value!,
      holidayOvertimeHours: holidayHours.value!,
      weekdayRate: weekdayRate.value!,
      weekendRate: weekendRate.value!,
      holidayRate: holidayRate.value!,
      nightShifts: nightShifts.value!,
      nightAllowancePerShift: nightAllowance.value!,
      fullAttendanceBonus: attendanceBonus.value!,
      fullAttendance: _fullAttendance,
      insurance: insurance.value!,
      otherDeduction: otherDeduction.value!,
    );
  }

  /// 把一份已保存工作的内容回填到表单，并把它设为当前选中项。
  void _applyJob(WageJob job) {
    // 选中已保存工作后把整份输入回填到表单，并刷新选中状态与估算结果。
    setState(() {
      _selectedId = job.id;
      _name.text = job.name;
      _mode = job.mode;
      _baseAmount.text = _plainNumber(job.baseAmount);
      _normalUnits.text = _plainNumber(job.normalUnits);
      _weekdayHours.text = _plainNumber(job.weekdayOvertimeHours);
      _weekendHours.text = _plainNumber(job.weekendOvertimeHours);
      _holidayHours.text = _plainNumber(job.holidayOvertimeHours);
      _weekdayRate.text = _plainNumber(job.weekdayRate);
      _weekendRate.text = _plainNumber(job.weekendRate);
      _holidayRate.text = _plainNumber(job.holidayRate);
      _nightShifts.text = _plainNumber(job.nightShifts);
      _nightAllowance.text = _plainNumber(job.nightAllowancePerShift);
      _attendanceBonus.text = _plainNumber(job.fullAttendanceBonus);
      _fullAttendance = job.fullAttendance;
      _insurance.text = _plainNumber(job.insurance);
      _otherDeduction.text = _plainNumber(job.otherDeduction);
    });
  }

  /// 清空当前选择并恢复一份默认示例表单，用于新建工作。
  void _resetForm() {
    // 新建工作：清空选中项并把所有输入恢复为默认示例。
    setState(() {
      _selectedId = null;
      _name.text = '';
      _mode = WagePayMode.monthly;
      _baseAmount.text = '5000';
      _normalUnits.text = '174';
      _weekdayHours.text = '0';
      _weekendHours.text = '0';
      _holidayHours.text = '0';
      _weekdayRate.text = '1.5';
      _weekendRate.text = '2';
      _holidayRate.text = '3';
      _nightShifts.text = '0';
      _nightAllowance.text = '0';
      _attendanceBonus.text = '0';
      _fullAttendance = true;
      _insurance.text = '0';
      _otherDeduction.text = '0';
    });
  }

  /// 切换计薪方式，并为新的方式填入合理的正常出勤量默认值。
  void _selectMode(WagePayMode mode) {
    // 点同一个方式不重复刷新，避免无意义重建。
    if (mode == _mode) return;
    // 切换计薪方式后刷新表单与出勤量默认值。
    setState(() {
      _mode = mode;
      // 三种方式的正常出勤量单位不同：月薪不需要，时薪按小时，日薪按天。
      const Map<WagePayMode, String> defaults = <WagePayMode, String>{
        WagePayMode.monthly: '174',
        WagePayMode.hourly: '174',
        WagePayMode.daily: '21.75',
      };
      _normalUnits.text = defaults[mode] ?? '174';
    });
  }

  /// 校验并保存当前表单：新工作插入新行，已选工作更新原行。
  Future<void> _saveJob() async {
    final WageJob? job = _readForm();
    // 表单有非法项或名称为空时指出原因，不写入任何不完整的数据。
    if (job == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('请先修正标红的输入项并填写工作名称')),
      );
      return;
    }
    // 名称不能为空，否则列表中无法区分多份工作，也无法辨认保存的是哪一份。
    if (job.name.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('请填写工作名称，便于在列表中区分')),
      );
      return;
    }
    // 标记正在保存，禁用保存与删除按钮避免重复写入。
    setState(() => _busy = true);
    // 写入失败时保留当前输入，恢复按钮并提示用户稍后重试。
    try {
      final int id = await CalcExtrasRepository.saveWageJob(job);
      final List<WageJob> jobs = await CalcExtrasRepository.listWageJobs();
      // 保存期间页面可能已关闭，此时不再更新 State 或使用 context。
      if (!mounted) return;
      // 保存成功后记录新主键、刷新工作列表并恢复按钮可用状态。
      setState(() {
        _selectedId = id;
        _jobs = jobs;
        _busy = false;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已保存工作「${job.name}」')),
      );
    } catch (_) {
      // 写入失败时保留当前输入，恢复按钮并提示用户稍后重试。
      if (!mounted) return;
      // 恢复保存与删除按钮可用状态，用户可修正后重试。
      setState(() => _busy = false);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('工作保存失败，请稍后重试')),
      );
    }
  }

  /// 删除当前选中的工作；必须先经过确认对话框，避免误删。
  Future<void> _deleteSelected() async {
    final int? id = _selectedId;
    // 没有选中任何已保存工作时无需删除。
    if (id == null) return;
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: const Text('删除这份工作？'),
        content: Text('将删除「${_name.text.trim()}」的已保存输入，删除后不可恢复。'),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    // 用户取消或点返回时不做任何修改。
    if (confirmed != true) return;
    // 确认后先禁用操作按钮，避免重复点击导致多次删除。
    setState(() => _busy = true);
    // 删除失败时保持原列表与表单不变，恢复按钮并提示用户重试。
    try {
      await CalcExtrasRepository.deleteWageJob(id);
      final List<WageJob> jobs = await CalcExtrasRepository.listWageJobs();
      // 删除期间页面可能已关闭，此时不再更新 State。
      if (!mounted) return;
      // 删除成功后用最新列表刷新，并恢复按钮可用状态。
      setState(() {
        _jobs = jobs;
        _busy = false;
      });
      _resetForm();
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('已删除该工作')),
      );
    } catch (_) {
      // 删除失败时保持列表与表单不变，提示用户稍后重试。
      if (!mounted) return;
      // 恢复保存与删除按钮可用状态，用户可稍后重试。
      setState(() => _busy = false);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('删除失败，请稍后重试')),
      );
    }
  }

  /// 把金额显示成带千分位的两位小数；非有限值明确提示超出范围。
  String _money(double value) =>
      value.isFinite ? '¥ ${formatYuan(value)}' : '超出计算范围';

  /// 页面布局：已保存工作、工作信息、加班与补贴、扣除、估算结果。
  @override
  Widget build(BuildContext context) {
    final CalcNumberInput baseAmount = _nonNegative(_baseAmount);
    final CalcNumberInput normalUnits = _nonNegative(_normalUnits, max: 1000000);
    final CalcNumberInput weekdayHours = _nonNegative(_weekdayHours, max: 10000);
    final CalcNumberInput weekendHours = _nonNegative(_weekendHours, max: 10000);
    final CalcNumberInput holidayHours = _nonNegative(_holidayHours, max: 10000);
    final CalcNumberInput weekdayRate = _multiplier(_weekdayRate);
    final CalcNumberInput weekendRate = _multiplier(_weekendRate);
    final CalcNumberInput holidayRate = _multiplier(_holidayRate);
    final CalcNumberInput nightShifts = _nonNegative(_nightShifts, max: 10000);
    final CalcNumberInput nightAllowance = _nonNegative(_nightAllowance);
    final CalcNumberInput attendanceBonus = _nonNegative(_attendanceBonus);
    final CalcNumberInput insurance = _nonNegative(_insurance);
    final CalcNumberInput otherDeduction = _nonNegative(_otherDeduction);
    final WageJob? job = _readForm();
    final WageResult? result = job == null ? null : calculateWage(job);
    return CalcToolScaffold(
      title: '工资计算',
      children: <Widget>[
        // 读取本机工作列表期间显示细进度条，不阻塞用户直接估算。
        if (_loading) const LinearProgressIndicator(),
        // 已保存工作用可换行的选择片展示，点一下即回填整份表单。
        if (_jobs.isNotEmpty)
          CalcSectionCard(
            title: '已保存的工作',
            children: <Widget>[
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: <Widget>[
                  // 每份已保存工作一个选择片，点一下即回填整份表单。
                  for (final WageJob saved in _jobs)
                    ChoiceChip(
                      label: Text(saved.name),
                      selected: saved.id == _selectedId,
                      onSelected: (_) => _applyJob(saved),
                    ),
                ],
              ),
            ],
          ),
        CalcSectionCard(
          title: '工作信息',
          children: <Widget>[
            TextField(
              controller: _name,
              onChanged: (_) => setState(() {}), // 输入变化后立即刷新结果
              decoration: const InputDecoration(
                labelText: '工作名称',
                hintText: '例如：工厂白班 / 兼职',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            SegmentedButton<WagePayMode>(
              segments: <ButtonSegment<WagePayMode>>[
                // 三种计薪方式直接平铺，切换时同步调整正常出勤量默认值。
                for (final WagePayMode mode in WagePayMode.values)
                  ButtonSegment<WagePayMode>(
                    value: mode,
                    label: Text(mode.label),
                  ),
              ],
              selected: <WagePayMode>{_mode},
              onSelectionChanged: (Set<WagePayMode> selected) {
                // 单选分段按钮只会给出一个值，取第一个即可。
                if (selected.isNotEmpty) _selectMode(selected.first);
              },
            ),
            const SizedBox(height: 12),
            CalcNumberField(
              controller: _baseAmount,
              label: _baseAmountLabels[_mode] ?? '金额',
              suffix: '元',
              errorText: baseAmount.error,
              onChanged: (_) => setState(() {}), // 输入变化后立即刷新结果
            ),
            // 月薪制的正常出勤量不参与计算，只在时薪与日薪制下显示。
            if (_mode != WagePayMode.monthly) ...<Widget>[
              const SizedBox(height: 12),
              CalcNumberField(
                controller: _normalUnits,
                label: _mode == WagePayMode.hourly ? '正常出勤小时数' : '正常出勤天数',
                suffix: _mode == WagePayMode.hourly ? '小时' : '天',
                errorText: normalUnits.error,
                onChanged: (_) => setState(() {}), // 输入变化后立即刷新结果
              ),
            ],
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: <Widget>[
                FilledButton.icon(
                  // 保存中禁用，防止重复提交。
                  onPressed: _busy ? null : _saveJob,
                  icon: const Icon(Icons.save_outlined),
                  label: Text(_selectedId == null ? '保存为新工作' : '保存修改'),
                ),
                OutlinedButton.icon(
                  onPressed: _busy ? null : _resetForm,
                  icon: const Icon(Icons.add),
                  label: const Text('新建工作'),
                ),
                // 只有选中已保存工作时才出现删除按钮，避免删掉未保存的表单。
                if (_selectedId != null)
                  TextButton.icon(
                    onPressed: _busy ? null : _deleteSelected,
                    icon: const Icon(Icons.delete_outline),
                    label: const Text('删除这份工作'),
                  ),
              ],
            ),
          ],
        ),
        CalcSectionCard(
          title: '加班与补贴',
          children: <Widget>[
            CalcInfoRow(
              label: '加班小时基数',
              value: result == null ? '待计算' : _money(result.hourlyBase),
            ),
            const CalcHint('月薪 ÷ 21.75 天 ÷ 8 小时；时薪直接用；日薪 ÷ 8 小时。'),
            const SizedBox(height: 12),
            CalcNumberField(
              controller: _weekdayHours,
              label: '平时（工作日）加班',
              suffix: '小时',
              errorText: weekdayHours.error,
              onChanged: (_) => setState(() {}), // 输入变化后立即刷新结果
            ),
            const SizedBox(height: 12),
            CalcNumberField(
              controller: _weekdayRate,
              label: '平时加班倍率',
              suffix: '倍',
              errorText: weekdayRate.error,
              onChanged: (_) => setState(() {}), // 输入变化后立即刷新结果
            ),
            const SizedBox(height: 12),
            CalcNumberField(
              controller: _weekendHours,
              label: '周末加班',
              suffix: '小时',
              errorText: weekendHours.error,
              onChanged: (_) => setState(() {}), // 输入变化后立即刷新结果
            ),
            const SizedBox(height: 12),
            CalcNumberField(
              controller: _weekendRate,
              label: '周末加班倍率',
              suffix: '倍',
              errorText: weekendRate.error,
              onChanged: (_) => setState(() {}), // 输入变化后立即刷新结果
            ),
            const SizedBox(height: 12),
            CalcNumberField(
              controller: _holidayHours,
              label: '法定节假日加班',
              suffix: '小时',
              errorText: holidayHours.error,
              onChanged: (_) => setState(() {}), // 输入变化后立即刷新结果
            ),
            const SizedBox(height: 12),
            CalcNumberField(
              controller: _holidayRate,
              label: '节假日加班倍率',
              suffix: '倍',
              errorText: holidayRate.error,
              onChanged: (_) => setState(() {}), // 输入变化后立即刷新结果
            ),
            const SizedBox(height: 12),
            CalcNumberField(
              controller: _nightShifts,
              label: '夜班次数',
              suffix: '次',
              errorText: nightShifts.error,
              onChanged: (_) => setState(() {}), // 输入变化后立即刷新结果
            ),
            const SizedBox(height: 12),
            CalcNumberField(
              controller: _nightAllowance,
              label: '每次夜班补贴',
              suffix: '元',
              errorText: nightAllowance.error,
              onChanged: (_) => setState(() {}), // 输入变化后立即刷新结果
            ),
            const SizedBox(height: 12),
            CalcNumberField(
              controller: _attendanceBonus,
              label: '全勤奖',
              suffix: '元',
              errorText: attendanceBonus.error,
              onChanged: (_) => setState(() {}), // 输入变化后立即刷新结果
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('本月拿到全勤'),
              // 未拿全勤时不把全勤奖计入应发，开关状态随工作一起保存。
              value: _fullAttendance,
              onChanged: (bool value) => setState(() => _fullAttendance = value), // 切换是否拿到全勤并刷新应发
            ),
          ],
        ),
        CalcSectionCard(
          title: '扣除',
          children: <Widget>[
            CalcNumberField(
              controller: _insurance,
              label: '五险一金（个人部分）',
              suffix: '元',
              errorText: insurance.error,
              onChanged: (_) => setState(() {}), // 输入变化后立即刷新结果
            ),
            const SizedBox(height: 12),
            CalcNumberField(
              controller: _otherDeduction,
              label: '其他扣款',
              suffix: '元',
              errorText: otherDeduction.error,
              helper: '餐费、住宿费、迟到扣款等合计',
              onChanged: (_) => setState(() {}), // 输入变化后立即刷新结果
            ),
          ],
        ),
        CalcSectionCard(
          title: '本月估算',
          children: <Widget>[
            // 输入不完整或非法时不给结果，避免把空值当零展示误导用户。
            if (result == null)
              const Text('请先修正标红的输入项，全部有效后显示估算结果。')
            else ...<Widget>[
              CalcInfoRow(label: '基本工资', value: _money(result.basePay)),
              CalcInfoRow(label: '平时加班费', value: _money(result.weekdayOvertimePay)),
              CalcInfoRow(label: '周末加班费', value: _money(result.weekendOvertimePay)),
              CalcInfoRow(label: '节假日加班费', value: _money(result.holidayOvertimePay)),
              CalcInfoRow(label: '夜班补贴', value: _money(result.nightAllowance)),
              CalcInfoRow(label: '全勤奖', value: _money(result.attendanceBonus)),
              const Divider(height: 24),
              CalcInfoRow(label: '应发合计', value: _money(result.grossPay)),
              CalcInfoRow(label: '扣除合计', value: _money(result.deductions)),
              CalcInfoRow(
                label: '实发估算',
                value: _money(result.netPay),
                emphasize: true,
              ),
            ],
          ],
        ),
        const CalcHint(
          '估算口径：应发 = 基本工资 + 三类加班费 + 夜班补贴 + 全勤奖；实发 = 应发 − 五险一金个人部分 − 其他扣款。'
          '月薪制按每月 21.75 个计薪日、每天 8 小时折算加班基数；倍率与补贴可自行修改。'
          '结果不含个税，实际以劳动合同与工资条为准。',
        ),
      ],
    );
  }
}
// #endregion
