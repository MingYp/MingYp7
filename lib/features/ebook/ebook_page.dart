// ─────────────────────────────────────────────────────────────
// 职责：电子书搜索、显式续读、分组管理、手动状态与逐本报告的批量导入/管理。
// 对外入口：EbookPage；续读使用同一阅读器入口，正文停留统计入口独立于书籍管理。
//       删除源书仍保留独立停留历史，清理统计须在统计页明确确认。
// 取舍：每项操作独立报告，不伪造全量回滚；刷新错误与已保存结果分开处理。
// ─────────────────────────────────────────────────────────────

import 'dart:async';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../../theme/app_widgets.dart';
import '../../theme/app_empty_state.dart';
import '../../pages/tool_switcher.dart';
import '../../toolbox/menu_visibility_store.dart';
import '../../toolbox/menu_visibility_sheet.dart';
import 'ebook_features.dart';
import 'ebook_models.dart';
import 'ebook_navigation_pages.dart';
import 'ebook_reader_page.dart';
import 'ebook_reading_statistics_page.dart';
import 'ebook_repository.dart';
import 'ebook_speech_client.dart';
import 'ebook_annotations_library_page.dart';
import 'ebook_cover.dart';
import 'ebook_pdf_page.dart';

// 阅读主页统一「菜单」可隐藏的项目；固定「菜单显示设置…」不在其中。
// 分组改名/解散沿用类别键，已有隐藏偏好继续生效。
const List<MenuVisibilityOption>
_ebookMenuVisibilityOptions = <MenuVisibilityOption>[
  MenuVisibilityOption(key: 'pdf', label: '阅读本地 PDF', group: '阅读与导入'),
  MenuVisibilityOption(key: 'import', label: '批量导入 txt / epub', group: '阅读与导入'),
  MenuVisibilityOption(key: 'annotations', label: '全书架批注检索', group: '阅读与导入'),
  MenuVisibilityOption(key: 'stats', label: '阅读统计', group: '阅读与导入'),
  MenuVisibilityOption(key: 'select', label: '批量选择 / 结束批量选择', group: '批量与切换'),
  MenuVisibilityOption(key: 'switchTool', label: '切换工具', group: '批量与切换'),
  MenuVisibilityOption(key: 'new', label: '新建分组', group: '分组管理'),
  MenuVisibilityOption(key: 'rename', label: '各分组「改名」入口', group: '分组管理'),
  MenuVisibilityOption(key: 'delete', label: '各分组「解散」入口', group: '分组管理'),
];

/// 书架入口；界面不重复解析文件，允许同一本文件导入多个独立副本。
class EbookPage extends StatefulWidget {
  /// 每次进入由仓库读取现有数据，不重置旧书或偏好。
  const EbookPage({super.key});

  /// 创建书架页状态；书籍、分组、选中与筛选状态都活在下面那个 State 里。
  @override
  State<EbookPage> createState() => _EbookPageState();
}

// #region 查询与独立批量结果
/// 书架页的状态：查询、分组筛选、多选与批量操作都集中在这里。
///
/// 三条关键设计：
/// 1. **读取代次**——每次刷新取新 revision，迟到的旧应答一律丢弃；
/// 2. **选中收敛**——刷新后只保留仍然存在的书籍 ID，删除后不会留下幽灵选中；
/// 3. **结果延后**——批量结果若当前页被别的页面覆盖，留到书架重新可见时再弹。
class _EbookPageState extends State<EbookPage> {
  // 搜索框控制器与防抖计时器。
  final TextEditingController _query = TextEditingController();
  Timer? _debounce;
  // 当前书籍与分组快照；选中集合按书籍 ID 记录。
  List<BookMeta> _books = <BookMeta>[];
  List<EbookGroup> _groups = <EbookGroup>[];
  final Set<int> _selected = <int>{};
  // 排序方式与阅读状态筛选。
  BookSortOrder _order = BookSortOrder.imported;
  BookReadState? _state;
  // -1=全部、0=未分组；数据库分组 id 从正整数开始，避免空值菜单歧义。
  int _groupFilter = -1;
  bool _selecting = false;
  bool _loading = true;
  bool _busy = false;
  bool _opening = false;
  // 续读快照独立于筛选结果，不加载正文，不会因为搜索后为空而失去入口。
  BookMeta? _continueBook;
  int _continueRevision = 0;
  // 错误信息与「正在做什么」的标签；后者显示在进度条旁。
  String? _error;
  String? _busyLabel;
  // 读取代次，用于作废过期结果。
  int _revision = 0;
  // 后台解析完成时若响铃页覆盖，结果留到书架再次成为当前页，避免弹窗抢占上层。
  (String, List<String>, List<EbookBatchFailure>)? _pendingReport;

  /// 首帧后立刻加载一次书架。
  @override
  void initState() {
    super.initState();
    unawaited(_reload());
    unawaited(_loadMenuVisibility());
  }

  /// 预读共享菜单隐藏配置，完成后刷新以便分组菜单使用最新值。
  Future<void> _loadMenuVisibility() async {
    await MenuVisibilityStore.instance.ensureLoaded();
    if (mounted) setState(() {});
  }

  /// 打开阅读菜单显示设置并保存；只改菜单项显隐，不改分组或书籍数据。
  Future<void> _openMenuVisibility() async {
    await MenuVisibilityStore.instance.ensureLoaded();
    if (!mounted) return;
    final List<String>? hidden = await showMenuVisibilitySheet(
      context,
      title: '阅读菜单显示设置',
      options: _ebookMenuVisibilityOptions,
      hiddenKeys: MenuVisibilityStore.instance.hiddenFor('ebook').toList(),
    );
    if (hidden == null || !mounted) return;
    try {
      await MenuVisibilityStore.instance.saveScope('ebook', hidden);
      if (!mounted) return;
      setState(() {});
      _message('菜单显示设置已保存');
    } catch (error) {
      if (mounted) _message('保存菜单显示设置失败：$error');
    }
  }

  /// 切换批量选择模式；进入或退出时都清空旧选区，避免隐藏书籍残留选中。
  void _toggleSelectionMode() {
    if (_busy) return;
    setState(() {
      _selecting = !_selecting;
      _selected.clear();
    });
  }

  /// 打开本地 PDF 选择并阅读；失败只提示原因，不改变书架数据。
  Future<void> _openLocalPdf() async {
    if (_busy) return;
    try {
      await showEbookPdfPage(context);
    } catch (error) {
      // 打开失败只提示原因，不影响书架状态。
      if (mounted) _message('打开 PDF 失败：$error');
    }
  }

  /// 构造一个带图标的菜单项，保持下拉菜单样式统一。
  PopupMenuItem<String> _menuItem(
    String value,
    IconData icon,
    String label, {
    bool enabled = true,
  }) => PopupMenuItem<String>(
    value: value,
    enabled: enabled && !_busy,
    child: ListTile(
      contentPadding: EdgeInsets.zero,
      leading: Icon(icon),
      title: Text(label),
    ),
  );

  /// 阅读主页唯一的下拉「菜单」：收纳原标题栏全部入口与分组管理，支持逐项显隐。
  Widget _mainMenu() => PopupMenuButton<String>(
    tooltip: '阅读菜单',
    enabled: !_busy,
    position: PopupMenuPosition.under,
    onSelected: _onMainMenuSelected,
    itemBuilder: (_) => buildConfigurableMenuItems<String>(
      hiddenKeys: MenuVisibilityStore.instance.hiddenFor('ebook'),
      // 动态分组动作映射到固定类别键，使所有改名行、所有解散行各共用一个开关。
      keyOf: (String value) => value.startsWith('rename:')
          ? 'rename'
          : value.startsWith('delete:')
          ? 'delete'
          : value,
      settingsValue: 'menuVisibility',
      entries: <PopupMenuEntry<String>>[
        _menuItem('pdf', Icons.picture_as_pdf_outlined, '阅读本地 PDF'),
        _menuItem('import', Icons.library_add, '批量导入 txt / epub'),
        // 全书架检索独立于当前分组和状态，点条目后由阅读器按批注身份定位。
        _menuItem('annotations', Icons.format_quote, '全书架批注检索'),
        _menuItem('stats', Icons.bar_chart_outlined, '阅读统计'),
        const PopupMenuDivider(),
        _menuItem(
          'select',
          _selecting ? Icons.close : Icons.checklist,
          _selecting ? '结束批量选择' : '批量选择',
        ),
        _menuItem('switchTool', Icons.swap_horiz, '切换工具'),
        const PopupMenuDivider(),
        _menuItem('new', Icons.create_new_folder_outlined, '新建分组'),
        // 每个真实分组分别生成改名与解散入口，操作始终携带稳定身份。
        for (final EbookGroup group in _groups) ...<PopupMenuEntry<String>>[
          _menuItem(
            'rename:${group.id}',
            Icons.edit_outlined,
            '改名：${group.name}',
          ),
          _menuItem(
            'delete:${group.id}',
            Icons.folder_delete_outlined,
            '解散：${group.name}',
          ),
        ],
      ],
    ),
    child: const Padding(
      padding: EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Icon(Icons.more_horiz),
          SizedBox(width: 3),
          Text('菜单'),
        ],
      ),
    ),
  );

  /// 分派阅读「菜单」选中项；菜单值用「动作:分组id」编码分组操作。
  void _onMainMenuSelected(String value) {
    // 固定设置入口单独分派，不进入按冒号拆分组编号的分支。
    if (value == 'menuVisibility') {
      unawaited(_openMenuVisibility());
      return;
    }
    switch (value) {
      case 'pdf':
        unawaited(_openLocalPdf());
      case 'import':
        unawaited(_import());
      case 'annotations':
        unawaited(
          Navigator.of(context).push<void>(
            MaterialPageRoute<void>(
              builder: (_) => const EbookAnnotationsLibraryPage(),
            ),
          ),
        );
      case 'stats':
        unawaited(
          Navigator.of(context).push<void>(
            MaterialPageRoute<void>(
              builder: (_) => const EbookReadingStatisticsPage(),
            ),
          ),
        );
      case 'select':
        _toggleSelectionMode();
      // 工具间直接切换：打开其他工具根页，返回时仍保留阅读书架状态。
      case 'switchTool':
        unawaited(showToolSwitcher(context, 'ebook'));
      // 新建分组没有现有身份，直接走创建表单而不解析不存在的分组编号。
      case 'new':
        unawaited(_manageGroup('new'));
      default:
        // 其余只接受带合法数字分组编号的 rename:/delete: 动作，未知键忽略。
        final List<String> parts = value.split(':');
        if (parts.length != 2 ||
            (parts[0] != 'rename' && parts[0] != 'delete')) {
          return;
        }
        final int? groupId = int.tryParse(parts[1]);
        if (groupId == null) return;
        EbookGroup? target;
        for (final EbookGroup group in _groups) {
          if (group.id == groupId) target = group;
        }
        if (target != null) unawaited(_manageGroup(parts[0], target));
    }
  }

  /// 读取续读元数据，不为书架解析整本书；点击时仍重新确认最新有效身份。
  Future<void> _reloadContinue() async {
    final int revision = ++_continueRevision;
    try {
      final int? id = await EbookRepository.findLastReadBookId();
      final BookMeta? book = id == null
          ? null
          : await EbookRepository.getById(id);
      // 迟到结果不能盖过阅读器返回后更新的进度。
      if (!mounted || revision != _continueRevision) return;
      setState(() => _continueBook = book);
    } catch (_) {
      // 摘要失败不阻断书架，点击续读时原入口仍会给具体错误。
      if (mounted && revision == _continueRevision) {
        setState(() => _continueBook = null);
      }
    }
  }

  /// 销毁时取消防抖并释放搜索控制器。
  @override
  void dispose() {
    _debounce?.cancel();
    _query.dispose();
    super.dispose();
  }

  /// 按当前搜索词、排序与筛选条件重新读取书架。
  ///
  /// 一个请求同时取回书籍与分组（保证两者一致），
  /// 并用 revision 丢弃「切换筛选后到达的旧应答」。
  Future<void> _reload() async {
    // 页面已销毁就不再查询。
    if (!mounted) return;
    // 换代并进入加载态。
    final int revision = ++_revision;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      // 书籍和分组同批读取，仍用 revision 丢弃切换筛选后的迟到应答。
      final shelf = await EbookRepository.loadShelf(
        query: _query.text.trim(),
        order: _order,
        state: _state,
        groupId: _groupFilter > 0 ? _groupFilter : null,
        onlyUngrouped: _groupFilter == 0,
      );
      // 过期应答直接丢弃。
      if (!mounted || revision != _revision) return;
      setState(() {
        _books = shelf.books;
        _groups = shelf.groups;
        // 只保留仍然存在的选中项：书籍被删掉后不该继续留在选中集合里。
        _selected.retainAll(_books.map((BookMeta b) => b.id));
      });
    } catch (error) {
      if (!mounted || revision != _revision) return;
      setState(() => _error = '书架刷新失败：$error');
      // 已有书时用提示条告知，保留旧列表可继续操作。
      if (_books.isNotEmpty) _message(_error!);
    } finally {
      // 书架与续读卡片一起刷新，删除或改名后摘要不会残留旧书信息。
      if (mounted && revision == _revision) {
        setState(() => _loading = false);
        unawaited(_reloadContinue());
      }
    }
  }

  /// 书架内提示；已销毁时静默丢弃。
  void _message(String text) {
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
    }
  }

  /// 筛选或排序条件变化后重新查询，并清空选中。
  ///
  /// 清空选中是必要的：筛选后看不见的书不应该还处于被选中的状态，
  /// 否则一次批量删除会波及用户当前看不到的书。
  void _filterChanged() {
    _selected.clear();
    unawaited(_reload());
  }

  /// 搜索输入变化：防抖 300ms 后再查询。
  ///
  /// 同时立刻把 revision 自增，让正在跑的旧查询作废——
  /// 这样即使用户很快又输入，也不会先闪一下上一个关键词的结果。
  void _searchChanged(String value) {
    _debounce?.cancel();
    _revision++;
    // 搜索框清除按钮和复位入口立即反映最新关键词，不必等待查询返回。
    setState(() {});
    _debounce = Timer(const Duration(milliseconds: 300), _filterChanged);
  }

  // 结果弹窗逐项列出成功/失败，导入尚无 id 的失败也保留原文件名。
  Future<void> _report(
    String title,
    List<String> successes,
    List<EbookBatchFailure> failures,
  ) async {
    // 页面已销毁：结果没人看，直接丢弃。
    if (!mounted) return;
    // 不在最上层（例如导入时用户已经进了别的页）：先存起来，
    // 等回到这一页再补弹，不用在别人页面顶上盖一个对话框。
    if (!(ModalRoute.of(context)?.isCurrent ?? false)) {
      _pendingReport = (title, successes, failures);
      return;
    }
    await showDialog<void>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: Text(title),
        content: SizedBox(
          width: double.maxFinite,
          child: ListView(
            // shrinkWrap：内容少时按实际高度收缩，不撑满整个屏幕。
            shrinkWrap: true,
            children: <Widget>[
              // 顶部统计：成功几项、失败几项。
              Text('成功 ${successes.length} 项，失败 ${failures.length} 项'),
              // 成功项：只列名字，带一个对勾图标。
              for (final String name in successes)
                ListTile(
                  dense: true,
                  leading: const Icon(Icons.check_circle_outline),
                  title: Text(name),
                ),
              // 失败项：名字 + 具体错误原因，便于用户判断是格式不支持还是文件损坏。
              for (final EbookBatchFailure failure in failures)
                ListTile(
                  dense: true,
                  leading: const Icon(Icons.error_outline),
                  title: Text(failure.label),
                  subtitle: Text(failure.error),
                ),
            ],
          ),
        ),
        actions: <Widget>[
          // 只有一个「知道了」：结果弹窗是通知性的，不需要用户做选择。
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('知道了'),
          ),
        ],
      ),
    );
  }

  /// 从系统选择器导入一本或多本书（txt / epub）。
  ///
  /// 逐本导入并**逐本记录成败**：某一本损坏或编码异常不该让整批失败，
  /// 最后统一用一个结果弹窗把成功与失败都列给用户。
  /// 每本导入前更新进度标签，让用户知道进行到第几本。
  Future<void> _import() async {
    // 已有批量操作在进行时拒绝重复进入。
    if (_busy) return;
    setState(() {
      _busy = true;
      _busyLabel = '选择导入文件';
    });
    final List<String> successes = <String>[];
    final List<EbookBatchFailure> failures = <EbookBatchFailure>[];
    try {
      final List<PlatformFile> files = await FilePicker.pickFiles(
        type: FileType.custom,
        allowedExtensions: const <String>['txt', 'epub'],
      );
      // 用户取消选择：直接结束，不弹结果。
      if (files.isEmpty) return;
      // 逐本处理，避免一本出错中断整批。
      for (int index = 0; index < files.length; index++) {
        final PlatformFile file = files[index];
        if (mounted) {
          setState(
            () => _busyLabel = '导入 ${index + 1}/${files.length}：${file.name}',
          );
        }
        try {
          // 有的文件提供方不返回真实路径，这种只能跳过并记为失败。
          if (file.path == null) throw StateError('文件提供方未返回可读取路径');
          final BookMeta book = await EbookRepository.importBook(
            sourcePath: file.path!,
            originalName: file.name,
          );
          successes.add('${file.name} → ${book.title}');
        } catch (error) {
          // 单本失败只记录，继续处理下一本。
          failures.add(EbookBatchFailure(label: file.name, error: '$error'));
        }
      }
      // 全部处理完再统一刷新书架，避免中途反复重排列表。
      await _reload();
      await _report('批量导入结果', successes, failures);
    } catch (error) {
      // 这里是「整批都没能开始」的错误（如文件选择器不可用）。
      _message('文件选择失败：$error');
    } finally {
      if (mounted) {
        // 无论成败都解除忙碌锁并清掉进度文案，页面已销毁则不再 setState。
        setState(() {
          _busy = false;
          _busyLabel = null;
        });
      }
    }
  }

  /// 执行一次会改动的操作：上锁 → 执行 → 提示 → 刷新。
  ///
  /// 失败时**不刷新**：数据没变，刷新只会让列表闪一下。
  /// 成功后才刷新，保证界面与数据库一致。
  Future<void> _change(Future<void> Function() action, String success) async {
    // 已有操作在进行时不并发执行。
    if (_busy) return;
    setState(() => _busy = true);
    try {
      try {
        await action();
      } catch (error) {
        // 写失败就到此为止：不提示成功，也不刷新。
        _message('保存失败：$error');
        return;
      }
      _message(success);
      await _reload();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  // 状态/分组逐本调用已有批量接口，准确报告部分失败，不把全部成功当作默认。
  /// 批量操作：对每本书调用同一个动作，并逐本报告成败。
  ///
  /// 刻意逐本调用而不是「一条 SQL 改全部」：
  /// 这样某本失败时能准确告诉用户是哪一本，而不是整批回滚后什么都不清楚。
  Future<void> _runBatch(
    List<BookMeta> books,
    String title,
    Future<void> Function(int id) action,
  ) async {
    // 没有选中项或已有操作在进行时不执行。
    if (_busy || books.isEmpty) return;
    setState(() {
      _busy = true;
      _busyLabel = title;
    });
    final List<String> successes = <String>[];
    final List<EbookBatchFailure> failures = <EbookBatchFailure>[];
    try {
      for (final BookMeta book in books) {
        try {
          // 单本成功就记下来，失败继续处理下一本。
          await action(book.id);
          successes.add(book.title);
        } catch (error) {
          // 带上书籍 ID，方便用户之后精确定位是哪一本出了问题。
          failures.add(
            EbookBatchFailure(id: book.id, label: book.title, error: '$error'),
          );
        }
      }
      await _reload();
      // 无论全部成功还是部分失败，都用结果弹窗如实汇报。
      await _report(title, successes, failures);
    } finally {
      if (mounted) {
        // 导入结束：解锁并清掉进度文案，让列表恢复可操作。
        setState(() {
          _busy = false;
          _busyLabel = null;
        });
      }
    }
  }

  /// 修改书名。
  Future<void> _rename(BookMeta book) async {
    final String? title = await showEbookTextDialog(
      context,
      title: '修改书名',
      initialValue: book.title,
      label: '书名',
    );
    // 用户取消改名就不写库。
    if (!mounted || title == null) return;
    await _change(() => EbookRepository.rename(book.id, title), '书名已保存');
  }

  /// 删除一本或多本书的私有副本（需确认）。
  ///
  /// 确认文案要说明三件事：删的是**应用内副本**、不影响原文件、
  /// 以及若该书正在朗读会先停止（其它书不受影响）。
  Future<void> _deleteBooks(List<BookMeta> books) async {
    // 没有目标或已有操作在进行时不执行。
    if (_busy || books.isEmpty) return;
    final List<int> ids = books.map((BookMeta book) => book.id).toList();
    final bool? yes = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: Text('删除 ${books.length} 本书的私有副本？'),
        content: const Text(
          '删除应用内副本、书签、批注与进度，不影响原文件。若待删除书籍有后台朗读，将先停止该书朗读；其他书的朗读不受影响。部分失败会逐本报告。',
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('确认删除'),
          ),
        ],
      ),
    );
    if (!mounted || yes != true || _busy) return;
    // 用户确认删除后才锁住界面并显示进度，避免连点触发多次删除。
    setState(() {
      _busy = true;
      _busyLabel = '删除私有副本';
    });
    try {
      final EbookSpeechClient speech = EbookSpeechClient.instance;
      try {
        // attach只同步会话，不启服务；确认后再检查，防止弹窗等待期间切换了朗读书。
        await speech.attach();
        final EbookSpeechState state = speech.state;
        if (state.hasSession && ids.contains(state.bookId)) {
          await speech.stop();
        }
      } catch (error) {
        // 未收到停止确认就不能删除副本，让后台继续读已删书不是可接受的兜底。
        _message('无法确认后台朗读已停止，删除未执行：$error');
        return;
      }
      final EbookBatchReport report = await EbookRepository.deleteBooks(ids);
      await _reload();
      await _report('批量删除结果', <String>[
        for (final BookMeta book in books)
          if (report.successIds.contains(book.id)) book.title,
      ], report.failures);
    } catch (error) {
      _message('删除请求失败：$error');
    } finally {
      if (mounted) {
        // 删除流程结束（含失败）都要解锁，让用户能继续操作其它书。
        setState(() {
          _busy = false;
          _busyLabel = null;
        });
      }
    }
  }

  /// 弹出分组选择框；返回分组 ID，`0` 表示「未分组」，null 表示取消。
  ///
  /// 用 0 而不是 null 表示「未分组」：null 留给「用户取消」，
  /// 两者必须能区分开，否则取消也会被当成「移到未分组」。
  Future<int?> _chooseGroup() => showDialog<int>(
    context: context,
    builder: (BuildContext dialogContext) => SimpleDialog(
      title: const Text('选择分组'),
      children: <Widget>[
        SimpleDialogOption(
          onPressed: () => Navigator.pop(dialogContext, 0),
          child: const Text('未分组'),
        ),
        for (final EbookGroup group in _groups)
          SimpleDialogOption(
            onPressed: () => Navigator.pop(dialogContext, group.id),
            child: Text(group.name),
          ),
      ],
    ),
  );

  /// 把选中的书批量移到一个分组（或未分组）。
  Future<void> _assign(List<BookMeta> books) async {
    final int? group = await _chooseGroup();
    // 用户取消选择就什么都不改。
    if (!mounted || group == null) return;
    await _runBatch(
      books,
      '分组调整结果',
      (int id) =>
          // 0 在这个接口里要翻译成 null，表示「不属于任何分组」。
          EbookRepository.assignGroup(<int>[id], group == 0 ? null : group),
    );
  }

  /// 分组的三种管理动作：新建、改名、解散。
  ///
  /// 解散分组要确认，且文案明确「书籍、批注、进度都保留，只是回到未分组」——
  /// 用户最担心的就是解散分组会不会把书也删了。
  /// 如果当前正在按被解散的分组筛选，筛选条件同时切回「未分组」。
  Future<void> _manageGroup(String action, [EbookGroup? group]) async {
    // 有操作在进行时不进入管理流程。
    if (_busy) return;
    if (action == 'delete') {
      final bool? yes = await showDialog<bool>(
        context: context,
        builder: (BuildContext dialogContext) => AlertDialog(
          title: Text('解散「${group!.name}」？'),
          content: const Text('所有书返回未分组，书籍、批注和进度都保留。'),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('取消'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('解散'),
            ),
          ],
        ),
      );
      // 用户取消解散。
      if (!mounted || yes != true) return;
      await _change(() async {
        await EbookRepository.deleteGroup(group!.id);
        // 当前筛选正指向这个分组时，切回「未分组」，避免筛出一个已不存在的分组。
        if (_groupFilter == group.id) _groupFilter = 0;
      }, '分组已解散，书籍已回到未分组');
      return;
    }
    final String? name = await showEbookTextDialog(
      context,
      title: group == null ? '新建分组' : '修改分组名',
      initialValue: group?.name ?? '',
      label: '分组名',
    );
    if (!mounted || name == null) return;
    await _change(() async {
      if (group == null) {
        await EbookRepository.addGroup(name);
      } else {
        await EbookRepository.renameGroup(group.id, name);
      }
    }, '分组已保存');
  }

  // 点书卡传入 ID；只有「继续上次阅读」不传 ID，点击时才在全书架找续读目标。
  Future<void> _open({int? bookId}) async {
    if (_opening || _busy) return;
    setState(() => _opening = true);
    try {
      int? targetId = bookId;
      if (targetId == null) {
        try {
          targetId = await EbookRepository.findLastReadBookId();
        } catch (error) {
          // 只在页面仍在且处于最上层时提示，避免旧页的错误弹到当前页上。
          if (mounted && (ModalRoute.of(context)?.isCurrent ?? false)) {
            _message('查找续读书籍失败：$error');
          }
          return;
        }
        // 等待只读查询时可能离开书架、开始批量操作或被其他路由覆盖，不抢占上层页面。
        if (!mounted ||
            _busy ||
            _selecting ||
            !(ModalRoute.of(context)?.isCurrent ?? false)) {
          return;
        }
        if (targetId == null) {
          _message('暂无可继续阅读的书籍');
          return;
        }
      }
      final int id = targetId;
      await Navigator.of(context).push(
        MaterialPageRoute<void>(
          // 两种入口都只传 ID，沿用阅读器的原位置、朗读协调和正文停留统计。
          settings: RouteSettings(name: '/ebook-reader/$id'),
          builder: (_) => ReaderPage(bookId: id),
        ),
      );
    } finally {
      if (mounted) setState(() => _opening = false);
    }
    await _reload();
  }

  /// 切换某本书的选中状态。
  ///
  /// `Set.add` 返回 false 说明本来就在集合里，这时改为移除——
  /// 一个方法同时兼顾「选中」和「取消选中」。
  void _toggle(int id) => setState(() {
    if (!_selected.add(id)) _selected.remove(id);
  });

  /// 由选中 ID 集合取回完整的书籍对象，供批量操作使用。
  List<BookMeta> get _selectedBooks =>
      _books.where((BookMeta b) => _selected.contains(b.id)).toList();

  /// 由分组 ID 取分组名；找不到或 id 为空时统一显示「未分组」。
  String _groupName(int? id) =>
      _groups.where((EbookGroup g) => g.id == id).firstOrNull?.name ?? '未分组';
  // #endregion

  // 入口放在可滚动的书架顶部；即使筛后为空也能点击，不挤占窄屏的固定筛选区。
  Widget _continueButton() {
    final BookMeta? book = _continueBook;
    final int chapter = book == null
        ? 0
        : ((book.anchorChapter ?? book.lastChapter) + 1).clamp(
            1,
            book.chapterCount < 1 ? 1 : book.chapterCount,
          );
    return Card(
      child: ListTile(
        leading: const Icon(Icons.menu_book),
        title: Text(
          book?.title ?? '继续上次阅读',
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
        subtitle: Text(
          book == null
              ? '点击查找最近阅读的书籍'
              : book.chapterCount > 0
              ? '继续阅读 · 第 $chapter / ${book.chapterCount} 章'
              : '继续阅读 · 从上次保存的位置打开',
        ),
        trailing: const Icon(Icons.chevron_right),
        onTap: _busy || _opening ? null : () => unawaited(_open()),
      ),
    );
  }

  /// 清除搜索与分组、阅读状态筛选，排序继续沿用用户当前选择。
  void _clearFilters() {
    _debounce?.cancel();
    // 清选后再读取，确保隐藏在其他条件下的书不会被批量操作。
    setState(() {
      _query.clear();
      _groupFilter = -1;
      _state = null;
      _selected.clear();
    });
    unawaited(_reload());
  }

  // #region 可筛选与批量选择的书架
  @override
  Widget build(BuildContext context) {
    final bool current = ModalRoute.isCurrentOf(context) ?? true;
    // 之前有未展示的导入结果（当时页面不在最上层）→ 回到这一页时补弹一次。
    // 用 addPostFrameCallback 避免在 build 里直接开对话框。
    if (current && _pendingReport != null) {
      final (String, List<String>, List<EbookBatchFailure>) report =
          _pendingReport!;
      _pendingReport = null;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        // 首帧后再次确认页面仍在，迟到导入报告不能使用已销毁的context。
        if (mounted) unawaited(_report(report.$1, report.$2, report.$3));
      });
    }
    return Scaffold(
      appBar: AppBar(
        // 批量选择时标题改成「已选 N 本」，不再显示「阅读」。
        title: Text(_selecting ? '已选 ${_selected.length} 本' : '阅读'),
        actions: <Widget>[
          // 多选时仅保留一个一键退出按钮；其余原标题栏入口全部收进下方「菜单」。
          if (_selecting)
            IconButton(
              tooltip: '结束批量选择',
              onPressed: _busy ? null : _toggleSelectionMode,
              icon: const Icon(Icons.close),
            ),
          _mainMenu(),
        ],
      ),
      // 窗口变矮、大字或键盘出现时，页头可独立滚动，列表仍保留可见空间。
      body: LayoutBuilder(
        builder: (BuildContext context, BoxConstraints limits) => Column(
          children: <Widget>[
            // 控制区最高占一半高度，搜索、筛选与批量工具条超出时可滚动。
            ConstrainedBox(
              constraints: BoxConstraints(maxHeight: limits.maxHeight * 0.5),
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    // 搜索框与下方书卡同宽：左右留白和列表一致，上下边缘才对得齐。
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                      child: TextField(
                        // 搜索框：输入后由 _searchChanged 做 300ms 防抖再筛选。
                        controller: _query,
                        enabled: !_busy,
                        onChanged: _searchChanged,
                        decoration: InputDecoration(
                          prefixIcon: const Icon(Icons.search),
                          hintText: '搜索书名',
                          suffixIcon: _query.text.isEmpty
                              ? null
                              : IconButton(
                                  tooltip: '清空搜索',
                                  onPressed: _busy
                                      ? null
                                      : () {
                                          // 仅清搜索时保留其余筛选，完整复位由筛选条明确提供。
                                          _query.clear();
                                          _searchChanged('');
                                          // 清空关键词后刷新输入后缀显示，筛选读取仍由原防抖入口统一处理。
                                          setState(() {});
                                        },
                                  icon: const Icon(Icons.close),
                                ),
                        ),
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 8,
                      ),
                      child: Wrap(
                        spacing: 8,
                        runSpacing: 2,
                        children: <Widget>[
                          // 排序：默认按导入顺序；改了排序要重置防抖计时并重筛。
                          AppFilterChip<BookSortOrder>(
                            tooltip: '排序方式',
                            icon: Icons.sort,
                            label: _order.label,
                            value: _order,
                            active: _order != BookSortOrder.imported,
                            enabled: !_busy,
                            choices: <(BookSortOrder, String)>[
                              // 完整列出排序枚举，不依赖下标猜测展示名称或排序含义。
                              for (final BookSortOrder order
                                  in BookSortOrder.values)
                                (order, order.label),
                            ],
                            onSelected: (BookSortOrder value) {
                              // 排序选择先发布给控件，再由统一筛选入口读取相同排序结果。
                              setState(() => _order = value);
                              _filterChanged();
                            },
                          ),
                          // 「全部状态」不是枚举里的一员，用序号 -1 表示；菜单里对应的选项不会出现。
                          AppFilterChip<int>(
                            tooltip: '按阅读状态筛选',
                            icon: Icons.auto_stories_outlined,
                            label: _state?.label ?? '全部状态',
                            value: _state?.index ?? -1,
                            active: _state != null,
                            enabled: !_busy,
                            choices: <(int, String)>[
                              (-1, '全部状态'),
                              // 阅读状态枚举生成筛选选项，全部状态保留独立空身份。
                              for (final BookReadState state
                                  in BookReadState.values)
                                (state.index, state.label),
                            ],
                            onSelected: (int index) {
                              // -1 表示「全部状态」，映射回 null；其余按索引取枚举。
                              setState(
                                () => _state = index < 0
                                    ? null
                                    : BookReadState.values[index],
                              );
                              _filterChanged();
                            },
                          ),
                          // 分组筛选：-1 全部、0 未分组、其余按分组 ID。
                          // 若选中的分组已不存在，value 会回落为 -1，菜单不会显示成空选项。
                          AppFilterChip<int>(
                            tooltip: '按分组筛选',
                            icon: Icons.folder_outlined,
                            label: _groupFilter == -1
                                ? '全部分组'
                                : _groupFilter == 0
                                ? '未分组'
                                : _groupName(_groupFilter),
                            value:
                                _groups.any(
                                      (EbookGroup g) => g.id == _groupFilter,
                                    ) ||
                                    _groupFilter <= 0
                                ? _groupFilter
                                : -1,
                            active: _groupFilter != -1,
                            enabled: !_busy,
                            choices: <(int, String)>[
                              (-1, '全部分组'),
                              (0, '未分组'),
                              // 分组按真实ID构造选项，改名后仍指向同一组资料。
                              for (final EbookGroup group in _groups)
                                (group.id, group.name),
                            ],
                            onSelected: (int value) {
                              // 仅切换筛选身份后重读，不把筛选动作当作修改书籍所属分组。
                              setState(() => _groupFilter = value);
                              _filterChanged();
                            },
                          ),
                          // 条件生效才展示复位，书架空态也可以一步回到全部书籍。
                          if (_query.text.isNotEmpty ||
                              _groupFilter != -1 ||
                              _state != null)
                            TextButton.icon(
                              onPressed: _busy ? null : _clearFilters,
                              icon: const Icon(
                                Icons.filter_alt_off_outlined,
                                size: 18,
                              ),
                              label: const Text('清除筛选'),
                            ),
                        ],
                      ),
                    ),
                    // 批量选择工具条：只在 _selecting 时出现。
                    // 四个动作：全选当前列表、改状态、移动分组、确认删除。
                    if (_selecting)
                      Wrap(
                        spacing: 8,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: <Widget>[
                          // 全选：只选「当前筛选结果」，不是全部书。
                          TextButton(
                            onPressed: _busy
                                ? null
                                // 全选只收集当前显示书籍，先清空旧范围以免误操作隐藏条目。
                                : () => setState(() {
                                    _selected.clear();
                                    _selected.addAll(
                                      _books.map((BookMeta b) => b.id),
                                    );
                                  }),
                            child: const Text('全选当前列表'),
                          ),
                          // 批量改阅读状态：选中了才能用。
                          PopupMenuButton<BookReadState>(
                            tooltip: '批量状态',
                            enabled: !_busy && _selected.isNotEmpty,
                            onSelected: (BookReadState state) => unawaited(
                              _runBatch(
                                _selectedBooks,
                                '状态调整结果',
                                (int id) => EbookRepository.setReadStates(<int>[
                                  id,
                                ], state),
                              ),
                            ),
                            itemBuilder: (_) => <PopupMenuEntry<BookReadState>>[
                              // 批量状态菜单列出所有合法状态，提交仍由逐书结果收尾。
                              for (final BookReadState state
                                  in BookReadState.values)
                                PopupMenuItem(
                                  value: state,
                                  child: Text(state.label),
                                ),
                            ],
                            child: const Padding(
                              padding: EdgeInsets.all(12),
                              child: Text('改状态'),
                            ),
                          ),
                          // 批量移动分组：需要至少选一本。
                          TextButton(
                            onPressed: _busy || _selected.isEmpty
                                ? null
                                : () => _assign(_selectedBooks),
                            child: const Text('移动分组'),
                          ),
                          // 批量删除：同样要求有选中；确认与影响说明在 _deleteBooks 里。
                          TextButton(
                            onPressed: _busy || _selected.isEmpty
                                ? null
                                : () => _deleteBooks(_selectedBooks),
                            child: const Text('确认删除'),
                          ),
                        ],
                      ),
                    // 正在进行的耗时操作的说明文字（如导入到第几本）。
                    if (_busyLabel != null)
                      Padding(
                        padding: const EdgeInsets.all(8),
                        child: Text(_busyLabel!),
                      ),
                    // 加载或操作时的顶部细进度条。
                    if (_loading || _busy)
                      const LinearProgressIndicator(minHeight: 2),
                  ],
                ),
              ),
            ),
            Expanded(
              // 空列表：没有书或筛选后无结果，都走这个分支；
              // 有错误就显示错误与「重试」，否则说明当前状态（加载中/无匹配）。
              child: _books.isEmpty
                  ? ListView(
                      padding: const EdgeInsets.all(12),
                      children: <Widget>[
                        // 非批量模式才显示续读入口，避免把续读动作误当成可选中的书。
                        if (!_selecting) _continueButton(),
                        const SizedBox(height: 12),
                        // 初次空架引导导入，筛选空结果引导复位，不把两种状态混成一条说明。
                        if (_error == null && !_loading)
                          AppEmptyState(
                            icon: Icons.menu_book_outlined,
                            title:
                                _query.text.isNotEmpty ||
                                    _groupFilter != -1 ||
                                    _state != null
                                ? '没有符合条件的书籍'
                                : '书架还是空的',
                            message:
                                _query.text.isNotEmpty ||
                                    _groupFilter != -1 ||
                                    _state != null
                                ? '可以清除搜索和筛选，查看全部书籍。'
                                : '支持从本机导入 TXT 和 EPUB。',
                            actionLabel:
                                _query.text.isNotEmpty ||
                                    _groupFilter != -1 ||
                                    _state != null
                                ? '清除筛选'
                                : '导入书籍',
                            onAction: _busy
                                ? null
                                : _query.text.isNotEmpty ||
                                      _groupFilter != -1 ||
                                      _state != null
                                ? _clearFilters
                                : _import,
                          )
                        else
                          Center(child: Text(_error ?? '正在读取书架…')),
                        // 读取失败单独给重试，不与空书架或筛选无结果混成一种状态。
                        if (_error != null)
                          Center(
                            child: TextButton(
                              onPressed: _reload,
                              child: const Text('重试'),
                            ),
                          ),
                      ],
                    )
                  // 有书时沿用下拉刷新与原列表，避免重做后丢掉读者的滚动位置习惯。
                  : RefreshIndicator(
                      onRefresh: _reload,
                      // 正常列表：非选择态时首项是「继续上次阅读」，其余是书卡。
                      child: ListView.builder(
                        padding: const EdgeInsets.all(12),
                        // 续读入口始终面向全书架；选区态不显示它，也不把它当成当前列表中的书。
                        itemCount: _books.length + (_selecting ? 0 : 1),
                        itemBuilder: (BuildContext context, int index) {
                          // 非选择态的第 0 项固定是续读入口，它不是一本书。
                          if (!_selecting && index == 0) {
                            return _continueButton();
                          }
                          final BookMeta book =
                              _books[index - (_selecting ? 0 : 1)];
                          return Card(
                            child: ListTile(
                              // 点击：选择态是勾选；否则打开阅读。
                              onTap: _busy
                                  ? null
                                  : () => _selecting
                                        ? _toggle(book.id)
                                        : unawaited(_open(bookId: book.id)),
                              // 长按：进入选择态并顺手选中这一本。
                              onLongPress: _busy
                                  ? null
                                  : () {
                                      // 长按先进入选择模式再选中当前书，操作语义与普通打开阅读分开。
                                      setState(() => _selecting = true);
                                      _toggle(book.id);
                                    },
                              // 左侧：选择态显示复选框；否则显示置顶图标。
                              leading: _selecting
                                  ? Checkbox(
                                      value: _selected.contains(book.id),
                                      onChanged: _busy
                                          ? null
                                          : (_) => _toggle(book.id),
                                    )
                                  // 非选择态显示封面缩略图（EPUB 原封面或按书名生成的封面）。
                                  : EbookCoverThumb(
                                      bookId: book.id,
                                      title: book.title,
                                      format: book.format,
                                    ),
                              title: Text(
                                book.title,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                              ),
                              subtitle: Text(
                                // 副标题：格式 · 阅读状态 · 分组，第二行是章节数。
                                '${book.format.toUpperCase()} · ${book.readState.label} · ${_groupName(book.groupId)}\n${book.chapterCount} 章',
                              ),
                              // 行尾菜单：选择态隐藏（此时操作都走顶部批量工具条）。
                              trailing: _selecting
                                  ? null
                                  : PopupMenuButton<String>(
                                      tooltip: '管理书籍',
                                      enabled: !_busy,
                                      onSelected: (String action) {
                                        // 动作按字符串分派：rename/pin/group/delete 是固定命令，
                                        // 其余值是阅读状态名（枚举 byName 解析）。
                                        switch (action) {
                                          // 改名只作用于当前书，原副本、批注和阅读位置保持同一身份。
                                          case 'rename':
                                            unawaited(_rename(book));
                                          // 置顶切换沿用仓库写入与统一刷新，界面不先伪造持久化成功。
                                          case 'pin':
                                            unawaited(
                                              _change(
                                                () => EbookRepository.setPinned(
                                                  book.id,
                                                  !book.isPinned,
                                                ),
                                                book.isPinned ? '已取消置顶' : '已置顶',
                                              ),
                                            );
                                          // 分组分派使用当前书的稳定身份，复用原确认与失败反馈。
                                          case 'group':
                                            unawaited(
                                              _assign(<BookMeta>[book]),
                                            );
                                          // 删除进入原影响说明与确认流程，菜单选择本身不直接移除书籍。
                                          case 'delete':
                                            unawaited(
                                              _deleteBooks(<BookMeta>[book]),
                                            );
                                          // 其余合法菜单值按阅读状态处理，批量封装继续保留逐项结果。
                                          default:
                                            // 其余值都是 BookReadState 的名字。
                                            unawaited(
                                              _runBatch(
                                                <BookMeta>[book],
                                                '状态调整结果',
                                                (int id) =>
                                                    EbookRepository.setReadStates(
                                                      <int>[id],
                                                      BookReadState.values
                                                          .byName(action),
                                                    ),
                                              ),
                                            );
                                        }
                                      },
                                      itemBuilder: (_) =>
                                          <PopupMenuEntry<String>>[
                                            // 固定命令项：改书名、置顶/取消、移动分组。
                                            const PopupMenuItem(
                                              value: 'rename',
                                              child: Text('修改书名'),
                                            ),
                                            PopupMenuItem(
                                              value: 'pin',
                                              child: Text(
                                                book.isPinned ? '取消置顶' : '置顶',
                                              ),
                                            ),
                                            const PopupMenuItem(
                                              value: 'group',
                                              child: Text('移动分组'),
                                            ),
                                            // 动态项：所有阅读状态，每项一个菜单项。
                                            for (final BookReadState state
                                                in BookReadState.values)
                                              PopupMenuItem(
                                                value: state.name,
                                                child: Text(state.label),
                                              ),
                                            // 危险项放最后：删除私有副本。
                                            const PopupMenuItem(
                                              value: 'delete',
                                              child: Text('删除私有副本'),
                                            ),
                                          ],
                                    ),
                            ),
                          );
                        },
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
