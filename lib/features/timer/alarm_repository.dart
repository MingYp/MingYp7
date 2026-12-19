// ─────────────────────────────────────────────────────────────
// 职责：闹钟配置、未来调度与后台事件的事务读写，不直接调用 Android。
// 对外入口：AlarmRepository；时间与时区解析明确传入，周期规则来自纯 domain。
// 取舍：版本和计划在同一条 SQL 中取全，纯读取不抢写锁；旧引擎快照不能覆盖新配置，后台事件
//       收据与业务一起提交，回复丢失后重试不会重复稍后、关闭或重排。
// ─────────────────────────────────────────────────────────────

import 'package:sqflite/sqflite.dart';

import 'alarm_domain.dart';
import 'timer_database.dart';

// #region 配置读写与统一快照
/// 只处理本模块 alarms 表，不改 running 或原计时控制器的进程内状态。
class AlarmRepository {
  AlarmRepository._();

  /// 同一条查询取全配置和版本，日历等只读入口不再抢写事务。
  /// 关闭但仍保有稍后的单次项目依然包含在快照里。
  static Future<AlarmSnapshot> snapshot() async =>
      _snapshot(await TimerDatabase.instance());

  /// 新建/修改都重新安排常规时间，取消原稍后并推进配置代号以拒绝旧 Intent。
  static Future<AlarmSnapshot> save({
    int? id,
    required String label,
    required int minutes,
    required int weekdayMask,
    required bool enabled,
    required bool vibrate,
    required DateTime now,
    String ringtoneUri = '',
    required AlarmLocalTimeResolver resolve,
  }) async {
    validateAlarmRule(minutes: minutes, weekdayMask: weekdayMask);
    // 名称留空时用默认「闹钟」，不写一条没有标题的记录。
    final String cleanLabel = label.trim().isEmpty ? '闹钟' : label.trim();
    // 只有启用时才计算下一次响铃时间；关闭状态 next 为 null。
    final DateTime? next = enabled
        ? nextAlarmTime(
            minutes: minutes,
            weekdayMask: weekdayMask,
            now: now,
            resolve: resolve,
          )
        : null;
    final Database db = await TimerDatabase.instance();
    return db.transaction((Transaction tx) async {
      // 编辑时先读原记录：generation 要基于它自增，用来拒绝旧的系统 Intent。
      final AlarmEntry? previous = id == null ? null : await _require(tx, id);
      final Map<String, Object?> values = <String, Object?>{
        'label': cleanLabel,
        'minutes': minutes,
        'weekday_mask': weekdayMask,
        'enabled': enabled ? 1 : 0,
        'vibrate': vibrate ? 1 : 0,
        // 自定义铃声 URI：空串表示沿用系统默认闹铃。
        'ringtone_uri': ringtoneUri.trim(),
        // 每次保存都推进代号：旧计划携带的 generation 随之失效。
        'generation': (previous?.generation ?? 0) + 1,
        'next_at': next?.millisecondsSinceEpoch,
        // 保存即取消原「稍后提醒」：规则变了，旧的 snooze 不该继续生效。
        'snooze_at': null,
      };
      // 没有 id 是新建（补 created_at），否则整行更新。
      if (id == null) {
        await tx.insert('alarms', <String, Object?>{
          ...values,
          'created_at': now.millisecondsSinceEpoch,
        });
      } else { // 写入自定义铃声 URI，空串表示系统默认
        await tx.update(
          'alarms',
          values,
          where: 'id = ?',
          whereArgs: <Object?>[id],
        );
      }
      // 通知系统配置已变（_bump），让原生层做相应刷新。
      await _bump(tx);
      return _snapshot(tx);
    });
  }

  /// 明确关闭即使原开关已关也撤销稍后；新代号同时使当前旧响铃失效。
  static Future<AlarmSnapshot> setEnabled(
    int id,
    bool enabled, {
    required DateTime now,
    required AlarmLocalTimeResolver resolve,
  }) async {
    final Database db = await TimerDatabase.instance();
    return db.transaction((Transaction tx) async {
      final AlarmEntry alarm = await _require(tx, id);
      final DateTime? next = enabled
          ? nextAlarmTime(
              minutes: alarm.minutes,
              weekdayMask: alarm.weekdayMask,
              now: now,
              resolve: resolve,
            )
          : null;
      await tx.update(
        'alarms',
        <String, Object?>{
          'enabled': enabled ? 1 : 0,
          'generation': alarm.generation + 1,
          'next_at': next?.millisecondsSinceEpoch,
          'snooze_at': null,
        },
        where: 'id = ?',
        whereArgs: <Object?>[id],
      );
      await _bump(tx);
      return _snapshot(tx);
    });
  }

  /// 删除只影响这项闹钟；下一份完整快照让原生撤销该项普通/稍后和当前响铃。
  static Future<AlarmSnapshot> delete(int id) async {
    final Database db = await TimerDatabase.instance();
    return db.transaction((Transaction tx) async {
      await _require(tx, id);
      await tx.delete('alarms', where: 'id = ?', whereArgs: <Object?>[id]);
      await _bump(tx);
      return _snapshot(tx);
    });
  }

  /// 恢复未来计划；错过的单次关闭、重复找下一次，稍后按绝对等待时间恢复。
  static Future<AlarmSnapshot> prepare({
    required DateTime now,
    required AlarmLocalTimeResolver resolve,
    bool forceCalendar = false,
  }) async {
    final Database db = await TimerDatabase.instance();
    final AlarmSnapshot current = await _snapshot(db);
    // 无过期或需变更的计划时只读并交给系统同步，不和后台收据写入争同库写锁。
    if (!current.alarms.any(
      (alarm) => _needsPrepare(alarm, now, forceCalendar),
    )) {
      return current;
    }
    return db.transaction((Transaction tx) async {
      // 读快照后另一引擎可能已经更新过，仍在写事务内以最新行重新计算。
      if (await _prepare(tx, now, resolve, forceCalendar: forceCalendar)) {
        await _bump(tx);
      }
      return _snapshot(tx);
    });
  }
  // #endregion

  // #region 后台事件：规则仍由 Dart 执行
  /// 处理原生只转发的触发/动作/系统恢复事件，原生不计算周期或十分钟目标。
  static Future<AlarmSnapshot> handleEvent(
    Map<Object?, Object?> event, {
    required DateTime now,
    required AlarmLocalTimeResolver resolve,
  }) async {
  final String action = event['action'] as String;
  if (!<String>{'fire', 'stop', 'snooze', 'reschedule'}.contains(action)) {
    // 后台事件 action 来自系统；未知值说明版本不匹配，不猜含义直接拒绝。
    throw ArgumentError('未知闹钟后台事件：$action');
    }
    final int at = (event['at'] as num).toInt();
    final String key = _eventKey(event);
    final Database db = await TimerDatabase.instance();
    return db.transaction((Transaction tx) async {
      final List<Map<String, Object?>> receipts = await tx.query(
        'alarm_events',
        columns: <String>['event_key'],
        where: 'event_key = ?',
        whereArgs: <Object?>[key],
        limit: 1,
      );
      if (receipts.isNotEmpty) {
        // 已提交动作不重做，但失败重试可能已跨时刻，先补齐未来计划再回复最新快照。
        if (await _prepare(
          tx,
          now,
          resolve,
          forceCalendar: action == 'reschedule',
        )) {
          await _bump(tx);
        }
        return _snapshot(tx);
      }
      bool changed = false;
      if (action == 'fire') {
        changed = await _fire(tx, event, now, resolve);
      } else if (action == 'stop' || action == 'snooze') {
        final DateTime target = alarmSnoozeTime(
          DateTime.fromMillisecondsSinceEpoch(at, isUtc: true),
        );
        for (final Object? value in event['alarms'] as List) {
          final Map<Object?, Object?> item = (value as Map)
              .cast<Object?, Object?>();
          final int id = (item['id'] as num).toInt();
          final AlarmEntry? alarm = await _find(tx, id);
          // 旧响铃动作不能复活已删除、禁用或修改过配置的新闹钟。
          if (alarm == null ||
              alarm.generation != (item['generation'] as num).toInt()) {
            continue;
          }
          final int? snooze = action == 'snooze' && target.isAfter(now)
              ? target.millisecondsSinceEpoch
              : null;
          if (alarm.snoozeAt?.millisecondsSinceEpoch == snooze) continue;
          await tx.update(
            'alarms',
            <String, Object?>{'snooze_at': snooze},
            where: 'id = ?',
            whereArgs: <Object?>[id],
          );
          changed = true;
        }
      }
      // 校时/时区改变重算当地钟点；普通触发也顺手补齐已过期计划，不补响。
      changed =
          await _prepare(
            tx,
            now,
            resolve,
            forceCalendar: action == 'reschedule',
          ) ||
          changed;
      if (changed) await _bump(tx);
      await tx.insert('alarm_events', <String, Object?>{
        'event_key': key,
        'handled_at': at,
      });
      // 收据仅为幂等元数据，保留最近4096条即可，避免成为永久事件流水。
      await tx.execute('''
        DELETE FROM alarm_events WHERE event_key NOT IN (
          SELECT event_key FROM alarm_events ORDER BY handled_at DESC, rowid DESC LIMIT 4096
        )
      ''');
      return _snapshot(tx);
    });
  }

  /// 只消费仍匹配的已安排时刻；最新配置或已处理的触发不会重复关闭/重排。
  static Future<bool> _fire(
    Transaction tx,
    Map<Object?, Object?> event,
    DateTime now,
    AlarmLocalTimeResolver resolve,
  ) async {
    final int id = (event['id'] as num).toInt();
    final AlarmEntry? alarm = await _find(tx, id);
    // 两种「过期触发」直接忽略：记录已删，或配置代号已换代（用户改过闹钟）。
    if (alarm == null ||
        alarm.generation != (event['generation'] as num).toInt()) {
      return false;
    }
    final String kind = event['kind'] as String;
    final int expected = (event['expectedAt'] as num).toInt();
    // 还要核对触发时刻：同一代号下，重排后预期时间会变，旧事件必须丢弃。
    if (kind == 'snooze') {
      // 稍后提醒：只有当前 snooze_at 仍等于预期才消费，清空它即可。
      if (alarm.snoozeAt?.millisecondsSinceEpoch != expected) return false;
      await tx.update(
        'alarms',
        <String, Object?>{'snooze_at': null},
        where: 'id = ?',
        whereArgs: <Object?>[id],
      );
    } else if (kind == 'regular') {
      // 常规触发：核对 next_at，然后为一次性闹钟关闭，为重复闹钟算下一次。
      if (alarm.nextAt?.millisecondsSinceEpoch != expected) return false;
      final DateTime? next = alarm.isOnce || !alarm.enabled
          ? null
          : nextAlarmTime(
              minutes: alarm.minutes,
              weekdayMask: alarm.weekdayMask,
              now: now,
              resolve: resolve,
            );
      await tx.update(
        'alarms',
        <String, Object?>{
          'enabled': alarm.isOnce ? 0 : (alarm.enabled ? 1 : 0),
          'next_at': next?.millisecondsSinceEpoch,
        },
        where: 'id = ?',
        whereArgs: <Object?>[id],
      );
    } else {
      // 未知类型说明事件来源不对，直接报错而不是静默忽略。
      throw ArgumentError('未知闹钟触发类型：$kind');
    }
    return true;
  }
  // #endregion

  // #region 事务内计划整理与事件身份
  // 前台恢复的预读与事务内更新共用同一判断，不会为了避锁跳过已到期或需重排的计划。
  static bool _needsPrepare(
    AlarmEntry alarm,
    DateTime now,
    bool forceCalendar,
  ) {
    final DateTime? snooze = alarm.snoozeAt;
    if (snooze != null && !snooze.isAfter(now)) return true;
    final DateTime? next = alarm.nextAt;
    return alarm.enabled
        ? next == null || !next.isAfter(now) || forceCalendar
        : next != null;
  }

  static Future<bool> _prepare(
    Transaction tx,
    DateTime now,
    AlarmLocalTimeResolver resolve, {
    required bool forceCalendar,
  }) async {
    bool changed = false;
    final List<Map<String, Object?>> rows = await tx.query('alarms');
    for (final Map<String, Object?> row in rows) {
      final AlarmEntry alarm = AlarmEntry.fromMap(row);
      if (!_needsPrepare(alarm, now, forceCalendar)) continue;
      bool enabled = alarm.enabled;
      DateTime? next = alarm.nextAt;
      DateTime? snooze = alarm.snoozeAt;
      if (!enabled) {
        next = null;
      } else if (alarm.isOnce && next != null && !next.isAfter(now)) {
        // 已错过的单次不滚动到明天，也不在重启后突然补响。
        enabled = false;
        next = null;
      } else if (next == null || !next.isAfter(now) || forceCalendar) {
        next = nextAlarmTime(
          minutes: alarm.minutes,
          weekdayMask: alarm.weekdayMask,
          now: now,
          resolve: resolve,
        );
      }
      if (snooze != null && !snooze.isAfter(now)) snooze = null;
      if (enabled == alarm.enabled &&
          next == alarm.nextAt &&
          snooze == alarm.snoozeAt) {
        continue;
      }
      await tx.update(
        'alarms',
        <String, Object?>{
          'enabled': enabled ? 1 : 0,
          'next_at': next?.millisecondsSinceEpoch,
          'snooze_at': snooze?.millisecondsSinceEpoch,
        },
        where: 'id = ?',
        whereArgs: <Object?>[alarm.id],
      );
      changed = true;
    }
    return changed;
  }

  /// 同一个事件的重试沿用原始时间与名单，排序名单使 Map/List 排布不影响身份。
  static String _eventKey(Map<Object?, Object?> event) {
    final String action = event['action'] as String;
    if (action == 'fire') {
      return 'fire:${event['id']}:${event['generation']}:${event['kind']}:${event['expectedAt']}';
  }
  if (action == 'reschedule') {
    // 重排事件带原因与时刻，编码进 Intent 让原生层能区分它和普通触发。
    return 'reschedule:${event['reason']}:${event['at']}';
    }
    final List<String> identities = <String>[
      for (final Object? value in event['alarms'] as List)
        '${(value as Map)['id']}:${value['generation']}',
    ]..sort();
    return '$action:${event['at']}:${identities.join(',')}';
  }

  /// 版本只随可见计划变化推进，事件收据本身不必触发重复系统调度。
  static Future<void> _bump(Transaction tx) => tx.execute(
    'UPDATE alarm_meta SET state_version = state_version + 1 WHERE id = 1',
  );

  /// 一个 SELECT 使用一个一致视图；传入事务时也能读到本次写入，空列表仍有版本。
  static Future<AlarmSnapshot> _snapshot(DatabaseExecutor db) async {
    final List<Map<String, Object?>> rows = await db.rawQuery('''
      SELECT meta.state_version AS snapshot_version, a.*
      FROM alarm_meta AS meta
      LEFT JOIN alarms AS a ON 1 = 1
      WHERE meta.id = 1
      ORDER BY a.minutes ASC, a.id ASC
    ''');
    if (rows.isEmpty) throw StateError('无法读取闹钟计划版本');
    return AlarmSnapshot(
      version: rows.first['snapshot_version'] as int,
      alarms: <AlarmEntry>[
        for (final row in rows)
          if (row['id'] != null) AlarmEntry.fromMap(row),
      ],
    );
  }

  /// 不缓存跨事务项目，动作始终检查当前身份而非旧界面对象。
  static Future<AlarmEntry?> _find(Transaction tx, int id) async {
    final List<Map<String, Object?>> rows = await tx.query(
      'alarms',
      where: 'id = ?',
      whereArgs: <Object?>[id],
      limit: 1,
    );
    return rows.isEmpty ? null : AlarmEntry.fromMap(rows.single);
  }

  /// 用户编辑已删除的对象时明确提示，避免意外新建同名配置。
  static Future<AlarmEntry> _require(Transaction tx, int id) async =>
      await _find(tx, id) ?? (throw StateError('闹钟已不存在，请刷新后重试'));
  // #endregion
}
