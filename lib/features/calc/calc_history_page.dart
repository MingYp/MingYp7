// ─────────────────────────────────────────────────────────────
// 文件：lib/features/calc/calc_history_page.dart
// 职责：列出最近100条计算历史，可点选回填、编辑用途备注及确认清空。
// 对外入口：CalcHistoryPage（返回被选中的记录，交给计算器页回填）。
// 取舍：全量历史单独成页，而不是把 100 条塞进计算器页底部——键盘区常驻时
//       长列表会挤压主要操作；备注独立提交，不修改算式、结果或记录时间。
// ─────────────────────────────────────────────────────────────

import 'dart:async';

import 'package:flutter/material.dart';

import 'calc_history_domain.dart';
import 'calc_history_repository.dart';
import 'calc_saved_page.dart';

// #region 页面
/// 计算历史页；点击一条记录后带着它返回。
class CalcHistoryPage extends StatefulWidget {
  /// 独立历史路由保留算式回填行为，备注不参与计算器求值。
  const CalcHistoryPage({super.key});

  /// 创建历史页状态；历史列表快照与加载状态都活在下面那个 State 里。
  @override
  State<CalcHistoryPage> createState() => _CalcHistoryPageState();
}

/// 计算历史页的状态：读取、清空列表，并支持点一条带回计算器。
///
/// 列表上限由仓库统一保证（最近 100 条），页面不自己裁剪。
class _CalcHistoryPageState extends State<CalcHistoryPage> {
  List<CalcHistoryEntry> _entries = const <CalcHistoryEntry>[];
  bool _loading = true;
  bool _busy = false;
  // 读取失败时给出原因，页面仍可清空或返回。
  String? _error;

  /// 首帧后读取一次历史列表。
  @override
  void initState() {
    super.initState();
    unawaited(_reload());
  }

  /// 读取原排序的最近历史，读取失败明确提示而不显示成没有记录。
  Future<void> _reload() async {
    // 只读查询也有完整错误边界，失败保留存储原状供重试。
    try {
      final List<CalcHistoryEntry> entries = await CalcHistoryRepository.list();
      // 路由离开后不更新已销毁的历史列表。
      if (!mounted) return;
      // 成功后一起发布正文和备注，不能混用两份快照。
      setState(() {
        _entries = entries;
        _loading = false;
        _error = null;
      });
    } catch (error) {
      // 已离页就不再显示本页读取错误。
      if (!mounted) return;
      // 失败保留重试入口，不冒充记录已经清空。
      setState(() {
        _loading = false;
        _error = '读取历史失败：$error';
      });
    }
  }

  /// 编辑备注期间锁住清空与回填，保存失败留在表单保留输入。
  Future<void> _editNote(CalcHistoryEntry entry) async {
    // 一个列表同时只允许一个修改流程，避免清空与备注提交交错。
    if (_busy || _loading) return;
    // 路由准备阶段即上锁，不依赖下一帧按钮禁用才防止重入。
    setState(() => _busy = true);
    // 路由创建错误由本页反馈，保存错误由弹窗保留原输入。
    try {
      final changed = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (_) => _HistoryNoteEditor(entry: entry),
      );
      // 只有提交成功才回读，不因取消备注编辑改变历史排序。
      if (mounted && changed == true) await _reload();
    } catch (error) {
      // 弹窗未打开不等于备注已保存，历史快照保持原样。
      // 弹窗创建异常与库写入失败分开，写入错误仍由表单保留。
      if (mounted)
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('备注入口未打开：$error')));
    } finally {
      // 成功、取消和失败均释放本页操作锁。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 清空需二次确认，整个确认与写入过程互斥，不与备注写入并发。
  /// 从历史快照主动收藏，普通历史后来清空或裁剪不会删除独立计算单。
  Future<void> _saveEntry(CalcHistoryEntry entry) async {
    // 收藏表单与备注、清空互斥，避免同一次输入重复保存。
    if (_busy || _loading || _error != null) return;
    // 打开收藏表单期间占住历史页操作锁，连点不会重复收藏同一条历史。
    setState(() => _busy = true);
    // 等待独立收藏表单的真实返回，取消不当作已收藏，最后统一释放锁。
    try {
      final stored = await showSaveCalculation(
        context,
        expression: entry.expression,
        result: entry.result,
        initialNote: entry.note,
      );
      // 只有数据库完成收藏才反馈成功，取消不改变普通历史。
      if (mounted && stored == true)
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('已收藏为独立计算单，不随历史裁剪')));
    } finally {
      // 表单退出后恢复原历史交互，不重排历史或改变备注时间。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 清空需二次确认，整个确认与写入过程互斥，不与备注写入并发。
  Future<void> _clear() async {
    // 首次查询或其他操作期间不打开清空流程。
    if (_busy || _loading) return;
    // 从确认开始锁住列表，取消时也会在finally统一释放。
    setState(() => _busy = true);
    // 只有确认结果为true才删除；异常保留原记录供重试。
    try {
      final bool? confirmed = await showDialog<bool>(
        context: context,
        builder: (BuildContext dialogContext) => AlertDialog(
          title: const Text('清空计算历史？'),
          content: const Text('全部历史记录会被删除，且无法恢复。'),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: Theme.of(dialogContext).colorScheme.error,
              ),
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('清空'),
            ),
          ],
        ),
      );
      // 用户没有明确确认就不删除，路由已销毁也不继续写库。
      if (confirmed != true || !mounted) return;
      await CalcHistoryRepository.clear();
      // 只更新仍存活的页面，不用迟到写入结果访问context。
      if (!mounted) return;
      // 清空成功才显示空列表，同时清除此前的读取错误。
      setState(() {
        _entries = const <CalcHistoryEntry>[];
        _error = null;
      });
    } catch (error) {
      // 清空失败保留原记录，不把删除失败显示成空历史。
      // 数据库失败保留原列表，不能先画出清空成功。
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('清空失败：$error')));
    } finally {
      // 取消确认、写入失败和成功都允许用户继续操作。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 历史页布局：顶栏清空入口 + 列表正文。
  ///
  /// 空列表时禁用清空按钮，避免发出一个「删 0 条」的无意义请求。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return PopScope(
      canPop: !_busy,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('计算历史'),
          actions: <Widget>[
            IconButton(
              tooltip: '清空历史',
              onPressed: _busy || _loading || _entries.isEmpty ? null : _clear,
              icon: const Icon(Icons.delete_sweep_outlined),
            ),
          ],
        ),
        body: SafeArea(child: _body(theme)),
      ),
    );
  }

  /// 正文分三种状态：加载中 / 读取失败（可重试）/ 有数据或空。
  ///
  /// 失败态给重试而不是显示空列表：
  /// 「没有历史」和「读不到历史」对用户是两件事。
  Widget _body(ThemeData theme) {
    // 首次加载：整页转圈。
    if (_loading) return const Center(child: CircularProgressIndicator());
    final String? error = _error;
    // 读取失败：显示原因与「重试」，不把失败显示成空列表。
    if (error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Text(error, textAlign: TextAlign.center),
              const SizedBox(height: 12),
              FilledButton.tonal(
                onPressed: _busy
                    ? null
                    : () {
                        // 重试前先切回加载态，避免用户以为点了没反应。
                        setState(() => _loading = true);
                        unawaited(_reload());
                      },
                child: const Text('重试'),
              ),
            ],
          ),
        ),
      );
    }
    // 空历史：显示引导文案，说明记录从哪来、上限多少。
    if (_entries.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(
                Icons.history,
                size: 48,
                color: theme.colorScheme.onSurfaceVariant,
              ),
              const SizedBox(height: 12),
              Text('还没有计算记录', style: theme.textTheme.titleMedium),
              const SizedBox(height: 4),
              Text(
                '在计算器里按等号算出的结果会保存在这里，最多保留最近 100 条。',
                textAlign: TextAlign.center,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      );
    }
    // 正常列表：一条记录一行，点开带回计算器。
    return ListView.separated(
      padding: const EdgeInsets.symmetric(vertical: 8),
      itemCount: _entries.length,
      separatorBuilder: (_, _) => const Divider(height: 1, indent: 16),
      itemBuilder: (BuildContext context, int index) {
        final CalcHistoryEntry entry = _entries[index];
        return ListTile(
          // 点一条就带着它回到计算器页并回填算式。
          onTap: _busy ? null : () => Navigator.of(context).pop(entry),
          title: Text(
            entry.expression,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
          subtitle: Text(
            '= ${entry.result} · ${entry.timeLabel}${entry.note.isEmpty ? '' : '\n${entry.note}'}',
            maxLines: 4,
            overflow: TextOverflow.ellipsis,
          ),
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              IconButton(
                tooltip: '收藏重要计算单',
                onPressed: _busy ? null : () => _saveEntry(entry),
                icon: const Icon(Icons.bookmark_add_outlined),
              ),
              IconButton(
                tooltip: entry.note.isEmpty ? '添加用途备注' : '编辑用途备注',
                onPressed: _busy ? null : () => _editNote(entry),
                icon: const Icon(Icons.edit_note_outlined),
              ),
            ],
          ),
        );
      },
    );
  }
}
// #endregion

/// 控制器由弹窗State持有，关闭动画完成后自动释放，不提前释放输入对象。
class _HistoryNoteEditor extends StatefulWidget {
  /// 只用稳定历史身份写备注，算式和结果是不可修改的核对上下文。
  const _HistoryNoteEditor({required this.entry});
  final CalcHistoryEntry entry;

  /// 每次打开独立编辑草稿，取消不会修改历史行。
  @override
  State<_HistoryNoteEditor> createState() => _HistoryNoteEditorState();
}

class _HistoryNoteEditorState extends State<_HistoryNoteEditor> {
  late final TextEditingController _note = TextEditingController(
    text: widget.entry.note,
  );
  bool _saving = false;
  String? _error;

  /// 单列更新成功才关闭；记录已裁剪或写入失败时保留原输入。
  Future<void> _save() async {
    // 保存期间忽略重复提交，避免并发覆盖同一备注。
    if (_saving) return;
    // 明确发布提交态并清旧错误，输入不会重建。
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await CalcHistoryRepository.updateNote(widget.entry.id, _note.text);
      // 真正保存后再关闭并让历史列表回读，清空文本即删除备注而非历史。
      if (mounted) Navigator.pop(context, true);
    } catch (error) {
      // 写备注失败保留当前输入，允许用户修正后重试。
      // 失败保留表单与备注，允许用户修改或取消，不假报保存成功。
      if (mounted) setState(() => _error = '备注未保存：$error');
    } finally {
      // 关闭中的弹窗不重复写状态，未关闭时恢复输入。
      if (mounted) setState(() => _saving = false);
    }
  }

  /// 输入资源随路由真正卸载释放，不跨弹窗复用。
  @override
  void dispose() {
    _note.dispose();
    super.dispose();
  }

  /// 算式仅供核对，备注支持多行和清空，提交中阻止返回。
  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_saving,
    child: AlertDialog(
      title: const Text('计算用途备注'),
      content: SizedBox(
        width: 440,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text('${widget.entry.expression}\n= ${widget.entry.result}'),
              const SizedBox(height: 16),
              TextField(
                controller: _note,
                enabled: !_saving,
                autofocus: true,
                minLines: 2,
                maxLines: 6,
                decoration: const InputDecoration(labelText: '用途备注（可留空）'),
              ),
              // 实际写入失败才显示错误，不能用关闭弹窗掩盖未保存状态。
              if (_error != null)
                Text(
                  _error!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _saving ? null : () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton.icon(
          onPressed: _saving ? null : _save,
          icon: const Icon(Icons.save_outlined),
          label: const Text('保存'),
        ),
      ],
    ),
  );
}
