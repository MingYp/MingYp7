// ─────────────────────────────────────────────────────────────
// 职责：闹钟主引擎的列表、权限与响铃快照协调，界面只提交明确用户操作。
// 对外入口：AlarmController.instance；后台业务另由 alarm_worker 处理。
// 取舍：读写串行，配置保存与系统安排分开报错；不依附页面生命周期，
//       不改计时悬浮的独立引擎或秒表，只管理本模块新增的闹钟表。
// ─────────────────────────────────────────────────────────────

import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../platform/cold_entry_probe.dart';
import 'alarm_domain.dart';
import 'alarm_platform.dart';
import 'alarm_repository.dart';

// #region 主引擎单例与事件
/// 主界面只有一个闹钟协调器，重复打开页面不重复申请权限或维护第二份名单。
class AlarmController extends ChangeNotifier {
  AlarmController._();

  /// 主 Flutter 引擎的单例，后台临时引擎不创建此控制器。
  static final AlarmController instance = AlarmController._();

  List<AlarmEntry> _alarms = <AlarmEntry>[];
  List<AlarmRinging> _ringing = <AlarmRinging>[];
  AlarmPermissions _permissions = const AlarmPermissions();
  bool _loaded = false;
  bool _busy = false;
  bool _eventReloadQueued = false;
  String? _error;
  String? _warning;
  Future<void> _tail = Future<void>.value();
  Future<void>? _initializing;
  Future<void>? _attaching;
  bool _pendingOpen = false;
  VoidCallback? _onOpenAlarm;

  /// 项目快照包括关闭与等待稍后的单次闹钟，不向界面暴露可写集合。
  List<AlarmEntry> get alarms => List<AlarmEntry>.unmodifiable(_alarms);

  /// 系统正在响铃的名单，不能从 enabled/nextAt 推测声音是否播放。
  List<AlarmRinging> get ringing => List<AlarmRinging>.unmodifiable(_ringing);

  /// 是否至少成功读取过一份数据库配置。
  bool get loaded => _loaded;

  /// 串行操作期间界面可禁用按钮，防止重复保存或反向切换开关。
  bool get busy => _busy;

  /// 首次加载/重载失败的具体原因，可通过 reload 重试。
  String? get error => _error;

  /// 数据已保存但系统安排/后台动作可能失败，界面必须如实保留提示。
  String? get warning => _warning;

  /// 真实系统授权，打开设置不等于授权。
  AlarmPermissions get permissions => _permissions;

  /// 根导航在挂载后注册，通知早于 Flutter 首帧到达时不会丢失打开请求。
  set onOpenAlarm(VoidCallback? callback) {
    _onOpenAlarm = callback;
    deliverPendingNavigation();
  }

  /// 根页面可在首次帧后再次尝试交付，避免平台先于 Navigator 初始化。
  void deliverPendingNavigation() {
    if (!_pendingOpen || _onOpenAlarm == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_pendingOpen || _onOpenAlarm == null) return;
      _pendingOpen = false;
      _onOpenAlarm!();
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  /// 启动只恢复既有配置，不弹授权；失败可重试，不阻塞其他五个工具。
  Future<void> initialize() => _initializing ??=
      _serialize(() async {
        try {
          await attach();
          await _reloadBody(reschedule: true);
        } catch (error) {
          _error = '闹钟初始化失败：$error';
          rethrow;
        }
      }).catchError((Object error, StackTrace stack) {
        _initializing = null;
        Error.throwWithStackTrace(error, stack);
      });

  /// 提前连接真实响铃和打开通知的回调，不读库、不恢复计划或申请权限。
  /// 首帧后恢复或直接进入闹钟时复用同一握手，不能重复消费原生打开请求。
  Future<void> attach() =>
      _attaching ??= _connect().catchError((Object error, StackTrace stack) {
        _attaching = null;
        Error.throwWithStackTrace(error, stack);
      });

  /// 连接原生闹钟通道，并登记「响铃状态变化」的回调。
  ///
  /// 只订阅、不主动排提醒：真正的安排由 `_apply` 等写操作触发，
  /// 连接阶段不会替用户改任何系统计划。
  Future<void> _connect() async {
    AlarmPlatform.onRingingChanged = (List<AlarmRinging> entries) {
      _ringing = entries;
      notifyListeners();
      // 系统触发已经在worker落库，主列表跟随读取，不再重复调度形成事件循环。
      if (_loaded && !_eventReloadQueued) {
        _eventReloadQueued = true;
        unawaited(
          reload(reschedule: false)
              .catchError((Object error) {
                debugPrint('响铃后的列表重载失败：$error');
              })
              .whenComplete(() => _eventReloadQueued = false),
        );
      }
    };
    AlarmPlatform.onOpenAlarm = () {
      _pendingOpen = true;
      deliverPendingNavigation();
    };
    final Map<Object?, Object?> response = await AlarmPlatform.attach();
    _ringing = AlarmPlatform.parseRinging(response['ringing']);
    if (response['openAlarm'] == true) _pendingOpen = true;
    deliverPendingNavigation();
  }
  // #endregion

  // #region 串行读写与权限边界
  Future<T> _serialize<T>(Future<T> Function() operation) {
    final Future<T> result = _tail.then((_) async {
      _busy = true;
      notifyListeners();
      try {
        return await operation();
      } finally {
        _busy = false;
        notifyListeners();
      }
    });
    _tail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  /// 恢复前台重算已过期计划但不授权，单纯系统事件读取可不重复调度。
  Future<void> reload({bool reschedule = true}) => _serialize(() async {
    // 先确保通道已连上，再走统一的刷新逻辑；失败记进 _error 并向上抛。
    try {
      await attach();
      await _reloadBody(reschedule: reschedule);
    } catch (error) {
      _error = '加载闹钟失败：$error';
      rethrow;
    }
  });

  /// 刷新的真正实现：`reschedule` 决定是「重排」还是「只读」。
  ///
  /// - 重排：取当前时间上下文 → 让仓库重算并安排提醒 → 再同步给原生；
  /// - 只读：只读快照与系统状态，用来跟随外部变化而不改任何计划。
  Future<void> _reloadBody({required bool reschedule}) async {
    final AlarmSnapshot snapshot;
    if (reschedule) {
      // 取时间上下文（含时区解析）是重排的前提，先算好再交给仓库。
      final AlarmClockContext clock = await ColdEntryProbe.measure(
        'alarm.clock',
        AlarmClockContext.current,
      );
      snapshot = await ColdEntryProbe.measure(
        'alarm.plan',
        () => AlarmRepository.prepare(now: clock.now, resolve: clock.resolve),
      );
    } else {
      // 只读路径：不重新安排，只拿当前快照。
      snapshot = await AlarmRepository.snapshot();
    }
    _accept(snapshot);
    if (reschedule) {
      // 重排后把计划交给系统（saved: false 表示这不是用户保存操作）。
      await ColdEntryProbe.measure(
        'alarm.platform',
        () => _apply(snapshot, saved: false),
      );
    } else {
      // 只读系统状态；失败时保留已加载的配置，只记一条 warning。
      try {
        _permissions = await AlarmPlatform.status();
        _warning = _permissions.warning;
        _ringing = await AlarmPlatform.ringing();
      } catch (error) {
        _warning = '配置已保留，读取系统闹钟状态失败：$error';
      }
    }
  }

  /// 用户保存启用/打开开关时才请求必需权限；返回false不提交配置。
  Future<bool> ensureSchedulePermissions() => _serialize(() async {
    _permissions = await AlarmPlatform.status();
    if (!_permissions.notifications) {
      await AlarmPlatform.requestNotifications();
      _permissions = await AlarmPlatform.status();
    }
  if (!_permissions.notifications) return false;
  if (!_permissions.exactAlarms) {
    // 精确闹钟权限单独申请：普通通知已允许不代表能按时响铃，且必须返回应用再操作。
    await AlarmPlatform.openExactSettings();
      // 打开设置后仍须返回再点击，不能把Intent启动成功当作获得权限。
      return false;
    }
    return true;
  });

  /// 全屏授权单独由按钮请求，不因为普通闹钟已可响铃就擅自打开设置。
  Future<void> openFullScreenSettings() =>
      AlarmPlatform.openFullScreenSettings();

  /// 核对授权在保存前完成；未授权新启用不得先写数据再假装已安排。
  Future<void> _requireSchedulePermissions(bool enabled) async {
    if (!enabled) return;
  _permissions = await AlarmPlatform.status();
  if (!_permissions.canSchedule) {
    // 提交前再核对一次权限，防止用户在系统设置里关掉后仍能保存启用的闹钟。
    throw StateError('请先允许通知和精确闹钟，再返回开启闹钟');
    }
  }

  /// 新建/修改统一清除原稍后并推进代号，系统失败只告警，不误报数据未保存。
  Future<void> save({
    int? id,
    required String label,
    required int minutes,
    required int weekdayMask,
    required bool enabled,
    required bool vibrate,
    String ringtoneUri = '',
  }) => _serialize(() async {
    await _requireSchedulePermissions(enabled);
    final AlarmClockContext clock = enabled
        ? await AlarmClockContext.current()
        : AlarmClockContext.utcNow();
    final AlarmSnapshot snapshot = await AlarmRepository.save(
      id: id,
      label: label,
      minutes: minutes,
      weekdayMask: weekdayMask,
      enabled: enabled,
      vibrate: vibrate,
      ringtoneUri: ringtoneUri,
      now: clock.now,
      resolve: clock.resolve,
    );
    _accept(snapshot);
    await _apply(snapshot, saved: true);
  });

  /// 关闭即使开关原已关闭也清除稍后，不依赖时区插件才能撤销用户的闹钟。
  Future<void> setEnabled(int id, bool enabled) => _serialize(() async {
    await _requireSchedulePermissions(enabled);
    final AlarmClockContext clock = enabled
        ? await AlarmClockContext.current()
        : AlarmClockContext.utcNow();
    final AlarmSnapshot snapshot = await AlarmRepository.setEnabled(
      id,
      enabled,
      now: clock.now,
      resolve: clock.resolve,
    );
    _accept(snapshot);
    await _apply(snapshot, saved: true);
  });

  /// 删除之后完整快照撤销该项系统身份，其他闹钟和旧计时完全不受影响。
  Future<void> delete(int id) => _serialize(() async {
    final AlarmSnapshot snapshot = await AlarmRepository.delete(id);
    _accept(snapshot);
    await _apply(snapshot, saved: true);
  });

  /// 采纳一份来自原生的闹钟快照：列表、加载态与错误一并更新。
  ///
  /// 快照是原生侧的真实状态，这里不再做二次推断，
  /// 以免界面与系统提醒的实际安排产生偏差。
  void _accept(AlarmSnapshot snapshot) {
    _alarms = snapshot.alarms;
    _loaded = true;
    _error = null;
    _warning = null;
    notifyListeners();
  }

  Future<void> _apply(AlarmSnapshot snapshot, {required bool saved}) async {
    try {
      final String? warning = await AlarmPlatform.sync(snapshot);
      _permissions = await AlarmPlatform.status();
      _ringing = await AlarmPlatform.ringing();
      // 当前调度失败与历史音频/设备提示分开，不能把“没有振动器”误说成保存或安排失败。
      _warning = warning != null
          ? '${saved ? '数据已保存，' : ''}提醒安排失败：$warning'
          : (_permissions.warning == null
                ? null
                : '系统闹钟提示：${_permissions.warning}');
    } catch (error) {
      _warning = '${saved ? '数据已保存，' : ''}提醒安排失败：$error';
    }
    notifyListeners();
  }
  // #endregion

  // #region 当前全部响铃的统一操作
  /// 只停止当前响铃，不关闭未来重复周期；是否成功依据系统动作应答。
  Future<void> stopRinging() => _control('stop');

  /// 十分钟目标由worker按用户按下时刻计算，不在界面和原生各算一次。
  Future<void> snoozeRinging() => _control('snooze');

  /// 向响铃端发送一个控制动作（停止/稍后等），并重新读取状态。
  ///
  /// 整个动作走串行队列，保证「控制 → 重读」不会与其它写操作交错；
  /// 控制后不重排提醒（reschedule: false）：提醒计划没变，只是这次响铃结束了。
  Future<void> _control(String action) => _serialize(() async {
    await AlarmPlatform.controlRinging(action);
    await _reloadBody(reschedule: false);
  });
  // #endregion
}
