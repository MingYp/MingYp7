// ─────────────────────────────────────────────────────────────
// 职责：四种颜色批注的安全编辑、列表跳转及当前书全部高亮/批注 Markdown 导出。
// 对外入口：EbookAnnotationsPage、showEbookAnnotationEditor。
// 取舍：选择范围由Reader提供，不搜索quote猜位置；导出冻结只读快照后走 SAF，
//       确认、保存期间防重入和离页，取消/失败不修改业务数据、进度或朗读会话。
// ─────────────────────────────────────────────────────────────

import 'dart:async';

import 'package:flutter/material.dart';

import 'ebook_annotations_export_domain.dart';
import 'ebook_annotations_export_service.dart';
import 'ebook_domain.dart';
import 'ebook_features.dart';
import 'ebook_repository.dart';
import 'ebook_quote_image.dart';
import 'ebook_deleted_annotations_page.dart';

/// 编辑备注与颜色草稿，由调用方负责持久化，取消不保存。
Future<(EbookHighlightColor, String)?> showEbookAnnotationEditor(
  BuildContext context, {
  required String quote,
  String note = '',
  EbookHighlightColor color = EbookHighlightColor.yellow,
}) => showDialog<(EbookHighlightColor, String)>(
  context: context,
  builder: (_) => _AnnotationEditor(quote: quote, note: note, color: color),
);

// #region 独立State持有编辑控制器
class _AnnotationEditor extends StatefulWidget {
  const _AnnotationEditor({
    required this.quote,
    required this.note,
    required this.color,
  });
  final String quote;

  /// 原备注；编辑时作为输入初值，新建时为空。
  final String note;

  /// 原高亮颜色；编辑时作为选中态，新建时是默认色。
  final EbookHighlightColor color;

  /// 创建批注编辑弹窗状态；备注输入与颜色选择都活在下面那个 State 里。
  @override
  State<_AnnotationEditor> createState() => _AnnotationEditorState();
}

/// 批注编辑弹窗的状态：一句被引用的原文 + 颜色选择 + 备注输入。
///
/// 备注允许留空：只做高亮也是一种有效的批注，
/// 强制填字反而会让用户为了高亮而写废话。
class _AnnotationEditorState extends State<_AnnotationEditor> {
  // 备注输入控制器与当前选中颜色，都由调用方的初值初始化。
  late final TextEditingController _note = TextEditingController(
    text: widget.note,
  );
  late EbookHighlightColor _color = widget.color;

  /// 释放备注控制器；它由本 State 创建，必须自己释放。
  @override
  void dispose() {
    _note.dispose();
    super.dispose();
  }

  /// 弹窗布局：被引用原文 + 颜色选择片 + 备注输入 + 取消/保存。
  ///
  /// 引文最多显示 5 行并省略：它只是给用户确认「改的是哪一句」，
  /// 完整原文仍在正文里，没必要在弹窗里铺满。
  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('批注'),
    content: SizedBox(
      width: double.maxFinite,
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            // 被引用的原文片段：最多 5 行，超出省略（完整内容在正文里）。
            Text(widget.quote, maxLines: 5, overflow: TextOverflow.ellipsis),
            const SizedBox(height: 12),
            // 颜色选择：每色一个可选片，底色直接用该色，选完立即生效。
            Wrap(
              spacing: 8,
              children: <Widget>[
                for (final EbookHighlightColor color
                    in EbookHighlightColor.values)
                  ChoiceChip(
                    label: Text(color.label),
                    selected: color == _color,
                    backgroundColor: Color(color.argb),
                    onSelected: (_) => setState(() => _color = color),
                  ),
              ],
            ),
            const SizedBox(height: 12),
            // 备注输入：可留空（纯高亮也是一种有效批注），2~6 行自适应。
            TextField(
              controller: _note,
              minLines: 2,
              maxLines: 6,
              decoration: const InputDecoration(labelText: '备注（可留空）'),
            ),
          ],
        ),
      ),
    ),
    actions: <Widget>[
      // 取消：不回传任何值，调用方据此知道没改。
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      // 保存：把（颜色, 备注）作为结果返回；备注去掉首尾空白。
      FilledButton(
        onPressed: () => Navigator.pop(context, (_color, _note.text.trim())),
        child: const Text('保存'),
      ),
    ],
  );
}
// #endregion

// #region 批注列表与位置返回
/// 单本书批注列表，选中返回保存的整章UTF16起点。
class EbookAnnotationsPage extends StatefulWidget {
  /// chapters仅展示标题，所有编辑经仓库提交。
  const EbookAnnotationsPage({
    super.key,
    required this.bookId,
    required this.chapters,
  });

  /// 当前私有书籍身份。
  final int bookId;

  /// 当前canonical章节，不修改引用内容。
  final List<EbookChapterInfo> chapters;

  /// 创建批注列表页状态；列表快照与三个操作锁都活在下面那个 State 里。
  @override
  State<EbookAnnotationsPage> createState() => _EbookAnnotationsPageState();
}

/// 批注列表页的状态：读取、编辑、删除与导出。
///
/// 三个锁各管一件事：
/// - `_busy`：编辑/删除互斥，避免重复提交；
/// - `_exporting`：导出期间禁止刷新，免得导出范围在写文件途中变化；
/// - `_revision`：读取代次，迟到的旧列表不会覆盖新结果。
class _EbookAnnotationsPageState extends State<EbookAnnotationsPage> {
  // 当前批注快照与读取状态。
  List<EbookAnnotation> _items = <EbookAnnotation>[];
  String? _error;
  bool _loading = true;
  bool _busy = false;
  // 导出锁单独标识，允许既有编辑提交后刷新，但禁止 SAF 期间刷新/离页扩大操作范围。
  bool _exporting = false;
  // 读取代次，用于丢弃过期结果。
  int _revision = 0;

  /// 首帧后读取一次批注列表。
  @override
  void initState() {
    super.initState();
    unawaited(_reload());
  }

  /// 页面内提示；已销毁时静默丢弃。
  void _message(String value) {
    if (mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(value)));
    }
  }

  /// 重新读取本书的全部批注。
  ///
  /// 导出期间直接跳过：SAF 保存面板还开着时刷新列表，
  /// 会让用户看到的列表与正在写入的文件内容对不上。
  /// 已有数据时刷新失败只额外提示，保留旧列表可继续查看。
  Future<void> _reload() async {
    // 页面已销毁或正在导出，都不刷新。
    if (!mounted || _exporting) return;
    final int revision = ++_revision;
    if (mounted) {
      // 重新读取前进入加载态并清掉旧错误，页面已销毁则跳过。
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final List<EbookAnnotation> items = await EbookRepository.listAnnotations(
        widget.bookId,
      );
      // 代次不符说明已有更新的读取，这批结果作废。
      if (mounted && revision == _revision) setState(() => _items = items);
    } catch (error) {
      if (!mounted || revision != _revision) return;
      setState(() => _error = '批注读取失败：$error');
      if (_items.isNotEmpty) _message(_error!);
    } finally {
      if (mounted && revision == _revision) setState(() => _loading = false);
    }
  }

  /// 编辑一条批注的颜色与备注。
  ///
  /// 弹窗打开期间不加锁（用户可能在长时间输入），
  /// 但拿到结果后要复核 `_busy`：期间可能已经发起了另一个操作。
  Future<void> _edit(EbookAnnotation item) async {
    // 已有操作在进行时不重复打开编辑。
    if (_busy) return;
    final (EbookHighlightColor, String)? draft =
        await showEbookAnnotationEditor(
          context,
          quote: item.quote,
          note: item.note,
          color: item.color,
        );
    // 用户取消、或等待期间已有别的操作：放弃这次编辑。
    if (!mounted || draft == null || _busy) return;
    setState(() => _busy = true);
    try {
      try {
        await EbookRepository.updateAnnotation(
          item.id,
          color: draft.$1,
          note: draft.$2,
        );
      } catch (error) {
        // 保存失败就停在这里：不提示成功、不刷新列表。
        _message('批注保存失败：$error');
        return;
      }
      _message('批注已保存');
      await _reload();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 删除后提供即时撤销，持久最近删除入口继续保留原备注、颜色与位置。
  Future<void> _delete(EbookAnnotation item) async {
    // 已有操作在进行时不并发删除。
    if (_busy) return;
    // 新删除替换旧提示，避免旧撤销动作误用于后来再次删除的同一身份。
    ScaffoldMessenger.of(context).hideCurrentSnackBar();
    // 软删除提交期间冻结其他写操作，防止删除与恢复交错覆盖同一身份。
    setState(() => _busy = true);
    // 删除和刷新分阶段反馈，已写删除标记不能因刷新失败而误报未提交。
    try {
      // 仓库只写删除标记，任何未提交异常都保留原可见记录。
      try {
        await EbookRepository.deleteAnnotation(item.id);
      } catch (error) {
        // 删除失败保留列表原样，并明确提示。
        _message('批注删除失败：$error');
        return;
      }
      await _reload();
      // 刷新结束先释放删除锁，再展示撤销，避免用户立即点击却被旧锁吞掉。
      if (mounted) setState(() => _busy = false);
      // 即时撤销与持久恢复共用同一事务入口，不另外复制批注行。
      if (mounted)
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: const Text('批注已移到最近删除'),
            action: SnackBarAction(
              label: '撤销',
              onPressed: () => unawaited(_undoDelete(item.id)),
            ),
          ),
        );
    } finally {
      // 失败也释放写锁；已删除批注仍可从最近删除跨重开恢复。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 只撤销指定批注的删除标记，不改变原文、进度或原批注时间。
  Future<void> _undoDelete(int id) async {
    // 导出与其他编辑期间不插入第二笔写入，持久入口仍可稍后恢复。
    if (_busy || _exporting) return;
    // 撤销独占一次恢复提交，重复点击不会创建第二条批注。
    setState(() => _busy = true);
    // 恢复成功后重读活跃列表，失败保留最近删除中的原副本供再次处理。
    try {
      await EbookRepository.restoreAnnotation(id, bookId: widget.bookId);
      _message('批注已恢复，原备注、颜色和位置保留');
      await _reload();
    } catch (_) {
      // 恢复未提交保留删除副本，用户可通过持久入口刷新重试。
      _message('撤销未完成，请到最近删除中重试');
    } finally {
      // 页面已关闭时不触碰State，仓库仍按原书身份完成操作。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 持久恢复页不依赖短暂提示条，关闭应用后仍可找回误删批注。
  Future<void> _openDeleted() async {
    // 导出或提交中不切换管理范围，防止恢复结果与旧导出快照混用。
    if (_busy || _exporting) return;
    ScaffoldMessenger.of(context).hideCurrentSnackBar();
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => EbookDeletedAnnotationsPage(bookId: widget.bookId),
      ),
    );
    // 返回后重读活跃批注，恢复后的原位置跳转立即沿用原列表逻辑。
    if (mounted) await _reload();
  }

  // 从确认开始互斥；导出重新读取当前书全部条目，绝不用残留旧列表冒充完整结果。
  Future<void> _exportMarkdown() async {
    // 前置：不在忙、不在读、没有错误、且当前有可导出的条目。
    if (_busy || _loading || _error != null || _items.isEmpty) return;
    setState(() {
      _busy = true;
      // 导出锁单独置位：导出期间禁止刷新，免得导出一半范围变了。
      _exporting = true;
    });
    try {
      // 确认弹窗要把三件事说清：导出什么、不导出什么、不会改什么。
      final bool? confirmed = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('导出当前书全部高亮与批注？'),
          content: const Text(
            '生成 Markdown 明文文件，包含全部摘录、备注（含无备注的纯高亮）和章节。'
            '\n不含全书、图片、书签或阅读进度，不是完整备份；保存位置由你选择。'
            '\n导出不修改原书、批注、阅读进度或朗读状态。',
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('选择保存位置'),
            ),
          ],
        ),
      );
      if (!mounted || confirmed != true) return;
      // 重新读取当前书的完整快照：不用界面上可能已过期的 _items。
      final EbookAnnotationsExportSnapshot snapshot =
          await EbookRepository.annotationsExportSnapshot(widget.bookId);
      if (!mounted) return;
      // 重新读出来是空的：不写一个空文件，直接告知并结束。
      if (snapshot.annotations.isEmpty) {
        _message('当前书已无高亮或批注，未写出文件');
        return;
      }
      // 章节标题取只读副本，保存过程不会碰界面持有的列表。
      final List<String> titles = List<String>.unmodifiable(
        widget.chapters.map((chapter) => chapter.title),
      );
      // 交给系统保存器；返回 null 表示用户在系统面板里取消了。
      final Uri? saved = await EbookAnnotationsExportService.saveMarkdown(
        snapshot: snapshot,
        chapterTitles: titles,
      );
      if (!mounted) return;
      // 两种结局分别提示：取消（什么都没发生）与成功（写了几条）。
      _message(
        saved == null
            ? '已取消导出，原书、批注及进度未修改'
            : '已导出 ${snapshot.annotations.length} 条高亮与批注 Markdown；原书未修改',
      );
    } catch (error) {
      // 失败提示要坦白两件事：数据没变；但保存位置可能留下半截文件，不算成功。
      _message(
        '批注导出失败，原书、批注和进度未修改：$error'
        '\n系统保存位置可能留下不完整文件，请自行检查；未计为导出成功。',
      );
    } finally {
      // 无论成败都要放掉两把锁，否则页面会一直卡在「导出中」。
      if (mounted) {
        setState(() {
          _busy = false;
          _exporting = false;
        });
      }
    }
  }

  /// 摘录图读取同书最新快照，导出期间与编辑删除互斥，不修改阅读位置。
  Future<void> _exportQuote(EbookAnnotation item) async {
    // 读取错误或已有操作时不打开第二个保存流程。
    if (_busy || _loading || _error != null) return;
    // 锁覆盖准备、预览与SAF，导出中禁止批注列表变更。
    setState(() {
      _busy = true;
      _exporting = true;
    });
    // 新摘录图片导出独立路由，失败不影响原书或既有批注。
    try {
      await showEbookQuoteImage(
        context,
        bookId: widget.bookId,
        annotationId: item.id,
        chapterTitles: widget.chapters
            .map((chapter) => chapter.title)
            .toList(growable: false),
      );
    } catch (error) {
      // 路由异常只报告导出未开始，不能误报批注保存失败。
      // 路由准备失败不触碰原书，图片生成错误留在独立预览页。
      _message('摘录图入口未打开：$error');
    } finally {
      // 取消、保存和失败都解除列表锁，不自动跳转正文或恢复朗读。
      if (mounted)
        // 导出结束统一解除列表互斥，不自动跳转或恢复朗读。
        setState(() {
          _busy = false;
          _exporting = false;
        });
    }
  }

  /// 由章节下标取章节标题；越界时退化成「第 N 章」而不是报错。
  ///
  /// 索引可能因为书籍被替换而失效，这时给一个可读的兜底名，
  /// 比显示「未知」或直接崩掉更有用。
  String _chapter(int index) => index >= 0 && index < widget.chapters.length
      ? widget.chapters[index].title
      : '第 ${index + 1} 章';

  /// 批注页布局：列表 + 导出入口；导出进行中禁止返回。
  ///
  /// 拦住返回是为了不让 SAF 保存面板还开着时页面先关掉，
  /// 那样用户会既不知道导出成没成，也找不到继续的入口。
  @override
  Widget build(BuildContext context) => PopScope<EbookLocation>(
    // 导出期间禁止返回：SAF 面板还开着时页面先关掉，用户就看不到结果了。
    canPop: !_exporting,
    onPopInvokedWithResult: (didPop, result) {
      // 被拦住时给一句解释，而不是让返回键看起来没反应。
      if (!didPop && _exporting) _message('正在处理导出，请先完成或取消保存');
    },
    child: Scaffold(
      appBar: AppBar(
        title: const Text('高亮与批注'),
        actions: <Widget>[
          IconButton(
            tooltip: '最近删除 / 恢复批注',
            onPressed: _busy || _loading || _exporting ? null : _openDeleted,
            icon: const Icon(Icons.restore_from_trash_outlined),
          ),
          // 导出入口：忙/读/错/空 时禁用；导出中显示小转圈。
          IconButton(
            tooltip: '导出当前书全部高亮与批注 Markdown',
            onPressed: _busy || _loading || _error != null || _items.isEmpty
                ? null
                : _exportMarkdown,
            icon: _exporting
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.file_download_outlined),
          ),
        ],
      ),
      // 正文三态：首次加载中 / 没有批注（或出错可重试）/ 正常列表。
      body: _loading && _items.isEmpty
          ? const Center(child: CircularProgressIndicator())
          : _items.isEmpty
          ? Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Text(_error ?? '长按正文选字，使用颜色高亮或添加批注'),
                  // 首次批注读取失败允许原地重试，不能伪装成未创建过批注。
                  if (_error != null)
                    TextButton(onPressed: _reload, child: const Text('重试')),
                ],
              ),
            )
          : RefreshIndicator(
              onRefresh: _reload,
              // 每条批注一张卡片：颜色圆点 + 引用原文 + 章节/日期/备注。
              child: ListView.builder(
                itemCount: _items.length,
                itemBuilder: (BuildContext context, int index) {
                  final EbookAnnotation item = _items[index];
                  final DateTime time = item.updatedAt.toLocal();
                  return Card(
                    child: ListTile(
                      // 左侧圆点用批注自己的颜色，与正文高亮一致。
                      leading: CircleAvatar(
                        backgroundColor: Color(item.color.argb),
                        child: const Icon(Icons.format_quote),
                      ),
                      title: Text(
                        // 引用原文最多 3 行，超出省略（点开可回正文看全）。
                        item.quote,
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: Text(
                        // 副标题：章节 · 日期，第二行是备注或「仅高亮」。
                        '${_chapter(item.chapterIndex)} · ${time.year}-${time.month}-${time.day}\n${item.note.isEmpty ? '仅高亮' : item.note}',
                      ),
                      // 点击整条：返回该批注在正文里的位置，由阅读页跳过去。
                      onTap: _busy
                          ? null
                          : () => Navigator.pop(
                              context,
                              EbookLocation(
                                chapterIndex: item.chapterIndex,
                                offset: item.startOffset,
                              ),
                            ),
                      trailing: PopupMenuButton<String>(
                        tooltip: '管理批注',
                        enabled: !_busy,
                        // 删除提供即时撤销与持久恢复，保留原引文和个人备注。
                        onSelected: (String value) {
                          // 每种动作显式匹配，新增导出不能误落入原来的删除分支。
                          switch (value) {
                            // 编辑仍由原表单校验并提交备注与颜色。
                            case 'edit':
                              unawaited(_edit(item));
                            // 摘录图只读当前书批注，不触发编辑保存。
                            case 'image':
                              unawaited(_exportQuote(item));
                            // 仅明确选择删除才执行原删除规则。
                            case 'delete':
                              unawaited(_delete(item));
                          }
                        },
                        itemBuilder: (_) => const <PopupMenuEntry<String>>[
                          PopupMenuItem(value: 'edit', child: Text('修改颜色/备注')),
                          PopupMenuItem(
                            value: 'image',
                            child: ListTile(
                              contentPadding: EdgeInsets.zero,
                              leading: Icon(Icons.image_outlined),
                              title: Text('导出带书名摘录图'),
                            ),
                          ),
                          PopupMenuItem(value: 'delete', child: Text('删除批注')),
                        ],
                      ),
                    ),
                  );
                },
              ),
            ),
    ),
  );
}
// #endregion
