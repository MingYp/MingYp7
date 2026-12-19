// 职责：应用级本地备份维护入口及冷态恢复后的提醒重建，不参与业务规则或文件路径解释。
// 对外入口：LocalBackup.platform、restoreSchedulesAfterReplacement；权限仍由用户自行授予。
import 'package:flutter/services.dart';

import '../features/checkin/checkin_notifications.dart';
import '../features/timer/alarm_controller.dart';
import '../features/timer/timer_repository.dart';
import '../features/timer/timer_notifications.dart';

abstract final class LocalBackup {
  static const MethodChannel platform = MethodChannel('com.love.mingyp/backup');

  /// 覆盖包后只重排已有未来倒计时、闹钟及签到，不恢复秒表、朗读或计时浮窗。
  static Future<void> restoreSchedulesAfterReplacement() async {
    final state = await platform.invokeMapMethod<String, Object?>('status');
    // 普通启动没有整包替换标记，不额外初始化计时通知或读取计时库。
    if (state?['reschedule'] != true) return;
    await AlarmController.instance.initialize();
    await CheckinNotifications.restoreFromStorage();
    final now = DateTime.now();
    // 已过期倒计时不补发，暂停记录也不在启动时自动继续。
    for (final timer in await TimerRepository.listRunning()) {
      // 仅重排未来且未暂停的已有倒计时，不复活过期或暂停任务。
      if (timer.pausedRemaining == null && timer.endsAt.isAfter(now)) {
        await TimerNotifications.scheduleAt(
          timer.endsAt,
          timer.title,
          timerId: timer.id,
        );
      }
    }
    // 循环会话仍保留数据库状态，按原有计时入口恢复边界处理，不在备份层推进阶段。
    await platform.invokeMethod<void>('rescheduleCompleted');
  }
}
