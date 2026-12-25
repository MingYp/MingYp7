// ─────────────────────────────────────────────────────────────
// 职责：卡片式笔记列表、搜索筛选、多选管理、编辑与收纳在更多菜单的低频入口。
// 对外入口：NotesPage，主页点击进入；普通点击始终直接编辑，保存仍由编辑器显式完成。
// 取舍：仓库按条件分页摘要；正文搜索逐篇按需读，导出按真实身份重读全文。
// 多选记录真实 ID，只全选已加载记录；筛选、排序和刷新会清选。
// 读取失败保留旧列表但禁写；确认、事务与刷新串行，区分未提交与已提交刷新失败。
// ─────────────────────────────────────────────────────────────

import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';

import '../../platform/cold_entry_probe.dart';
import '../../theme/app_theme.dart';
import '../../theme/app_widgets.dart';
import '../../theme/app_empty_state.dart';
import '../../pages/tool_switcher.dart';
import '../../toolbox/menu_visibility_store.dart';
import '../../toolbox/menu_visibility_sheet.dart';
import 'note_editor_page.dart';
import 'note_detail_page.dart';
import 'notes_heatmap_page.dart';
import 'notes_catalog_page.dart';
import 'notes_domain.dart';
// 模型直接依赖纯层；仓库仅引入副作用入口，不借兼容导出隐式提供数据类型。
import 'notes_repository.dart' show NotesRepository;
import 'notes_transfer_page.dart';
import 'notes_trash_page.dart';
import 'notes_templates_page.dart';
import 'notes_todo_page.dart';

// 低频入口统一收进一个明确的菜单，不改变各自确认与提交路径。
enum _NotesLibraryAction {
  todos,
  dailyReview,
  heatmap,
  folders,
  trash,
  importNotes,
  exportNotes,
  templates,
  refresh,

  /// 固定恢复入口，不参与隐藏配置。
  menuVisibility,
}

// 笔记更多菜单中可隐藏的项目；固定「菜单显示设置…」不在其中。
const List<MenuVisibilityOption> _notesMenuVisibilityOptions =
    <MenuVisibilityOption>[
      MenuVisibilityOption(key: 'todos', label: '未完成待办总览'),
      MenuVisibilityOption(key: 'dailyReview', label: '每日回顾（随机旧笔记）'),
      MenuVisibilityOption(key: 'heatmap', label: '写作热力图'),
      MenuVisibilityOption(key: 'folders', label: '文件夹与标签'),
      MenuVisibilityOption(key: 'templates', label: '模板／从模板新建'),
      MenuVisibilityOption(key: 'trash', label: '回收站'),
      MenuVisibilityOption(key: 'importNotes', label: '导入 MD/TXT'),
      MenuVisibilityOption(key: 'exportNotes', label: '选择导出'),
      MenuVisibilityOption(key: 'refresh', label: '刷新笔记'),
    ];

// #region 页面与快照
/// 笔记入口页，筛选与选择只在当前页面会话中保留，不改变持久化数据。
class NotesPage extends StatefulWidget {
  /// 保留主页原入口，不要求调用方提供分类或数据快照。
  const NotesPage({super.key, this.openNewOnReady = false});

  /// 首页快捷动作带入：列表就绪后直接打开空白编辑器。
  final bool openNewOnReady;

  /// 创建笔记页状态；快照、筛选与选区都活在下面那个 State 里。
  @override
  State<NotesPage> createState() => _NotesPageState();
}

/// 笔记入口页的状态：列表、三类筛选、排序、多选与批量操作。
///
/// 与其它列表页一致遵循「快照驱动 + 代数防过期 + 单一互斥锁」。
/// 额外的约定：**筛选与选区只存在于本页会话**，不写进用户配置，
/// 所以退出再进来会回到默认视图。
class _NotesPageState extends State<NotesPage> {
  // 控制器用于明确清空搜索；筛选状态不从文本展示反推，避免不一致。
  final TextEditingController _search = TextEditingController();
  Timer? _searchDebounce;
  bool _queryPending = false;
  NotesListSnapshot? _snapshot;
  String _keyword = '';
  String? _tag;
  int? _folderId;
  bool _unfiledOnly = false;
  // 保留旧规则为默认值；只在当前页面会话切换，不引入用户配置。
  NoteSortOrder _sortOrder = NoteSortOrder.updated;

  // 选区只存 ID，不存行号；列表排序变化不会操作到另一篇笔记。
  final Set<int> _selected = <int>{};
  bool _selecting = false;
  bool _loading = true;
  bool _busy = false;
  int _revision = 0;
  String? _error;
  String? _notice;
  // 快捷动作只在首次就绪时消费一次，刷新或返回不再重复打开编辑器。
  bool _shortcutConsumed = false;

  /// 是否允许写操作：有快照、不在加载、没有正在执行、且没有读取错误。
  bool get _writable =>
      _snapshot != null &&
      !_loading &&
      !_busy &&
      !_queryPending &&
      _error == null;

  /// 是否允许改筛选条件：比可写宽松，只要不在读取/执行中即可。
  bool get _filterable => _snapshot != null && !_loading && !_busy;

  /// 仓库已完成全部条件过滤，客户端不能再用摘要过滤全文搜索结果。
  List<Note> get _visible => _snapshot?.activeNotes ?? <Note>[];

  /// 首帧后加载一次笔记列表。
  @override
  void initState() {
    super.initState();
    _reload();
    unawaited(_loadMenuVisibility());
  }

  /// 预读共享菜单隐藏配置，完成后刷新页面以便菜单直接读到最新值。
  Future<void> _loadMenuVisibility() async {
    await MenuVisibilityStore.instance.ensureLoaded();
    if (mounted) setState(() {});
  }

  /// 打开笔记菜单显示设置并保存；只更新菜单过滤，不影响笔记数据。
  Future<void> _openMenuVisibility() async {
    await MenuVisibilityStore.instance.ensureLoaded();
    if (!mounted) return;
    final List<String>? hidden = await showMenuVisibilitySheet(
      context,
      title: '笔记菜单显示设置',
      options: _notesMenuVisibilityOptions,
      hiddenKeys: MenuVisibilityStore.instance.hiddenFor('notes').toList(),
    );
    // 用户取消时保持原配置。
    if (hidden == null || !mounted) return;
    try {
      await MenuVisibilityStore.instance.saveScope('notes', hidden);
      if (!mounted) return;
      setState(() {});
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('菜单显示设置已保存')));
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('保存菜单显示设置失败：$error')));
      }
    }
  }

  /// 释放搜索控制器；它由本 State 创建，必须自己释放。
  @override
  void dispose() {
    _searchDebounce?.cancel();
    _search.dispose();
    super.dispose();
  }

  // 首屏和后续刷新都清空选区；失败快照可看不可写，重试只读取不重放提交。
  Future<void> _reload({String? committed, bool append = false}) async {
    // 新查询取消尚未触发的输入任务，追加页使用已有扫描游标。
    _searchDebounce?.cancel();
    // 页面已关闭就不启动新读取，避免无用扫描拖住串行队列。
    if (!mounted) return;
    ColdEntryProbe.mark('notes.request');
    final int revision = ++_revision;
    // 换代并进入加载态：刷新会清掉旧选区，避免筛选变化后误批量操作看不见的笔记。
    setState(() {
      _loading = true;
      _queryPending = false;
      // 追加仅扩充当前集合，翻下一页不清掉用户明确选择的ID。
      if (!append) {
        _selected.clear();
        _selecting = false;
      }
      // 只有已知提交成功才保留成功说明，刷新失败不能诱导重复提交。
      if (committed != null) _notice = committed;
    });
    // 分页与筛选在同一次异步流程读取，失败保留旧快照并冻结写入。
    try {
      final NotesListSnapshot page = await NotesRepository.loadSummaryPage(
        keyword: _keyword,
        tag: _tag,
        folderId: _folderId,
        unfiledOnly: _unfiledOnly,
        sortOrder: _sortOrder,
        offset: append ? _snapshot!.nextOffset : 0,
      );
      final NotesListSnapshot snapshot = !append
          ? page
          : NotesListSnapshot(
              activeNotes: <Note>[
                ..._snapshot!.activeNotes,
                ...page.activeNotes,
              ],
              folders: page.folders,
              tags: page.tags,
              deletedCount: page.deletedCount,
              totalCount: page.totalCount,
              nextOffset: page.nextOffset,
              hasMore: page.hasMore,
            );
      // 旧代次返回不发布结果，防止上一关键词覆盖当前列表。
      if (!mounted || revision != _revision) return;
      ColdEntryProbe.mark('notes.snapshot.received');
      // 最新快照才落地；这里合并已提交提示与读取错误，避免误导用户重试已成功的写入。
      setState(() {
        _snapshot = snapshot;
        // 最新快照读取成功才更新反馈；返回管理页后清旧提示，避免清空后仍声称可恢复。
        // 同次提交仍显示传入的成功说明，读取失败则保留先前已提交信息，不能误导重试。
        _notice = committed;
        _error = null;
        // 所选标签已经删除时解除失效筛选，用户仍能看到活跃笔记。
        if (_tag != null &&
            !snapshot.tags.any((NoteTag tag) => tag.name == _tag)) {
          _tag = null;
        }
        // 文件夹身份失效时一起清归属筛选，避免隐形条件遮住所有结果。
        if (_folderId != null &&
            !snapshot.folders.any(
              (NoteFolder folder) => folder.id == _folderId,
            )) {
          _folderId = null;
          _unfiledOnly = false;
        }
      });
    } // 区分读取失败与已提交后刷新失败，不能把成功写入说成未提交。
    catch (error) {
      // 仅当前读取代次可以报告错误，旧请求不得覆盖新结果。
      if (!mounted || revision != _revision) return;
      // 错误说明带提交语义，用户据此选择重试读取而非重做写入。
      setState(
        () => _error = committed == null
            ? '笔记读取失败：$error'
            : '操作已提交，但笔记列表刷新失败：$error',
      );
    } finally {
      // 只有最新请求才结束加载态，旧请求不能把新请求的加载条提前关掉。
      if (mounted && revision == _revision) {
        // 结束当前读取等待态，写入口仍受快照和错误状态约束。
        setState(() => _loading = false);
        // 快捷动作要求「直接进入操作」，列表首次就绪后打开一次空白编辑器。
        if (widget.openNewOnReady &&
            !_shortcutConsumed &&
            _snapshot != null &&
            _error == null) {
          _shortcutConsumed = true;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            // 延迟到首帧后再开，确保快照已渲染且页面仍在树中。
            if (mounted && !_loading && _snapshot != null && _error == null) {
              unawaited(_openEditor());
            }
          });
        }
        // 仅启用诊断探针且已有可靠快照时记首帧边界，不增加日常磁盘日志。
        if (ColdEntryProbe.enabled && _snapshot != null && _error == null) {
          // 用已应用数据的首帧作边界，不把“SQL 返回”当作页面已可用。
          ColdEntryProbe.mark('notes.ready.state');
          WidgetsBinding.instance.addPostFrameCallback((_) {
            // 帧回调再次核对代次，不能把旧请求首帧归给新查询。
            if (mounted && revision == _revision && !_loading) {
              ColdEntryProbe.mark('notes.ready.frame');
            }
          });
        }
      }
    }
  }

  // 从弹窗开始就互斥，禁止确认期间筛选或跳页造成目标歧义。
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

  // 提交错误和读取错误必须分开捕获，避免已入回收站却再次提示删除失败。
  Future<void> _commit(Future<void> Function() action, String success) async {
    try {
      await action();
    } catch (error) {
      if (mounted) setState(() => _notice = '操作未提交：$error');
      return;
    }
    if (mounted) await _reload(committed: success);
  }

  // 每次改变筛选立即清选，防止搜索结果之外的 ID 留在隐形选区。
  void _filterChange(VoidCallback change, {bool debounce = false}) {
    // 忙碌时不改变查询，防止操作中的选区身份被换成另一页。
    if (!_filterable) return;
    // 查询条件变化立刻清选并暂停旧结果写入，避免误操作不可见笔记。
    setState(() {
      change();
      _selected.clear();
      // 输入已改变而结果尚未重查时暂停写操作，不能操作上一关键词的旧结果。
      _queryPending = debounce;
    });
    _searchDebounce?.cancel();
    // 输入停顿后再扫描正文，文件夹和标签则立即重查第一页。
    if (debounce) {
      _searchDebounce = Timer(
        const Duration(milliseconds: 450),
        () => unawaited(_reload()),
      );
    } else {
      unawaited(_reload());
    }
  }

  /// 进入或退出多选模式；切换时都清空选区。
  void _toggleSelectionMode() {
    if (!_writable) return;
    setState(() {
      _selecting = !_selecting;
      _selected.clear();
    });
  }

  // 常驻导出入口只进入显式选区，不默认导出当前筛选的全部笔记。
  /// 进入「导出所选」的选择模式。
  ///
  /// 刻意**不**默认勾选当前筛选结果：导出是往磁盘写文件的动作，
  /// 必须由用户逐个明确选择，避免一次误点把上百篇笔记全导出去。
  void _beginExportSelection() {
    if (!_writable) return;
    setState(() {
      _selecting = true;
      _selected.clear();
      _notice = '勾选笔记后点「导出所选」。每篇独立选择保存位置。';
    });
  }

  /// 切换某一篇的勾选状态（只在多选模式下有效）。
  void _toggleSelected(int id) {
    if (!_writable || !_selecting) return;
    setState(() {
      if (!_selected.add(id)) _selected.remove(id);
    });
  }

  // 明确全选当前筛选结果；没有分页隐式补全，点击时冻结当前可见 ID。
  /// 全选当前筛选结果。
  ///
  /// 只取点击这一刻可见的 ID，没有分页隐式补全：
  /// 用户看到多少就选多少，不会出现「全选」把没渲染出来的也带上。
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

  // #region 导航与单条操作
  // 新建只沿用明确选中的真实文件夹；全部或未分类筛选都传 null。
  /// 打开编辑器新建或编辑一篇笔记。
  ///
  /// 新建时只在「明确选了一个真实文件夹」的情况下沿用该文件夹；
  /// 「全部」和「未分类」筛选传 null，避免把新笔记塞进用户没指定的地方。
  Future<void> _openEditor({int? noteId, String? searchKeyword}) =>
      _flow(() async {
        // 导航清理旧选区，搜索词仅作为定位意图，不传递列表摘要作为正文。
        setState(() {
          _selected.clear();
          _selecting = false;
        });
        final bool? changed = await Navigator.of(context).push<bool>(
          MaterialPageRoute<bool>(
            builder: (_) => NoteEditorPage(
              noteId: noteId,
              initialFolderId: noteId == null ? _folderId : null,
              initialSearchKeyword: searchKeyword,
            ),
          ),
        );
        if (mounted) {
          // 编辑器返回后按是否有改动重新读取，让列表与刚提交的内容一致。
          await _reload(committed: changed == true ? '编辑器更改已提交。' : null);
        }
      });

  // 模板选择与编辑共用入口锁，不嵌套调用另一个 _flow 导致新建被拒绝。
  Future<void> _openTemplates() => _flow(() async {
    // 退出选择模式再进入独立模板列表，避免返回后把旧勾选应用到新列表。
    setState(() {
      _selected.clear();
      _selecting = false;
    });
    final int? templateId = await Navigator.of(context).push<int>(
      MaterialPageRoute<int>(builder: (_) => const NotesTemplatesPage()),
    );
    // 仅明确选择模板才进入新草稿，返回列表管理不创建任何笔记。
    if (!mounted || templateId == null) return;
    final bool? changed = await Navigator.of(context).push<bool>(
      MaterialPageRoute<bool>(
        builder: (_) => NoteEditorPage(
          initialFolderId: _folderId,
          initialTemplateId: templateId,
        ),
      ),
    );
    // 无论保存还是放弃均重读，只有真正提交过才显示成功消息。
    if (mounted) {
      await _reload(committed: changed == true ? '模板笔记已手动保存。' : null);
    }
  });

  // 管理页与回收站有独立快照，返回后无条件重读并退出批量模式。
  /// 打开分类管理或回收站；返回后无条件重读并退出多选。
  ///
  /// 无条件重读是必要的：这两个页面都会改变笔记的归属或存亡，
  /// 主列表的快照必然已经过期。
  Future<void> _openManagement({required bool trash}) => _flow(() async {
    setState(() {
      _selected.clear();
      _selecting = false;
    });
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) =>
            trash ? const NotesTrashPage() : const NotesCatalogPage(),
      ),
    );
    if (mounted) await _reload();
  });

  /// 总览独立扫描全部活跃笔记，返回后清除旧选区并刷新已保存状态。
  Future<void> _openTodos() => _flow(() async {
    // 跨页前清除真实ID选区，避免总览返回后误批量处理旧筛选结果。
    setState(() {
      _selected.clear();
      _selecting = false;
    });
    await Navigator.of(context)
        .push<void>(MaterialPageRoute(builder: (_) => const NotesTodoPage()));
    // 原笔记可能已被勾选或编辑，摘要必须以重新读取为准。
    if (mounted) await _reload();
  });

  /// 每日回顾：从全部活跃笔记中随机选一篇旧笔记打开；读取失败给出提示。
  Future<void> _openDailyReview() async {
    // 加载或忙碌时不叠加读取，避免与列表刷新争用同一仓库队列。
    if (_loading || _busy) return;
    // 读取失败时提示用户稍后重试，不改变当前列表与筛选条件。
    try {
      final NotesSnapshot full = await NotesRepository.loadSnapshot();
      // 读取期间页面可能已关闭或进入忙碌状态，此时不再打开编辑器。
      if (!mounted || _busy) return;
      final List<Note> active = full.notes
          .where((Note note) => !note.isDeleted)
          .toList(growable: false);
      // 没有任何活跃笔记时只提示，不打开空白编辑器冒充旧笔记。
      if (active.isEmpty) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('还没有可回顾的旧笔记')));
        return;
      }
      final DateTime now = DateTime.now();
      final DateTime startOfToday = DateTime(now.year, now.month, now.day);
      final List<Note> older = active
          .where((Note note) => note.updatedAt.isBefore(startOfToday))
          .toList(growable: false);
      // 优先随机旧笔记（今天之前保存的）；若全是今天的笔记则退回到全部活跃笔记。
      final List<Note> pool = older.isNotEmpty ? older : active;
      final Note pick = pool[Random().nextInt(pool.length)];
      await _openEditor(noteId: pick.id);
    } catch (_) {
      // 读取失败时提示用户稍后重试，不改变当前列表与筛选条件。
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('每日回顾读取失败，请稍后重试')));
    }
  }

  /// 打开写作热力图页；只读统计，不改变笔记内容或列表状态。
  Future<void> _openHeatmap() => _flow(() async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(builder: (_) => const NotesHeatmapPage()),
    );
  });

  /// 导入外部笔记文件。
  Future<void> _import() => _flow(() async {
    setState(() {
      _selected.clear();
      _selecting = false;
    });
    final int? count = await showNotesImportDialog(
      context: context,
      folderId: _folderId,
    );
    if (mounted && count != null) {
      // 只有确实导入了内容才刷新列表并提示；取消导入时保持当前状态。
      await _reload(committed: '已新增导入 $count 篇笔记，未覆盖原有笔记。');
    }
  });

  // 长按只是动作入口，普通点击不被改成预览或进入管理模式。
  Future<void> _itemMenu(Note note) => _flow(() async {
    final String? action = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      builder: (BuildContext sheetContext) => SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(sheetContext).height * 0.8,
          ),
          child: ListView(
            shrinkWrap: true,
            children: <Widget>[
              // 顶部先显示是「哪一篇」的菜单：标题一行，超出省略。
              ListTile(
                title: Text(
                  note.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              // 菜单项用 (动作, 图标, 文案) 三元组描述，逐条渲染；
              // 动作名与 _applyAction 的 case 一一对应。
              for (final (String, IconData, String) item
                  in <(String, IconData, String)>[
                    ('select', Icons.check_box_outlined, '选择此篇并进入批量管理'),
                    (
                      note.pinned ? 'unpin' : 'pin',
                      Icons.push_pin_outlined,
                      note.pinned ? '取消置顶' : '置顶',
                    ),
                    ('move', Icons.drive_file_move_outlined, '移动到文件夹'),
                    ('addTags', Icons.label_outline, '添加标签'),
                    ('removeTags', Icons.label_off_outlined, '移除标签关联'),
                    (
                      'export',
                      Icons.file_download_outlined,
                      '导出此篇 MD/TXT/图片 ZIP',
                    ),
                    ('trash', Icons.delete_outline, '移入回收站'),
                  ])
                ListTile(
                  leading: Icon(item.$2),
                  title: Text(item.$3),
                  // 回传动作名，由下面统一分派。
                  onTap: () => Navigator.pop(sheetContext, item.$1),
                ),
            ],
          ),
        ),
      ),
    );
    // 用户取消（返回 null）或页面已卸载：什么都不做。
    if (!mounted || action == null) return;
    // 「选择此篇」是唯一不走 _applyAction 的动作：进入选择态并只选中这一篇。
    if (action == 'select') {
      setState(() {
        _selecting = true;
        _selected
          ..clear()
          ..add(note.id);
      });
      return;
    }
    // 其余动作按单篇 ID 列表交给统一的批量动作实现。
    await _applyAction(action, <int>[note.id]);
  });
  // #endregion

  // #region 批量操作
  // 点击批量动作时先复制 ID；等待确认或文件选择都不会扩大操作范围。
  Future<void> _batchAction(String action) {
    final List<int> ids = List<int>.of(_selected, growable: false);
    if (ids.isEmpty) return Future<void>.value();
    return _flow(() => _applyAction(action, ids));
  }

  // 所有批量写入只走仓库事务入口；同一套动作也用于长按的单篇 ID。
  Future<void> _applyAction(String action, List<int> ids) async {
    // 无目标或页面结束时不提交批量操作，禁止空选区被理解为全部。
    if (!mounted || ids.isEmpty) return;
    // 动作分派：置顶/移动/标签/回收站/导出，全部经 _commit 或各自服务提交。
    switch (action) {
      // 置顶和取消共用按身份批量更新，不依赖当前行号。
      case 'pin':
      // 明确取反置顶标记即可复用事务，保留选中身份不变。
      case 'unpin':
        // 置顶与取消置顶是同一个仓库方法，只差布尔参数。
        final bool pinned = action == 'pin';
        await _commit(
          () => NotesRepository.setPinnedMany(ids, pinned),
          '已${pinned ? '置顶' : '取消置顶'} ${ids.length} 篇笔记。',
        );
        return;
      // 移动先让用户选文件夹，取消不改变任何归属。
      case 'move':
        // 先弹文件夹选择器；取消或已卸载就不提交、也不改选区。
        final NotesFolderChoice? choice = await chooseNotesFolder(
          context: context,
          folders: _snapshot!.folders,
        );
        // 取消或页面结束不提交迟到的目标文件夹。
        if (!mounted || choice == null) return;
        await _commit(
          () => NotesRepository.moveMany(ids, choice.folderId),
          '已移动 ${ids.length} 篇笔记到${_folderName(choice.folderId)}。',
        );
        return;
      // 添加标签只操作用户选中的关联，不重建整篇内容。
      case 'addTags':
      // 移除标签共用关联更新入口，不删除标签档案。
      case 'removeTags':
        // 添加/移除标签共用弹窗，用 add 开关区分；空选择视为取消。
        final bool add = action == 'addTags';
        final List<String>? names = await chooseNotesTags(
          context: context,
          tags: _snapshot!.tags,
          add: add,
        );
        // 未选标签时无变化，不把空集合解释成清空所有标签。
        if (!mounted || names == null || names.isEmpty) return;
        await _commit(
          () => NotesRepository.changeTagsMany(ids, names, add: add),
          '已为 ${ids.length} 篇笔记${add ? '添加标签' : '移除所选标签关联'}。',
        );
        return;
      // 移入回收站需明确确认，正文和附件仍可恢复。
      case 'trash':
        // 回收站要确认；文案必须说明「保留正文与归属、可恢复、不自动清理」。
        final bool confirmed = await confirmNotesAction(
          context: context,
          title: '将 ${ids.length} 篇笔记移入回收站？',
          message:
              '正文、私有图片、标签和文件夹归属保留，可在回收站恢复。'
              '\n回收站只手动清理，不自动过期删除。',
          confirmLabel: '移入回收站',
        );
        // 取消确认保留原列表，不触发回收站写入。
        if (!mounted || !confirmed) return;
        await _commit(
          () => NotesRepository.trashMany(ids),
          '已将 ${ids.length} 篇笔记移入回收站，可手动恢复。',
        );
        return;
      // 导出重新按身份读取完整正文，摘要分页内容不能当成原文输出。
      case 'export':
        // 从固定 ID 找正文，不按筛选重新取整批；读取错误交给导出层拒绝。
        final Set<int> selectedIds = ids.toSet();
        final List<Note> notes = <Note>[];
        // 摘要绝不交给导出层；逐篇重读完整正文和图片归属，失效身份拒绝整批。
        for (final int id in selectedIds) {
          final Note? note = await NotesRepository.getById(id);
          // 只有仍存在的笔记加入导出集，缺失身份在下方整体拒绝。
          if (note != null) notes.add(note);
        }
        // 选区失效时不导出残缺集合，要求刷新后明确重选。
        if (notes.length != selectedIds.length) {
          // 选区里有 ID 已经不在活动列表里（被删或被移走）：提示刷新，不导残缺批次。
          setState(() => _notice = '选区已失效，请刷新后重新选择再导出。');
          return;
        }
        // 导出层逐篇报告已完成/取消/失败；本页不把返回数误称整批成功。
        // 读取期间页面可能已移除，不再使用失效的弹窗上下文。
        if (mounted)
          await showNotesExportDialog(context: context, notes: notes);
        return;
    }
  }

  /// 由文件夹 ID 取名称；未分类与失效文件夹分别给出可读文案。
  String _folderName(int? id) {
    if (id == null) return '未分类';
    for (final NoteFolder folder in _snapshot?.folders ?? <NoteFolder>[]) {
      if (folder.id == id) return folder.name;
    }
    return '未知文件夹';
  }
  // #endregion

  // #region 主界面
  @override
  Widget build(BuildContext context) {
    // 本帧只计算一次筛选快照，数量、全选和卡片使用相同 ID 集合。
    final List<Note> visible = _visible;
    final NotesListSnapshot? snapshot = _snapshot;
    return PopScope<Object?>(
      canPop: !_selecting && !_busy,
      onPopInvokedWithResult: (bool didPop, Object? result) {
        // 返回优先退出多选，忙碌期间不改变选区或关闭父页。
        if (!didPop && _selecting && !_busy) _toggleSelectionMode();
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text(_selecting ? '已选 ${_selected.length} 篇' : '笔记'),
          actions: <Widget>[
            // 工具间直接切换：打开其他工具根页，返回时仍回到当前笔记列表状态。
            IconButton(
              tooltip: '切换工具',
              onPressed: _busy
                  ? null
                  : () => showToolSwitcher(context, 'notes'),
              icon: const Icon(Icons.swap_horiz),
            ),
            IconButton(
              tooltip: _selecting ? '退出批量管理' : '批量管理',
              onPressed: _writable ? _toggleSelectionMode : null,
              icon: Icon(_selecting ? Icons.close : Icons.checklist),
            ),
            _moreMenu(snapshot),
          ],
        ),
        floatingActionButton: _selecting
            ? null
            : FloatingActionButton.extended(
                onPressed: _writable ? () => _openEditor() : null,
                icon: const Icon(Icons.add),
                label: const Text('新建笔记'),
              ),
        // 用单个滚动视口承载页头和列表，并在宽窗收窄阅读列，避免正文摘要横贯屏幕。
        body: SafeArea(
          top: false,
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 760),
              child: CustomScrollView(
                keyboardDismissBehavior:
                    ScrollViewKeyboardDismissBehavior.onDrag,
                slivers: <Widget>[
                  SliverToBoxAdapter(
                    child: _browseHeader(snapshot, visible.length),
                  ),
                  // 只在多选态展示批量工具，防止普通点击被当成提交。
                  if (_selecting)
                    SliverToBoxAdapter(child: _selectionToolbar(visible)),
                  _noteSliver(visible),
                  // 下一页显式加载，选择范围始终与用户已看见的集合一致。
                  if (snapshot?.hasMore == true)
                    SliverToBoxAdapter(
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(16, 0, 16, 100),
                        child: OutlinedButton(
                          onPressed: _loading || _busy
                              ? null
                              : () => _reload(append: true),
                          child: const Text('加载下一页（最多40篇）'),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  bool get _hasFilters =>
      _keyword.trim().isNotEmpty ||
      _tag != null ||
      _folderId != null ||
      _unfiledOnly;

  /// 一次清除搜索、文件夹与标签，保留用户当前排序，不改变任何笔记数据。
  void _clearFilters() {
    // 筛选切换走原有清选逻辑，避免隐藏的旧选区参与批量操作。
    _filterChange(() {
      _search.clear();
      _keyword = '';
      _tag = null;
      _folderId = null;
      _unfiledOnly = false;
    });
  }

  /// 列表头部：当前筛选说明、总数与当前结果数、以及排序/筛选入口。
  ///
  /// 同时显示「总数」与「当前结果数」，
  /// 让用户一眼看出筛选到底过滤掉了多少，而不是误以为笔记少了。
  Widget _browseHeader(NotesListSnapshot? snapshot, int count) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme colors = theme.colorScheme;
    final int total = snapshot?.totalCount ?? 0;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        NotesOperationStatus(
          loading: _loading,
          error: _error,
          notice: _notice,
          onRetry: _loading || _busy ? null : () => _reload(),
        ),
        // 写操作进度单独展示，保留当前列表供核对选区。
        if (_busy) const LinearProgressIndicator(minHeight: 2),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
          child: TextField(
            controller: _search,
            // 加载/忙碌期间禁输入：避免在旧快照上边搜边写。
            enabled: _filterable,
            onChanged: (String value) =>
                _filterChange(() => _keyword = value, debounce: true),
            decoration: InputDecoration(
              hintText: '搜索标题或正文',
              prefixIcon: const Icon(Icons.search),
              suffixIcon: _keyword.isEmpty
                  ? null
                  : IconButton(
                      tooltip: '清空搜索并清选',
                      // 清空同时清关键词并取消选择，避免选区跨过滤条件残留。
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
        ),
        // 三个筛选片：文件夹、标签、排序。
        _filters(snapshot),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 6, 16, 6),
          child: Wrap(
            spacing: 10,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              Text(
                // 有筛选时显示「匹配 N / 总数」，没有则只显示总数。
                '已加载 $count 篇 / 全部 $total 篇${snapshot?.hasMore == true ? '（还有未扫描记录）' : ''}',
                style: theme.textTheme.titleSmall,
              ),
              // 有筛选才给复位入口，让零结果时也能一步返回全部笔记。
              if (_hasFilters)
                TextButton.icon(
                  onPressed: _filterable ? _clearFilters : null,
                  icon: const Icon(Icons.filter_alt_off_outlined, size: 18),
                  label: const Text('清除筛选'),
                ),
              // 只有选择了真实文件夹会改变新建/导入归属，此时在操作前明确提示。
              if (_folderId != null)
                // 提前告知新建与导入的去向，避免笔记「跑到别的文件夹里」。
                Text(
                  '新建与导入至 ${_folderName(_folderId)}',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: colors.onSurfaceVariant,
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }

  // 菜单里的入口都有名字和图标；刷新仍会按旧规则清空选区。
  Widget _moreMenu(
    NotesListSnapshot? snapshot,
  ) => PopupMenuButton<_NotesLibraryAction>(
    tooltip: '笔记更多操作',
    // 加载或忙碌时整个菜单不可用。
    enabled: !_loading && !_busy,
    position: PopupMenuPosition.under,
    onSelected: (action) {
      // 写操作要求成功快照；刷新只要求不在加载/忙碌，允许读取失败后重试。
      switch (action) {
        // 待办只投影已保存原文，单独入口不改变主列表筛选条件。
        case _NotesLibraryAction.todos:
          _openTodos();
        // 每日回顾随机打开一篇旧笔记，不改变列表的筛选与排序。
        case _NotesLibraryAction.dailyReview:
          _openDailyReview();
        // 写作热力图只读全部活跃笔记做统计，不写入任何笔记。
        case _NotesLibraryAction.heatmap:
          _openHeatmap();
        // 分类管理可能改变归属，返回时重读笔记。
        case _NotesLibraryAction.folders:
          _openManagement(trash: false);
        // 回收站有独立确认和永久删除边界，不在菜单中直接删记录。
        case _NotesLibraryAction.trash:
          _openManagement(trash: true);
        // 导入仍按原有文件选择与提交流程执行。
        case _NotesLibraryAction.importNotes:
          _import();
        // 导出先进入用户显式选择，不自动导出当前全部筛选结果。
        case _NotesLibraryAction.exportNotes:
          _beginExportSelection();
        // 模板管理和从模板新建共用一个低频入口，普通新建保留。
        case _NotesLibraryAction.templates:
          _openTemplates();
        // 读取失败时也允许主动刷新，恢复可写快照。
        case _NotesLibraryAction.refresh:
          _reload();
        // 菜单显示设置入口固定保留，不受隐藏配置影响。
        case _NotesLibraryAction.menuVisibility:
          unawaited(_openMenuVisibility());
      }
    },
    itemBuilder: (_) => buildConfigurableMenuItems<_NotesLibraryAction>(
      hiddenKeys: MenuVisibilityStore.instance.hiddenFor('notes'),
      keyOf: (_NotesLibraryAction action) => action.name,
      settingsValue: _NotesLibraryAction.menuVisibility,
      entries: <PopupMenuEntry<_NotesLibraryAction>>[
        _menuItem(_NotesLibraryAction.todos, Icons.checklist, '未完成待办总览'),
        _menuItem(
          _NotesLibraryAction.dailyReview,
          Icons.history_edu_outlined,
          '每日回顾（随机旧笔记）',
        ),
        _menuItem(_NotesLibraryAction.heatmap, Icons.grid_on_outlined, '写作热力图'),
        // 管理、模板与导入导出要求成功快照；刷新入口仍可从读取失败恢复。
        _menuItem(_NotesLibraryAction.folders, Icons.folder_outlined, '文件夹与标签'),
        _menuItem(
          _NotesLibraryAction.templates,
          Icons.note_add_outlined,
          '模板／从模板新建',
        ),
        _menuItem(
          _NotesLibraryAction.trash,
          Icons.delete_outline,
          '回收站（${snapshot?.deletedCount ?? 0}）',
        ),
        _menuItem(
          _NotesLibraryAction.importNotes,
          Icons.file_upload_outlined,
          '导入 MD/TXT',
        ),
        _menuItem(
          _NotesLibraryAction.exportNotes,
          Icons.file_download_outlined,
          '选择导出',
        ),
        // 分隔线把「刷新」与写操作区分开——它不是一次数据修改。
        const PopupMenuDivider(),
        // 刷新：始终可用（只要不在加载/忙碌），不看是否可写。
        _menuItem(
          _NotesLibraryAction.refresh,
          Icons.refresh,
          '刷新笔记',
          enabled: !_loading && !_busy,
        ),
      ],
    ),
    // 触发器是「更多」文字按钮样式，而不是默认的图标。
    child: const Padding(
      padding: EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Icon(Icons.more_horiz),
          SizedBox(width: 3),
          Text('更多'),
        ],
      ),
    ),
  );

  /// 构造一个菜单项：默认是否可用取 `_writable`，个别项可显式覆盖（如刷新）。
  PopupMenuItem<_NotesLibraryAction> _menuItem(
    _NotesLibraryAction action,
    IconData icon,
    String label, {
    bool? enabled,
  }) => PopupMenuItem<_NotesLibraryAction>(
    value: action,
    enabled: enabled ?? _writable,
    child: ListTile(
      contentPadding: EdgeInsets.zero,
      leading: Icon(icon),
      title: Text(label),
    ),
  );

  // 把三个筛选口径放在同一区；文件夹和标签都通过原清选回调，排序只重排。
  Widget _filters(NotesListSnapshot? snapshot) {
    final String folderChoice = _unfiledOnly
        ? 'unfiled'
        : (_folderId == null ? 'all' : 'id:$_folderId');
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Wrap(
        spacing: 8,
        runSpacing: 2,
        children: <Widget>[
          AppFilterChip<String>(
            tooltip: '筛选文件夹',
            icon: Icons.folder_outlined,
            label: _unfiledOnly
                ? '未分类'
                : (_folderId == null ? '全部文件夹' : _folderName(_folderId)),
            value: folderChoice,
            active: folderChoice != 'all',
            enabled: _filterable,
            choices: <(String, String)>[
              // 取值编码：'all' 全部、'unfiled' 未分类、'id:N' 指定文件夹。
              ('all', '全部文件夹'),
              ('unfiled', '未分类'),
              // 只列真实文件夹身份，不从当前摘要推测文件夹全集。
              for (final NoteFolder folder
                  in snapshot?.folders ?? <NoteFolder>[])
                ('id:${folder.id}', folder.name),
            ],
            onSelected: (String value) => _filterChange(() {
              // 解析取值编码回两个字段；选「全部」时两者都清空。
              _unfiledOnly = value == 'unfiled';
              _folderId = value.startsWith('id:')
                  ? int.parse(value.substring(3))
                  : null;
            }),
          ),
          AppFilterChip<String>(
            tooltip: '筛选标签',
            icon: Icons.label_outline,
            label: _tag ?? '全部标签',
            value: _tag ?? '',
            active: _tag != null,
            enabled: _filterable,
            choices: <(String, String)>[
              // 空串代表「全部标签」；每项附上活跃笔记数，帮助判断筛选影响面。
              ('', '全部标签'),
              // 标签使用仓库全量目录，分页未加载的笔记也不会使标签消失。
              for (final NoteTag tag in snapshot?.tags ?? <NoteTag>[])
                (tag.name, '${tag.name} · ${tag.activeCount} 篇'),
            ],
            onSelected: (String value) =>
                // 空串映射回 null（不筛）。
                _filterChange(() => _tag = value.isEmpty ? null : value),
          ),
          AppFilterChip<NoteSortOrder>(
            tooltip: '选择笔记排序，置顶始终优先',
            icon: Icons.sort,
            label: _sortOrder.label,
            value: _sortOrder,
            active: _sortOrder != NoteSortOrder.updated,
            enabled: _filterable,
            choices: <(NoteSortOrder, String)>[
              // 排序选项来自固定枚举，避免显示规则与查询字段不一致。
              for (final NoteSortOrder order in NoteSortOrder.values)
                (order, order.label),
            ],
            onSelected: (NoteSortOrder value) =>
                // 排序只是重排内存中的列表，不需要重新读库。
                _filterChange(() => _sortOrder = value),
          ),
        ],
      ),
    );
  }

  /// 多选操作条：全选当前结果、导出所选、移动、标签、删除。
  ///
  /// 所有按钮都要求「可写 + 有选中项」。全选只作用于当前可见结果，
  /// 按钮上直接写数量，避免用户误以为选的是全部笔记。
  Widget _selectionToolbar(List<Note> visible) {
    // 有选中项且可写，才能执行批量动作。
    final bool canAct = _writable && _selected.isNotEmpty;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      child: Card(
        margin: EdgeInsets.zero,
        color: Theme.of(context).colorScheme.secondaryContainer,
        child: Padding(
          padding: const EdgeInsets.all(8),
          child: Wrap(
            spacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              // 全选：只选当前可见结果，按钮直接写数量提醒范围。
              TextButton(
                onPressed: _writable && visible.isNotEmpty
                    ? () => _selectVisible(visible)
                    : null,
                child: Text('全选结果（${visible.length}）'),
              ),
              // 清空：有选中项才可用。
              TextButton(
                onPressed: canAct
                    ? () => setState(() => _selected.clear())
                    : null,
                child: const Text('清空'),
              ),
              // 导出所选：进入逐篇保存流程。
              TextButton.icon(
                onPressed: canAct ? () => _batchAction('export') : null,
                icon: const Icon(Icons.file_download_outlined),
                label: const Text('导出所选'),
              ),
              // 「管理所选」菜单：批量置顶/取消置顶/移动/标签/回收站。
              PopupMenuButton<String>(
                tooltip: '管理所选笔记',
                enabled: canAct,
                onSelected: _batchAction,
                itemBuilder: (_) => <PopupMenuEntry<String>>[
                  // 动作名与 _applyAction 的 case 对应；值直接作为回调参数。
                  for (final (String, String) action in <(String, String)>[
                    ('pin', '置顶'),
                    ('unpin', '取消置顶'),
                    ('move', '移动文件夹'),
                    ('addTags', '添加标签'),
                    ('removeTags', '移除标签关联'),
                    ('trash', '移入回收站'),
                  ])
                    PopupMenuItem<String>(
                      value: action.$1,
                      child: Text(action.$2),
                    ),
                ],
                child: const Padding(
                  padding: EdgeInsets.all(10),
                  child: Text('管理所选 ▾'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 笔记列表 sliver：加载中 / 读取失败 / 空 / 无匹配 / 正常列表。
  ///
  /// 「没有笔记」与「筛选没命中」必须区分：
  /// 前者要引导用户新建，后者要提示清空筛选条件。
  Widget _noteSliver(List<Note> visible) {
    // 还没有快照时只能显示加载或失败提示。
    if (_snapshot == null) {
      // 首次加载、还没有任何快照：只能转圈或提示失败重试。
      return SliverFillRemaining(
        hasScrollBody: false,
        child: Center(child: Text(_loading ? '正在读取笔记…' : '笔记读取失败，请重试')),
      );
    }
    // 读取成功但筛选无结果时提供清筛选或新建，不误报存储丢失。
    if (visible.isEmpty) {
      // 同一空态组件保持图标、说明与主动作层级，筛选空结果不会提示误建新记录。
      return SliverFillRemaining(
        hasScrollBody: false,
        child: Padding(
          padding: const EdgeInsets.only(bottom: 72),
          child: AppEmptyState(
            icon: _hasFilters ? Icons.search_off : Icons.note_alt_outlined,
            title: _hasFilters ? '没有符合条件的笔记' : '还没有笔记',
            message: _hasFilters
                ? '清除搜索和筛选可查看全部笔记。'
                : '可以新建一篇，或从更多菜单导入 MD/TXT。',
            actionLabel: _hasFilters ? '清除筛选' : '新建笔记',
            onAction: _hasFilters
                ? (_filterable ? _clearFilters : null)
                : (_writable ? () => _openEditor() : null),
          ),
        ),
      );
    }
    // 正常列表：左右 16 边距，底部留 96 给操作区/悬浮按钮。
    return SliverPadding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 96),
      sliver: SliverList(
        delegate: SliverChildBuilderDelegate((BuildContext context, int index) {
          final Note note = visible[index];
          return _NoteCard(
            // key 用笔记 ID：排序变化时 ReorderableList 或列表重建不会错配卡片。
            key: ValueKey<int>(note.id),
            note: note,
            sortOrder: _sortOrder,
            folderName: _folderName(note.folderId),
            selecting: _selecting,
            selected: _selected.contains(note.id),
            onPreview: !_writable || _selecting
                ? null
                : () => _flow(() async {
                    await Navigator.of(context).push<void>(
                      MaterialPageRoute(
                        builder: (_) => NoteDetailPage(noteId: note.id),
                      ),
                    );
                    // 预览可勾选待办，返回后以数据库为准刷新摘要。
                    if (mounted) await _reload();
                  }),
            // 点击：选择态是勾选，非选择态是打开编辑；不可写时整卡禁用。
            onTap: !_writable
                ? null
                : () {
                    // 选择态只切换身份选区，普通点击仍保留原编辑入口。
                    if (_selecting) {
                      _toggleSelected(note.id);
                    } else {
                      // 非选择态按笔记身份打开完整正文，不使用列表摘要编辑。
                      _openEditor(noteId: note.id, searchKeyword: _keyword);
                    }
                  },
            // 长按：选择态也当作勾选；非选择态打开单篇动作菜单。
            onLongPress: !_writable
                ? null
                : () {
                    // 多选中的长按不再弹菜单，避免修改不可见的其他目标。
                    if (_selecting) {
                      _toggleSelected(note.id);
                    } else {
                      // 普通长按打开单篇管理菜单，不立即写数据库。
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

// #region 笔记卡片
// 轻量纯文本摘要而非 Markdown 渲染，长列表性能与信息密度更稳定。
class _NoteCard extends StatelessWidget {
  /// 卡片只发出编辑、预览和选择意图，不以摘要内容直接提交笔记。
  const _NoteCard({
    super.key,
    required this.note,
    required this.sortOrder,
    required this.folderName,
    required this.selecting,
    required this.selected,
    required this.onTap,
    required this.onLongPress,
    required this.onPreview,
  });

  final Note note;
  // 使卡片时间跟随当前排序口径，免得“按新建时间”却只看到最后修改时间。
  final NoteSortOrder sortOrder;
  final String folderName;
  final bool selecting;
  final bool selected;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final VoidCallback? onPreview;

  // 只展示本地时间，不用格式化库引入无关依赖，也不改变保存的时间戳。
  String get _timeLabel {
    final DateTime date = sortOrder.timeOf(note).toLocal();
    String two(int value) => value.toString().padLeft(2, '0');
    return '${date.year}-${two(date.month)}-${two(date.day)} '
        '${two(date.hour)}:${two(date.minute)}';
  }

  /// 单篇笔记卡片：标题、摘要、标签与时间，选中时高亮背景。
  ///
  /// 时间显示跟随当前排序口径：按更新时间排序就显示更新时间，
  /// 按创建时间排序就显示创建时间，避免「排序依据」和「显示时间」对不上。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme colors = theme.colorScheme;
    return Card(
      // 选中用次容器色 + 主色描边；未选中用最低 surface + 常规描边。
      color: selected
          ? colors.secondaryContainer
          : colors.surfaceContainerLowest,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppTheme.radiusCard),
        side: BorderSide(
          color: selected ? colors.primary : colors.outlineVariant,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      margin: const EdgeInsets.only(bottom: 10),
      child: InkWell(
        onTap: onTap,
        onLongPress: onLongPress,
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              // 选择态在卡片最左放一个复选框；整卡点击与复选框走同一回调。
              if (selecting)
                Checkbox(
                  value: selected,
                  onChanged: onTap == null ? null : (_) => onTap!(),
                ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    // 标题行：标题（最多两行）+ 可选置顶图标。
                    Row(
                      children: <Widget>[
                        Expanded(
                          child: Text(
                            note.title,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.titleMedium?.copyWith(
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                        // 预览入口始终可见，待办无需进入正文编辑器改Markdown标记。
                        if (!selecting)
                          IconButton(
                            tooltip: '预览 / 勾选待办',
                            onPressed: onPreview,
                            icon: const Icon(
                              Icons.visibility_outlined,
                              size: 20,
                            ),
                          ),
                        // 置顶标记：用主色图钉，悬停/读屏有 tooltip。
                        if (note.pinned) ...<Widget>[
                          const SizedBox(width: 8),
                          Tooltip(
                            message: '已置顶',
                            child: Icon(
                              Icons.push_pin,
                              size: 17,
                              color: colors.primary,
                            ),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 6),
                    // 错误不能冒充空笔记；旧写入和重新读取的提示仍可见。
                    Text(
                      // 三种摘要：读取失败（错误色提示点开重试）/ 空正文 / 正常摘录。
                      note.contentError != null
                          ? '正文读取失败，点开重试；无法将其导出为空文件。'
                          : (note.content.trim().isEmpty
                                ? '暂无正文'
                                : extractExcerpt(note.content)),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: note.contentError == null
                            ? colors.onSurfaceVariant
                            : colors.error,
                      ),
                    ),
                    const SizedBox(height: 10),
                    // 元信息行：文件夹名 + 时间（时间口径跟随当前排序）。
                    Wrap(
                      spacing: 10,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: <Widget>[
                        // 文件夹行：图标 + 名称，名称过长省略。
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            Icon(
                              Icons.folder_outlined,
                              size: 14,
                              color: colors.onSurfaceVariant,
                            ),
                            const SizedBox(width: 4),
                            Flexible(
                              child: Text(
                                folderName,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.labelSmall?.copyWith(
                                  color: colors.onSurfaceVariant,
                                ),
                              ),
                            ),
                          ],
                        ),
                        // 时间：按创建排序显示「新建」，按更新排序显示「更新」。
                        Text(
                          '${sortOrder == NoteSortOrder.created ? '新建' : '更新'} $_timeLabel',
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: colors.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                    // 标签：最多显示前 3 个，多出的折成「+N」。
                    if (note.tags.isNotEmpty) ...<Widget>[
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 6,
                        runSpacing: 4,
                        children: <Widget>[
                          // 只显示前三个，避免卡片被一长串标签撑高。
                          for (final String tag in note.tags.take(3))
                            _tag(context, tag),
                          // 更多标签只以数量提示，避免卡片被长标签挤满。
                          if (note.tags.length > 3)
                            _tag(context, '+${note.tags.length - 3}'),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  // 只缩略卡片信息，不删除标签；点击笔记可查看完整分类。
  Widget _tag(BuildContext context, String label) => Container(
    constraints: const BoxConstraints(maxWidth: 168),
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
    decoration: BoxDecoration(
      color: Theme.of(context).colorScheme.surfaceContainerHigh,
      borderRadius: BorderRadius.circular(8),
    ),
    child: Text(
      label,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: Theme.of(context).textTheme.labelSmall,
    ),
  );
}
// #endregion
