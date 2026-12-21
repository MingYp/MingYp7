// ─────────────────────────────────────────────────────────────
// 文件：lib/main.dart
// 职责：主应用首帧与既有提醒恢复，以及独立计时/朗读/音乐悬浮、临时闹钟 worker 的入口。
// 对外入口：main()、timerServiceMain()、alarmWorkerMain()、ebookSpeechServiceMain()、
//           musicOverlayMain()。
// 取舍：普通启动先出首帧，不为恢复计划挡住首页；点击通知的导航连接仍提前建立。
//       恢复已有提醒不申请权限；四个后台入口不挂工具箱、不复用主页面启动流程。
// ─────────────────────────────────────────────────────────────

import 'dart:async';

import 'package:flutter/material.dart';

import 'app.dart';
import 'features/checkin/checkin_notifications.dart';
import 'features/ebook/ebook_speech_service.dart';
import 'features/music/music_overlay.dart';
import 'features/timer/alarm_controller.dart';
import 'features/timer/alarm_worker.dart';
import 'features/timer/timer_overlay.dart';
import 'platform/cold_entry_probe.dart';
import 'platform/app_diagnostics.dart';
import 'platform/local_backup.dart';

// #region 启动入口
/// 应用入口先挂载根组件，不把数据库、时区和提醒同步放在开屏等待链上。
void main() {
  ColdEntryProbe.mark('boot.main');
  final WidgetsBinding binding = WidgetsFlutterBinding.ensureInitialized();
  runApp(const MingYpApp());
  unawaited(_restoreAfterFirstFrame(binding));
}

// 等引擎实际光栅化首帧再做恢复；系统通知的轻量连接由应用壳提前建立。
Future<void> _restoreAfterFirstFrame(WidgetsBinding binding) async {
  await binding.waitUntilFirstFrameRasterized;
  ColdEntryProbe.mark('boot.firstFrame');
  // 两套提醒的命令队列互相独立，不让一个模块的慢 IO 拖住另一个。
  // 真正进入计时或操作倒计时时才按需准备计时通知，首页不额外预热。
  await Future.wait<void>(<Future<void>>[
    _restore('闹钟计划', 'boot.alarm', AlarmController.instance.initialize),
    _restore('打卡提醒', 'boot.checkin', CheckinNotifications.restoreFromStorage),
  ]);
  // 只有整包替换标记存在时才重排倒计时；不为普通冷启动增加计时库读取。
  await _restore(
    '整包恢复后的提醒',
    'boot.backup',
    LocalBackup.restoreSchedulesAfterReplacement,
  );
}

// 各功能仍可重试；这里记录失败，不打断已经打开的工具箱或弹出权限框。
Future<void> _restore(
  String label,
  String stage,
  Future<void> Function() action,
) async {
  // 每个恢复入口独立容错，某模块失败不能阻断其他模块启动。
  try {
    await ColdEntryProbe.measure(stage, action);
  } // 恢复异常只写固定诊断码，避免把业务内容带入共享摘要。
  catch (error) {
    // 统一入口仅保留恢复失败代码，不收集异常正文或具体提醒内容。
    unawaited(AppDiagnostics.record('boot', 'RESTORE_FAILED'));
    debugPrint('$label恢复失败：$error');
  }
}
// #endregion

// #region 系统计时引擎入口
/// 系统悬浮与主页面共用的独立计时引擎入口；AOT 构建不能被摇树删除。
@pragma('vm:entry-point')
Future<void> timerServiceMain() => runTimerService();
// #endregion

// #region 短生命周期闹钟后台入口
/// Android系统事件临时启动的业务入口，原生得到结果后销毁引擎，不常驻轮询。
@pragma('vm:entry-point')
Future<void> alarmWorkerMain() => runAlarmWorker();
// #endregion

// #region 用户主动启动的无界面朗读后台入口
/// 独立长期朗读引擎只安装业务 handler，不 runApp、不订阅主界面、不启动其它工具。
@pragma('vm:entry-point')
Future<void> ebookSpeechServiceMain() => runEbookSpeechService();
// #endregion

// #region 用户主动打开的音乐悬浮引擎入口
/// 悬浮窗独立引擎只运行迷你播放器/桌面歌词界面，不加载工具箱或媒体库。
/// AOT 构建靠此入口保留符号，与原生 MusicOverlayService 的字符串一致。
@pragma('vm:entry-point')
Future<void> musicOverlayMain() => runMusicOverlay();
// #endregion
