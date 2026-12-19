// 职责：记忆中的倒数日/纪念日管理；入口DayMemoriesPage，日期规则由纯domain提供。
// 取舍：显式保存和确认删除，不添加通知；返回前台和跨天刷新显示，不生成任何打卡记录。
import 'dart:async';

import 'package:flutter/material.dart';

import '../lunar/lunar_domain.dart';
import 'checkin_domain.dart';
import 'day_memory_domain.dart';
import 'day_memory_repository.dart';

/// 记忆页和日历共用同一表单，日历所选日只作为草稿初值，不另建写入实现。
Future<void> showDayMemoryEditor(
  BuildContext context, {
  DayMemory? item,
  DateTime? initialDate,
}) => showDialog<void>(
  context: context,
  barrierDismissible: false,
  builder: (_) => _DayMemoryEditor(item: item, initialDate: initialDate),
);

/// 日期事件的唯一管理入口，时间日历通过跳转到此处编辑。
class DayMemoriesPage extends StatefulWidget {
  /// 可定位日历中所点的事件，其余事件仍可查看，不另建副本。
  const DayMemoriesPage({super.key, this.focusId});
  final int? focusId;

  /// 管理锁和日期刷新绑定到本路由，离页即释放。
  @override
  State<DayMemoriesPage> createState() => _DayMemoriesPageState();
}

class _DayMemoriesPageState extends State<DayMemoriesPage>
    with WidgetsBindingObserver {
  List<DayMemory> _items = [];
  bool _busy = false;
  String? _error;
  Timer? _tick;

  /// 读取现有事件并只在前台检查日期，不为日期卡片启动后台引擎。
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_load());
    _tick = Timer.periodic(const Duration(minutes: 1), (_) {
      // 仅当前可见页面刷新倒数，后台不绘制也不写数据库。
      if (mounted &&
          ModalRoute.of(context)?.isCurrent == true &&
          WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed)
        // 到前台可见时重算天数，计时回调不写业务数据。
        setState(() {});
    });
  }

  /// 回到前台立即重算天数，避免隔夜停留显示昨天的倒数。
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 无编辑任务时才重读，不能用生命周期回调打断正在确认的保存。
    if (state == AppLifecycleState.resumed && !_busy) unawaited(_load());
  }

  /// 离页摘掉监听与计时器，不残留隐藏刷新。
  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _tick?.cancel();
    super.dispose();
  }

  /// 错误留在列表上可重试，不能把读库失败当作没有事件。
  Future<void> _load() async {
    // 读取与用户操作共用锁，避免旧快照盖住刚完成的编辑。
    if (_busy) return;
    // 从读取开始锁住列表，下一帧按钮与导航同时禁用。
    setState(() => _busy = true);
    try {
      final items = await DayMemoryRepository.list();
      // 定位事件仅排到首项，不修改持久顺序或删除其他事件。
      if (widget.focusId != null)
        items.sort(
          (a, b) => a.id == widget.focusId
              ? -1
              : b.id == widget.focusId
              ? 1
              : b.id.compareTo(a.id),
        );
      // 只向仍挂载页面发布结果，避免后台完成访问已释放状态。
      if (mounted)
        // 数据和错误同批切换，避免新卡片仍带旧失败说明。
        setState(() {
          _items = items;
          _error = null;
        });
    } // 读取失败不丢掉旧事件，也不假报用户删空了列表。
    catch (_) {
      // 保留旧卡片同时展示读取失败，用户仍知道数据未被清空。
      if (mounted) setState(() => _error = '纪念日读取失败，请重试');
    } finally {
      // 成功和失败都释放读取锁，允许下次显式重试。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 新建和编辑共享表单，保存失败留在表单里，不丢掉用户输入。
  Future<void> _edit([DayMemory? item]) async {
    // 弹窗开始即互斥，不能连续打开两份定义。
    if (_busy) return;
    // 锁覆盖整个表单路由，外层不因后台刷新替换事件。
    setState(() => _busy = true);
    // 表单自己等待写入结果，取消也会走下方统一解锁。
    try {
      await showDayMemoryEditor(context, item: item);
    } finally {
      // 取消或保存都重读已提交定义，表单没有隐式提交。
      if (mounted) {
        // 编辑窗口已结束，解锁后才允许重读最新定义。
        setState(() => _busy = false);
        await _load();
      }
    }
  }

  /// 删除先展示真实事件名称，确认后仅删除该定义。
  Future<void> _delete(DayMemory item) async {
    // 确认期间互斥，不让旧菜单重复删除。
    if (_busy) return;
    // 删除锁从确认开始，返回也不能打断已确认提交。
    setState(() => _busy = true);
    // 确认与删除共用错误边界，不能先隐藏卡片再写数据库。
    try {
      final yes = await showDialog<bool>(
        context: context,
        builder: (dialog) => AlertDialog(
          title: const Text('删除纪念日？'),
          content: Text(item.name),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialog, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialog, true),
              child: const Text('删除'),
            ),
          ],
        ),
      );
      // 取消不写库，也不影响同一天的任何记录。
      if (yes == true) await DayMemoryRepository.delete(item.id);
    } // 删除失败保留真实定义，提示用户重试而不是重复建事件。
    catch (_) {
      // 删除失败给出明确反馈，不在内存里隐藏原事件。
      if (mounted)
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('删除未完成，请刷新后重试')));
    } finally {
      // 成功或失败都以数据库为准重读，避免旧副本假报结果。
      if (mounted) {
        // 删除流程结束后恢复操作资格，再按真实存储刷新。
        setState(() => _busy = false);
        await _load();
      }
    }
  }

  /// 把日期、重复规则与下次日期拼成一句；农历周年额外显示基准日期的农历文本。
  String _memorySummary(DayMemory item) {
    // 一次性事件只显示基准日期，不虚构下次周年。
    if (!item.annual) return item.date;
    final String repeat = item.lunar
        ? ' · 农历每年重复（${item.lunarLabel ?? "农历"}）'
        : ' · 每年重复';
    final String next = ' · 下次 ${dateKey(item.occurrence(DateTime.now()))}';
    return '${item.date}$repeat$next';
  }

  /// 直接显示名称、基准日期和大字天数，常用动作由图标按钮提供。
  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_busy,
    child: Scaffold(
      appBar: AppBar(
        title: const Text('倒数日 / 纪念日'),
        actions: [
          IconButton(
            tooltip: '刷新',
            onPressed: _busy ? null : _load,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      floatingActionButton: FloatingActionButton(
        onPressed: _busy ? null : _edit,
        tooltip: '新建纪念日',
        child: const Icon(Icons.add),
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 96),
        children: [
          // 忙碌和错误分别展示，不把读取过程显示为空列表。
          if (_busy) const LinearProgressIndicator(),
          // 读取失败明确提供重试，空列表不能掩盖故障。
          if (_error != null)
            TextButton(onPressed: _busy ? null : _load, child: Text(_error!)),
          // 只有成功读取且确实为空，才展示无纪念日状态。
          if (!_busy && _error == null && _items.isEmpty)
            const Padding(padding: EdgeInsets.all(24), child: Text('暂无纪念日')),
          // 每个事件一张独立卡片，管理动作不占据日期或天数文字。
          for (final item in _items)
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            item.name,
                            style: Theme.of(context).textTheme.titleMedium,
                          ),
                        ),
                        IconButton(
                          tooltip: '编辑',
                          onPressed: _busy ? null : () => _edit(item),
                          icon: const Icon(Icons.edit_outlined),
                        ),
                        IconButton(
                          tooltip: '删除',
                          onPressed: _busy ? null : () => _delete(item),
                          icon: const Icon(Icons.delete_outline),
                        ),
                      ],
                    ),
                    Text(
                      item.label(DateTime.now()),
                      style: Theme.of(context).textTheme.headlineSmall,
                    ),
                    Text(
                      _memorySummary(item),
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    ),
  );
}

/// 表单持有未提交输入，只有保存成功才关闭。
class _DayMemoryEditor extends StatefulWidget {
  /// 原定义为空代表新建，不从日历日期推断事件用途。
  const _DayMemoryEditor({this.item, this.initialDate});
  final DayMemory? item;
  final DateTime? initialDate;

  /// 控制器和提交锁仅在此弹窗存活。
  @override
  State<_DayMemoryEditor> createState() => _DayMemoryEditorState();
}

class _DayMemoryEditorState extends State<_DayMemoryEditor> {
  late final TextEditingController _name = TextEditingController(
    text: widget.item?.name ?? '',
  );
  late DateTime _date = widget.item == null
      ? widget.initialDate ?? DateTime.now()
      : parseDateKey(widget.item!.date);
  late bool _annual = widget.item?.annual ?? false;
  late bool _lunar = widget.item?.lunar ?? false;
  bool _saving = false;
  String? _error;

  /// 表单销毁后释放输入资源，不保留姓名或私人事件文本。
  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  /// 日期选择只改变本表单，不创建提醒或提前保存。
  Future<void> _pickDate() async {
    final day = await showDatePicker(
      context: context,
      initialDate: DateTime(_date.year, _date.month, _date.day),
      firstDate: DateTime(1),
      lastDate: DateTime(9999, 12, 31),
    );
    // 取消选择保持原日期，返回后仍需显式保存。
    if (mounted && day != null) setState(() => _date = day);
  }

  /// 提交期间冻结表单，失败保留全部输入供用户修正。
  Future<void> _save() async {
    // 连点不重复新建同一事件。
    if (_saving) return;
    // 从校验与写入开始锁定表单，避免保存另一份迟到快照。
    setState(() => _saving = true);
    // 日期校验和写入在同一提交流程中完成，失败不关闭输入表单。
    try {
      await DayMemoryRepository.save(
        id: widget.item?.id,
        name: _name.text,
        date: dateKey(_date),
        annual: _annual,
        lunar: _lunar,
      );
      // 成功才关闭弹窗，不用空结果伪装提交失败。
      if (mounted) Navigator.pop(context);
    } // 写入失败保留输入，不能把未提交的草稿显示成正式事件。
    catch (error) {
      // 错误与输入留在当前表单，用户可修正后再次提交。
      if (mounted) setState(() => _error = '未保存：$error');
    } finally {
      // 写入失败也释放锁，避免永久禁止修正或取消。
      if (mounted) setState(() => _saving = false);
    }
  }

  /// 简单表单只保留名称、日期和每年重复三个必要设置。
  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_saving,
    child: AlertDialog(
      title: Text(widget.item == null ? '新建纪念日' : '编辑纪念日'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: _name,
              enabled: !_saving,
              maxLength: 100,
              decoration: const InputDecoration(labelText: '名称'),
            ),
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(
                '${dateKey(_date)}${toLunar(_date) != null ? ' · 农历 ${toLunar(_date)!.fullLabel}' : ''}',
              ),
              trailing: const Icon(Icons.calendar_month_outlined),
              onTap: _saving ? null : _pickDate,
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('每年重复'),
              value: _annual,
              onChanged: _saving
                  ? null
                  : (value) {
                      // 重复规则仅改草稿，取消不改变原事件。
                      setState(() => _annual = value);
                    },
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('按农历周年重复'),
              subtitle: const Text('取所选日期的农历月日，每年换算成对应的公历日期'),
              // 只有开启每年重复后农历选项才有意义，未开启时禁用并显示关闭。
              value: _annual && _lunar,
              onChanged: _saving || !_annual
                  ? null
                  : (value) {
                      // 农历规则仅改草稿，取消编辑不会影响已保存事件。
                      setState(() => _lunar = value);
                    },
            ),
            // 校验错误直接显示在当前表单，用户可修正后重试。
            if (_error != null) Text(_error!),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _saving ? null : () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: _saving ? null : _save,
          child: const Text('保存'),
        ),
      ],
    ),
  );
}
