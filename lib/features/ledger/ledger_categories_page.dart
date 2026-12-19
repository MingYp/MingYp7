// ─────────────────────────────────────────────────────────────
// 文件职责：独立管理支出与收入分类，提供新增、重命名、停用、恢复与无引用删除。
// 对外入口：showLedgerCategoryManager(context: ..., snapshot: ...)。
// 意图与取舍：分类使用稳定 ID，有流水或预算引用时禁止删除、不跨收支改类型；名称由仓库
// 联表同步历史显示。模板不阻止旧无引用删除；分类删除保留模板并明确告知下次需重选。
// 此页面自行刷新局部快照，返回后主页面再统一刷新。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import 'ledger_domain.dart';
import 'ledger_repository.dart';

// #region 对外导航与局部快照
/// 推入分类管理页并等待返回，让主页面能在 await 后刷新自己的完整快照。
Future<void> showLedgerCategoryManager({
  required BuildContext context,
  required LedgerSnapshot snapshot,
}) async {
  await Navigator.of(context).push<void>(
    MaterialPageRoute<void>(
      builder: (BuildContext context) =>
          _LedgerCategoriesPage(snapshot: snapshot),
    ),
  );
}

// 不导入主页面或其他 feature，避免分类管理反向依赖流水界面。
class _LedgerCategoriesPage extends StatefulWidget {
  const _LedgerCategoriesPage({required this.snapshot});

  // 入口快照用于立即展示，后续局部写入成功后由本页重新读取。
  final LedgerSnapshot snapshot;

  /// 创建分类管理页状态；分类快照与操作锁都活在下面那个 State 里。
  @override
  State<_LedgerCategoriesPage> createState() => _LedgerCategoriesPageState();
}

/// 分类管理页的状态：管理收支分类的新增、编辑与停用。
///
/// 初始快照由父页面传入，本页不另开并行加载——
/// 否则一个较早发出的读取可能后到，覆盖掉刚写入后的结果。
class _LedgerCategoriesPageState extends State<_LedgerCategoriesPage> {
  late LedgerSnapshot _snapshot;
  bool _busy = false;
  String? _loadError;

  // 初始快照已由父页面读取，不另开并行加载以免旧请求覆盖写入后的结果。
  @override
  void initState() {
    super.initState();
    _snapshot = widget.snapshot;
  }

  // 刷新与写入共享一把锁；失败时明确显示旧快照，先重读再开放修改。
  Future<void> _refresh() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final LedgerSnapshot latest = await LedgerRepository.loadSnapshot();
      if (!mounted) return;
      // 只有页面还在才替换快照；读取成功后清掉旧错误。
      setState(() {
        _snapshot = latest;
        _loadError = null;
      });
    } catch (error) {
      if (!mounted) return;
      // 读取失败保留旧快照供查看，但记下错误让界面关闭写入口。
      setState(() {
        _loadError = '读取分类失败，仍显示上次快照：${_categoryError(error)}';
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  // 保存成功但读取失败时不可再提示“保存失败”，否则用户可能重复新增分类。
  Future<void> _change(
    Future<bool> Function() action, {
    required String successText,
  }) async {
    if (_busy || _loadError != null) return;
    bool committed = false;
    setState(() => _busy = true);
    try {
      committed = await action();
      if (!committed) return;
      final LedgerSnapshot latest = await LedgerRepository.loadSnapshot();
      if (!mounted) return;
      // 分类管理页自己读快照，不依赖主页可能过期的数据。
      setState(() {
        _snapshot = latest;
        _loadError = null;
      });
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(successText)));
    } catch (error) {
      if (!mounted) return;
      if (committed) {
        setState(() {
          _loadError =
              '分类修改已保存，但重新加载失败，请先重试读取：'
              '${_categoryError(error)}';
        });
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('分类修改失败：${_categoryError(error)}')),
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  // 类型从当前页签或已有分类传入，表单不提供跨收支切换以保护历史含义。
  Future<void> _editCategory(int type, [LedgerCategory? category]) =>
      _change(() async {
        final bool? saved = await showDialog<bool>(
          context: context,
          barrierDismissible: false,
          builder: (BuildContext context) =>
              _LedgerCategoryEditor(type: type, category: category),
        );
        return saved == true;
      }, successText: category == null ? '分类已新增' : '分类已重命名，历史显示同步更新');

  // 只切换停用标记，不删除分类或关联流水；恢复也不生成额外分类 ID。
  Future<void> _setArchived(LedgerCategory category) => _change(() async {
    final bool archived = !category.isArchived;
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: Text('${archived ? '停用' : '恢复'}分类“${category.name}”？'),
        content: Text(
          archived
              ? '停用后新记账不能选择此分类。历史流水和已有预算保留，'
                    '编辑历史时可保留原分类，也可随时恢复。'
              : '恢复后可重新用于新记账，原有历史记录保持不变。',
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(archived ? '停用' : '恢复'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return false;
    await LedgerRepository.setCategoryArchived(category.id, archived);
    return true;
  }, successText: category.isArchived ? '分类已恢复' : '分类已停用，历史保留');

  // 提前列出引用原因，禁止用户误把删除理解成停用；仓库仍在提交事务中复核。
  Future<void> _deleteCategory(LedgerCategory category) => _change(() async {
    final int entryCount = _snapshot.entries
        .where((EntryRecord entry) => entry.categoryId == category.id)
        .length;
    final int budgetCount = _snapshot.categoryBudgets.values
        .expand((List<CategoryBudget> budgets) => budgets)
        .where((CategoryBudget budget) => budget.categoryId == category.id)
        .length;
    if (entryCount > 0 || budgetCount > 0) {
      await showDialog<void>(
        context: context,
        builder: (BuildContext dialogContext) => AlertDialog(
          title: const Text('此分类不能删除'),
          content: Text(
            '“${category.name}”仍关联 $entryCount 条流水、$budgetCount 项分类月预算。'
            '为保留历史数据，不能删除；可使用“停用”，不再用于新记账。',
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: const Text('知道了'),
            ),
          ],
        ),
      );
      return false;
    }
    // 模板引用只用于确认说明，不成为新的删除禁令，也不自动删除或改绑模板。
    final int templateCount = _snapshot.templates
        .where((LedgerTemplate template) => template.categoryId == category.id)
        .length;
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: Text('删除分类“${category.name}”？'),
        content: Text(
          '只有没有流水和分类预算引用的分类才能删除。删除后不再出现在分类列表中，'
          '此操作不可撤销；不会删除任何流水或预算。\n\n'
          '当前有 $templateCount 个模板引用此分类。模板会保留，不会级联删除；'
          '删除后受影响模板的分类失效，使用或编辑时必须重新选择启用分类，'
          '不会自动套用其他分类。',
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(dialogContext).colorScheme.error,
              foregroundColor: Theme.of(dialogContext).colorScheme.onError,
            ),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return false;
    await LedgerRepository.deleteCategory(category.id);
    return true;
  }, successText: '分类已删除');
  // #endregion

  // #region 收支分区与分类列表
  // 两个页签分别新增，避免同名收支分类被误当成同一个历史关联。
  /// 分类管理页布局：支出/收入两个页签，各自列出对应分类。
  ///
  /// 两个页签分开是因为同名分类可以分别存在于收支两侧，
  /// 混在一张列表里会分不清某个名字属于哪一边。
  /// 提交期间用 PopScope 拦住返回，避免写入未完成就离开。
  @override
  Widget build(BuildContext context) => DefaultTabController(
    length: 2,
    child: PopScope(
      canPop: !_busy,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('分类管理'),
          actions: <Widget>[
            IconButton(
              tooltip: '重新加载分类',
              onPressed: _busy ? null : _refresh,
              icon: const Icon(Icons.refresh),
            ),
          ],
          bottom: const TabBar(
            tabs: <Widget>[
              Tab(text: '支出分类', icon: Icon(Icons.south_west)),
              Tab(text: '收入分类', icon: Icon(Icons.north_east)),
            ],
          ),
        ),
        body: Column(
          children: <Widget>[
            // 忙碌时给一条细进度条，让操作有可见反馈。
            if (_busy) const LinearProgressIndicator(),
            // 读取失败横幅：保留旧列表但明确提示，并可就地重试。
            if (_loadError != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                child: Card(
                  color: Theme.of(context).colorScheme.errorContainer,
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(_loadError!),
                        TextButton.icon(
                          onPressed: _busy ? null : _refresh,
                          icon: const Icon(Icons.refresh),
                          label: const Text('重新加载'),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            Expanded(
              // 两个页签各自渲染一个分类列表（0=支出，1=收入）。
              child: TabBarView(children: <Widget>[_typeList(0), _typeList(1)]),
            ),
          ],
        ),
      ),
    ),
  );

  // 启用和停用分别列出；两者均可尝试删除，但有历史或预算引用时明确阻止。
  /// 按收支类型列出一个分类列表：使用中在上、已停用在下。
  ///
  /// 拆成两组是为了让「停用」看起来就是收起而不是消失：
  /// 停用的分类仍可能被历史记录或预算引用，必须还能被找到。
  Widget _typeList(int type) {
    final List<LedgerCategory> categories =
        _snapshot.categories
            .where((LedgerCategory category) => category.type == type)
            .toList()
          ..sort((LedgerCategory a, LedgerCategory b) => a.id.compareTo(b.id));
    final List<LedgerCategory> active = categories
        .where((LedgerCategory category) => !category.isArchived)
        .toList();
    final List<LedgerCategory> archived = categories
        .where((LedgerCategory category) => category.isArchived)
        .toList();
    final bool editable = !_busy && _loadError == null;
    final String typeName = type == 0 ? '支出' : '收入';

    // 下拉可重新加载；与顶栏刷新按钮效果相同。
    return RefreshIndicator(
      onRefresh: _refresh,
      child: ListView(
        key: PageStorageKey<String>('ledger-category-$type'),
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 28),
        physics: const AlwaysScrollableScrollPhysics(),
        children: <Widget>[
          // 顶部说明：重命名会同步历史显示，但收支类型创建后不可改。
          const Text(
            '分类重命名会同步历史显示；收支类型创建后不变。'
            '停用只限制新记账；删除仅适用于没有流水和分类预算引用的分类。',
          ),
          const SizedBox(height: 16),
          // 新增入口：按钮文案带上类型，两个页签的新增结果互不混淆。
          Align(
            alignment: Alignment.centerLeft,
            child: FilledButton.icon(
              onPressed: editable ? () => _editCategory(type) : null,
              icon: const Icon(Icons.add),
              label: Text('新增$typeName分类'),
            ),
          ),
          const SizedBox(height: 20),
          // 「使用中」分组：按 ID 排序，顺序稳定。
          Text(
            '使用中（${active.length}）',
            style: Theme.of(context).textTheme.titleMedium,
          ),
          const SizedBox(height: 8),
          // 该组为空时给出可操作提示，而不是留一片空白。
          if (active.isEmpty)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 12),
              child: Text('没有启用分类，请新增或从下面恢复分类。'),
            ),
          for (final LedgerCategory category in active)
            _categoryCard(category, editable: editable),
          const SizedBox(height: 20),
          // 「已停用」分组：与上面同样渲染，只是加上停用标记。
          Text(
            '已停用（${archived.length}）',
            style: Theme.of(context).textTheme.titleMedium,
          ),
          const SizedBox(height: 8),
          if (archived.isEmpty)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 12),
              child: Text('暂无停用分类。'),
            ),
          for (final LedgerCategory category in archived)
            _categoryCard(category, editable: editable),
        ],
      ),
    );
  }

  // 名称和操作分行布局，长名称不会把重命名或恢复按钮挤出屏幕。
  /// 一个分类的卡片：名称（含停用标记）+ 重命名 / 停用·恢复 / 删除三个动作。
  ///
  /// 名称和按钮分成两行：长分类名若和按钮挤在同一行，
  /// 按钮会被挤出屏幕，用户就点不到重命名了。
  Widget _categoryCard(LedgerCategory category, {required bool editable}) =>
      Card(
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              // 第一行：图标 + 分类名（可收缩）+ 停用标记。
              Row(
                children: <Widget>[
                  const Icon(Icons.category_outlined),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      category.name,
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                  ),
                  if (category.isArchived) const Chip(label: Text('已停用')),
                ],
              ),
              const SizedBox(height: 8),
              // 第二行：操作按钮，用 Wrap 保证窄屏也能换行显示。
              Wrap(
                spacing: 8,
                children: <Widget>[
                  // 重命名：改名会同步到历史记录的显示上。
                  TextButton.icon(
                    onPressed: editable
                        ? () => _editCategory(category.type, category)
                        : null,
                    icon: const Icon(Icons.edit_outlined),
                    label: const Text('重命名'),
                  ),
                  // 停用 / 恢复：停用只限制「新记账」时能不能选它，不影响历史。
                  TextButton.icon(
                    onPressed: editable ? () => _setArchived(category) : null,
                    icon: Icon(
                      category.isArchived
                          ? Icons.restore
                          : Icons.pause_circle_outline,
                    ),
                    label: Text(category.isArchived ? '恢复' : '停用'),
                  ),
                  // 删除独立于停用/恢复，引用检查失败时说明原因而不变更任何数据。
                  TextButton.icon(
                    onPressed: editable
                        ? () => _deleteCategory(category)
                        : null,
                    icon: const Icon(Icons.delete_outline),
                    label: const Text('删除'),
                    style: TextButton.styleFrom(
                      foregroundColor: Theme.of(context).colorScheme.error,
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      );
  // #endregion
}

// #region 分类表单：只成功保存才关闭
// 弹窗独占控制器，重复名称等仓库错误显示在原表单内而不是关闭后提示。
class _LedgerCategoryEditor extends StatefulWidget {
  const _LedgerCategoryEditor({required this.type, this.category});

  // 类型只作只读展示；创建后不可改成另一种收支类型。
  final int type;
  final LedgerCategory? category;

  /// 创建分类编辑弹窗状态；名称、类型与错误提示都活在下面那个 State 里。
  @override
  State<_LedgerCategoryEditor> createState() => _LedgerCategoryEditorState();
}

/// 分类编辑弹窗的状态：分类名称与收支类型。
///
/// 已有分类允许改类型，但只影响之后的新记录；
/// 历史账目挂的是分类 ID，不会因为改了类型就变成另一边的统计。
class _LedgerCategoryEditorState extends State<_LedgerCategoryEditor> {
  final GlobalKey<FormState> _formKey = GlobalKey<FormState>();
  late final TextEditingController _nameController;
  bool _saving = false;
  String? _error;

  // 将历史名称带入编辑器，让重命名只变名称、不新建历史关联。
  @override
  void initState() {
    super.initState();
    _nameController = TextEditingController(text: widget.category?.name ?? '');
  }

  // 每条关闭路径均通过弹窗销毁释放控制器。
  @override
  void dispose() {
    _nameController.dispose();
    super.dispose();
  }

  // 校验先于异步写入；保存锁包含系统返回键，数据库异常保留名称供修正。
  Future<void> _save() async {
    if (_saving || !(_formKey.currentState?.validate() ?? false)) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await LedgerRepository.saveCategory(
        id: widget.category?.id,
        type: widget.type,
        name: _nameController.text.trim(),
      );
    } catch (error) {
      if (!mounted) return;
      // 保存失败：解锁并保留输入，让用户改名重试或取消。
      setState(() {
        _saving = false;
        _error = '保存失败：${_categoryError(error)}';
      });
      return;
    }
    if (!mounted) return;
    // 先解除弹窗返回锁再结束成功提交；随后父页仍会等待局部快照刷新。
    setState(() => _saving = false);
    Navigator.of(context).pop(true);
  }

  // 不设跨类型选择器，避免改变历史收支统计；文字输入无效时不退出表单。
  /// 分类编辑弹窗布局：类型说明 + 名称输入 + 重命名影响提示。
  ///
  /// 类型只显示不可改：收支类型一变，历史统计的口径就全乱了。
  /// 保存期间 PopScope 拦住返回，避免写入未完成就关掉弹窗。
  @override
  Widget build(BuildContext context) {
    final String typeName = widget.type == 0 ? '支出' : '收入';
    return PopScope(
      canPop: !_saving,
      child: AlertDialog(
        title: Text(
          widget.category == null ? '新增$typeName分类' : '重命名$typeName分类',
        ),
        content: SingleChildScrollView(
          child: Form(
            key: _formKey,
            autovalidateMode: AutovalidateMode.onUserInteraction,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                // 类型只读展示，明确写「创建后固定」，避免用户找切换入口。
                Text('类型：$typeName（创建后固定）'),
                const SizedBox(height: 12),
                // 名称输入：去空白后不能为空，由 validator 就地提示。
                TextFormField(
                  controller: _nameController,
                  enabled: !_saving,
                  autofocus: true,
                  textInputAction: TextInputAction.done,
                  onFieldSubmitted: (_) => _save(),
                  decoration: const InputDecoration(labelText: '分类名称'),
                  validator: (String? value) =>
                      value == null || value.trim().isEmpty ? '请输入分类名称' : null,
                ),
                const SizedBox(height: 12),
                // 说明重命名的影响范围：历史同步显示，但金额与类型不变。
                const Text(
                  '重命名会同步显示在历史流水和预算中；'
                  '不改变原有流水金额、日期或收支类型。',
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
                // 保存中的进度条，让用户知道这次提交仍在进行。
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
            onPressed: _saving ? null : () => Navigator.of(context).pop(false),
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
}

// 仓库负责中文边界校验，界面仅去掉通用异常包装，保留可修正的原因。
String _categoryError(Object error) => error.toString().replaceFirst(
  RegExp(r'^(Exception|Bad state|Invalid argument\(s\)):\s*'),
  '',
);
// #endregion
