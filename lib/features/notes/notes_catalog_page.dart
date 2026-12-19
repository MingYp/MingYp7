// ─────────────────────────────────────────────────────────────
// 职责：单层文件夹与标签管理，以及笔记模块共用的确认/选择/状态界面。
// 对外入口：NotesCatalogPage、confirmNotesAction、chooseNotesFolder、
// chooseNotesTags、NotesOperationStatus；主列表与回收站复用交互避免文案分歧。
// 取舍：计数来自一致快照并包含回收站；提交成功和刷新失败分开报告，
// 旧快照只供查看，重新读取成功前禁止任何写入。管理不直接接触数据库。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import 'notes_domain.dart';
import 'notes_editor_domain.dart';
// 模型直接依赖纯层；仓库仅引入副作用入口，不借兼容导出隐式提供数据类型。
import 'notes_repository.dart' show NotesRepository;

// #region 共用交互
/// 危险操作统一要求明确确认，避免把取消或关闭弹窗理解成授权。
Future<bool> confirmNotesAction({
  required BuildContext context,
  required String title,
  required String message,
  String confirmLabel = '确认',
  bool destructive = false,
}) async {
  final bool? confirmed = await showDialog<bool>(
    context: context,
    builder: (BuildContext dialogContext) => AlertDialog(
      // 分类名称可能很长，确认内容可滚动但确认按钮保持可达。
      scrollable: true,
      title: Text(title),
      content: Text(message),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.pop(dialogContext, false),
          child: const Text('取消'),
        ),
        TextButton(
          style: destructive
              ? TextButton.styleFrom(
                  foregroundColor: Theme.of(dialogContext).colorScheme.error,
                )
              : null,
          onPressed: () => Navigator.pop(dialogContext, true),
          child: Text(confirmLabel),
        ),
      ],
    ),
  );
  return confirmed == true;
}

/// 用对象包装可空文件夹 ID，让「未分类」与用户取消有不同返回值。
class NotesFolderChoice {
  /// 文件夹为 null 表示明确移回未分类，不表示取消。
  const NotesFolderChoice(this.folderId);

  /// 目标单层文件夹；未分类不需要虚构数据库 ID。
  final int? folderId;
}

/// 只允许从快照选择已有文件夹，仓库会在事务中再次复核目标有效性。
Future<NotesFolderChoice?> chooseNotesFolder({
  required BuildContext context,
  required List<NoteFolder> folders,
}) {
  return showModalBottomSheet<NotesFolderChoice>(
    context: context,
    isScrollControlled: true,
    builder: (BuildContext sheetContext) => SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(sheetContext).height * 0.7,
        ),
        child: ListView(
          shrinkWrap: true,
          children: <Widget>[
            const ListTile(title: Text('选择目标文件夹')),
            ListTile(
              leading: const Icon(Icons.folder_off_outlined),
              title: const Text('未分类'),
              onTap: () =>
                  Navigator.pop(sheetContext, const NotesFolderChoice(null)),
            ),
            for (final NoteFolder folder in folders)
              ListTile(
                leading: const Icon(Icons.folder_outlined),
                title: Text(folder.name),
                onTap: () =>
                    Navigator.pop(sheetContext, NotesFolderChoice(folder.id)),
              ),
          ],
        ),
      ),
    ),
  );
}

/// 批量加减标签只返回明确选择的名字；新增标签允许手填，不默认全选。
Future<List<String>?> chooseNotesTags({
  required BuildContext context,
  required List<NoteTag> tags,
  required bool add,
}) {
  return showDialog<List<String>>(
    context: context,
    builder: (_) => _NotesTagsDialog(tags: tags, add: add),
  );
}

// 标签临时选择属于弹窗，不污染主列表的笔记 ID 选区。
class _NotesTagsDialog extends StatefulWidget {
  /// 构造：tags 是可选已有标签，add 为 true 表示批量添加、false 表示批量移除。
  const _NotesTagsDialog({required this.tags, required this.add});

  /// 已有的全部标签，作为可勾选的目标。
  final List<NoteTag> tags;

  /// 操作方向：true 添加、false 移除。两者的提示语与按钮文案都不同。
  final bool add;

  /// 创建标签弹窗状态；勾选集与新标签输入都活在下面那个 State 里。
  @override
  State<_NotesTagsDialog> createState() => _NotesTagsDialogState();
}

/// 批量标签弹窗的状态：已选标签集合 + 手输新标签。
///
/// 为什么已选标签要「解析成文本再解析回来」：已有标签名里可能含空格或逗号，
/// 直接拼接会被解析器拆坏。所以先用 formatNotesEditorTags 无损转义，
/// 再和手输内容一起交给同一个解析器，保证两条来源用同一套语法。
class _NotesTagsDialogState extends State<_NotesTagsDialog> {
  // 已有标签先无损转义再与手填输入一同解析，含空格/逗号的名称不能被拆坏。
  final TextEditingController _names = TextEditingController();
  final Set<String> _selected = <String>{};

  /// 把「已勾选的标签」与「手输的新标签」合并解析成一个结果。
  NotesEditorTags get _parsed => parseNotesEditorTags(
    <String>[
      formatNotesEditorTags(_selected),
      if (widget.add) _names.text,
    ].join(' '),
  );

  /// 解析成功后取出的标签名列表。
  List<String> get _result => _parsed.tags.toList(growable: false);

  /// 释放输入控制器；它由本 State 创建，必须自己释放。
  /// 释放输入控制器；它由本 State 创建，必须自己释放。
  @override
  void dispose() {
    _names.dispose();
    super.dispose();
  }

  /// 弹窗布局：说明 + 已有标签勾选片 +（添加时）新标签输入框 + 取消/确认。
  ///
  /// 确认按钮在「解析出错」或「结果为空」时禁用：
  /// 空结果提交等于什么都没做，而出错的结果更不该写进数据库。
  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      // 标题按模式区分：批量添加还是批量移除。
      title: Text(widget.add ? '批量添加标签' : '批量移除标签'),
      content: SizedBox(
        width: 440,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              // 顶部说明：添加只增不删原有标签；移除只是解绑，不删标签本身。
              Text(
                widget.add
                    ? '只给已选笔记添加这些标签，原有标签保留。'
                    : '只解绑已选笔记上的这些标签，不删除标签或其他笔记。',
              ),
              const SizedBox(height: 12),
              // 没有已有标签时给一句空态提示，避免下面一片空白。
              if (widget.tags.isEmpty) const Text('暂无已有标签'),
              // 已有标签：用 FilterChip 平铺，可多选。
              Wrap(
                spacing: 6,
                runSpacing: 4,
                children: <Widget>[
                  for (final NoteTag tag in widget.tags)
                    FilterChip(
                      label: Text(tag.name),
                      selected: _selected.contains(tag.name),
                      // 勾选加入选区，取消勾选从选区移除。
                      onSelected: (bool value) => setState(() {
                        if (value) {
                          _selected.add(tag.name);
                        } else {
                          _selected.remove(tag.name);
                        }
                      }),
                    ),
                ],
              ),
              // 只有「添加」模式才需要输入新标签：移除只能移除已存在的。
              if (widget.add) ...<Widget>[
                const SizedBox(height: 12),
                TextField(
                  controller: _names,
                  // 输入就重新解析：错误与结果都实时反映到界面状态。
                  onChanged: (_) => setState(() {}),
                  decoration: InputDecoration(
                    labelText: '新标签（空格或逗号分隔）',
                    helperText:
                        '含空格或逗号的单个名称用双引号，如 "项目 A"；'
                        '名称中的双引号和反斜线可用反斜线转义。',
                    helperMaxLines: 4,
                    errorText: _parsed.error,
                    border: const OutlineInputBorder(),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: <Widget>[
        // 取消：不回传值（调用方视为放弃）。
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        // 确认：解析出错或结果为空时禁用——空提交没有意义，错误结果更不能写库。
        FilledButton(
          onPressed: _parsed.error != null || _result.isEmpty
              ? null
              : () => Navigator.pop(context, List<String>.of(_result)),
          child: Text(widget.add ? '添加所选标签' : '移除所选标签'),
        ),
      ],
    );
  }
}

/// 持续展示读取/提交结果，刷新失败不会将已提交操作误报为失败重试。
class NotesOperationStatus extends StatelessWidget {
  /// 提示区共用视觉与重试入口，使三页的禁写边界保持一致。
  const NotesOperationStatus({
    super.key,
    required this.loading,
    required this.error,
    required this.notice,
    required this.onRetry,
  });

  /// 是否正在读取最新快照；加载期间不能基于旧快照修改。
  final bool loading;

  /// 当前快照读取错误，非空时明确显示禁写状态。
  final String? error;

  /// 操作已提交或未提交的反馈，与读取错误分列展示。
  final String? notice;

  /// 只重读数据，不会重放上一次提交。
  final VoidCallback? onRetry;

  /// 状态区布局：加载条 + 操作反馈 + 读取错误（含重试）。
  ///
  /// 三者分开显示的原因：读取错误和「操作已提交」是两种完全不同的状态，
  /// 混在一起会让用户以为刚保存的内容丢了。
  @override
  Widget build(BuildContext context) {
    // 三种状态都没有时整块不占位，避免页面顶部留出空白。
    if (!loading && error == null && notice == null) {
      return const SizedBox.shrink();
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          // 加载中：一条细进度条。
          if (loading) const LinearProgressIndicator(),
          // 操作结果提示（如「已保存」）用次要文字色，不抢错误的位置。
          if (notice != null)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                notice!,
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
          // 读取错误：错误文案 + 一句「当前不可写，请先重试」+ 重试按钮。
          if (error != null)
            Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    '$error\n当前数据不可用于写入，请先重试读取。',
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                ),
                TextButton.icon(
                  onPressed: onRetry,
                  icon: const Icon(Icons.refresh),
                  label: const Text('重试'),
                ),
              ],
            ),
        ],
      ),
    );
  }
}
// #endregion

// #region 分类管理状态
/// 管理单层文件夹及标签，关闭后主列表自行重读，避免跨页面共享旧状态。
class NotesCatalogPage extends StatefulWidget {
  /// 独立读取快照，不接受主页面可能过期的文件夹或标签集合。
  const NotesCatalogPage({super.key});

  /// 创建分类管理页状态；快照、忙碌标记与提示都活在下面那个 State 里。
  @override
  State<NotesCatalogPage> createState() => _NotesCatalogPageState();
}

/// 笔记分类管理页的状态：管理单层文件夹与标签。
///
/// 与其它列表页一样遵循「快照驱动 + 代数防过期 + 单一互斥锁」：
/// 失败时保留旧快照供辨认，但 `_writable` 会关闭所有写入口，
/// 避免用户对着可能已过期的分类继续改名或删除。
class _NotesCatalogPageState extends State<NotesCatalogPage> {
  // 失败保留已有快照方便识别分类，但禁止用它继续删除或重命名。
  NotesSnapshot? _snapshot;
  bool _loading = true;
  bool _busy = false;
  int _revision = 0;
  String? _error;
  String? _notice;

  /// 当前是否允许写操作：有快照、不在加载、没有正在执行、且没有读取错误。
  bool get _writable =>
      _snapshot != null && !_loading && !_busy && _error == null;

  /// 首帧后读取一次快照。
  @override
  void initState() {
    super.initState();
    _reload();
  }

  // 请求代数让较早结果不能覆盖刚提交后的分类计数。
  /// 重新读取快照；`committed` 非空表示「刚提交过某操作」。
  ///
  /// 这个参数很关键：提交成功后的刷新失败，提示必须是
  /// 「操作已提交，但分类刷新失败」，而不是「分类读取失败」——
  /// 后者会让用户以为操作没生效而重复提交。
  Future<void> _reload({String? committed}) async {
    if (!mounted) return;
    final int revision = ++_revision;
    setState(() {
      _loading = true;
      if (committed != null) _notice = committed;
    });
    try {
      final NotesSnapshot snapshot = await NotesRepository.loadSnapshot();
  if (!mounted || revision != _revision) return;
  // 只有最新一次读取才落地快照；过期结果不能覆盖用户刚做的改名或删除。
  setState(() {
        _snapshot = snapshot;
        _error = null;
      });
    } catch (error) {
      if (!mounted || revision != _revision) return;
      setState(
        () => _error = committed == null
            ? '分类读取失败：$error'
            : '操作已提交，但分类刷新失败：$error',
      );
    } finally {
      // 只有最新请求才结束加载态；期间排队的重载会在结束时补做。
      if (mounted && revision == _revision) {
        setState(() => _loading = false);
      }
    }
  }

  // 弹窗到事务都持有同一互斥状态，防止重复提交或确认期间刷新快照。
  /// 在互斥锁内执行一段可能弹窗、可能写库的流程。
  ///
  /// 锁覆盖「弹窗 → 确认 → 提交」整段：否则用户可能在确认框还开着时
  /// 从别处刷新快照，导致提交基于一份已经过期的数据。
  Future<void> _flow(Future<void> Function() action) async {
    // 不可写时直接拒绝，不进入任何弹窗。
    if (!_writable) return;
    setState(() => _busy = true);
    try {
      await action();
    } catch (error) {
      if (mounted) setState(() => _notice = '操作未提交：$error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  // 只捕获仓库提交异常；读取失败由 _reload 单独报告，不引导重复删除。
  /// 提交一次写操作，成功后重新读取快照。
  ///
  /// 只捕获**提交**阶段的异常：提交失败提示「操作未提交」；
  /// 提交成功但随后刷新失败，由 `_reload(committed:)` 报成「已提交但刷新失败」。
  /// 两种情况必须区分，否则用户会重复执行同一次删除或改名。
  Future<void> _commit(Future<void> Function() action, String success) async {
    try {
      await action();
    } catch (error) {
      if (mounted) setState(() => _notice = '操作未提交：$error');
      return;
    }
    if (mounted) await _reload(committed: success);
  }

  // 名称弹窗使用独立控制器，验证前只 trim，不擅自改变大小写或合并。
  /// 弹出名称输入框并返回结果。
  ///
  /// 校验函数由调用方提供（如「同名文件夹」检查），这里只负责弹窗与返回。
  /// 输入只做 trim，不改大小写也不合并空白——名称原样保存。
  Future<String?> _askName({
    required String title,
    String initial = '',
    String? Function(String)? validate,
  }) {
    return showDialog<String>(
      context: context,
      builder: (_) =>
          _NotesNameDialog(title: title, initial: initial, validate: validate),
    );
  }

  /// 新建或重命名文件夹；folder 为空表示新建。
  ///
  /// 重名校验放在弹窗的 validate 里，用户边输边能看到错误，
  /// 不用等提交后才被拒绝。
  Future<void> _saveFolder([NoteFolder? folder]) => _flow(() async {
    final String? name = await _askName(
      title: folder == null ? '新建文件夹' : '重命名文件夹',
      initial: folder?.name ?? '',
      validate: (String name) =>
          _snapshot!.folders.any(
            (NoteFolder other) => other.id != folder?.id && other.name == name,
          )
          ? '已有同名文件夹，请换一个名字'
          : null,
    );
    // 取消、或名字没变（等于没改）：都不提交，避免产生一次无意义的写入。
    if (!mounted || name == null || name == folder?.name) return;
    await _commit(
      () => NotesRepository.saveFolder(id: folder?.id, name: name),
      folder == null ? '文件夹已新建。' : '文件夹已重命名。',
    );
  });

  // 统计全部引用，说明回收站同样改归属，保证用户不误以为只改活跃笔记。
  /// 删除文件夹并把其中的笔记移回未分类。
  ///
  /// 确认文案同时给出「活跃」与「回收站」两种笔记的数量：
  /// 用户需要知道回收站里的笔记也会被改归属，否则会以为只影响看得见的那些。
  /// 并强调「只删文件夹，不删任何正文」，这是最容易误解的点。
  Future<void> _deleteFolder(NoteFolder folder) => _flow(() async {
    final int active = _snapshot!.activeNotes
        .where((Note note) => note.folderId == folder.id)
        .length;
    final int deleted = _snapshot!.deletedNotes
        .where((Note note) => note.folderId == folder.id)
        .length;
    final bool confirmed = await confirmNotesAction(
      context: context,
      title: '删除文件夹「${folder.name}」？',
      message:
          '其中 $active 篇活跃笔记、$deleted 篇回收站笔记全部移回未分类。'
          '\n只删除文件夹，不删除任何笔记正文。',
      confirmLabel: '删除并移回未分类',
      destructive: true,
    );
    if (!mounted || !confirmed) return;
    await _commit(
      () => NotesRepository.deleteFolder(folder.id),
      '文件夹已删除，全部关联笔记已移回未分类。',
    );
  });

  // 重名先确认合并；只在用户明确确认之后传 mergeExisting:true。
  Future<void> _renameTag(NoteTag tag) => _flow(() async {
    final String? name = await _askName(title: '重命名标签', initial: tag.name);
    if (!mounted || name == null || name == tag.name) return;
    final List<NoteTag> duplicates = _snapshot!.tags
        .where((NoteTag other) => other.id != tag.id && other.name == name)
        .toList();
    bool merge = false;
    if (duplicates.isNotEmpty) {
      final NoteTag target = duplicates.first;
      merge = await confirmNotesAction(
        context: context,
        title: '合并到已有标签「$name」？',
        message:
            '「${tag.name}」关联 ${tag.activeCount} 篇活跃、'
            '${tag.deletedCount} 篇回收站笔记；目标标签关联 '
            '${target.activeCount} 篇活跃、${target.deletedCount} 篇回收站笔记。'
            '\n合并后所有笔记保留，标签关联去重，原标签移除。',
        confirmLabel: '确认合并',
      );
      if (!mounted || !merge) return;
    }
    await _commit(
      () => NotesRepository.renameTag(tag.id, name, mergeExisting: merge),
      merge ? '标签已合并，笔记正文保持不变。' : '标签已重命名。',
    );
  });

  /// 删除一个标签，并解绑它在所有笔记上的关联。
  ///
  /// 确认文案要说清三件事：解绑多少篇（含回收站）、**笔记正文保留**、
  /// 以及这个标签会从标签列表消失。用户最担心的是删标签会不会连带删笔记。
  Future<void> _deleteTag(NoteTag tag) => _flow(() async {
    final bool confirmed = await confirmNotesAction(
      context: context,
      title: '删除标签「${tag.name}」？',
      message:
          '将解绑 ${tag.activeCount} 篇活跃笔记、'
          '${tag.deletedCount} 篇回收站笔记上的此标签。'
          '\n所有笔记正文和其他标签保留；此标签会从标签列表移除。',
      confirmLabel: '删除标签并解绑',
      destructive: true,
    );
    // 用户取消就什么都不改。
    if (!mounted || !confirmed) return;
    await _commit(
      () => NotesRepository.deleteTag(tag.id),
      '标签已删除，含回收站的关联已解绑，笔记正文保留。',
    );
  });
  // #endregion

  // #region 管理界面
  /// 管理页布局：两个页签（文件夹/标签）+ 顶部状态区 + 列表。
  ///
  /// 提交进行中时禁止返回（`canPop: !_busy`）：
  /// 否则父列表可能在事务完成前就读到旧的分类数据，出现「刚建的文件夹不见了」。
  @override
  Widget build(BuildContext context) {
    final NotesSnapshot? snapshot = _snapshot;
    // 管理提交未完成时不允许返回，防止父列表先于事务完成读到旧分类。
    return PopScope<Object?>(
      canPop: !_busy,
      child: DefaultTabController(
        length: 2,
        child: Scaffold(
          appBar: AppBar(
            title: const Text('文件夹与标签管理'),
            actions: <Widget>[
              IconButton(
                tooltip: '刷新分类',
                onPressed: _loading || _busy ? null : () => _reload(),
                icon: const Icon(Icons.refresh),
              ),
            ],
            bottom: const TabBar(
              tabs: <Widget>[
                Tab(icon: Icon(Icons.folder_outlined), text: '文件夹'),
                Tab(icon: Icon(Icons.label_outline), text: '标签'),
              ],
            ),
          ),
          body: Column(
            children: <Widget>[
              NotesOperationStatus(
                loading: _loading,
                error: _error,
                notice: _notice,
                onRetry: _loading || _busy ? null : () => _reload(),
              ),
              // 提交中的细进度条，与读取中的进度条分开表示。
              if (_busy) const LinearProgressIndicator(),
              Expanded(
                // 还没有快照时只能显示加载或失败提示，没有可管理的列表。
                child: snapshot == null
                    ? Center(child: Text(_loading ? '正在读取分类…' : '分类读取失败，请重试'))
                    : TabBarView(
                        children: <Widget>[
                          _folderList(snapshot),
                          _tagList(snapshot),
                        ],
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 文件夹页签的列表：未分类 + 全部自定义文件夹。
  ///
  /// 「未分类」是展示用的固定条目，不对应数据库行，所以不给删除入口——
  /// 删掉它没有任何意义，也会让用户误以为真的有一个叫「未分类」的文件夹。
  Widget _folderList(NotesSnapshot snapshot) {
    // 未分类固定展示但不提供删除入口，避免把空归属当作真实文件夹。
    final int unfiledActive = snapshot.activeNotes
        .where((Note note) => note.folderId == null)
        .length;
    final int unfiledDeleted = snapshot.deletedNotes
        .where((Note note) => note.folderId == null)
        .length;
    return ListView(
      padding: const EdgeInsets.all(12),
      children: <Widget>[
        // 顶部口径：一层文件夹；删除文件夹只是移回未分类，不删笔记。
        const Text('文件夹只有一层。删除文件夹只移回未分类，回收站笔记也会移回。'),
        const SizedBox(height: 8),
        // 新建文件夹入口：不可写时禁用。
        Align(
          alignment: Alignment.centerLeft,
          child: FilledButton.icon(
            onPressed: _writable ? () => _saveFolder() : null,
            icon: const Icon(Icons.create_new_folder_outlined),
            label: const Text('新建文件夹'),
          ),
        ),
        // 固定的「未分类」条目：只展示数量，不给菜单（它不对应数据库行）。
        Card(
          child: ListTile(
            leading: const Icon(Icons.folder_off_outlined),
            title: const Text('未分类'),
            subtitle: Text('活跃 $unfiledActive · 回收站 $unfiledDeleted'),
          ),
        ),
        // 每个自定义文件夹一行：名称 + 活跃/回收站数量 + 管理菜单。
        for (final NoteFolder folder in snapshot.folders)
          Card(
            child: ListTile(
              leading: const Icon(Icons.folder_outlined),
              title: Text(folder.name),
              subtitle: Text(
                '活跃 ${snapshot.activeNotes.where((Note note) => note.folderId == folder.id).length}'
                ' · 回收站 ${snapshot.deletedNotes.where((Note note) => note.folderId == folder.id).length}',
              ),
              trailing: PopupMenuButton<String>(
                enabled: _writable,
                tooltip: '管理文件夹',
                onSelected: (String action) {
                  // 两个动作：重命名、删除（删除会把其下笔记移回未分类）。
                  if (action == 'rename') _saveFolder(folder);
                  if (action == 'delete') _deleteFolder(folder);
                },
                itemBuilder: (_) => const <PopupMenuEntry<String>>[
                  PopupMenuItem(value: 'rename', child: Text('重命名')),
                  PopupMenuItem(value: 'delete', child: Text('删除并移回未分类')),
                ],
              ),
            ),
          ),
      ],
    );
  }

  /// 标签页签的列表：每个标签显示名称与「活跃/回收站」引用数。
  ///
  /// 引用数分开列两种，是为了让用户在删除前就知道影响面：
  /// 回收站里的笔记同样会被解绑，这一点很容易被忽略。
  Widget _tagList(NotesSnapshot snapshot) {
    return ListView(
      padding: const EdgeInsets.all(12),
      children: <Widget>[
        // 顶部说明：标签在编辑器或批量管理里添加；此处只做重命名/合并/删除解绑。
        const Text('在编辑器或笔记批量管理中添加标签。此处可重命名、确认合并或删除解绑；正文始终保留。'),
        const SizedBox(height: 8),
        // 没有标签时给一句空态。
        if (snapshot.tags.isEmpty)
          const Padding(padding: EdgeInsets.all(24), child: Text('暂无标签')),
        for (final NoteTag tag in snapshot.tags)
          Card(
            child: ListTile(
              leading: const Icon(Icons.label_outline),
              title: Text(tag.name),
              // 副标题：活跃 / 回收站各自的引用数（删除前能看到影响面）。
              subtitle: Text('活跃 ${tag.activeCount} · 回收站 ${tag.deletedCount}'),
              trailing: PopupMenuButton<String>(
                enabled: _writable,
                tooltip: '管理标签',
                onSelected: (String action) {
                  // 重命名可能触发合并（同名），合并前会确认；删除则只解绑不删笔记。
                  if (action == 'rename') _renameTag(tag);
                  if (action == 'delete') _deleteTag(tag);
                },
                itemBuilder: (_) => const <PopupMenuEntry<String>>[
                  PopupMenuItem(value: 'rename', child: Text('重命名 / 合并')),
                  PopupMenuItem(value: 'delete', child: Text('删除并解绑')),
                ],
              ),
            ),
          ),
      ],
    );
  }
  // #endregion
}

// 独立名称状态负责输入校验，不在关闭弹窗后留下主页面控制器。
class _NotesNameDialog extends StatefulWidget {
  /// 构造：title 是弹窗标题，initial 预填名称，validate 做额外校验（如重名）。
  const _NotesNameDialog({
    required this.title,
    required this.initial,
    this.validate,
  });

  /// 弹窗标题，随「新建/重命名」等场景变化。
  final String title;

  /// 输入框初始值，编辑时是原名称。
  final String initial;

  /// 调用方提供的额外校验；返回错误文案表示不通过，返回 null 表示通过。
  final String? Function(String)? validate;

  /// 创建名称弹窗状态；输入内容与错误提示都活在下面那个 State 里。
  @override
  State<_NotesNameDialog> createState() => _NotesNameDialogState();
}

/// 名称输入弹窗的状态：一个控制器 + 一条错误提示。
///
/// 之所以单独写一个有状态的弹窗，而不是用 StatefulBuilder：
/// 控制器需要有明确的生命周期来释放，闭包里很容易忘记 dispose。
class _NotesNameDialogState extends State<_NotesNameDialog> {
  // 名称输入控制器与校验错误。
  late final TextEditingController _controller;
  String? _error;

  /// 首帧前按初始值预填输入框。
  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.initial);
  }

  /// 释放输入控制器；它由本 State 创建，必须自己释放。
  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  // trim 后再验证重名；不擅自截断用户名称导致误合并。
  /// 提交名称：去空白 → 非空校验 → 调用方校验 → 返回。
  ///
  /// 只做 trim，不截断、不改大小写：名称原样保存，
  /// 擅自改写会让两个本不相同的名字变成同名，触发意外的合并。
  void _submit() {
    final String value = _controller.text.trim();
    final String? error = value.isEmpty
        ? '名称不能为空'
        : widget.validate?.call(value);
    if (error != null) {
      setState(() => _error = error);
      return;
    }
    Navigator.pop(context, value);
  }

  /// 弹窗布局：标题 + 名称输入框 + 取消/确定。
  ///
  /// 输入框自动聚焦：这类弹窗打开就是为了填名字，省去一次点击。
  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.title),
      content: TextField(
        controller: _controller,
        autofocus: true,
        onSubmitted: (_) => _submit(),
        decoration: InputDecoration(labelText: '名称', errorText: _error),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(onPressed: _submit, child: const Text('确定')),
      ],
    );
  }
}
