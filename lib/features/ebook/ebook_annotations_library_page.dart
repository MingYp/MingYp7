// 职责：全书架活跃批注检索、书籍/颜色筛选及按原身份回到正文；入口EbookAnnotationsLibraryPage。
// 取舍：最近删除仍归原书恢复页，本页只展示活跃批注；搜索按字面区分大小写，不扩大为全文书籍搜索。
import 'dart:async';

import 'package:flutter/material.dart';

import 'ebook_features.dart';
import 'ebook_reader_page.dart';
import 'ebook_repository.dart';
import '../../pages/excerpt_collection_page.dart';

/// 全书架批注统一入口，不依赖当前打开的是哪一本书。
class EbookAnnotationsLibraryPage extends StatefulWidget {
  /// 不传正文或阅读位置，打开条目后由阅读器重新校验真实批注身份。
  const EbookAnnotationsLibraryPage({super.key});

  /// 检索条件、分页与过期请求代次只在当前页管理。
  @override
  State<EbookAnnotationsLibraryPage> createState() =>
      _EbookAnnotationsLibraryPageState();
}

class _EbookAnnotationsLibraryPageState
    extends State<EbookAnnotationsLibraryPage> {
  final _search = TextEditingController();
  List<BookMeta> _books = const [];
  List<EbookAnnotationSearchHit> _items = const [];
  int _bookId = 0, _revision = 0;
  EbookHighlightColor? _color;
  Timer? _debounce;
  bool _loading = false, _more = true, _opening = false;
  String? _error;
  final Set<int> _selected = {};

  /// 进入后才读书目和批注摘要，不解析全书或提前建立阅读会话。
  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  /// 作废迟到查询并释放关键词控制器，不持有离页后的私人引文列表。
  @override
  void dispose() {
    _revision++;
    _debounce?.cancel();
    _search.dispose();
    super.dispose();
  }

  /// 每次新条件重读第一页，追加仅延续当前请求范围，失败不把旧结果混入新条件。
  Future<void> _load({bool append = false}) async {
    // 追加互斥，新筛选则以代次作废旧查询而无需等待旧结果返回。
    if (append && (_loading || !_more)) return;
    _debounce?.cancel();
    final revision = ++_revision;
    final offset = append ? _items.length : 0;
    final query = _search.text,
        bookId = _bookId == 0 ? null : _bookId,
        color = _color;
    // 条件读取开始清除旧错误，新条件的加载状态立即反映到界面。
    setState(() {
      _loading = true;
      _error = null;
      // 新条件重置结果，追加则保留同一条件的前页，避免混合查询范围。
      if (!append) {
        _items = const [];
        _selected.clear();
      }
    });
    // 书目与批注查询都在同一错误边界内，失败不得冒充检索完成。
    try {
      final books = await EbookRepository.listBooks();
      final items = await EbookRepository.searchAnnotations(
        query: query,
        bookId: bookId,
        color: color,
        offset: offset,
      );
      // 用户改变条件或离页后，旧查询不能再覆盖当前结果。
      if (!mounted || revision != _revision) return;
      // 当前代次的书目、批注和分页资格整批发布，旧请求不能拆开覆盖。
      setState(() {
        _books = books;
        _items = append ? [..._items, ...items] : items;
        _more = items.length == 80;
      });
    } catch (_) {
      // 数据库错误与没有批注分开，明确允许重新检索。
      if (mounted && revision == _revision)
        // 只向当前页面发布检索失败，保留可见重试入口而不自动修改批注。
        setState(() => _error = '批注检索未完成，请刷新重试。');
    } finally {
      // 仅当前代次释放加载状态，防止过期请求提前启用新分页按钮。
      if (mounted && revision == _revision) setState(() => _loading = false);
    }
  }

  /// 输入防抖只影响检索，不会自动修改或导出批注。
  void _changed(String _) {
    _debounce?.cancel();
    _revision++;
    // 输入立即作废旧请求并清除旧条件结果，防抖期间不能追加到另一组查询。
    setState(() {
      _loading = true;
      _items = const [];
      _error = null;
      _selected.clear();
    });
    _debounce = Timer(
      const Duration(milliseconds: 350),
      () => unawaited(_load()),
    );
  }

  /// 只汇编明确勾选的身份，导出前重查最新活跃状态，不把已加载结果当自动全选。
  Future<void> _collect() async {
    // 筛选未完成或其他路由已打开时不使用可能过期的选择。
    if (_opening || _loading || _error != null || _selected.isEmpty) return;
    final ids = Set<int>.of(_selected);
    // 冻结勾选身份后独占汇编导航，等待期间不允许改变选区。
    setState(() => _opening = true);
    // 先事务重查所选活跃批注，再打开冻结汇编，不导出过期片段。
    try {
      final items = await EbookRepository.selectedAnnotations(ids);
      // 等待重查期间离页则丢弃结果，不能跨路由抢开汇编。
      if (!mounted) return;
      await Navigator.of(context).push<void>(
        MaterialPageRoute(builder: (_) => ExcerptCollectionPage(items: items)),
      );
    } catch (error) {
      // 源条目变化整批失败，保留选择供用户重新核对或刷新。
      if (mounted)
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('汇编未打开：$error')));
    } finally {
      // 路由返回后仅释放操作锁，不改变原阅读状态。
      if (mounted) setState(() => _opening = false);
    }
  }

  /// 显式选择条目后沿用阅读器的手动跳转协议，听书暂停和位置租约仍归原入口。
  Future<void> _open(EbookAnnotationSearchHit hit) async {
    // 页面导航互斥，不因连点同时建立多个阅读器。
    if (_opening) return;
    // 从打开阅读器开始独占导航，连点不建立多份阅读会话。
    setState(() => _opening = true);
    // 阅读器返回后重读最新批注，最后释放导航锁，保持阅读位置处理归原入口。
    try {
      await Navigator.of(context).push<void>(
        MaterialPageRoute(
          settings: RouteSettings(
            name: '/ebook-reader/${hit.annotation.bookId}',
          ),
          builder: (_) => ReaderPage(
            bookId: hit.annotation.bookId,
            initialAnnotationId: hit.annotation.id,
          ),
        ),
      );
      // 原阅读器可能修改批注，返回后必须以数据库最新状态为准。
      if (mounted) await _load();
    } finally {
      // 已离页时不再发布旧导航状态。
      if (mounted) setState(() => _opening = false);
    }
  }

  /// 控制和列表放在同一滚动区，大字体及横屏也能完整查看检索入口。
  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('全书架批注'),
      actions: [
        IconButton(
          onPressed: _loading || _opening ? null : () => _load(),
          tooltip: '刷新检索',
          icon: const Icon(Icons.refresh),
        ),
      ],
    ),
    body: ListView.builder(
      itemCount: _items.length + 2,
      itemBuilder: (context, index) {
        // 头部条件独立于书架筛选，不偷偷限定当前可见书籍。
        if (index == 0)
          return Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              children: [
                const Text('查找所有活跃批注的引文或备注，按文字字面匹配并区分大小写。点条目回到原书原位置。'),
                Wrap(
                  spacing: 8,
                  children: [
                    TextButton(
                      onPressed: _loading || _opening
                          ? null
                          : () => // 只选择已加载的实际主键，不把尚未读取结果隐式当作全选。
                            setState(
                              () => _selected.addAll(
                                _items.map((item) => item.annotation.id),
                              ),
                            ),
                      child: const Text('选择已加载条目'),
                    ),
                    TextButton(
                      onPressed: _opening
                          ? null
                          : () => // 清除只是本页勾选状态，不删除任何书籍或批注。
                                setState(_selected.clear),
                      child: const Text('清空选择'),
                    ),
                    FilledButton.tonal(
                      onPressed:
                          _loading ||
                              _opening ||
                              _error != null ||
                              _selected.isEmpty
                          ? null
                          : _collect,
                      child: Text('汇编所选（${_selected.length}）'),
                    ),
                  ],
                ),
                TextField(
                  controller: _search,
                  enabled: !_opening,
                  onChanged: _changed,
                  decoration: const InputDecoration(
                    labelText: '搜索引文或备注',
                    prefixIcon: Icon(Icons.search),
                  ),
                ),
                DropdownButtonFormField<int>(
                  initialValue: _bookId,
                  isExpanded: true,
                  decoration: const InputDecoration(labelText: '书籍范围'),
                  items: [
                    const DropdownMenuItem(value: 0, child: Text('全部书籍')),
                    // 若旧选择的书已移除仍保留可辨认占位，用户可切回全部刷新。
                    if (_bookId != 0 &&
                        !_books.any((book) => book.id == _bookId))
                      DropdownMenuItem(
                        value: _bookId,
                        child: const Text('所选书籍已变化'),
                      ),
                    // 每本书以稳定主键列出，重名书也能通过身份区分筛选范围。
                    for (final book in _books)
                      DropdownMenuItem(
                        value: book.id,
                        child: Text(
                          '${book.title} · #${book.id}',
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                  ],
                  onChanged: _opening
                      ? null
                      : (value) {
                          // 条件明确改变才重读第一页，不让旧偏移造成新结果漏项。
                          if (value != null) {
                            // 用户明确选择后才切换书籍条件，并从该条件第一页重新读取。
                            setState(() => _bookId = value);
                            unawaited(_load());
                          }
                        },
                ),
                Wrap(
                  spacing: 8,
                  children: [
                    ChoiceChip(
                      label: const Text('全部颜色'),
                      selected: _color == null,
                      onSelected: _opening
                          ? null
                          : (_) {
                              // 全部颜色只解除筛选，不改任一原批注颜色。
                              setState(() => _color = null);
                              unawaited(_load());
                            },
                    ),
                    // 枚举每种合法颜色，筛选只读颜色标记，不改原批注内容。
                    for (final color in EbookHighlightColor.values)
                      ChoiceChip(
                        label: Text(color.label),
                        selected: _color == color,
                        onSelected: _opening
                            ? null
                            : (_) {
                                // 颜色按稳定枚举查询，筛选后重新读取第一页。
                                setState(() => _color = color);
                                unawaited(_load());
                              },
                      ),
                  ],
                ),
                // 加载中显示进度，防抖和数据库等待均不伪造即时完整结果。
                if (_loading) const LinearProgressIndicator(),
                // 查询失败持续展示，不能把错误当成没有批注。
                if (_error != null) Text(_error!),
                // 只有当前条件成功读取且为空才给空态，避免隐藏尚未完成的检索。
                if (!_loading && _error == null && _items.isEmpty)
                  const Text('当前条件没有活跃批注'),
              ],
            ),
          );
        // 按批次继续读取，不把首批80条冒充所有检索结果。
        if (index == _items.length + 1)
          return Padding(
            padding: const EdgeInsets.all(12),
            child: Center(
              child: _more
                  ? TextButton(
                      onPressed: _loading || _opening
                          ? null
                          : () => _load(append: true),
                      child: const Text('加载更多批注'),
                    )
                  : Text('已显示 ${_items.length} 条'),
            ),
          );
        final hit = _items[index - 1], annotation = hit.annotation;
        return Card(
          child: ListTile(
            leading: Checkbox(
              value: _selected.contains(annotation.id),
              fillColor: WidgetStateProperty.resolveWith(
                (states) => states.contains(WidgetState.selected)
                    ? Color(annotation.color.argb)
                    : null,
              ),
              onChanged: _opening || _loading || _error != null
                  ? null
                  : (value) => // 勾选按真实批注身份更新，分页排序变化不改变已选对象。
                    setState(() {
                      // 多选只记录主键，分页追加不会把未显示或同名条目误加入。
                      if (value == true) {
                        _selected.add(annotation.id);
                      } else // 取消勾选仅移除本地身份，不修改原批注的活跃状态。
                      {
                        _selected.remove(annotation.id);
                      }
                    }),
            ),
            title: Text(
              annotation.quote,
              maxLines: 4,
              overflow: TextOverflow.ellipsis,
            ),
            subtitle: Text(
              '${hit.bookTitle} · 第${annotation.chapterIndex + 1}章\n${annotation.note.isEmpty ? '仅高亮' : annotation.note}',
            ),
            onTap: _opening ? null : () => _open(hit),
          ),
        );
      },
    ),
  );
}
