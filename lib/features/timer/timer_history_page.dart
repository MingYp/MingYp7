// 职责：计时历史、自然周/月实际运行汇总；对外入口TimerHistoryPage。
// 取舍：只读已落盘片段，暂停不计入，取消与完成分开，不从旧预设或通知送达倒推时长。
import 'dart:async';

import 'package:flutter/material.dart';

import 'timer_history_repository.dart';
import 'timer_history_domain.dart';
import 'timer_history_widgets.dart';

/// 自然周从周一开始，跨日片段由仓库按实际日期拆分。
class TimerHistoryPage extends StatefulWidget {
  /// 历史只读数据库，不为查看报表启动后台计时引擎。
  const TimerHistoryPage({super.key});

  /// 范围切换通过代次丢弃旧结果，避免周月数据相互覆盖。
  @override
  State<TimerHistoryPage> createState() => _TimerHistoryPageState();
}

class _TimerHistoryPageState extends State<TimerHistoryPage> {
  DateTime _date = DateTime.now();
  bool _month = false, _loading = false;
  int _revision = 0;
  List<Map<String, Object?>> _sessions = const [], _totals = const [];
  List<Map<String, Object?>> _days = const [];
  List<String> _categories = const [];
  String? _category, _filterKind, _filterStatus;
  final _search = TextEditingController();
  bool _editing = false;
  String? _error;

  /// 挂载后才读取历史，计时普通入口的首帧不等待统计。
  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  /// 离页立即作废查询，控制器不跨报表页保留私人标题搜索。
  @override
  void dispose() {
    _revision++;
    _search.dispose();
    super.dispose();
  }

  /// 日期范围统一返回左闭右开端点，避免月底时分秒截断。
  (DateTime, DateTime) get _range {
    // 月报按自然月，历史日期不受当前设备当天限制。
    if (_month)
      return (
        DateTime(_date.year, _date.month),
        DateTime(_date.year, _date.month + 1),
      );
    final start = DateTime(
      _date.year,
      _date.month,
      _date.day - _date.weekday + 1,
    );
    return (start, DateTime(start.year, start.month, start.day + 7));
  }

  /// 只展示成功读取的完整范围，数据库异常保留明确重试提示。
  Future<void> _load() async {
    final revision = ++_revision;
    final (from, to) = _range;
    // 范围读取开始先清错并显示进度，旧范围结果不会冒充当前周月。
    setState(() {
      _loading = true;
      _error = null;
    });
    // 范围查询异常与结果发布统一处理，不能显示成零时长。
    try {
      final result = await TimerHistoryRepository.report(
        from,
        to,
        category: _category,
        kind: _filterKind,
        status: _filterStatus,
        query: _search.text,
      );
      // 范围已切换或离页后丢弃旧结果，不让统计和标题不一致。
      if (mounted && revision == _revision)
        // 当前范围的明细和总计整批发布，标题与数字必须来自同一次查询。
        setState(() {
          _sessions = result.sessions;
          _totals = result.totals;
          _days = result.days;
          _categories = result.categories;
        });
    } catch (_) {
      // 查询失败不显示成运行时长为零。
      if (mounted && revision == _revision)
        // 读取异常单独显示为失败，不把查询失败解释成零运行时长。
        setState(() => _error = '计时历史读取失败，请重试。');
    } finally {
      // 只允许当前范围查询结束加载状态。
      if (mounted && revision == _revision) setState(() => _loading = false);
    }
  }

  /// 分类弹窗自身管理控制器，提交失败不丢原输入，成功后刷新相同筛选。
  Future<void> _categorize(Map<String, Object?> row) async {
    // 历史仍在读取时不编辑旧范围，避免标题与对象不一致。
    if (_loading || _editing) return;
    // 用途编辑期间独占本页写入口，避免同时归类不同历史。
    setState(() => _editing = true);
    // 完整等待分类对话框，保存或取消结果由其原仓库提交决定。
    try {
      final saved = await showTimerCategoryDialog(
        context,
        row['id'] as int,
        row['category_name'] as String,
        _categories,
      );
      // 仅真实保存成功后刷新同一范围，取消不重新解释历史。
      if (saved == true && mounted) await _load();
    } finally {
      // 取消和保存都只释放界面锁，不改变计时引擎。
      if (mounted) setState(() => _editing = false);
    }
  }

  /// 前后范围按日历加减，不用固定30天近似月份。
  void _shift(int delta) {
    // 范围按日历切换后再查询，月份不能用固定30天近似。
    setState(
      () => _date = _month
          ? DateTime(_date.year, _date.month + delta, 1)
          : DateTime(_date.year, _date.month, _date.day + delta * 7),
    );
    unawaited(_load());
  }

  /// 不省略秒与毫秒余量，用户可以核对实际片段而非只看四舍五入小时。
  String _duration(Object? value) {
    final ms = (value as num?)?.toInt() ?? 0;
    return '${ms ~/ 3600000}小时${ms ~/ 60000 % 60}分${ms ~/ 1000 % 60}秒${ms % 1000}毫秒';
  }

  /// 固定状态文案区分自然完成、用户取消与仍保留的暂存片段。
  String _status(Object? value) => switch (value) {
    // 自然完成独立标识，便于与取消及手动跳过结果比较。
    'completed' => '自然完成',
    // 取消或跳过结束不计为自然完成，已运行时长仍保留。
    'cancelled' => '取消/跳过结束',
    // 秒表复位表示用户结束本次会话，保留原已保存的实际片段。
    'stopped' => '秒表已复位归档',
    // 暂停记录明确尚未归档，不误导为完整运行结果。
    'paused' => '暂停片段/未归档',
    // 其他活动状态只描述已保存片段，不推断未收尾的当前时长。
    _ => '运行片段/未归档',
  };

  /// 类型名称只描述计时来源，不推断学习、专注等实际用途。
  String _kind(Object? value) => switch (value) {
    // 倒计时类型只标来源，不给计时内容自动归为专注或学习。
    'countdown' => '倒计时',
    // 循环类型与普通倒计时分开，跳过计数仍归原会话。
    'cycle' => '循环',
    // 秒表采用单调累计值来源，不能套用预设倒计时长度。
    _ => '秒表',
  };

  /// 报表只显示已保存片段与对应会话，不以权限状态暗示计时或通知已在真机验证。
  @override
  Widget build(BuildContext context) {
    final (from, to) = _range;
    final sum = _totals.fold<int>(
      0,
      (total, item) => total + (item['duration_ms'] as int),
    );
    return Scaffold(
      appBar: AppBar(
        title: const Text('计时历史与统计'),
        actions: [
          IconButton(
            onPressed: _loading || _editing ? null : _load,
            tooltip: '刷新',
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          const Text(
            '从本版新开始的倒计时/循环起记录，实际运行时长排除暂停，跳过阶段不补满。自然完成与取消分开；秒表只保存明确暂停/复位的单调读数，不恢复强停前未保存区间。尚未收尾的运行片段需暂停、完成或取消后刷新。',
          ),
          TextField(
            controller: _search,
            enabled: !_editing,
            onSubmitted: (_) => _load(),
            decoration: InputDecoration(
              labelText: '查找计时标题',
              suffixIcon: IconButton(
                onPressed: _editing ? null : _load,
                icon: const Icon(Icons.search),
              ),
            ),
          ),
          DropdownButtonFormField<String>(
            key: ValueKey(_category),
            initialValue: _category ?? '\u0000all',
            decoration: const InputDecoration(labelText: '用途分类'),
            items: [
              const DropdownMenuItem(value: '\u0000all', child: Text('全部用途')),
              const DropdownMenuItem(value: '', child: Text('未分类')),
              // 分类为空时保留原筛选占位，不自动切到另一个范围。
              if (_category != null &&
                  _category!.isNotEmpty &&
                  !_categories.contains(_category))
                DropdownMenuItem(value: _category, child: Text(_category!)),
              // 用途选项来自现有名称，不按下标替换用户历史分类。
              for (final category in _categories)
                DropdownMenuItem(value: category, child: Text(category)),
            ],
            onChanged: _editing
                ? null
                : (value) {
                    // 分类切换只改变查询范围，空串明确表示未分类。
                    setState(
                      () => _category = value == '\u0000all' ? null : value,
                    );
                    unawaited(_load());
                  },
          ),
          Wrap(
            spacing: 8,
            children: [
              DropdownButton<String>(
                value: _filterKind ?? '',
                items: const [
                  DropdownMenuItem(value: '', child: Text('全部类型')),
                  DropdownMenuItem(value: 'countdown', child: Text('倒计时')),
                  DropdownMenuItem(value: 'cycle', child: Text('循环')),
                  DropdownMenuItem(value: 'stopwatch', child: Text('秒表')),
                ],
                onChanged: _editing
                    ? null
                    : (value) {
                        // 类型筛选只读历史来源，不改计时对象或统计片段。
                        setState(
                          () => _filterKind = value == '' ? null : value,
                        );
                        unawaited(_load());
                      },
              ),
              DropdownButton<String>(
                value: _filterStatus ?? '',
                items: const [
                  DropdownMenuItem(value: '', child: Text('全部状态')),
                  DropdownMenuItem(value: 'completed', child: Text('自然完成')),
                  DropdownMenuItem(value: 'cancelled', child: Text('取消/跳过')),
                  DropdownMenuItem(value: 'stopped', child: Text('秒表归档')),
                  DropdownMenuItem(value: 'paused', child: Text('暂停片段')),
                  DropdownMenuItem(value: 'running', child: Text('运行片段')),
                ],
                onChanged: _editing
                    ? null
                    : (value) {
                        // 状态筛选只展示相应结果，不将暂停片段改成已完成会话。
                        setState(
                          () => _filterStatus = value == '' ? null : value,
                        );
                        unawaited(_load());
                      },
              ),
            ],
          ),
          SegmentedButton<bool>(
            segments: const [
              ButtonSegment(value: false, label: Text('自然周')),
              ButtonSegment(value: true, label: Text('自然月')),
            ],
            selected: {_month},
            onSelectionChanged: (values) {
              // 切换只改变只读范围，不改变任何计时会话。
              setState(() => _month = values.single);
              unawaited(_load());
            },
          ),
          Row(
            children: [
              IconButton(
                onPressed: () => _shift(-1),
                icon: const Icon(Icons.chevron_left),
              ),
              Expanded(
                child: Text(
                  '${from.toString().split(' ').first} 至 ${to.subtract(const Duration(days: 1)).toString().split(' ').first}',
                  textAlign: TextAlign.center,
                ),
              ),
              IconButton(
                onPressed: () => _shift(1),
                icon: const Icon(Icons.chevron_right),
              ),
            ],
          ),
          // 查询未完成时显示进度，当前范围标题不意味着统计已就绪。
          if (_loading) const LinearProgressIndicator(),
          // 失败原因明确展示，用户可刷新重试而不会误认为没有历史。
          if (_error != null) Text(_error!),
          // 错误或范围加载期间不把旧范围合计冒充当前结果。
          if (!_loading && _error == null) ...[
            Text(
              '本范围已记录：${compactTimerDuration(sum)}',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            // 逐类逐状态展示已保存总计，完成、取消和未归档结果不会混成一项。
            for (final row in _totals)
              ListTile(
                title: Text(
                  '${_kind(row['kind'])} · ${_status(row['status'])}',
                ),
                subtitle: Text(compactTimerDuration(row['duration_ms'] as int)),
              ),
            TimerDailyChart(from: from, to: to, days: _days),
            const Divider(),
            // 成功读出的范围确实为空才给提示，不从设备运行状态反推历史。
            if (_sessions.isEmpty) const Text('本范围暂无已保存运行片段'),
            // 每个会话分别列范围时长、总实际与跳过次数，跨日跨月仍可核对。
            for (final row in _sessions)
              Card(
                child: ExpansionTile(
                  title: Text(
                    '${row['title']} · ${compactTimerDuration(row['range_ms'] as int)}',
                  ),
                  subtitle: Text(
                    '${_status(row['status'])} · ${(row['category_name'] as String).isEmpty ? '未分类' : row['category_name']}',
                  ),
                  children: [
                    Padding(
                      padding: const EdgeInsets.all(12),
                      child: Text(
                        '开始：${DateTime.fromMillisecondsSinceEpoch(row['started_at'] as int).toLocal()}\n本范围 ${_duration(row['range_ms'])}\n总实际 ${_duration(row['duration_ms'])} · 跳过${row['skipped']}阶段',
                      ),
                    ),
                    TextButton(
                      onPressed: _loading || _editing
                          ? null
                          : () => _categorize(row),
                      child: const Text('设置用途分类'),
                    ),
                  ],
                ),
              ),
          ],
        ],
      ),
    );
  }
}
