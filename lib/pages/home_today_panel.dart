// ─────────────────────────────────────────────────────────────
// 文件：lib/pages/home_today_panel.dart
// 职责：首页今日面板：按需读取今日待签、最近倒计时、今日支出与续读，只展示摘要并负责导航。
// 对外入口：HomeTodayPanel。
// 取舍：首页本身仍只做导航；面板在挂载后才异步读取各模块公开仓库，不复制任何业务数据；
//       读取失败只在本卡片提示并可重试，不影响下方工具入口使用。倒计时随计时控制器变化刷新，
//       其余数据在回到前台或用户点刷新时重读。
// ─────────────────────────────────────────────────────────────

import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';

import '../features/timer/timer_prefs.dart';

import '../features/checkin/checkin_page.dart';
import '../features/checkin/checkin_repository.dart';
import '../features/ebook/ebook_reader_page.dart';
import '../features/ebook/ebook_repository.dart';
import '../features/ebook/ebook_page.dart';
import '../features/ledger/ledger_domain.dart';
import '../features/ledger/ledger_page.dart';
import '../features/ledger/ledger_repository.dart';
import '../features/timer/timer_client.dart';
import '../features/timer/timer_page.dart';
import '../features/table/table_domain.dart';
import '../features/table/table_page.dart';
import '../features/table/table_repository.dart';
import '../features/table/table_schedule_page.dart';
import '../features/table/table_today_domain.dart';
import 'home_today_domain.dart';

// #region 首页今日面板
/// 首页今日面板：显示四条当日摘要，点击分别进入所属工具。
class HomeTodayPanel extends StatefulWidget {
  /// 构造：面板不带业务参数，摘要与加载状态由本组件自己持有。
  const HomeTodayPanel({super.key});

  /// 创建面板状态，在首帧后读取各模块摘要。
  @override
  State<HomeTodayPanel> createState() => _HomeTodayPanelState();
}

/// 今日面板的状态：四条摘要、加载/失败标记与每秒刷新计时器。
class _HomeTodayPanelState extends State<HomeTodayPanel>
    with WidgetsBindingObserver {
  TodayCheckinSummary? _checkins;
  TodayCountdownInfo? _countdown;
  int? _todayExpenseCents;
  int? _lastBookId;
  String? _lastBookTitle;
  // 今天各课程表上的课程分组；为空表示今天没有课或尚未加载出数据。
  List<({TableDoc doc, List<TodayScheduleEntry> entries})> _todayCourses =
      const <({TableDoc doc, List<TodayScheduleEntry> entries})>[];
  bool _loading = true;
  String? _error;
  Timer? _ticker;
  bool _reloading = false;
  int _generation = 0;
  Set<String> _hidden = <String>{};
  List<String> _custom = <String>[];

  /// 首帧前挂上生命周期监听、订阅计时变化并读取摘要。
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    TimerClient.instance.addListener(_onTimerChanged);
    unawaited(_loadTodayPrefs());
    unawaited(_load());
    // 面板只在首页可见时每秒刷新倒计时数字，不写业务数据。
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      // 有运行中的倒计时才需要逐秒重绘，避免无意义的每秒重建首页。
      if (mounted && _countdown != null) setState(() {});
    });
  }

  /// 读取首页摘要显示开关和当天自定义事项，设置失败时沿用默认展示。
  Future<void> _loadTodayPrefs() async {
    try {
      final String? hiddenRaw = await TimerPrefsRepository.read(
        'home_today_hidden',
      );
      final String? customRaw = await TimerPrefsRepository.read(
        'home_today_${ledgerDateKey(DateTime.now())}',
      );
      if (!mounted) return;
      setState(() {
        _hidden = hiddenRaw == null
            ? <String>{}
            : (jsonDecode(hiddenRaw) as List<dynamic>).cast<String>().toSet();
        _custom = customRaw == null
            ? <String>[]
            : (jsonDecode(customRaw) as List<dynamic>).cast<String>();
      });
    } catch (_) {
      // 设置损坏时不隐藏原有摘要，避免用户误以为业务数据丢失。
    }
  }

  /// 以勾选列表隐藏或恢复五项摘要，未选择的项目仍保留原入口。
  Future<void> _editTodayItems() async {
    final Set<String> all = <String>{'今日待签', '今日课程', '最近倒计时', '今日支出', '续读'};
    final Set<String>? result = await showDialog<Set<String>>(
      context: context,
      builder: (BuildContext context) {
        final Set<String> selected = all.difference(_hidden);
        return StatefulBuilder(
          builder: (BuildContext context, StateSetter update) => AlertDialog(
            title: const Text('今日显示项目'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              children: all
                  .map(
                    (String title) => CheckboxListTile(
                      title: Text(title),
                      value: selected.contains(title),
                      onChanged: (bool? value) => update(() {
                        if (value == true) {
                          selected.add(title);
                        } else {
                          selected.remove(title);
                        }
                      }),
                    ),
                  )
                  .toList(),
            ),
            actions: <Widget>[
              TextButton(
                onPressed: () => Navigator.pop(context, selected),
                child: const Text('保存'),
              ),
            ],
          ),
        );
      },
    );
    if (result == null) return;
    final Set<String> hidden = all.difference(result);
    await TimerPrefsRepository.write(
      'home_today_hidden',
      jsonEncode(hidden.toList()),
    );
    if (mounted) setState(() => _hidden = hidden);
  }

  /// 新增当天自定义文字事项；日期键隔离内容，跨日自动显示新一天的清单。
  Future<void> _addCustomItem() async {
    final TextEditingController controller = TextEditingController();
    final String? value = await showDialog<String>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: const Text('新增今日事项'),
        content: TextField(
          controller: controller,
          autofocus: true,
          maxLength: 100,
          decoration: const InputDecoration(hintText: '输入事项'),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, controller.text.trim()),
            child: const Text('添加'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (value == null || value.isEmpty) return;
    final List<String> next = <String>[..._custom, value];
    await TimerPrefsRepository.write(
      'home_today_${ledgerDateKey(DateTime.now())}',
      jsonEncode(next),
    );
    if (mounted) setState(() => _custom = next);
  }

  /// 面板卸载时摘掉监听与计时器，释放资源。
  @override
  void dispose() {
    _generation++;
    WidgetsBinding.instance.removeObserver(this);
    TimerClient.instance.removeListener(_onTimerChanged);
    _ticker?.cancel();
    super.dispose();
  }

  /// 应用回到前台时重新读取摘要，避免隔夜后仍显示昨天的数据。
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 只有恢复前台且不在加载中时才重读，避免打断正在进行的请求。
    if (state == AppLifecycleState.resumed && !_reloading) {
      unawaited(_load());
    }
  }

  /// 计时控制器快照变化时重算最近倒计时，只刷新显示不额外读库。
  void _onTimerChanged() {
    // 组件已销毁时不再更新状态。
    if (!mounted) return;
    setState(() {
      _countdown = nearestRunningCountdown(
        TimerClient.instance.state,
        DateTime.now(),
      );
    });
  }

  /// 读取今日待签、今日支出、续读与倒计时摘要；任何一项失败都在卡片内提示。
  Future<void> _load() async {
    // 已有读取在途时忽略重复触发，避免点刷新多次并发查询。
    if (_reloading) return;
    _reloading = true;
    final int generation = ++_generation;
    if (mounted) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final DateTime now = DateTime.now();
      final String todayKey = ledgerDateKey(now);
      // 四路只读查询并行：待签、今日流水、最近阅读书籍与课程表列表。
      final List<Object?> results = await Future.wait<Object?>(
        <Future<Object?>>[
          CheckinRepository.loadEntries(),
          LedgerRepository.loadWindow(from: todayKey, to: todayKey),
          EbookRepository.findLastReadBookId(),
          TableRepository.list(),
        ],
      );
      // 等待期间可能已有更新的刷新或面板已卸载，旧结果直接丢弃。
      if (!mounted || generation != _generation) return;
      final List<CheckinEntry> entries = results[0]! as List<CheckinEntry>;
      final LedgerSnapshot ledger = results[1]! as LedgerSnapshot;
      final int? bookId = results[2] as int?;
      final List<TableDoc> tableDocs = results[3] as List<TableDoc>;
      String? bookTitle;
      // 有最近阅读的书籍主键时才读取书名，书籍已删除则视为没有续读。
      if (bookId != null) {
        final meta = await EbookRepository.getById(bookId);
        // 读取期间可能已换代或离页，必须重新核对后再使用结果。
        if (!mounted || generation != _generation) return;
        // 书籍仍存在时记录书名用于展示，否则清空续读入口。
        if (meta != null) bookTitle = meta.title;
      }
      final TodayCheckinSummary checkins = summarizeTodayCheckins(entries, now);
      final int expense = summarizeTodayExpense(
        ledger.entries.where((EntryRecord e) => !e.excludeStats),
        now,
      );
      final List<({TableDoc doc, List<TodayScheduleEntry> entries})> courses =
          todayScheduleGroups(tableDocs, now);
      setState(() {
        _checkins = checkins;
        _todayExpenseCents = expense;
        _lastBookId = bookTitle == null ? null : bookId;
        _lastBookTitle = bookTitle;
        _countdown = nearestRunningCountdown(TimerClient.instance.state, now);
        _todayCourses = courses;
        _loading = false;
        _error = null;
      });
    } catch (error) {
      // 任一来源读取失败时保留上次摘要并显示错误，用户可点刷新重试。
      if (!mounted || generation != _generation) return;
      setState(() {
        _loading = false;
        _error = '今日摘要读取失败：$error';
      });
    } finally {
      // 无论成功失败都释放防重入标记，允许用户再次刷新。
      if (generation == _generation) _reloading = false;
    }
  }

  /// 打开目标工具页并等其返回后刷新摘要，保证首页反映刚做的操作。
  Future<void> _open(Widget Function() builder) async {
    await Navigator.of(context)
        .push<void>(MaterialPageRoute<void>(builder: (_) => builder()));
    // 返回首页后刷新一次；页面已卸载则不再请求。
    if (mounted) unawaited(_load());
  }

  /// 构建单条摘要行：图标、标题、数值与点击动作。
  Widget _summaryTile({
    required IconData icon,
    required String title,
    required String value,
    required VoidCallback onTap,
  }) => ListTile(
    dense: true,
    contentPadding: const EdgeInsets.symmetric(horizontal: 16),
    leading: Icon(icon, size: 22),
    title: Text(title),
    subtitle: Text(value, maxLines: 2, overflow: TextOverflow.ellipsis),
    trailing: const Icon(Icons.chevron_right, size: 20),
    onTap: onTap,
  );

  /// 面板布局：标题 + 刷新 + 四条摘要 + 错误重试。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final TodayCheckinSummary? checkins = _checkins;
    final int? todayExpenseCents = _todayExpenseCents;
    final TodayCountdownInfo? countdown = _countdown;
    final String checkinText = checkins == null
        ? '正在读取…'
        : checkins.pendingCount == 0
        ? '今天没有待签项目'
        : '今天还有 ${checkins.pendingCount} 项待签：${checkins.names.join('、')}${checkins.pendingCount > checkins.names.length ? ' 等' : ''}';
    final String countdownText = countdown == null
        ? '没有运行中的倒计时'
        : '${countdown.title} · 剩余 ${formatTodayCountdown(countdown.remaining)}';
    final String expenseText = todayExpenseCents == null
        ? '正在读取…'
        : '今日支出 ¥${centsToDisplay(todayExpenseCents)}';
    final String bookText = _lastBookId == null
        ? '还没有阅读记录'
        : '继续阅读《${_lastBookTitle ?? '未命名'}》';
    // 今日课程摘要：最多列出前 4 节，超出用「等」收尾；多张课程表只展示第一张有课的。
    final String coursesText;
    if (_todayCourses.isEmpty) {
      coursesText = _loading ? '正在读取…' : '今天没有课';
    } else {
      final List<TodayScheduleEntry> first = _todayCourses.first.entries;
      coursesText =
          '${first.take(4).map((TodayScheduleEntry e) => '${e.periodLabel} ${e.name}${e.location.isEmpty ? '' : '（${e.location}）'}').join('；')}'
          '${first.length > 4 ? ' 等 ${first.length} 节' : ''}'
          '${_todayCourses.length > 1 ? ' · 另有 ${_todayCourses.length - 1} 张课程表有课' : ''}';
    }
    return Card(
      margin: const EdgeInsets.only(bottom: 16),
      child: Column(
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 4, 0),
            child: Row(
              children: <Widget>[
                Expanded(child: Text('今日', style: theme.textTheme.titleMedium)),
                IconButton(
                  tooltip: '刷新今日摘要',
                  onPressed: _loading ? null : _load,
                  icon: const Icon(Icons.refresh, size: 20),
                ),
                IconButton(
                  tooltip: '管理显示项目',
                  onPressed: _editTodayItems,
                  icon: const Icon(Icons.tune),
                ),
                IconButton(
                  tooltip: '新增今日事项',
                  onPressed: _addCustomItem,
                  icon: const Icon(Icons.add),
                ),
              ],
            ),
          ),
          // 读取中显示细进度条，不阻塞下方其余首页内容。
          if (_loading) const LinearProgressIndicator(minHeight: 2),
          // 读取失败时给出可重试的说明，保留已成功显示的上次摘要。
          if (_error != null)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      _error!,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.error,
                      ),
                    ),
                  ),
                  TextButton(
                    onPressed: _reloading ? null : _load,
                    child: const Text('重试'),
                  ),
                ],
              ),
            ),
          if (!_hidden.contains('今日待签'))
            _summaryTile(
              icon: Icons.check_circle_outline,
              title: '今日待签',
              value: checkinText,
              onTap: () => _open(() => const CheckinPage()),
            ),
          if (!_hidden.contains('今日课程')) const Divider(height: 1),
          // 今日课程来自所有课程表的当前教学周；点击打开第一张有课表的对应课程表页。
          if (!_hidden.contains('今日课程'))
            _summaryTile(
              icon: Icons.calendar_today_outlined,
              title: '今日课程',
              value: coursesText,
              onTap: _todayCourses.isEmpty
                  ? () => _open(() => const TablePage())
                  : () => _open(
                      () => TableSchedulePage(doc: _todayCourses.first.doc),
                    ),
            ),
          if (!_hidden.contains('最近倒计时')) const Divider(height: 1),
          if (!_hidden.contains('最近倒计时'))
            _summaryTile(
              icon: Icons.hourglass_bottom_outlined,
              title: '最近倒计时',
              value: countdownText,
              onTap: () => _open(
                () => const TimerPage(initialTab: TimeToolTab.countdown),
              ),
            ),
          if (!_hidden.contains('今日支出')) const Divider(height: 1),
          if (!_hidden.contains('今日支出'))
            _summaryTile(
              icon: Icons.payments_outlined,
              title: '今日支出',
              value: expenseText,
              onTap: () => _open(() => const LedgerPage()),
            ),
          if (!_hidden.contains('续读')) const Divider(height: 1),
          if (!_hidden.contains('续读'))
            _summaryTile(
              icon: Icons.menu_book_outlined,
              title: '续读',
              value: bookText,
              onTap: _lastBookId == null
                  ? () => _open(() => const EbookPage())
                  : () => _open(() => ReaderPage(bookId: _lastBookId!)),
            ),
          for (final String item in _custom)
            ListTile(
              title: Text(item),
              trailing: IconButton(
                tooltip: '移除事项',
                icon: const Icon(Icons.close),
                onPressed: () async {
                  final List<String> next = List<String>.of(_custom)
                    ..remove(item);
                  await TimerPrefsRepository.write(
                    'home_today_${ledgerDateKey(DateTime.now())}',
                    jsonEncode(next),
                  );
                  if (mounted) setState(() => _custom = next);
                },
              ),
            ),
        ],
      ),
    );
  }
}
// #endregion
