// ─────────────────────────────────────────────────────────────
// 职责：闹钟配置、响铃/权限快照与下一次时间计算的纯 Dart 规则。
// 对外入口：AlarmEntry、AlarmRinging、AlarmPermissions、AlarmSnapshot、nextAlarmTime、nextPlannedReminder。
// 取舍：不读时钟、不访问数据库/平台；时区日期解析由调用方注入，日历遍历
//       使用 UTC 日期载体，避免夏令时把跨日运算变成 23/25 小时。
// ─────────────────────────────────────────────────────────────

// #region 不可变配置与系统快照
/// 一个闹钟配置及其已安排时刻，单次触发后关闭开关但可保留本次稍后提醒。
class AlarmEntry {
  /// 全部字段只读，编辑和触发从数据库生成新快照，不修改界面持有的对象。
  const AlarmEntry({
    required this.id,
    required this.label,
    required this.minutes,
    required this.weekdayMask,
    required this.enabled,
    required this.vibrate,
    required this.generation,
    this.ringtoneUri = '',
    required this.createdAt,
    this.nextAt,
    this.snoozeAt,
  });

  /// 稳定数据库身份，排序、响铃及两种系统调度都使用它。
  final int id;

  /// 用户名称，空输入由仓库归一为“闹钟”。
  final String label;

  /// 当地零点起的分钟数，范围 0..1439。
  final int minutes;

  /// 零表示单次；bit0 周一至 bit6 周日表示每周重复。
  final int weekdayMask;

  /// 是否启用常规闹钟；响过的单次可以关闭且仍保有稍后提醒。
  final bool enabled;

  /// 是否在系统响铃时请求振动，不改变系统闹铃声音设置。
  final bool vibrate;

  /// 用户编辑/启停配置时递增，拒绝旧 Intent 和旧响铃动作修改新配置。
  final int generation;

  /// 自定义铃声 URI；空串表示沿用系统默认闹铃。
  final String ringtoneUri;

  /// 创建时刻只作存储信息，不参与时分或周期计算。
  final DateTime createdAt;

  /// 普通单次/重复闹钟的绝对 UTC 时刻，null 表示尚无常规调度。
  final DateTime? nextAt;

  /// 用户稍后提醒的绝对 UTC 时刻，与下一次周期提醒独立安排。
  final DateTime? snoozeAt;

  /// 当前周期是否单次，避免从开关或已响状态猜测。
  bool get isOnce => weekdayMask == 0;

  /// 固定 24 小时时分，选择和列表展示同一份配置。
  String get timeLabel =>
      '${(minutes ~/ 60).toString().padLeft(2, '0')}:'
      '${(minutes % 60).toString().padLeft(2, '0')}';

  /// 面向界面的重复说明；全周用简短文案降低窄屏拥挤。
  String get repeatLabel {
    if (isOnce) return '单次';
    if (weekdayMask == 127) return '每天';
    const List<String> days = <String>[
      '周一',
      '周二',
      '周三',
      '周四',
      '周五',
      '周六',
      '周日',
    ];
    return <String>[
      for (int index = 0; index < 7; index++)
        if ((weekdayMask & (1 << index)) != 0) days[index],
    ].join('、');
  }

  /// 两条独立调度中较早的时刻，关闭单次开关不会隐藏尚未到点的稍后提醒。
  DateTime? get nextReminder {
    final DateTime? regular = nextAt;
    final DateTime? snooze = snoozeAt;
    if (regular == null) return snooze;
    if (snooze == null) return regular;
    return regular.isBefore(snooze) ? regular : snooze;
  }

  /// 从 SQLite 行恢复 UTC 绝对时刻，不在模型中计算“现在”。
  factory AlarmEntry.fromMap(Map<String, Object?> row) => AlarmEntry(
    id: row['id'] as int,
    label: row['label'] as String,
    minutes: row['minutes'] as int,
    weekdayMask: row['weekday_mask'] as int,
    enabled: (row['enabled'] as int) != 0,
    vibrate: (row['vibrate'] as int) != 0,
    ringtoneUri: (row['ringtone_uri'] as String?) ?? '',
    generation: row['generation'] as int,
    createdAt: DateTime.fromMillisecondsSinceEpoch(
      row['created_at'] as int,
      isUtc: true,
    ),
    nextAt: _timestamp(row['next_at']),
    snoozeAt: _timestamp(row['snooze_at']),
  );

  /// 原生只接收已算好的时间，不传周期，防止 Kotlin 再实现一套业务规则。
  Map<String, Object?> toPlan() => <String, Object?>{
    'id': id,
    'generation': generation,
    'title': label,
    'vibrate': vibrate,
    'ringtoneUri': ringtoneUri,
    'nextAt': nextAt?.millisecondsSinceEpoch,
    'snoozeAt': snoozeAt?.millisecondsSinceEpoch,
  };
}

/// 正在系统服务中响铃的条目，名单而非播放器数量决定界面显示。
class AlarmRinging {
  /// 起止时刻用于展示；系统实际五分钟限制由单调时钟实现。
  const AlarmRinging({
    required this.id,
    required this.generation,
    required this.title,
    required this.startedAt,
    required this.expiresAt,
  });

  /// 所属闹钟的稳定身份。
  final int id;

  /// 触发时配置代号，修改过的旧响铃不得再次建立稍后提醒。
  final int generation;

  /// 响铃时名称快照，删除后不需要再查询配置才能解释正在响的内容。
  final String title;

  /// 真正开始响铃的 UTC 时刻。
  final DateTime startedAt;

  /// 系统预计自动停止的 UTC 时刻，仅作展示，不用手机校时延长音频。
  final DateTime expiresAt;

  /// 从标准通道的只读字段恢复，不推测缺失的响铃状态。
  factory AlarmRinging.fromMap(Map<Object?, Object?> map) => AlarmRinging(
    id: (map['id'] as num).toInt(),
    generation: (map['generation'] as num).toInt(),
    title: map['title'] as String,
    startedAt: DateTime.fromMillisecondsSinceEpoch(
      (map['startedAt'] as num).toInt(),
      isUtc: true,
    ),
    expiresAt: DateTime.fromMillisecondsSinceEpoch(
      (map['expiresAt'] as num).toInt(),
      isUtc: true,
    ),
  );
}

/// 权限值对象，不因为打开设置页或发出请求就认为用户已授权。
class AlarmPermissions {
  /// 默认全为未授权，首次查询失败时不会把空状态展示为可可靠响铃。
  const AlarmPermissions({
    this.notifications = false,
    this.exactAlarms = false,
    this.fullScreen = false,
    this.warning,
  });

  /// 通知权限用于系统可见提醒与停止/稍后入口。
  final bool notifications;

  /// 是否允许精确时间调度；未授予时不能伪装成成功启用。
  final bool exactAlarms;

  /// 是否允许全屏通知；没有此权限仍可响铃，不保证锁屏自动展示。
  final bool fullScreen;

  /// 平台调度/后台事件的错误提示，数据配置不因错误被静默删除。
  final String? warning;

  /// 当前是否具备基础调度权限，不把全屏能力当作声音调度的前提。
  bool get canSchedule => notifications && exactAlarms;

  /// 标准通道返回真实 Android 授权，空值按未授权处理。
  factory AlarmPermissions.fromMap(Map<Object?, Object?> map) =>
      AlarmPermissions(
        notifications: map['notifications'] == true,
        exactAlarms: map['exactAlarms'] == true,
        fullScreen: map['fullScreen'] == true,
        warning: map['warning'] as String?,
      );
}

/// 一次数据库事务读取的全局版本与项目，跨引擎同步不能混用不同版本的数据。
class AlarmSnapshot {
  /// 复制集合保持快照只读，旧快照不会覆盖原生已经收到的新版本。
  AlarmSnapshot({required this.version, required List<AlarmEntry> alarms})
    : alarms = List<AlarmEntry>.unmodifiable(alarms);

  /// 每次配置、触发、稍后或时区重排都推进该版本。
  final int version;

  /// 完整项目列表，包括已关闭的单次与含稍后提醒的项目。
  final List<AlarmEntry> alarms;

  /// 序列化整份一致快照，由原生用版本拒绝迟到同步。
  Map<String, Object?> toMessage() => <String, Object?>{
    'version': version,
    'alarms': alarms.map((AlarmEntry alarm) => alarm.toPlan()).toList(),
  };
}

// 数字转换严格对应时间戳，不以本地时区重新解释持久化时刻。
DateTime? _timestamp(Object? value) => value == null
    ? null
    : DateTime.fromMillisecondsSinceEpoch((value as num).toInt(), isUtc: true);
// #endregion

// #region 从已安排时刻选出下一次提醒
/// 总览使用计划中的绝对时间；保留稍后标记，不把稍后当成另一个常规闹钟。
typedef PlannedAlarmReminder = ({AlarmEntry alarm, DateTime at, bool snoozed});

/// 在当前快照中挑最早的未来提醒，不重算周期或替系统安排通知。
/// 已响过单次即使关闭，稍后仍可入选；同一时刻按 ID 稳定选择。
PlannedAlarmReminder? nextPlannedReminder(
  Iterable<AlarmEntry> alarms,
  DateTime now,
) {
  PlannedAlarmReminder? best;
  void consider(AlarmEntry alarm, DateTime? at, {required bool snoozed}) {
    if (at == null || !at.isAfter(now)) return;
    final PlannedAlarmReminder? previous = best;
    if (previous == null ||
        at.isBefore(previous.at) ||
        (at.isAtSameMomentAs(previous.at) && alarm.id < previous.alarm.id)) {
      best = (alarm: alarm, at: at, snoozed: snoozed);
    }
  }

  for (final AlarmEntry alarm in alarms) {
    // 同一个 ID 两条计划恰好同时，优先如实展示“稍后”。
    consider(alarm, alarm.snoozeAt, snoozed: true);
    if (alarm.enabled) consider(alarm, alarm.nextAt, snoozed: false);
  }
  return best;
}
// #endregion

// #region 纯日期与时分规则
/// 注入指定时区的当地日期解析，规则层不读取宿主时区或修改全局时区。
typedef AlarmLocalTimeResolver = DateTime Function(
  int year,
  int month,
  int day,
  int hour,
  int minute,
);

/// 下一次严格晚于 now 的当地时分；单次找下一该时刻，重复只找选中的星期。
/// now 必须已表达目标时区的日历字段，resolver 返回可比较的绝对时刻。
DateTime nextAlarmTime({
  required int minutes,
  required int weekdayMask,
  required DateTime now,
  required AlarmLocalTimeResolver resolve,
}) {
  validateAlarmRule(minutes: minutes, weekdayMask: weekdayMask);
  final DateTime firstDay = DateTime.utc(now.year, now.month, now.day);
  for (int offset = 0; offset <= 7; offset++) {
    final DateTime day = DateTime.utc(
      firstDay.year,
      firstDay.month,
      firstDay.day + offset,
    );
    if (weekdayMask != 0 && (weekdayMask & (1 << (day.weekday - 1))) == 0) {
      continue;
    }
    // 时区解析器负责系统标准夏令时解析，不用固定 Duration 猜测当地下一天。
    final DateTime candidate = resolve(
      day.year,
      day.month,
      day.day,
      minutes ~/ 60,
      minutes % 60,
    );
    if (candidate.isAfter(now)) return candidate.toUtc();
  }
  throw StateError('无法计算下一次闹钟时间，请检查时区设置');
}

/// 拒绝越界配置而不截断，避免把用户设定悄悄变成另一个钟点或周期。
void validateAlarmRule({required int minutes, required int weekdayMask}) {
  if (minutes < 0 || minutes > 1439 || weekdayMask < 0 || weekdayMask > 127) {
    throw ArgumentError('闹钟时间须在一天内，重复星期须为有效选择');
  }
}

/// 稍后间隔是用户确认的十分钟绝对时长，手机改变时区不重新解释这段等待。
DateTime alarmSnoozeTime(DateTime pressedAt) =>
    pressedAt.toUtc().add(const Duration(minutes: 10));
// #endregion
