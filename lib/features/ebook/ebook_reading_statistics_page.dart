// ─────────────────────────────────────────────────────────────
// 职责：展示每日总计、按书的前台正文停留与独立历史统计清理入口。
// 对外入口：EbookReadingStatisticsPage，书架及阅读器都能进入。
// 取舍：只展示已落盘时长；旧时长、无片段的书标“未记录”，不推算字数、
//       阅读百分比或已读本数；删除书保留统计，清统计不影响任何书籍或进度。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import 'ebook_reading_domain.dart';
import 'ebook_reading_repository.dart';
import 'ebook_repository.dart';

/// 两个视图使用同一份只读已持久化快照，不在统计页后台继续计时。
class EbookReadingStatisticsPage extends StatefulWidget {
  /// 当前书身份可用于突出对应统计，仍保留全部历史和每日总计。
  const EbookReadingStatisticsPage({super.key, this.bookId});

  /// 可空源书身份只用于突出展示，不能限制历史统计查询。
  final int? bookId;

  /// 创建阅读统计页状态；各书的停留快照与清理状态都活在下面那个 State 里。
  @override
  State<EbookReadingStatisticsPage> createState() =>
      _EbookReadingStatisticsPageState();
}

// #region 只读快照与明确清理
/// 阅读统计页的状态：只读展示各书的停留时长，并允许彻底清理。
///
/// 只读是第一位的：除了「清理全部统计」这个明确动作，
/// 本页不会修改任何数据，也不影响阅读进度、书签或批注。
class _EbookReadingStatisticsPageState
    extends State<EbookReadingStatisticsPage> {
  List<EbookReadingBook> _books = <EbookReadingBook>[];
  bool _loading = true;
  bool _clearing = false;
  // 全局每日阅读目标（分钟），0 表示不设目标；随设置修改在下次读取时刷新。
  int _dailyGoalMinutes = 0;
  String? _error;

  /// 首帧后加载一次统计快照。
  @override
  void initState() {
    super.initState();
    _load();
  }

  /// 读取各书的停留统计；当前书只被移到列表最前，不筛掉历史。
  ///
  /// 口径不变很重要：本页是「全部历史」的统计，
  /// 为了突出当前书而过滤掉别的书会让合计对不上。
  Future<void> _load() async {
    if (!mounted) return; // 页面已销毁时不再发起状态更新
    // 进入加载态并清掉旧错误，重试时界面不残留上次失败文案。
    setState(() {
      _loading = true;
      _error = null;
    });
    try { // 读取失败时保留页面框架并展示错误与重试
      final List<EbookReadingBook> books =
          await EbookReadingRepository.listBooks();
      // 每日目标读全局 reader_settings 一列，不取决于当前正在看哪本书。
      final int goal = (await EbookRepository.getReaderSettings())
          .dailyGoalMinutes;
      if (!mounted) return;
      // 当前书仅改变展示顺序，不筛掉历史或改变每日合计的口径。
      if (widget.bookId != null) {
        final String current = 'book:${widget.bookId}';
        final int index = books.indexWhere((book) => book.key == current);
        if (index > 0) books.insert(0, books.removeAt(index)); // 只把当前书提到最前，不筛改历史
      }
      // 把新读取的书籍统计与全局每日目标一起发布到界面。
      setState(() {
        _books = books;
        _dailyGoalMinutes = goal;
      });
    } catch (error) { // 读取失败时记录原因，保留旧数据可继续查看
      if (mounted) setState(() => _error = '正文停留统计读取失败：$error'); // 仍挂载才更新错误提示
    } finally {
      if (mounted) setState(() => _loading = false); // 无论成功失败都结束加载态
    }
  }

  /// 清理全部正文停留统计（需确认）。
  ///
  /// 确认文案要写清三件事：会清掉什么、不会影响什么、清后能否恢复。
  /// 尤其要说明「不会删除书籍、不影响进度与批注」——
  /// 否则用户会因为担心丢书而不敢清理。
  Future<void> _clear() async {
    if (_loading || _clearing || _error != null) return;
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: const Text('清理全部正文停留统计？'),
        content: const Text(
          '将永久清除所有每日累计和按书历史，包括已移除书籍的统计。\n'
          '不会删除书籍，也不影响阅读进度、书签、批注、已读状态或朗读。\n'
          '清理后从新的前台正文停留重新记录；不能恢复已清统计。',
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('清理全部统计'),
          ),
        ],
      ),
    );
    // 取消、页面卸载或后来被遮挡均不写；不能接受迟到的确认清理别人的路由。
    if (!mounted ||
        confirmed != true ||
        ModalRoute.of(context)?.isCurrent != true) {
      return;
    }
    setState(() => _clearing = true);
    try {
      await EbookReadingRepository.clearAll();
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('全部正文停留统计已清理；书籍与进度未改变')));
      await _load();
    } catch (error) {
      // 清理失败只提示且不声称成功：页面已销毁时静默丢弃。
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('统计清理未完成：$error；未报告清理成功')));
      }
    } finally {
      if (mounted) setState(() => _clearing = false);
    }
  }
  // #endregion

  // #region 明确口径的每日与按书视图
  /// 生成今天本地自然日的阅读统计键，与计时片段归属的 yyyy-MM-dd 口径一致。
  String _todayKey(DateTime now) =>
      '${now.year.toString().padLeft(4, '0')}-'
      '${now.month.toString().padLeft(2, '0')}-'
      '${now.day.toString().padLeft(2, '0')}';

  /// 汇总今天全部书籍的前台正文停留时长（毫秒）。
  int _todayMilliseconds(List<EbookReadingDaily> days, DateTime now) {
    final String key = _todayKey(now);
    int total = 0;
    // 逐日累加今天的时长；其他日期不参与今日目标进度。
    for (final EbookReadingDaily day in days) {
      // 日期键等于今天才累计；负数或损坏值不计入。
      if (day.day == key && day.milliseconds > 0) total += day.milliseconds;
    }
    return total;
  }

  /// 今日阅读目标卡片：显示今日分钟数/目标分钟数、是否达标与进度条。
  Widget _goalCard(ThemeData theme, int todayMs) {
    final int goalMs = _dailyGoalMinutes * 60000;
    final double progress = goalMs <= 0 ? 0 : (todayMs / goalMs).clamp(0.0, 1.0);
    final bool reached = goalMs > 0 && todayMs >= goalMs;
    return Card(
      margin: const EdgeInsets.fromLTRB(12, 12, 12, 4),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Row(
              children: <Widget>[
                Expanded(
                  child: Text('今日阅读目标', style: theme.textTheme.titleMedium),
                ),
                // 达标时给出绿色提示，不夸大为连续达标或其它未统计结论。
                if (reached)
                  Text(
                    '已达标',
                    style: TextStyle(
                      color: Colors.green.shade700,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              '今日 ${formatReadingStay(todayMs)} / 目标 $_dailyGoalMinutes 分钟',
            ),
            const SizedBox(height: 8),
            ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: LinearProgressIndicator(value: progress, minHeight: 8),
            ),
            const SizedBox(height: 6),
            Text(
              '目标在阅读器的「本书阅读设置」里调整，属于全局每日目标；进度按本机自然日的前台正文停留时长计算，仅含已落盘片段。',
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 统计页布局：口径说明与「按日/按书」两个页签，按日页顶部显示今日阅读目标进度。
  @override
  Widget build(BuildContext context) {
    final List<EbookReadingDaily> days = aggregateReadingDays(_books);
    final DateTime now = DateTime.now();
    final int todayMs = _todayMilliseconds(days, now);
    final ThemeData theme = Theme.of(context);
    return DefaultTabController(
      length: 2,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('前台正文停留统计'),
          actions: <Widget>[
            IconButton(
              tooltip: '刷新已保存统计',
              onPressed: _loading || _clearing ? null : _load,
              icon: const Icon(Icons.refresh),
            ),
            IconButton(
              tooltip: '清理全部统计（不影响书籍和进度）',
              onPressed: _loading || _clearing || _error != null
                  ? null
                  : _clear,
              icon: const Icon(Icons.delete_outline),
            ),
          ],
          bottom: const TabBar(
            tabs: <Widget>[
              Tab(text: '每日总计'),
              Tab(text: '按书统计'),
            ],
          ),
        ),
        body: SafeArea(
          child: Column(
            children: <Widget>[
              // 口径说明可独立滚动，横屏或大字号时不把统计列表挤出屏幕。
              const Flexible(
                child: SingleChildScrollView(
                  child: Padding(
                    padding: EdgeInsets.all(12),
                    child: Text(
                      '仅记录本书正文在前台可见的停留，不计弹窗、离页或后台。'
                      '前台同时朗读或无操作仍计停留；不独立累计或额外叠加朗读时间，后台朗读不计。'
                      '不代表真实阅读量、理解程度或读完。\n'
                      '按设备当地自然日拆分，从升级后开始；此前时长未记录，不倒推。'
                      '这里只展示已保存片段，异常退出或杀进程可能丢失最后未落盘片段。',
                    ),
                  ),
                ),
              ),
              // 清理进行中的进度条：清理是较重的写操作，要给可见反馈。
              if (_clearing) const LinearProgressIndicator(),
              Expanded(
                flex: 3,
                // 三种正文状态：加载中 / 读取失败（可重试）/ 两个页签。
                child: _loading
                    ? const Center(child: CircularProgressIndicator())
                    : _error != null
                    ? Center(
                        child: Padding(
                          padding: const EdgeInsets.all(24),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: <Widget>[
                              Text(_error!),
                              TextButton(
                                onPressed: _load,
                                child: const Text('重试读取'),
                              ),
                            ],
                          ),
                        ),
                      )
                    : TabBarView(
                        children: <Widget>[
                          // 「按日」页：今日目标卡 + 所有书的每日时长汇总。
                          ListView(
                                  children: <Widget>[
                                    // 设置过每日目标才显示进度卡；不设目标时不占空间。
                                    if (_dailyGoalMinutes > 0)
                                      _goalCard(theme, todayMs),
                                    // 完全没有片段时明确写「未记录」，不伪造 0 分钟。
                                    if (days.isEmpty)
                                      const ListTile(
                                        title: Text('前台正文停留时长：未记录'),
                                      ),
                                    if (days.isNotEmpty) ...<Widget>[ // 有记录时展示累计与逐日列表
                                    ListTile(
                                      title: const Text('已记录累计'),
                                      trailing: Text(
                                        // 全部日期的合计，口径与下面每行一致。
                                        formatReadingStay(
                                          sumReadingMilliseconds(days),
                                        ),
                                      ),
                                    ),
                                    // 每一天一行：日期 + 当日停留时长。
                                    for (final EbookReadingDaily day in days)
                                      ListTile(
                                        title: Text(day.day),
                                        trailing: Text(
                                          formatReadingStay(day.milliseconds),
                                        ),
                                      ),
                                    ],
                                  ],
                                ),
                          _books.isEmpty
                              ? const Center(child: Text('暂无书籍或已保留的历史统计'))
                              : ListView(
                                  children: <Widget>[
                                    // 每本书一个可展开卡片：当前书默认展开。
                                    // 已移除的历史书也列在这里，标出「已移除」，不丢历史。
                                    for (final EbookReadingBook book in _books)
                                      ExpansionTile(
                                        key: ValueKey<String>(book.key),
                                        initiallyExpanded:
                                            book.key == 'book:${widget.bookId}',
                                        title: Text(book.title),
                                        subtitle: Text(
                                          // 未记录与已移除都要说清，不把「没有片段」当成零。
                                          '${book.removed ? '已移除书籍 · ' : ''}'
                                          '${book.days.isEmpty ? '时长未记录' : formatReadingStay(book.totalMilliseconds)}',
                                        ),
                                        children: <Widget>[
                                          // 有片段：逐日列出；没有：说明「未记录」。
                                          if (book.days.isEmpty)
                                            const ListTile(
                                              title: Text('暂无已记录的前台正文停留片段'),
                                            ),
                                          for (final EbookReadingDaily day
                                              in book.days) // 逐日展示该书停留时长
                                            ListTile(
                                              title: Text(day.day),
                                              // 单日时长，统一走 formatReadingStay 格式化。
                                              trailing: Text(
                                                formatReadingStay(
                                                  day.milliseconds,
                                                ),
                                              ),
                                            ),
                                        ],
                                      ),
                                  ],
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
  // #endregion
}
