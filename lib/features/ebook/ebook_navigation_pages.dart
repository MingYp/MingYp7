// ─────────────────────────────────────────────────────────────
// 职责：电子书目录搜索、显式全文搜索、书签管理及安全文本编辑弹窗。
// 对外入口：EbookTocPage、EbookSearchPage、EbookBookmarksPage、showEbookTextDialog。
// 取舍：各导航页返回 UTF-16 字符位置，绝不管理 Reader 的翻页控制器；
//       全文检索只在提交时后台执行，避免每次输入都扫描整本书。
// ─────────────────────────────────────────────────────────────

import 'dart:async';

import 'package:flutter/material.dart';

import 'ebook_domain.dart';
import 'ebook_models.dart';
import 'ebook_repository.dart';

// #region 安全文本编辑
/// 打开由独立 State 管理控制器的编辑框，避免路由退场动画仍引用已释放控制器。
Future<String?> showEbookTextDialog(
  BuildContext context, {
  required String title,
  required String initialValue,
  required String label,
  bool allowEmpty = false,
}) => showDialog<String>(
  context: context,
  builder: (_) => _EbookTextDialog(
    title: title,
    initialValue: initialValue,
    label: label,
    allowEmpty: allowEmpty,
  ),
);

/// 单行/多行文本输入弹窗。
///
/// 供书签备注、批注笔记这类「输入一句话」的场景复用；
/// 校验只做「是否允许为空」，其余内容原样保存。
class _EbookTextDialog extends StatefulWidget {
  const _EbookTextDialog({
    required this.title,
    required this.initialValue,
    required this.label,
    required this.allowEmpty,
  });
  final String title;

  /// 输入框初始内容（编辑已有书签备注时预填）。
  final String initialValue;

  /// 输入框的标签文字。
  final String label;

  /// 是否允许保存空值；书签备注允许为空，书名之类不允许。
  final bool allowEmpty;

  /// 创建单行文本弹窗状态；输入内容与校验错误都活在下面那个 State 里。
  @override
  State<_EbookTextDialog> createState() => _EbookTextDialogState();
}

/// 单输入框弹窗的状态：一个文本控制器 + 一条错误提示。
///
/// 用于书签备注、批注笔记这类「输入一句话」的场景。
/// 校验只做「是否允许为空」，其余内容原样保存，不做格式限制。
class _EbookTextDialogState extends State<_EbookTextDialog> {
  // 文本控制器在字段初始化时创建，销毁时释放。
  late final TextEditingController _controller = TextEditingController(
    text: widget.initialValue,
  );
  // 校验错误提示；非空时显示在输入框下方。
  String? _error;

  /// 释放文本控制器；它由本 State 创建，必须自己释放。
  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  /// 提交：去空白后校验，通过则返回文本，不通过就地显示错误。
  ///
  /// 返回的是 trim 后的值：首尾空白对备注没有意义，
  /// 也避免用户用空格绕过「不允许为空」的校验。
  void _submit() {
    final String value = _controller.text.trim();
    if (value.isEmpty && !widget.allowEmpty) {
      setState(() => _error = '不能为空');
      return;
    }
    Navigator.pop(context, value);
  }

  /// 弹窗布局：标题 + 多行输入框 + 取消/保存。
  ///
  /// 输入框设了 1~3 行自适应：备注可能较长，但也不该撑满整屏。
  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.title),
    content: TextField(
      controller: _controller,
      autofocus: true,
      maxLines: 3,
      minLines: 1,
      decoration: InputDecoration(labelText: widget.label, errorText: _error),
      onSubmitted: (_) => _submit(),
    ),
    actions: <Widget>[
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(onPressed: _submit, child: const Text('保存')),
    ],
  );
}
// #endregion

// #region 目录搜索
/// 搜索章节标题并返回章首字符位置；目录本身不触发整本正文排版。
class EbookTocPage extends StatefulWidget {
  /// 当前章节仅用于高亮，完整章节用于本地标题过滤。
  const EbookTocPage({
    super.key,
    required this.chapters,
    required this.currentChapter,
  });

  /// 只持有目录中的标题与长度，不为目录列表读取整本正文。
  final List<EbookChapterInfo> chapters;

  /// 当前章下标，便于辨认续读位置。
  final int currentChapter;

  /// 创建目录页状态；搜索框与过滤结果都活在下面那个 State 里。
  @override
  State<EbookTocPage> createState() => _EbookTocPageState();
}

/// 目录页的状态：只持有一个搜索框控制器，过滤在 build 里本地完成。
///
/// 目录只依赖标题与字符长度，不读正文，所以过滤可以即输即筛、
/// 不需要防抖，也不需要异步请求。
class _EbookTocPageState extends State<EbookTocPage> {
  // 目录搜索框的控制器，销毁时释放。
  final TextEditingController _query = TextEditingController();

  /// 释放搜索控制器；它由本 State 创建，必须自己释放。
  @override
  void dispose() {
    _query.dispose();
    super.dispose();
  }

  /// 目录页布局：搜索框 + 过滤后的章节列表。
  ///
  /// 过滤是**本地**字符串匹配，不触发整本正文排版——
  /// 目录只需要标题与长度，读正文会让打开目录变慢很多。
  @override
  Widget build(BuildContext context) {
    final String query = _query.text.trim().toLowerCase();
    // 过滤在本地完成：只比对章节标题，不碰正文。
    final List<int> indices = <int>[
      for (int index = 0; index < widget.chapters.length; index++)
        if (widget.chapters[index].title.toLowerCase().contains(query)) index,
    ];
    return Scaffold(
      appBar: AppBar(title: const Text('目录')),
      body: Column(
        children: <Widget>[
          // 搜索框：输入即筛，不按回车也不查库。
          Padding(
            padding: const EdgeInsets.all(12),
            child: TextField(
              controller: _query,
              // 每次输入都重建列表；目录项少，本地过滤成本可忽略。
              onChanged: (_) => setState(() {}),
              decoration: const InputDecoration(
                prefixIcon: Icon(Icons.search),
                hintText: '搜索章节标题',
                border: OutlineInputBorder(),
              ),
            ),
          ),
          Expanded(
            // 没有匹配就明说「没有匹配章节」，不显示一个空列表。
            child: indices.isEmpty
                ? const Center(child: Text('没有匹配章节'))
                : ListView.builder(
                    itemCount: indices.length,
                    itemBuilder: (BuildContext context, int item) {
                      final int index = indices[item];
                      return ListTile(
                        // 当前章高亮：用户能一眼看出自己停在哪里。
                        selected: index == widget.currentChapter,
                        // 左侧显示章节序号（从 1 开始，与书里一致）。
                        leading: Text('${index + 1}'),
                        title: Text(widget.chapters[index].title),
                        // 点击跳转到该章开头（offset 为 0）。
                        onTap: () => Navigator.pop(
                          context,
                          EbookLocation(chapterIndex: index, offset: 0),
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}
// #endregion

// #region 全文搜索
/// 显式提交后台全文搜索，最多展示 500 条，选中返回原文章内字符位置。
class EbookSearchPage extends StatefulWidget {
  /// 传入元数据与章节，只借章节标题展示，不在主 UI 每键扫描全文。
  const EbookSearchPage({
    super.key,
    required this.book,
    required this.chapters,
    this.onHitSelected,
  });

  /// 命中范围在返回位置前通知Reader，用背景标记而不改变EbookLocation协议。
  final ValueChanged<EbookSearchHit>? onHitSelected;

  /// 仓库检索使用的书籍快照。
  final BookMeta book;

  /// 标题列表用于命中摘要，不改变任何正文。
  final List<EbookChapterInfo> chapters;

  /// 创建全文搜索页状态；结果、错误与请求代次都活在下面那个 State 里。
  @override
  State<EbookSearchPage> createState() => _EbookSearchPageState();
}

/// 全文搜索页的状态：显式提交才搜索，最多展示 500 条命中。
///
/// 为什么不做「边输入边搜」：全文搜索要扫整本书，
/// 每敲一个字就扫一遍会明显卡顿。这里改成输入时只清结果，
/// 用户按搜索键或点放大镜才真正查询。
class _EbookSearchPageState extends State<EbookSearchPage> {
  // 搜索词输入框控制器。
  final TextEditingController _query = TextEditingController();
  // 最近一次成功的搜索结果。
  EbookSearchResult? _result;
  // 搜索失败原因。
  String? _error;
  // 是否正在搜索。
  bool _loading = false;
  // 请求代次：作废过期的搜索结果与错误。
  int _revision = 0;

  /// 释放搜索控制器；它由本 State 创建，必须自己释放。
  @override
  void dispose() {
    _query.dispose();
    super.dispose();
  }

  // 输入只作废旧结果，必须按键盘搜索或按钮才执行新全文查询。
  /// 输入变化：只作废旧结果，不自动发起新查询。
  ///
  /// 代次自增会让正在跑的搜索在返回时发现「已经不是最新请求」而丢弃结果，
  /// 避免用户改了关键词后，上一个关键词的结果又冒出来。
  void _changed(String value) {
    _revision++;
    setState(() {
      _result = null;
      _error = null;
      _loading = false;
    });
  }

  /// 执行全文搜索。
  ///
  /// 三个细节：
  /// - 搜索前收起键盘，让用户立刻看到结果区域；
  /// - `limit: 500` 是硬上限，结果过多时界面会明确提示「请缩小关键词范围」；
  /// - 每个 await 之后复核代次，过期结果一律丢弃。
  Future<void> _search() async {
    // 空关键词直接不搜，避免扫一遍全书却什么都不匹配。
    final String query = _query.text.trim();
    if (query.isEmpty) return;
    FocusScope.of(context).unfocus();
    // 换代并进入加载态。
    final int revision = ++_revision;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final EbookSearchResult result = await EbookRepository.search(
        widget.book,
        query,
        limit: 500,
      );
      // 期间用户又改了关键词或再次搜索：丢弃这次结果。
      if (!mounted || revision != _revision) return;
      setState(() => _result = result);
    } catch (error) {
      // 同样是过期错误就丢弃，不覆盖新结果。
      if (!mounted || revision != _revision) return;
      setState(() => _error = '搜索失败：$error');
    } finally {
      // 只有仍是最新请求才结束加载态，否则新请求的加载条会被旧请求关掉。
      if (mounted && revision == _revision) setState(() => _loading = false);
    }
  }

  /// 搜索页布局：搜索框 + 命中数摘要 + 结果列表（或空态/错误态）。
  @override
  Widget build(BuildContext context) {
    final EbookSearchResult? result = _result;
    return Scaffold(
      appBar: AppBar(title: const Text('全文搜索')),
      body: Column(
        children: <Widget>[
          // 搜索框：输入只暂存，按回车或点右侧按钮才真正搜索（全文扫描很重）。
          Padding(
            padding: const EdgeInsets.all(12),
            child: TextField(
              controller: _query,
              // 输入变化只更新可提交状态，不触发搜索。
              onChanged: _changed,
              onSubmitted: (_) => _search(),
              textInputAction: TextInputAction.search,
              decoration: InputDecoration(
                hintText: '输入关键词后提交搜索',
                border: const OutlineInputBorder(),
                // 搜索进行中禁用按钮，避免并发发起多个全文扫描。
                suffixIcon: IconButton(
                  tooltip: '搜索全文',
                  onPressed: _loading ? null : _search,
                  icon: const Icon(Icons.search),
                ),
              ),
            ),
          ),
          // 搜索进行中的细进度条。
          if (_loading) const LinearProgressIndicator(),
          // 命中摘要：被截断时明确说「仅显示前 N 条」，并建议缩小关键词。
          if (result != null)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Text(
                // 命中被截断时必须说清楚「只显示了前 N 条」，并给出下一步建议。
                result.truncated
                    ? '仅显示前 ${result.hits.length} 条命中（最多 500 条），请缩小关键词范围'
                    : '找到 ${result.hits.length} 条命中',
              ),
            ),
          Expanded(
            // 四种正文状态：出错（可重试）/ 尚未搜索 / 有结果。
            child: _error != null
                ? Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Text(_error!),
                        TextButton(onPressed: _search, child: const Text('重试')),
                      ],
                    ),
                  )
                : result == null
                ? const Center(child: Text('输入后点击搜索；不会逐键扫描全文'))
                : ListView.builder(
                    itemCount: result.hits.length,
                    itemBuilder: (BuildContext context, int index) {
                      final EbookSearchHit hit = result.hits[index];
                      // 命中章节标题：越界时退回「第 N 章」，不让详情操作崩。
                      final String title =
                          hit.chapterIndex >= 0 &&
                              hit.chapterIndex < widget.chapters.length
                          ? widget.chapters[hit.chapterIndex].title
                          : '第 ${hit.chapterIndex + 1} 章';
                      return ListTile(
                        title: Text(title),
                        // 片段：命中位置周围的一小段原文。
                        subtitle: Text(hit.snippet),
                        onTap: () {
                          // 先通知阅读页高亮命中范围，再返回精确位置。
                          widget.onHitSelected?.call(hit);
                          Navigator.pop(
                            context,
                            EbookLocation(
                              chapterIndex: hit.chapterIndex,
                              offset: hit.startOffset,
                            ),
                          );
                        },
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}
// #endregion

// #region 书签管理
/// 展示书签备注、创建时间与章节，编辑删除后重新读库，选中返回字符位置。
class EbookBookmarksPage extends StatefulWidget {
  /// 书签属于单本书；不共用其他书的列表或控制器。
  const EbookBookmarksPage({
    super.key,
    required this.bookId,
    required this.chapters,
  });

  /// 私有数据库中的书籍 id。
  final int bookId;

  /// 已解析章节用于显示名称。
  final List<EbookChapterInfo> chapters;

  /// 创建书签页状态；书签列表与加载状态都活在下面那个 State 里。
  @override
  State<EbookBookmarksPage> createState() => _EbookBookmarksPageState();
}

/// 书签管理页的状态：读取、改备注、删除，每次写完都重新读库。
///
/// 为什么写完一律重新读：书签的排序与章节名都由仓库决定，
/// 本地拼接会与真实数据产生偏差，重读一次最省心也最不容易错。
class _EbookBookmarksPageState extends State<EbookBookmarksPage> {
  // 当前书签列表快照。
  List<EbookBookmark> _bookmarks = <EbookBookmark>[];
  // 是否正在读取；首次加载且无数据时才显示整页转圈。
  bool _loading = true;
  // 读取失败原因。
  String? _error;
  // 读取代次：作废过期的读取结果。
  int _revision = 0;

  /// 首帧后立刻读取一次书签。
  @override
  void initState() {
    super.initState();
    unawaited(_reload());
  }

  /// 页面内提示；已销毁时静默丢弃。
  void _message(String text) {
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
    }
  }

  /// 重新读取本书的全部书签。
  ///
  /// 已经有数据时刷新失败不盖掉列表，只额外弹一次提示——
  /// 让用户还能看到旧书签，而不是面对一个空白错误页。
  Future<void> _reload() async {
    // 换代并进入加载态。
    final int revision = ++_revision;
    if (mounted) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final List<EbookBookmark> bookmarks = await EbookRepository.listBookmarks(
        widget.bookId,
      );
      // 期间又发起了新的读取：这次结果作废。
      if (!mounted || revision != _revision) return;
      setState(() => _bookmarks = bookmarks);
    } catch (error) {
      if (!mounted || revision != _revision) return;
      setState(() => _error = '书签读取失败：$error');
      // 已有书签时用提示条告知，保留列表可继续查看或删除。
      if (_bookmarks.isNotEmpty) _message(_error!);
    } finally {
      if (mounted && revision == _revision) setState(() => _loading = false);
    }
  }

  /// 修改书签备注。
  ///
  /// 备注允许为空（允许用户清空备注但保留书签本身），
  /// 所以这里传 `allowEmpty: true`。
  Future<void> _edit(EbookBookmark bookmark) async {
    final String? label = await showEbookTextDialog(
      context,
      title: '修改书签备注',
      initialValue: bookmark.label,
      label: '备注',
      allowEmpty: true,
    );
    // 用户取消编辑就不写库。
    if (!mounted || label == null) return;
    try {
      await EbookRepository.renameBookmark(bookmark.id, label);
    } catch (error) {
      _message('书签保存失败：$error');
      return;
    }
    _message('书签备注已保存');
    await _reload();
  }

  /// 删除一个书签。
  ///
  /// 这里不弹确认：书签是低代价内容，删错了重新加一个即可；
  /// 每删一条都弹窗反而拖慢清理多个书签的操作。
  Future<void> _delete(EbookBookmark bookmark) async {
    try {
      await EbookRepository.deleteBookmark(bookmark.id);
    } catch (error) {
      _message('书签删除失败：$error');
      return;
    }
    _message('书签已删除');
    await _reload();
  }

  // 不增加日期包依赖；展示本地创建时间即可辨认同章多个书签。
  /// 把创建时间格式化成「yyyy-MM-dd HH:mm」的本地时间。
  ///
  /// 不引入日期格式化依赖：一个五行的小函数就够了，
  /// 少一个依赖就少一份体积与升级负担。
  String _time(DateTime value) {
    final DateTime local = value.toLocal();
    String two(int value) => value.toString().padLeft(2, '0');
    return '${local.year}-${two(local.month)}-${two(local.day)} ${two(local.hour)}:${two(local.minute)}';
  }

  /// 书签页布局：加载中 / 空态 / 列表三种状态。
  ///
  /// 只有「首次加载且没有数据」才显示整页转圈；
  /// 已有数据时刷新不打断列表，避免删除一条书签就让整页闪一下。
  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('书签')),
    // 三种状态：首次加载且无数据（整页转圈）/ 没有书签（空态或缺省提示）/
    // 有书签（下拉可刷新）。
    body: _loading && _bookmarks.isEmpty
        ? const Center(child: CircularProgressIndicator())
        : _bookmarks.isEmpty
        ? Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                // 空态：有错误就显示错误，否则引导用户去正文里加书签。
                Text(_error ?? '暂无书签，在阅读器中添加当前页书签'),
                // 只有出错时才给「重试」，空态不给按钮。
                if (_error != null)
                  TextButton(onPressed: _reload, child: const Text('重试')),
              ],
            ),
          )
        : RefreshIndicator(
            onRefresh: _reload,
            child: ListView.builder(
              itemCount: _bookmarks.length,
              itemBuilder: (BuildContext context, int index) {
                final EbookBookmark bookmark = _bookmarks[index];
                // 章节标题按索引查；索引失效（书被换过）时退回「第 N 章」。
                final String chapter =
                    bookmark.chapterIndex >= 0 &&
                        bookmark.chapterIndex < widget.chapters.length
                    ? widget.chapters[bookmark.chapterIndex].title
                    : '第 ${bookmark.chapterIndex + 1} 章';
                return ListTile(
                  title: Text(
                    // 用户写了备注就用备注当标题，否则用章节名。
                    bookmark.label.isEmpty ? chapter : bookmark.label,
                  ),
                  subtitle: Text(
                    // 副标题：章节 · 字符偏移，第二行创建时间。
                    '$chapter · 字符 ${bookmark.offset}\n${_time(bookmark.createdAt)}',
                  ),
                  // 点击整条：返回该书签的位置，阅读页据此跳转。
                  onTap: () => Navigator.pop(
                    context,
                    EbookLocation(
                      chapterIndex: bookmark.chapterIndex,
                      offset: bookmark.offset,
                    ),
                  ),
                  // 行尾菜单：改备注 / 删除（删除带确认）。
                  trailing: PopupMenuButton<String>(
                    tooltip: '管理书签',
                    onSelected: (String value) => value == 'edit'
                        ? unawaited(_edit(bookmark))
                        : unawaited(_delete(bookmark)),
                    itemBuilder: (_) => const <PopupMenuEntry<String>>[
                      PopupMenuItem(value: 'edit', child: Text('修改备注')),
                      PopupMenuItem(value: 'delete', child: Text('删除书签')),
                    ],
                  ),
                );
              },
            ),
          ),
  );
}
// #endregion
