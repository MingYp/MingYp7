// ─────────────────────────────────────────────────────────────
// 文件职责：收支常用模板的管理与使用，提供新增、编辑、删除及预填记账入口。
// 对外入口：showLedgerTemplateManager；等待管理页返回，由主页面刷新自己的快照。
// 意图与取舍：模板与流水身份彻底分开，使用先重读快照再进入原收支表单；
// 不生成自动流水、不存日期、不自动替代停用关联。写入/刷新共用锁，刷新失败禁写。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import 'ledger_domain.dart';
import 'ledger_entry_editor.dart';
import 'ledger_repository.dart';

// #region 导航与局部快照
/// 打开可发现的模板管理和使用页；调用方返回后应刷新账本，以包含存为模板的变化。
Future<void> showLedgerTemplateManager({
  required BuildContext context,
  required LedgerSnapshot snapshot,
}) async {
  await Navigator.of(context).push<void>(
    MaterialPageRoute<void>(builder: (_) => _TemplatesPage(snapshot: snapshot)),
  );
}

// 管理页只依赖本模块的模型、仓库和表单，不反向依赖记账主页面。
class _TemplatesPage extends StatefulWidget {
  /// 构造：snapshot 是记账主页传入的当前快照，本页会在此基础上自行刷新。
  const _TemplatesPage({required this.snapshot});

  /// 进入本页时的记账快照；之后每次操作前都会重读，不长期依赖它的新鲜度。
  final LedgerSnapshot snapshot;

  /// 创建模板管理状态；快照副本与操作锁都活在下面那个 State 里。
  @override
  State<_TemplatesPage> createState() => _TemplatesPageState();
}

/// 记账模板管理页的状态：列出模板，并支持使用、编辑、删除。
///
/// 与其它管理页一致的规矩：每次写操作前先重读最新快照，
/// 用稳定 ID 定位模板；读取失败时保留旧列表但关闭写入口。
class _TemplatesPageState extends State<_TemplatesPage> {
  // 本页自己的快照副本、操作锁与读取错误。
  late LedgerSnapshot _snapshot;
  bool _busy = false;
  String? _loadError;

  /// 首帧前用传入的快照初始化（不额外查库）。
  @override
  void initState() {
    super.initState();
    _snapshot = widget.snapshot;
  }

  // 确保每次操作只使用同一份新快照，读取失败保留旧列表但不允许继续修改。
  Future<void> _readLatest() async {
    final LedgerSnapshot latest = await LedgerRepository.loadSnapshot();
  if (!mounted) return;
  // 模板管理页自己读最新快照，页面还在才落地并清掉旧错误。
  setState(() {
      _snapshot = latest;
      _loadError = null;
    });
  }

  /// 手动刷新：重新读取最新快照，失败时保留旧列表并显示错误。
  Future<void> _refresh() async {
    // 已有操作在进行时不并发刷新。
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await _readLatest();
    } catch (error) {
      if (mounted) setState(() => _loadError = '读取失败，仍显示旧快照：$error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  // 以稳定模板 ID 在最新快照中定位，不拿旧模板字段覆盖已经修改或删除的模板。
  LedgerTemplate _latestTemplate(int id) {
    for (final LedgerTemplate template in _snapshot.templates) {
      if (template.id == id) return template;
    }
    throw StateError('此模板已不存在，请刷新后重新选择。');
  }

  // 使用与编辑都先读取停用状态；后续写事务仍会复核，抵御页面打开后的关联变化。
  Future<void> _open({LedgerTemplate? template, bool use = false}) async {
    if (_busy || _loadError != null) return;
    setState(() => _busy = true);
    bool committed = false;
    String? savedDate;
    bool opening = false;
    try {
      await _readLatest();
      if (!mounted) return;
      final LedgerTemplate? latest = template == null
          ? null
          : _latestTemplate(template.id);
      opening = true;
      if (use && latest != null) {
        savedDate = await showLedgerEntryEditor(
          context: context,
          snapshot: _snapshot,
          draft: latest.toDraft(),
        );
        committed = savedDate != null;
      } else {
        committed =
            await showLedgerTemplateEditor(
              context: context,
              snapshot: _snapshot,
              template: latest,
            ) ==
            true;
      }
      if (!mounted) return;
      // 即使流水表单取消，也可能明确存过模板；返回后一律读取，不能丢掉该变化。
      await _readLatest();
      if (!mounted || !committed) return;
      _message(savedDate == null ? '模板已保存，流水未改变' : '账目已手动保存到 $savedDate');
    } catch (error) {
      if (!mounted) return;
      if (committed) {
        setState(
          () => _loadError =
              '${savedDate == null ? '模板' : '账目'}已保存，但列表刷新失败：$error。请先重试读取。',
        );
      } else {
        // 读前或读后失败必须禁写；子表单已自行处理保存失败并保留输入。
        setState(
          () =>
              _loadError = '${opening ? '操作或返回后读取' : '读取最新模板'}失败：$error。请重试读取。',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  // 删除先确认且只删模板；取消不写，提交成功与随后读取失败分开反馈。
  Future<void> _delete(LedgerTemplate template) async {
    if (_busy || _loadError != null) return;
    setState(() => _busy = true);
    bool committed = false;
    try {
      // 确认框要说清「只删模板、不动流水」：这是用户最担心的事。
      final bool? confirmed = await showDialog<bool>(
        context: context,
        builder: (BuildContext dialogContext) => AlertDialog(
          title: const Text('删除这个模板？'),
          content: Text(
            '${_title(template)}\n\n只删除常用模板，不会删除或修改任何已保存流水、账户或预算。此操作不可撤销。',
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('删除模板'),
            ),
          ],
        ),
      );
      // 取消或页面已卸载都不写，也不给成功提示。
      if (!mounted || confirmed != true) return;
      await LedgerRepository.deleteTemplate(template.id);
      // 标记已提交：之后若刷新失败，提示语要说成「已删除但刷新失败」。
      committed = true;
      await _readLatest();
      if (mounted) _message('模板已删除，流水未改变');
    } catch (error) {
      if (!mounted) return;
      // 两阶段区分：删除本身失败 / 已删除但后续读取失败。
      if (committed) {
        setState(() => _loadError = '模板已删除，但列表刷新失败：$error。请先重试读取。');
      } else {
        _message('删除模板失败：$error');
      }
    } finally {
      // 无论成败都解锁，让用户能重试或继续操作。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 页面内轻提示；页面已销毁时静默丢弃。
  void _message(String text) =>
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  // #endregion

  // #region 清单与失效关联说明
  // 展示档案当前名称，同时明确保留失效 ID 的事实，不用首个分类/账户伪装成原关联。
  String _categoryName(LedgerTemplate template) {
    for (final LedgerCategory category in _snapshot.categories) {
      if (category.id == template.categoryId) {
        if (category.type != template.type) {
          return '${category.name}（类型失效，需重新选择）';
        }
        return '${category.name}${category.isArchived ? '（已停用，需重新选择）' : ''}';
      }
    }
    return '分类已失效（需重新选择）';
  }

  /// 取模板的账户名；未分配、已停用、已失效三种情况分别给出说明。
  ///
  /// 失效时绝不拿第一个账户冒充原关联——那会让用户以为模板还挂在原账户上。
  String _accountName(LedgerTemplate template) {
    if (template.accountId == null) return '未分配账户';
    for (final LedgerAccount account in _snapshot.accounts) {
      if (account.id == template.accountId) {
        return '${account.name}${account.isArchived ? '（已停用，需重新选择）' : ''}';
      }
    }
    return '账户已失效（需重新选择）';
  }

  /// 模板列表项的主标题：类型 + 分类名（分类名里已含失效提示）。
  String _title(LedgerTemplate template) =>
      '${template.type == 0 ? '支出' : '收入'} · ${_categoryName(template)}';

  /// 模板页布局：模板列表 + 刷新入口；写入过程中禁止返回。
  ///
  /// 只要有一次读取失败（`_loadError`）就整体关闭操作入口，
  /// 用户必须先刷新成功才能继续使用或编辑，避免基于过期快照写入。
  @override
  Widget build(BuildContext context) {
    final bool enabled = !_busy && _loadError == null;
    return PopScope(
      canPop: !_busy,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('常用收支模板'),
          actions: <Widget>[
            IconButton(
              tooltip: '刷新模板',
              onPressed: _busy ? null : _refresh,
              icon: const Icon(Icons.refresh),
            ),
          ],
        ),
        body: Column(
          children: <Widget>[
            // 忙碌时给一条细进度条。
            if (_busy) const LinearProgressIndicator(),
            // 读取失败横幅：保留旧列表但提示可能已过期，并可重试。
            if (_loadError != null)
              Padding(
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      _loadError!,
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                    TextButton.icon(
                      onPressed: _busy ? null : _refresh,
                      icon: const Icon(Icons.refresh),
                      label: const Text('重试读取'),
                    ),
                  ],
                ),
              ),
            Expanded(
              // 下拉刷新与顶栏刷新按钮效果相同。
              child: RefreshIndicator(
                onRefresh: _refresh,
                child: ListView(
                  physics: const AlwaysScrollableScrollPhysics(),
                  padding: const EdgeInsets.fromLTRB(16, 16, 16, 32),
                  children: <Widget>[
                    // 顶部说明：模板只是预填表单，不会自动生成流水。
                    const Text(
                      '模板只支持收入和支出。使用会预填原记账表单，日期设为当天；可修改后手动保存，不自动生成流水。金额可以留空。',
                    ),
                    const SizedBox(height: 16),
                    // 新增入口：不可写时禁用。
                    Align(
                      alignment: Alignment.centerLeft,
                      child: FilledButton.icon(
                        onPressed: enabled ? () => _open() : null,
                        icon: const Icon(Icons.add),
                        label: const Text('新增模板'),
                      ),
                    ),
                    const SizedBox(height: 16),
                    // 模板为空时说明入口在哪里（新增 + 记账时「存为模板」）。
                    if (_snapshot.templates.isEmpty)
                      const Padding(
                        padding: EdgeInsets.symmetric(vertical: 24),
                        child: Text('还没有模板。可在此新增，也可在新增或编辑账目时点击“存为模板”，不会提交该流水。'),
                      ),
                    for (final LedgerTemplate template in _snapshot.templates)
                      Card(
                        child: Padding(
                          padding: const EdgeInsets.all(12),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: <Widget>[
                              // 标题：收支类型 + 分类（含失效提示）。
                              Text(
                                _title(template),
                                style: Theme.of(context).textTheme.titleMedium,
                              ),
                              const SizedBox(height: 8),
                              // 副标题：账户 + 金额（未设则说明使用时填）。
                              Text(
                                '${_accountName(template)} · ${template.amountCents == null ? '金额留空，使用时填写' : '¥${centsToDisplay(template.amountCents!)}'}',
                              ),
                              if (template.note.isNotEmpty) ...<Widget>[
                                const SizedBox(height: 6),
                                Text(template.note),
                              ],
                              const SizedBox(height: 8),
                              // 三个动作：使用并填表 / 编辑模板 / 删除模板。
                              Wrap(
                                spacing: 8,
                                runSpacing: 4,
                                children: <Widget>[
                                  // 使用：预填记账表单，日期设为当天，仍需手动保存。
                                  FilledButton.tonalIcon(
                                    onPressed: enabled
                                        ? () => _open(
                                            template: template,
                                            use: true,
                                          )
                                        : null,
                                    icon: const Icon(Icons.edit_note),
                                    label: const Text('使用并填表'),
                                  ),
                                  // 编辑：只改模板本身，不影响已保存的流水。
                                  TextButton.icon(
                                    onPressed: enabled
                                        ? () => _open(template: template)
                                        : null,
                                    icon: const Icon(Icons.edit_outlined),
                                    label: const Text('编辑模板'),
                                  ),
                                  // 删除：需确认，且只删模板不动流水。
                                  TextButton.icon(
                                    onPressed: enabled
                                        ? () => _delete(template)
                                        : null,
                                    icon: const Icon(Icons.delete_outline),
                                    label: const Text('删除模板'),
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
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
  // #endregion
}
