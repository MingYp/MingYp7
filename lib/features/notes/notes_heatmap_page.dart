// ─────────────────────────────────────────────────────────────
// 文件：lib/features/notes/notes_heatmap_page.dart
// 职责：写作热力图页：读取已保存笔记，展示近 26 周每日写作字数与汇总。
// 对外入口：NotesHeatmapPage。
// 取舍：只读快照，不修改笔记、不写统计表；格子按字数为 5 档着色，点击格子查看当天详情。
//       统计口径与局限在页面底部明确说明，不把「最后保存日期」说成真实每日历史。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import 'notes_domain.dart';
import 'notes_heatmap_domain.dart';
import 'notes_repository.dart';

// #region 页面
/// 写作热力图页。
class NotesHeatmapPage extends StatefulWidget {
  /// 构造：页面无外部参数，统计快照由本页按需读取。
  const NotesHeatmapPage({super.key});

  /// 创建热力图状态，打开后异步读取全部活跃笔记。
  @override
  State<NotesHeatmapPage> createState() => _NotesHeatmapPageState();
}

/// 热力图页的状态：统计数据、加载标记与当前选中的日期。
class _NotesHeatmapPageState extends State<NotesHeatmapPage> {
  NotesHeatmapData? _data;
  NotesWritingDay? _selected;
  bool _loading = true;

  // 热力图固定展示 26 周（182 天），与统计函数的默认天数一致。
  static const int _weeks = 26;
  static const int _days = _weeks * 7;

  /// 页面创建后读取全部已保存笔记并计算统计。
  @override
  void initState() {
    super.initState();
    _load();
  }

  /// 读取完整笔记快照并计算写作统计；读取失败时结束加载并提示。
  Future<void> _load() async {
    // 读取失败时结束加载并提示用户，不把失败显示成 0 字。
    try {
      final NotesSnapshot snapshot = await NotesRepository.loadSnapshot();
      // 读取期间页面可能已关闭，此时不再更新 State。
      if (!mounted) return;
      final NotesHeatmapData data = notesHeatmap(
        notes: snapshot.notes,
        today: DateTime.now(),
        days: _days,
      );
      // 读取成功后写入统计数据并结束加载提示。
      setState(() {
        _data = data;
        _loading = false;
      });
    } catch (_) {
      // 读取失败时结束加载并提示用户，不把失败显示成 0 字。
      if (!mounted) return;
      // 结束加载提示，用户可稍后重新进入页面重试。
      setState(() => _loading = false);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('写作统计读取失败，请稍后重试')),
      );
    }
  }

  /// 按当天字数返回热力格颜色：0 字为底色，字数越多主色越深。
  Color _cellColor(ThemeData theme, int characters) {
    // 没有写作的日子用中性底色，与「有写作但字少」区分。
    if (characters <= 0) return theme.colorScheme.surfaceContainerHighest;
    final Color base = theme.colorScheme.primary;
    // 按字数分为四档由浅到深，阈值只用于视觉区分，不代表统计口径。
    if (characters < 50) return base.withValues(alpha: 0.25);
    // 50～199 字使用第二档透明度，比低字数更容易区分。
    if (characters < 200) return base.withValues(alpha: 0.45);
    // 200～499 字使用第三档透明度，接近最深色。
    if (characters < 500) return base.withValues(alpha: 0.7);
    return base;
  }

  /// 构建图例中的一个小色块与说明文字。
  Widget _legendItem(BuildContext context, Color color, String label) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Container(
          width: 12,
          height: 12,
          decoration: BoxDecoration(
            color: color,
            borderRadius: BorderRadius.circular(3),
          ),
        ),
        const SizedBox(width: 4),
        Text(label, style: Theme.of(context).textTheme.bodySmall),
      ],
    );
  }

  /// 页面布局：汇总卡片 + 26 周热力图网格 + 选中日详情 + 口径说明。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final NotesHeatmapData? data = _data;
    return Scaffold(
      appBar: AppBar(title: const Text('写作热力图')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: <Widget>[
          // 读取本机笔记期间显示细进度条，不阻塞页面框架展示。
          if (_loading) const LinearProgressIndicator(),
          // 读取成功后才显示统计内容；失败时只保留进度结束与提示。
          if (data != null) ...<Widget>[
            Card(
              margin: const EdgeInsets.only(bottom: 12),
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text('近 26 周写作汇总', style: theme.textTheme.titleMedium),
                    const SizedBox(height: 8),
                    Text(
                      '累计 ${data.totalCharacters} 字 · 有写作记录 ${data.activeDays} 天 · 单日最多 ${data.maxCharacters} 字',
                    ),
                    const SizedBox(height: 4),
                    Text(
                      _selected == null
                          ? '点击下方任意格子查看当天详情。'
                          : '${notesHeatmapDateKey(_selected!.date)} · ${_selected!.characters} 字 · ${_selected!.notes} 篇笔记更新',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            Card(
              margin: const EdgeInsets.only(bottom: 12),
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    Text('每日写作字数', style: theme.textTheme.titleMedium),
                    const SizedBox(height: 12),
                    SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: _buildGrid(context, data),
                    ),
                    const SizedBox(height: 12),
                    Wrap(
                      spacing: 12,
                      runSpacing: 6,
                      children: <Widget>[
                        // 图例按字数分档说明颜色含义，0 字为中性底色。
                        _legendItem(context, _cellColor(theme, 0), '0 字'),
                        _legendItem(context, _cellColor(theme, 10), '1～49'),
                        _legendItem(context, _cellColor(theme, 100), '50～199'),
                        _legendItem(context, _cellColor(theme, 300), '200～499'),
                        _legendItem(context, _cellColor(theme, 500), '500+'),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ],
          Text(
            '统计口径：按每篇活跃笔记的最后保存日期归属到当天，字数为正文非空白 Unicode 码点数（含 Markdown 标记）；'
            '同一天多次修改只统计最终版本，回收站笔记不计入，因此这是近似统计而不是历史每日写作流水。',
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }

  /// 构建 26 周 × 7 天的热力网格：列为周，行为周一至周日，未来日期留空。
  Widget _buildGrid(BuildContext context, NotesHeatmapData data) {
    final ThemeData theme = Theme.of(context);
    final DateTime today = DateTime.now();
    final DateTime end = DateTime.utc(today.year, today.month, today.day);
    // 网格从 25 周前的周一开始，与本周周一对齐，最后一列是本周。
    final DateTime gridStart = end.subtract(
      Duration(days: end.weekday - 1 + (_weeks - 1) * 7),
    );
    final Map<String, NotesWritingDay> byDate = <String, NotesWritingDay>{
      // 以日期为键建立查找表，网格逐格按日期取当天统计。
      for (final NotesWritingDay day in data.days)
        notesHeatmapDateKey(day.date): day,
    };
    final List<Widget> columns = <Widget>[];
    // 每周一列，列内七格分别对应周一到周日。
    for (int week = 0; week < _weeks; week++) {
      final List<Widget> cells = <Widget>[];
      // 列内按星期排七格；超过今天的格子保持透明占位。
      for (int weekday = 0; weekday < 7; weekday++) {
        final DateTime date = gridStart.add(Duration(days: week * 7 + weekday));
        // 未来日期不展示，避免把尚未发生的日子当成 0 字。
        if (date.isAfter(end)) {
          cells.add(const SizedBox(width: 17, height: 17));
          continue;
        }
        final String key = notesHeatmapDateKey(date);
        final NotesWritingDay day =
            byDate[key] ?? NotesWritingDay(date: date, notes: 0, characters: 0);
        cells.add(
          Tooltip(
            message: '$key · ${day.characters} 字 · ${day.notes} 篇',
            child: InkWell(
              // 点击格子后把当天统计设为选中项并刷新详情文字。
              onTap: () => setState(() => _selected = day),
              borderRadius: BorderRadius.circular(3),
              child: Container(
                width: 17,
                height: 17,
                margin: const EdgeInsets.all(1.5),
                decoration: BoxDecoration(
                  color: _cellColor(theme, day.characters),
                  borderRadius: BorderRadius.circular(3),
                ),
              ),
            ),
          ),
        );
      }
      columns.add(Column(children: cells));
    }
    return Row(crossAxisAlignment: CrossAxisAlignment.start, children: columns);
  }
}
// #endregion
