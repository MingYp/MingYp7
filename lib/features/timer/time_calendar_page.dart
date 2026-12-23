// ─────────────────────────────────────────────────────────────
// 职责：公历月视图（含农历与节日）、选日与当日已有闹钟计划，提供切月、跳转日期和回今天的入口。
// 对外入口：TimeCalendarPage，嵌入时间模块，不接入系统日历或日程提醒。
// 取舍：闹钟只读快照，记忆复用所属模块组件和表单；不调用第二套调度或权限操作。
//       日期格与详情来自同一份投影，控制器忙或系统权限不足不冒充提醒已经送达。
//       农历与节日由 lunar_domain 纯查表得出，只在格子里加一行短标签，不展开成日程。
// ─────────────────────────────────────────────────────────────

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'alarm_controller.dart';
import 'alarm_domain.dart';
import 'alarm_repository.dart';
import '../lunar/lunar_domain.dart';
import 'huangli_card.dart';
import 'teaching_week_domain.dart';
import 'time_calendar_domain.dart';
import 'timer_prefs.dart';
import 'timer_holiday_domain.dart';
import 'weather_service.dart';
import '../table/table_domain.dart';
import '../table/table_repository.dart';
import '../table/table_today_domain.dart';
import '../checkin/checkin_calendar_section.dart';
import '../checkin/checkin_month_marks.dart';
import '../checkin/checkin_calendar_domain.dart';
import '../checkin/checkin_domain.dart';

// #region 页面状态与只读刷新
/// 用日期浏览当前计划；查阅时不更改或重新调度闹钟。
class TimeCalendarPage extends StatefulWidget {
  /// 是否当前标签由外层传入，以免不可见时持续读取或重绘。
  const TimeCalendarPage({
    super.key,
    required this.active,
    required this.onOpenAlarms,
  });

  /// 当前是否在日历子页。
  final bool active;

  /// 需要编辑时，切回现有闹钟页，让原表单处理用户操作。
  final VoidCallback onOpenAlarms;

  /// 创建日历页状态；当前选中日期与计划快照都活在下面那个 State 里。
  @override
  State<TimeCalendarPage> createState() => _TimeCalendarPageState();
}

/// 日历页的状态：显示已有的闹钟计划与稍后提醒，并提供日期选择。
///
/// 闹钟计划只读，记忆通过所属模块共享表单修改，不创建第二套定时或记忆存储。
class _TimeCalendarPageState extends State<TimeCalendarPage>
    with
        AutomaticKeepAliveClientMixin<TimeCalendarPage>,
        WidgetsBindingObserver {
  final AlarmController _alarms = AlarmController.instance;
  // 当前选中的日期（已归一化到当天零点）。
  late DateTime _selected = calendarDay(DateTime.now());
  // 已读取的闹钟计划快照与加载状态。
  AlarmSnapshot? _snapshot;
  Timer? _dateTicker;
  bool _loading = false;
  // 已有一次读取在途时，把新的请求排队，避免并发重复读库。
  bool _queued = false;
  String? _error;
  int _memoryRevision = 0;
  // 教学周设置的开学日期（第 1 教学周第一天）；为 null 表示尚未设置。
  DateTime? _semesterStart;
  // 课程表只读快照：日历选中日据此显示当天课程，不修改任何表格数据。
  List<TableDoc> _tableDocs = const <TableDoc>[];
  WeatherPlace? _weatherPlace;
  List<WeatherDay> _weatherDays = const <WeatherDay>[];
  // 单独缓存逐小时数据，让展开详情无需再次触发网络请求。
  List<WeatherHour> _weatherHours = const <WeatherHour>[];
  String? _weatherError;
  bool _weatherLoading = false;
  // 天气详情默认收起，避免占用日历首屏；用户展开后持续显示到主动收起。
  bool _weatherExpanded = false;

  /// 恢复已选城市并读取短期预报，天气失败不影响日历内容。
  Future<void> _loadWeather() async {
    try {
      final String? raw = await TimerPrefsRepository.read('weather_place');
      if (raw == null || raw.isEmpty) return;
      final List<String> parts = raw.split('|');
      final WeatherPlace place = WeatherPlace(
        name: parts[0],
        latitude: double.parse(parts[1]),
        longitude: double.parse(parts[2]),
        region: parts.length > 3 ? parts[3] : '',
      );
      final List<WeatherDay> days = await WeatherService.forecast(place);
      final List<WeatherHour> hours = await WeatherService.hourly(place);
      if (!mounted) return;
      setState(() {
        _weatherPlace = place;
        _weatherDays = days;
        _weatherHours = hours;
        _weatherError = null;
      });
    } catch (_) {
      // 偏好或网络失效时保留日历，天气卡显示独立重试状态。
      if (mounted) setState(() => _weatherError = '天气暂不可用');
    }
  }

  /// 手动搜索城市并在用户选定候选后保存坐标。
  Future<void> _chooseWeatherPlace() async {
    final TextEditingController query = TextEditingController();
    List<WeatherPlace> found = const <WeatherPlace>[];
    String? error;
    final WeatherPlace? selected = await showDialog<WeatherPlace>(
      context: context,
      builder: (BuildContext dialogContext) => StatefulBuilder(
        builder: (BuildContext context, StateSetter update) => AlertDialog(
          title: const Text('选择天气城市'),
          content: SizedBox(
            width: 420,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                TextField(
                  controller: query,
                  decoration: const InputDecoration(labelText: '搜索城市'),
                ),
                if (error != null) Text(error!),
                for (final WeatherPlace place in found)
                  ListTile(
                    title: Text(place.name),
                    subtitle: Text(place.region),
                    onTap: () => Navigator.pop(dialogContext, place),
                  ),
              ],
            ),
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () async {
                try {
                  final List<WeatherPlace> result = await WeatherService.search(
                    query.text,
                  );
                  update(() {
                    found = result;
                    error = result.isEmpty ? '没有匹配城市' : null;
                  });
                } catch (_) {
                  update(() => error = '搜索失败，请重试');
                }
              },
              child: const Text('搜索'),
            ),
          ],
        ),
      ),
    );
    query.dispose();
    if (selected == null) return;
    // 先保存明确选择的地点，再请求预报，确保下次打开仍沿用该城市。
    final String value =
        '${selected.name}|${selected.latitude}|${selected.longitude}|${selected.region}';
    await TimerPrefsRepository.write('weather_place', value);
    if (!mounted) return;
    setState(() {
      _weatherPlace = selected;
      _weatherLoading = true;
      _weatherError = null;
    });
    await _loadWeather();
    if (mounted) setState(() => _weatherLoading = false);
  }

  /// 用户主动点击时读取设备坐标；权限拒绝或定位失败不会阻断手动选城。
  Future<void> _useDeviceLocation() async {
    try {
      final Map<Object?, Object?>? result = await const MethodChannel(
        'com.love.mingyp/weather_location',
      ).invokeMapMethod<Object?, Object?>('current');
      if (result == null) throw StateError('没有定位结果');
      final WeatherPlace place = WeatherPlace(
        name: result['name'] as String? ?? '当前位置',
        latitude: (result['latitude'] as num).toDouble(),
        longitude: (result['longitude'] as num).toDouble(),
        region: result['region'] as String? ?? '',
      );
      await TimerPrefsRepository.write(
        'weather_place',
        '${place.name}|${place.latitude}|${place.longitude}|${place.region}',
      );
      if (!mounted) return;
      setState(() {
        _weatherPlace = place;
        _weatherLoading = true;
        _weatherError = null;
      });
      await _loadWeather();
      if (mounted) setState(() => _weatherLoading = false);
    } catch (_) {
      // 定位失败只提示本次失败，用户仍可手动搜索城市。
      // 页面仍在前台时解释失败原因；卸载后不再触碰界面状态。
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('定位失败或未授权，可手动选择城市')));
      }
    }
  }

  /// 记忆表单返回时只作废月历聚合，不改变当前日或重新安排闹钟。
  void _memoryChanged() {
    // 组件已销毁不再发布刷新代次，已提交记录仍由仓库存储。
    if (mounted) setState(() => _memoryRevision++);
  }

  // 切换到闹钟或倒计时后返回，保留用户正浏览的月份和日期。
  @override
  bool get wantKeepAlive => true;

  /// 首帧前挂上监听，读一次计划，并开启 20 秒的界面刷新。
  ///
  /// 这个定时器**只改变显示**（让日期/过期状态跟着走），
  /// 不碰数据库也不碰系统提醒——真正到点由计时引擎负责。
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _alarms.addListener(_alarmChanged);
    unawaited(_readPlans());
    unawaited(_loadSemesterStart());
    unawaited(_loadTables());
    unawaited(_loadWeather());
    // 午夜、过期或系统改时只改变显示；定时回调不碰数据库和系统提醒。
    _dateTicker = Timer.periodic(const Duration(seconds: 20), (_) {
      // 只有页面仍挂载、处于日历标签且在前台时才刷新显示。
      if (mounted &&
          widget.active &&
          WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed &&
          ModalRoute.of(context)?.isCurrent == true) {
        // 刷新日期格与过期状态，仅重绘不写数据。
        setState(() {});
      }
    });
  }

  /// 读取全部课程表快照（只读）；失败时保持空列表，不阻断日历其他内容。
  Future<void> _loadTables() async {
    try {
      // 课程表读不到只影响「当天课程」区块，不应影响闹钟/农历显示
      final List<TableDoc> docs = await TableRepository.list();
      // 读取期间页面可能已关闭，此时不再更新 State。
      if (!mounted) return;
      setState(() => _tableDocs = docs); // 发布课程表快照，触发当天课程区块刷新
    } catch (_) {
      // 表格模块异常时保持原快照，不向日历页面抛错。
    }
  }

  /// 读取本机保存的教学周开学日期；读取失败不阻塞日历显示，保持未设置状态。
  Future<void> _loadSemesterStart() async {
    // 偏好读取失败不影响农历与闹钟计划，教学周入口保持未设置状态。
    try {
      final String? raw = await TimerPrefsRepository.read('semester_start');
      // 读取期间页面可能已关闭，此时不再更新 State。
      if (!mounted) return;
      DateTime? start;
      // 有保存值时严格解析日期，损坏内容按未设置处理而不是抛异常。
      if (raw != null && raw.isNotEmpty) {
        // 日期文本损坏时按未设置处理，不让日历打不开。
        try {
          start = parseDateKey(raw);
          // 解析失败时把开学日期保持为空，页面回到未设置入口。
        } on FormatException {
          start = null;
        }
      }
      // 解析成功后写入开学日期，触发月历与详情重新显示教学周。
      setState(() => _semesterStart = start);
    } catch (_) {
      // 偏好读取失败不影响农历与闹钟计划，教学周入口保持未设置状态。
    }
  }

  /// 让用户选择第 1 教学周的第一天并保存到偏好；保存失败时保留原设置。
  Future<void> _editSemesterStart() async {
    final DateTime? picked = await showDatePicker(
      context: context,
      initialDate: _semesterStart ?? DateTime.now(),
      firstDate: DateTime(2000),
      lastDate: DateTime(2100),
    );
    // 用户取消选择时保留原开学日期。
    if (picked == null || !mounted) return;
    final DateTime start = DateTime(picked.year, picked.month, picked.day);
    // 保存失败时保留原设置并提示用户稍后重试。
    try {
      await TimerPrefsRepository.write('semester_start', dateKey(start));
      // 写入期间页面可能已关闭，此时不再更新 State。
      if (!mounted) return;
      // 写入成功后更新开学日期并刷新教学周显示。
      setState(() => _semesterStart = start);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已设置教学周：${dateKey(start)} 为第 1 周第一天')),
      );
    } catch (_) {
      // 保存失败时保留原设置并提示用户稍后重试。
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('保存开学日期失败，请稍后重试')));
    }
  }

  /// 清除教学周设置，不再显示第几周；清除失败时保留原设置并提示。
  Future<void> _clearSemesterStart() async {
    // 清除失败时保留原设置并提示用户稍后重试。
    try {
      await TimerPrefsRepository.remove('semester_start');
      // 清除期间页面可能已关闭，此时不再更新 State。
      if (!mounted) return;
      // 清除成功后移除开学日期，教学周入口回到未设置状态。
      setState(() => _semesterStart = null);
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('已清除教学周设置')));
    } catch (_) {
      // 清除失败时保留原设置并提示用户稍后重试。
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('清除教学周设置失败，请稍后重试')));
    }
  }

  /// 从别的标签切回日历时重新读一次计划。
  ///
  /// 用户在闹钟页可能刚改过设置，不重读会显示旧计划。
  @override
  void didUpdateWidget(covariant TimeCalendarPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.active && !oldWidget.active) {
      // 仅从非激活切换到激活时重读计划与课表
      unawaited(_readPlans());
      // 回到日历标签时重读课程表，避免在表格页修改课表后日历仍显示旧课程。
      unawaited(_loadTables());
    }
  }

  /// 回到前台且正在日历页时重新读计划。
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && widget.active) {
      // 回到前台且日历激活时刷新数据
      unawaited(_readPlans());
      // 应用回到前台时刷新课程表快照，保证当天课程与开学日期变化及时反映。
      unawaited(_loadTables());
    }
  }

  // 保存、稍后和系统刷新结束后再读已提交配置；不从日历触发第二次安排。
  /// 闹钟控制器状态变化时读一次计划。
  ///
  /// 只在日历可见且控制器空闲时读：
  /// 控制器正忙说明它自己会负责刷新，这里再读只会读到中间状态。
  void _alarmChanged() {
    if (mounted && widget.active && !_alarms.busy) unawaited(_readPlans());
  }

  /// 读取闹钟计划快照。
  ///
  /// 并发保护：已有读取在途时把请求记成 `_queued`，由 finally 补读一次，
  /// 不会出现两个并发查询。
  /// 失败时不清空旧快照，只把它标记为可能过时——
  /// 直接清空会让用户以为闹钟全没了。
  Future<void> _readPlans() async {
    // 页面已销毁或当前不在日历页，不读。
    if (!mounted || !widget.active) return;
    // 已有读取在途：排队，等它结束后补读。
    if (_loading) {
      _queued = true;
      return;
    }
    setState(() => _loading = true);
    try {
      final AlarmSnapshot snapshot = await AlarmRepository.snapshot();
      if (!mounted) return;
      // 只有页面还在才替换计划快照并清掉旧错误。
      setState(() {
        _snapshot = snapshot;
        _error = null;
      });
    } catch (_) {
      // 上次数据可对照，但必须标为可能过时；首次失败也不伪装成没有提醒。
      if (mounted) setState(() => _error = '闹钟计划读不到，请点刷新重试。');
    } finally {
      // 只有最新请求才结束加载态；期间排队的重载在这里补做。
      if (mounted) {
        setState(() => _loading = false);
        if (_queued) {
          _queued = false;
          unawaited(_readPlans());
        }
      }
    }
  }

  /// 选中某一天（归一化到当天零点后存入）。
  void _select(DateTime date) => setState(() => _selected = calendarDay(date));

  // 复用公历日期选择器做远年月跳转；朴素切月仍留在自己的网格。
  Future<void> _jumpToDate() async {
    final DateTime? result = await showDatePicker(
      context: context,
      initialDate: DateTime(_selected.year, _selected.month, _selected.day),
      firstDate: DateTime(1),
      lastDate: DateTime(9999, 12, 31),
      helpText: '跳到日期',
    );
    if (mounted && result != null) _select(result);
  }

  /// 销毁时停掉日期刷新、摘监听，避免对已卸载的状态刷新。
  @override
  void dispose() {
    _dateTicker?.cancel();
    _alarms.removeListener(_alarmChanged);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }
  // #endregion

  // #region 月历与选日详情
  /// 闹钟与记忆聚合分别容错，月历标记不另建日程数据。
  @override
  Widget build(BuildContext context) {
    super.build(context);
    final DateTime now = DateTime.now();
    final DateTime today = calendarDay(now);
    final Map<DateTime, List<CalendarAlarmPlan>> plans = calendarAlarmPlans(
      _snapshot?.alarms ?? const <AlarmEntry>[],
      month: _selected,
      now: now,
      toLocal: (DateTime instant) => instant.toLocal(),
    );
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 640),
        child: ListView(
          padding: const EdgeInsets.fromLTRB(12, 12, 12, 24),
          children: <Widget>[
            CheckinMonthMarks(
              month: _selected,
              active: widget.active,
              revision: _memoryRevision,
              builder: (context, marks, loading, error) => Column(
                children: [
                  // 月历尺寸固定，读取状态不改变日期格的对齐。
                  if (loading) const LinearProgressIndicator(minHeight: 2),
                  _buildMonth(today, plans, marks),
                ],
              ),
            ),
            const SizedBox(height: 10),
            _buildWeatherCard(),
            _buildDay(plans[_selected] ?? const <CalendarAlarmPlan>[]),
            const Divider(height: 24),
            // 时间只投影记忆原始数据，设定和纠错由记忆自己的页面处理。
            CheckinCalendarSection(
              date: _selected,
              active: widget.active,
              onChanged: _memoryChanged,
            ),
          ],
        ),
      ),
    );
  }

  /// 展示所选日的预报与城市入口，天气不可用时保留日历并允许重试。
  Widget _buildWeatherCard() {
    final WeatherDay? day = _weatherDays
        .where(
          (WeatherDay item) =>
              item.date.year == _selected.year &&
              item.date.month == _selected.month &&
              item.date.day == _selected.day,
        )
        .firstOrNull;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    '天气 · ${_weatherPlace?.name ?? '未选择城市'}',
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                ),
                IconButton(
                  tooltip: '搜索城市',
                  onPressed: _chooseWeatherPlace,
                  icon: const Icon(Icons.search),
                ),
                IconButton(
                  tooltip: '使用当前位置',
                  onPressed: _useDeviceLocation,
                  icon: const Icon(Icons.my_location),
                ),
              ],
            ),
            if (_weatherLoading) const LinearProgressIndicator(minHeight: 2),
            if (day != null)
              InkWell(
                borderRadius: BorderRadius.circular(8),
                // 详情由用户按需展开，避免逐时信息挤占原有日历内容。
                onTap: () => setState(() => _weatherExpanded = !_weatherExpanded),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  child: Row(
                    children: <Widget>[
                      Expanded(
                        child: Text(
                          '${weatherDescription(day.code)} · ${day.minimum.round()}～${day.maximum.round()}°C',
                        ),
                      ),
                      Icon(_weatherExpanded ? Icons.expand_less : Icons.expand_more),
                    ],
                  ),
                ),
              ),
            // 展开时按所选日期列出完整小时指标，缺失数据不伪造为零值。
            if (day != null && _weatherExpanded)
              ..._weatherHours.where((WeatherHour hour) => hour.time.year == _selected.year && hour.time.month == _selected.month && hour.time.day == _selected.day).map((WeatherHour hour) => ListTile(
                dense: true,
                leading: Text('${hour.time.hour.toString().padLeft(2, '0')}:00'),
                title: Text('${weatherDescription(hour.code)} · ${hour.temperature.round()}°C · 降水 ${hour.precipitationProbability}%'),
                subtitle: Text('雨 ${hour.rain.toStringAsFixed(1)} mm · 雪 ${hour.snowfall.toStringAsFixed(1)} cm · 风 ${hour.windSpeed.toStringAsFixed(1)} km/h，${hour.windDirection}°'),
              )),
            if (_weatherPlace != null && day == null)
              Text(_weatherError ?? '所选日期暂无预报（仅提供未来八天）'),
            if (_weatherPlace == null) const Text('搜索城市或主动使用当前位置查看未来八天预报。'),
            const Text(
              '天气数据：Open-Meteo · 非商业免费服务',
              style: TextStyle(fontSize: 12),
            ),
          ],
        ),
      ),
    );
  }

  /// 导航与标记共用月网格，真实事实数量只影响标记而不改变日期格高度。
  Widget _buildMonth(
    DateTime today,
    Map<DateTime, List<CalendarAlarmPlan>> plans,
    Map<DateTime, MemoryDayCounts> marks,
  ) {
    final ThemeData theme = Theme.of(context);
    final DateTime? previous = shiftCalendarMonth(_selected, -1);
    final DateTime? next = shiftCalendarMonth(_selected, 1);
    final List<DateTime?> cells = calendarMonthCells(_selected);
    // 今天的上班/休息状态：法定节假日与调休优先于普通周末/工作日判断。
    final DayHolidayInfo? todayHoliday = holidayOn(today);
    final String todayStatus = todayHoliday != null
        ? (todayHoliday.isWorkday
              ? '调休上班 · ${todayHoliday.name}'
              : '法定放假 · ${todayHoliday.name}')
        : (today.weekday >= 6 ? '周末休息' : '工作日上班');
    // 整块用一张 Card（含导航、星期行与日期网格），随外层一起滚动。
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            // 月份导航行：上个月 / 当前年月（可点开日期选择器）/ 下个月。
            Row(
              children: <Widget>[
                IconButton(
                  tooltip: '上个月',
                  // previous 为 null 说明已经到可表示的最早月份，禁用。
                  onPressed: previous == null ? null : () => _select(previous),
                  icon: const Icon(Icons.chevron_left),
                ),
                Expanded(
                  // 中间的年月可点：打开日期选择器做远距离跳转。
                  child: TextButton(
                    onPressed: _jumpToDate,
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        '${_selected.year} 年 ${_selected.month} 月',
                        style: theme.textTheme.titleLarge,
                      ),
                    ),
                  ),
                ),
                IconButton(
                  tooltip: '下个月',
                  // next 为 null 说明已到最晚月份，禁用。
                  onPressed: next == null ? null : () => _select(next),
                  icon: const Icon(Icons.chevron_right),
                ),
              ],
            ),
            // 「回今天」：一键跳回当前日期，不管现在看的是哪个月。
            Align(
              alignment: AlignmentDirectional.centerEnd,
              child: OutlinedButton.icon(
                onPressed: () => _select(DateTime.now()),
                icon: const Icon(Icons.today_outlined),
                label: const Text('回今天'),
              ),
            ),
            // 今天上不上班：一眼看出法定放假（休）、调休上班（班）或普通工作日/周末。
            Text(
              '今天 ${dateKey(today)}：$todayStatus。$legalHolidayYearNote',
              style: theme.textTheme.bodySmall,
            ),
            // 教学周设置与显示：未设置时给出入口，设置后按所选日期显示第几周。
            if (_semesterStart == null)
              Align(
                alignment: AlignmentDirectional.centerEnd,
                child: TextButton.icon(
                  onPressed: _editSemesterStart,
                  icon: const Icon(Icons.date_range_outlined, size: 18),
                  label: const Text('设置教学周'),
                ),
              )
            else
              Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      '所选日期：${teachingWeekLabel(teachingWeekOf(semesterStart: _semesterStart!, date: _selected))}（开学 ${dateKey(_semesterStart!)}）',
                      style: theme.textTheme.bodySmall,
                    ),
                  ),
                  TextButton(
                    onPressed: _editSemesterStart,
                    child: const Text('修改'),
                  ),
                  TextButton(
                    onPressed: _clearSemesterStart,
                    child: const Text('清除'),
                  ),
                ],
              ),
            const SizedBox(height: 8),
            // 星期表头：固定周一到周日七列，与下面的日期网格对齐。
            Row(
              children: <Widget>[
                // 星期表头固定七列，记忆标记数量不会改变日期对齐。
                for (final String weekday in _weekdayLabels)
                  Expanded(child: Center(child: Text(weekday))),
              ],
            ),
            const SizedBox(height: 6),
            // 日期网格：七列，行高随文字缩放增长，大字号下格子也不挤。
            GridView.builder(
              primary: false,
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 7,
                crossAxisSpacing: 2,
                mainAxisSpacing: 2,
                mainAxisExtent: math.max(
                  44.0,
                  MediaQuery.textScalerOf(context).scale(16) * 1.25 + 14,
                ),
              ),
              itemCount: cells.length,
              itemBuilder: (BuildContext context, int index) {
                final DateTime? date = cells[index];
                // 月首月尾的空位用空盒占位，保持 7 列对齐。
                if (date == null) return const SizedBox.shrink();
                final DayHolidayInfo? holiday = holidayOn(date);
                return _CalendarCell(
                  day: date,
                  today: date == today,
                  selected: date == _selected,
                  // 当天有 k 条计划就画 k 个圆点。
                  planCount: plans[date]?.length ?? 0,
                  memory: marks[date] ?? const MemoryDayCounts(),
                  // 农历与节日在格子里只占一行，取节日优先、否则节气、否则初一显示月名。
                  lunarLabel: toLunar(date)?.shortLabel,
                  holidayLabel: holiday?.badge,
                  holidayWork: holiday?.isWorkday ?? false,
                  holidayName: holiday?.name,
                  onTap: () => _select(date),
                );
              },
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 12,
              runSpacing: 4,
              children: [
                _markLegend(theme.colorScheme.tertiary, '闹钟'),
                _markLegend(theme.colorScheme.secondary, '打卡'),
                _markLegend(Colors.teal, '数值'),
                _markLegend(Colors.pink, '日期事件'),
                _markLegend(Colors.red.shade400, '休'),
                _markLegend(Colors.deepOrange.shade400, '班'),
              ],
            ),
          ],
        ),
      ),
    );
  }

  /// 图例用相同实色方点和简短数据类别，窄屏自动换行不挤日期格。
  Widget _markLegend(Color color, String label) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      Container(width: 6, height: 6, color: color),
      const SizedBox(width: 4),
      Text(label, style: Theme.of(context).textTheme.bodySmall),
    ],
  );

  /// 构建选中日期详情卡：农历与节日、法定节假日、黄历、当天课程、闹钟计划与读取错误。
  ///
  /// 空日、读取失败和权限风险都如实提示，不把已保存的计划误报成已经响铃。
  Widget _buildDay(List<CalendarAlarmPlan> plans) {
    final ThemeData theme = Theme.of(context);
    // 选中日的农历全称 + 节日/节气，读屏与详情都能看到完整说法。
    final LunarDate? lunar = toLunar(_selected);
    final DayHolidayInfo? selectedHoliday = holidayOn(_selected);
    // 所选日期当天各课程表的课程分组：按教学周、单双周与星期列计算。
    final List<({TableDoc doc, List<TodayScheduleEntry> entries})>
    selectedCourses = todayScheduleGroups(_tableDocs, _selected);
    final List<String> tags = <String>[
      if (lunar?.festival != null) lunar!.festival!, // 有农历节日才加入标签
      if (lunar?.solarTerm != null) lunar!.solarTerm!, // 有节气时追加节气标签
    ];
    final String lunarLine = lunar == null
        ? ''
        : '农历${lunar.fullLabel}${tags.isEmpty ? '' : ' · ${tags.join(' · ')}'}';
    final bool uncertain =
        !_alarms.permissions.canSchedule ||
        _alarms.error != null ||
        _alarms.warning != null;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    '${_selected.month} 月 ${_selected.day} 日 · 星期${_weekdayLabels[_selected.weekday - 1]}',
                    style: theme.textTheme.titleMedium,
                  ),
                ),
                IconButton(
                  tooltip: '刷新闹钟计划（不重新安排提醒）',
                  onPressed: _loading ? null : _readPlans,
                  icon: const Icon(Icons.refresh),
                ),
              ],
            ),
            if (_loading) const LinearProgressIndicator(minHeight: 2),
            // 选中那天的农历全称与节日，格子里的短标签在这里给出完整说法。
            if (lunarLine.isNotEmpty)
              Text(lunarLine, style: theme.textTheme.bodySmall),
            // 选中日为法定节假日或调休上班日时写明名称与「休/班」含义。
            if (selectedHoliday != null)
              Text(
                '${selectedHoliday.name} · ${selectedHoliday.isWorkday ? '调休上班（班）' : '法定放假（休）'}',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: selectedHoliday.isWorkday
                      ? Colors.deepOrange.shade700
                      : Colors.red.shade700,
                  fontWeight: FontWeight.w600,
                ),
              ),
            // 选中日的传统黄历：只读展示宜忌、冲煞、值神等，不写提醒也不影响闹钟计划。
            HuangliCard(date: _selected),
            // 所选日期当天课程：按课程表分组展示节次、课程名与地点；不写表不建提醒。
            const SizedBox(height: 6),
            Text('当天课程', style: theme.textTheme.titleSmall),
            if (selectedCourses.isEmpty) // 当天没有课程时给出明确空态
              Text(
                '所选日期没有课（可能是当天没有课程、尚未设置开学日期或还没有课程表）。',
                style: theme.textTheme.bodySmall,
              )
            else
              // 逐张有课的课程表列出当天课程与所在教学周。
              for (final ({TableDoc doc, List<TodayScheduleEntry> entries})
                  group
                  in selectedCourses)
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Text(
                    '${group.doc.name}'
                    '${scheduleWeekOf(group.doc, _selected) == null ? '' : '（第 ${scheduleWeekOf(group.doc, _selected)} 周）'}'
                    '：${group.entries.map((TodayScheduleEntry e) => '${e.periodLabel} ${e.name}${e.location.isEmpty ? '' : '（${e.location}）'}').join('、')}',
                    style: theme.textTheme.bodySmall,
                  ),
                ),
            if (_error != null) // 读取失败时显示错误原因，保留上次计划快照
              Text(
                _snapshot == null ? _error! : '以下为上次读取的计划，可能已变化。$_error',
                style: TextStyle(color: theme.colorScheme.error),
              ),
            const SizedBox(height: 8),
            if (_snapshot != null) ...<Widget>[
              // 有已保存计划快照时展示明细
              if (plans.isEmpty) // 当天没有计划时给出空态提示
                const Text('这天没有已安排的闹钟或稍后提醒。')
              else
                for (final CalendarAlarmPlan plan in plans)
                  _planTile(plan), // 逐条展示当天闹钟计划
              if (uncertain && plans.isNotEmpty) // 权限或同步状态不确定时仅提示，不保证送达
                const Padding(
                  padding: EdgeInsets.only(top: 6),
                  child: Text('闹钟权限或同步状态需核对，列出的计划不代表一定会响铃。'),
                ),
            ] else if (_error == null) // 既无快照也无错误说明仍在读取
              const Text('正在读取闹钟计划…'),
            const SizedBox(height: 8),
            Text(
              '这里只看当前已安排的下一次和稍后提醒，不展开每周重复，也不新增提醒。',
              style: theme.textTheme.bodySmall,
            ),
            TextButton.icon(
              onPressed: widget.onOpenAlarms,
              icon: const Icon(Icons.alarm_outlined),
              label: const Text('去闹钟'),
            ),
          ],
        ),
      ),
    );
  }

  // 列表使用计划的当地区时间，稍后不冒用原闹钟设定的时刻。
  Widget _planTile(CalendarAlarmPlan plan) {
    String two(int value) => value.toString().padLeft(2, '0');
    final String time =
        '${two(plan.localTime.hour)}:${two(plan.localTime.minute)}';
    final String name = plan.alarm.label.isEmpty ? '闹钟' : plan.alarm.label;
    return ListTile(
      contentPadding: EdgeInsets.zero,
      leading: Icon(plan.snoozed ? Icons.snooze : Icons.alarm_outlined),
      title: Text('$time · $name'),
      subtitle: Text(plan.snoozed ? '稍后提醒' : '闹钟 · ${plan.alarm.repeatLabel}'),
    );
  }
  // #endregion
}

// #region 窄屏日期格与语义
const List<String> _weekdayLabels = <String>['一', '二', '三', '四', '五', '六', '日'];

// 选中用填色，今天另有描边，预留圆点行保持数字对齐；读屏可直接获知提醒数。
class _CalendarCell extends StatelessWidget {
  /// 构造：传入当天日期、是否今天、是否选中、计划条数、农历标签与点击回调。
  const _CalendarCell({
    required this.day,
    required this.today,
    required this.selected,
    required this.planCount,
    required this.memory,
    required this.lunarLabel,
    this.holidayLabel,
    this.holidayWork = false,
    this.holidayName,
    required this.onTap,
  });

  /// 该格对应的日期。
  final DateTime day;

  /// 是否为今天；今天的格子会多一层描边。
  final bool today;

  /// 是否为当前选中日；选中的格子用填色表示。
  final bool selected;

  /// 这一天有几条闹钟计划，用圆点行表示。
  final int planCount;
  final MemoryDayCounts memory;

  /// 农历短标签（节日／节气／初一）；没有时留空但保留行高。
  final String? lunarLabel;

  /// 法定节假日/调休徽标：「休」或「班」；空表示普通日期。
  final String? holidayLabel;

  /// 徽标是否为调休上班日（「班」）；用于决定徽标颜色。
  final bool holidayWork;

  /// 节日名称，仅用于读屏语义，不额外占用格子空间。
  final String? holidayName;

  /// 点击选择这一天的回调。
  final VoidCallback onTap;

  /// 单格布局：公历数字 + 农历短标签 + 有意选择保留的行高与提醒圆点。
  ///
  /// 无论有没有农历标签都保留那一行高度，
  /// 否则同一个月里有节日和没节日的格子高度不同，整行会参差不齐。
  /// 同时用 Semantics 把「几月几日、农历、是否今天、几条提醒」念给读屏。
  @override
  Widget build(BuildContext context) {
    final ColorScheme colors = Theme.of(context).colorScheme;
    final Color foreground = selected ? colors.onPrimary : colors.onSurface;
    // 整个格子作为一个读屏按钮：把日期、农历、是否今天、提醒条数合称一句。
    // selected 标记让读屏也念出「已选中」。
    return Semantics(
      label:
          '${day.year}年${day.month}月${day.day}日'
          '${lunarLabel == null ? '' : '，农历$lunarLabel'}'
          '${holidayName == null ? '' : '，${holidayWork ? '调休上班' : '法定放假'}：$holidayName'}'
          '${today ? '，今天' : ''}，$planCount 条闹钟计划，${memory.label}',
      selected: selected,
      button: true,
      child: Material(
        // 选中用主色填底；未选中用低容器色（与周围卡片区分开）。
        color: selected ? colors.primary : colors.surfaceContainerLow,
        clipBehavior: Clip.antiAlias,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(10),
          // 今天加一圈描边：即使没选中也要能一眼认出「今天」。
          side: today
              ? BorderSide(
                  color: selected ? colors.onPrimary : colors.primary,
                  width: 2,
                )
              : BorderSide.none,
        ),
        child: InkWell(
          onTap: onTap,
          // 语义已经在外层给全了，里面的数字与标签不重复朗读。
          child: ExcludeSemantics(
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: <Widget>[
                  // 公历日期 + 节假日/调休小徽标：选中或今天用粗体，徽标用红/橙区分休与班。
                  Flexible(
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          Text(
                            '${day.day}',
                            style: Theme.of(context).textTheme.bodyLarge
                                ?.copyWith(
                                  color: foreground,
                                  fontWeight: today || selected
                                      ? FontWeight.w700
                                      : null,
                                ),
                          ),
                          // 只有法定节假日或调休上班日才显示徽标，普通日期不占额外空间。
                          if (holidayLabel != null)
                            Container(
                              margin: const EdgeInsets.only(left: 2),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 2,
                                vertical: 1,
                              ),
                              decoration: BoxDecoration(
                                color: holidayWork
                                    ? Colors.deepOrange.shade400
                                    : Colors.red.shade400,
                                borderRadius: BorderRadius.circular(3),
                              ),
                              child: Text(
                                holidayLabel!,
                                textScaler: TextScaler.noScaling,
                                style: const TextStyle(
                                  fontSize: 8,
                                  height: 1,
                                  color: Colors.white,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                  // 农历行固定占位：每个日子都有农历短标签，行高统一不跳动。
                  SizedBox(
                    height: 12,
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        lunarLabel ?? '',
                        textScaler: TextScaler.noScaling,
                        style: TextStyle(
                          fontSize: 9.5,
                          height: 1,
                          color: selected
                              ? foreground.withValues(alpha: 0.85)
                              : colors.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ),
                  // 提醒圆点：当天有计划才画；选中的格子里用反色保证可见。
                  SizedBox(
                    height: 6,
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        // 每类只占一格，数量变化不把月历撑宽；语义保留实际笔数。
                        for (final mark in [
                          (planCount > 0, colors.tertiary),
                          (memory.signs > 0, colors.secondary),
                          (memory.values > 0, Colors.teal),
                          (memory.events > 0, Colors.pink),
                        ])
                          Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 1),
                            child: Container(
                              width: 4,
                              height: 4,
                              color: mark.$1
                                  ? (selected ? colors.onPrimary : mark.$2)
                                  : Colors.transparent,
                            ),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
// #endregion
