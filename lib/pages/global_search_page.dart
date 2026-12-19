// 职责：首页统一搜索、分来源分页与按真实身份直达；入口GlobalSearchPage。
// 取舍：未提交不查业务库，各来源独立失败/重试，旧查询代次不能覆盖新词或离页后结果。
import 'dart:async';

import 'package:flutter/material.dart';

import '../toolbox/app_search_domain.dart';
import 'global_search_sources.dart';
import '../features/notes/notes_repository.dart';
import '../features/notes/note_editor_page.dart';
import '../features/ebook/ebook_repository.dart';
import '../features/ebook/ebook_reader_page.dart';
import '../features/calc/calc_saved_repository.dart';
import '../features/calc/calc_saved_page.dart';
import '../features/table/table_repository.dart';
import '../features/table/table_domain.dart';
import '../features/table/table_editor_page.dart';
import '../features/table/table_schedule_page.dart';
import '../features/browser/browser_repository.dart';
import '../features/browser/browser_page.dart';
import '../features/browser/browser_reader_store.dart';
import '../features/browser/browser_reader_mode_page.dart';
import '../features/ledger/ledger_page.dart';
import '../features/ledger/ledger_repository.dart';
import '../features/ledger/ledger_domain.dart';
import '../features/checkin/checkin_page.dart';
import '../features/checkin/checkin_repository.dart';
import '../features/checkin/day_memories_page.dart';
import '../features/checkin/day_memory_repository.dart';
import '../features/timer/timer_page.dart';
import '../features/timer/alarm_repository.dart';
import '../features/timer/timer_preset_repository.dart';

/// 结果不是持久化副本，页面关闭立即释放摘要与搜索文字。
class GlobalSearchPage extends StatefulWidget {
  /// 只由明确点击入口创建，不影响首页原来的业务首帧边界。
  const GlobalSearchPage({super.key});

  /// 所有来源都归同一提交代次，但分页和错误状态各自独立。
  @override
  State<GlobalSearchPage> createState() => _GlobalSearchPageState();
}

/// 来源内部保留自己的游标；笔记扫描位置不等于已显示命中条数。
class _SourceState {
  /// 构造空状态不会触发来源查询。
  _SourceState();
  List<AppSearchHit> hits = [];
  int next = 0;
  bool loading = false, more = false;
  String? error, notice;
}

class _GlobalSearchPageState extends State<GlobalSearchPage> {
  final _query = TextEditingController();
  final _selected = AppSearchSource.values.toSet();
  final Map<AppSearchSource, _SourceState> _results = {};
  String _submitted = '';
  int _revision = 0;
  bool _opening = false;

  /// 显式提交才访问业务，各来源完成即分别发布，不等待最慢来源再展示其他结果。
  void _search() {
    // 已经打开目标页时不再提交新查询，避免返回后结果突然换词。
    if (_opening) return;
    final query = _query.text.trim();
    // 关键词或范围未明确时只给输入提示，绝不将空查询解释成读取全部资料。
    if (query.isEmpty || query.length > 200 || _selected.isEmpty) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('请输入1～200字符，并选择至少一个搜索范围')));
      return;
    }
    // 整批切换提交词与空状态，旧结果不能冒充这次查询。
    setState(() {
      _revision++;
      _submitted = query;
      _results.clear();
      // 每个勾选来源建立独立空状态，旧来源结果不混进本次提交。
      for (final source in _selected) {
        _results[source] = _SourceState();
      }
    });
    // 并发来源各自捕获异常，只读请求互不依赖，不将一个失败扩散到全部结果。
    for (final source in _selected) {
      unawaited(_load(source));
    }
  }

  /// 单来源分页使用冻结词和原游标，新提交/退出后丢弃迟到结果。
  Future<void> _load(AppSearchSource source, {bool append = false}) async {
    final state = _results[source];
    // 同来源正在读取或导航时不重复分页，避免结果重复或错位。
    if (state == null || state.loading || _opening) return;
    final revision = _revision,
        query = _submitted,
        offset = append ? state.next : 0;
    // 发布来源加载态与清错同批完成，旧数据不冒充已经刷新。
    setState(() {
      state.loading = true;
      state.error = null;
      // 重查该来源先清旧批次；追加则保留已成功读取部分。
      if (!append) {
        state.hits = [];
        state.notice = null;
      }
    });
    // 来源查询独立捕获异常，单个模块失败不清掉其他模块结果。
    try {
      final batch = await GlobalSearchSources.search(source, query, offset);
      // 过期代次或已退出搜索页的结果全部丢弃，不覆盖新关键词。
      if (!mounted || revision != _revision) return;
      // 只对同一代次去重追加，来源变动造成分页重叠不显示同身份多次。
      setState(() {
        final existing = append
            ? state.hits.map((hit) => hit.id).toSet()
            : <String>{};
        state.hits = [
          // 只有追加才保留原批次，重查不能拼接旧条件结果。
          if (append) ...state.hits,
          // 逐条只交换摘要和稳定身份，不把模块正文对象长期挂在壳层。
          for (final hit in batch.hits)
            // 同身份只展示一次，来源排序变化造成的分页重叠不重复条目。
            if (existing.add(hit.id)) hit,
        ];
        state.next = batch.next;
        state.more = batch.more;
        state.notice = [
          // 追加时保留先前部分读取失败说明，不能把后页成功说成全范围完整。
          if (append && state.notice != null) state.notice!,
          // 新批次有异常说明才追加提示，正常来源不显示无意义空错误。
          if (batch.notice != null) batch.notice!,
        ].join('\n');
      });
    } catch (_) {
      // 来源错误保留其已读结果并明确重试，不按“没有匹配”隐藏读取异常。
      if (mounted && revision == _revision)
        // 仅该来源进入失败态，已读摘要仍可核对并允许明确重查。
        setState(() => state.error = '此来源检索未完成，请单独重试；其他来源结果可继续查看');
    } finally {
      // 旧任务不得解除新查询的加载标记。
      if (mounted && revision == _revision)
        // 只结束当前代次的加载状态，旧任务不能提前启用新查询按钮。
        setState(() => state.loading = false);
    }
  }

  /// 打开前按稳定身份复核，删除/软删来源不以同名条目替代。
  Future<void> _open(AppSearchHit hit) async {
    // 打开条目导航互斥，避免连点建立两个编辑器或阅读器。
    if (_opening) return;
    // 从重新核对身份到路由返回持续冻结打开入口，避免源对象状态错配。
    setState(() => _opening = true);
    // 重查身份和原模块导航统一捕获异常，失效条目明确提示而不打开替代对象。
    try {
      Widget? page;
      switch (hit.source) {
        // 原编辑器继续负责草稿恢复及保存，搜索摘要绝不当正文回写。
        case AppSearchSource.notes:
          final note = await NotesRepository.getById(int.parse(hit.id));
          // 笔记删除或移入回收站后拒绝原搜索点击，不将摘要恢复成新正文。
          if (note == null) throw StateError('笔记已删除或移入回收站');
          page = NoteEditorPage(
            noteId: note.id,
            initialSearchKeyword: _submitted,
          );
        // 书名结果按原阅读位置打开，不主动跳到搜索词的某处正文。
        case AppSearchSource.books:
          final book = await EbookRepository.getById(int.parse(hit.id));
          // 原书身份已不存在时停止导航，不跳同名书籍。
          if (book == null) throw StateError('书籍已不存在');
          page = ReaderPage(bookId: book.id);
        // 手动批注跳转沿用原暂停听书和位置租约协议。
        case AppSearchSource.annotations:
          final items = await EbookRepository.selectedAnnotations([
            int.parse(hit.id),
          ]);
          final annotation = items.single.annotation;
          // 批注必须仍归原书，不能把变化的关联位置当作原命中。
          if (annotation.bookId != hit.ownerId) throw StateError('批注所属书籍已变化');
          page = ReaderPage(
            bookId: annotation.bookId,
            initialAnnotationId: annotation.id,
          );
        // 计算单以独立身份展示，复算必须再选操作，不自动改旧结果。
        case AppSearchSource.calculations:
          final saved = await CalcSavedRepository.get(int.parse(hit.id));
          // 收藏被删后保持明确失效反馈，不从历史公式补造旧单。
          if (saved == null) throw StateError('计算单已不存在');
          page = CalcSavedPage(initialId: saved.id);
        // 表格真实存档重读后再进入原编辑页，恢复草稿仍由其原入口处理。
        case AppSearchSource.tables:
          final document = await TableRepository.get(int.parse(hit.id));
          // 原表被删不新建同名表，避免搜索点击产生业务写入。
          if (document == null) throw StateError('表格已不存在');
          page = document.kind == TableKind.schedule
              ? TableSchedulePage(doc: document)
              : TableEditorPage(doc: document);
        // 收藏按最新保存网址导航，用户点开才创建WebView并请求网页。
        case AppSearchSource.bookmarks:
          final bookmark = await BrowserRepository.bookmarkById(
            int.parse(hit.id),
          );
          // 收藏已移除时不按缓存网址继续导航，遵从最新用户保存状态。
          if (bookmark == null) throw StateError('收藏已不存在');
          page = BrowserPage(initialUrl: bookmark.url);
        // 离线正文按需重读，保持纯文本阅读和原位置保存，不转为联网网页。
        case AppSearchSource.offline:
          final article = await BrowserReaderStore.summary(hit.id);
          // 离线副本消失就报失效，绝不偷偷重新联网抓取原文章。
          if (article == null) throw StateError('离线文章已删除');
          final paragraphs = await BrowserReaderStore.read(hit.id);
          // 完整正文读取结束且页面仍在才打开纯文本阅读，离页不抢导航。
          if (mounted)
            await showBrowserReaderMode(
              context,
              title: article.title,
              url: article.url,
              paragraphs: paragraphs,
            );
        // 记账流水按主键重读，定位到它所属月份；已删除则明确失效。
        case AppSearchSource.ledgerEntries:
          final entry = await LedgerRepository.getEntry(int.parse(hit.id));
          // 原流水已不存在时停止导航，不打开不相关的月份。
          if (entry == null) throw StateError('流水已不存在');
          page = LedgerPage(initialMonth: monthKeyOfDate(entry.date));
        // 打卡项目按主键在最新列表中核对，打开记忆页并定位到该项目。
        case AppSearchSource.checkinItems:
          final items = await CheckinRepository.listItems();
          final matches = items.where((item) => item.id == int.parse(hit.id)).toList();
          // 项目已删除时明确提示，不按同名项目替代。
          if (matches.isEmpty) throw StateError('打卡项目已不存在');
          page = CheckinPage(initialItemId: matches.first.id);
        // 纪念日按主键在最新列表中核对，打开纪念日页并定位到该事件。
        case AppSearchSource.anniversaries:
          final memories = await DayMemoryRepository.list();
          final matches = memories
              .where((item) => item.id == int.parse(hit.id))
              .toList();
          // 纪念日已删除时明确失效，不留在空列表页让用户以为搜索错了。
          if (matches.isEmpty) throw StateError('纪念日已不存在');
          page = DayMemoriesPage(focusId: matches.first.id);
        // 闹钟与倒计时只进入对应时间段，不自动触发或开始计时。
        case AppSearchSource.alarms:
          final snapshot = await AlarmRepository.snapshot();
          final found = snapshot.alarms.where((alarm) => alarm.id == int.parse(hit.id)).toList();
          // 闹钟已删除时拒绝进入，避免用户以为搜到的仍可用。
          if (found.isEmpty) throw StateError('闹钟已不存在');
          page = const TimerPage(initialTab: TimeToolTab.alarm);
        // 倒计时预设按主键重查，存在才打开倒计时页且不自动开始。
        case AppSearchSource.countdowns:
          final presets = await TimerPresetRepository.list();
          final found = presets.where((preset) => preset.id == int.parse(hit.id)).toList();
          // 预设已删除时明确失效，不悄悄打开别的预设。
          if (found.isEmpty) throw StateError('倒计时预设已不存在');
          page = const TimerPage(initialTab: TimeToolTab.countdown);
      }
      // 等待仓库期间可能离页，仍挂载才打开原模块目标。
      if (mounted && page != null)
        await Navigator.of(context)
            .push<Object?>(MaterialPageRoute(builder: (_) => page!));
    } catch (error) {
      // 已失效结果明确反馈，让用户重试该来源而不是静默打开另一个对象。
      if (mounted)
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('条目未打开：$error')));
    } finally {
      // 返回只解导航锁，原检索结果保留供继续查找，刷新来源由用户明确操作。
      if (mounted) setState(() => _opening = false);
    }
  }

  /// 作废所有在途结果，不在搜索退出后写壳层缓存或日志。
  @override
  void dispose() {
    _revision++;
    _query.dispose();
    super.dispose();
  }

  /// 分来源Sliver懒构建长期积累的命中结果，错误/更多按钮保持在所属来源内。
  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_opening,
    child: Scaffold(
      appBar: AppBar(title: const Text('统一搜索')),
      body: CustomScrollView(
        slivers: [
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Text(
                    '选择范围后提交搜索。笔记查已保存标题/正文；其他范围见下方说明。只在本机查询，不搜索回收站、整本书正文或表格单元格。',
                  ),
                  TextField(
                    controller: _query,
                    enabled: !_opening,
                    maxLength: 200,
                    onSubmitted: (_) => _search(),
                    decoration: const InputDecoration(labelText: '关键词'),
                  ),
                  Wrap(
                    spacing: 6,
                    children: [
                      // 逐项明确下次搜索范围，当前结果的来源和已提交词保持原样标示。
                      for (final source in AppSearchSource.values)
                        FilterChip(
                          label: Text(source.label),
                          selected: _selected.contains(source),
                          onSelected: _opening
                              ? null
                              : (selected) => // 勾选只修改下一次提交范围，不立即访问任何业务库。
                                setState(() {
                                  // 范围勾选仅改变下一次提交，现有结果仍标明原提交关键词和来源。
                                  if (selected) {
                                    _selected.add(source);
                                  } else // 取消范围只是本页选择，不清理来源库或删除旧资料。
                                  {
                                    _selected.remove(source);
                                  }
                                }),
                        ),
                    ],
                  ),
                  FilledButton.icon(
                    onPressed: _opening ? null : _search,
                    icon: const Icon(Icons.search),
                    label: const Text('搜索所选范围'),
                  ),
                  // 已有提交时明确标出该词，输入框新文字不冒充当前结果来源。
                  if (_submitted.isNotEmpty)
                    Text('当前结果来自已提交关键词：“$_submitted”；各来源独立读取，期间资料变化可刷新来源。'),
                  // 目标页打开期间显示等待，防止用户误认为点击未响应而再次打开。
                  if (_opening) const LinearProgressIndicator(),
                ],
              ),
            ),
          ),
          // 每来源自己的标题、错误、懒列表与分页，不能将首批显示数说成总命中数。
          for (final entry in _results.entries) ...[
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '${entry.key.label} · 已显示${entry.value.hits.length}条',
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    // 每来源单独显示等待，不让其他已经返回的结果被最慢查询遮住。
                    if (entry.value.loading) const LinearProgressIndicator(),
                    // 读取失败只显示在所属来源，不解释成整个统一搜索没有资料。
                    if (entry.value.error != null) Text(entry.value.error!),
                    // 部分内容不可读取时持续说明，不能将已显示数量宣称为完整命中。
                    if (entry.value.notice?.isNotEmpty == true)
                      Text(entry.value.notice!),
                    // 当前来源成功结束且无可确认匹配才显示空态，未完成或失败另行说明。
                    if (!entry.value.loading &&
                        entry.value.error == null &&
                        entry.value.hits.isEmpty)
                      const Text('当前范围暂无可确认的匹配'),
                    TextButton(
                      onPressed: entry.value.loading || _opening
                          ? null
                          : () => _load(entry.key),
                      child: const Text('重查此来源'),
                    ),
                  ],
                ),
              ),
            ),
            SliverList.builder(
              itemCount: entry.value.hits.length,
              itemBuilder: (context, index) {
                final hit = entry.value.hits[index];
                return ListTile(
                  title: Text(hit.title),
                  subtitle: Text(
                    hit.excerpt,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                  ),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: _opening ? null : () => _open(hit),
                );
              },
            ),
            SliverToBoxAdapter(
              child: entry.value.more
                  ? TextButton(
                      onPressed:
                          entry.value.loading ||
                              _opening ||
                              entry.value.error != null
                          ? null
                          : () => _load(entry.key, append: true),
                      child: Text('继续加载${entry.key.label}'),
                    )
                  : const Divider(),
            ),
          ],
        ],
      ),
    ),
  );
}
