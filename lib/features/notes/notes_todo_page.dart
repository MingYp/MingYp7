// 职责：跨笔记未完成待办总览与可靠原文定位；对外入口NotesTodoPage。
// 取舍：按需扫描已保存正文，不另建任务库；原文变更后要求刷新，不按重复文字猜位置。
import 'dart:async';

import 'package:flutter/material.dart';

import 'note_detail_page.dart';
import 'note_editor_page.dart';
import 'notes_repository.dart';
import 'notes_task_domain.dart';
import 'notes_todo_domain.dart';

/// 独立总览入口，不继承主列表的文件夹、标签或分页范围。
class NotesTodoPage extends StatefulWidget {
  /// 总览不接收正文快照，每次显式刷新都从所属仓库重新读取。
  const NotesTodoPage({super.key});

  /// 扫描代次使离页、停止和重新刷新都能作废尚未返回的批次。
  @override
  State<NotesTodoPage> createState() => _NotesTodoPageState();
}

class _NotesTodoPageState extends State<NotesTodoPage> {
  final _search = TextEditingController();
  final List<NotesTodo> _items = [];
  final List<String> _problems = [];
  int _revision = 0, _scanned = 0, _unmapped = 0;
  bool _loading = false, _complete = false, _opening = false;
  String? _error;

  /// 初次进入才扫描，不让笔记首页为未使用的总览提前读取全部正文。
  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  /// 清理控制器并废弃请求，取消后的批次不得继续扫描下一页。
  @override
  void dispose() {
    _revision++;
    _search.dispose();
    super.dispose();
  }

  /// 小批扫描发布进度；失败与用户停止均保留“未完成扫描”的明确状态。
  Future<void> _load() async {
    final revision = ++_revision;
    // 新扫描清除旧结果，避免前后两份笔记版本混成貌似完整的列表。
    setState(() {
      _loading = true;
      _complete = false;
      _error = null;
      _items.clear();
      _problems.clear();
      _scanned = 0;
      _unmapped = 0;
    });
    int afterId = 0;
    try {
      // 每个批次单独入所属仓库队列，其他笔记写入不会被整库扫描长期占住。
      while (mounted && revision == _revision) {
        final batch = await NotesRepository.loadTodoBatch(afterId: afterId);
        // 停止、离页或刷新后丢弃旧批次，不能重复累计数量。
        if (!mounted || revision != _revision) return;
        // 每批摘要与失败计数同时发布，用户看到的扫描进度对应同一批原文。
        setState(() {
          _items.addAll(batch.items);
          _problems.addAll(batch.problems);
          _scanned += batch.scanned;
          _unmapped += batch.unmapped;
        });
        // 仓库实际到达末页才报告扫描完成，正文错误仍另外展示。
        if (!batch.hasMore) {
          // 仓库确认到末页才标扫描完成，不把一个已读批次当作全库结果。
          setState(() {
            _loading = false;
            _complete = true;
          });
          return;
        }
        afterId = batch.lastId;
      }
    } catch (_) {
      // 批次失败保留已读内容，但不能把部分结果显示成全量总览。
      if (mounted && revision == _revision)
        // 扫描中断保留部分结果并标明失败，用户可继续查看而不会误认已经扫完。
        setState(() {
          _loading = false;
          _error = '扫描中断，当前为部分结果，请刷新重试。';
        });
    }
  }

  /// 用户停止只作废后续读取，已完成部分保持可查看且明确不代表全部。
  void _stop() {
    _revision++;
    // 停止后保留当前摘要但取消完整资格，后续迟到批次已由代次作废。
    setState(() {
      _loading = false;
      _complete = false;
    });
  }

  /// 先结束扫描再定位原文，返回后重扫以反映在原笔记完成或修改的状态。
  Future<void> _open(NotesTodo todo) async {
    // 防止重复打开同一目标，来源版本由定位页再按真实正文复核。
    if (_opening) return;
    // 扫描期间打开条目会冻结当前部分，不能继续在后台改变用户选择的范围。
    if (_loading) _stop();
    // 原文定位期间锁住导航，连点不叠加多个全文视图。
    setState(() => _opening = true);
    // 等待来源页返回后重扫，原笔记的勾选或编辑结果必须重新反映到总览。
    try {
      await Navigator.of(context).push<void>(
        MaterialPageRoute(builder: (_) => _NotesTodoSourcePage(todo: todo)),
      );
      // 从预览勾选或编辑回来后重新扫描，不能继续展示旧的未完成状态。
      if (mounted) await _load();
    } finally {
      // 路由已销毁时不再释放旧State锁。
      if (mounted) setState(() => _opening = false);
    }
  }

  /// 汇总、局部筛选与异常说明共用一个滚动区，窄屏不会被固定控件挤满。
  @override
  Widget build(BuildContext context) {
    final query = _search.text.trim().toLowerCase();
    final visible = _items
        .where(
          (item) =>
              query.isEmpty ||
              item.noteTitle.toLowerCase().contains(query) ||
              item.label.toLowerCase().contains(query),
        )
        .toList();
    return Scaffold(
      appBar: AppBar(
        title: const Text('未完成待办总览'),
        actions: [
          IconButton(
            tooltip: '重新扫描',
            onPressed: _loading || _opening ? null : _load,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: ListView.builder(
        itemCount: visible.length + 1,
        itemBuilder: (context, index) {
          // 首行容纳控制、说明与进度，任何屏幕高度均可滚动查看。
          if (index == 0)
            return Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    '只汇总已保存且可可靠定位的未完成待办。点条目定位原文，再进入预览勾选或编辑。刷新期间若笔记有变更，请以打开时重新读取的正文为准。',
                  ),
                  TextField(
                    controller: _search,
                    onChanged: (_) {
                      // 筛选只作用于已扫描摘要，不因逐字输入反复读取所有正文。
                      setState(() {});
                    },
                    decoration: const InputDecoration(
                      labelText: '筛选待办文字或笔记名',
                      prefixIcon: Icon(Icons.search),
                    ),
                  ),
                  Text(
                    '已扫描 $_scanned 篇 · ${_items.length} 项未完成 · ${_complete ? '扫描已结束' : '当前为部分结果'}',
                  ),
                  // 耗时扫描可停止，不用退出模块才能取消后续批次。
                  if (_loading)
                    Row(
                      children: [
                        const Expanded(child: LinearProgressIndicator()),
                        TextButton(onPressed: _stop, child: const Text('停止扫描')),
                      ],
                    ),
                  // 读取和映射失败不能用空结果隐藏，数量与具体身份分别说明。
                  if (_error != null) Text(_error!),
                  // 无法可靠映射的数量单独说明，不能按重复文字猜位置并伪造可定位条目。
                  if (_unmapped > 0)
                    Text('另有 $_unmapped 个复选框无法可靠映射原文，未列入可定位总览，请在原笔记查看。'),
                  // 读取失败提供可展开清单，不用零待办掩盖漏读的笔记。
                  if (_problems.isNotEmpty)
                    ExpansionTile(
                      title: Text('${_problems.length} 篇正文未能读取'),
                      children: [
                        // 每篇失败来源单列以便用户核对，正文内容不附加到错误摘要里。
                        for (final problem in _problems)
                          ListTile(title: Text(problem)),
                      ],
                    ),
                  // 只有完成扫描且没有读取错误时才给明确空态，避免误导任务已全部完成。
                  if (!_loading && visible.isEmpty)
                    Text(
                      _complete && _error == null && _problems.isEmpty
                          ? (query.isEmpty ? '没有找到可定位的未完成待办' : '当前筛选没有结果')
                          : '当前已读部分没有匹配项，可刷新重新扫描',
                    ),
                ],
              ),
            );
          final todo = visible[index - 1];
          final DateTime now = DateTime.now();
          final String? dueLabel = notesTodoDueLabel(todo.dueDate, now);
          // 重复待办额外算出下一次到期日，帮助用户判断下一次什么时候交。
          final DateTime? nextDue = notesTodoNextOccurrence(
            dueDate: todo.dueDate,
            repeatLabel: todo.repeatLabel,
            today: now,
          );
          final List<String> meta = <String>[
            '${todo.noteTitle} · 第${todo.lineNumber}行',
            // 有截止日期时展示日期与相对今天的状态（过期/今天/还有几天）。
            if (todo.dueDate != null)
              '截止 ${todo.dueDate}${dueLabel == null ? '' : '（$dueLabel）'}',
            // 重复规则展示为「每天重复」等，并附下一次到期日。
            if (todo.repeatLabel != null)
              '${todo.repeatLabel}重复${nextDue == null ? '' : ' · 下次 ${nextDue.toIso8601String().substring(0, 10)}'}',
            // 重要待办在副标题与图标上同时强调，便于快速扫读。
            if (todo.important) '重要',
          ];
          return ListTile(
            leading: Icon(
              todo.important ? Icons.priority_high : Icons.check_box_outline_blank,
              color: todo.important ? Colors.red.shade700 : null,
            ),
            title: Text(todo.label),
            subtitle: Text(meta.join(' · ')),
            trailing: const Icon(Icons.chevron_right),
            onTap: _opening ? null : () => _open(todo),
          );
        },
      ),
    );
  }
}

/// 使用只读原文的真实布局定位待办，不估算Markdown渲染高度或重复文字位置。
class _NotesTodoSourcePage extends StatefulWidget {
  /// 位置携带来源版本，打开时若已变化则要求返回刷新。
  const _NotesTodoSourcePage({required this.todo});
  final NotesTodo todo;

  /// 原文控制器与读取状态独立持有，离页后不保留私人全文快照。
  @override
  State<_NotesTodoSourcePage> createState() => _NotesTodoSourcePageState();
}

class _NotesTodoSourcePageState extends State<_NotesTodoSourcePage> {
  final _text = TextEditingController();
  final _field = GlobalKey();
  String? _error;
  bool _loading = true, _opening = false;

  /// 挂载后重新读取所属笔记，不拿总览摘要当成完整原文。
  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  /// 释放全文及选区控制器，避免总览页面常驻全部打开过的笔记内容。
  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  /// 版本、待办状态和UTF16位置全部一致才高亮，变化后明确回到最新笔记查看。
  Future<void> _load() async {
    // 重新读取并核对原文版本后才定位，异常只展示原因而不修改任务标记。
    try {
      final todo = widget.todo;
      final note = await NotesRepository.getById(todo.noteId);
      // 异步读取完成时仅发布给仍存在的路由。
      if (!mounted) return;
      // 删除或读失败都不能显示一篇空白原文。
      if (note == null || note.contentError != null)
        throw StateError('原笔记无法读取或已移入回收站，请返回刷新。');
      final valid =
          note.updatedAt.millisecondsSinceEpoch == todo.updatedAt &&
          todo.lineEnd <= note.content.length &&
          notesTaskMarkers(note.content)
              .whereType<NotesTaskMarker>()
              .any((marker) => marker.offset == todo.offset && !marker.checked);
      // 原文有更新时不猜测相同文字，仍可通过按钮打开最新预览。
      if (!valid) throw StateError('原笔记已变化，无法沿用旧位置。请打开最新笔记，或返回总览刷新。');
      _text.value = TextEditingValue(
        text: note.content,
        selection: TextSelection(
          baseOffset: todo.lineStart,
          extentOffset: todo.lineEnd,
        ),
      );
      // 只读全文和选区就绪后结束加载，再交真实布局完成滚动定位。
      setState(() => _loading = false);
      WidgetsBinding.instance.addPostFrameCallback((_) => _reveal());
    } catch (error) {
      // 原文错误与位置失效都明确展示，不产生任何写入。
      if (mounted)
        // 定位失效展示错误并保留原笔记入口，不能高亮一个猜测的旧位置。
        setState(() {
          _loading = false;
          _error = error.toString();
        });
    }
  }

  /// 由EditableText的真实排版滚动到选区，不随字号、折行或屏幕高度估算像素。
  void _reveal() {
    // 字段未挂载或读取失败时不尝试滚动其他控件。
    if (!mounted || _error != null || _field.currentContext == null) return;

    /// 只在当前只读原文字段内寻找公开编辑状态，避免误操作其他输入框。
    void reveal(Element element) {
      // 找到真实字段后使用源选区完成定位，保持只读且不唤起键盘。
      if (element is StatefulElement && element.state is EditableTextState) {
        (element.state as EditableTextState).bringIntoView(
          _text.selection.base,
        );
        return;
      }
      element.visitChildElements(reveal);
    }

    _field.currentContext!.visitChildElements(reveal);
  }

  /// 预览勾选与正文编辑继续走原入口，返回总览时统一重新扫描。
  Future<void> _openOriginal({required bool edit}) async {
    // 重复点击不叠加多个编辑器，原业务的保存与返回锁保持原样。
    if (_opening) return;
    // 进入原笔记前独占导航，预览与编辑不会同时压入两份路由。
    setState(() => _opening = true);
    // 原工具返回后关闭旧定位页，让父总览重新读取实际未完成状态。
    try {
      await Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => edit
              ? NoteEditorPage(noteId: widget.todo.noteId)
              : NoteDetailPage(noteId: widget.todo.noteId),
        ),
      );
      // 关闭定位页后父总览重扫，避免继续显示刚刚已经完成的条目。
      if (mounted) Navigator.pop(context);
    } finally {
      // 路由销毁前的返回动画仍可存在State，锁由实际挂载状态决定。
      if (mounted) setState(() => _opening = false);
    }
  }

  /// 高亮原文与入口说明分开，定位页本身始终只读。
  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(widget.todo.noteTitle)),
    body: Column(
      children: [
        const Padding(
          padding: EdgeInsets.all(12),
          child: Text('原文定位（只读）：高亮所选待办行。完成事项请进入笔记预览勾选。'),
        ),
        Expanded(
          child: _loading
              ? const Center(child: CircularProgressIndicator())
              : _error != null
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Text(_error!),
                  ),
                )
              : TextField(
                  key: _field,
                  controller: _text,
                  readOnly: true,
                  expands: true,
                  minLines: null,
                  maxLines: null,
                  textAlignVertical: TextAlignVertical.top,
                  decoration: const InputDecoration(
                    contentPadding: EdgeInsets.all(16),
                    border: InputBorder.none,
                  ),
                ),
        ),
        SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Wrap(
              spacing: 8,
              children: [
                FilledButton.icon(
                  onPressed: _loading || _opening
                      ? null
                      : () => _openOriginal(edit: false),
                  icon: const Icon(Icons.visibility_outlined),
                  label: const Text('打开笔记预览 / 勾选'),
                ),
                OutlinedButton.icon(
                  onPressed: _loading || _opening
                      ? null
                      : () => _openOriginal(edit: true),
                  icon: const Icon(Icons.edit_outlined),
                  label: const Text('编辑原笔记'),
                ),
              ],
            ),
          ),
        ),
      ],
    ),
  );
}
