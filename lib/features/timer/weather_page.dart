// ─────────────────────────────────────────────────────────────
// 文件：lib/features/timer/weather_page.dart
// 职责：时间工具「天气」独立标签页，展示当前天气、未来 24 小时与 8 天预报及单日逐小时详情。
// 对外入口：WeatherPage（嵌入 TimerPage 的 TabBarView，active 标记当前是否处于该标签）。
// 取舍：复用 WeatherService 与原有 weather_place 偏好，不新增数据库表或权限；
//       城市只来自手动搜索或用户主动点击定位；网络失败保留旧快照并提供重试。
// ─────────────────────────────────────────────────────────────

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'timer_prefs.dart';
import 'weather_service.dart';

/// 天气标签页：只负责界面展示与城市偏好读写，数据源为 Open-Meteo 免费接口。
class WeatherPage extends StatefulWidget {
  /// 创建天气页；外层传入 active 用于切回该标签时按需刷新。
  const WeatherPage({super.key, required this.active});

  /// 当前是否处于天气标签，避免不可见时重复请求网络。
  final bool active;

  /// 创建页面状态，天气快照与城市选择都保存在 State 中以便跨标签保留。
  @override
  State<WeatherPage> createState() => _WeatherPageState();
}

class _WeatherPageState extends State<WeatherPage>
    with AutomaticKeepAliveClientMixin<WeatherPage> {
  // 与旧日历天气卡共用同一偏好键，用户已选城市无缝沿用。
  static const String _placePrefKey = 'weather_place';
  // 两次自动刷新的最小间隔，避免来回切标签频繁请求接口。
  static const Duration _autoRefreshInterval = Duration(minutes: 20);

  WeatherPlace? _place;
  List<WeatherDay> _days = const <WeatherDay>[];
  List<WeatherHour> _hours = const <WeatherHour>[];
  bool _loading = false;
  String? _error;
  DateTime? _updatedAt;
  // 当前展开逐小时详情的日期（归一化零点），null 表示全部收起。
  DateTime? _expandedDay;

  // 切走再切回保留展开状态和滚动位置。
  @override
  bool get wantKeepAlive => true;

  /// 首次进入恢复已保存城市并拉取预报；没有城市时只展示选城引导。
  @override
  void initState() {
    super.initState();
    unawaited(_restorePlace());
  }

  /// 从非激活切回天气标签且数据超过刷新间隔时静默补一次刷新。
  @override
  void didUpdateWidget(covariant WeatherPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.active && !oldWidget.active && _place != null) {
      final DateTime? updated = _updatedAt;
      if (updated == null ||
          DateTime.now().difference(updated) >= _autoRefreshInterval) {
        unawaited(_loadForecast());
      }
    }
  }

  /// 读取 timer_prefs 中保存的城市字符串，解析成功后再触发网络加载。
  Future<void> _restorePlace() async {
    try {
      final String? raw = await TimerPrefsRepository.read(_placePrefKey);
      // 首次使用未选城市属于正常状态，直接返回由界面展示引导。
      if (raw == null || raw.isEmpty) return;
      final List<String> parts = raw.split('|');
      // 格式不完整或经纬度损坏时不抛给上层，按未选城市处理。
      if (parts.length < 3) return;
      final double? lat = double.tryParse(parts[1]);
      final double? lng = double.tryParse(parts[2]);
      if (lat == null || lng == null) return;
      final WeatherPlace place = WeatherPlace(
        name: parts[0],
        latitude: lat,
        longitude: lng,
        region: parts.length > 3 ? parts[3] : '',
      );
      if (!mounted) return;
      setState(() => _place = place);
      if (widget.active) await _loadForecast();
    } catch (_) {
      // 偏好库读取失败不阻塞天气页，用户仍可手动搜索城市。
      if (mounted) setState(() => _error = '城市偏好读取失败，可重新搜索城市');
    }
  }

  /// 拉取逐日与逐小时预报；进行中重复调用直接忽略，防止并发覆盖状态。
  Future<void> _loadForecast() async {
    final WeatherPlace? place = _place;
    if (place == null || _loading || !mounted) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final List<WeatherDay> days = await WeatherService.forecast(place);
      final List<WeatherHour> hours = await WeatherService.hourly(place);
      if (!mounted) return;
      setState(() {
        _days = days;
        _hours = hours;
        _updatedAt = DateTime.now();
      });
    } catch (_) {
      // 请求失败保留已有快照；错误条提供手动重试。
      if (mounted) setState(() => _error = '天气获取失败，请检查网络后重试');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  /// 把用户选定的城市写入偏好并立即加载预报。
  Future<void> _applyPlace(WeatherPlace selected) async {
    final String value =
        '${selected.name}|${selected.latitude}|${selected.longitude}|${selected.region}';
    try {
      await TimerPrefsRepository.write(_placePrefKey, value);
    } catch (_) {
      // 偏好落库失败只影响下次记忆，本次仍正常展示所选城市。
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('城市保存失败，本次仍可查看天气')));
      }
    }
    if (!mounted) return;
    setState(() {
      _place = selected;
      _expandedDay = null;
    });
    await _loadForecast();
  }

  /// 弹出搜索对话框，用户点选候选城市后立即应用。
  Future<void> _chooseWeatherPlace() async {
    // 输入控制器由弹窗自身 State 持有并在卸载时销毁，不在 showDialog future 完成时
    // （退场动画与键盘收起动画尚未结束）提前销毁，避免 TextField 访问已销毁控制器。
    final WeatherPlace? selected = await showDialog<WeatherPlace>(
      context: context,
      builder: (BuildContext dialogContext) => const _CitySearchDialog(),
    );
    // 用户已离开天气页或取消选择时不写偏好、不发请求。
    if (!mounted || selected == null) return;
    await _applyPlace(selected);
  }

  /// 用户主动点击定位按钮时调用原生通道读取设备坐标，拒绝授权则提示手动选城。
  Future<void> _useDeviceLocation() async {
    if (_loading) return;
    setState(() => _loading = true);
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
      if (!mounted) return;
      setState(() => _loading = false);
      await _applyPlace(place);
    } catch (_) {
      if (!mounted) return;
      setState(() => _loading = false);
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('定位失败或未授权，可手动搜索城市')));
    }
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final ThemeData theme = Theme.of(context);
    // 支持下拉刷新；未选城市时下拉为空操作。
    return RefreshIndicator(
      onRefresh: _place == null ? () async {} : _loadForecast,
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 640),
          child: ListView(
            physics: const AlwaysScrollableScrollPhysics(),
            padding: const EdgeInsets.fromLTRB(12, 12, 12, 24),
            children: <Widget>[
              _buildCityBar(theme),
              const SizedBox(height: 10),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: _buildErrorBanner(theme),
                ),
              if (_place == null)
                _buildEmptyGuide(theme)
              else ...<Widget>[
                if (_loading && _days.isEmpty)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 48),
                    child: Center(child: CircularProgressIndicator()),
                  )
                else ...<Widget>[
                  _buildHeroCard(theme),
                  const SizedBox(height: 12),
                  _buildHourlyCard(theme),
                  const SizedBox(height: 12),
                  _buildDailyCard(theme),
                ],
              ],
              const SizedBox(height: 14),
              Text(
                '天气数据：Open-Meteo · 非商业免费服务',
                textAlign: TextAlign.center,
                style: theme.textTheme.bodySmall,
              ),
            ],
          ),
        ),
      ),
    );
  }

  // 顶部城市操作条：显示当前城市与行政区，右侧提供换城市、定位和刷新入口。
  Widget _buildCityBar(ThemeData theme) {
    final WeatherPlace? place = _place;
    return Row(
      children: <Widget>[
        Expanded(
          child: InkWell(
            borderRadius: BorderRadius.circular(8),
            onTap: _chooseWeatherPlace,
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Row(
                    children: <Widget>[
                      const Icon(Icons.location_on_outlined, size: 20),
                      const SizedBox(width: 4),
                      Flexible(
                        child: Text(
                          place?.name ?? '选择城市',
                          style: theme.textTheme.titleLarge,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      const Icon(Icons.arrow_drop_down),
                    ],
                  ),
                  if (place != null && place.region.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(left: 24),
                      child: Text(
                        place.region,
                        style: theme.textTheme.bodySmall,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
        IconButton(
          tooltip: '搜索城市',
          onPressed: _chooseWeatherPlace,
          icon: const Icon(Icons.search),
        ),
        IconButton(
          tooltip: '使用当前位置',
          onPressed: _loading ? null : _useDeviceLocation,
          icon: const Icon(Icons.my_location),
        ),
        IconButton(
          tooltip: '刷新天气',
          onPressed: _place == null || _loading ? null : _loadForecast,
          icon: const Icon(Icons.refresh),
        ),
      ],
    );
  }

  // 错误提示条：不遮挡旧数据，附一键重试按钮。
  Widget _buildErrorBanner(ThemeData theme) {
    return MaterialBanner(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      content: Text(_error!),
      leading: Icon(Icons.cloud_off_outlined, color: theme.colorScheme.error),
      actions: <Widget>[
        TextButton(
          onPressed: _loading ? null : _loadForecast,
          child: const Text('重试'),
        ),
      ],
    );
  }

  // 未选城市空态：解释数据来源并给出搜索与定位两个入口。
  Widget _buildEmptyGuide(ThemeData theme) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 32),
        child: Column(
          children: <Widget>[
            Icon(
              Icons.wb_sunny_outlined,
              size: 56,
              color: theme.colorScheme.primary,
            ),
            const SizedBox(height: 12),
            Text('查看未来 8 天天气', style: theme.textTheme.titleMedium),
            const SizedBox(height: 8),
            Text(
              '搜索城市或主动使用当前位置，查看逐小时气温、降水与 8 天趋势。',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyMedium,
            ),
            const SizedBox(height: 18),
            Wrap(
              spacing: 12,
              runSpacing: 8,
              alignment: WrapAlignment.center,
              children: <Widget>[
                FilledButton.icon(
                  onPressed: _chooseWeatherPlace,
                  icon: const Icon(Icons.search),
                  label: const Text('搜索城市'),
                ),
                FilledButton.tonalIcon(
                  onPressed: _loading ? null : _useDeviceLocation,
                  icon: const Icon(Icons.my_location),
                  label: const Text('使用当前位置'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  // 找到当前整点对应的逐小时记录，找不到时退回第一条当天记录或 null。
  WeatherHour? _currentHour(DateTime now) {
    for (final WeatherHour hour in _hours) {
      if (hour.time.year == now.year &&
          hour.time.month == now.month &&
          hour.time.day == now.day &&
          hour.time.hour == now.hour) {
        return hour;
      }
    }
    return null;
  }

  // 当前天气主卡：渐变天空底色 + 大温度 + 高低温 + 当前小时风况与降水概率。
  Widget _buildHeroCard(ThemeData theme) {
    final DateTime now = DateTime.now();
    final WeatherDay? today = _dayFor(now);
    final WeatherHour? current = _currentHour(now);
    final int temp = (current?.temperature ?? today?.maximum ?? 0).round();
    final String desc = weatherDescription(current?.code ?? today?.code ?? 0);
    final DateTime? updated = _updatedAt;
    final String updatedText = updated == null
        ? ''
        : '更新于 ${updated.hour.toString().padLeft(2, '0')}:${updated.minute.toString().padLeft(2, '0')}';
    return Card(
      clipBehavior: Clip.antiAlias,
      child: Container(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: <Color>[
              const Color(0xFF4A90E2).withValues(alpha: 0.92),
              const Color(0xFF7BB8F5).withValues(alpha: 0.85),
            ],
          ),
        ),
        padding: const EdgeInsets.all(20),
        child: DefaultTextStyle(
          style: theme.textTheme.bodyMedium!.copyWith(color: Colors.white),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(
                          _place?.name ?? '',
                          style: theme.textTheme.titleLarge?.copyWith(
                            color: Colors.white,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        Text(
                          desc,
                          style: theme.textTheme.titleMedium?.copyWith(
                            color: Colors.white,
                          ),
                        ),
                      ],
                    ),
                  ),
                  Icon(
                    weatherIcon(current?.code ?? today?.code ?? 0),
                    size: 52,
                    color: Colors.white,
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Text(
                '$temp°',
                style: theme.textTheme.displayLarge?.copyWith(
                  color: Colors.white,
                  fontSize: 64,
                  fontWeight: FontWeight.w300,
                  height: 1.05,
                ),
              ),
              const SizedBox(height: 8),
              if (today != null)
                Text(
                  '最高 ${today.maximum.round()}°  /  最低 ${today.minimum.round()}°',
                  style: theme.textTheme.titleSmall?.copyWith(
                    color: Colors.white,
                  ),
                ),
              const SizedBox(height: 10),
              Wrap(
                spacing: 14,
                runSpacing: 6,
                children: <Widget>[
                  if (current != null) ...<Widget>[
                    _heroMeta(
                      Icons.water_drop_outlined,
                      '降水 ${current.precipitationProbability}%',
                    ),
                    _heroMeta(
                      Icons.air,
                      '风 ${current.windSpeed.toStringAsFixed(0)} km/h · ${windDirectionLabel(current.windDirection)}',
                    ),
                  ],
                  if (updatedText.isNotEmpty)
                    _heroMeta(
                      Icons.schedule,
                      updatedText.replaceFirst('更新于 ', '更新 '),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  // 主卡底部小图标说明项。
  Widget _heroMeta(IconData icon, String text) => Row(
    mainAxisSize: MainAxisSize.min,
    children: <Widget>[
      Icon(icon, size: 15, color: Colors.white70),
      const SizedBox(width: 4),
      Text(text, style: const TextStyle(color: Colors.white, fontSize: 12)),
    ],
  );

  // 未来 24 小时横向滚动卡片：从当前整点开始依次展示气温、天气与降水概率。
  Widget _buildHourlyCard(ThemeData theme) {
    final List<WeatherHour> upcoming = _nextHours(24);
    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text('逐小时预报', style: theme.textTheme.titleSmall),
            const SizedBox(height: 10),
            if (upcoming.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Text(
                  _loading ? '正在加载逐小时数据…' : '暂无逐小时数据',
                  style: theme.textTheme.bodySmall,
                ),
              )
            else
              SizedBox(
                height: 108,
                child: ListView.separated(
                  scrollDirection: Axis.horizontal,
                  itemCount: upcoming.length,
                  separatorBuilder: (_, _) => const SizedBox(width: 6),
                  itemBuilder: (BuildContext context, int index) {
                    final WeatherHour hour = upcoming[index];
                    final bool isNow = index == 0;
                    return Container(
                      width: 64,
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      decoration: BoxDecoration(
                        color: isNow
                            ? theme.colorScheme.primaryContainer.withValues(
                                alpha: 0.55,
                              )
                            : theme.colorScheme.surfaceContainerHighest
                                  .withValues(alpha: 0.4),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: <Widget>[
                          Text(
                            isNow
                                ? '现在'
                                : '${hour.time.hour.toString().padLeft(2, '0')}:00',
                            style: theme.textTheme.labelMedium,
                          ),
                          Icon(
                            weatherIcon(hour.code),
                            size: 24,
                            color: theme.colorScheme.primary,
                          ),
                          Text(
                            '${hour.temperature.round()}°',
                            style: theme.textTheme.titleSmall,
                          ),
                          Text(
                            '降水 ${hour.precipitationProbability}%',
                            style: theme.textTheme.labelSmall?.copyWith(
                              fontSize: 10,
                            ),
                          ),
                        ],
                      ),
                    );
                  },
                ),
              ),
          ],
        ),
      ),
    );
  }

  // 8 天预报卡片：统一按整段预报的最低/最高温绘制温度区间条，点击展开当日逐小时详情。
  Widget _buildDailyCard(ThemeData theme) {
    final double overallMin = _days.isEmpty
        ? 0
        : _days
              .map((WeatherDay d) => d.minimum)
              .reduce((double a, double b) => a < b ? a : b);
    final double overallMax = _days.isEmpty
        ? 1
        : _days
              .map((WeatherDay d) => d.maximum)
              .reduce((double a, double b) => a > b ? a : b);
    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 12, 8, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.only(left: 4, bottom: 4),
              child: Text('8 天天气预报', style: theme.textTheme.titleSmall),
            ),
            for (int i = 0; i < _days.length; i++) ...<Widget>[
              if (i > 0) const Divider(height: 1),
              _buildDayTile(theme, _days[i], overallMin, overallMax),
            ],
          ],
        ),
      ),
    );
  }

  // 单日行与展开区：展开时按小时网格展示该日 24 小时指标。
  Widget _buildDayTile(
    ThemeData theme,
    WeatherDay day,
    double overallMin,
    double overallMax,
  ) {
    final DateTime dayKey = DateTime(
      day.date.year,
      day.date.month,
      day.date.day,
    );
    final bool expanded = _expandedDay == dayKey;
    final List<WeatherHour> dayHours = _hoursForDay(day.date);
    final double span = (overallMax - overallMin) <= 0
        ? 1
        : (overallMax - overallMin);
    final double leftRatio = ((day.minimum - overallMin) / span).clamp(
      0.0,
      1.0,
    );
    final double widthRatio = ((day.maximum - day.minimum) / span).clamp(
      0.08,
      1.0,
    );
    return Column(
      children: <Widget>[
        InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: () {
            // 同一行再次点击收起，切换其他日期自动收起旧行。
            setState(() => _expandedDay = expanded ? null : dayKey);
          },
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 10),
            child: Row(
              children: <Widget>[
                SizedBox(
                  width: 58,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        _weekdayLabel(day.date),
                        style: theme.textTheme.titleSmall,
                      ),
                      Text(
                        '${day.date.month}/${day.date.day}',
                        style: theme.textTheme.labelSmall,
                      ),
                    ],
                  ),
                ),
                Expanded(
                  flex: 4,
                  child: Row(
                    children: <Widget>[
                      Icon(
                        weatherIcon(day.code),
                        size: 20,
                        color: theme.colorScheme.primary,
                      ),
                      const SizedBox(width: 4),
                      Flexible(
                        child: Text(
                          weatherDescription(day.code),
                          style: theme.textTheme.bodySmall,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                  ),
                ),
                Text(
                  '${day.minimum.round()}°',
                  style: theme.textTheme.bodyMedium,
                ),
                const SizedBox(width: 8),
                Expanded(
                  flex: 3,
                  child: LayoutBuilder(
                    builder: (BuildContext context, BoxConstraints limits) {
                      final double trackW = limits.maxWidth;
                      final double barW = (trackW * widthRatio).clamp(
                        12.0,
                        trackW,
                      );
                      final double maxLeft = trackW - barW < 0
                          ? 0
                          : trackW - barW;
                      final double left = (trackW * leftRatio).clamp(
                        0.0,
                        maxLeft,
                      );
                      return SizedBox(
                        height: 6,
                        child: Stack(
                          children: <Widget>[
                            Container(
                              decoration: BoxDecoration(
                                color:
                                    theme.colorScheme.surfaceContainerHighest,
                                borderRadius: BorderRadius.circular(3),
                              ),
                            ),
                            Positioned(
                              left: left,
                              width: barW,
                              top: 0,
                              bottom: 0,
                              child: Container(
                                decoration: BoxDecoration(
                                  gradient: const LinearGradient(
                                    colors: <Color>[
                                      Color(0xFF64B5F6),
                                      Color(0xFFFFB74D),
                                    ],
                                  ),
                                  borderRadius: BorderRadius.circular(3),
                                ),
                              ),
                            ),
                          ],
                        ),
                      );
                    },
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  '${day.maximum.round()}°',
                  style: theme.textTheme.bodyMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                Icon(
                  expanded ? Icons.expand_less : Icons.expand_more,
                  size: 20,
                ),
              ],
            ),
          ),
        ),
        if (expanded)
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 0, 8, 12),
            child: dayHours.isEmpty
                ? const Text('该日逐小时数据暂缺')
                : Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: <Widget>[
                      for (final WeatherHour hour in dayHours)
                        Container(
                          width: 82,
                          padding: const EdgeInsets.symmetric(
                            vertical: 6,
                            horizontal: 4,
                          ),
                          decoration: BoxDecoration(
                            color: theme.colorScheme.surfaceContainerHighest
                                .withValues(alpha: 0.45),
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: Column(
                            children: <Widget>[
                              Text(
                                '${hour.time.hour.toString().padLeft(2, '0')}:00',
                                style: theme.textTheme.labelMedium,
                              ),
                              const SizedBox(height: 2),
                              Row(
                                mainAxisAlignment: MainAxisAlignment.center,
                                children: <Widget>[
                                  Icon(
                                    weatherIcon(hour.code),
                                    size: 15,
                                    color: theme.colorScheme.primary,
                                  ),
                                  const SizedBox(width: 3),
                                  Text(
                                    '${hour.temperature.round()}°',
                                    style: theme.textTheme.labelLarge,
                                  ),
                                ],
                              ),
                              Text(
                                '降水 ${hour.precipitationProbability}%',
                                style: theme.textTheme.labelSmall?.copyWith(
                                  fontSize: 10,
                                ),
                              ),
                              Text(
                                '风 ${hour.windSpeed.toStringAsFixed(0)}km/h',
                                style: theme.textTheme.labelSmall?.copyWith(
                                  fontSize: 10,
                                ),
                              ),
                            ],
                          ),
                        ),
                    ],
                  ),
          ),
      ],
    );
  }

  // 查找指定自然日对应的逐日预报。
  WeatherDay? _dayFor(DateTime date) {
    for (final WeatherDay day in _days) {
      if (day.date.year == date.year &&
          day.date.month == date.month &&
          day.date.day == date.day) {
        return day;
      }
    }
    return null;
  }

  // 从当前整点起截取最多 count 条逐小时记录；不足时返回剩余条数。
  List<WeatherHour> _nextHours(int count) {
    final DateTime now = DateTime.now();
    final DateTime currentHourStart = DateTime(
      now.year,
      now.month,
      now.day,
      now.hour,
    );
    final int startIndex = _hours.indexWhere(
      (WeatherHour hour) => !hour.time.isBefore(currentHourStart),
    );
    if (_hours.isEmpty) return const <WeatherHour>[];
    final int effectiveStart = startIndex < 0 ? 0 : startIndex;
    final int end = (effectiveStart + count) > _hours.length
        ? _hours.length
        : effectiveStart + count;
    return _hours.sublist(effectiveStart, end);
  }

  // 筛选某一天的全部逐小时记录。
  List<WeatherHour> _hoursForDay(DateTime date) => _hours
      .where(
        (WeatherHour hour) =>
            hour.time.year == date.year &&
            hour.time.month == date.month &&
            hour.time.day == date.day,
      )
      .toList(growable: false);
}

/// 城市搜索弹窗：自带输入控制器与搜索状态，生命周期完全跟随弹窗组件卸载。
class _CitySearchDialog extends StatefulWidget {
  /// 创建弹窗，无外部参数，结果通过 Navigator.pop 返回选中的城市。
  const _CitySearchDialog();

  /// 创建弹窗状态。
  @override
  State<_CitySearchDialog> createState() => _CitySearchDialogState();
}

class _CitySearchDialogState extends State<_CitySearchDialog> {
  // 控制器作为 State 字段，保证 dispose 时 TextField 已经完成卸载清理。
  final TextEditingController _query = TextEditingController();
  // 最近一次搜索命中的城市候选列表；未搜索或新查询开始时沿用旧列表。
  List<WeatherPlace> _found = const <WeatherPlace>[];
  // 输入为空、无匹配或网络失败时的提示文案；正常搜索前清空。
  String? _error;
  // 是否正在请求城市搜索接口；用于防重入和禁用搜索按钮。
  bool _searching = false;

  /// 在 State 自身销毁阶段释放控制器，替代此前在 showDialog 返回后立刻销毁的写法。
  @override
  void dispose() {
    _query.dispose();
    super.dispose();
  }

  /// 调用城市搜索接口更新候选列表；搜索中防重入，离页后丢弃迟到响应。
  Future<void> _search() async {
    // 正在搜索或弹窗已卸载时直接忽略重复触发，避免并发覆盖候选结果。
    if (_searching || !mounted) return;
    final String keyword = _query.text.trim();
    // 空关键词不发请求，只在弹窗内提示补全输入。
    if (keyword.isEmpty) {
      setState(() => _error = '请输入城市名称');
      return;
    }
    setState(() {
      _searching = true;
      _error = null;
    });
    try {
      final List<WeatherPlace> result = await WeatherService.search(keyword);
      // 等待网络期间用户可能已点取消关闭弹窗，离页则不再 setState。
      if (!mounted) return;
      setState(() {
        _found = result;
        // 请求成功但无结果时也给出明确提示，而不是留下空白列表。
        _error = result.isEmpty ? '没有匹配城市，换个关键词试试' : null;
      });
    } catch (_) {
      // 网络或接口异常只在弹窗仍存在时更新错误提示。
      if (mounted) setState(() => _error = '搜索失败，请检查网络后重试');
    } finally {
      // 弹窗仍存在才恢复按钮与进度条状态。
      if (mounted) setState(() => _searching = false);
    }
  }

  /// 构建搜索输入、错误提示、加载进度与候选城市列表，以及取消/搜索按钮。
  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('选择天气城市'),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              TextField(
                controller: _query,
                textInputAction: TextInputAction.search,
                decoration: const InputDecoration(labelText: '城市名（如 北京、上海）'),
                // 键盘提交即触发搜索；搜索中防重入，与「搜索」按钮行为一致。
                onSubmitted: (_) {
                  if (!_searching) unawaited(_search());
                },
              ),
              // 有错误文案时在输入框下方红字提示，不打断当前输入。
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                    _error!,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                ),
              // 请求进行中展示细进度条提示正在联网搜索。
              if (_searching)
                const Padding(
                  padding: EdgeInsets.only(top: 12),
                  child: LinearProgressIndicator(minHeight: 2),
                ),
              // 逐条渲染候选城市，点击即把该城市 pop 回天气页应用。
              for (final WeatherPlace place in _found)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.location_city_outlined),
                  title: Text(place.name),
                  // 无省州等上级地区信息时不显示副标题。
                  subtitle: place.region.isEmpty ? null : Text(place.region),
                  onTap: () => Navigator.pop(context, place),
                ),
            ],
          ),
        ),
      ),
      actions: <Widget>[
        TextButton(
          // 用户取消时返回 null，_chooseWeatherPlace 收到 null 不做任何写入。
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          // 搜索中禁用按钮，未搜索时可点击发起查询。
          onPressed: _searching ? null : () => unawaited(_search()),
          child: const Text('搜索'),
        ),
      ],
    );
  }
}

/// 将 WMO 天气代码映射为直观的 Material 图标。
IconData weatherIcon(int code) {
  if (code == 0) return Icons.wb_sunny_outlined;
  if (code == 1 || code == 2) return Icons.wb_cloudy_outlined;
  if (code == 3) return Icons.cloud_outlined;
  if (code == 45 || code == 48) return Icons.blur_on;
  if (code >= 51 && code <= 57) return Icons.water_drop_outlined;
  if (code >= 61 && code <= 67 || code >= 80 && code <= 82) {
    return Icons.umbrella_outlined;
  }
  if (code >= 71 && code <= 77 || code == 85 || code == 86) {
    return Icons.ac_unit;
  }
  if (code >= 95) return Icons.bolt;
  return Icons.cloud_outlined;
}

/// 把角度风向转换为中文方位，便于阅读。
String windDirectionLabel(int degrees) {
  const List<String> labels = <String>[
    '北风',
    '东北风',
    '东风',
    '东南风',
    '南风',
    '西南风',
    '西风',
    '西北风',
  ];
  final int index = ((degrees % 360) + 22) ~/ 45 % 8;
  return labels[index];
}

// 星期短文案：今天与明天直接显示口语，其余显示周几。
String _weekdayLabel(DateTime date) {
  final DateTime now = DateTime.now();
  final DateTime today = DateTime(now.year, now.month, now.day);
  final DateTime target = DateTime(date.year, date.month, date.day);
  final int diff = target.difference(today).inDays;
  if (diff == 0) return '今天';
  if (diff == 1) return '明天';
  const List<String> names = <String>['周一', '周二', '周三', '周四', '周五', '周六', '周日'];
  return names[date.weekday - 1];
}
