// ─────────────────────────────────────────────────────────────
// 文件：lib/features/table/table_schedule_page.dart
// 职责：课程表编辑页——按周查看、逐格增删课程、设置周次/单双周/对齐/字号，并整表保存。
// 对外入口：TableSchedulePage（列表页对课程表类型分发到这里）。
// 取舍：格子按「当前周」过滤显示，但存储保留全部课程，切周只是换滤镜；
//       同一格允许多门课（不同周次由单双周/起止周区分），因为真实课表就是如此。
//       提交期间锁住页面，内容离页前确认；只翻周不算修改，避免浏览也被要求保存。
// ─────────────────────────────────────────────────────────────

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'table_draft_guard.dart';
import 'table_colors.dart';
import 'table_dialogs.dart';
import 'table_domain.dart';
import 'table_edit_domain.dart';
import 'table_repository.dart';
import 'table_image_export.dart';
import 'table_class_reminder.dart';
import 'table_today_domain.dart';

// #region 页面
/// 课程表编辑页。
class TableSchedulePage extends StatefulWidget {
  /// 构造：doc 是打开时的课程表快照，本页持有它的可修改副本。
  const TableSchedulePage({super.key, required this.doc});

  /// 打开时的表格快照；页面内部持有可修改副本。
  final TableDoc doc;

  /// 创建课程表编辑页状态；内存副本与保存状态都活在下面那个 State 里。
  @override
  State<TableSchedulePage> createState() => _TableSchedulePageState();
}

/// 课程表编辑页的状态：按周次与单双周显示课程，并保存整张表。
class _TableSchedulePageState extends State<TableSchedulePage> {
  // 内存快照：编辑先改这里，保存时整表写库。
  late TableDoc _doc = widget.doc;
  late String _savedContent = tableContentKey(_doc);
  bool _saving = false;
  bool _exporting = false;

  /// 当前周的图片导出只读草稿，不保存课程或改变浏览周次。
  Future<void> _exportImage() async {
    // 保存和导出互斥，防止冻结的是一半新一半旧的表格。
    if (_saving || _exporting) return;
    // 导出期间用遮罩拦住编辑，独立弹窗关闭后恢复原草稿。
    setState(() => _exporting = true);
    // 图片只读快照，系统保存器或渲染失败不改变原表保存基线。
    try {
      await showTableImageExport(context, _doc);
    } // 导出异常与表格保存分开反馈，不改变已保存基线。
    catch (_) {
      // 导出路由失败时保留草稿，不能把错误误报为正文保存失败。
      if (mounted)
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('图片导出未完成，表格内容保持不变')));
    } finally {
      // 弹窗返回后宿主仍存在才释放导出锁。
      if (mounted) setState(() => _exporting = false);
    }
  }

  /// 首帧前给一个可用的开学日期：没设过就按本周周一。
  ///
  /// 只改内存副本，不写库；用户随时可在顶栏改，改完保存才落盘。
  @override
  void initState() {
    super.initState();
    // 没设过开学日期时，先按「本周周一」给一个能用的默认值，
    // 让日期列立刻有内容；用户随时可在顶栏改，改完保存才写库。
    if (_doc.termStartMs <= 0) {
      _doc = _doc.copyWith(
        termStartMs: _mondayOf(DateTime.now()).millisecondsSinceEpoch,
      );
    }
  }

  // 取某天所在周的周一；只保留日期部分，避免时分秒影响换算。
  DateTime _mondayOf(DateTime date) {
    final DateTime day = DateTime(date.year, date.month, date.day);
    return day.subtract(Duration(days: day.weekday - 1));
  }

  // 顶栏与表头统一用「月-日」，年份在学期内不重复显示。
  String _shortDate(DateTime date) {
    String two(int value) => value.toString().padLeft(2, '0');
    return '${two(date.month)}-${two(date.day)}';
  }

  // 选开学第一周：取所选日期所在周的周一，之后所有周次都按它推算。
  Future<void> _pickTermStart() async {
    final DateTime initial = _doc.termStartDate ?? _mondayOf(DateTime.now());
    final DateTime? picked = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: DateTime(2000),
      lastDate: DateTime(2100),
      helpText: '选择开学第一周的任意一天（自动取那一周的周一）',
    );
    if (picked == null || !mounted) return;
    setState(
      () => _doc = _doc.copyWith(
        termStartMs: _mondayOf(picked).millisecondsSinceEpoch,
      ),
    );
  }

  // 保存：和自由表格一致，成功后用库返回的快照替换本地。
  Future<void> _save() async {
    // 同一份草稿只提交一次，保存时冻结快照并禁止继续编辑。
    if (_saving) return;
    final TableDoc draft = _doc;
    // 保存前先上锁，保护层在本帧更新后同时阻止返回和编辑。
    setState(() => _saving = true);
    // 仓库负责整表原子更新，失败时不推进编辑器的已保存基线。
    try {
      final TableDoc saved = draft.id > 0
          ? await TableRepository.update(draft)
          : await TableRepository.insert(draft);
      // 已离页不再更新组件，数据库提交结果仍保留。
      if (!mounted) return;
      // 成功后同时更新已保存基线，日期和课程不会留下虚假的未保存提示。
      setState(() {
        _doc = saved;
        _savedContent = tableContentKey(saved);
        _saving = false;
      });
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('已保存')));
      // 保存后课程/开学日期可能变化，按最新已保存课程表重排未来 60 天上课提醒。
      unawaited(_syncClassReminder());
    } catch (error) {
      // 失败后保留草稿和原基线，重新保存或放弃仍由用户选择。
      if (!mounted) return;
      // 只释放操作锁，不清掉输入或假称已经保存。
      setState(() => _saving = false);
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('保存失败：$error')));
    }
  }

  /// 按最新已保存课程表重排课前 10 分钟提醒；未开启时取消本模块通知，失败不阻断保存。
  Future<void> _syncClassReminder() async {
    try { // 通知调度失败只吞掉，保存结果与课程表不受影响
      final ({bool enabled, TimeOfDay firstPeriod, int periodMinutes}) settings =
          await TableClassReminderService.loadSettings();
      // 未开启提醒时只取消本模块旧通知，不改课程表。
      if (!settings.enabled) {
        await TableClassReminderService.cancelAll();
        return;
      }
      final List<TableDoc> docs = await TableRepository.list();
      await TableClassReminderService.reschedule(
        docs: docs,
        firstPeriod: settings.firstPeriod,
        periodMinutes: settings.periodMinutes,
      );
    } catch (_) {
      // 通知调度失败只被吞掉，保存结果与课程表不受影响。
    }
  }

  /// 打开上课提醒设置弹窗：开关 + 第1节开始时间 + 每节时长；保存后重排未来 60 天课前 10 分钟提醒。
  Future<void> _editClassReminder() async {
    final ({bool enabled, TimeOfDay firstPeriod, int periodMinutes}) initial =
        await TableClassReminderService.loadSettings();
    if (!mounted) return; // 读取设置期间页面已关闭则不再弹窗
    bool enabled = initial.enabled;
    TimeOfDay firstPeriod = initial.firstPeriod;
    int periodMinutes = initial.periodMinutes;
    final ({bool enabled, TimeOfDay firstPeriod, int periodMinutes})? result =
        await showDialog<({bool enabled, TimeOfDay firstPeriod, int periodMinutes})>(
      context: context,
      builder: (BuildContext dialogContext) => StatefulBuilder(
        builder: (BuildContext context, StateSetter setDialogState) => AlertDialog(
          title: const Text('上课提醒（课前 10 分钟）'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('开启上课提醒'),
                  subtitle: const Text('按节次时间提前 10 分钟提醒；同一节多门课合并一条通知'),
                  value: enabled,
                  onChanged: (bool value) => setDialogState(() => enabled = value),
                ),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('第 1 节开始时间'),
                  trailing: TextButton(
                    onPressed: () async {
                      final TimeOfDay? picked = await showTimePicker(
                        context: dialogContext,
                        initialTime: firstPeriod,
                      );
                      // 取消时间选择时保持原第1节开始时间。
                      if (picked != null && dialogContext.mounted) {
                        setDialogState(() => firstPeriod = picked);
                      }
                    },
                    child: Text('${firstPeriod.hour.toString().padLeft(2, '0')}:${firstPeriod.minute.toString().padLeft(2, '0')}'),
                  ),
                ),
                Text('每节时长：$periodMinutes 分钟（第 N 节 = 第1节开始 + (N-1)×时长）'),
                Slider(
                  value: periodMinutes.toDouble(),
                  min: 20,
                  max: 120,
                  divisions: 20,
                  label: '$periodMinutes 分钟',
                  onChanged: (double value) => setDialogState(() => periodMinutes = value.round()),
                ),
                const Text(
                  '保存/修改课程表或重新设置提醒后，会按各节开始前 10 分钟重排未来 60 天通知（支持前 12 节，系统可能延迟）；'
                  '只读课程表，不自动修改课程、不自动发送通知到其他应用。',
                  style: TextStyle(fontSize: 12),
                ),
              ],
            ),
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop((
                enabled: enabled,
                firstPeriod: firstPeriod,
                periodMinutes: periodMinutes,
              )),
              child: const Text('保存'),
            ),
          ],
        ),
      ),
    );
    // 用户取消时保持原提醒设置。
    if (result == null || !mounted) return;
    try { // 保存设置/申请权限失败时提示，不影响课程表
      final bool granted = result.enabled
          ? await TableClassReminderService.requestPermissionIfNeeded()
          : true;
      await TableClassReminderService.saveSettings(
        enabled: result.enabled,
        firstPeriod: result.firstPeriod,
        periodMinutes: result.periodMinutes,
      );
      await _syncClassReminder();
      // 保存期间页面可能已关闭，此时不再提示。
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            !result.enabled
                ? '已关闭上课提醒'
                : (granted
                    ? '已保存上课提醒：第1节 ${result.firstPeriod.hour.toString().padLeft(2, '0')}:${result.firstPeriod.minute.toString().padLeft(2, '0')} 起，每节 ${result.periodMinutes} 分钟，课前 10 分钟提醒（未来 60 天）'
                    : '已保存上课提醒，但系统通知权限未开启，提醒可能不送达'),
          ),
        ),
      );
    } catch (error) {
      // 设置保存或通知调度失败时提示原因，课程表不受影响。
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('保存上课提醒失败：$error')),
        );
      }
    }
  }

  /// 临时调课：选日期与当天一门课，临时取消/换节次/换地点，保存课程表后生效。
  Future<void> _editTemporaryAdjustment() async {
    // 保存/导出期间不打开调课弹窗，避免与整表提交交错。
    if (_saving || _exporting) return;
    final DateTime now = DateTime.now();
    final DateTime? picked = await showDatePicker(
      context: context,
      initialDate: now,
      firstDate: DateTime(2000),
      lastDate: DateTime(2100),
    );
    // 用户取消日期选择时不修改任何调课覆盖。
    if (picked == null || !mounted) return;
    final DateTime day = DateTime(picked.year, picked.month, picked.day);
    final List<TodayScheduleEntry> base = baseScheduleEntries(_doc, day);
    // 所选日期没有课（非教学周/无课）时不提供调课入口，提示原因。
    if (base.isEmpty) {
      if (mounted) { // 页面仍挂载时提示原因
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('所选日期没有课，无法临时调课（请检查开学日期与周次范围）')),
        );
      }
      return;
    }
    // 选择当天要调整的原始课程。
    final TodayScheduleEntry? chosen = await showModalBottomSheet<TodayScheduleEntry>(
      context: context,
      builder: (BuildContext sheetContext) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.all(16),
              child: Text('选择要临时调整的课程（${picked.year}-${picked.month.toString().padLeft(2, '0')}-${picked.day.toString().padLeft(2, '0')}）'),
            ),
            const Divider(height: 1),
            // 每门当天原始课程一行，选择后打开调课编辑对话框。
            for (final TodayScheduleEntry entry in base)
              ListTile(
                title: Text('${entry.periodLabel} · ${entry.name}'),
                subtitle: Text(entry.location.isEmpty ? '未填地点' : '地点：${entry.location}'),
                onTap: () => Navigator.of(sheetContext).pop(entry),
              ),
          ],
        ),
      ),
    );
    // 用户取消选择时不修改任何调课覆盖。
    if (chosen == null || !mounted) return;
    final String key =
        '${day.year.toString().padLeft(4, '0')}-${day.month.toString().padLeft(2, '0')}-${day.day.toString().padLeft(2, '0')}';
    final List<ScheduleOverride> existingList =
        _doc.scheduleOverrides[key] ?? const <ScheduleOverride>[];
    ScheduleOverride? existing;
    // 查找同一天同一门原课程的已有覆盖，用于预填与清除。
    for (final ScheduleOverride item in existingList) {
      if (item.originalRow == chosen.row && item.courseName == chosen.name) existing = item; // 匹配原节次与原课程名的覆盖
    }
    final _ScheduleOverrideDraft? draft = await showDialog<_ScheduleOverrideDraft>(
      context: context,
      builder: (_) => _ScheduleOverrideDialog(
        dateKey: key,
        entry: chosen,
        rowCount: _doc.rowCount,
        existing: existing,
      ),
    );
    // 用户取消调课对话框时不修改当前草稿。
    if (draft == null || !mounted) return;
    final Map<String, List<ScheduleOverride>> next =
        Map<String, List<ScheduleOverride>>.of(_doc.scheduleOverrides);
    final List<ScheduleOverride> list = List<ScheduleOverride>.of(existingList);
    // 先移除同一门课的旧覆盖，再按本次选择决定写入新覆盖或仅清除。
    list.removeWhere(
      (ScheduleOverride item) => item.originalRow == chosen.row && item.courseName == chosen.name,
    );
    if (!draft.clear) { // 非清除时写入本次调课覆盖
      list.add(
        ScheduleOverride(
          originalRow: chosen.row,
          courseName: chosen.name,
          newRow: draft.cancelled ? null : draft.newRow,
          newLocation: draft.cancelled ? null : draft.newLocation,
          cancelled: draft.cancelled,
          note: draft.note,
        ),
      );
    }
    // 该日期没有覆盖时移除键，避免存档写空列表。
    if (list.isEmpty) {
      next.remove(key);
    } else { // 还有调课覆盖时写回该日期
      next[key] = List<ScheduleOverride>.unmodifiable(list);
    }
    setState(() => _doc = _doc.copyWith(scheduleOverrides: next)); // 更新草稿并标记未保存
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          draft.clear
              ? '已清除这门课的临时调课；保存课程表后同步'
              : '已设置临时调课；保存课程表后同步首页/日历',
        ),
      ),
    );
  }

  /// 修改课程表名称；取消则不改。
  Future<void> _rename() async {
    final String? name = await askSheetName(context, initial: _doc.name);
    if (name == null || !mounted) return;
    setState(() => _doc = _doc.copyWith(name: name));
  }

  // 切周：只在 1..weekCount 之间移动，超出就不再变化。
  void _shiftWeek(int delta) {
    final int next = (_doc.currentWeek + delta)
        .clamp(1, _doc.weekCount)
        .toInt();
    // 到达首尾周时保持原视图，不产生重复刷新或越界周次。
    if (next == _doc.currentWeek) return;
    // 这里只改变浏览周次，脏状态比较会排除此字段。
    setState(() => _doc = _doc.copyWith(currentWeek: next));
  }

  // 写回某格的课程列表；格子底色跟随第一门课，删空则恢复无底色。
  void _setCourses(int row, int col, List<ScheduleCourse> courses) {
    final TableCellData cell = _doc.cellAt(row, col);
    final TableColor color = courses.isEmpty
        ? TableColor.none
        : courses.first.color;
    // 创建新格子而非原地改课程列表，保证已保存快照仍可准确比较。
    setState(
      () => _doc = _doc.withCell(
        row,
        col,
        cell.copyWith(
          courses: List<ScheduleCourse>.unmodifiable(courses),
          color: color,
        ),
      ),
    );
  }

  // 只改本格的对齐或字号；传 null 的字段保持不变。
  void _setCellFormat(
    int row,
    int col, {
    TableAlign? align,
    TableVAlign? vAlign,
    int? fontSize,
  }) {
    final TableCellData cell = _doc.cellAt(row, col);
    setState(
      () => _doc = _doc.withCell(
        row,
        col,
        cell.copyWith(align: align, vAlign: vAlign, fontSize: fontSize),
      ),
    );
  }

  // 周数设置：只改总周数，并保证当前周不越界。
  Future<void> _editWeekCount() async {
    final TextEditingController controller = TextEditingController(
      text: '${_doc.weekCount}',
    );
    try {
      final int? result = await showDialog<int>(
        context: context,
        builder: (BuildContext dialogContext) => AlertDialog(
          title: const Text('总周数'),
          content: TextField(
            controller: controller,
            autofocus: true,
            keyboardType: TextInputType.number,
            inputFormatters: <TextInputFormatter>[
              FilteringTextInputFormatter.digitsOnly,
            ],
            decoration: const InputDecoration(
              labelText: '一学期多少个教学周',
              helperText: '例如 20',
              border: OutlineInputBorder(),
              isDense: true,
            ),
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () =>
                  Navigator.of(dialogContext)
                      .pop(int.tryParse(controller.text.trim())),
              child: const Text('确定'),
            ),
          ],
        ),
      );
      if (result == null || !mounted) return;
      // 总周数限制在 1~30：太小没意义，太大滚动找周次会很累。
      // 当前周若超过新上限就跟着夹到上限，避免停在一个不存在的周次上。
      final int weeks = result.clamp(1, 30).toInt();
      setState(
        () => _doc = _doc.copyWith(
          weekCount: weeks,
          currentWeek: _doc.currentWeek > weeks ? weeks : _doc.currentWeek,
        ),
      );
    } finally {
      // 弹窗关闭后释放临时控制器，无论成功还是取消都要执行。
      controller.dispose();
    }
  }

  /// 课程表布局：顶栏（周次、开学日期、保存）+ 星期表头 + 课表网格。
  ///
  /// 周次只在 1..weekCount 之间移动，表头逐天带日期，
  /// 单双周过滤在渲染前就完成，不会把不该上的课显示出来。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme colors = theme.colorScheme;
    // 两种表共用独立恢复保护，课表快照始终包含全部周次而非当前显示周。
    return TableDraftGuard(
      document: _doc,
      savedContent: _savedContent,
      onRestore: (document) {
        // 只装入草稿，课程和日期仍须按右上角保存才成为正式内容。
        setState(() => _doc = document);
      },
      busy: _saving || _exporting,
      message: '课程、开学日期、名称或排版尚未保存。放弃只影响本次修改，已保存的课程表保持不变。',
      child: AbsorbPointer(
        absorbing: _exporting,
        child: Scaffold(
          appBar: AppBar(
            title: Text(_doc.name),
            actions: <Widget>[
              // 图片按当前浏览周过滤，未保存编辑也仅作为此次导出快照。
              IconButton(
                tooltip: '导出当前周图片',
                onPressed: _saving || _exporting ? null : _exportImage,
                icon: const Icon(Icons.image_outlined),
              ),
              // 上课提醒设置：只写提醒偏好并排本地通知，不改课程内容。
              IconButton(
                tooltip: '上课提醒',
                onPressed: _saving ? null : _editClassReminder,
                icon: const Icon(Icons.alarm_add_outlined),
              ),
              // 临时调课：按日期调整一次课程，保存后首页/日历当天课程同步生效。
              IconButton(
                tooltip: '临时调课',
                onPressed: _saving || _exporting ? null : _editTemporaryAdjustment,
                icon: const Icon(Icons.edit_calendar_outlined),
              ),
              IconButton(
                tooltip: '重命名',
                onPressed: _rename,
                icon: const Icon(Icons.drive_file_rename_outline),
              ),
              IconButton(
                tooltip: _saving ? '正在保存' : '保存',
                onPressed: _saving ? null : _save,
                icon: _saving
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.save_outlined),
              ),
            ],
          ),
          body: SafeArea(
            child: Column(
              children: <Widget>[
                _weekBar(theme),
                // 明确提醒当前存在内容修改，翻周本身不会产生此提示。
                if (tableContentKey(_doc) != _savedContent)
                  const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                    child: Text('有未保存的修改 · 点右上角保存。'),
                  ),
                Expanded(child: _grid(theme, colors)),
                _toolbar(theme),
              ],
            ),
          ),
        ),
      ),
    );
  }

  // 周选择条：左翻、本周日期范围、右翻，右侧是开学日期入口。
  Widget _weekBar(ThemeData theme) {
    final DateTime? start = _doc.weekStartDate(_doc.currentWeek);
    final DateTime? end = _doc.weekEndDate(_doc.currentWeek);
    // 没设开学日期时显示占位文案，而不是算出 1970 年那种假日期。
    final String range = start == null || end == null
        ? '未设置开学日期'
        : '${_shortDate(start)} ~ ${_shortDate(end)}';
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 6, 8, 6),
      child: Row(
        children: <Widget>[
          IconButton(
            tooltip: '上一周',
            // 已经在第一周就禁用，避免翻到第 0 周。
            onPressed: _doc.currentWeek > 1 ? () => _shiftWeek(-1) : null,
            icon: const Icon(Icons.chevron_left),
          ),
          Expanded(
            child: Text(
              range,
              textAlign: TextAlign.center,
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          IconButton(
            tooltip: '下一周',
            // 已经是最后一周就禁用，周次不会超过总周数。
            onPressed: _doc.currentWeek < _doc.weekCount
                ? () => _shiftWeek(1)
                : null,
            icon: const Icon(Icons.chevron_right),
          ),
          IconButton(
            tooltip: '设置开学第一周的日期',
            onPressed: _pickTermStart,
            icon: const Icon(Icons.event_outlined),
          ),
        ],
      ),
    );
  }

  // 课表网格：最左是节次标签，右侧七列是周一到周日；横向与纵向都要能滚。
  Widget _grid(ThemeData theme, ColorScheme colors) {
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
        child: Column(
          children: <Widget>[
            // 表头：左上角留空对齐节次列。
            Row(
              children: <Widget>[
                const SizedBox(width: 52),
                for (
                  int index = 0;
                  index < TableDoc.weekdayLabels.length;
                  index++
                )
                  _headCell(
                    TableDoc.weekdayLabels[index],
                    // 表头日期 = 本周周一 + 偏移天数；周一固定为第一列。
                    _doc
                        .weekStartDate(_doc.currentWeek)
                        ?.add(Duration(days: index)),
                    theme,
                  ),
              ],
            ),
            for (int row = 0; row < _doc.rowCount; row++)
              Row(
                children: <Widget>[
                  SizedBox(
                    width: 52,
                    height: 76,
                    child: Center(
                      child: Text(
                        '第${row + 1}节',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ),
                  for (int col = 0; col < _doc.colCount; col++)
                    // 每格按自己的数据渲染（可能有多门课、可能有底色）。
                    _scheduleCell(row, col, theme, colors),
                ],
              ),
          ],
        ),
      ),
    );
  }

  // 表头两行：星期几 + 该列的具体日期，日期随顶栏翻周一起变。
  Widget _headCell(String label, DateTime? date, ThemeData theme) => Container(
    width: 96,
    height: 40,
    alignment: Alignment.center,
    child: Column(
      mainAxisAlignment: MainAxisAlignment.center,
      children: <Widget>[
        Text(
          label,
          style: theme.textTheme.bodySmall?.copyWith(
            fontWeight: FontWeight.w600,
          ),
        ),
        Text(
          date == null ? '--' : _shortDate(date),
          style: theme.textTheme.bodySmall?.copyWith(
            fontSize: 10,
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
      ],
    ),
  );

  /// 只渲染当前浏览周的课程，完整课程仍留在草稿中，切周不会删除其他周的内容。
  Widget _scheduleCell(int row, int col, ThemeData theme, ColorScheme colors) {
    // 对齐与字号来自格子本身，和课程内容一起保存。
    final TableCellData cell = _doc.cellAt(row, col);
    final List<ScheduleCourse> courses = cell.coursesInWeek(_doc.currentWeek);
    final TableColor color = courses.isEmpty
        ? TableColor.none
        : courses.first.color;
    final ({Color background, Color foreground})? tint =
        color == TableColor.none
        ? null
        : tableColorOf(color, colors.brightness);
    final ScheduleCourse? first = courses.isEmpty ? null : courses.first;
    // 列交叉轴对齐跟随所选对齐方式，文字才会真的靠左/居中/靠右。
    final CrossAxisAlignment cross = switch (cell.align) {
      TableAlign.start => CrossAxisAlignment.start,
      TableAlign.center => CrossAxisAlignment.center,
      TableAlign.end => CrossAxisAlignment.end,
    };
    final TextAlign textAlign = switch (cell.align) {
      TableAlign.start => TextAlign.left,
      TableAlign.center => TextAlign.center,
      TableAlign.end => TextAlign.right,
    };
    // 大字号时只留一行，避免课名被格子高度截断。
    final int nameLines = cell.fontSize > 18 ? 1 : 2;
    return InkWell(
      onTap: () => _openCell(row, col),
      child: Container(
        width: 96,
        height: 76,
        margin: const EdgeInsets.all(1),
        padding: const EdgeInsets.all(4),
        decoration: BoxDecoration(
          color: tint?.background,
          borderRadius: BorderRadius.circular(6),
          border: Border.all(color: colors.outlineVariant),
        ),
        // 有课就显示课名和地点；同格多门课时补一个数量角标。
        child: first == null
            ? const SizedBox.shrink()
            // 纵向对齐用 Align 包住内容块：课名少时也能贴在顶部或底部。
            : Align(
                alignment: Alignment(0, _vFactor(cell.vAlign)),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: cross,
                  children: <Widget>[
                    // 第一门课的名称：字号跟格子走，超出按行数省略。
                    Text(
                      first.name,
                      maxLines: nameLines,
                      overflow: TextOverflow.ellipsis,
                      textAlign: textAlign,
                      style: TextStyle(
                        fontSize: cell.fontSize.toDouble(),
                        height: 1.15,
                        fontWeight: FontWeight.w600,
                        color: tint?.foreground,
                      ),
                    ),
                    if (first.location.isNotEmpty)
                      // 地点用比名称小一号的字，颜色也更淡，作为次要信息。
                      Text(
                        first.location,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textAlign: textAlign,
                        style: TextStyle(
                          fontSize: (cell.fontSize - 1.5)
                              .clamp(8, 30)
                              .toDouble(),
                          color: (tint?.foreground ?? colors.onSurfaceVariant)
                              .withValues(alpha: 0.8),
                        ),
                      ),
                    if (courses.length > 1)
                      // 同格有多门课时只显示「+N 门」，避免格子被撑爆。
                      Text(
                        '+${courses.length - 1} 门',
                        textAlign: textAlign,
                        style: TextStyle(
                          fontSize: (cell.fontSize - 2).clamp(8, 30).toDouble(),
                          color: tint?.foreground ?? colors.onSurfaceVariant,
                        ),
                      ),
                  ],
                ),
              ),
      ),
    );
  }

  // 纵向对齐换算成 -1/0/1 的 Alignment 系数。
  double _vFactor(TableVAlign vAlign) => switch (vAlign) {
    TableVAlign.top => -1,
    TableVAlign.middle => 0,
    TableVAlign.bottom => 1,
  };

  // 底部工具条：节次增减与周数设置。
  Widget _toolbar(ThemeData theme) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        border: Border(
          top: BorderSide(color: theme.colorScheme.outlineVariant),
        ),
      ),
      child: Wrap(
        spacing: 8,
        runSpacing: 8,
        children: <Widget>[
          // 追加空节次只改草稿，保存之前不影响数据库里的课程表。
          OutlinedButton.icon(
            onPressed: () =>
                setState(() => _doc = _doc.resized(rows: _doc.rowCount + 1)),
            icon: const Icon(Icons.add, size: 18),
            label: const Text('加一节'),
          ),
          // 至少保留一节；有课程或排版的末行需要确认后才移除。
          OutlinedButton.icon(
            onPressed: _doc.rowCount <= 1 ? null : _removeLastPeriod,
            icon: const Icon(Icons.remove, size: 18),
            label: const Text('减一节'),
          ),
          // 总周数仍由原编辑流程校验，入口受整页保存锁保护。
          OutlinedButton.icon(
            onPressed: _editWeekCount,
            icon: const Icon(Icons.date_range_outlined, size: 18),
            label: const Text('总周数'),
          ),
        ],
      ),
    );
  }

  /// 减少节次前说明会移除的课程和排版，不直接截断有内容的末行。
  Future<void> _removeLastPeriod() async {
    // 提交中和仅剩一节时不改变结构，保持有效课表尺寸。
    if (_saving || _doc.rowCount <= 1) return;
    final int rows = _doc.rowCount - 1;
    final bool confirmed = await confirmTableResize(
      context,
      _doc,
      rows: rows,
      cols: _doc.colCount,
    );
    // 只有明确确认才替换本地矩阵；取消和离页都保留课程。
    if (!mounted || !confirmed || _saving) return;
    // 缩减仍只影响草稿，数据库内容要等用户显式保存。
    setState(() => _doc = _doc.resized(rows: rows));
  }

  // #region 单格课程管理
  // 点开某格：列出该格全部课程（不按周过滤，便于编辑其它周次的课），可增删改。
  Future<void> _openCell(int row, int col) async {
    // 底部弹层用 StatefulBuilder：增删改课程后只刷新弹层内容，
    // 不必重建整个课表页。父页的 _doc 仍由各个 setState 同步更新。
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (BuildContext sheetContext) => StatefulBuilder(
        builder: (BuildContext context, StateSetter setSheetState) {
          final TableCellData cellData = _doc.cellAt(row, col);
          final List<ScheduleCourse> courses = cellData.courses;
          return SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  // 弹层标题：第几节 · 星期几，让用户确认自己点的是哪一格。
                  Row(
                    children: <Widget>[
                      Expanded(
                        child: Text(
                          '第 ${row + 1} 节 · ${TableDoc.weekdayLabels[col]}',
                          style: Theme.of(context).textTheme.titleMedium,
                        ),
                      ),
                      IconButton(
                        tooltip: '关闭',
                        onPressed: () => Navigator.of(sheetContext).pop(),
                        icon: const Icon(Icons.close),
                      ),
                    ],
                  ),
                  // 本格格式：对齐与字号跟格子走，同一节的不同课也能各排各的。
                  Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: <Widget>[
                      // 水平对齐：左 / 中 / 右，写成单选段控件，点一下立即生效。
                      SegmentedButton<TableAlign>(
                        segments: <ButtonSegment<TableAlign>>[
                          for (final TableAlign value in TableAlign.values)
                            ButtonSegment<TableAlign>(
                              value: value,
                              label: Text(value.label),
                            ),
                        ],
                        selected: <TableAlign>{cellData.align},
                        onSelectionChanged: (Set<TableAlign> selection) {
                          _setCellFormat(row, col, align: selection.first);
                          setSheetState(() {});
                        },
                      ),
                      SegmentedButton<TableVAlign>(
                        segments: <ButtonSegment<TableVAlign>>[
                          for (final TableVAlign value in TableVAlign.values)
                            ButtonSegment<TableVAlign>(
                              value: value,
                              label: Text(value.label),
                            ),
                        ],
                        selected: <TableVAlign>{cellData.vAlign},
                        onSelectionChanged: (Set<TableVAlign> selection) {
                          _setCellFormat(row, col, vAlign: selection.first);
                          setSheetState(() {});
                        },
                      ),
                      // 字号：减号/加号两个按钮，到达上下限时自动禁用。
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          IconButton(
                            tooltip: '减小字号',
                            onPressed:
                                cellData.fontSize > TableCellData.minFontSize
                                ? () {
                                    _setCellFormat(
                                      row,
                                      col,
                                      fontSize: cellData.fontSize - 1,
                                    );
                                    setSheetState(() {});
                                  }
                                : null,
                            icon: const Icon(Icons.remove_circle_outline),
                          ),
                          Text('${cellData.fontSize}'),
                          IconButton(
                            tooltip: '增大字号',
                            onPressed:
                                cellData.fontSize < TableCellData.maxFontSize
                                ? () {
                                    _setCellFormat(
                                      row,
                                      col,
                                      fontSize: cellData.fontSize + 1,
                                    );
                                    setSheetState(() {});
                                  }
                                : null,
                            icon: const Icon(Icons.add_circle_outline),
                          ),
                        ],
                      ),
                    ],
                  ),
                  if (courses.isEmpty)
                    // 空态说明：告诉用户这一格还能加课，而不是以为不能点。
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: 12),
                      child: Text('这一格还没有课程。'),
                    ),
                  for (int index = 0; index < courses.length; index++)
                    // 每门课一行：色点 + 名称 + 周次/地点 + 编辑/删除两个图标。
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: tableColorDot(
                        context,
                        color: courses[index].color,
                        selected: true,
                      ),
                      title: Text(
                        courses[index].name.isEmpty
                            ? '未命名课程'
                            : courses[index].name,
                      ),
                      subtitle: Text(
                        '${courses[index].weekSummary}'
                        '${courses[index].location.isEmpty ? '' : ' · ${courses[index].location}'}',
                      ),
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          // 编辑：打开课程表单，用返回值替换这一项。
                          IconButton(
                            tooltip: '编辑',
                            onPressed: () async {
                              final ScheduleCourse? edited = await _editCourse(
                                context,
                                initial: courses[index],
                              );
                              if (edited == null || !mounted) return;
                              final List<ScheduleCourse> next =
                                  <ScheduleCourse>[...courses];
                              next[index] = edited;
                              _setCourses(row, col, next);
                              setSheetState(() {});
                            },
                            icon: const Icon(Icons.edit_outlined),
                          ),
                          // 删除：只从这一格移除这一门课，不动同格其它课。
                          IconButton(
                            tooltip: '删除',
                            onPressed: () {
                              final List<ScheduleCourse> next =
                                  <ScheduleCourse>[...courses]..removeAt(index);
                              _setCourses(row, col, next);
                              setSheetState(() {});
                            },
                            icon: const Icon(Icons.delete_outline),
                          ),
                        ],
                      ),
                    ),
                  const SizedBox(height: 8),
                  // 添加课程：表单返回新课程后追加到本格列表末尾。
                  FilledButton.icon(
                    onPressed: () async {
                      final ScheduleCourse? added = await _editCourse(context);
                      if (added == null || !mounted) return;
                      _setCourses(row, col, <ScheduleCourse>[
                        ...courses,
                        added,
                      ]);
                      setSheetState(() {});
                    },
                    icon: const Icon(Icons.add),
                    label: const Text('添加课程'),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  // 课程编辑对话框：名称、地点、起止周、单双周与颜色；名称为空视为取消。
  Future<ScheduleCourse?> _editCourse(
    BuildContext context, {
    ScheduleCourse? initial,
  }) async {
    final TextEditingController name = TextEditingController(
      text: initial?.name ?? '',
    );
    final TextEditingController location = TextEditingController(
      text: initial?.location ?? '',
    );
    final TextEditingController startWeek = TextEditingController(
      text: '${initial?.startWeek ?? 1}',
    );
    final TextEditingController endWeek = TextEditingController(
      text: '${initial?.endWeek ?? _doc.weekCount}',
    );
    WeekParity parity = initial?.parity ?? WeekParity.all;
    TableColor color = initial?.color ?? TableColor.none;
    try {
      final ScheduleCourse? result = await showDialog<ScheduleCourse>(
        context: context,
        builder: (BuildContext dialogContext) => StatefulBuilder(
          builder: (BuildContext context, StateSetter setState) => AlertDialog(
            title: Text(initial == null ? '添加课程' : '编辑课程'),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  // 课程名称：必填项，超过 40 字截断（计数器会提示）。
                  TextField(
                    controller: name,
                    autofocus: true,
                    maxLength: 40,
                    decoration: const InputDecoration(
                      labelText: '课程名称',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 8),
                  // 上课地点：可选项，留空时格子里只显示课名。
                  TextField(
                    controller: location,
                    maxLength: 40,
                    decoration: const InputDecoration(
                      labelText: '上课地点（可选）',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 8),
                  // 起止周并排一行：两个字段关联紧密，并排比上下排列更省高度。
                  Row(
                    children: <Widget>[
                      Expanded(
                        child: TextField(
                          controller: startWeek,
                          keyboardType: TextInputType.number,
                          // 只允许数字：周次不是自由文本。
                          inputFormatters: <TextInputFormatter>[
                            FilteringTextInputFormatter.digitsOnly,
                          ],
                          decoration: const InputDecoration(
                            labelText: '起始周',
                            border: OutlineInputBorder(),
                            isDense: true,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: TextField(
                          controller: endWeek,
                          keyboardType: TextInputType.number,
                          inputFormatters: <TextInputFormatter>[
                            FilteringTextInputFormatter.digitsOnly,
                          ],
                          decoration: const InputDecoration(
                            labelText: '结束周',
                            border: OutlineInputBorder(),
                            isDense: true,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  // 单双周过滤：每周 / 单周 / 双周。
                  SegmentedButton<WeekParity>(
                    segments: <ButtonSegment<WeekParity>>[
                      for (final WeekParity value in WeekParity.values)
                        ButtonSegment<WeekParity>(
                          value: value,
                          label: Text(value.label),
                        ),
                    ],
                    selected: <WeekParity>{parity},
                    onSelectionChanged: (Set<WeekParity> selection) =>
                        setState(() => parity = selection.first),
                  ),
                  const SizedBox(height: 12),
                  const Text('底色'),
                  const SizedBox(height: 8),
                  // 底色：一排可点圆点，选中态由 tableColorDot 自己画勾。
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: <Widget>[
                      for (final TableColor value in TableColor.values)
                        InkWell(
                          borderRadius: BorderRadius.circular(14),
                          onTap: () => setState(() => color = value),
                          child: Tooltip(
                            message: value.label,
                            child: tableColorDot(
                              context,
                              color: value,
                              selected: value == color,
                            ),
                          ),
                        ),
                    ],
                  ),
                ],
              ),
            ),
            actions: <Widget>[
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(),
                child: const Text('取消'),
              ),
              FilledButton(
                // 确认时把文本转成数字，并各自夹到 1~60 的合法范围：
                // 用户手输的起始周可能超出总周数，夹紧比报错更省事。
                onPressed: () {
                  final int start = int.tryParse(startWeek.text.trim()) ?? 1;
                  final int rawEnd =
                      int.tryParse(endWeek.text.trim()) ?? _doc.weekCount;
                  Navigator.of(dialogContext).pop(
                    ScheduleCourse(
                      name: name.text.trim(),
                      location: location.text.trim(),
                      startWeek: start.clamp(1, 60).toInt(),
                      endWeek: rawEnd.clamp(1, 60).toInt(),
                      parity: parity,
                      color: color,
                    ),
                  );
                },
                child: const Text('确定'),
              ),
            ],
          ),
        ),
      );
      if (result == null) return null;
      // 名称为空没有意义，按取消处理，避免格子里出现无法辨认的空课。
      if (result.name.isEmpty) return null;
      // 结束周早于起始周时纠正，保证周次摘要与过滤都成立。
      if (result.endWeek < result.startWeek) {
        return result.copyWith(endWeek: result.startWeek);
      }
      return result;
    } finally {
      name.dispose();
      location.dispose();
      startWeek.dispose();
      endWeek.dispose();
    }
  }
  // #endregion
}
// #endregion

// #region 临时调课编辑弹窗
/// 临时调课对话框结果：清除覆盖、取消本次课、新节次、新地点与备注。
class _ScheduleOverrideDraft {
  /// 构造：clear 为 true 表示删除该课程的临时调课覆盖。
  const _ScheduleOverrideDraft({
    this.clear = false,
    this.cancelled = false,
    this.newRow,
    this.newLocation,
    this.note = '',
  });

  /// 是否清除覆盖并恢复原课程。
  final bool clear;

  /// 是否取消本次课。
  final bool cancelled;

  /// 调整后的节次行下标（0 基）。
  final int? newRow;

  /// 调整后的地点；null 表示保持原地点。
  final String? newLocation;

  /// 调课备注。
  final String note;
}

/// 临时调课编辑弹窗：取消本次课、换节次、换地点与备注。
class _ScheduleOverrideDialog extends StatefulWidget {
  /// 构造：传入日期、原课程、节次总数与已有覆盖（如有）。
  const _ScheduleOverrideDialog({
    required this.dateKey,
    required this.entry,
    required this.rowCount,
    this.existing,
  });

  /// 调课日期 yyyy-MM-dd。
  final String dateKey;

  /// 当天要调整的原始课程。
  final TodayScheduleEntry entry;

  /// 课程表节次总数，决定新节次下拉范围。
  final int rowCount;

  /// 已有覆盖（用于预填与提供清除入口）；null 表示首次设置。
  final ScheduleOverride? existing;

  /// 创建弹窗状态。
  @override
  State<_ScheduleOverrideDialog> createState() => _ScheduleOverrideDialogState();
}

/// 临时调课弹窗的状态：取消开关、新节次、新地点与备注输入。
class _ScheduleOverrideDialogState extends State<_ScheduleOverrideDialog> {
  late bool _cancelled = widget.existing?.cancelled ?? false;
  late int _newRow = (widget.existing?.newRow ?? widget.entry.row)
      .clamp(0, widget.rowCount - 1)
      .toInt();
  late final TextEditingController _location = TextEditingController(
    text: widget.existing?.newLocation ?? '',
  );
  late final TextEditingController _note = TextEditingController(
    text: widget.existing?.note ?? '',
  );

  /// 释放两个输入控制器；它们由本 State 创建，关闭弹窗时必须释放。
  @override
  void dispose() {
    _location.dispose();
    _note.dispose();
    super.dispose();
  }

  /// 保存调课草稿并返回；新地点留空表示保持原地点。
  void _save() {
    final String location = _location.text.trim();
    Navigator.of(context).pop(
      _ScheduleOverrideDraft(
        cancelled: _cancelled,
        newRow: _cancelled ? null : _newRow,
        newLocation: _cancelled || location.isEmpty ? null : location,
        note: _note.text.trim(),
      ),
    );
  }

  /// 弹窗布局：原课程信息 + 取消开关 + 新节次/新地点 + 备注 + 清除/保存。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return AlertDialog(
      title: const Text('临时调课'),
      content: SizedBox(
        width: 400,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Text('${widget.dateKey} · ${widget.entry.periodLabel} ${widget.entry.name}'),
              Text(
                widget.entry.location.isEmpty ? '原地点：未填' : '原地点：${widget.entry.location}',
                style: theme.textTheme.bodySmall,
              ),
              const SizedBox(height: 8),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('取消本次课'),
                subtitle: const Text('仅取消所选日期的这一门课，不改课程表原周次设置'),
                value: _cancelled,
                onChanged: (bool value) => setState(() => _cancelled = value), // 切换取消开关只改本次草稿
              ),
              // 未取消时可调整到其他节次与地点；取消时无需填写。
              if (!_cancelled) ...<Widget>[
                DropdownButtonFormField<int>(
                  initialValue: _newRow,
                  decoration: const InputDecoration(labelText: '调整到节次', border: OutlineInputBorder()),
                  items: <DropdownMenuItem<int>>[
                    // 每节次一个选项（显示 1 开始的节号）。
                    for (int row = 0; row < widget.rowCount; row++)
                      DropdownMenuItem<int>(value: row, child: Text('第 ${row + 1} 节')),
                  ],
                  onChanged: (int? value) {
                    // 下拉框清空回调传入 null 时保持原节次。
                    if (value != null) setState(() => _newRow = value);
                  },
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: _location,
                  maxLength: 40,
                  decoration: InputDecoration(
                    labelText: '新地点（留空保持原地点）',
                    hintText: widget.entry.location.isEmpty ? '例如：302 教室' : widget.entry.location,
                    border: const OutlineInputBorder(),
                  ),
                ),
              ],
              TextField(
                controller: _note,
                maxLength: 100,
                decoration: const InputDecoration(labelText: '调课备注（可选）', border: OutlineInputBorder()),
              ),
              Text(
                '临时调课只在所选日期生效，不改原课程表的周次/单双周设置；保存课程表后首页与日历当天课程会同步显示。',
                style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
              ),
            ],
          ),
        ),
      ),
      actions: <Widget>[
        // 已有覆盖时提供清除入口，恢复按原课程表显示。
        if (widget.existing != null)
          TextButton(
            onPressed: () => Navigator.of(context).pop(const _ScheduleOverrideDraft(clear: true)),
            child: const Text('清除调课'),
          ),
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('取消')),
        FilledButton(onPressed: _save, child: const Text('保存调课')),
      ],
    );
  }
}
// #endregion
