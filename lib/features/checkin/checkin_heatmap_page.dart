// 职责：年度打卡热力图、项目/补签筛选和当日真实记录；入口CheckinHeatmapPage。
// 取舍：统计只用原打卡日期，不把数值、纪念日或项目定义计入；全部为只读投影。
import 'dart:async';

import 'package:flutter/material.dart';

import 'checkin_calendar_data.dart';
import 'checkin_calendar_domain.dart';
import 'checkin_domain.dart';

/// 年份切换按自然年，不修改周期规则、补签标记和提醒状态。
class CheckinHeatmapPage extends StatefulWidget {
  /// 从管理菜单进入，独立路由不改变记忆首页已有筛选。
  const CheckinHeatmapPage({super.key});

  /// 每页持有自己的读取代次，迟到结果不得覆盖新筛选。
  @override
  State<CheckinHeatmapPage> createState() => _CheckinHeatmapPageState();
}

class _CheckinHeatmapPageState extends State<CheckinHeatmapPage>
    with WidgetsBindingObserver {
  final ScrollController _scroll = ScrollController();
  int _year = DateTime.now().year;
  int? _itemId;
  bool _includeMakeup = true;
  bool _loading = true, _readingDay = false;
  int _generation = 0, _dayGeneration = 0;
  CheckinYearSnapshot? _snapshot;
  DateTime? _selected;
  List<Map<String, Object?>> _details = [];
  String? _error, _dayError;

  /// 首次进入才查询年度聚合，不预热全库历史。
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_load());
  }

  /// 外部修改或跨日后重新读取当前筛选，不自动跳到其他年份。
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 可见路由恢复才读，系统弹窗不会触发后台统计循环。
    if (state == AppLifecycleState.resumed &&
        ModalRoute.of(context)?.isCurrent == true)
      unawaited(_load());
  }

  /// 结果按同一代次发布，已删除筛选明确报错，不悄悄切回全部。
  Future<void> _load() async {
    final generation = ++_generation;
    _dayGeneration++;
    // 重读时不保留旧筛选可点击的记录，防止看错年度归属。
    setState(() {
      _loading = true;
      _error = null;
      _details = [];
      _dayError = null;
    });
    // 读取整个年度快照共同容错，不用半份项目表配另一份日期计数。
    try {
      final snapshot = await CheckinCalendarData.year(
        _year,
        itemId: _itemId,
        includeMakeup: _includeMakeup,
      );
      // 快速切年或离页后，只接受最新请求的同一快照。
      if (!mounted || generation != _generation) return;
      final now = DateTime.now();
      // 当前年初选今天，历史年初选元旦；已有选日尽量保留月日。
      final selected = _selected?.year == _year
          ? _selected!
          : _year == now.year
          ? DateTime.utc(now.year, now.month, now.day)
          : DateTime.utc(_year);
      // 项目列表与年度计数一并更新，保持筛选名称和实际统计一致。
      setState(() {
        _snapshot = snapshot;
        _loading = false;
      });
      await _select(selected);
    } catch (error) {
      // 年度查询失败明确显示错误，不伪装全年没有记录。
      // 年度读取失败独立显示，可重新选项目或重试，不能当作全年零打卡。
      if (mounted && generation == _generation)
        // 只终止本代次读取，不能让迟到失败覆盖之后的新筛选。
        setState(() {
          _error = '年度打卡读取失败：$error';
          _loading = false;
        });
    }
  }

  /// 所选日只读真实项目与备注；连续点击时旧日期明细不能覆盖新日。
  Future<void> _select(DateTime day) async {
    final generation = ++_dayGeneration;
    // 新日期先清旧明细，数量以重新读取的事实为准。
    setState(() {
      _selected = day;
      _details = [];
      _dayError = null;
      _readingDay = true;
    });
    // 当日项目和备注只读查询，异常只影响明细区域。
    try {
      final rows = await CheckinCalendarData.details(
        day,
        itemId: _itemId,
        includeMakeup: _includeMakeup,
      );
      // 只发布当前选中日的最后一次读取。
      if (mounted && generation == _dayGeneration)
        // 当前日真实记录整体替换，不能残留前一日的项目或备注。
        setState(() => _details = rows);
    } catch (error) {
      // 明细失败仍保留年度密度，但给出可见重试而非空日结论。
      // 不能读到明细时明确报错，热力图聚合仍可供对照。
      if (mounted && generation == _dayGeneration)
        // 错误只归属于当前选日，不让旧失败覆盖新读取。
        setState(() => _dayError = '当日记录读取失败：$error');
    } finally {
      // 旧日请求不能提前结束新日的加载提示。
      if (mounted && generation == _dayGeneration)
        // 只有最新日请求可以结束其加载进度。
        setState(() => _readingDay = false);
    }
  }

  /// 仅改变当前展示年份，边界禁止溢出到公历范围外。
  void _changeYear(int year) {
    // 首次读取尚未完成时不重复发起导航，年份范围与日期选择器一致。
    if (_loading || year < 1 || year > 9999) return;
    // 更新年份后整批作废旧投影，不把翻年当作新增或补签。
    setState(() => _year = year);
    unawaited(_load());
  }

  /// 远年份复用系统年份选择，不额外引入格式含混的文本日期。
  Future<void> _chooseYear() async {
    final date = await showDatePicker(
      context: context,
      initialDate: DateTime(_year),
      firstDate: DateTime(1),
      lastDate: DateTime(9999, 12, 31),
      initialDatePickerMode: DatePickerMode.year,
      helpText: '选择年份',
    );
    // 取消保留原年，返回时页面已卸载也不继续读取。
    if (mounted && date != null) _changeYear(date.year);
  }

  /// 密度阈值固定而非每年自动缩放，相同颜色跨年份仍是相同笔数。
  Color _color(int count, ColorScheme colors) {
    // 空日与失败状态分离，失败由页面错误态承担。
    if (count == 0) return colors.surfaceContainerHighest;
    // 分层使用固定笔数，不因另一天突然很多记录而让所有颜色变淡。
    if (count == 1) return const Color(0xFFBCE5CE);
    // 中等密度保留清晰分档，单项目通常只落在0和1。
    if (count <= 3) return const Color(0xFF76C5A2);
    // 多项目密度继续加深，数字语义仍报告确切笔数。
    if (count <= 6) return const Color(0xFF299772);
    return const Color(0xFF08634F);
  }

  /// 七行周网格横向滚动，固定单格尺寸，窄屏不缩成无法点选的像素点。
  Widget _heatmap(CheckinYearSnapshot snapshot) {
    final colors = Theme.of(context).colorScheme;
    final weeks = checkinHeatmapWeeks(_year);
    return Scrollbar(
      controller: _scroll,
      thumbVisibility: true,
      child: SingleChildScrollView(
        controller: _scroll,
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.only(bottom: 14),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Column(
              children: [
                const SizedBox(height: 22),
                // 星期标签和七行日期同高，不随计数文字改变网格。
                for (final day in ['一', '二', '三', '四', '五', '六', '日'])
                  SizedBox(
                    width: 24,
                    height: 28,
                    child: Center(child: Text(day)),
                  ),
              ],
            ),
            // 每列对应一个自然周，年外补位保持空白不混入其他年份。
            for (final week in weeks)
              Column(
                children: [
                  SizedBox(
                    width: 28,
                    height: 22,
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        week.whereType<DateTime>().any((day) => day.day == 1)
                            ? '${week.whereType<DateTime>().firstWhere((day) => day.day == 1).month}月'
                            : '',
                      ),
                    ),
                  ),
                  // 日期有真实计数才着色，补签是否包含由筛选开关决定。
                  for (final day in week)
                    SizedBox(
                      width: 28,
                      height: 28,
                      child: day == null
                          ? null
                          : Padding(
                              padding: const EdgeInsets.all(2),
                              child: Tooltip(
                                message:
                                    '${dateKey(day)} · ${snapshot.counts[day] ?? 0}笔打卡',
                                child: Semantics(
                                  label:
                                      '${dateKey(day)}，${snapshot.counts[day] ?? 0}笔打卡',
                                  selected: day == _selected,
                                  button: true,
                                  child: Material(
                                    color: _color(
                                      snapshot.counts[day] ?? 0,
                                      colors,
                                    ),
                                    shape: RoundedRectangleBorder(
                                      borderRadius: BorderRadius.circular(3),
                                      side: day == _selected
                                          ? BorderSide(
                                              color: colors.onSurface,
                                              width: 2,
                                            )
                                          : BorderSide.none,
                                    ),
                                    child: InkWell(onTap: () => _select(day)),
                                  ),
                                ),
                              ),
                            ),
                    ),
                ],
              ),
          ],
        ),
      ),
    );
  }

  /// 离页停止观察并作废年度/单日读取，滚动位置不进入业务库。
  @override
  void dispose() {
    _generation++;
    _dayGeneration++;
    WidgetsBinding.instance.removeObserver(this);
    _scroll.dispose();
    super.dispose();
  }

  /// 筛选、年度密度和选日明细均来自同一份原始打卡库，不触发写入。
  @override
  Widget build(BuildContext context) {
    final snapshot = _snapshot;
    final colors = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: const Text('年度打卡'),
        actions: [
          IconButton(
            tooltip: '刷新年度打卡',
            onPressed: _loading ? null : _load,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Row(
            children: [
              IconButton(
                tooltip: '上一年',
                onPressed: _loading || _year <= 1
                    ? null
                    : () => _changeYear(_year - 1),
                icon: const Icon(Icons.chevron_left),
              ),
              Expanded(
                child: TextButton(
                  onPressed: _loading ? null : _chooseYear,
                  child: Text('$_year年'),
                ),
              ),
              IconButton(
                tooltip: '下一年',
                onPressed: _loading || _year >= 9999
                    ? null
                    : () => _changeYear(_year + 1),
                icon: const Icon(Icons.chevron_right),
              ),
            ],
          ),
          DropdownButtonFormField<int>(
            key: ValueKey(_itemId),
            initialValue: _itemId ?? 0,
            isExpanded: true,
            decoration: const InputDecoration(labelText: '打卡项目'),
            items: [
              const DropdownMenuItem(value: 0, child: Text('全部项目（含归档历史）')),
              // 筛选项目被外部删除但旧快照尚未刷新时保留占位，避免下拉值无匹配崩溃。
              if (_itemId != null &&
                  !(snapshot?.projects.any(
                        (project) => project.id == _itemId,
                      ) ??
                      false))
                DropdownMenuItem(
                  value: _itemId,
                  child: const Text('项目已变化，请选择全部项目'),
                ),
              // 归档身份保留原名并注明，不丢失历史记录也不混同重名项目。
              for (final project
                  in snapshot?.projects ??
                      <({int id, String name, bool archived})>[])
                DropdownMenuItem(
                  value: project.id,
                  child: Text(
                    '${project.name} · #${project.id}${project.archived ? ' · 已归档' : ''}',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
            ],
            onChanged: _loading
                ? null
                : (value) {
                    // 哨兵0只在界面表示全部，数据库查询始终使用可空真实身份。
                    setState(() => _itemId = value == 0 ? null : value);
                    unawaited(_load());
                  },
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('包含补签'),
            value: _includeMakeup,
            onChanged: _loading
                ? null
                : (value) {
                    // 补签切换只改变统计范围，绝不改原始补签标记。
                    setState(() => _includeMakeup = value);
                    unawaited(_load());
                  },
          ),
          // 查询状态与真实空年分离，读取失败不能显示为零记录。
          if (_loading)
            const LinearProgressIndicator()
          else if (_error != null) // 年度失败给明确重试，不能显示零计数热力图。
            TextButton.icon(
              onPressed: _load,
              icon: const Icon(Icons.refresh),
              label: Text(_error!),
            )
          else if (snapshot != null) ...[
            // 完整快照读成功才显示密度和总笔数。
            Text(
              '${snapshot.counts.length}个有打卡的日期 · 共${snapshot.counts.values.fold<int>(0, (sum, count) => sum + count)}笔',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 12),
            _heatmap(snapshot),
            Wrap(
              spacing: 12,
              runSpacing: 8,
              children: [
                // 固定图例让单项目与全部项目的颜色含义一致。
                for (final value in [
                  (0, '0'),
                  (1, '1'),
                  (2, '2–3'),
                  (4, '4–6'),
                  (7, '7+'),
                ])
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: 12,
                        height: 12,
                        color: _color(value.$1, colors),
                      ),
                      const SizedBox(width: 4),
                      Text(value.$2),
                    ],
                  ),
              ],
            ),
            const Divider(height: 32),
            Text(
              _selected == null ? '' : dateKey(_selected!),
              style: Theme.of(context).textTheme.titleMedium,
            ),
            // 明细单独读取，旧日错误不能覆盖整年聚合。
            if (_readingDay)
              const LinearProgressIndicator()
            else if (_dayError != null) // 明细失败保留选日，允许原地重读。
              TextButton(
                onPressed: () => _select(_selected!),
                child: Text(_dayError!),
              )
            else if (_details.isEmpty) // 查询成功且无事实记录才展示空日。
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 16),
                child: Text('当天没有符合筛选的打卡'),
              )
            else
              // 逐条列出真实项目，补签与归档身份不因热力颜色丢失。
              for (final row in _details)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(
                    row['is_makeup'] == 1
                        ? Icons.history
                        : Icons.check_circle_outline,
                  ),
                  title: Text(
                    '${row['name']}${row['is_archived'] == 1 ? ' · 已归档' : ''}',
                  ),
                  subtitle: Text(
                    '${row['is_makeup'] == 1 ? '补签' : '打卡'}${(row['note'] as String).isEmpty ? '' : '\n${row['note']}'}',
                  ),
                ),
          ],
        ],
      ),
    );
  }
}
