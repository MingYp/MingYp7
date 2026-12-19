// ─────────────────────────────────────────────────────────────
// 文件：lib/features/timer/world_clock_page.dart
// 职责：世界时钟页：显示本机时间与常用城市的当前时间、日期、UTC 偏移与日期差。
// 对外入口：WorldClockPage。
// 取舍：每秒刷新一次界面时钟，离开页面立即停表；不读取定位、不联网，
//       城市按 IANA 时区规则换算，自动处理夏令时。
// ─────────────────────────────────────────────────────────────

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_timezone/flutter_timezone.dart';
import 'package:timezone/timezone.dart' as tz;

import '../../platform/notification_timezones.dart';
import 'world_clock_domain.dart';

// #region 页面
/// 世界时钟页。
class WorldClockPage extends StatefulWidget {
  /// 构造：页面无外部参数，本机时区与当前时刻由本页状态持有。
  const WorldClockPage({super.key});

  /// 创建世界时钟状态，先载入时区库并读取设备时区。
  @override
  State<WorldClockPage> createState() => _WorldClockPageState();
}

/// 世界时钟页的状态：当前 UTC 时刻、设备时区标识与每秒刷新计时器。
class _WorldClockPageState extends State<WorldClockPage> {
  DateTime _nowUtc = DateTime.now().toUtc();
  String _deviceZoneId = 'Asia/Shanghai';
  bool _zoneError = false;
  Timer? _ticker;

  /// 页面创建时载入时区库、读取设备时区并启动每秒刷新。
  @override
  void initState() {
    super.initState();
    ensureNotificationTimezones();
    _loadDeviceZone();
    // 只刷新界面时间，不写数据库也不触发任何提醒。
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      // 页面销毁后不再刷新已释放的 State。
      if (mounted) setState(() => _nowUtc = DateTime.now().toUtc());
    });
  }

  /// 释放每秒刷新计时器；离开页面后不再持有回调与 State。
  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }

  /// 读取设备当前 IANA 时区；失败时保留默认北京时间并提示用户。
  Future<void> _loadDeviceZone() async {
    // 时区插件不可用时保留默认北京时间并提示用户。
    try {
      final TimezoneInfo info = await FlutterTimezone.getLocalTimezone();
      // 读取期间页面可能已关闭，此时不再更新 State。
      if (!mounted) return;
      // 读取成功后更新设备时区并清除降级提示。
      setState(() {
        _deviceZoneId = info.identifier;
        _zoneError = false;
      });
    } catch (_) {
      // 时区插件不可用时仍可显示世界时间，但提示本机时间按北京时间显示。
      if (!mounted) return;
      // 标记时区读取失败，让页面显示降级说明。
      setState(() => _zoneError = true);
    }
  }

  /// 按设备时区计算当前时刻；时区标识无效时返回 null 由页面提示。
  tz.TZDateTime? _deviceTime() {
    // 时区标识无效时返回 null，由页面显示「时区不可用」。
    try {
      return tz.TZDateTime.from(_nowUtc, tz.getLocation(_deviceZoneId));
    // 捕获无效时区异常并转为 null，不把错误时间显示给用户。
    } catch (_) {
      return null;
    }
  }

  /// 页面布局：本机时间卡片 + 常用城市时间列表 + 口径说明。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final tz.TZDateTime? device = _deviceTime();
    return Scaffold(
      appBar: AppBar(title: const Text('世界时钟')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: <Widget>[
          Card(
            margin: const EdgeInsets.only(bottom: 12),
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    '本机时间',
                    style: theme.textTheme.labelLarge?.copyWith(
                      color: theme.colorScheme.primary,
                    ),
                  ),
                  const SizedBox(height: 6),
                  SelectableText(
                    device == null ? '时区不可用' : formatClockTime(device),
                    style: theme.textTheme.headlineMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                      fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    device == null
                        ? '无法读取本机时区'
                        : '${formatClockDate(device)} · ${formatUtcOffset(device.timeZoneOffset)} · $_deviceZoneId',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                  // 只有时区读取失败时才显示降级说明，正常情况下不占位置。
                  if (_zoneError) ...<Widget>[
                    const SizedBox(height: 6),
                    Text(
                      '无法读取设备时区，本机时间与日期差暂按北京时间（Asia/Shanghai）计算。',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.error,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          Card(
            margin: const EdgeInsets.only(bottom: 12),
            child: Column(
              children: <Widget>[
                // 每个城市一行：名称、UTC 偏移、当地日期差与当前时分秒。
                for (int index = 0; index < worldCities.length; index++) ...<Widget>[
                  // 相邻城市之间加细分隔线，保持列表清晰。
                  if (index > 0) const Divider(height: 1),
                  _cityTile(context, worldCities[index]),
                ],
              ],
            ),
          ),
          Text(
            '时间按 IANA 时区规则换算，自动考虑夏令时；城市为固定常用清单，不读取定位、不联网。'
            '“日期 +1 天”表示该城市日期比本机日期晚一天。',
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }

  /// 构建一个城市的时间行；时区数据不可用时给出明确提示。
  Widget _cityTile(BuildContext context, WorldCity city) {
    final ThemeData theme = Theme.of(context);
    final WorldClockSnapshot? snapshot = worldClockFor(
      city,
      _nowUtc,
      deviceZoneId: _deviceZoneId,
    );
    // 时区库缺失或标识无效时只显示城市名与提示，不显示错误时间。
    if (snapshot == null) {
      return ListTile(title: Text(city.name), subtitle: const Text('时区数据不可用'));
    }
    return ListTile(
      title: Row(
        children: <Widget>[
          Text(city.name, style: theme.textTheme.titleMedium),
          // 日期与本机不同时追加一个小标签，避免用户看错“今天还是明天”。
          if (snapshot.dayDifference != 0) ...<Widget>[
            const SizedBox(width: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
              decoration: BoxDecoration(
                color: theme.colorScheme.tertiaryContainer,
                borderRadius: BorderRadius.circular(6),
              ),
              child: Text(
                snapshot.dayLabel,
                style: theme.textTheme.labelSmall?.copyWith(
                  color: theme.colorScheme.onTertiaryContainer,
                ),
              ),
            ),
          ],
        ],
      ),
      subtitle: Text(snapshot.offsetLabel),
      trailing: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.end,
        children: <Widget>[
          Text(
            snapshot.timeLabel,
            style: theme.textTheme.titleLarge?.copyWith(
              fontWeight: FontWeight.w700,
              fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
            ),
          ),
          Text(
            snapshot.dateLabel,
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}
// #endregion
