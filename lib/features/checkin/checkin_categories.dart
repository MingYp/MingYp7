// ─────────────────────────────────────────────────────────────
// 职责：单层分类管理与批量移动目标确认，所有取消路径都不持久化。
// 对外入口：CheckinCategoriesPage、showCheckinCategoryTarget、CheckinCategoryTarget。
// 取舍：分类管理用稳定身份和版本提交；名称弹窗等事务成功才退场，失败保留输入；
//       目标确认通过列表注入回调提交冻结快照，不自行从筛选推导项目集合。
//       分类 trim 后同名由仓库事务与 UNIQUE 拒绝；弹窗失败不退场，自己的原名可保留。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import 'checkin_domain.dart';
import 'checkin_repository.dart';

// #region 移动目标与确认
/// 未分类也需要有一个确认结果，避免将 null 目标和取消弹窗混淆。
class CheckinCategoryTarget {
  /// 分类为 null 是用户明确移未分类；没有返回对象才表示取消。
  const CheckinCategoryTarget(this.category);

  /// 目标分类携带乐观版本，确认期间重命名或删除都会由仓库拒绝陈旧目标。
  final CheckinCategory? category;
}

/// 在冻结选区后确认目标；保存失败由列表保留选区，取消完全不写。
Future<CheckinCategoryTarget?> showCheckinCategoryTarget(
  BuildContext context, {
  required List<CheckinCategory> categories,
  required int count,
  Future<void> Function(CheckinCategoryTarget target)? onConfirm,
}) => showDialog<CheckinCategoryTarget>(
  context: context,
  barrierDismissible: false,
  builder: (context) => _CategoryTargetDialog(
    categories: categories,
    count: count,
    onConfirm: onConfirm,
  ),
);

/// 目标输入保存在弹窗 State，不将下拉的未分类哨兵泄漏到持久化层。
class _CategoryTargetDialog extends StatefulWidget {
  const _CategoryTargetDialog({
    required this.categories,
    required this.count,
    this.onConfirm,
  });

  final List<CheckinCategory> categories;
  final int count;
  // 提交回调在弹窗内等待，失败保留已选目标和列表选区，不把确认当数据成功。
  final Future<void> Function(CheckinCategoryTarget target)? onConfirm;

  /// 创建目标分类弹窗状态；选中值与提交状态都活在下面那个 State 里。
  @override
  State<_CategoryTargetDialog> createState() => _CategoryTargetDialogState();
}

/// 「移动到分类」弹窗的状态：选一个目标分类并原子提交。
///
/// 提交失败时**不关闭弹窗**，也保留已选目标与父列表的勾选：
/// 用户可以直接重试，不必重新勾一遍再选一次分类。
class _CategoryTargetDialogState extends State<_CategoryTargetDialog> {
  // 分类主键从一开始；零只用于表单「未分类」，不创建真实分类。
  int _value = 0;
  bool _saving = false;
  String? _error;

  /// 冻结目标并等待原子提交；成功才退场，失败保留表单与父列表选区。
  Future<void> _confirm() async {
    if (_saving) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      CheckinCategory? selected;
      for (final category in widget.categories) {
        if (category.id == _value) selected = category;
      }
      final target = CheckinCategoryTarget(selected);
      await widget.onConfirm?.call(target);
      if (mounted) Navigator.pop(context, target);
    } catch (error) {
      if (mounted) setState(() => _error = '移动未提交，目标与选区已保留：$error');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  /// 弹窗布局：说明 + 目标分类下拉 + 错误提示 + 取消/确认。
  ///
  /// 提交过程中用 PopScope 拦住返回，避免写入途中关掉弹窗导致状态不明。
  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_saving,
    child: AlertDialog(
      title: Text('移动已选 ${widget.count} 项'),
      // 键盘和长错误反馈可能占据高度，目标表单可滚动而不丢失确认入口。
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            // 口径：只改分类归属，设置/记录/置顶/顺序都不动。
            const Text('仅移动已勾选项目的分类；设置、记录、置顶与顺序全部保留。'),
            const SizedBox(height: 16),
            // 目标分类下拉：0 是「未分类」哨兵，其余为分类 ID。
            DropdownButtonFormField<int>(
              initialValue: _value,
              isExpanded: true,
              decoration: const InputDecoration(labelText: '目标分类'),
              items: <DropdownMenuItem<int>>[
                // 固定项：未分类（清空归属）。
                const DropdownMenuItem(value: 0, child: Text('未分类')),
                for (final category in widget.categories)
                  DropdownMenuItem(
                    value: category.id,
                    child: Text(category.name),
                  ),
              ],
              onChanged: _saving
                  ? null
                  : (value) {
                      // 提交中不可改；选中值写入 _value。
                      if (value != null) setState(() => _value = value);
                    },
            ),
            // 失败原因：保留在表单里，用户可直接重选后重试。
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(top: 12),
                child: Text(
                  _error!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ),
          ],
        ),
      ),
      actions: <Widget>[
        // 取消：不改任何分类归属。
        TextButton(
          onPressed: _saving ? null : () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        // 确认：提交中禁用并改文案为「移动中…」。
        FilledButton(
          onPressed: _saving ? null : _confirm,
          child: Text(_saving ? '移动中…' : '确认移动'),
        ),
      ],
    ),
  );
}
// #endregion

// #region 单层分类管理
/// 分类页只操作分类，不展示另一功能的数据；返回列表后由原页重新读完整快照。
class CheckinCategoriesPage extends StatefulWidget {
  /// 只接收已成功加载的不可变分类快照，主页面负责数据失败时禁止进入管理。
  const CheckinCategoriesPage({super.key, required this.categories});

  /// 页面同事务读到的分类；本页每次成功提交后按稳定身份局部更新。
  final List<CheckinCategory> categories;

  /// 创建分类管理页状态；分类列表与互斥锁都活在下面那个 State 里。
  @override
  State<CheckinCategoriesPage> createState() => _CheckinCategoriesPageState();
}

/// 分类管理页的状态：新增、改名、删除单层分类。
///
/// 列表用**本地副本**并在提交成功后按 ID 局部更新，
/// 不重新读整份快照：这样增删改的反馈是即时的，也不会因为一次刷新失败而空白。
class _CheckinCategoriesPageState extends State<CheckinCategoriesPage> {
  // 本地分类副本；初始值来自调用方传进来的不可变快照。
  late List<CheckinCategory> _categories;
  // 确认、事务和表单互斥，系统返回也不能在持久化未结束时丢失反馈。
  bool _busy = false;

  /// 首帧前复制一份可变列表，避免直接改调用方的不可变快照。
  @override
  void initState() {
    super.initState();
    _categories = List<CheckinCategory>.of(widget.categories);
  }

  /// 新建或重命名分类；category 为空表示新建。
  ///
  /// 弹窗内部等待事务结果：写入失败不退场、原输入保留，
  /// 用户可以改完重试或明确取消，不会因为一次失败丢掉已输入的名称。
  Future<void> _edit([CheckinCategory? category]) async {
    // 已有操作在进行时不重复打开。
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (context) => _CategoryNameDialog(
          category: category,
          onSave: (name) async {
            // 名称弹窗等待事务，写入失败不退场，原输入仍可修改或明确取消。
            final CheckinCategory saved;
            if (category == null) {
              // 新增：仓库返回带 ID 的新分类，直接追加到本地列表。
              saved = await CheckinRepository.addCategory(name);
            } else {
              // 改名：仓库只改名字，这里手工构造出更新后的对象（revision +1）。
              await CheckinRepository.renameCategory(category, name);
              saved = CheckinCategory(
                id: category.id,
                name: name,
                revision: category.revision + 1,
              );
            }
            if (!mounted) return;
            setState(() {
              if (category == null) {
                _categories.add(saved);
              } else {
                // 按 ID 替换，保持列表顺序不变（改名不该让条目跳到末尾）。
                _categories = <CheckinCategory>[
                  for (final current in _categories)
                    current.id == saved.id ? saved : current,
                ];
              }
            });
          },
        ),
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 删除分类（需确认），其中的项目全部移回未分类。
  ///
  /// 确认文案要说清「只删分类，项目与历史全保留」：
  /// 这是用户最担心的一点，不写明就不敢点。
  Future<void> _delete(CheckinCategory category) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text('删除分类「${category.name}」？'),
          content: const Text(
            '此分类中的活跃和归档项目全部移至未分类。项目、全部打卡历史、设置、置顶与排序都保留；只删除分类本身。',
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('删除分类'),
            ),
          ],
        ),
    );
    // 用户取消就什么都不改。
    if (!mounted || confirmed != true) return;
      await CheckinRepository.deleteCategory(category);
      if (mounted) {
        setState(
          () => _categories.removeWhere((current) => current.id == category.id),
        );
      }
    } catch (error) {
      // 删除失败时明确告知「分类仍保留」，并保留列表原样。
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('删除分类失败，分类仍保留：$error')));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 分类管理页布局：顶栏新建入口 + 分类列表。
  ///
  /// 提交进行中禁止返回，避免持久化未结束时页面先被关掉、反馈丢失。
  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_busy,
    child: Scaffold(
      appBar: AppBar(
        title: const Text('打卡分类管理'),
        actions: <Widget>[
          // 顶栏新建入口：忙碌时禁用。
          IconButton(
            tooltip: '新建分类',
            onPressed: _busy ? null : _edit,
            icon: const Icon(Icons.add),
          ),
        ],
      ),
      body: Column(
        children: <Widget>[
          // 顶部口径：分类只有一层；删除分类不删项目和历史。
          const Padding(
            padding: EdgeInsets.all(16),
            child: Text('分类仅一层，项目也可未分类。删除分类不会删除项目或历史。'),
          ),
          // 提交中的细进度条。
          if (_busy) const LinearProgressIndicator(),
          Expanded(
            // 两种正文：空列表引导 / 分类列表。
            child: _categories.isEmpty
                ? const Center(child: Text('暂无自定义分类，点击右上角新建'))
                : ListView.builder(
                    itemCount: _categories.length,
                    itemBuilder: (context, index) {
                      final category = _categories[index];
                      return ListTile(
                        // key 用分类 ID：改名后不会错配成别的行。
                        key: ValueKey<int>(category.id),
                        leading: const Icon(Icons.folder_outlined),
                        title: Text(category.name),
                        trailing: Wrap(
                          children: <Widget>[
                            // 重命名入口。
                            IconButton(
                              tooltip: '重命名分类',
                              onPressed: _busy ? null : () => _edit(category),
                              icon: const Icon(Icons.edit_outlined),
                            ),
                            // 删除分类（项目移到未分类，不删项目和记录）。
                            IconButton(
                              tooltip: '删除分类并移至未分类',
                              onPressed: _busy ? null : () => _delete(category),
                              icon: const Icon(Icons.delete_outline),
                            ),
                          ],
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    ),
  );
}
// #endregion

// #region 失败保留输入的名称表单
class _CategoryNameDialog extends StatefulWidget {
  /// 构造：category 为空表示新建，onSave 由父页提供事务回调。
  const _CategoryNameDialog({this.category, required this.onSave});

  /// 要改名的分类；null 表示新建。
  final CheckinCategory? category;

  /// 保存回调：父页在这里等事务；抛错则表示未提交成功。
  final Future<void> Function(String name) onSave;

  /// 创建名称表单状态；输入与保存状态都活在下面那个 State 里。
  @override
  State<_CategoryNameDialog> createState() => _CategoryNameDialogState();
}

/// 分类名称表单的状态：一个输入控制器 + 保存状态 + 错误提示。
///
/// 失败时**保留输入**并留在弹窗里，用户可以修改后重试；
/// 这是「名称弹窗」类组件统一的行为约定。
class _CategoryNameDialogState extends State<_CategoryNameDialog> {
  // 名称输入控制器、保存中标志与错误提示。
  late final TextEditingController _controller;
  bool _saving = false;
  String? _error;

  /// 首帧前按原分类名预填；新建时为空。
  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.category?.name ?? '');
  }

  /// 释放输入控制器；等退场动画结束后再释放，避免弹窗读到已释放的控制器。
  @override
  void dispose() {
    // 退场动画结束后再释放，避免对话框读取已释放控制器。
    _controller.dispose();
    super.dispose();
  }

  /// 保存分类名：规范化 → 提交 → 成功退场 / 失败留窗。
  ///
  /// 名称先过 `normalizeCheckinCategoryName`（去空白等），
  /// 真正的重名校验由仓库事务负责，不在这里靠前端猜测。
  Future<void> _save() async {
    // 正在保存时不重复提交。
    if (_saving) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final name = normalizeCheckinCategoryName(_controller.text);
      await widget.onSave(name);
      // 只有父页确认提交成功才关闭弹窗。
      if (mounted) Navigator.pop(context);
    } catch (error) {
      // 失败保留输入与原值，用户可直接改了重试。
      if (mounted) setState(() => _error = '尚未保存，输入已保留：$error');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  /// 名称表单布局：标题 + 名称输入（含同名提示）+ 取消/保存。
  ///
  /// 保存进行中用 PopScope 拦住返回，避免事务未完成就丢掉反馈。
  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_saving,
    child: AlertDialog(
      title: Text(widget.category == null ? '新建打卡分类' : '重命名打卡分类'),
      content: SizedBox(
        width: 400,
        // 小屏和键盘弹出时允许滚动，错误反馈仍留在原输入附近。
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              // 展示已确认的同名规则，提交仍由事务复核，不靠此提示替代真实校验。
              TextField(
                controller: _controller,
                enabled: !_saving,
                autofocus: true,
                decoration: const InputDecoration(
                  labelText: '分类名称',
                  helperText: '首尾空白会移除，同名分类不能重复；重命名可保留自己的原名。',
                  helperMaxLines: 3,
                ),
              ),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: Text(
                    _error!,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: _saving ? null : () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: _saving ? null : _save,
          child: Text(_saving ? '保存中…' : '保存'),
        ),
      ],
    ),
  );
}
// #endregion
