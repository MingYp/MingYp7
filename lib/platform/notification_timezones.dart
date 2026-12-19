// ─────────────────────────────────────────────────────────────
// 职责：为提醒调度按需载入已有完整时区库，避免同一引擎反复解析相同数据。
// 对外入口：ensureNotificationTimezones()；不查询设备位置、不设置本地时区。
// 取舍：每个 Dart isolate 保留自己的初始化状态，后台 worker 与主页面不共享句柄。
// ─────────────────────────────────────────────────────────────

import 'package:timezone/data/latest_all.dart' as tzdata;

bool _loaded = false;

/// 需要计算提醒时间时调用；成功才记录已加载，失败后仍可由原调用路径重试。
void ensureNotificationTimezones() {
  if (_loaded) return;
  tzdata.initializeTimeZones();
  _loaded = true;
}
