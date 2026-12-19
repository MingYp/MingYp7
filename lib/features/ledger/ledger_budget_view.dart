// ─────────────────────────────────────────────────────────────
// 文件职责：按自然月管理总预算及支出分类预算，展示进度、剩余和超支。
// 对外入口：LedgerBudgetView(snapshot, month, onMonthChanged, onChanged,
//           enabled = true)。
// 意图与取舍：预算从完整快照统计，不跟随流水筛选；总预算与分类预算独立。
// 复制上月必须确认完整覆盖，来源完全无预算时拒绝，不自动继承或误清目标。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import '../../theme/app_widgets.dart';

import 'ledger_domain.dart';
import 'ledger_repository.dart';

// #region 预算视图与异步操作协调
/// 预算管理页签；月份由父页面持有，写入后等待同一个父页面刷新快照。
class LedgerBudgetView extends StatefulWidget {
  /// 保持约定入口，enabled 仅用于父页面加载或错误时禁止写入旧快照。
  const LedgerBudgetView({
    super.key,
    required this.snapshot,
    required this.month,
    required this.onMonthChanged,
    required this.onChanged,
    this.enabled = true,
  });

  /// 完整快照，包含所有账户和未分配账户的自然月支出。
  final LedgerSnapshot snapshot;

  /// 规范月份键 yyyy-MM，不将预算自动复制到切换后的月份。
  final String month;

  /// 向父页面请求月份变化，不在本视图复制主页面的月份状态。
  final ValueChanged<String> onMonthChanged;

  /// 每次成功保存、取消或复制之后必须等待父页面刷新。
  final Future<void> Function() onChanged;

  /// 父页面统一的写权限；只读时仍能滚动查看与切换月份。
  final bool enabled;

  /// 局部操作锁覆盖弹窗和后续刷新，防止重复保存或交错复制。
  @override
  State<LedgerBudgetView> createState() => _LedgerBudgetViewState();
}

/// 预算页的状态：展示当月预算与已用金额，并支持编辑预算。
///
/// 已用金额只统计**支出**：转账不是消费、收入不占额度，
/// 混进来会让预算数字虚高。
class _LedgerBudgetViewState extends State<LedgerBudgetView> {
  bool _busy = false;
  String? _refreshError;

  // 新的完整快照是恢复写入的依据，月份变化本身不能消除刷新失败。
  @override
  void didUpdateWidget(covariant LedgerBudgetView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.snapshot, widget.snapshot)) {
      _refreshError = null;
    }
  }

  // 父权限与本地旧快照状态都必须允许写入；弹窗提交时也再次读取此条件。
  bool get _canWrite => mounted && widget.enabled && _refreshError == null;

  // 刷新失败保留可辨认的旧快照，而不是把已保存预算再写一遍。
  Future<void> _refresh() async {
    if (_busy) return;
    final Future<void> Function() refresh = widget.onChanged;
    setState(() => _busy = true);
    try {
      await refresh();
      if (!mounted) return;
      setState(() => _refreshError = null);
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _refreshError = '读取预算失败，仍显示上次快照：${_budgetError(error)}';
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  // 写入与刷新分阶段说明错误，复制成功后刷新失败也不能再误触覆盖。
  Future<void> _change(
    Future<bool> Function() action, {
    required String successText,
  }) async {
    if (_busy || !_canWrite) return;
    final Future<void> Function() refresh = widget.onChanged;
    bool committed = false;
    setState(() => _busy = true);
    try {
      committed = await action();
      if (!committed) return;
      await refresh();
      if (!mounted) return;
      setState(() => _refreshError = null);
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(successText)));
    } catch (error) {
      if (!mounted) return;
      if (committed) {
        setState(() {
          _refreshError =
              '预算修改已保存，但刷新失败，请重新加载：'
              '${_budgetError(error)}';
        });
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('预算修改失败：${_budgetError(error)}')),
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  // 保存时锁定打开表单的月份，不让后续父页面月份变化把提交写到另一个月。
  Future<void> _editBudget({
    int? categoryId,
    String? categoryName,
    int? initialCents,
  }) {
    final String month = widget.month;
    final String label = categoryId == null ? '总月预算' : '“$categoryName”分类预算';
    return _change(() async {
      final bool? saved = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (BuildContext context) => _LedgerBudgetEditor(
          title: '$month $label',
          initialCents: initialCents,
          canWrite: () => _canWrite,
          onSave: (int cents) => categoryId == null
              ? LedgerRepository.setBudget(month, cents)
              : LedgerRepository.setCategoryBudget(month, categoryId, cents),
        ),
      );
      return saved == true;
    }, successText: '$month $label已保存');
  }

  // 取消仅移除指定限额；明确与删除流水、取消其他独立预算不同。
  Future<void> _clearBudget({int? categoryId, String? categoryName}) {
    final String month = widget.month;
    final String label = categoryId == null ? '总月预算' : '“$categoryName”分类预算';
    return _change(() async {
      final bool? confirmed = await showDialog<bool>(
        context: context,
        builder: (BuildContext dialogContext) => AlertDialog(
          title: Text('取消 $month $label？'),
          content: Text(
            categoryId == null
                ? '只取消该月总预算，不影响分类预算，也不删除流水。'
                : '只取消该分类在该月的预算，不影响总预算或其他分类预算，'
                      '也不删除流水。',
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('返回'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('确认取消预算'),
            ),
          ],
        ),
      );
      if (confirmed != true || !_canWrite) return false;
      if (categoryId == null) {
        await LedgerRepository.clearBudget(month);
      } else {
        await LedgerRepository.clearCategoryBudget(month, categoryId);
      }
      return true;
    }, successText: '$month $label已取消');
  }

  // 来源完全空时在界面先拒绝；仓库仍会事务检查，防止并发变化误清目标。
  Future<void> _copyPrevious() async {
    if (_busy || !_canWrite) return;
    final String toMonth = widget.month;
    final String fromMonth = shiftMonthKey(toMonth, -1);
    // 先读上个月的总额预算，为 null 说明没有可复制的来源，直接提示并返回。
    final int? sourceTotal = widget.snapshot.monthBudgets[fromMonth];
    final List<CategoryBudget> sourceCategories =
        widget.snapshot.categoryBudgets[fromMonth] ?? const <CategoryBudget>[];
    // 总额与分类预算都为空才算「没有任何预算」：只要有一项就允许复制，
    // 并且会在确认框里说清「上月没设的项会被清掉」。
    if (sourceTotal == null && sourceCategories.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('$fromMonth 没有任何预算，未复制，当前月份预算保持不变。')),
      );
      return;
    }
    await _change(() async {
      // 确认框把「会覆盖什么」写清楚：整月预算会被完整替换，
      // 包括把上月没有设置的分类预算从目标月份移除。
      final String sourceDescription = sourceTotal == null
          ? '上月未设置总预算：目标总预算将被清除。'
          : '上月总预算：¥${centsToDisplay(sourceTotal)}。';
      final bool? confirmed = await showDialog<bool>(
        context: context,
        builder: (BuildContext dialogContext) => AlertDialog(
          title: Text('从 $fromMonth 复制到 $toMonth？'),
          content: SingleChildScrollView(
            child: Text(
              '$sourceDescription\n'
              '上月分类预算 ${sourceCategories.length} 项。\n\n'
              '将完整覆盖目标月份的总预算与全部分类预算：'
              '目标原有设置会被替换；上月没有设置的分类预算会从目标移除。\n\n'
              '不会复制流水，不自动继承到其他月份。',
            ),
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('确认覆盖并复制'),
            ),
          ],
        ),
      );
      if (confirmed != true || !_canWrite) return false;
      // 复制只动预算，不动流水，也不会自动继承到更后面的月份。
      await LedgerRepository.copyBudgets(
        fromMonth: fromMonth,
        toMonth: toMonth,
      );
      return true;
    }, successText: '已将 $fromMonth 预算复制到 $toMonth');
  }

  // 日期选择器只用于选月份，日值不写入预算；允许查看完整合法年份范围。
  Future<void> _chooseMonth() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final DateTime? picked = await showDatePicker(
        context: context,
        initialDate: DateTime.parse('${widget.month}-01'),
        firstDate: DateTime(1),
        lastDate: DateTime(9999, 12, 31),
        helpText: '选择预算月份（任意一天）',
      );
      if (!mounted || picked == null) return;
      widget.onMonthChanged(monthKey(picked));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }
  // #endregion

  // #region 自然月支出与预算展示
  /// 只从全部月支出聚合，账户筛选、搜索、收入与转账都不改变预算口径。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    // 只取本月、只取支出的流水：收入不算占额度，转账本来就不在 entries 里。
    final List<EntryRecord> expenses = widget.snapshot.reportEntries
        .where(
          (EntryRecord entry) =>
              entry.type == 0 && monthKeyOfDate(entry.date) == widget.month,
        )
        .toList();
    // 金额合计与分类稳定 ID 聚合复用纯函数，极大总额也不能静默回绕。
    final int used = summarizeEntries(expenses).expenseCents;
    final Map<int, int> categoryUsed = categoryTotalsById(expenses, type: 0);
    final int? totalLimit = widget.snapshot.monthBudgets[widget.month];
    final List<CategoryBudget> budgets =
        widget.snapshot.categoryBudgets[widget.month] ??
        const <CategoryBudget>[];
    final Map<int, int> limits = <int, int>{
      // 分类限额按身份映射，当前分类改名不会丢失已设预算。
      for (final CategoryBudget budget in budgets)
        budget.categoryId: budget.limitCents,
    };
    // 只保留支出分类；已停用的分类只有仍挂着预算时才列出来（否则历史预算会消失）。
    // 排序把停用的排到最后，再用 ID 兜底保证顺序稳定。
    final List<LedgerCategory> categories =
        widget.snapshot.categories
            .where(
              (LedgerCategory category) =>
                  category.type == 0 &&
                  (!category.isArchived || limits.containsKey(category.id)),
            )
            .toList()
          ..sort((LedgerCategory a, LedgerCategory b) {
            // 启用分类优先展示，停用分类预算仍保留历史含义。
            if (a.isArchived != b.isArchived) return a.isArchived ? 1 : -1;
            return a.id.compareTo(b.id);
          });
    final bool editable = !_busy && _canWrite;

    // 下拉刷新：用户可手动重新读取，但写入期间禁用（editable 同理）。
    return RefreshIndicator(
      onRefresh: _refresh,
      child: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 28),
        physics: const AlwaysScrollableScrollPhysics(),
        children: <Widget>[
          // 忙碌时顶部一条细进度条，让「正在处理」可见。
          if (_busy) const LinearProgressIndicator(),
          // 保存期间保留布局间距和进度，避免控件突然跳动。
          if (_busy) const SizedBox(height: 12),
          Row(
            children: <Widget>[
              // 月份导航：边界月份（0001-01 / 9999-12）时按钮禁用，不产生非法月份。
              IconButton(
                tooltip: '上月',
                onPressed: !_busy && widget.month.compareTo('0001-01') > 0
                    ? () =>
                          widget.onMonthChanged(shiftMonthKey(widget.month, -1))
                    : null,
                icon: const Icon(Icons.chevron_left),
              ),
              Expanded(
                // 点月份文字弹出日期选择器，日值不参与预算，只取年月。
                child: TextButton.icon(
                  onPressed: _busy ? null : _chooseMonth,
                  icon: const Icon(Icons.calendar_month_outlined),
                  label: Text(widget.month, style: theme.textTheme.titleLarge),
                ),
              ),
              IconButton(
                tooltip: '下月',
                onPressed: !_busy && widget.month.compareTo('9999-12') < 0
                    ? () =>
                          widget.onMonthChanged(shiftMonthKey(widget.month, 1))
                    : null,
                icon: const Icon(Icons.chevron_right),
              ),
            ],
          ),
          Align(
            alignment: Alignment.center,
            child: TextButton(
              onPressed: _busy
                  ? null
                  : () => widget.onMonthChanged(monthKey(DateTime.now())),
              child: const Text('回到本月'),
            ),
          ),
          // 刷新失败横幅：提示读取出错但不盖掉旧数据，可点重试。
          if (_refreshError != null)
            Card(
              color: theme.colorScheme.errorContainer,
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(_refreshError!),
                    TextButton.icon(
                      onPressed: _busy ? null : _refresh,
                      icon: const Icon(Icons.refresh),
                      label: const Text('重新加载'),
                    ),
                  ],
                ),
              ),
            ),
          const Text(
            '预算只统计自然月支出，包含未分配账户与停用分类的历史支出；'
            '不受流水页筛选影响，转账不计入。',
          ),
          const SizedBox(height: 12),
          // 总月预算卡片：显示本月总预算的用量，并提供设置/修改/取消入口。
          Card(
            // 不带外边距：与页面标题、说明文字的左缘对齐。
            margin: EdgeInsets.zero,
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text('总月预算', style: theme.textTheme.titleLarge),
                  const SizedBox(height: 12),
                  // 用量条：已用 / 上限 / 剩余（或超支），由 _usage 统一绘制。
                  _usage(
                    context,
                    title: '总月',
                    usedCents: used,
                    limitCents: totalLimit,
                  ),
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: <Widget>[
                      // 编辑入口：未设预算时文案变「设置总预算」，设过则是「修改」。
                      FilledButton.tonalIcon(
                        onPressed: editable
                            ? () => _editBudget(initialCents: totalLimit)
                            : null,
                        icon: const Icon(Icons.edit_outlined),
                        label: Text(totalLimit == null ? '设置总预算' : '修改总预算'),
                      ),
                      // 只有设过总预算才显示「取消」：避免一个没有作用的按钮。
                      if (totalLimit != null)
                        TextButton(
                          onPressed: editable ? () => _clearBudget() : null,
                          child: const Text('取消总预算'),
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
          // 复制上月预算：只在不是最小月份时才允许（上月可能不存在）。
          Align(
            alignment: Alignment.centerLeft,
            child: OutlinedButton.icon(
              onPressed: editable && widget.month.compareTo('0001-01') > 0
                  ? _copyPrevious
                  : null,
              icon: const Icon(Icons.copy_outlined),
              label: const Text('复制上月预算到当前月份'),
            ),
          ),
          const SizedBox(height: 6),
          // 口径说明：复制是整月覆盖，且上月没有预算时不会清空当前设置。
          const Text(
            '手动复制会覆盖当前月份的总预算与全部分类预算，需确认；'
            '上月完全没有预算时不会清空当前设置。',
          ),
          const SizedBox(height: 20),
          // 分类月预算区：与总预算相互独立，不互相摊派也不互相限制。
          const AppSectionTitle('分类月预算'),
          const SizedBox(height: 4),
          const Text(
            '总月预算和每个分类预算分别设置、互不分摊也不互相限制。'
            '停用分类若有预算仍保留展示与编辑、取消入口。',
          ),
          const SizedBox(height: 12),
          // 无可用分类时引导手动管理，不自动建分类改变账本。
          if (categories.isEmpty)
            const Card(
              // 不带外边距：与页面标题、说明文字的左缘对齐。
              margin: EdgeInsets.zero,
              child: Padding(
                padding: EdgeInsets.all(20),
                child: Text('没有可设置的支出分类，请在分类管理中新增或恢复分类。'),
              ),
            ),
          // 逐个分类使用同一月汇总，避免将主页明细窗口误作预算总额。
          for (final LedgerCategory category in categories)
            _categoryCard(
              context,
              category,
              usedCents: categoryUsed[category.id] ?? 0,
              limitCents: limits[category.id],
              editable: editable,
            ),
        ],
      ),
    );
  }

  // 新设置只列启用支出分类；停用但已有预算的分类仍可编辑与取消。
  Widget _categoryCard(
    BuildContext context,
    LedgerCategory category, {
    required int usedCents,
    required int? limitCents,
    required bool editable,
  }) => Card(
    // 不带外边距：与页面标题、说明文字的左缘对齐。
    margin: EdgeInsets.zero,
    child: Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          // 分类名 + 停用标记；已停用的分类若还挂着预算仍要显示，否则用户会找不到怎么取消。
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  category.name,
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              ),
              if (category.isArchived) const Chip(label: Text('已停用')),
            ],
          ),
          const SizedBox(height: 10),
          // 该分类的用量条：口径与总预算一致，只算这个分类的支出。
          _usage(
            context,
            title: category.name,
            usedCents: usedCents,
            limitCents: limitCents,
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            children: <Widget>[
              // 设置/修改：未设时文案是「设置」，设过则是「修改」。
              TextButton.icon(
                onPressed: editable
                    ? () => _editBudget(
                        categoryId: category.id,
                        categoryName: category.name,
                        initialCents: limitCents,
                      )
                    : null,
                icon: const Icon(Icons.edit_outlined),
                label: Text(limitCents == null ? '设置分类预算' : '修改分类预算'),
              ),
              // 只有设过预算才给「取消」，避免一个无效按钮。
              if (limitCents != null)
                TextButton(
                  onPressed: editable
                      ? () => _clearBudget(
                          categoryId: category.id,
                          categoryName: category.name,
                        )
                      : null,
                  child: const Text('取消分类预算'),
                ),
            ],
          ),
        ],
      ),
    ),
  );

  // 剩余和超支仍用整数分；double 只用于进度与百分比的展示，不参与存储。
  Widget _usage(
    BuildContext context, {
    required String title,
    required int usedCents,
    required int? limitCents,
  }) {
    if (limitCents == null) {
      // 没设预算时只显示已支出，不画进度条（没有分母可算比例）。
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          const Text('未设置预算'),
          const SizedBox(height: 6),
          Text('该月已支出 ¥${centsToDisplay(usedCents)}'),
        ],
      );
    }
    final BudgetState state = computeBudget(
      limitCents: limitCents,
      usedCents: usedCents,
    );
    final Color color = state.isOver
        ? Theme.of(context).colorScheme.error
        : Theme.of(context).colorScheme.primary;
    final String percent = limitCents > 0
        ? (usedCents / limitCents * 100).toStringAsFixed(1)
        : '0.0';
    // 先用 BigInt 格式化再去负号，最小负整数直接取反会绕回，不能拿它展示超支。
    final String remainingText = centsToDisplay(state.remainingCents);
    final String overrunText = remainingText.replaceFirst('-', '');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text('预算 ¥${centsToDisplay(limitCents)}'),
        const SizedBox(height: 6),
        Text('已支出 ¥${centsToDisplay(usedCents)} · 已用 $percent%'),
        const SizedBox(height: 8),
        LinearProgressIndicator(
          value: state.ratio,
          color: color,
          semanticsLabel: '$title预算进度',
          semanticsValue: '已用 $percent%',
        ),
        const SizedBox(height: 8),
        Text(
          state.isOver ? '超支 ¥$overrunText' : '剩余 ¥$remainingText',
          style: TextStyle(color: color, fontWeight: FontWeight.w600),
        ),
      ],
    );
  }
  // #endregion
}

// #region 预算表单：精确金额与失败保留
// 金额弹窗只负责一个限额的写入；清除走独立确认，不把空输入误当成删除。
class _LedgerBudgetEditor extends StatefulWidget {
  const _LedgerBudgetEditor({
    required this.title,
    required this.canWrite,
    required this.onSave,
    this.initialCents,
  });

  // 月份与分类在打开弹窗时锁定，错误重试不会换成另一个预算对象。
  final String title;
  final int? initialCents;
  final bool Function() canWrite;
  final Future<void> Function(int cents) onSave;

  /// 创建预算编辑弹窗状态；预算金额与错误提示都活在下面那个 State 里。
  @override
  State<_LedgerBudgetEditor> createState() => _LedgerBudgetEditorState();
}

/// 预算编辑表单的状态：一个月度预算额度。
///
/// 允许留空表示「本月不设预算」，这与「预算为 0」语义不同：
/// 前者是不限制，后者是额度为零。
class _LedgerBudgetEditorState extends State<_LedgerBudgetEditor> {
  final GlobalKey<FormState> _formKey = GlobalKey<FormState>();
  late final TextEditingController _amountController;
  bool _saving = false;
  String? _error;

  // 带入原有精确金额，未设置预算时保持空白，避免替用户拍板限额。
  @override
  void initState() {
    super.initState();
    _amountController = TextEditingController(
      text: widget.initialCents == null
          ? ''
          : centsToDisplay(widget.initialCents!),
    );
  }

  // 弹窗关闭时统一释放，无论取消、输入异常还是保存成功都不泄漏控制器。
  @override
  void dispose() {
    _amountController.dispose();
    super.dispose();
  }

  // 父权限可能在弹窗打开后变化，提交前复核；仓库异常在原表单内展示。
  Future<void> _save() async {
    if (_saving) return;
    if (!widget.canWrite()) {
      setState(() => _error = '当前快照不可写，请等待重新加载后再保存。');
      return;
    }
    if (!(_formKey.currentState?.validate() ?? false)) return;
    final int cents = parseAmountToCents(_amountController.text)!;
    // 表单通过校验后锁住保存按钮并清掉旧错误，防止连点产生二次写入。
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await widget.onSave(cents);
    } catch (error) {
      if (!mounted) return;
      // 保存失败保留弹窗与输入，让用户可以改金额重试或取消。
      setState(() {
        _saving = false;
        _error = '保存失败：${_budgetError(error)}';
      });
      return;
    }
    if (!mounted) return;
    // 成功后解除返回锁再关闭，让 PopScope 不把成功提交误当成仍在写入。
    setState(() => _saving = false);
    Navigator.of(context).pop(true);
  }

  // 返回和取消在保存期间禁用，错误不关闭、不截断或自动清空用户金额。
  @override
  Widget build(BuildContext context) {
    final bool editable = !_saving && widget.canWrite();
    // 保存期间拦住返回：避免写入还在进行就把弹窗关掉，导致用户不知道有没有存上。
    return PopScope(
      canPop: !_saving,
      child: AlertDialog(
        title: Text(widget.title),
        content: SingleChildScrollView(
          child: Form(
            key: _formKey,
            autovalidateMode: AutovalidateMode.onUserInteraction,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                // 金额输入：只接受正数、最多两位小数，由 validator 与仓库双重校验。
                TextFormField(
                  controller: _amountController,
                  enabled: editable,
                  autofocus: true,
                  keyboardType: const TextInputType.numberWithOptions(
                    decimal: true,
                  ),
                  textInputAction: TextInputAction.done,
                  onFieldSubmitted: (_) => _save(),
                  decoration: const InputDecoration(
                    labelText: '月支出上限（元）',
                    hintText: '大于零，最多两位小数',
                    prefixText: '¥ ',
                  ),
                  validator: (String? value) {
                    final int? cents = parseAmountToCents(value ?? '');
                    return cents == null || cents <= 0
                        ? '请输入大于零的有效金额，最多两位小数'
                        : null;
                  },
                ),
                const SizedBox(height: 12),
                // 口径说明：这个限额只属于所选月份，与其他预算互不影响。
                const Text(
                  '该限额只属于所选月份，与其他总/分类预算独立。'
                  '取消预算请返回后使用单独的取消入口。',
                ),
                if (_error != null) ...<Widget>[
                  const SizedBox(height: 12),
                  Text(
                    _error!,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                ],
                // 主页面不可写时明确告知原因，并说明已输入的值仍保留着。
                if (!widget.canWrite()) ...<Widget>[
                  const SizedBox(height: 12),
                  const Text('当前数据尚不可写，金额输入保留；请先完成主页面刷新。'),
                ],
                // 保存过程中给一条进度条，避免用户以为点击没生效。
                if (_saving) ...<Widget>[
                  const SizedBox(height: 12),
                  const LinearProgressIndicator(),
                ],
              ],
            ),
          ),
        ),
        actions: <Widget>[
          TextButton(
            // 保存期间禁用取消，等写入结果落定再说。
            onPressed: _saving ? null : () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            // 不可写或正在保存时禁用保存按钮。
            onPressed: editable ? _save : null,
            child: const Text('保存'),
          ),
        ],
      ),
    );
  }
}

// 去掉通用异常包装，保留仓库的中文拒绝原因而不擅自解释成余额不足。
String _budgetError(Object error) => error.toString().replaceFirst(
  RegExp(r'^(Exception|Bad state|Invalid argument\(s\)):\s*'),
  '',
);
// #endregion
