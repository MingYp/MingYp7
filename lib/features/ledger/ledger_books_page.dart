// ─────────────────────────────────────────────────────────────
// 文件：lib/features/ledger/ledger_books_page.dart
// 职责：账本管理页：新建、重命名、删除账本，以及把某账本的流水整体迁移到别的账本。
// 对外入口：LedgerBooksPage。
// 取舍：账本名称是用户识别分组的主要依据，重名一律拒绝；默认账本不可删除；
//       账本下有流水时不允许直接删除，必须先整体迁移，避免历史流水失去归属。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import 'ledger_domain.dart';
import 'ledger_repository.dart';

/// 账本管理页。
class LedgerBooksPage extends StatefulWidget {
  /// 构造：无参数，账本列表由本页读取。
  const LedgerBooksPage({super.key});

  /// 创建账本管理页状态。
  @override
  State<LedgerBooksPage> createState() => _LedgerBooksPageState();
}

/// 账本管理页状态：账本列表、加载状态与错误提示。
class _LedgerBooksPageState extends State<LedgerBooksPage> {
  List<LedgerBook> _books = const <LedgerBook>[];
  bool _loading = true;
  bool _busy = false;
  String? _error;

  /// 首帧读取账本列表。
  @override
  void initState() {
    super.initState();
    // 首次读取在首帧后触发，读取期间的失败由页面显示错误文案。
    _load();
  }

  /// 读取账本列表；失败时保留上次结果并显示原因。
  Future<void> _load() async {
    try { // 读取账本失败时保留旧列表
      final List<LedgerBook> books = await LedgerRepository.listBooks();
      // 读取期间页面可能已关闭，此时不再更新 State。
      if (!mounted) return;
      setState(() { // 读成功后发布账本列表
        _books = books;
        _loading = false;
        _error = null;
      });
    } catch (error) {
      // 读取失败时保留旧列表，避免用户看到空页面以为账本都没了。
      if (mounted) {
        setState(() { // 读取失败发布错误提示
          _loading = false;
          _error = '读取账本失败：$error';
        });
      }
    }
  }

  /// 新建账本：输入名称后写入仓库，成功后刷新列表。
  Future<void> _create() async {
    if (_busy) return; // 忙时不重复新建账本
    final String? name = await _askName(context, title: '新建账本');
    // 用户取消时不新建任何账本。
    if (name == null || !mounted) return;
    setState(() => _busy = true); // 新建期间锁定按钮
    try { // 新建失败只提示原因
      await LedgerRepository.createBook(name);
      await _load();
      if (mounted) _message('已新建账本「$name」'); // 新建成功后提示名称
    } catch (error) {
      // 新建失败只提示原因，账本列表保持不变。
      if (mounted) _message('新建账本失败：$error');
    } finally {
      // 无论成败都释放忙状态。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 重命名账本：输入新名称后写入仓库。
  Future<void> _rename(LedgerBook book) async {
    if (_busy) return; // 忙时不重复重命名
    final String? name = await _askName(
      context,
      title: '重命名账本',
      initial: book.name,
    );
    // 取消或名称未变时不提交。
    if (name == null || name.trim() == book.name || !mounted) return;
    setState(() => _busy = true); // 重命名期间锁定按钮
    try { // 重命名失败保留原名称
      await LedgerRepository.renameBook(book.id, name);
      await _load();
      if (mounted) _message('已重命名为「$name」'); // 重命名成功后提示
    } catch (error) {
      // 重命名失败保留原名称。
      if (mounted) _message('重命名失败：$error');
    } finally {
      // 无论成败都释放忙状态。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 删除账本：默认账本直接提示；有流水时引导先迁移。
  Future<void> _delete(LedgerBook book) async {
    if (_busy) return;
    // 默认账本不可删除，避免旧流水失去归属。
    if (book.id == 1) {
      _message('默认账本不能删除');
      return;
    }
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: Text('删除账本「${book.name}」？'),
        content: const Text('若该账本下还有流水，需要先把流水迁移到其它账本才能删除。'),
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
    // 取消删除时不做任何改动。
    if (confirmed != true || !mounted) return;
    setState(() => _busy = true); // 删除期间锁定按钮
    try { // 删除失败或仍有流水时提示
      await LedgerRepository.deleteBook(book.id);
      await _load();
      if (mounted) _message('已删除账本「${book.name}」'); // 删除成功后提示
    } catch (error) {
      // 删除失败（如仍有流水）时提示原因，并提供迁移入口。
      if (mounted) {
        _message('$error');
        await _offerMigration(book);
      }
    } finally {
      // 无论成败都释放忙状态。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 账本仍有流水时，提供整体迁移到其它账本的入口。
  Future<void> _offerMigration(LedgerBook book) async {
    if (!mounted) return; // 页面已关闭时不再提示迁移
    final List<LedgerBook> targets = <LedgerBook>[
      for (final LedgerBook item in _books) // 列出可作为迁移目标的账本
        if (item.id != book.id && !item.isArchived) item, // 排除自身与已停用账本
    ];
    // 没有可迁移的目标账本时不再提示。
    if (targets.isEmpty) return;
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: const Text('把流水迁移到别的账本？'),
        content: Text(
          '将「${book.name}」下的全部流水迁移到：\n'
          '${targets.map((LedgerBook item) => item.name).join('、')}',
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('迁移'),
          ),
        ],
      ),
    );
    // 用户取消迁移时保持原状。
    if (confirmed != true || !mounted) return;
    setState(() => _busy = true); // 迁移期间锁定按钮
    try { // 迁移失败保留原归属
      await LedgerRepository.moveEntriesToBook(book.id, targets.first.id);
      await _load();
      if (mounted) { // 迁移成功后提示目标账本
        _message('已把「${book.name}」的流水迁移到「${targets.first.name}」');
      }
    } catch (error) {
      // 迁移失败时保留原归属并提示原因。
      if (mounted) _message('迁移失败：$error');
    } finally {
      // 无论成败都释放忙状态。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 弹出名称输入框；取消时返回 null。
  Future<String?> _askName(
    BuildContext context, {
    required String title,
    String initial = '',
  }) async {
    final TextEditingController controller = TextEditingController(text: initial);
    final String? result = await showDialog<String>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: Text(title),
        content: TextField(
          controller: controller,
          autofocus: true,
          maxLength: 20,
          decoration: const InputDecoration(
            labelText: '账本名称',
            hintText: '例如：生活、工作、旅行',
          ),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(controller.text),
            child: const Text('确定'),
          ),
        ],
      ),
    );
    // 弹窗关闭后释放输入控制器。
    controller.dispose();
    return result;
  }

  /// 轻提示：统一走本页 ScaffoldMessenger，避免跨路由消息残留。
  void _message(String text) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  /// 页面布局：账本列表 + 新建按钮 + 说明文案。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(title: const Text('账本管理')),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.all(16),
              children: <Widget>[
                const Text(
                  '一个账本就是一个记账分组（例如生活、工作、旅行）。切换账本后，'
                  '流水、月度总览与报表都只统计该账本；账户余额仍按真实资金计算。',
                  style: TextStyle(fontSize: 12),
                ),
                const SizedBox(height: 12),
                for (final LedgerBook book in _books) // 逐个账本渲染管理条目
                  Card(
                    margin: const EdgeInsets.only(bottom: 8),
                    child: ListTile(
                      leading: const Icon(Icons.book_outlined),
                      title: Text(book.name),
                      subtitle: Text(
                        book.id == 1 ? '默认账本（不可删除）' : '可重命名或删除',
                        style: theme.textTheme.bodySmall,
                      ),
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          IconButton(
                            tooltip: '重命名',
                            onPressed: _busy ? null : () => _rename(book),
                            icon: const Icon(Icons.drive_file_rename_outline),
                          ),
                          IconButton(
                            tooltip: '删除',
                            onPressed: _busy || book.id == 1
                                ? null
                                : () => _delete(book),
                            icon: const Icon(Icons.delete_outline),
                          ),
                        ],
                      ),
                    ),
                  ),
                const SizedBox(height: 8),
                FilledButton.icon(
                  onPressed: _busy ? null : _create,
                  icon: const Icon(Icons.add),
                  label: const Text('新建账本'),
                ),
                // 有错误时显示原因，便于用户知道刚才的操作没生效。
                if (_error != null) ...<Widget>[
                  const SizedBox(height: 12),
                  Text(
                    _error!,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.error,
                    ),
                  ),
                ],
              ],
            ),
    );
  }
}
