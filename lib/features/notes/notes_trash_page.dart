// ─────────────────────────────────────────────────────────────
// 职责：笔记手动回收站，提供只读预览、ID 多选恢复/彻底删除及确认清空。
// 对外入口：NotesTrashPage；主列表进入，返回后主列表独立读取完整快照。
// 取舍：回收站从不自动过期；恢复保留原图片/标签/分类，彻底删除只处理选中 ID，
// 清空则明确作用于执行时全部回收站。筛选与刷新清选，读取失败禁止写入。
// 提交和刷新分开报告，不将已永久删除但刷新失败误报为可以重复提交。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import '../../theme/app_widgets.dart';
import 'note_detail_page.dart';
import 'notes_catalog_page.dart';
import 'notes_domain.dart';
// 模型直接依赖纯层；仓库仅引入副作用入口，不借兼容导出隐式提供数据类型。
import 'notes_repository.dart' show NotesRepository;

// #region 回收站状态
/// 独立手动回收站页面，普通点击只读预览，不允许编辑已删除的笔记。
class NotesTrashPage extends StatefulWidget {
  /// 不接受主页面快照，确保恢复或永久删除前已成功读取当前回收站。
  const NotesTrashPage({super.key});

  /// 创建回收站页状态；快照、筛选与选区都活在下面那个 State 里。
  @override
  State<NotesTrashPage> createState() => _NotesTrashPageState();
}

/// 回收站页的状态：只读预览、恢复、永久删除与筛选。
///
/// 与普通列表最大的不同：**回收站里的笔记不可编辑**，
/// 普通点击只做只读预览。这是刻意的——已删除的内容不该还能改。
class _NotesTrashPageState extends State<NotesTrashPage> {
  // 搜索输入与三类筛选条件。
  final TextEditingController _search = TextEditingController();
  NotesSnapshot? _snapshot;
  String _keyword = '';
  String? _tag;
  int? _folderId;
  bool _unfiledOnly = false;

  // 选区只包含明确勾选的 ID；隐藏筛选项不保留在选区里。
  final Set<int> _selected = <int>{};
  bool _selecting = false;
  bool _loading = true;
  bool _busy = false;
  int _revision = 0;
  String? _error;
  String? _notice;

  /// 是否允许写操作：有快照、不在加载、没有正在执行、且没有读取错误。
  bool get _writable =>
      _snapshot != null && !_loading && !_busy && _error == null;

  /// 是否允许改筛选条件：比可写宽松，没有读取错误即可。
  bool get _filterable => _snapshot != null && !_loading && !_busy;

  // 使用与主列表相同的纯筛选，但只返回回收站并按删除时间稳定排序。
  List<Note> get _visible => _snapshot == null
      ? <Note>[]
      : filterNotes(
          _snapshot!.notes,
          keyword: _keyword,
          tag: _tag,
          folderId: _folderId,
          unfiledOnly: _unfiledOnly,
          deletedOnly: true,
        );

  /// 首帧后读取一次回收站快照。
  @override
  void initState() {
    super.initState();
    _reload();
  }

  /// 释放搜索控制器；它由本 State 创建，必须自己释放。
  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  // 刷新只读取，不重放恢复或永久删除；最新请求才能替换页面快照。
  Future<void> _reload({String? committed}) async {
    if (!mounted) return;
    // 换代：并发刷新时只有最后一次的结果能落到界面上。
    final int revision = ++_revision;
    setState(() {
      _loading = true;
      // 刷新即清空选区并退出批量模式：可见集合换了，旧选区不该保留。
      _selected.clear();
      _selecting = false;
      if (committed != null) _notice = committed;
    });
    try {
      final NotesSnapshot snapshot = await NotesRepository.loadSnapshot();
      // 过期结果或页面已销毁：丢弃。
      if (!mounted || revision != _revision) return;
      setState(() {
        _snapshot = snapshot;
        _error = null;
        // 之前选的标签可能已被删：失效就退回「全部标签」。
        if (_tag != null &&
            !snapshot.tags.any((NoteTag tag) => tag.name == _tag)) {
          _tag = null;
        }
        // 之前选的文件夹可能已被删：失效就退回「全部文件夹」。
        if (_folderId != null &&
            !snapshot.folders.any(
              (NoteFolder folder) => folder.id == _folderId,
            )) {
          _folderId = null;
          _unfiledOnly = false;
        }
      });
    } catch (error) {
      // 同样要先确认这是最新一次请求的错误，旧错误不能盖掉新结果。
      if (!mounted || revision != _revision) return;
      setState(
        // 区分「读取失败」与「操作已提交但刷新失败」：后者不能引导用户重复操作。
        () => _error = committed == null
            ? '回收站读取失败：$error'
            : '操作已提交，但回收站刷新失败：$error',
      );
    } finally {
      // 只有最新请求才有资格结束加载态。
      if (mounted && revision == _revision) {
        setState(() => _loading = false);
      }
    }
  }

  // 确认期间锁住导航和目标，避免退出页面后父列表先于事务完成刷新。
  Future<void> _flow(Future<void> Function() action) async {
    if (!_writable) return;
    setState(() => _busy = true);
    try {
      await action();
    } catch (error) {
      if (mounted) setState(() => _notice = '操作未完成：$error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 提交一次写操作，成功后重新读取回收站。
  ///
  /// 只捕获提交阶段的异常：提交失败提示「操作未提交」；
  /// 提交成功但刷新失败由 `_reload(committed:)` 报成「已提交但刷新失败」，
  /// 两者必须区分，否则用户会重复恢复或重复删除。
  Future<void> _commit(Future<void> Function() action, String success) async {
    try {
      await action();
    } catch (error) {
      if (mounted) setState(() => _notice = '操作未提交：$error');
      return;
    }
    if (mounted) await _reload(committed: success);
  }

  // 任何筛选变化清选；保留批量模式让用户明确重新选择，不默认选中新结果。
  /// 改筛选条件并清空选区。
  ///
  /// 清选是安全要求：筛选一变，可见集合就变了，
  /// 若保留旧选区，一次批量删除会波及用户当前看不到的笔记。
  void _filterChange(VoidCallback change) {
    if (!_filterable) return;
    setState(() {
      change();
      _selected.clear();
    });
  }

  /// 进入或退出批量选择模式；切换时都清空选区。
  void _toggleMode() {
    if (!_writable) return;
    setState(() {
      _selecting = !_selecting;
      _selected.clear();
    });
  }

  /// 切换某一篇的勾选状态（只在批量模式下有效）。
  void _toggleSelected(int id) {
    if (!_writable || !_selecting) return;
    setState(() {
      if (!_selected.add(id)) _selected.remove(id);
    });
  }

  /// 全选当前可见的笔记（只含此刻可见的那些）。
  ///
  /// 不做增量合并：每次全选都整体替换选区，
  /// 这样「全选」的语义始终是「当前看到的全部」，不会累积成看不见的集合。
  void _selectVisible(List<Note> visible) {
    if (!_writable || !_selecting) return;
    final List<int> ids = visible.map((Note note) => note.id).toList();
    setState(() {
      _selected
        ..clear()
        ..addAll(ids);
    });
  }
  // #endregion

  // #region 回收站操作
  Future<void> _preview(Note note) => _flow(() async {
    setState(() {
      _selected.clear();
      _selecting = false;
    });
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => NoteDetailPage(noteId: note.id, includeDeleted: true),
      ),
    );
    if (mounted) await _reload();
  });

  // 长按提供明确单篇动作；删除确认仍在动作执行层，不以菜单点击代替确认。
  Future<void> _itemMenu(Note note) => _flow(() async {
    final String? action = await showModalBottomSheet<String>(
      context: context,
      builder: (BuildContext sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            // 先显示是哪一篇的菜单（标题一行，超出省略）。
            ListTile(
              title: Text(
                note.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            // 三个动作：进入批量管理、恢复、彻底删除。
            ListTile(
              leading: const Icon(Icons.check_box_outlined),
              title: const Text('选择此篇并进入批量管理'),
              onTap: () => Navigator.pop(sheetContext, 'select'),
            ),
            // 恢复：单篇恢复不需要确认，由 _applyAction 直接提交。
            ListTile(
              leading: const Icon(Icons.restore_from_trash_outlined),
              title: const Text('恢复此篇'),
              onTap: () => Navigator.pop(sheetContext, 'restore'),
            ),
            // 彻底删除：仍要在 _applyAction 里经确认弹窗，菜单点击不算确认。
            ListTile(
              leading: const Icon(Icons.delete_forever_outlined),
              title: const Text('彻底删除此篇'),
              onTap: () => Navigator.pop(sheetContext, 'delete'),
            ),
          ],
        ),
      ),
    );
    // 取消菜单或页面已卸载：不做任何事。
    if (!mounted || action == null) return;
    // 「选择此篇」是客户端动作：进入批量模式并只勾选这一篇。
    if (action == 'select') {
      setState(() {
        _selecting = true;
        _selected
          ..clear()
          ..add(note.id);
      });
      return;
    }
    // 其余动作按单篇 ID 走与批量相同的实现。
    await _applyAction(action, <int>[note.id]);
  });

  // 按按钮时冻结 ID，即使确认弹窗经历异步也不按新筛选重新扩选。
  Future<void> _batchAction(String action) {
    final List<int> ids = List<int>.of(_selected, growable: false);
    if (ids.isEmpty) return Future<void>.value();
    return _flow(() => _applyAction(action, ids));
  }

  /// 执行恢复或永久删除；删除一定先确认。
  ///
  /// 恢复是无损操作，不弹确认；永久删除不可恢复，必须确认，
  /// 且文案要说明「只删选中的这些，不影响其它」。
  Future<void> _applyAction(String action, List<int> ids) async {
    // 没有目标就不做任何事。
    if (!mounted || ids.isEmpty) return;
    if (action == 'restore') {
      // 恢复：不弹确认，直接提交并提示保留了标签与文件夹归属。
      await _commit(
        () => NotesRepository.restoreMany(ids),
        '已恢复 ${ids.length} 篇笔记，保留原标签和当前文件夹归属。',
      );
      return;
    }
    if (action == 'delete') {
      // 永久删除：确认文案写明影响范围与不可恢复。
      final bool confirmed = await confirmNotesAction(
        context: context,
        title: '彻底删除 ${ids.length} 篇选中笔记？',
        message:
            '仅删除当前明确选中的回收站笔记及其正文、全部私有图片（含未引用图片）和标签关联。'
            '\n此操作不可恢复，不会删除未选中的其他笔记。',
        confirmLabel: '确认彻底删除',
        destructive: true,
      );
      // 用户取消就什么都不删。
      if (!mounted || !confirmed) return;
      await _commit(
        () => NotesRepository.permanentlyDeleteMany(ids),
        '已彻底删除 ${ids.length} 篇选中笔记，无法恢复。',
      );
    }
  }

  // 清空与选区删除严格分离：这里明确包含搜索/筛选隐藏项和执行时新增项。
  /// 清空整个回收站。
  ///
  /// 与「删除所选」是两个不同的入口，语义必须分开：
  /// 这里清的是**全部**回收站内容，包括当前搜索/筛选隐藏的、
  /// 以及确认期间新产生的删除。所以数量用 `deletedNotes` 全量，
  /// 不能用当前可见列表的长度。
  Future<void> _emptyTrash() => _flow(() async {
    final int count = _snapshot!.deletedNotes.length;
    if (count == 0) return;
    final bool confirmed = await confirmNotesAction(
      context: context,
      title: '清空整个回收站？',
      message:
          '当前快照共有 $count 篇回收站笔记。'
          '\n将永久删除执行时回收站中的全部笔记及其全部私有图片，包括搜索或筛选隐藏的记录。'
          '\n此操作不可恢复，活跃笔记不受影响。',
      confirmLabel: '确认清空全部',
      destructive: true,
    );
    if (!mounted || !confirmed) return;
    await _commit(NotesRepository.emptyTrash, '回收站已清空，删除无法恢复。');
  });

  /// 由文件夹 ID 取文件夹名；找不到时显示「未知文件夹」而不是猜。
  String _folderName(int? id) {
    if (id == null) return '未分类';
    for (final NoteFolder folder in _snapshot?.folders ?? <NoteFolder>[]) {
      if (folder.id == id) return folder.name;
    }
    return '未知文件夹';
  }
  // #endregion

  // #region 回收站界面
  /// 单篇回收站笔记卡片：选中时用强调色背景，点击预览、长按出单篇菜单。
  ///
  /// 卡片本身不提供编辑入口——回收站里的内容只读，
  /// 想改必须先恢复回主列表。
  @override
  Widget build(BuildContext context) {
    final List<Note> visible = _visible;
    final NotesSnapshot? snapshot = _snapshot;
    return PopScope<Object?>(
      canPop: !_selecting && !_busy,
      onPopInvokedWithResult: (bool didPop, Object? result) {
        if (!didPop && _selecting && !_busy) _toggleMode();
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text(_selecting ? '回收站已选 ${_selected.length} 篇' : '回收站'),
          actions: <Widget>[
            IconButton(
              tooltip: _selecting ? '退出批量管理' : '批量管理',
              onPressed: _writable ? _toggleMode : null,
              icon: Icon(_selecting ? Icons.close : Icons.checklist),
            ),
            IconButton(
              tooltip: '刷新回收站（清空选区）',
              onPressed: _loading || _busy ? null : () => _reload(),
              icon: const Icon(Icons.refresh),
            ),
          ],
        ),
        // 头部、筛选和批量操作都参与滚动，键盘/横屏不会压出负高度列表。
        body: CustomScrollView(
          slivers: <Widget>[
            SliverToBoxAdapter(
              child: Column(
                children: <Widget>[
                  // 页面级状态条：加载中 / 错误（可重试）/ 操作结果提示。
                  NotesOperationStatus(
                    loading: _loading,
                    error: _error,
                    notice: _notice,
                    onRetry: _loading || _busy ? null : () => _reload(),
                  ),
                  // 忙碌时顶部细进度条。
                  if (_busy) const LinearProgressIndicator(),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: <Widget>[
                        // 顶部口径说明：只手动清理、点击只读预览、恢复保留归属、彻底删除不可恢复。
                        const Text('只手动清理，不自动过期。点击只读预览；恢复保留标签和文件夹，彻底删除不可恢复。'),
                        // 两个批量入口：进入/退出批量模式、清空整个回收站。
                        Wrap(
                          spacing: 8,
                          children: <Widget>[
                            // 批量模式开关：切换时清空选区（见 _toggleMode）。
                            OutlinedButton.icon(
                              onPressed: _writable ? _toggleMode : null,
                              icon: const Icon(Icons.checklist),
                              label: Text(_selecting ? '退出批量' : '批量管理'),
                            ),
                            // 清空整个回收站：回收站为空时禁用；确认在 _emptyTrash 里。
                            OutlinedButton.icon(
                              onPressed:
                                  _writable &&
                                      (snapshot?.deletedNotes.isNotEmpty ??
                                          false)
                                  ? _emptyTrash
                                  : null,
                              icon: const Icon(Icons.delete_sweep_outlined),
                              label: const Text('清空整个回收站'),
                            ),
                          ],
                        ),
                        // 回收站内搜索：只匹配标题与正文；改搜索会清选。
                        TextField(
                          controller: _search,
                          enabled: _filterable,
                          onChanged: (String value) =>
                              _filterChange(() => _keyword = value),
                          decoration: InputDecoration(
                            hintText: '搜索回收站标题或正文',
                            isDense: true,
                            prefixIcon: const Icon(Icons.search),
                          suffixIcon: _keyword.isEmpty
                              ? null
                              : IconButton(
                                  // 清空搜索同时清掉选区，避免选区跨过滤条件残留。
                                  tooltip: '清空搜索并清选',
                                    onPressed: _filterable
                                        ? () => _filterChange(() {
                                            _search.clear();
                                            _keyword = '';
                                          })
                                        : null,
                                    icon: const Icon(Icons.close),
                                  ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  _filters(snapshot),
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 4,
                    ),
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: Text(
                        // 结果计数：匹配数 / 回收站总数；选择态下再提示筛选会清选。
                        '${visible.length} 篇匹配 / ${snapshot?.deletedNotes.length ?? 0} 篇回收站'
                        '${_selecting ? ' · 筛选或刷新会清选' : ''}',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ),
                  ),
                  // 进入批量模式时显示操作条。
                  if (_selecting) _selectionToolbar(visible),
                ],
              ),
            ),
            // 正文列表（或空态/加载态）。
            _noteSliver(visible),
          ],
        ),
      ),
    );
  }

  // 筛选区与笔记主页同一个样子：两个带下拉菜单的筛选片，放不下时自动换行，不在右侧被截断。
  Widget _filters(NotesSnapshot? snapshot) {
    final String folderChoice = _unfiledOnly
        ? 'unfiled'
        : (_folderId == null ? 'all' : 'id:$_folderId');
    // 外层 Column 默认把子项居中；筛选片要靠左排，与笔记主页和上方的搜索框左缘对齐。
    return Align(
      alignment: AlignmentDirectional.centerStart,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: Wrap(
          spacing: 8,
          runSpacing: 2,
          children: <Widget>[
            // 文件夹筛选：取值编码与主列表一致（all / unfiled / id:N）；
            // 任何选择变化都会清空选区。
            AppFilterChip<String>(
              tooltip: '筛选回收站文件夹（清空选区）',
              icon: Icons.folder_outlined,
              label: folderChoice == 'all'
                  ? '全部文件夹'
                  : folderChoice == 'unfiled'
                        ? '未分类'
                        : _folderName(_folderId),
              value: folderChoice,
              active: folderChoice != 'all',
              enabled: _filterable,
              choices: <(String, String)>[
                // 全部 / 未分类 / 各文件夹。
                ('all', '全部文件夹'),
                ('unfiled', '未分类'),
                for (final NoteFolder folder
                    in snapshot?.folders ?? <NoteFolder>[])
                  ('id:${folder.id}', folder.name),
              ],
              onSelected: (String value) => _filterChange(() {
                // 解析编码：unfiled 置未分类标志；id:N 取 ID；其余视为全部。
                _unfiledOnly = value == 'unfiled';
                _folderId = value.startsWith('id:')
                    ? int.parse(value.substring(3))
                    : null;
              }),
            ),
            // 标签筛选：每项后面跟的是「回收站里的数量」（deletedCount），
            // 与主列表的 activeCount 不同。
            AppFilterChip<String>(
              tooltip: '筛选回收站标签（清空选区）',
              icon: Icons.label_outline,
              label: _tag ?? '全部标签',
              value: _tag ?? '',
              active: _tag != null,
              enabled: _filterable,
              choices: <(String, String)>[
                // 空串代表「全部标签」。
                ('', '全部标签'),
                for (final NoteTag tag in snapshot?.tags ?? <NoteTag>[])
                  (tag.name, '${tag.name} · ${tag.deletedCount}'),
              ],
              onSelected: (String value) =>
                  // 空串映射回 null（不筛）。
                  _filterChange(() => _tag = value.isEmpty ? null : value),
            ),
          ],
        ),
      ),
    );
  }

  /// 批量操作条：全选当前结果、清空选区、恢复、彻底删除、清空回收站。
  ///
  /// 所有按钮都要求「可写 + 有选中项」。全选只作用于**当前可见**的结果，
  /// 按钮文字里直接标出数量，避免用户以为选的是整个回收站。
  Widget _selectionToolbar(List<Note> visible) {
    // 有选中项且可写，才能执行恢复或删除。
    final bool canAct = _writable && _selected.isNotEmpty;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Wrap(
        spacing: 8,
        children: <Widget>[
          TextButton(
            onPressed: _writable && visible.isNotEmpty
                ? () => _selectVisible(visible)
                : null,
            child: Text('全选当前结果（${visible.length}）'),
          ),
          TextButton(
            onPressed: canAct ? () => setState(() => _selected.clear()) : null,
            child: const Text('清空选区'),
          ),
          OutlinedButton.icon(
            onPressed: canAct ? () => _batchAction('restore') : null,
            icon: const Icon(Icons.restore_from_trash_outlined),
            label: const Text('恢复选中'),
          ),
          OutlinedButton.icon(
            onPressed: canAct ? () => _batchAction('delete') : null,
            icon: const Icon(Icons.delete_forever_outlined),
            label: const Text('彻底删除选中'),
          ),
        ],
      ),
    );
  }

  /// 回收站列表的 sliver：加载中 / 读取失败 / 空 / 无匹配 / 正常列表 五种状态。
  ///
  /// 「回收站为空」与「没有匹配」必须区分显示：
  /// 前者说明真的没有删除过东西，后者只是当前筛选没命中，
  /// 让用户以为回收站空了会很困惑。
  Widget _noteSliver(List<Note> visible) {
    // 还没有快照时只能显示加载或失败提示。
    if (_snapshot == null) {
      return SliverFillRemaining(
        hasScrollBody: false,
        child: Center(child: Text(_loading ? '正在读取回收站…' : '回收站读取失败，请重试')),
      );
    }
    if (visible.isEmpty) {
      return SliverFillRemaining(
        hasScrollBody: false,
        child: Center(
          // 区分「回收站本来为空」与「筛选没命中」。
          child: Text(_snapshot!.deletedNotes.isEmpty ? '回收站为空' : '没有匹配的回收站笔记'),
        ),
      );
    }
    return SliverPadding(
      padding: const EdgeInsets.all(12),
      sliver: SliverList(
        delegate: SliverChildBuilderDelegate((BuildContext context, int index) {
          final Note note = visible[index];
          return _TrashNoteCard(
            key: ValueKey<int>(note.id),
            note: note,
            folderName: _folderName(note.folderId),
            selecting: _selecting,
            selected: _selected.contains(note.id),
            onTap: !_writable
                ? null
                : () {
                    if (_selecting) {
                      _toggleSelected(note.id);
                    } else {
                      _preview(note);
                    }
                  },
            onLongPress: !_writable
                ? null
                : () {
                    if (_selecting) {
                      _toggleSelected(note.id);
                    } else {
                      _itemMenu(note);
                    }
                  },
          );
        }, childCount: visible.length),
      ),
    );
  }
  // #endregion
}

// #region 回收站卡片
// 仅展示摘要与删除时间，编辑操作始终不在回收站暴露。
class _TrashNoteCard extends StatelessWidget {
  const _TrashNoteCard({
    super.key,
    required this.note,
    required this.folderName,
    required this.selecting,
    required this.selected,
    required this.onTap,
    required this.onLongPress,
  });

  final Note note;
  final String folderName;
  final bool selecting;
  final bool selected;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;

  // deletedAt 按契约仅在回收站非空，保留防御占位避免意外模型导致界面崩溃。
  String get _deletedLabel {
    final DateTime? date = note.deletedAt?.toLocal();
    if (date == null) return '删除时间未知';
    String two(int value) => value.toString().padLeft(2, '0');
    return '${date.year}-${two(date.month)}-${two(date.day)} '
        '${two(date.hour)}:${two(date.minute)}';
  }

  /// 单篇回收站笔记卡片：选中时用强调色背景，点击预览、长按出单篇菜单。
  ///
  /// 卡片本身不提供编辑入口——回收站里的内容只读，
  /// 想改必须先恢复回主列表。
  @override
  Widget build(BuildContext context) {
    return Card(
      // 选中项用次容器色；其余用主题默认卡片色。
      color: selected ? Theme.of(context).colorScheme.secondaryContainer : null,
      child: InkWell(
        onTap: onTap,
        onLongPress: onLongPress,
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              // 选择态在最左显示复选框，点击与整卡走同一回调。
              if (selecting)
                Checkbox(
                  value: selected,
                  onChanged: onTap == null ? null : (_) => onTap!(),
                ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    // 标题：一行，超出省略（点开只读预览能看全文）。
                    Text(
                      note.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    const SizedBox(height: 4),
                    // 摘要：读取失败用错误色提示（可进预览重试）；空正文直接说明；
                    // 正常情况取正文摘录。
                    if (note.contentError != null)
                      Text(
                        '正文读取失败，可进入只读预览重试。',
                        style: TextStyle(
                          color: Theme.of(context).colorScheme.error,
                        ),
                      )
                    else
                      Text(
                        note.content.trim().isEmpty
                            ? '空正文'
                            : extractExcerpt(note.content),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    const SizedBox(height: 6),
                    // 元信息：所在文件夹 + 移入回收站的时间。
                    Text(
                      '$folderName · 移入回收站 $_deletedLabel',
                      style: Theme.of(context).textTheme.labelSmall,
                    ),
                    // 标签：全部列出（回收站卡片不折叠，最多一行省略靠外层截断）。
                    if (note.tags.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: Text(
                          note.tags.map((String tag) => '#$tag').join('  '),
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
// #endregion
