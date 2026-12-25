// ─────────────────────────────────────────────────────────────
// 职责：管理网页收藏、本地 HTML、单层文件夹和历史，并明确选择 HTML 书签预览导入或导出。
// 对外入口：BrowserLibrarySection、showBrowserLibrary()；选中网址返回给调用页。
// 取舍：只依赖本模块的纯模型与仓库；表单独立持有输入，列表用请求代数
//       丢弃过期读取，提交与刷新分开报告，避免把已落库的操作误说成失败。
//       历史按访问 ID 勾选；换搜索/刷新/切换清选，分页追加不自动扩大选区。
// ─────────────────────────────────────────────────────────────

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../../theme/app_empty_state.dart';
// 模型直接来自纯层，仓库只引入读写入口，不让兼容导出改变界面的依赖方向。
import 'browser_bookmark_export.dart';
import 'browser_bookmark_import.dart';
import 'browser_bookmark_import_flow.dart';
import 'browser_domain.dart';
import 'browser_local_html_import_flow.dart';
import 'browser_local_html_store.dart';
import 'browser_local_html_uri.dart';
import 'browser_repository.dart' show BrowserRepository;
import 'browser_script_page.dart' show BrowserScriptPage;
import 'browser_script_store.dart' show BrowserScriptStore, siteKeyOfUrl;

// ── 公开入口：调用页只选择初始页签，不承担管理页的读写状态 ──────────

/// 浏览器资料库的三个平级页签；不把文件夹扩展成多层目录。
enum BrowserLibrarySection {
  /// 收藏的网址，可按默认收藏或手动文件夹筛选。
  bookmarks,

  /// 全部访问历史，按本地日期分组并通过时间与 ID 锚点翻页。
  history,

  /// 单层文件夹管理，删除文件夹不会删除其中的收藏。
  folders,
}

/// 打开全屏资料管理页，点击收藏或历史返回网址，取消或返回则返回 null。
/// 管理页自行保存并刷新；调用方拿到结果后再决定是否导航和刷新收藏态。
Future<String?> showBrowserLibrary({
  required BuildContext context,
  BrowserLibrarySection initialSection = BrowserLibrarySection.bookmarks,
}) {
  return Navigator.of(context).push<String>(
    MaterialPageRoute<String>(
      builder: (_) => _BrowserLibraryPage(initialSection: initialSection),
    ),
  );
}

// 菜单把网页书签导入、本地 HTML 导入和书签导出合在一个入口，避免窄屏标题被多个图标挤没。
enum _BookmarkTransfer { importLocalHtml, importBookmarksHtml, exportHtml }

// ── 页面状态：分类保存搜索输入，切换页签不会丢失用户的搜索条件 ────────

// 页面保持私有，防止外部绕过统一的返回网址入口耦合内部状态。
class _BrowserLibraryPage extends StatefulWidget {
  /// 构造：initialSection 只决定打开时停在哪个页签，之后由页面自己维护。
  const _BrowserLibraryPage({required this.initialSection});

  /// 打开时默认选中的页签（收藏 / 历史 / 文件夹）。
  final BrowserLibrarySection initialSection;

  /// 创建页面状态；三个页签的搜索、加载与选区状态都活在这个状态里。
  @override
  State<_BrowserLibraryPage> createState() => _BrowserLibraryPageState();
}

/// 收藏与历史管理页的状态：三个页签各自维护搜索、快照、加载与错误。
///
/// 三个页签共用一把「操作锁」和一套读取代数机制：
/// 任何写入期间禁用其它写入口，避免在旧快照上连续提交两笔；
/// 每次读取带一个递增代数，迟到的旧结果只会被丢弃，不会覆盖新列表。
class _BrowserLibraryPageState extends State<_BrowserLibraryPage> {
  // 多取一条只用于判断还有下一页，不以偏移量翻页，避免删除导致漏行。
  static const int _historyPageSize = 80;
  // 搜索输入的防抖时长：打字间隙够长就少查几次，又不至于让用户觉得卡。
  static const Duration _searchDelay = Duration(milliseconds: 300);

  // 输入和滚动控制器归当前路由所有，关闭页面时统一释放。
  final TextEditingController _bookmarkSearch = TextEditingController();
  final TextEditingController _historySearch = TextEditingController();
  final TextEditingController _folderSearch = TextEditingController();
  final ScrollController _historyScroll = ScrollController();
  Timer? _bookmarkDebounce;
  Timer? _historyDebounce;
  late BrowserLibrarySection _section;

  // 收藏与文件夹一起发布快照，避免筛选器与编辑表单看到不一致的文件夹。
  List<BookmarkItem> _bookmarks = const <BookmarkItem>[];
  // 本地 HTML 不归属手动文件夹；所有视图与默认收藏视图里按名称参与搜索与展示。
  List<BrowserLocalHtmlDocument> _localHtml = const <BrowserLocalHtmlDocument>[];
  List<BookmarkFolder> _folders = const <BookmarkFolder>[];
  int? _selectedFolderId;
  bool _unfiledOnly = false;
  bool _catalogLoaded = false;
  bool _catalogLoading = false;
  String? _catalogError;
  int _catalogGeneration = 0;
  // 按网站而非收藏 ID 标记脚本，同站的多条收藏展示一致的生效状态。
  Set<String> _scriptSites = <String>{};
  bool _scriptSitesKnown = false;

  // 历史的代数也覆盖翻页；新搜索或刷新使此前所有分页请求失效。
  List<HistoryItem> _history = const <HistoryItem>[];
  String _historyAppliedQuery = '';
  int _historyTotal = 0;
  HistoryCursor? _historyCursor;
  bool _historyLoaded = false;
  bool _historyLoading = false;
  bool _historyLoadingMore = false;
  bool _historyHasMore = false;
  String? _historyError;
  String? _historyMoreError;
  int _historyGeneration = 0;

  // 选区只保存访问身份，重复网址仍是不同条目；不能用 URL 或列表下标代替主键。
  bool _historySelecting = false;
  final Set<int> _selectedHistoryIds = <int>{};

  // 锁覆盖确认、提交和提交后的刷新，不能在旧快照上连续发起另一笔写入。
  bool _operationBusy = false;

  /// 收藏页签能否写入：不在操作中、列表已加载且没有错误。
  ///
  /// 读取失败时禁用所有写入口，是为了避免用户在看不到真实列表的情况下
  /// 继续修改数据，把状态弄得更乱。
  bool get _canWriteCatalog =>
      !_operationBusy &&
      _catalogLoaded &&
      !_catalogLoading &&
      _catalogError == null;

  /// 历史页签能否写入：比收藏多两个条件——不在翻页中、翻页也没有错误。
  bool get _canWriteHistory =>
      !_operationBusy &&
      _historyLoaded &&
      !_historyLoading &&
      !_historyLoadingMore &&
      _historyError == null &&
      _historyMoreError == null;

  /// 当前页签是否正在读取；刷新按钮与加载态显示共用。
  bool get _currentLoading => _section == BrowserLibrarySection.history
      ? _historyLoading
      : _catalogLoading;

  /// 当前页签对应的搜索框控制器，切换页签时保留各自输入。
  TextEditingController get _currentSearch => switch (_section) {
    BrowserLibrarySection.bookmarks => _bookmarkSearch,
    BrowserLibrarySection.history => _historySearch,
    BrowserLibrarySection.folders => _folderSearch,
  };

  /// 首帧前确定初始页签，并只加载该页签需要的数据。
  ///
  /// 历史按需加载：用户可能只想看收藏，没必要一进来就查一遍历史表。
  @override
  void initState() {
    super.initState();
    _section = widget.initialSection;
    unawaited(_refreshCatalog());
    // 只有初始页签是历史时才额外拉一次历史，避免多余查询。
    if (_section == BrowserLibrarySection.history) {
      unawaited(_refreshHistory());
    }
  }

  /// 销毁时作废在途读取并释放控制器。
  ///
  /// 代数先 +1 再释放控制器：这样即使有回调刚好在排队，
  /// 它醒来时发现代数不匹配就会退出，不会碰到已释放的控制器。
  @override
  void dispose() {
    // 先作废读取再释放控制器，迟到回调只能退出而不能修改已销毁页面。
    _catalogGeneration++;
    _historyGeneration++;
    _bookmarkDebounce?.cancel();
    _historyDebounce?.cancel();
    _bookmarkSearch.dispose();
    _historySearch.dispose();
    _folderSearch.dispose();
    _historyScroll.dispose();
    super.dispose();
  }

  // ── 读取与搜索：旧列表可保留作参考，但读取失败时禁用全部写入口 ──────

  /// 读取收藏页签的数据：文件夹列表 + 当前筛选条件下的收藏。
  ///
  /// 返回是否成功，供调用方决定要不要提示。失败时保留旧列表作参考，
  /// 但会把错误状态发布出去，从而禁用写入口。
  Future<bool> _refreshCatalog() async {
    // 页面已经销毁就不发起读取，避免无意义的数据库查询。
    if (!mounted) return false;
    // 取消待触发的搜索防抖，避免马上又查一遍。
    _bookmarkDebounce?.cancel();
    // 取一个新代数，并快照本次的筛选条件：查询期间用户可能又改了筛选。
    final int generation = ++_catalogGeneration;
    final String query = _bookmarkSearch.text.trim();
    final int? requestedFolder = _selectedFolderId;
    final bool requestedUnfiled = _unfiledOnly;
    // 进入加载态并清掉上一次的错误，让界面立刻有反馈。
    setState(() {
      _catalogLoading = true;
      _catalogError = null;
    });

    try {
      // 目录与收藏一起读；读完后用代号丢弃过期结果，避免并发刷新互相覆盖。
      final List<BookmarkFolder> folders =
          await BrowserRepository.listFolders();
      if (!mounted || generation != _catalogGeneration) return false;

      // 文件夹被删除后回到默认收藏，让已迁回默认的原收藏仍容易找到。
      final bool missingFolder =
          requestedFolder != null &&
          !folders.any((BookmarkFolder folder) => folder.id == requestedFolder);
      final int? folderId = missingFolder ? null : requestedFolder;
      final bool unfiledOnly = missingFolder || requestedUnfiled;
      final List<BookmarkItem> bookmarks =
          await BrowserRepository.listBookmarks(
            query: query,
            folderId: folderId,
            unfiledOnly: unfiledOnly,
          );
      // 本地 HTML 没有手动文件夹归属，所以只在全部收藏和默认收藏视图按名称搜索。
      final List<BrowserLocalHtmlDocument> localHtml = folderId == null
          ? await BrowserLocalHtmlStore.list(query: query)
          : const <BrowserLocalHtmlDocument>[];
      Set<String> scriptSites = <String>{};
      bool scriptsKnown = false;
      // 脚本标记读取失败不妨碍收藏浏览，也不把未知状态显示成未设置。
      try {
        scriptSites = (await BrowserScriptStore.listSites()).toSet();
        scriptsKnown = true;
      } catch (_) {
        scriptsKnown = false;
      }
      if (!mounted || generation != _catalogGeneration) return false;

      // 读取成功：一次性替换目录与收藏快照，并同步当前选中的文件夹。
      setState(() {
        _folders = List<BookmarkFolder>.unmodifiable(folders);
        _bookmarks = List<BookmarkItem>.unmodifiable(bookmarks);
        _localHtml = localHtml;
        _scriptSites = scriptSites;
        _scriptSitesKnown = scriptsKnown;
        _selectedFolderId = folderId;
        _unfiledOnly = unfiledOnly;
        _catalogLoaded = true;
        _catalogLoading = false;
        _catalogError = null;
      });
      return true;
    } catch (error) {
      if (!mounted || generation != _catalogGeneration) return false;
      // 读取失败：保留旧列表但记录错误文案，让界面显示「读不到」而不是「没有」。
      setState(() {
        _catalogLoading = false;
        _catalogError = _readableError(error);
      });
      return false;
    }
  }

  /// 读取历史首屏：整页替换快照，并同时取总数用于显示。
  ///
  /// 为什么首屏要整体替换而不是追加：搜索条件变了就必须从头开始，
  /// 否则会把「新关键词的结果」接在「旧关键词的结果」后面，出现明显错误。
  Future<bool> _refreshHistory() async {
    // 页面已销毁就不再发起查询。
    if (!mounted) return false;
    // 取消待触发的防抖，避免马上重复查询。
    _historyDebounce?.cancel();
    // 代数 +1 让此前所有翻页请求失效；查询条件也一并快照。
    final int generation = ++_historyGeneration;
    final String query = _historySearch.text.trim();
    setState(() {
      // 首屏刷新替换整个快照，立即退出多选，失败时也不能保留旧快照的删除目标。
      _resetHistorySelection();
      // 进入加载态，并清掉两种错误（首屏错误与翻页错误）。
      _historyLoading = true;
      _historyLoadingMore = false;
      _historyError = null;
      _historyMoreError = null;
    });

    try {
      // 查询由仓库执行，统计和首屏都针对全库，而不是过滤已加载的记录。
      // 两个查询互不依赖，并行发出可以少等一个来回。
      final List<Object> results = await Future.wait<Object>(<Future<Object>>[
        BrowserRepository.listHistory(
          limit: _historyPageSize + 1,
          query: query,
        ),
        BrowserRepository.historyCount(query: query),
      ]);
      // 等待期间页面没了或查询已被新的一次取代，直接放弃这批结果。
      if (!mounted || generation != _historyGeneration) return false;
      final List<HistoryItem> rows = results[0] as List<HistoryItem>;
      // 多取的那一条只用来判断「还有下一页」，不进入列表。
      final List<HistoryItem> page = rows
          .take(_historyPageSize)
          .toList(growable: false);

      // 一次性发布整份快照，避免列表与总数短暂不一致。
      setState(() {
        _history = List<HistoryItem>.unmodifiable(page);
        // 记下这次结果对应的关键词，翻页必须沿用它，否则会串页。
        _historyAppliedQuery = query;
        _historyTotal = results[1] as int;
        // 空列表没有锚点；有数据就用最后一条作下一页的起点。
        _historyCursor = page.isEmpty ? null : _cursorFor(page.last);
        _historyHasMore = rows.length > _historyPageSize;
        _historyLoaded = true;
        _historyLoading = false;
        _historyLoadingMore = false;
        _historyError = null;
        _historyMoreError = null;
      });
      // 新条件的新结果从顶部看起，否则用户会停在上一批结果的位置。
      if (_historyScroll.hasClients) _historyScroll.jumpTo(0);
      return true;
    } catch (error) {
      // 迟到的失败不覆盖新结果。
      if (!mounted || generation != _historyGeneration) return false;
      setState(() {
        _historyLoading = false;
        _historyLoadingMore = false;
        _historyError = _readableError(error);
      });
      return false;
    }
  }

  /// 翻页加载更早的历史记录，追加在现有列表后面。
  ///
  /// 用「时间 + ID 锚点」而不是偏移量翻页：偏移量在有删除时会漏行或重复，
  /// 锚点只要求「比这条更早」，删除记录也不会打乱后续分页。
  Future<void> _loadMoreHistory() async {
    // 这些状态任意一个不满足都不该翻页：页面没了、正在写、正在读、
    // 有错误、没有下一页、或者还没有锚点。
    if (!mounted ||
        _operationBusy ||
        _historyLoading ||
        _historyLoadingMore ||
        _historyError != null ||
        !_historyHasMore ||
        _historyCursor == null) {
      return;
    }
    // 锁定本次翻页所属的代数、起点与关键词；三者必须与首屏保持一致。
    final int generation = _historyGeneration;
    final HistoryCursor before = _historyCursor!;
    final String query = _historyAppliedQuery;
    // 追加加载更早记录：先标记进行中并清掉上次的分页错误。
    setState(() {
      _historyLoadingMore = true;
      _historyMoreError = null;
    });

    try {
      final List<HistoryItem> rows = await BrowserRepository.listHistory(
        limit: _historyPageSize + 1,
        query: query,
        before: before,
      );
      // 期间若刷新过或换了搜索词，这批数据已经不属于当前列表，丢弃。
      if (!mounted || generation != _historyGeneration) return;
      final List<HistoryItem> page = rows
          .take(_historyPageSize)
          .toList(growable: false);
      // 已加载的 ID 集合，用于防止同一行被追加两次。
      final Set<int> loadedIds = _history
          .map((HistoryItem item) => item.id)
          .toSet();
      setState(() {
        // URL 可以重复；只用数据库 ID 防御性去重，绝不合并重复访问。
        _history = List<HistoryItem>.unmodifiable(<HistoryItem>[
          ..._history,
          ...page.where((HistoryItem item) => !loadedIds.contains(item.id)),
        ]);
        // 有新数据才推进锚点；空页时保留原锚点，避免把「还有更多」误判成没有。
        if (page.isNotEmpty) _historyCursor = _cursorFor(page.last);
        _historyHasMore = rows.length > _historyPageSize;
        _historyLoadingMore = false;
        _historyMoreError = null;
      });
    } catch (error) {
      // 翻页失败只影响「加载更早记录」这一行，已加载的内容继续可用。
      if (!mounted || generation != _historyGeneration) return;
      setState(() {
        _historyLoadingMore = false;
        _historyMoreError = _readableError(error);
      });
    }
  }

  // 锚点使用原时间戳；本地日期只参与展示，不能改变仓库的稳定排序键。
  /// 由一条历史记录生成翻页锚点：时间戳用毫秒原值，显示用的本地日期不参与排序。
  HistoryCursor _cursorFor(HistoryItem item) => HistoryCursor(
    id: item.id,
    visitedAtMillis: item.visitedAt.millisecondsSinceEpoch,
  );

  /// 搜索框输入变化：按当前页签分别防抖，到点再刷新对应列表。
  ///
  /// 三个页签各有独立计时器：在收藏页打字不该影响历史页正在等待的查询。
  void _onQueryChanged() {
    // 写入期间不接受新的搜索，避免与正在提交的操作互相干扰。
    if (_operationBusy) return;
    switch (_section) {
      case BrowserLibrarySection.bookmarks:
        _bookmarkDebounce?.cancel();
        // 输入一改变就使旧请求失效，不等防抖计时结束才阻止旧结果发布。
        setState(() {
          _catalogGeneration++;
          _catalogLoading = true;
          _catalogError = null;
        });
        _bookmarkDebounce = Timer(_searchDelay, () {
          if (!mounted) return;
          unawaited(_refreshCatalog());
        });
      case BrowserLibrarySection.history:
        _historyDebounce?.cancel();
        setState(() {
          // 搜索输入一改变就清选，而不是等防抖结束，避免按旧条件提交删除。
          _resetHistorySelection();
          _historyGeneration++;
          _historyLoading = true;
          _historyLoadingMore = false;
          _historyError = null;
          _historyMoreError = null;
        });
        _historyDebounce = Timer(_searchDelay, () {
          if (!mounted) return;
          unawaited(_refreshHistory());
        });
      case BrowserLibrarySection.folders:
        // 文件夹一次读取全部，名称搜索只过滤完整文件夹快照。
        setState(() {});
    }
  }

  /// 清空当前页签的搜索框并立即触发一次查询。
  void _clearSearch() {
    // 写入期间不允许改查询条件，避免正在提交的操作失去筛选上下文。
    if (_operationBusy) return;
    _currentSearch.clear();
    // 复用输入变化流程：会顺带作废旧请求并安排刷新。
    _onQueryChanged();
  }

  /// 切换页签；离开历史页时清掉选区。
  ///
  /// 历史首次打开才查询（懒加载），已经加载过就沿用快照，切回来不会重查。
  void _selectSection(int index) {
    // 写入进行中禁止切页签，否则用户会在看不到结果的情况下继续操作。
    if (_operationBusy) return;
    // 切页签时收起键盘，避免挡住了新页签的内容。
    FocusScope.of(context).unfocus();
    final BrowserLibrarySection next = BrowserLibrarySection.values[index];
    setState(() {
      // 离开历史页就清选，返回页签时不继承不可见的破坏性操作目标。
      if (next != _section) _resetHistorySelection();
      _section = next;
    });
    // 首次进入历史且当前既没有数据也没有在加载时才查询，避免重复请求。
    if (next == BrowserLibrarySection.history &&
        !_historyLoaded &&
        !_historyLoading) {
      unawaited(_refreshHistory());
    }
  }

  /// 按文件夹筛选收藏；传 unfiledOnly 表示只看「未归类」。
  ///
  /// 选中状态先落地再查询，这样即使用户连续点击，界面也总是跟着最新选择。
  void _selectBookmarkFolder({int? folderId, bool unfiledOnly = false}) {
    // 写入期间不改筛选，避免提交目标与用户看到的列表不一致。
    if (_operationBusy) return;
    setState(() {
      _selectedFolderId = folderId;
      _unfiledOnly = unfiledOnly;
    });
    unawaited(_refreshCatalog());
  }

  /// 一键清除收藏搜索与文件夹条件，读取后恢复全部收藏，不改变收藏数据。
  void _clearBookmarkFilters() {
    // 写入或读取占用时保持现有条件，避免旧提交指向不同的可见集合。
    if (_operationBusy) return;
    _bookmarkSearch.clear();
    setState(() {
      _selectedFolderId = null;
      _unfiledOnly = false;
    });
    unawaited(_refreshCatalog());
  }

  /// 刷新当前页签；顶栏刷新按钮与错误重试都走这里。
  Future<void> _refreshCurrent() async {
    // 页面没了或正在提交时不刷新，避免打断正在进行的写入。
    if (!mounted || _operationBusy) return;
    if (_section == BrowserLibrarySection.history) {
      await _refreshHistory();
    } else {
      await _refreshCatalog();
    }
  }

  // ── 历史选区：只操作当前已加载身份，返回先退多选，再允许关闭资料库 ────

  // 清选只修改字段，统一由调用处的 setState 发布，避免搜索/刷新时嵌套重建。
  /// 清空历史选区：只改字段，由调用方统一 setState 发布，避免嵌套重建。
  void _resetHistorySelection() {
    _historySelecting = false;
    _selectedHistoryIds.clear();
  }

  /// 进入历史多选；可顺带勾选触发它的那一条。
  ///
  /// 三个前置条件缺一不可：必须在历史页签、当前允许写入、且列表里有数据。
  void _enterHistorySelection([HistoryItem? item]) {
    if (_section != BrowserLibrarySection.history ||
        !_canWriteHistory ||
        _history.isEmpty) {
      return;
    }
    // 进入多选前收起键盘，让整行都可用于勾选。
    FocusScope.of(context).unfocus();
    // 开始保存：清掉上次错误并锁住表单，避免写入期间重复提交。
    setState(() {
      // 先清空，保证每次进入多选都是从干净状态开始。
      _resetHistorySelection();
      _historySelecting = true;
      // 长按某行进入时勾选该行；但只有它确实在当前快照里才勾，
      // 防止勾到一个已经不在列表中的旧对象。
      if (item != null &&
          _history.any((HistoryItem row) => row.id == item.id)) {
        _selectedHistoryIds.add(item.id);
      }
    });
  }

  /// 切换某条历史的勾选状态（选中变取消，取消变选中）。
  ///
  /// 只接受当前快照里存在的 ID，避免用过期对象把已删除的行勾回来。
  void _toggleHistorySelection(int id) {
    if (!_historySelecting ||
        !_canWriteHistory ||
        !_history.any((HistoryItem item) => item.id == id)) {
      return;
    }
    setState(() {
      // remove 返回 false 说明本来没选中，这时改为加入。
      if (!_selectedHistoryIds.remove(id)) _selectedHistoryIds.add(id);
    });
  }

  /// 全选或取消全选「当前已加载」的历史记录。
  ///
  /// 只针对此刻已加载的行：之后再翻页追加的记录不会被自动勾选，
  /// 否则用户会以为只选了眼前这些，实际却把后面没看过的也删了。
  void _selectAllLoadedHistory() {
    if (!_historySelecting || !_canWriteHistory) return;
    setState(() {
      // 每次点击仅取此刻已加载的行；之后追加分页不会自动勾选新记录。
      final Set<int> loadedIds = _history
          .map((HistoryItem item) => item.id)
          .toSet();
      // 已经全选就整体取消，否则补全为全选——一个按钮兼顾两种语义。
      if (loadedIds.every(_selectedHistoryIds.contains)) {
        _selectedHistoryIds.clear();
      } else {
        _selectedHistoryIds
          ..clear()
          ..addAll(loadedIds);
      }
    });
  }

  /// 退出历史多选；写入进行中不允许退出，避免中途丢掉操作目标。
  void _exitHistorySelection() {
    if (!mounted || _operationBusy || !_historySelecting) return;
    setState(_resetHistorySelection);
  }

  /// 顶栏返回键：多选中先退出多选，否则才关闭管理页。
  ///
  /// 这样用户按返回不会在多选状态下直接把整页关掉、丢掉刚勾的选择。
  void _closeOrExitSelection() {
    if (!mounted || _operationBusy) return;
    if (_historySelecting) {
      _exitHistorySelection();
    } else {
      Navigator.of(context).pop<String>();
    }
  }

  // 长按与显式操作菜单共用同一弹层；锁住底页，并以读取代数防止迟到结果写旧行。
  /// 某条历史记录的操作菜单：收藏网址、删除这一次、进入多选。
  ///
  /// 长按与右侧菜单按钮共用这一个弹层。弹层期间锁住底页（_operationBusy），
  /// 关闭后再用代数与「该记录是否还在列表」复核一遍，
  /// 防止用户在弹层里停留时列表被刷新，结果操作到一条已经不存在的记录。
  Future<void> _showHistoryActions(HistoryItem item) async {
    // 多选中不走这个菜单：此时点击语义是勾选，不是操作单条。
    if (!_canWriteHistory || _historySelecting) return;
    // 快照当前代数与收藏可写性：弹层可能停留很久，这两项都可能过期。
    final int generation = _historyGeneration;
    final bool canBookmark = _canWriteCatalog;
    FocusScope.of(context).unfocus();
    // 锁住底页，避免弹层开着时用户在下面又发起别的写入。
    setState(() => _operationBusy = true);
    _HistoryMenuAction? action;
    try {
      action = await showModalBottomSheet<_HistoryMenuAction>(
        context: context,
        builder: (BuildContext sheetContext) => SafeArea(
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                ListTile(
                  title: Text(
                    _itemTitle(item.title, item.url),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  // 副标题给出这次访问的日期、时间，强调「这一条记录」不是一个网址。
                  subtitle: Text(
                    '${browserDayKey(item.visitedAt.toLocal())} '
                    '${_localTimeLabel(item.visitedAt.toLocal())} · 这一次访问',
                  ),
                ),
                const Divider(height: 1),
                ListTile(
                  // 收藏列表没成功加载过就不给收藏入口，避免写入缺少文件夹上下文。
                  enabled: canBookmark,
                  leading: const Icon(Icons.bookmark_add_outlined),
                  title: const Text('收藏网址'),
                  // 把「为什么不给点」直接写出来，比灰着不解释更好。
                  subtitle: Text(
                    canBookmark ? '填写标题和文件夹；已收藏的网址保留原记录' : '请先成功刷新收藏列表',
                  ),
                  onTap: canBookmark
                      ? () =>
                            Navigator.of(sheetContext)
                                .pop(_HistoryMenuAction.bookmark)
                      : null,
                ),
                ListTile(
                  leading: const Icon(Icons.delete_outline),
                  title: const Text('删除这一次访问'),
                  // 只删这一条访问记录，不影响同网址的其它访问。
                  onTap: () =>
                      Navigator.of(sheetContext).pop(_HistoryMenuAction.delete),
                ),
                ListTile(
                  leading: const Icon(Icons.checklist),
                  title: const Text('进入多选，并勾选这条'),
                  onTap: () =>
                      Navigator.of(sheetContext).pop(_HistoryMenuAction.select),
                ),
              ],
            ),
          ),
        ),
      );
    } catch (error) {
      _showMessage('历史操作窗口未完成：${_readableError(error)}');
    } finally {
      // 无论弹层怎么结束都要解锁底页。
      if (mounted) setState(() => _operationBusy = false);
    }
    // 关闭弹层后复核：页面还在、代数没变、仍在历史页签、且这条记录还在列表里；
    // 任意一项不满足就说明上下文已经变了，不再执行用户选的动作。
    if (!mounted ||
        generation != _historyGeneration ||
        _section != BrowserLibrarySection.history ||
        !_history.any((HistoryItem row) => row.id == item.id)) {
      return;
    }
    // 弹层只返回「想做什么」，真正写库统一走下面这些方法，共用同一把锁。
    switch (action) {
      case _HistoryMenuAction.bookmark:
        await _bookmarkHistory(item);
      case _HistoryMenuAction.delete:
        await _deleteHistory(item);
      case _HistoryMenuAction.select:
        _enterHistorySelection(item);
      case null:
        // 关闭操作弹层不产生写入，也不隐式进入多选。
        return;
    }
  }

  // ── 变更入口：仓库错误留在弹窗，只有明确提交成功才关闭并刷新列表 ────

  /// 所有表单类写入的统一外壳：弹窗 → 提交 → 刷新 → 提示。
  ///
  /// 两个关键设计：
  /// 1. 用 _operationBusy 锁住整段，防止在旧快照上连续提交两笔；
  /// 2. 区分「事务已提交」和「刷新失败」——后者只能提示重读，
  ///    绝不能说成「保存失败」，否则用户会重复提交造成脏数据。
  Future<void> _runMutationDialog({
    required WidgetBuilder builder,
    required String successMessage,
    bool refreshHistory = false,
  }) async {
    // 页面没了或已有操作在进行时不重复进入。
    if (!mounted || _operationBusy) return;
    FocusScope.of(context).unfocus();
    // 上锁，并在结束时无条件解锁。
    setState(() => _operationBusy = true);
    // committed 一旦为真就代表数据库已写入，后续失败只能算「刷新失败」。
    bool committed = false;
    try {
      final bool? changed = await showDialog<bool>(
        context: context,
        // 不允许点遮罩关闭：表单里有用户输入，误触关掉会白填。
        barrierDismissible: false,
        builder: builder,
      );
      // 用户取消或页面被关掉，直接结束，不提示成功。
      if (!mounted || changed != true) return;
      committed = true;

      // 事务已提交和刷新结果是两件事，刷新失败只能提示重读，不能诱导再保存。
      final bool refreshed = refreshHistory
          ? await _refreshHistory()
          : await _refreshCatalog();
      if (!mounted) return;
      // 刷新失败时把话说清楚：数据已经改了，只是列表没读回来。
      _showMessage(
        refreshed ? successMessage : '$successMessage，但刷新失败。旧列表暂不可修改，请重试刷新。',
      );
    } catch (error) {
      if (!mounted) return;
      // 分两种情况提示，措辞差别很重要：已提交 vs 没提交。
      _showMessage(
        committed
            ? '$successMessage，但刷新失败：${_readableError(error)}。请重试刷新，不要重复提交。'
            : '操作窗口未完成：${_readableError(error)}',
      );
    } finally {
      // 解锁放在 finally，保证一次异常不会让整个管理页再也点不动。
      if (mounted) setState(() => _operationBusy = false);
    }
  }

  /// 新增或编辑一条收藏；item 为空表示新增。
  Future<void> _editBookmark([BookmarkItem? item]) async {
    if (!_canWriteCatalog) return;
    // 新建时沿用当前文件夹；编辑时严格沿用原记录，不被当前筛选器改写。
    // 快照一份不可变文件夹列表，避免弹窗打开后列表变化导致下拉选项与数据不一致。
    final List<BookmarkFolder> folders = List<BookmarkFolder>.unmodifiable(
      _folders,
    );
    await _runMutationDialog(
      builder: (_) => _BookmarkEditorDialog(
        bookmark: item,
        folders: folders,
        initialFolderId: _selectedFolderId,
      ),
      successMessage: item == null ? '收藏已新增' : '收藏已保存',
    );
  }

  /// 打开该收藏所属网站的自定义脚本编辑页。
  ///
  /// 脚本按网站（主机名、忽略 www.）保存，对那个网站的所有页面生效——
  /// 不是只对这条收藏的完整网址生效。保存后留在收藏管理，等用户关闭管理页时
  /// 浏览器页会重装脚本并刷新当前页。
  Future<void> _editScript(BookmarkItem item) async {
    final String site = siteKeyOfUrl(item.url);
    // 不是 http(s) 网址就没有网站可绑定，明确告知而不是静默失败。
    if (site.isEmpty) {
      _showMessage('这条收藏不是可用的 HTTP(s) 网址，无法绑定脚本。');
      return;
    }
    // 编辑页返回 true 表示用户确实保存了，否则（取消/返回）什么都不做。
    final bool? saved = await Navigator.of(context).push<bool>(
      MaterialPageRoute<bool>(
        builder: (_) => BrowserScriptPage(
          site: site,
          bookmarkTitle: _itemTitle(item.title, item.url),
        ),
      ),
    );
    if (!mounted || saved != true) return;
    // 提示里带上具体网站，让用户清楚生效范围。
    _showMessage('脚本已保存；打开 $site 的任意页面时生效');
    // 返回后重读存在标记，新增和清空脚本都即时反映到同站收藏。
    await _refreshCatalog();
  }

  /// 删除一条收藏（需要用户确认，不可撤销）。
  Future<void> _deleteBookmark(BookmarkItem item) async {
    if (!_canWriteCatalog) return;
    await _runMutationDialog(
      builder: (_) => _ConfirmMutationDialog(
        title: '删除收藏？',
        message: '将删除收藏“${_itemTitle(item.title, item.url)}”。此操作不可撤销。',
        confirmLabel: '删除收藏',
        onConfirm: () => BrowserRepository.removeBookmark(item.url),
      ),
      successMessage: '收藏已删除',
    );
  }

  /// 新建或重命名文件夹；folder 为空表示新建。
  Future<void> _editFolder([BookmarkFolder? folder]) async {
    if (!_canWriteCatalog) return;
    await _runMutationDialog(
      builder: (_) => _FolderEditorDialog(folder: folder),
      successMessage: folder == null ? '文件夹已新建' : '文件夹已改名',
    );
  }

  /// 删除文件夹。
  ///
  /// 注意语义：删除文件夹**不会删除收藏**，其中的收藏会移回默认收藏。
  /// 确认文案必须把这层说清楚，否则用户会以为收藏也一起没了。
  Future<void> _deleteFolder(BookmarkFolder folder) async {
    if (!_canWriteCatalog) return;
    await _runMutationDialog(
      builder: (_) => _ConfirmMutationDialog(
        title: '删除文件夹？',
        message:
            '将删除文件夹“${folder.name}”。其中的收藏会全部移回默认收藏，'
            '不会删除任何收藏。文件夹删除后不可恢复。',
        confirmLabel: '删除文件夹',
        onConfirm: () => BrowserRepository.deleteFolder(folder.id),
      ),
      successMessage: '文件夹已删除，其中收藏已移回默认收藏',
    );
  }

  /// 把一条历史记录里的网址收藏起来。
  ///
  /// 只把网址和标题**预填**进新增表单，不会自动沿用历史的标题去覆盖已有收藏；
  /// 若该网址已收藏，由表单和数据库事务明确拒绝，而不是悄悄改掉原记录。
  Future<void> _bookmarkHistory(HistoryItem item) async {
    // 历史与收藏两边都要可写：历史用来定位记录，收藏用来承载新数据。
    if (!_canWriteHistory || !_canWriteCatalog) return;
    // 只是预填新增表单，不将历史标题写到已有收藏；重复网址由表单和事务明确拒绝。
    await _runMutationDialog(
      builder: (_) => _BookmarkEditorDialog(
        bookmark: null,
        folders: List<BookmarkFolder>.unmodifiable(_folders),
        initialFolderId: null,
        initialUrl: item.url,
        initialTitle: item.title,
      ),
      successMessage: '历史中的网址已收藏',
    );
  }

  /// 删除多选中的历史记录。
  ///
  /// 提交前先把选区与「当前已加载的 ID」核对一遍：如果期间列表被刷新过，
  /// 选区里可能含有已经不在列表中的 ID，这种情况直接退出多选并要求重选，
  /// 避免按过期的勾选删掉用户看不到的记录。
  Future<void> _deleteSelectedHistory() async {
    // 没有选区就没有可删的目标，直接返回。
    if (!_historySelecting ||
        !_canWriteHistory ||
        _selectedHistoryIds.isEmpty) {
      return;
    }
    // 确认前固定且复核已加载 ID；锁覆盖弹窗和提交，不能在确认期间更换选区。
    final Set<int> loadedIds = _history
        .map((HistoryItem item) => item.id)
        .toSet();
    // 选区里出现不属于当前列表的 ID：说明上下文已变，退多选让用户重新勾。
    if (!_selectedHistoryIds.every(loadedIds.contains)) {
      _exitHistorySelection();
      _showMessage('所选历史已不属于当前列表，请重新勾选');
      return;
    }
    // 固定成不可变列表：弹窗打开后用户无法再改动这次要删的集合。
    final List<int> ids = List<int>.unmodifiable(_selectedHistoryIds);
    await _runMutationDialog(
      builder: (_) => _ConfirmMutationDialog(
        title: '删除所选的 ${ids.length} 条历史？',
        message:
            '只删除勾选的 ${ids.length} 次访问记录；同网址未勾选的其它访问、'
            '未加载记录以及收藏和文件夹均不受影响。此操作不可撤销。',
        confirmLabel: '删除所选 ${ids.length} 条',
        onConfirm: () => BrowserRepository.deleteHistories(ids),
      ),
      successMessage: '所选 ${ids.length} 条历史已删除',
      refreshHistory: true,
    );
    // 取消或提交失败不刷新，保留选区；提交成功后的首屏刷新会清选并退出多选。
  }

  /// 删除单条历史记录（只删这一次访问，同网址的其它访问保留）。
  Future<void> _deleteHistory(HistoryItem item) async {
    // 多选状态下不走单条删除，此时点击语义是勾选。
    if (!_canWriteHistory || _historySelecting) return;
    await _runMutationDialog(
      builder: (_) => _ConfirmMutationDialog(
        title: '删除这条历史？',
        message:
            '将删除“${_itemTitle(item.title, item.url)}”的这一次访问记录。'
            '同网址的其它访问不会被删除。此操作不可撤销。',
        confirmLabel: '删除这条',
        onConfirm: () => BrowserRepository.deleteHistory(item.id),
      ),
      successMessage: '这条历史已删除',
      refreshHistory: true,
    );
  }

  /// 清空全部历史记录。
  ///
  /// 注意范围：清空的是**全部**历史，包括当前搜索条件以外的记录，
  /// 所以确认文案必须明确这一点，避免用户以为只清当前筛选出来的。
  Future<void> _clearAllHistory() async {
    if (!_canWriteHistory) return;
    await _runMutationDialog(
      builder: (_) => _ConfirmMutationDialog(
        title: '清空全部历史记录？',
        message:
            '将删除浏览器中全部历史记录，包括当前搜索条件以外的记录。'
            '此操作不可撤销，收藏和文件夹不受影响。',
        confirmLabel: '清空全部',
        onConfirm: BrowserRepository.clearHistory,
      ),
      successMessage: '全部历史记录已清空',
      refreshHistory: true,
    );
  }

  // 文件选择、预览与提交共用原页面锁；离开预览不提交，写入后保持原搜索和目录。
  /// 从 HTML 文件导入书签：选文件 → 预览 → 确认 → 写入 → 刷新。
  ///
  /// 强制先预览再确认：导入会往库里加数据，用户需要在写入前看清
  /// 将新增多少书签和文件夹。预览阶段取消不会产生任何写入。
  /// 写入后保持当前的搜索词与文件夹筛选，不把用户带回未筛选的列表。
  Future<void> _importBookmarks() async {
    // 页面没了或收藏不可写时不做导入。
    if (!mounted || !_canWriteCatalog) return;
    FocusScope.of(context).unfocus();
    // 整段上锁：文件选择器、预览弹窗、写入与刷新期间不允许并发其它写入。
    setState(() => _operationBusy = true);
    // committed 标记写入是否已经成功，用于区分「没导成」和「导成了但刷新失败」。
    bool committed = false;
    try {
      // 第一步：让用户选文件；取消就直接结束，不提示错误。
      final selected = await pickBrowserBookmarkImport();
      if (!mounted || selected == null) return;
      // 第二步：解析文件生成预览。这一步只读文件、不写库。
      final BrowserBookmarkImportPreview preview =
          await BrowserRepository.previewBookmarkImport(selected.file);
      if (!mounted) return;
      // 第三步：把将新增的数量摆给用户看，明确确认后才继续。
      final bool? approved = await showBrowserBookmarkImportPreview(
        context: context,
        fileName: selected.name,
        preview: preview,
      );
      if (!mounted || approved != true) return;
      // 第四步：真正写入。成功后 committed 置真，后续失败只能算刷新问题。
      await BrowserRepository.importBookmarks(preview);
      committed = true;
      // 第五步：刷新列表，让新导入的收藏立刻可见。
      final bool refreshed = await _refreshCatalog();
      // 提示里给出具体数量，并单独说明刷新失败的情况。
      _showMessage(
        '已导入 ${preview.bookmarksToAdd.length} 条书签，新增 ${preview.foldersToAdd.length} 个文件夹。'
        '${refreshed ? '' : '列表刷新失败，请重试刷新。'}',
      );
    } catch (error) {
      // 已写入但出错时不能说「导入失败」，否则用户会重复导入产生重复数据。
      _showMessage(
        committed ? '导入已保存，但列表刷新失败，请重试刷新。' : '书签导入未完成：${_readableError(error)}',
      );
    } finally {
      // 任何路径都要解锁，否则一次异常会让管理页整体失去响应。
      if (mounted) setState(() => _operationBusy = false);
    }
  }

  /// 导入一个本地 HTML 到收藏：选文件 → 写入私有副本与索引 → 回到收藏列表。
  ///
  /// 导入成功后清掉可能遮住新文件的搜索或文件夹条件并切到收藏页签，
  /// 让用户立刻能看到并点击刚导入的文件；取消或失败不改动列表和原有收藏。
  Future<void> _importLocalHtml() async {
    // 页面已离开或收藏在当前快照下不可写时不打开文件选择器。
    if (!mounted || !_canWriteCatalog) return;
    FocusScope.of(context).unfocus();
    setState(() => _operationBusy = true);
    bool committed = false;
    try {
      final selected = await pickBrowserLocalHtmlFile();
      // 用户在系统面板取消时安静结束，不写库也不冒报错误。
      if (!mounted || selected == null) return;
      final BrowserLocalHtmlDocument document =
          await BrowserLocalHtmlStore.importHtml(
            fileName: selected.name,
            bytes: selected.bytes,
          );
      committed = true;
      // 文件已保存但页面恰好关闭时不再操作已销毁的页签或提示组件。
      if (!mounted) return;
      _bookmarkSearch.clear();
      setState(() {
        _section = BrowserLibrarySection.bookmarks;
        _selectedFolderId = null;
        _unfiledOnly = false;
      });
      // 同步页签指示器到收藏页；本地 HTML 不挂文件夹，清除筛选后可立即看到。
      DefaultTabController.of(
        context,
      ).animateTo(BrowserLibrarySection.bookmarks.index);
      final bool refreshed = await _refreshCatalog();
      _showMessage(
        refreshed
            ? '已导入本地 HTML“${document.name}”，点击即可打开。'
            : '本地 HTML 已导入，但收藏列表刷新失败，请重试刷新。',
      );
    } catch (error) {
      // 副本与索引都成功时只可能是后续刷新或界面失败，不能诱导用户重复导入。
      _showMessage(
        committed
            ? '本地 HTML 已导入，但列表刷新失败，请重试刷新。'
            : '本地 HTML 导入未完成：${_readableError(error)}',
      );
    } finally {
      // 无论成功、取消或异常都释放统一操作锁，避免收藏页一直禁用。
      if (mounted) setState(() => _operationBusy = false);
    }
  }

  /// 把本地 HTML 作为网页地址交回主浏览器，沿用原标签、地址栏、工具栏与页面能力。
  void _openLocalHtml(BrowserLocalHtmlDocument document) {
    FocusScope.of(context).unfocus();
    // 收藏管理路由只交回网址，由原上网标签调用原加载入口，不能另起简化查看器。
    _openUrl(
      browserLocalHtmlUri(
        document.id,
        name: document.name,
      ).toString(),
    );
  }

  /// 确认后删除选中的本地 HTML 收藏；只清理应用副本，不碰手机里的原文件。
  Future<void> _deleteLocalHtml(BrowserLocalHtmlDocument document) async {
    // 收藏读取失败或另一写入未结束时不允许发起删除。
    if (!_canWriteCatalog) return;
    await _runMutationDialog(
      builder: (_) => _ConfirmMutationDialog(
        title: '删除本地 HTML？',
        message:
            '将从收藏中删除“${document.name}”及本应用保存的私有副本。'
            '手机里的原 HTML 文件不会被删除，此操作不可撤销。',
        confirmLabel: '删除本地 HTML',
        onConfirm: () => BrowserLocalHtmlStore.delete(document),
      ),
      successMessage: '本地 HTML 已从收藏移除',
    );
  }

  // 导出与写操作共用页面锁，避免系统保存器期间关闭页面或重复打开多个保存请求。
  /// 把全部书签导出成一个 HTML 文件。
  ///
  /// 几条刻意的取舍：
  /// - 导出的是**全部**书签与文件夹，不受当前搜索或筛选影响（导出是备份语义）；
  /// - 只含标题与网址的明文，不含历史、Cookie 或网页内容，所以文案里明确说「不是完整备份」；
  /// - 先完成编码再叫系统保存器，编码失败时不会在磁盘上留下半截文件。
  Future<void> _exportAllBookmarks() async {
    // 页面没了或已有操作在进行时不重复发起保存请求。
    if (!mounted || _operationBusy) return;
    FocusScope.of(context).unfocus();
    setState(() => _operationBusy = true);
    // saving 表示是否已经进入系统保存器阶段，用于给失败提示补充「可能留下不完整文件」。
    bool saving = false;
    try {
      // 先取一份完整快照：后续确认弹窗与编码都基于同一份数据，不会再变。
      final BrowserBookmarkExportSnapshot snapshot =
          await BrowserRepository.bookmarkExportSnapshot();
      if (!mounted) return;
      // 空库没有导出意义，直接告知，不弹确认框。
      if (snapshot.bookmarks.isEmpty && snapshot.folders.isEmpty) {
        _showMessage('暂无书签或文件夹可导出');
        return;
      }
      // 确认弹窗把「导出范围」和「不含什么」都说清楚，避免用户误以为是整机备份。
      final bool? confirmed = await showDialog<bool>(
        context: context,
        builder: (BuildContext dialogContext) => AlertDialog(
          title: const Text('导出全部书签'),
          content: Text(
            '将导出 ${snapshot.bookmarks.length} 条书签和 ${snapshot.folders.length} 个单层文件夹，'
            '不受当前搜索或文件夹筛选影响。\n\n'
            'HTML 是含标题与网址的明文文件，不含历史、Cookie 或网页内容；'
            '可以用支持此格式的浏览器或本应用导入书签；不是完整备份。',
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('选择保存位置'),
            ),
          ],
        ),
      );
      if (!mounted || confirmed != true) return;
      // 先完成纯校验与编码再调用 SAF，失败不会创建文件或修改任何业务记录。
      final Uint8List bytes = Uint8List.fromList(
        utf8.encode(encodeBrowserBookmarksHtml(snapshot)),
      );
      // 走到这里才可能真正落盘，之后失败要提示用户检查保存位置。
      saving = true;
      final Uri? uri = await FilePicker.saveFile(
        fileName: 'MingYp-bookmarks.html',
        bytes: bytes,
        mimeType: 'text/html',
        dialogTitle: '保存全部书签 HTML',
      );
      if (!mounted) return;
      // uri 为空代表用户在系统面板里取消了保存，不算失败。
      _showMessage(
        uri == null
            ? '已取消书签导出，原书签保持不变'
            : '已导出 ${snapshot.bookmarks.length} 条书签，原书签保持不变',
      );
    } catch (error) {
      // 三种情况措辞不同：没到保存阶段 / 到了可能留残文件 / 一律强调原书签不变。
      _showMessage(
        '书签导出未完成：${_readableError(error)}。'
        '${saving ? '保存位置可能留下不完整文件，请自行检查；' : ''}'
        '原书签保持不变。',
      );
    } finally {
      if (mounted) setState(() => _operationBusy = false);
    }
  }

  /// 管理页内的提示：先收起上一条再显示新的，避免提示排队堆积。
  void _showMessage(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  /// 关闭管理页并把选中的网址交回给浏览器页。
  ///
  /// 多选状态下不允许直接返回网址：否则会绕过「先退出多选」的边界，
  /// 让用户在勾选到一半时意外跳走。
  void _openUrl(String url) {
    // 多选时点行只能勾选，不能让地址返回悄悄绕过退出多选的边界。
    if (!mounted || _operationBusy || _historySelecting) return;
    Navigator.of(context).pop<String>(url);
  }

  // ── 页面布局：筛选、计数与错误提示始终说明当前列表的来源 ────────────

  /// 管理页整体布局：三个页签 + 顶栏操作 + 搜索 + 列表。
  ///
  /// 顶栏按钮按当前页签动态增减，避免把三个页签的操作全都堆在一行——
  /// 窄屏上会挤到无法点按。所有操作入口都受 _operationBusy 与各页签可写性约束。
  @override
  Widget build(BuildContext context) {
    return DefaultTabController(
      length: BrowserLibrarySection.values.length,
      initialIndex: widget.initialSection.index,
      child: PopScope<String>(
        // 提交时不能关闭；系统返回先清除选区，避免把多选状态带到下次操作。
        canPop: !_operationBusy && !_historySelecting,
        onPopInvokedWithResult: (bool didPop, String? result) {
          // 默认返回被拦住、且正处于多选：只退出多选，不关页面。
          if (!didPop && !_operationBusy && _historySelecting) {
            _exitHistorySelection();
          }
        },
        child: Scaffold(
          appBar: AppBar(
            title: Text(
              // 多选时标题换成已选数量，用户随时知道会删掉多少条。
              _historySelecting
                  ? '已选择 ${_selectedHistoryIds.length} 条历史'
                  : '收藏与历史',
            ),
            leading: IconButton(
              // 同一个返回键两种身份：多选中先退多选，否则关闭管理页。
              tooltip: _historySelecting ? '退出多选' : '关闭管理页',
              onPressed: _operationBusy ? null : _closeOrExitSelection,
              icon: const Icon(Icons.arrow_back),
            ),
            actions: <Widget>[
              IconButton(
                tooltip: '刷新当前列表',
                // 已经在读或正在提交时禁用，避免并发刷新。
                onPressed: _operationBusy || _currentLoading
                    ? null
                    : () => unawaited(_refreshCurrent()),
                icon: const Icon(Icons.refresh),
              ),
              // 文件菜单只在收藏与文件夹页签出现：历史页导入本地收藏没有意义。
              if (_section != BrowserLibrarySection.history)
                PopupMenuButton<_BookmarkTransfer>(
                  // 网页书签和本地 HTML 都可导入，导出不受当前筛选影响，读取失败时禁止写库。
                  tooltip: '导入导出收藏与书签',
                  enabled: !_operationBusy,
                  icon: const Icon(Icons.import_export),
                  onSelected: (_BookmarkTransfer action) {
                    switch (action) {
                      case _BookmarkTransfer.importLocalHtml:
                        unawaited(_importLocalHtml());
                      case _BookmarkTransfer.importBookmarksHtml:
                        unawaited(_importBookmarks());
                      case _BookmarkTransfer.exportHtml:
                        unawaited(_exportAllBookmarks());
                    }
                  },
                  itemBuilder: (_) => <PopupMenuEntry<_BookmarkTransfer>>[
                    PopupMenuItem<_BookmarkTransfer>(
                      // 导入会写库，收藏列表读取失败时不给入口。
                      enabled: _canWriteCatalog,
                      value: _BookmarkTransfer.importLocalHtml,
                      child: const Text('导入本地 HTML 到收藏'),
                    ),
                    PopupMenuItem<_BookmarkTransfer>(
                      // 浏览器导出的 Netscape 书签也写库，沿用同一可写边界。
                      enabled: _canWriteCatalog,
                      value: _BookmarkTransfer.importBookmarksHtml,
                      child: const Text('导入浏览器书签 HTML'),
                    ),
                    const PopupMenuItem<_BookmarkTransfer>(
                      // 导出只读不写，因此不要求收藏可写。
                      value: _BookmarkTransfer.exportHtml,
                      child: Text('导出全部书签 HTML'),
                    ),
                  ],
                ),
              // 收藏页直接露出本地文件导入按钮，用户不必先寻找综合导入导出菜单。
              if (_section == BrowserLibrarySection.bookmarks)
                IconButton(
                  tooltip: '导入本地 HTML 到收藏',
                  onPressed: _canWriteCatalog
                      ? () => unawaited(_importLocalHtml())
                      : null,
                  icon: const Icon(Icons.upload_file),
                ),
              // 收藏页签：新增收藏。
              if (_section == BrowserLibrarySection.bookmarks)
                IconButton(
                  tooltip: '新增收藏',
                  onPressed: _canWriteCatalog
                      ? () => unawaited(_editBookmark())
                      : null,
                  icon: const Icon(Icons.bookmark_add_outlined),
                ),
              // 文件夹页签：新建文件夹。
              if (_section == BrowserLibrarySection.folders)
                IconButton(
                  tooltip: '新建文件夹',
                  onPressed: _canWriteCatalog
                      ? () => unawaited(_editFolder())
                      : null,
                  icon: const Icon(Icons.create_new_folder_outlined),
                ),
              // 历史页签：进入多选（多选中隐藏，避免重复进入）。
              if (_section == BrowserLibrarySection.history &&
                  !_historySelecting)
                IconButton(
                  tooltip: '进入多选，勾选历史后删除',
                  onPressed: _canWriteHistory && _history.isNotEmpty
                      ? _enterHistorySelection
                      : null,
                  icon: const Icon(Icons.checklist),
                ),
              // 历史页签：清空全部。与「删除所选」分开，零匹配时也仍然可达。
              if (_section == BrowserLibrarySection.history)
                IconButton(
                  // 与所选删除保持独立入口和确认文案，零匹配也不能掩盖全库清空。
                  tooltip: '清空全部历史',
                  onPressed: _canWriteHistory
                      ? () => unawaited(_clearAllHistory())
                      : null,
                  icon: const Icon(Icons.delete_sweep_outlined),
                ),
            ],
            bottom: PreferredSize(
              preferredSize: const Size.fromHeight(kTextTabBarHeight),
              // 提交期间禁点页签，避免用户切走导致返回结果落到看不见的页签。
              child: IgnorePointer(
                ignoring: _operationBusy,
                child: TabBar(
                  onTap: _selectSection,
                  tabs: const <Tab>[
                    // 文字页签沿用标准高度，避免图标加文字在窄屏挤占列表空间。
                    Tab(text: '收藏'),
                    Tab(text: '历史'),
                    Tab(text: '文件夹'),
                  ],
                ),
              ),
            ),
          ),
          body: SafeArea(
            top: false,
            child: Column(
              children: <Widget>[
                // 固定进度条让列表滚动到下方时也能看见读取或提交中的状态。
                if (_operationBusy || _currentLoading)
                  const LinearProgressIndicator(),
                _buildSearch(),
                // 多选时插一条操作条，提供全选与删除所选。
                if (_historySelecting) _buildHistorySelectionBar(),
                // 三个页签共用一个 Expanded，切换时只换里面的列表。
                Expanded(
                  child: switch (_section) {
                    BrowserLibrarySection.bookmarks => _buildBookmarks(),
                    BrowserLibrarySection.history => _buildHistory(),
                    BrowserLibrarySection.folders => _buildFolders(),
                  },
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 搜索框：三个页签共用一个控件，但各自保留独立的输入状态与提示文案。
  ///
  /// 用 ValueKey 按页签重建输入框，是为了避免切换页签时沿用同一个控件对象，
  /// 导致光标选区与文本还在，看起来像「搜索词串页了」。
  Widget _buildSearch() {
    // 提示文案随页签变化，让用户知道搜的是网址标题还是文件夹名。
    final String hint = switch (_section) {
      BrowserLibrarySection.bookmarks => '搜索收藏的网址、标题或本地 HTML 文件名',
      BrowserLibrarySection.history => '搜索全库历史的网址或标题',
      BrowserLibrarySection.folders => '搜索文件夹名称',
    };
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
      child: TextField(
        // 不同页签使用独立输入状态，避免控制器切换时沿用旧选区。
        key: ValueKey<BrowserLibrarySection>(_section),
        controller: _currentSearch,
        enabled: !_operationBusy,
        textInputAction: TextInputAction.search,
        onChanged: (_) => _onQueryChanged(),
        onSubmitted: (_) => unawaited(_refreshCurrent()),
        decoration: InputDecoration(
          hintText: hint,
          prefixIcon: const Icon(Icons.search),
          suffixIcon: _currentSearch.text.isEmpty
              ? null
              : IconButton(
                  tooltip: '清除搜索',
                  onPressed: _operationBusy ? null : _clearSearch,
                  icon: const Icon(Icons.clear),
                ),
          border: const OutlineInputBorder(),
          isDense: true,
        ),
      ),
    );
  }

  /// 收藏／文件夹列表的统一表头：有数据时显示数量摘要，无数据时显示加载或错误。
  ///
  /// summary 传 null 表示「还没有可用快照」，表头会切到加载或重试态，
  /// 避免在数据没读到时显示一个「0 条」的假数量。
  Widget _catalogHeader(String summary) => _LibraryListHeader(
    summary: _catalogLoaded ? summary : null,
    loading: _catalogLoading,
    error: _catalogError,
    hasSnapshot: _catalogLoaded,
    onRetry: _operationBusy ? null : () => unawaited(_refreshCatalog()),
  );

  /// 收藏页签：顶部文件夹筛选条 + 收藏列表。
  ///
  /// 筛选条横向滚动而不是换行堆叠：文件夹可能有十几个，
  /// 换行会把列表挤到很下面，用户一进来就看不到收藏本身。
  Widget _buildBookmarks() {
    return Column(
      children: <Widget>[
        // 横向筛选不占满窄屏，长文件夹名只裁展示，不截断保存的名称。
        LayoutBuilder(
          builder: (BuildContext context, BoxConstraints constraints) =>
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 4,
                ),
                // 内容至少铺满一行宽度：滚动视图默认把比它窄的内容居中，
                // 这样筛选片从左缘排起，和上方的搜索框左缘对齐。
                child: ConstrainedBox(
                  constraints: BoxConstraints(
                    minWidth: constraints.maxWidth - 32,
                  ),
                  child: Row(
                    children: <Widget>[
                      // 固定筛选片：全部收藏 / 默认收藏（无文件夹）。
                      ChoiceChip(
                        label: const Text('全部收藏'),
                        selected: _selectedFolderId == null && !_unfiledOnly,
                        onSelected: _operationBusy
                            ? null
                            : (_) => _selectBookmarkFolder(),
                      ),
                      const SizedBox(width: 8),
                      // 每个自定义文件夹一片；长名字只裁展示，不改保存值。
                      ChoiceChip(
                        label: const Text('默认收藏'),
                        selected: _selectedFolderId == null && _unfiledOnly,
                        onSelected: _operationBusy
                            ? null
                            : (_) => _selectBookmarkFolder(unfiledOnly: true),
                      ),
                      // 文件夹筛选片：选中态按 folderId 判断。
                      for (final BookmarkFolder folder in _folders) ...<Widget>[
                        const SizedBox(width: 8),
                        ChoiceChip(
                          label: ConstrainedBox(
                            // 展示名最多 180 宽，超出省略（原名照常保存）。
                            constraints: const BoxConstraints(maxWidth: 180),
                            child: Text(
                              folder.name,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          selected: _selectedFolderId == folder.id,
                          onSelected: _operationBusy
                              ? null
                              : (_) =>
                                    _selectBookmarkFolder(folderId: folder.id),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
        ),
        Expanded(
          // 收藏列表：第 0 项是加载计数头，之后先列本地 HTML，再列网页收藏。
          child: ListView.builder(
            key: const PageStorageKey<String>('browser-library-bookmarks'),
            keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
            itemCount: _bookmarks.isEmpty && _localHtml.isEmpty
                ? 2
                : _localHtml.length + _bookmarks.length + 1,
            itemBuilder: (BuildContext context, int index) {
              if (index == 0) {
                // 本地 HTML 与网页收藏分开计数，让用户知道列表里两类内容各有多少。
                return _catalogHeader(
                  _localHtml.isEmpty
                      ? '列表已加载 ${_bookmarks.length} 条收藏'
                      : '列表已加载 ${_bookmarks.length} 条网页收藏和 ${_localHtml.length} 个本地 HTML',
                );
              }
              if (_bookmarks.isEmpty && _localHtml.isEmpty) {
                // 加载中或读取失败时先让位给专门的状态条，不重复显示空态。
                if (_catalogLoading || _catalogError != null) {
                  return const SizedBox.shrink();
                }
                // 筛选无结果先给一键清除；真正空收藏时才引导新增。
                final bool filtering =
                    _bookmarkSearch.text.trim().isNotEmpty ||
                    _selectedFolderId != null ||
                    _unfiledOnly;
                return _LibraryEmptyState(
                  icon: filtering ? Icons.search_off : Icons.bookmarks_outlined,
                  message: filtering
                      ? '当前搜索或文件夹下没有收藏'
                      : '还没有收藏的网页或本地 HTML',
                  actionLabel: filtering ? '清除筛选' : '新增收藏',
                  onAction: filtering
                      ? (_operationBusy ? null : _clearBookmarkFilters)
                      : (_canWriteCatalog
                            ? () => unawaited(_editBookmark())
                            : null),
                );
              }
              // 本地 HTML 排在最前，不占用文件夹位置；其余下标再对应网页收藏。
              if (index <= _localHtml.length) {
                return _localHtmlTile(_localHtml[index - 1]);
              }
              final BookmarkItem item =
                  _bookmarks[index - _localHtml.length - 1];
              return Column(
                children: <Widget>[
                  ListTile(
                    // 左侧书签图标。
                    leading: const Icon(Icons.bookmark_outline),
                    // 标题：优先用户标题，否则用网址兜底。
                    title: Text(
                      _itemTitle(item.title, item.url),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    // 副标题：网址 + 所属文件夹名（两行）。
                    subtitle: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(
                          item.url,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                        Text(_folderName(item.folderId)),
                        // 只显示已确认的网站脚本存在状态，入口仍沿用收藏右侧菜单。
                        if (_scriptSitesKnown &&
                            _scriptSites.contains(siteKeyOfUrl(item.url)))
                          Text(
                            'JS 脚本已设置 · 本网站生效',
                            style: TextStyle(
                              color: Theme.of(context).colorScheme.primary,
                            ),
                          ),
                      ],
                    ),
                    // 点整行：用浏览器打开（忙碌或加载中禁用）。
                    onTap: _operationBusy || _catalogLoading
                        ? null
                        : () => _openUrl(item.url),
                    trailing: PopupMenuButton<_BookmarkMenuAction>(
                      // 行尾菜单：编辑 / 自定义脚本 / 删除，只读时整体禁用。
                      enabled: _canWriteCatalog,
                      tooltip: '收藏操作',
                      onSelected: (_BookmarkMenuAction action) {
                        // 三种动作分派；脚本只对当前网站生效。
                        switch (action) {
                          case _BookmarkMenuAction.edit:
                            unawaited(_editBookmark(item));
                          case _BookmarkMenuAction.script:
                            unawaited(_editScript(item));
                          case _BookmarkMenuAction.delete:
                            unawaited(_deleteBookmark(item));
                        }
                      },
                      itemBuilder: (_) =>
                          const <PopupMenuEntry<_BookmarkMenuAction>>[
                            // 编辑网址、标题或文件夹。
                            PopupMenuItem<_BookmarkMenuAction>(
                              value: _BookmarkMenuAction.edit,
                              child: Text('编辑网址、标题或文件夹'),
                            ),
                            // 自定义脚本：仅对这一个网站生效。
                            PopupMenuItem<_BookmarkMenuAction>(
                              value: _BookmarkMenuAction.script,
                              child: Text('自定义脚本（仅对这个网站生效）'),
                            ),
                            // 删除收藏。
                            PopupMenuItem<_BookmarkMenuAction>(
                              value: _BookmarkMenuAction.delete,
                              child: Text('删除收藏'),
                            ),
                          ],
                    ),
                  ),
                  // 每项下方一条分隔线。
                  const Divider(height: 1),
                ],
              );
            },
          ),
        ),
      ],
    );
  }

  /// 本地 HTML 收藏行：整行交回主浏览器打开，尾部按钮单独确认删除。
  Widget _localHtmlTile(BrowserLocalHtmlDocument document) {
    final ThemeData theme = Theme.of(context);
    final bool canOpen = !_operationBusy && !_catalogLoading;
    return Column(
      children: <Widget>[
        ListTile(
          leading: Icon(
            Icons.description_outlined,
            color: theme.colorScheme.primary,
          ),
          title: Text(
            document.name,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
          subtitle: Text(
            '本地 HTML · ${_localHtmlSize(document.byteSize)} · '
            '导入于 ${browserDayKey(document.importedAt.toLocal())}\n'
            '仅保存在本机，点击直接打开',
          ),
          isThreeLine: true,
          // 读取快照或提交期间不启动主浏览器加载，防止切走路由改变当前写入边界。
          onTap: canOpen
              ? () => _openLocalHtml(document)
              : null,
          trailing: IconButton(
            tooltip: '删除本地 HTML',
            // 只有列表可写且没有在途操作时才能删除，确认弹窗沿用统一锁。
            onPressed: _canWriteCatalog
                ? () => unawaited(_deleteLocalHtml(document))
                : null,
            icon: const Icon(Icons.delete_outline),
          ),
        ),
        // 与网页收藏共用列表分隔线，保持两类条目视觉层级一致。
        const Divider(height: 1),
      ],
    );
  }

  // 默认收藏没有数据库文件夹行；不为它伪造 ID，也不提供改名或删除操作。
  String _folderName(int? folderId) {
    if (folderId == null) return '默认收藏';
    for (final BookmarkFolder folder in _folders) {
      if (folder.id == folderId) return folder.name;
    }
    return '文件夹暂不可用';
  }

  /// 文件夹页签：单层文件夹列表（不展开成多级目录）。
  ///
  /// 删除文件夹只把其中的收藏移回默认收藏，不会连带删除收藏，
  /// 所以这一页只列文件夹本身，收藏仍在收藏页签里按文件夹筛选查看。
  Widget _buildFolders() {
    // 本地按名称（忽略大小写）过滤已读取的文件夹。
    final String query = _folderSearch.text.trim().toLowerCase();
    final List<BookmarkFolder> visible = _folders
        .where(
          (BookmarkFolder folder) => folder.name.toLowerCase().contains(query),
        )
        .toList(growable: false);
    return ListView.builder(
      // 第 0 项是计数头，之后是空态或文件夹行。
      key: const PageStorageKey<String>('browser-library-folders'),
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      itemCount: visible.isEmpty ? 2 : visible.length + 1,
      itemBuilder: (BuildContext context, int index) {
        if (index == 0) {
          // 头部：说明「删除只移回收藏、不删收藏」，打消用户顾虑。
          return _catalogHeader('共 ${visible.length} 个匹配文件夹；删除只把收藏移回默认收藏');
        }
        if (visible.isEmpty) {
          // 加载中/失败时不重复画空态，让位给顶部状态条。
          if (_catalogLoading || _catalogError != null) {
            return const SizedBox.shrink();
          }
          return _LibraryEmptyState(
            // 空态文案区分「还没有文件夹」与「搜索没匹配」。
            icon: Icons.folder_outlined,
            message: query.isEmpty ? '还没有手动创建的文件夹' : '没有匹配的文件夹',
            actionLabel: '新建单层文件夹',
            onAction: _canWriteCatalog ? () => unawaited(_editFolder()) : null,
          );
        }
        final BookmarkFolder folder = visible[index - 1];
        return Column(
          children: <Widget>[
            ListTile(
              // 行首文件夹图标 + 名称（最多两行）。
              leading: const Icon(Icons.folder_outlined),
              title: Text(
                folder.name,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              // 副标题：明确是单层文件夹，并给出创建日期。
              subtitle: Text(
                '单层文件夹 · 创建于 ${browserDayKey(folder.createdAt.toLocal())}',
              ),
              // 点整行进入编辑（只读时不可点）。
              onTap: _canWriteCatalog
                  ? () => unawaited(_editFolder(folder))
                  : null,
              trailing: PopupMenuButton<_FolderMenuAction>(
                // 行尾菜单：改名、删除（收藏会移回默认收藏，不删除）。
                enabled: _canWriteCatalog,
                tooltip: '文件夹操作',
                onSelected: (_FolderMenuAction action) {
                  // 两个动作分派。
                  switch (action) {
                    case _FolderMenuAction.rename:
                      unawaited(_editFolder(folder));
                    case _FolderMenuAction.delete:
                      unawaited(_deleteFolder(folder));
                  }
                },
                itemBuilder: (_) => const <PopupMenuEntry<_FolderMenuAction>>[
                  // 改名。
                  PopupMenuItem<_FolderMenuAction>(
                    value: _FolderMenuAction.rename,
                    child: Text('改名'),
                  ),
                  // 删除文件夹：收藏移回默认，不连带删除。
                  PopupMenuItem<_FolderMenuAction>(
                    value: _FolderMenuAction.delete,
                    child: Text('删除文件夹，收藏移回默认'),
                  ),
                ],
              ),
            ),
            // 每项下方一条分隔线。
            const Divider(height: 1),
          ],
        );
      },
    );
  }

  // 固定工具条让长列表滚动后仍可确认删除；Wrap 避免窄屏按钮互相挤压。
  Widget _buildHistorySelectionBar() {
    final bool allLoadedSelected =
        _history.isNotEmpty &&
        _history.every(
          (HistoryItem item) => _selectedHistoryIds.contains(item.id),
        );
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Wrap(
            spacing: 8,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              // 全选按钮：图标与文案随「是否已全选已加载记录」切换。
              OutlinedButton.icon(
                onPressed: _canWriteHistory ? _selectAllLoadedHistory : null,
                icon: Icon(
                  allLoadedSelected ? Icons.deselect : Icons.select_all,
                ),
                label: Text(
                  allLoadedSelected
                      ? '取消全选已加载记录'
                      : '全选已加载 ${_history.length} 条',
                ),
              ),
              // 删除所选：没有选中项或不可写时禁用。
              FilledButton.icon(
                onPressed: _canWriteHistory && _selectedHistoryIds.isNotEmpty
                    ? () => unawaited(_deleteSelectedHistory())
                    : null,
                icon: const Icon(Icons.delete_outline),
                label: Text('删除所选 ${_selectedHistoryIds.length} 条'),
              ),
              // 退出多选：只清选区，不改记录。
              TextButton(
                onPressed: _operationBusy ? null : _exitHistorySelection,
                child: const Text('退出多选'),
              ),
            ],
          ),
          // 口径说明：全选只含已加载部分；筛选/刷新会退出多选。
          Text(
            '全选只含已加载记录，继续分页不会自动勾选；搜索、刷新、切换会退出多选。',
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ],
      ),
    );
  }

  /// 历史页签：按访问时间倒序的列表，底部带翻页状态。
  ///
  /// 列表条目数比数据多 2：头部是统计表头，尾部是「加载更早 / 已全部加载」。
  Widget _buildHistory() {
    return ListView.builder(
      key: const PageStorageKey<String>('browser-library-history'),
      controller: _historyScroll,
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      itemCount: _history.isEmpty ? 2 : _history.length + 2,
      itemBuilder: (BuildContext context, int index) {
        if (index == 0) {
          final String countLabel = _historyAppliedQuery.isEmpty
              ? '全部历史共 $_historyTotal 条'
              : '全库搜索匹配 $_historyTotal 条';
          return _LibraryListHeader(
            summary: _historyLoaded
                ? '$countLabel · 已加载 ${_history.length} 条 · 按本地日期分组'
                : null,
            loading: _historyLoading,
            error: _historyError,
            hasSnapshot: _historyLoaded,
            onRetry: _operationBusy ? null : () => unawaited(_refreshHistory()),
          );
        }
        if (_history.isEmpty) {
          // 列表为空时：加载中或读取失败交给头部状态条提示，不重复画空态。
          if (_historyLoading || _historyError != null) {
            return const SizedBox.shrink();
          }
          return _LibraryEmptyState(
            icon: Icons.history,
            message: _historyAppliedQuery.isEmpty ? '还没有访问历史' : '全库中没有匹配的历史记录',
            actionLabel: _historyAppliedQuery.isEmpty ? null : '清除搜索',
            onAction: _historyAppliedQuery.isEmpty || _operationBusy
                ? null
                : _clearSearch,
          );
        }
        if (index == _history.length + 1) return _buildHistoryFooter();

        final int itemIndex = index - 1;
        final HistoryItem item = _history[itemIndex];
        // Domain 时间来自 UTC；先转换本地时间再取日键，避免跨午夜分错组。
        final DateTime localVisitedAt = item.visitedAt.toLocal();
        final String dayKey = browserDayKey(localVisitedAt);
        final bool startsDay =
            itemIndex == 0 ||
            browserDayKey(_history[itemIndex - 1].visitedAt.toLocal()) !=
                dayKey;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            if (startsDay)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 20, 16, 8),
                child: Text(
                  dayKey,
                  style: Theme.of(context).textTheme.titleSmall,
                ),
              ),
            ListTile(
              // key 与选区均使用单次访问 ID，同网址多次访问的勾选状态不能串行。
              key: ValueKey<int>(item.id),
              selected:
                  _historySelecting && _selectedHistoryIds.contains(item.id),
              leading: _historySelecting
                  ? Checkbox(
                      value: _selectedHistoryIds.contains(item.id),
                      onChanged: _canWriteHistory
                          ? (_) => _toggleHistorySelection(item.id)
                          : null,
                    )
                  : const Icon(Icons.history),
              title: Text(
                _itemTitle(item.title, item.url),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              subtitle: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(_localTimeLabel(localVisitedAt)),
                  Text(item.url, maxLines: 2, overflow: TextOverflow.ellipsis),
                ],
              ),
              // 多选期间整行只切换勾选，正常模式才返回网址；长按只打开操作选择。
              onTap: _historySelecting
                  ? (_canWriteHistory
                        ? () => _toggleHistorySelection(item.id)
                        : null)
                  : (_operationBusy || _historyLoading
                        ? null
                        : () => _openUrl(item.url)),
              onLongPress: _canWriteHistory && !_historySelecting
                  ? () => unawaited(_showHistoryActions(item))
                  : null,
              trailing: _historySelecting
                  ? null
                  : IconButton(
                      tooltip: '历史操作：收藏、删除或多选',
                      onPressed: _canWriteHistory
                          ? () => unawaited(_showHistoryActions(item))
                          : null,
                      icon: const Icon(Icons.more_vert),
                    ),
            ),
            const Divider(height: 1),
          ],
        );
      },
    );
  }

  /// 历史列表底部：正在加载更早记录 / 加载失败可重试 / 已全部加载 三种状态。
  ///
  /// 首屏加载中时整个尾巴不显示，避免和顶部的进度条重复提示。
  Widget _buildHistoryFooter() {
    // 首屏加载中：尾巴不显示（顶部已有进度条）。
    if (_historyLoading) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
      child: Column(
        children: <Widget>[
          // 三态：翻页中 / 翻页失败（可重试）/ 还有更多（可加载）/ 已全部加载。
          if (_historyLoadingMore)
            const Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: <Widget>[
                SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
                SizedBox(width: 12),
                Text('正在加载更早记录…'),
              ],
            )
          else if (_historyMoreError != null) ...<Widget>[
            // 分页失败说明「已加载部分暂不可改」，避免用户误以为能删。
            _InlineFormError(
              message: '分页读取失败：$_historyMoreError\n已加载的列表暂不可修改，请重试或刷新。',
            ),
            // 重试翻页：忙碌时禁用。
            const SizedBox(height: 8),
            OutlinedButton.icon(
              onPressed: _operationBusy
                  ? null
                  : () => unawaited(_loadMoreHistory()),
              icon: const Icon(Icons.refresh),
              label: const Text('重试加载更早记录'),
            ),
          ] else if (_historyHasMore)
            // 还有更多：点一次加载下一页（首屏出错时禁用）。
            OutlinedButton.icon(
              onPressed: _operationBusy || _historyError != null
                  ? null
                  : () => unawaited(_loadMoreHistory()),
              icon: const Icon(Icons.expand_more),
              label: const Text('加载更早记录'),
            )
          else if (_historyError == null)
            // 没有更多也没有错误：明确告知已全部加载。
            const Text('已加载全部匹配记录'),
        ],
      ),
    );
  }
}

// 菜单使用私有枚举，避免把展示文字当业务命令而在改文案时误触写入。
enum _BookmarkMenuAction { edit, script, delete }

/// 文件夹行的菜单动作：改名、删除。
///
/// 与收藏动作分开定义，是因为两者可用的操作不同——
/// 文件夹没有「网址」和「脚本」，收藏也没有「改名」。
enum _FolderMenuAction { rename, delete }

// 历史操作只返回动作，不在弹层直接写库，以复用页面提交锁和确认/表单边界。
enum _HistoryMenuAction { bookmark, delete, select }

// ── 收藏表单：校验与仓库提交失败都保留原输入，成功才通知页面刷新 ──────

class _BookmarkEditorDialog extends StatefulWidget {
  const _BookmarkEditorDialog({
    required this.bookmark,
    required this.folders,
    required this.initialFolderId,
    this.initialUrl = '',
    this.initialTitle = '',
  });

  final BookmarkItem? bookmark;
  final List<BookmarkFolder> folders;
  final int? initialFolderId;

  // 历史收藏只预填新建输入；真实收藏快照优先，绝不拿页面元数据反改原收藏。
  /// 从历史记录收藏时预填的网址；只在新建时用，编辑已有收藏时不参与。
  final String initialUrl;

  /// 从历史记录收藏时预填的标题；同样只在新建时用。
  final String initialTitle;

  /// 创建表单状态；输入与错误状态都活在下面那个 State 里。
  @override
  State<_BookmarkEditorDialog> createState() => _BookmarkEditorDialogState();
}

/// 收藏编辑表单的状态：网址、标题、文件夹三项输入，以及保存与错误状态。
///
/// 新建与编辑共用这一个表单：编辑时三项都从原记录预填，
/// 新建时用调用方给的初始值（如从历史收藏时带上网址和标题）。
class _BookmarkEditorDialogState extends State<_BookmarkEditorDialog> {
  // 字符串哨兵只属于控件，不写入数据库，也不占用任何可能的文件夹 ID。
  static const String _defaultFolderValue = 'unfiled';
  // 表单校验锚点，用于在保存前统一触发所有字段的校验。
  final GlobalKey<FormState> _formKey = GlobalKey<FormState>();
  // 两个输入控制器在 initState 里创建（需要读 widget），在 dispose 里释放。
  late final TextEditingController _url;
  late final TextEditingController _title;
  // 当前选中的文件夹；null 表示默认收藏（未分类）。
  int? _folderId;
  // 提交中标志：锁住输入与关闭行为，避免保存期间重复提交或关闭。
  bool _saving = false;
  // 提交失败的原因，显示在表单底部且不关闭弹窗，让用户改完再试。
  String? _error;

  /// 首帧前按「编辑原记录」或「新建」两种来源填充三项输入。
  ///
  /// 编辑时严格用原记录的值，包括它的文件夹——不受当前筛选器影响，
  /// 否则一次「编辑」会悄悄把收藏挪到别的文件夹。
  @override
  void initState() {
    super.initState();
    // 编辑用原记录的网址/标题；新建则用调用方预填值（可能为空）。
    _url = TextEditingController(
      text: widget.bookmark?.url ?? widget.initialUrl,
    );
    _title = TextEditingController(
      text: widget.bookmark?.title ?? widget.initialTitle,
    );
    // 文件夹同理：编辑沿用原记录，新建才沿用当前筛选的文件夹。
    _folderId = widget.bookmark == null
        ? widget.initialFolderId
        : widget.bookmark!.folderId;
  }

  /// 释放两个输入控制器；它们由本 State 创建，必须自己释放。
  @override
  void dispose() {
    _url.dispose();
    _title.dispose();
    super.dispose();
  }

  /// 选中的文件夹是否仍然存在。
  ///
  /// 用它在提交前发现「文件夹已被其它操作删掉」的情况，
  /// 避免把收藏写到一个不存在的文件夹 ID 上。
  bool get _selectedFolderExists =>
      _folderId == null ||
      widget.folders.any((BookmarkFolder folder) => folder.id == _folderId);

  /// 网址字段的校验：必须非空，且必须是 http/https 地址。
  ///
  /// 刻意不接受关键词：收藏保存的是地址，如果把关键词偷偷转成搜索结果网址，
  /// 用户下次点开收藏会得到一个搜索页而不是他以为的那个网站。
  String? _validateUrl(String? value) {
    if ((value ?? '').trim().isEmpty) return '请输入网址';
    // 收藏只接受地址，绝不把输入的关键词悄悄转换成搜索引擎网址。
    if (parseHttpAddress(value ?? '') == null) {
      return '请输入有效的 HTTP 或 HTTPS 网址，不接受关键词或应用链接';
    }
    return null;
  }

  /// 提交表单：校验 → 写入 → 关闭弹窗。
  ///
  /// 新建时先查重再写入，并把 rejectExisting 传给仓库：
  /// 「查询后并发新增」的窗口由事务兜底，不会出现两条同网址收藏。
  /// 失败时保持弹窗打开并显示原因，让用户能就着原输入修改重试。
  Future<void> _save() async {
    // 已经在提交或页面已销毁时不重复进入。
    if (!mounted || _saving) return;
    // 先跑一遍全部字段校验，不合格就不往下走。
    if (!(_formKey.currentState?.validate() ?? false)) return;
    // 再用同一个解析函数把输入规范化成标准网址；不一致说明校验已失效。
    final Uri? address = parseHttpAddress(_url.text);
    if (address == null) return;
    FocusScope.of(context).unfocus();
    // 进入提交态并清掉上一次的错误提示。
    setState(() {
      _saving = true;
      _error = null;
    });

    try {
      final String url = address.toString();
      // 标题允许为空，列表会回退显示网址，所以这里只去空白不强求。
      final String title = _title.text.trim();
      final BookmarkItem? bookmark = widget.bookmark;
      if (bookmark == null) {
        // 预查询便于立即说明保留原收藏；事务仍复核重复，防止查询后并发新增假保存。
        final bool exists = await BrowserRepository.isBookmarked(url);
        if (!mounted) return;
        // 已存在就明确拒绝，并告诉用户去哪改，而不是覆盖原收藏。
        if (exists) {
          throw const FormatException('该网址已在收藏中，原标题和文件夹保持不变；如需修改请编辑原收藏');
        }
        await BrowserRepository.addBookmark(
          url,
          title,
          folderId: _folderId,
          // 让仓库在事务里再拒一次重复，堵住查询之后的并发窗口。
          rejectExisting: true,
        );
      } else {
        // 编辑必须有主键，缺了就说明这条记录已经不完整，让用户刷新列表。
        final int? id = bookmark.id;
        if (id == null) {
          throw const FormatException('原收藏缺少记录 ID，请关闭表单后刷新列表');
        }
        await BrowserRepository.updateBookmark(
          id: id,
          url: url,
          title: title,
          folderId: _folderId,
        );
      }
      if (!mounted) return;
      setState(() => _saving = false);
      // 返回 true 通知调用方：确实写入成功了，可以刷新列表并提示。
      Navigator.of(context).pop<bool>(true);
    } catch (error) {
      if (!mounted) return;
      // 失败时不关闭弹窗，把原因显示出来让用户修改后重试。
      setState(() {
        _saving = false;
        _error = _readableError(error);
      });
    }
  }

  /// 用户重新输入时清掉上一次的错误提示；提交中不动，避免提示闪烁。
  void _clearError() {
    if (_error != null && !_saving) setState(() => _error = null);
  }

  /// 表单布局：网址、标题、文件夹三项输入 + 错误提示 + 取消/保存。
  ///
  /// 用 PopScope 拦住系统返回：保存过程中不允许关闭，
  /// 否则用户会在写入还没结束时关掉弹窗，然后重复提交。
  @override
  Widget build(BuildContext context) {
    // 选中的文件夹可能已被删除，用来在界面上给出提示并禁用保存。
    final bool missingFolder = !_selectedFolderExists;
    return PopScope(
      // 系统返回和取消按钮同样服从提交锁，保存过程中不能关闭后再重复保存。
      canPop: !_saving,
      child: AlertDialog(
        title: Text(widget.bookmark == null ? '新增收藏' : '编辑收藏'),
        scrollable: true,
        content: SizedBox(
          width: 440,
          child: Form(
            key: _formKey,
            autovalidateMode: AutovalidateMode.onUserInteraction,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                // 网址输入：省略协议会补 HTTPS，但不会把 HTTP 改成 HTTPS。
                TextFormField(
                  controller: _url,
                  enabled: !_saving,
                  autofocus: true,
                  keyboardType: TextInputType.url,
                  textInputAction: TextInputAction.next,
                  autocorrect: false,
                  enableSuggestions: false,
                  validator: _validateUrl,
                  onChanged: (_) => _clearError(),
                  decoration: const InputDecoration(
                    labelText: '网址',
                    helperText: '省略协议的合法主机会补 HTTPS；HTTP 不会被改成 HTTPS',
                    helperMaxLines: 2,
                  ),
                ),
                const SizedBox(height: 16),
                // 标题（可留空）：留空时列表显示网址；改这条不影响别的收藏。
                TextFormField(
                  controller: _title,
                  enabled: !_saving,
                  textInputAction: TextInputAction.done,
                  onChanged: (_) => _clearError(),
                  onFieldSubmitted: (_) => unawaited(_save()),
                  decoration: const InputDecoration(
                    labelText: '标题（可留空）',
                    helperText: '留空时列表显示网址；显式编辑不会修改另一条收藏',
                    helperMaxLines: 2,
                  ),
                ),
                const SizedBox(height: 16),
                // 文件夹下拉：默认收藏用哨兵值；原文件夹失效时保留一个不可选占位项。
                DropdownButtonFormField<String>(
                  initialValue: _folderId?.toString() ?? _defaultFolderValue,
                  isExpanded: true,
                  decoration: const InputDecoration(labelText: '文件夹'),
                  items: <DropdownMenuItem<String>>[
                    // 固定项：默认收藏。
                    const DropdownMenuItem<String>(
                      value: _defaultFolderValue,
                      child: Text('默认收藏'),
                    ),
                    // 各手动文件夹；名字只用于展示，值是 ID 字符串。
                    for (final BookmarkFolder folder in widget.folders)
                      DropdownMenuItem<String>(
                        value: folder.id.toString(),
                        child: Text(
                          folder.name,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    // 原文件夹已失效：放一个禁用项提示重新选择，不偷偷改归属。
                    if (missingFolder)
                      DropdownMenuItem<String>(
                        value: _folderId.toString(),
                        enabled: false,
                        child: const Text('原文件夹不可用，请重新选择'),
                      ),
                  ],
                  onChanged: _saving
                      ? null
                      : (String? value) {
                          // 哨兵值还原成 null（默认收藏），其余解析成 ID。
                          if (value == null) return;
                          setState(() {
                            _folderId = value == _defaultFolderValue
                                ? null
                                : int.parse(value);
                            _error = null;
                          });
                        },
                  // 校验：必须选一个现存文件夹或默认收藏。
                  validator: (_) =>
                      _selectedFolderExists ? null : '请选择现存文件夹或默认收藏',
                ),
                // 提交失败的原因：保留输入，用户改完可重试。
                if (_error != null) ...<Widget>[
                  const SizedBox(height: 16),
                  _InlineFormError(message: _error!),
                ],
              ],
            ),
          ),
        ),
        actions: <Widget>[
          // 取消：不改任何内容（保存中不响应）。
          TextButton(
            onPressed: _saving
                ? null
                : () => Navigator.of(context).pop<bool>(false),
            child: const Text('取消'),
          ),
          // 保存：忙碌时禁用，文案由 _SubmitLabel 显示进度。
          FilledButton(
            onPressed: _saving ? null : () => unawaited(_save()),
            child: _SubmitLabel(busy: _saving, text: '保存收藏'),
          ),
        ],
      ),
    );
  }
}

// ── 文件夹表单：默认收藏不参与这里，手动文件夹只有名称而没有父目录 ────

class _FolderEditorDialog extends StatefulWidget {
  /// 构造：folder 为空表示新建，否则是重命名该文件夹。
  const _FolderEditorDialog({this.folder});

  /// 要编辑的文件夹；null 表示新建。
  final BookmarkFolder? folder;

  /// 创建表单状态；名称输入与错误状态都活在下面那个 State 里。
  @override
  State<_FolderEditorDialog> createState() => _FolderEditorDialogState();
}

/// 文件夹编辑表单的状态：只有一个名称输入。
///
/// 文件夹是单层的，没有父目录，所以这里只有名称一项，
/// 重命名时预填原名，新建时为空。
class _FolderEditorDialogState extends State<_FolderEditorDialog> {
  // 表单校验锚点，保存前触发校验用。
  final GlobalKey<FormState> _formKey = GlobalKey<FormState>();
  // 名称输入控制器：initState 创建，dispose 释放。
  late final TextEditingController _name;
  // 提交中标志：锁住输入与关闭，避免重复提交。
  bool _saving = false;
  // 提交失败原因，显示在表单里且不关闭弹窗。
  String? _error;

  /// 首帧前填充名称：编辑用原名，新建留空。
  @override
  void initState() {
    super.initState();
    _name = TextEditingController(text: widget.folder?.name ?? '');
  }

  /// 释放名称控制器；它由本 State 创建，必须自己释放。
  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  /// 提交文件夹：校验名称 → 新建或重命名 → 关闭弹窗。
  ///
  /// 失败（例如同级重名）时保持弹窗打开并显示原因，
  /// 让用户直接改名重试，不用重新打开一遍表单。
  Future<void> _save() async {
    if (!mounted || _saving) return;
    if (!(_formKey.currentState?.validate() ?? false)) return;
    FocusScope.of(context).unfocus();
    // 开始保存：清掉上次错误并锁住表单，避免写入期间重复提交。
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      // 重名和已删除关联仍由仓库事务校验，错误不会先关闭表单或丢掉名称。
      await BrowserRepository.saveFolder(
        id: widget.folder?.id,
        name: _name.text.trim(),
      );
      if (!mounted) return;
      setState(() => _saving = false);
      Navigator.of(context).pop<bool>(true);
    } catch (error) {
      if (!mounted) return;
      // 保存失败：保留输入并把可读原因显示在表单里，供用户修改后重试。
      setState(() {
        _saving = false;
        _error = _readableError(error);
      });
    }
  }

  /// 文件夹表单布局：名称输入 + 错误提示 + 取消/保存。
  ///
  /// 用 PopScope 在提交期间拦住系统返回，避免写入还没结束就关掉弹窗重复提交。
  @override
  Widget build(BuildContext context) {
    return PopScope(
      // 提交中拦住系统返回，避免写到一半关窗重复提交。
      canPop: !_saving,
      child: AlertDialog(
        title: Text(widget.folder == null ? '新建单层文件夹' : '文件夹改名'),
        scrollable: true,
        content: SizedBox(
          width: 440,
          child: Form(
            key: _formKey,
            autovalidateMode: AutovalidateMode.onUserInteraction,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                // 名称输入：不能为空；输入时清掉上一次的提交错误。
                TextFormField(
                  controller: _name,
                  autofocus: true,
                  enabled: !_saving,
                  textInputAction: TextInputAction.done,
                  validator: (String? value) =>
                      (value ?? '').trim().isEmpty ? '文件夹名称不能为空' : null,
                  onChanged: (_) {
                    if (_error != null && !_saving) {
                      setState(() => _error = null);
                    }
                  },
                  onFieldSubmitted: (_) => unawaited(_save()),
                  decoration: const InputDecoration(
                    labelText: '文件夹名称',
                    helperText: '只建立单层文件夹，不建立子目录；改名不会改变收藏归属',
                    helperMaxLines: 2,
                  ),
                ),
                // 提交失败原因：留窗让用户修改或重试。
                if (_error != null) ...<Widget>[
                  const SizedBox(height: 16),
                  _InlineFormError(message: _error!),
                ],
              ],
            ),
          ),
        ),
        actions: <Widget>[
          // 取消：不改动（保存中禁用）。
          TextButton(
            onPressed: _saving
                ? null
                : () => Navigator.of(context).pop<bool>(false),
            child: const Text('取消'),
          ),
          // 保存：忙碌时禁用，文案显示提交进度。
          FilledButton(
            onPressed: _saving ? null : () => unawaited(_save()),
            child: _SubmitLabel(busy: _saving, text: '保存文件夹'),
          ),
        ],
      ),
    );
  }
}

// ── 删除确认：破坏性写入在确认窗内执行，仓库失败留窗让用户取消或重试 ───

class _ConfirmMutationDialog extends StatefulWidget {
  const _ConfirmMutationDialog({
    required this.title,
    required this.message,
    required this.confirmLabel,
    required this.onConfirm,
  });

  /// 标题（如「删除收藏？」），由调用方给出，确认框不含业务判断。
  final String title;

  /// 正文说明：必须写清影响范围与是否可撤销，让用户确认前就知道后果。
  final String message;

  /// 确认按钮文案（如「删除收藏」），动词要与实际操作一致。
  final String confirmLabel;

  /// 真正执行写入的回调；抛错就保持弹窗打开并显示原因。
  final Future<void> Function() onConfirm;

  /// 创建确认框状态；提交中标志与错误状态都活在下面那个 State 里。
  @override
  State<_ConfirmMutationDialog> createState() => _ConfirmMutationDialogState();
}

/// 通用确认框的状态：只管「提交中」与「错误」两件事。
///
/// 具体的写入逻辑由调用方通过 onConfirm 提供，
/// 这样所有破坏性操作共用同一套「提交 → 成功关闭 / 失败留窗」的行为。
class _ConfirmMutationDialogState extends State<_ConfirmMutationDialog> {
  // 提交中标志：锁住按钮与关闭，避免重复提交同一笔删除。
  bool _saving = false;
  // 提交失败原因，显示在弹窗里；失败不关闭，用户可重试。
  String? _error;

  /// 执行调用方给的写入回调，成功才关闭弹窗。
  ///
  /// 失败时保留弹窗并显示原因：破坏性操作重试代价低，
  /// 但如果直接关掉，用户会不确定到底删没删。
  Future<void> _confirm() async {
    if (!mounted || _saving) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await widget.onConfirm();
      if (!mounted) return;
      setState(() => _saving = false);
      // 返回 true 让调用方知道确实提交成功，可以去刷新列表并提示。
      Navigator.of(context).pop<bool>(true);
    } catch (error) {
      if (!mounted) return;
      // 提交失败：解锁并回显错误，弹窗保持打开以便用户取消或重试。
      setState(() {
        _saving = false;
        _error = _readableError(error);
      });
    }
  }

  /// 确认框布局：标题、说明、错误提示、取消与确认按钮。
  ///
  /// 提交期间用 PopScope 拦住返回，避免写入途中关掉弹窗造成状态不明。
  @override
  Widget build(BuildContext context) {
    final ColorScheme colors = Theme.of(context).colorScheme;
    return PopScope(
      // 提交期间拦住返回，避免写入途中关窗造成状态不明。
      canPop: !_saving,
      child: AlertDialog(
        title: Text(widget.title),
        scrollable: true,
        content: SizedBox(
          width: 440,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              // 破坏性说明：由调用方给出具体影响范围。
              Text(widget.message),
              // 提交失败原因：留窗让用户重试或取消。
              if (_error != null) ...<Widget>[
                const SizedBox(height: 16),
                _InlineFormError(message: _error!),
              ],
            ],
          ),
        ),
        actions: <Widget>[
          // 取消：不执行任何修改（保存中禁用）。
          TextButton(
            onPressed: _saving
                ? null
                : () => Navigator.of(context).pop<bool>(false),
            child: const Text('取消'),
          ),
          // 确认：用错误色标出破坏性操作；忙碌时禁用并显示进度。
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: colors.error,
              foregroundColor: colors.onError,
            ),
            onPressed: _saving ? null : () => unawaited(_confirm()),
            child: _SubmitLabel(busy: _saving, text: widget.confirmLabel),
          ),
        ],
      ),
    );
  }
}

// ── 私有展示组件与文字：共享状态说明，确保旧快照和保存错误不被掩盖 ────

class _LibraryListHeader extends StatelessWidget {
  /// 构造：把「数量摘要 / 是否在加载 / 错误 / 是否有旧快照」都显式传进来。
  const _LibraryListHeader({
    required this.summary,
    required this.loading,
    required this.error,
    required this.hasSnapshot,
    required this.onRetry,
  });

  /// 数量摘要（如「列表已加载 12 条收藏」）；为 null 表示还没有可用快照。
  final String? summary;

  /// 是否正在读取；与「是否有旧快照」组合出不同的提示文案。
  final bool loading;

  /// 读取失败原因；非空时显示重试按钮。
  final String? error;

  /// 是否已有上一次成功读取的结果。有旧快照时列表仍可参考，但不可修改。
  final bool hasSnapshot;

  /// 重试回调；为 null 时重试按钮禁用。
  final VoidCallback? onRetry;

  /// 表头布局：摘要一行 + 加载中一行 + 出错时的说明与重试。
  ///
  /// 关键是区分「首次读取」和「刷新失败但有旧数据」：
  /// 前者不能显示假数量，后者要明确告诉用户「下面这份是上次的结果、暂不可改」。
  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          // 只有真正读到数据才显示摘要，避免 0 条这种误导性数字。
          if (summary != null)
            Text(summary!, style: Theme.of(context).textTheme.bodySmall),
          // 加载中单独一行小转圈，文案随有没有旧快照而不同。
          if (loading) ...<Widget>[
            const SizedBox(height: 8),
            Row(
              children: <Widget>[
                const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(hasSnapshot ? '正在刷新，旧列表暂不可修改…' : '正在读取本地资料…'),
                ),
              ],
            ),
          ],
          // 出错时给原因、旧快照说明和重试入口。
          if (error != null) ...<Widget>[
            const SizedBox(height: 8),
            _InlineFormError(message: '读取失败：$error'),
            if (hasSnapshot)
              const Padding(
                padding: EdgeInsets.only(top: 8),
                child: Text('以下为上次成功读取的结果，暂不可修改，请重试刷新。'),
              ),
            const SizedBox(height: 8),
            OutlinedButton.icon(
              onPressed: onRetry,
              icon: const Icon(Icons.refresh),
              label: const Text('重试刷新'),
            ),
          ],
        ],
      ),
    );
  }
}

// 空列表只在成功读取后出现，不能把仓库失败伪装成没有数据。
/// 空状态提示：图标 + 一句说明 + 可选的行动按钮。
///
/// 只在**成功读取后确实没有数据**时出现。读取失败要走错误态，
/// 绝不能显示成「这里空空如也」，否则用户会以为自己的收藏丢了。
class _LibraryEmptyState extends StatelessWidget {
  /// 构造：message 必填；带 actionLabel 时才显示底部按钮。
  const _LibraryEmptyState({
    required this.icon,
    required this.message,
    this.actionLabel,
    this.onAction,
  });

  /// 空状态图标，用来快速表达是「没有收藏」还是「没有历史」。
  final IconData icon;

  /// 一句说明，讲清「为什么这里是空的」。
  final String message;

  /// 行动按钮文案；为 null 时不显示按钮。
  final String? actionLabel;

  /// 行动按钮回调，通常指向「新增」或「去别处看看」。
  final VoidCallback? onAction;

  /// 空状态布局：居中图标、说明文字、可选的行动按钮。
  @override
  Widget build(BuildContext context) {
    // 统一的空态层级和主次色由共用组件维护，旧调用点无需更改业务文案。
    return AppEmptyState(
      icon: icon,
      title: message,
      actionLabel: actionLabel,
      onAction: onAction,
    );
  }
}

// 错误放在表单内并设实时语义提示，不靠瞬时消息替代可继续修改的输入。
/// 表单内的错误提示：红色文字 + liveRegion 语义。
///
/// 为什么不只用 SnackBar：瞬时提示一过就没了，用户改输入时需要一直看到
/// 「上次为什么失败」。liveRegion 让读屏软件也能主动播报这条错误。
class _InlineFormError extends StatelessWidget {
  /// 构造：message 是要显示的错误原因，已由调用方转成可读文本。
  const _InlineFormError({required this.message});

  /// 错误原因文本。
  final String message;

  /// 错误提示布局：红色小字，语义上标记为实时区域以便读屏播报。
  @override
  Widget build(BuildContext context) {
    return Semantics(
      liveRegion: true,
      child: Text(
        message,
        style: TextStyle(color: Theme.of(context).colorScheme.error),
      ),
    );
  }
}

// 按钮保持明确的提交动词，同时显示进度，让禁重复不是无反馈的失效点击。
/// 提交按钮内的标签：忙碌时显示小转圈 + 原文，空闲时只显示原文。
///
/// 目的：按钮在被禁用（防重复提交）期间仍然给出「正在处理」的反馈，
/// 而不是变成一个毫无反应的灰按钮，让用户以为点击失效又反复点。
class _SubmitLabel extends StatelessWidget {
  /// 构造：busy 控制是否显示转圈，text 是提交动词（如「保存收藏」）。
  const _SubmitLabel({required this.busy, required this.text});

  /// 是否正在提交；为真时在文字前加一个小转圈。
  final bool busy;

  /// 按钮文字，保持明确的动词，让用户知道点下去会发生什么。
  final String text;

  /// 标签布局：可选转圈 + 动词文字，整体保持紧凑以适配按钮宽度。
  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        if (busy) ...<Widget>[
          const SizedBox(
            width: 16,
            height: 16,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
          const SizedBox(width: 8),
        ],
        Text(busy ? '处理中…' : text),
      ],
    );
  }
}

// 旧记录可能没有标题；只在展示时兜底，不把网址自动写回用户的手动标题。
String _itemTitle(String title, String url) =>
    title.trim().isEmpty ? url : title;

// 输入是已转本地的时间，补零只负责展示，不参与分页或分组的数据转换。
String _localTimeLabel(DateTime localTime) {
  final String hour = localTime.hour.toString().padLeft(2, '0');
  final String minute = localTime.minute.toString().padLeft(2, '0');
  final String second = localTime.second.toString().padLeft(2, '0');
  return '$hour:$minute:$second';
}

/// 把文件字节数转成简短可读大小，只服务于收藏列表的本地 HTML 说明。
String _localHtmlSize(int bytes) {
  // 小于 1 KiB 直接用字节，避免显示无意义的 0.0 KB。
  if (bytes < 1024) return '$bytes B';
  // 小于 1 MiB 以 KB 保留一位小数，便于区分较小的本地页面。
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  // 更大文件以 MB 保留一位小数，最多覆盖导入限制的 16 MiB。
  return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
}

// 仓库提供中文异常，去掉包装前缀让错误在表单内易读，仍保留真实失败原因。
String _readableError(Object error) {
  if (error is FormatException) return error.message;
  String message = error.toString();
  for (final String prefix in <String>[
    'Exception: ',
    'Bad state: ',
    'Invalid argument(s): ',
  ]) {
    if (message.startsWith(prefix)) {
      message = message.substring(prefix.length);
      break;
    }
  }
  return message.isEmpty ? '操作未完成，请重试' : message;
}
