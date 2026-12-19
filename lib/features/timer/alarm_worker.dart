// ─────────────────────────────────────────────────────────────
// 职责：短生命周期闹钟后台 Dart 入口，处理触发/停止/稍后/系统重排业务。
// 对外入口：runAlarmWorker，由 main.dart 保留的 alarmWorkerMain 调用。
// 取舍：原生只唤醒临时引擎和转发事件；本入口用同一数据库事务和纯规则
//       计算下一次，不启动旧计时引擎、不挂工具箱界面、不申请权限。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'alarm_domain.dart';
import 'alarm_platform.dart';
import 'alarm_repository.dart';
import 'timer_database.dart';

// #region 后台事件入口
/// 先装处理器再报告ready，Android收到事件结果后销毁临时引擎，不常驻轮询。
Future<void> runAlarmWorker() async {
  WidgetsFlutterBinding.ensureInitialized();
  const MethodChannel worker = MethodChannel('com.love.mingyp/alarm_worker');
  worker.setMethodCallHandler((MethodCall call) async {
    // 后台 worker 只接受 runEvent；其它方法名说明调用方版本不匹配。
    if (call.method != 'runEvent') {
      throw MissingPluginException('未知闹钟后台方法：${call.method}');
    }
    try {
      final Map<Object?, Object?> event = (call.arguments as Map)
          .cast<Object?, Object?>();
      final AlarmClockContext clock = await AlarmClockContext.current();
      final AlarmSnapshot snapshot = await AlarmRepository.handleEvent(
        event,
        now: clock.now,
        resolve: clock.resolve,
      );
      final String? warning = await AlarmPlatform.sync(snapshot);
      // 数据和收据已经同事务提交；系统安排失败必须让原生保留事件以便幂等重试。
      if (warning != null && warning.isNotEmpty) {
        throw StateError('闹钟事件已保存，但系统安排失败：$warning');
      }
      return null;
    } finally {
      // 独立连接只属于此临时引擎，回复前关闭，避免每次唤醒留下原生 SQLite 句柄。
      await TimerDatabase.closeWorkerConnection();
    }
  });
  await worker.invokeMethod<void>('ready');
}
// #endregion
