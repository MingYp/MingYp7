// ─────────────────────────────────────────────────────────────
// 职责：查看单个数值目标的逐笔记录，按日期筛选并确认删除误填记录。
// 对外入口：CheckinGoalRecordsPage；调用方传入目标和记录快照，返回后重读汇总。
// 取舍：只纠正所选单条记录，不修改目标或原打卡；删除提交成功才更新本地列表。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import 'checkin_goal_domain.dart';
import 'checkin_domain.dart';
import 'checkin_repository.dart';

// #region 页面与本地快照
/// 独立展示本目标的记录；归档目标也可以查看和删除误填历史。
class CheckinGoalRecordsPage extends StatefulWidget {
  /// 接收只读来源快照，不自行新增记录或改变目标定义。
  const CheckinGoalRecordsPage({
    super.key,
    required this.goal,
    required this.records,
    this.initialDate,
  });

  /// 所属目标用于标题、单位与删除身份校验。
  final NumericGoal goal;

  /// 调用方加载的记录；状态初始化时再次按目标过滤并独立复制。
  final List<NumericRecord> records;

  /// 从周趋势进入时只显示所点日期；为空时显示全部历史。
  final String? initialDate;

  /// 把日期筛选和删除锁留在本路由，不改变父页内存集合。
  @override
  State<CheckinGoalRecordsPage> createState() => _CheckinGoalRecordsPageState();
}

/// 页面持有可删减快照，删除失败时保留当前记录和可重试入口。
class _CheckinGoalRecordsPageState extends State<CheckinGoalRecordsPage> {
  late List<NumericRecord> _records;
  late String _date;
  bool _busy = false;
  String? _error;

  /// 独立复制并稳定排序，调用方集合后续变化不会扩大本页删除范围。
  @override
  void initState() {
    super.initState();
    _date = widget.initialDate ?? '';
    _records =
        widget.records
            .where((NumericRecord record) => record.goalId == widget.goal.id)
            .toList()
          ..sort(_compareRecords);
  }

  /// 日期倒序、同日按记录身份倒序，与仓库顺序一致，便于定位最近误填。
  static int _compareRecords(NumericRecord left, NumericRecord right) {
    final int dateOrder = right.date.compareTo(left.date);
    return dateOrder == 0 ? right.id.compareTo(left.id) : dateOrder;
  }

  /// 只切换当前可见范围，筛选不会写库或改变记录日期。
  void _selectDate(String? value) {
    // 保存或确认期间保持同一筛选范围，避免删除确认和列表指向不同日期。
    if (_busy || value == null) return;
    // 仅切换筛选条件，列表合计在下一帧从原记录重新计算。
    setState(() => _date = value);
  }
  // #endregion

  // #region 确认与单条删除
  /// 从确认到落库结束统一持锁，只移除用户看到并确认的那一笔。
  Future<void> _deleteRecord(NumericRecord record) async {
    // 拒绝连点和快照外身份，确认弹窗等待期间也不能再开另一个删除。
    if (_busy || !_records.any((NumericRecord item) => item.id == record.id)) {
      return;
    }
    // 提交锁也覆盖确认，页面返回不能中断一个已经确认的写入。
    setState(() {
      _busy = true;
      _error = null;
    });
    // 确认与落库共用异常边界，取消也要经过 finally 释放操作锁。
    try {
      final bool? confirmed = await showDialog<bool>(
        context: context,
        builder: (BuildContext dialogContext) => AlertDialog(
          title: const Text('删除这条数值记录？'),
          content: SingleChildScrollView(
            child: Text(
              '${widget.goal.name}\n${record.date} · ${formatNumericAmount(record.amount)}${widget.goal.unit}'
              '\n${record.isMakeup ? '补记' : '普通记录'}'
              '${record.note.isEmpty ? '' : '\n备注：${record.note}'}'
              '\n\n仅删除这一条，删除后不可恢复；当天累计和达标状态会重新计算。',
            ),
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('删除这条'),
            ),
          ],
        ),
      );
      // 取消或离页没有写入，原列表和累计均保持不变。
      if (confirmed != true || !mounted) return;
      await CheckinRepository.deleteGoalRecord(
        record.id,
        goalId: widget.goal.id,
      );
      // 等待期间若宿主销毁，不访问已失效页面；父页下次进入仍从库读取。
      if (!mounted) return;
      // 只删已提交成功的身份，其余同日记录完整保留。
      setState(() {
        _records.removeWhere((NumericRecord item) => item.id == record.id);
      });
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('该条记录已删除，返回后刷新目标累计与周趋势')));
    } catch (error) {
      // 失败不移除快照中的记录，显示错误让用户保留核对线索。
      if (mounted) {
        // 删除失败保持原记录及明确错误，用户可修正或刷新核对实际状态。
        setState(() => _error = '该条记录删除未完成：$error');
      }
    } finally {
      // 取消、失败或成功都释放锁，留在页面时可继续筛选和纠错。
      if (mounted) setState(() => _busy = false);
    }
  }
  // #endregion

  // #region 筛选与列表
  /// 编辑保留单条身份，允许纠正日期、数量、备注和补记标记，不改变其他记录。
  Future<void> _editRecord(NumericRecord record) async {
    // 确认或写入期间不再打开第二份编辑草稿。
    if (_busy) return;
    // 编辑确认期间锁定页面并清旧错误，避免两个弹窗覆盖同一记录。
    setState(() {
      _busy = true;
      _error = null;
    });
    final amount = TextEditingController(
      text: formatNumericAmount(record.amount),
    );
    final note = TextEditingController(text: record.note);
    final date = TextEditingController(text: record.date);
    bool makeup = record.isMakeup;
    String? error;
    // 整个编辑流程统一兜底，取消、校验失败和数据库失败均保留原记录。
    try {
      final bool? save = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => StatefulBuilder(
          builder: (context, update) => AlertDialog(
            title: const Text('修改这条记录'),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  TextField(
                    controller: date,
                    decoration: const InputDecoration(
                      labelText: '归属日期 yyyy-MM-dd',
                    ),
                  ),
                  TextField(
                    controller: amount,
                    keyboardType: const TextInputType.numberWithOptions(
                      decimal: true,
                    ),
                    decoration: InputDecoration(
                      labelText: '数值（${widget.goal.unit}）',
                    ),
                  ),
                  TextField(
                    controller: note,
                    decoration: const InputDecoration(labelText: '备注'),
                  ),
                  SwitchListTile(
                    value: makeup,
                    title: const Text('补记标记'),
                    onChanged: (value) {
                      // 标记只属于编辑草稿，保存前不改变历史累计。
                      update(() => makeup = value);
                    },
                  ),
                  // 校验错误留在弹窗便于直接修正。
                  if (error != null) Text(error!),
                ],
              ),
            ),
            actions: <Widget>[
              TextButton(
                onPressed: () => Navigator.pop(dialogContext, false),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () {
                  // 确认时重新核对日期与数值，禁止未来记录或非法整数进入仓库。
                  try {
                    parseDateKey(date.text.trim());
                    final int? value = parseNumericAmount(amount.text);
                    // 日期不可未来，数值范围和原新增规则一致。
                    if (date.text.trim().compareTo(dateKey(DateTime.now())) >
                            0 ||
                        value == null ||
                        value <= 0 ||
                        value > maxNumericAmount)
                      throw const FormatException('日期不能在未来，数值需为正数且最多3位小数');
                    Navigator.pop(dialogContext, true);
                  } // 输入错误留在弹窗，用户修正后可再次确认。
                  catch (cause) {
                    // 坏输入不关闭弹窗，也不以默认零值覆盖原记录。
                    update(() => error = '$cause');
                  }
                },
                child: const Text('保存修改'),
              ),
            ],
          ),
        ),
      );
      // 取消或离页不写库，保留全部原记录。
      if (save != true || !mounted) return;
      final updated = NumericRecord(
        id: record.id,
        goalId: record.goalId,
        date: date.text.trim(),
        amount: parseNumericAmount(amount.text)!,
        isMakeup: makeup,
        note: note.text.trim(),
      );
      await CheckinRepository.updateGoalRecord(
        id: updated.id,
        goalId: updated.goalId,
        date: updated.date,
        amount: updated.amount,
        isMakeup: updated.isMakeup,
        note: updated.note,
      );
      // 成功才发布新列表和合计，失败不覆盖旧快照。
      if (mounted)
        // 只替换刚提交的身份并重新排序，日期修改后列表顺序仍正确。
        setState(() {
          _records = [
            // 未编辑的记录复用原值，不能整批覆盖成当前输入。
            for (final item in _records) item.id == updated.id ? updated : item,
          ]..sort(_compareRecords);
        });
    } // 更新失败保留列表，并明确提示这次修改未完成。
    catch (cause) {
      // 存储失败留在页内，用户可返回刷新并继续核对。
      if (mounted) setState(() => _error = '记录修改未完成：$cause');
    } finally {
      // 路由退出后释放本次输入，不影响下次编辑。
      WidgetsBinding.instance.addPostFrameCallback((_) {
        amount.dispose();
        note.dispose();
        date.dispose();
      });
      // 任意结果都解锁，避免异常使历史只能永久停留在只读。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 懒构建逐笔卡片；筛选日期即使刚删空也保留，避免突然跳到其他日期。
  @override
  Widget build(BuildContext context) {
    final List<NumericRecord> visible = _records
        .where((NumericRecord record) => _date.isEmpty || record.date == _date)
        .toList(growable: false);
    final Set<String> dateSet = <String>{
      // 从已有记录提取日期，不为没有记录的历史天数生成额外选项。
      for (final NumericRecord record in _records) record.date,
      // 来自趋势的空日期和已删空的日期仍然可选，以准确展示该日空态。
      if (_date.isNotEmpty) _date,
    };
    final List<String> dates = dateSet.toList()..sort((a, b) => b.compareTo(a));
    final int total = visible.fold<int>(
      0,
      (int sum, NumericRecord record) => sum + record.amount,
    );
    return PopScope<void>(
      canPop: !_busy,
      child: Scaffold(
        appBar: AppBar(title: Text('${widget.goal.name} · 记录明细')),
        body: SafeArea(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    DropdownButton<String>(
                      value: _date,
                      isExpanded: true,
                      items: <DropdownMenuItem<String>>[
                        const DropdownMenuItem<String>(
                          value: '',
                          child: Text('全部日期'),
                        ),
                        // 日期来自实际记录或当前筛选，不凭空生成未来记录。
                        for (final String date in dates)
                          DropdownMenuItem<String>(
                            value: date,
                            child: Text(date),
                          ),
                      ],
                      onChanged: _busy ? null : _selectDate,
                    ),
                    Text(
                      '${visible.length} 条记录 · 合计 ${formatNumericAmount(total)}${widget.goal.unit}',
                    ),
                    const Text('删除只影响所选一条；归档目标也可纠正误填记录。'),
                    // 按具体日期才计算当日达标，全部历史累计不冒充一天的进度。
                    if (_date.isNotEmpty)
                      Builder(
                        builder: (_) {
                          final progress = numericPeriodProgress(
                            widget.goal,
                            _date,
                            _records,
                          );
                          // 日期过滤仅改变明细列表，周累计仍读取同一目标整周全部记录。
                          return Text(
                            '${progress.weekly ? '所属自然周累计' : '当日累计'} ${formatNumericAmount(progress.total)} / ${formatNumericAmount(progress.target)}${widget.goal.unit} · ${!widget.goal.startedAt(_date)
                                ? '计划启用前'
                                : progress.rest
                                ? '休息日'
                                : progress.achieved
                                ? '已达标'
                                : '未达标'}',
                          );
                        },
                      ),
                  ],
                ),
              ),
              // 错误保留在页内，避免短暂消息消失后误以为已经删除。
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: Text(
                    _error!,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                ),
              // 保存期间只禁止写入和离页，列表仍能滚动核对记录。
              if (_busy) const LinearProgressIndicator(),
              Expanded(
                child: visible.isEmpty
                    ? const Center(child: Text('当前范围没有数值记录'))
                    : ListView.builder(
                        padding: const EdgeInsets.fromLTRB(12, 0, 12, 24),
                        itemCount: visible.length,
                        itemBuilder: (BuildContext context, int index) =>
                            _buildRecord(visible[index]),
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 同屏展示数值、日期、补记身份与备注，删除前无需依靠列表位置猜测记录。
  Widget _buildRecord(NumericRecord record) => Card(
    key: ValueKey<int>(record.id),
    child: Padding(
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            '${formatNumericAmount(record.amount)}${widget.goal.unit}',
            style: Theme.of(context).textTheme.titleMedium,
          ),
          Text('${record.date} · ${record.isMakeup ? '补记' : '普通记录'}'),
          Text(record.note.isEmpty ? '备注：无' : '备注：${record.note}'),
          TextButton.icon(
            onPressed: _busy ? null : () => _editRecord(record),
            icon: const Icon(Icons.edit_outlined),
            label: const Text('修改这条'),
          ),
          Align(
            alignment: Alignment.centerRight,
            child: TextButton.icon(
              onPressed: _busy ? null : () => _deleteRecord(record),
              icon: const Icon(Icons.delete_outline),
              label: const Text('删除这条'),
            ),
          ),
        ],
      ),
    ),
  );
  // #endregion
}
