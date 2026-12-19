// ─────────────────────────────────────────────────────────────
// 文件：lib/features/ledger/ledger_recurring_reminder.dart
// 职责：固定收支（固定账单/订阅）到期提醒：读写开关偏好（ledger_prefs）并安排未来 90 天「到期前 1 天 + 到期当天」09:00 通知。
// 对外入口：LedgerRecurringReminderService。
// 取舍：不自动入账、不修改规则或待确认项；每天汇总当天到期的固定收支，在本地 09:00 安排一条通知；
//       通知身份 60000～60189（当天 0～89、提前一天 100～189）避开其他模块；用非精确调度（可能延迟）；规则增删改/切月/开关变化后重排。
//       只在用户主动开启时申请通知权限，关闭时取消本模块全部通知。
// ─────────────────────────────────────────────────────────────

import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_timezone/flutter_timezone.dart';
import 'package:sqflite/sqflite.dart';
import 'package:timezone/timezone.dart' as tz;

import '../../platform/notification_timezones.dart';
import 'ledger_database.dart';
import 'ledger_domain.dart';
import 'ledger_recurring_domain.dart';

/// 固定收支到期提醒的本地通知入口。
abstract final class LedgerRecurringReminderService {
  static const int _baseId = 60000;
  static const int _daysAhead = 90;
  // 到期前提前 1 天在同一 09:00 通知，便于提前准备续费或确认是否自动扣款。
  static const int _remindBeforeDays = 1;
  // 提醒开关在 ledger_prefs 表里的键；值为 '1' 表示开启。
  static const String _prefsKey = 'recurring_reminder_enabled';
  static final FlutterLocalNotificationsPlugin _plugin =
      FlutterLocalNotificationsPlugin();
  static Future<void>? _initializing;

  /// 并发复用插件初始化；失败清除缓存允许重试。
  static Future<void> _ensureInitialized() async {
    final Future<void> opening = _initializing ??= _plugin.initialize(
      settings: const InitializationSettings(
        android: AndroidInitializationSettings('@drawable/ic_stat_mingyp'),
      ),
    );
    // 初始化失败时清掉缓存，让用户下次操作能重新尝试。
    try {
      await opening;
    } catch (_) { // 初始化失败清缓存，允许之后重试
      _initializing = null;
      rethrow;
    }
  }

  /// 读取提醒开关；表不存在或读取失败按关闭处理。
  static Future<bool> isEnabled() async {
    try { // 偏好表读取失败按关闭处理，不影响固定收支规则
      final Database db = await LedgerDatabase.instance();
      final List<Map<String, Object?>> rows = await db.query(
        'ledger_prefs',
        columns: <String>['value'],
        where: 'key = ?',
        whereArgs: <Object?>[_prefsKey],
        limit: 1,
      );
      // 没有记录或值不是 '1' 都视为关闭。
      return rows.isNotEmpty && rows.single['value'] == '1';
    } catch (_) {
      // 偏好读取失败不影响固定收支本身，提醒按关闭处理。
      return false;
    }
  }

  /// 保存提醒开关（true='1'，false='0'）；不修改任何固定收支或账目。
  static Future<void> setEnabled(bool enabled) async {
    final Database db = await LedgerDatabase.instance();
    await db.insert(
      'ledger_prefs',
      <String, Object?>{'key': _prefsKey, 'value': enabled ? '1' : '0'},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  /// 用户主动开启提醒时申请通知权限；拒绝不影响规则与待确认。
  static Future<bool> requestPermissionIfNeeded() async {
    await _ensureInitialized();
    final AndroidFlutterLocalNotificationsPlugin? android = _plugin
        .resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();
    return await android?.requestNotificationsPermission() ?? false;
  }

  /// 取消本模块全部待触发通知（只处理 60000～60089 区间，不影响其他模块）。
  static Future<void> cancelAll() async {
    await _ensureInitialized();
    final List<PendingNotificationRequest> pending =
        await _plugin.pendingNotificationRequests();
    // 只取消属于固定收支提醒身份区间的通知。
    for (final PendingNotificationRequest request in pending) {
      if (request.id >= _baseId && request.id < _baseId + 200) { // 只取消本模块区间的通知
        await _plugin.cancel(id: request.id);
      }
    }
  }

  /// 重排未来 90 天的固定收支提醒：取消旧通知后逐日汇总到期规则，在 09:00 提醒。
  ///
  /// 返回安排的通知天数；即使 0 条也会先把旧通知取消，避免删掉规则后还提醒。
  static Future<int> reschedule({required List<RecurringRule> rules}) async {
    await _ensureInitialized();
    await cancelAll();
    ensureNotificationTimezones();
    final TimezoneInfo info = await FlutterTimezone.getLocalTimezone();
    final tz.Location location = tz.getLocation(info.identifier);
    final DateTime now = DateTime.now();
    final DateTime today = DateTime(now.year, now.month, now.day);
    int scheduled = 0;
    // 逐日扫描未来 90 天，按「当月计划日（短月落到月末）」匹配未归档规则。
    for (int offset = 0; offset < _daysAhead; offset++) {
      final DateTime date = DateTime(today.year, today.month, today.day + offset);
      final String month =
          '${date.year.toString().padLeft(4, '0')}-${date.month.toString().padLeft(2, '0')}';
      final List<RecurringRule> due = <RecurringRule>[];
      // 逐条规则计算本月实际日期，等于当前扫描日即到期。
      for (final RecurringRule rule in rules) {
        if (rule.isArchived) continue; // 归档规则不再提醒
        try { // 单条规则日期异常时跳过，不阻断其他提醒
          final DateTime planned = recurringDateForMonth(month, rule.dayOfMonth);
          if (planned.year == date.year && // 计划日等于扫描日即当天到期
              planned.month == date.month &&
              planned.day == date.day) {
            due.add(rule);
          }
        } catch (_) {
          // 异常规则（如损坏的日期）跳过，不阻断其他规则提醒。
        }
      }
      // 当天没有到期规则则不安排通知。
      if (due.isEmpty) continue;
      final DateTime remindAt = DateTime(date.year, date.month, date.day, 9, 0);
      final String lines = due
          .take(4)
          .map((RecurringRule rule) {
            final String amount = centsToDisplay(rule.amountCents);
            return '${rule.title.trim().isEmpty ? (rule.type == 1 ? '固定收入' : '固定支出') : rule.title.trim()}'
                ' ¥$amount${rule.type == 1 ? '（收入）' : '（支出）'}';
          })
          .join('；');
      final String more = due.length > 4 ? '；等 ${due.length} 项' : '';
      // 到期当天 09:00 的提醒：已过则跳过不补发。
      if (remindAt.isAfter(now)) {
        await _plugin.zonedSchedule(
          id: _baseId + offset,
          title: '固定账单/订阅今天到期',
          body: '今天有 ${due.length} 项固定收支：$lines$more',
          scheduledDate: tz.TZDateTime.from(remindAt, location),
          notificationDetails: _details,
          androidScheduleMode: AndroidScheduleMode.inexactAllowWhileIdle,
        );
        scheduled++;
      }
      // 到期前 1 天 09:00 的提前提醒：已过则跳过，不补发。
      final DateTime remindBefore = DateTime(
        date.year,
        date.month,
        date.day - _remindBeforeDays,
        9,
        0,
      );
      if (remindBefore.isAfter(now)) { // 提前提醒时刻已过则跳过，不补发
        await _plugin.zonedSchedule(
          id: _baseId + 100 + offset,
          title: '固定账单/订阅明天到期',
          body: '明天有 ${due.length} 项固定收支：$lines$more',
          scheduledDate: tz.TZDateTime.from(remindBefore, location),
          notificationDetails: _details,
          androidScheduleMode: AndroidScheduleMode.inexactAllowWhileIdle,
        );
        scheduled++;
      }
    }
    return scheduled;
  }

  // 固定账单提醒的统一通知样式：低重要度默认通道，不打扰但可在通知栏看到。
  static const NotificationDetails _details = NotificationDetails(
    android: AndroidNotificationDetails(
      'ledger_recurring_reminders',
      '固定账单到期提醒',
      channelDescription: '每月固定收支/订阅计划日前一天与当天提醒，系统可能延迟送达',
      importance: Importance.defaultImportance,
      priority: Priority.defaultPriority,
      category: AndroidNotificationCategory.reminder,
    ),
  );
}
