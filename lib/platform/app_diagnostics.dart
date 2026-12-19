// 职责：统一系统诊断的主引擎边界，只复制平台白名单状态和固定错误代码。
// 对外入口：AppDiagnostics.read、record；查询不申请权限、不启动计时或听书服务。
import 'package:flutter/services.dart';

abstract final class AppDiagnostics {
  static const MethodChannel _channel = MethodChannel(
    'com.love.mingyp/diagnostics',
  );
  static const MethodChannel _speech = MethodChannel(
    'com.love.mingyp/ebook_speech_ui',
  );

  /// 只传固定组件/代码，失败静默结束，不能让诊断记录遮住业务原错误。
  static Future<void> record(String component, String code) async {
    // 诊断记录尽力写入且有超时，不能反过来阻塞业务错误处理。
    try {
      await _channel
          .invokeMethod<void>('record', <String, Object?>{
            'component': component,
            'code': code,
          })
          .timeout(const Duration(seconds: 3));
    } // 诊断失败静默结束，避免记录失败递归记录自己。
    catch (_) {
      /* 诊断不可用时不递归记录，也不附带用户内容。 */
    }
  }

  /// 读取后按固定字段重建摘要，原生以后增加字段也不会自动进入可复制文本。
  static Future<String> read() async {
    final data = await _channel
        .invokeMapMethod<String, Object?>('snapshot')
        .timeout(const Duration(seconds: 15));
    // 平台没有返回数据时明确失败，不能把所有未知状态渲染为未授权。
    if (data == null) throw StateError('系统未返回诊断状态');
    final lines = <String>[
      'MingYp Android状态摘要',
      '采集时间：${DateTime.now().toLocal()}',
      'Android API：${data['androidSdk']}',
    ];
    const labels = <String, String>{
      'notifications': '应用通知总开关',
      'exactAlarms': '精确闹钟资格',
      'fullScreen': '闹钟全屏资格',
      'overlayPermission': '悬浮窗资格',
      'alarmChannel': '闹钟通知通道',
      'checkinChannel': '签到通知通道',
      'timerChannel': '计时浮窗通知通道',
      'countdownChannel': '倒计时到点通知通道',
      'speechChannel': '听书通知通道',
      'speechNotifications': '听书通知资格',
      'alarmRinging': '正在响铃数量',
      'alarmWarning': '存在闹钟持久警告',
    };
    // 白名单标签只解释布尔、数字和系统通道文字，绝不转储原始平台Map。
    for (final field in labels.entries) {
      lines.add('${field.value}：${_display(data[field.key])}');
    }
    // 按固定模块枚举汇总宿主状态，不遍历任意业务字段。
    for (final feature in const <String, String>{
      'timer': '计时',
      'speech': '听书',
    }.entries) {
      final state = data[feature.key];
      // 缺少宿主状态明确显示未知，未启动引擎仍是正常诊断结果。
      if (state is! Map) {
        lines.add('${feature.value}宿主：未知');
        continue;
      }
      const fields = <String, String>{
        'engine': '引擎存在',
        'ready': '引擎已就绪',
        'service': '前台服务存在',
        'overlay': '浮窗可见',
        'pending': '等待应答数',
        'stopwatchRunning': '秒表运行中',
        'playing': '播放中',
        'paused': '已暂停',
        'warning': '存在警告',
        'error': '存在错误',
      };
      // 仅白名单字段进入摘要，原始诊断映射不能直接复制。
      for (final field in fields.entries) {
        // 只展示该宿主实际提供的字段，避免把不适用状态写成失败。
        if (state.containsKey(field.key))
          lines.add(
            '${feature.value}${field.value}：${_display(state[field.key])}',
          );
      }
    }
    // 声音查询只短暂连接系统TTS并取离线声音数，不创建媒体播放会话。
    try {
      final voices = await _speech
          .invokeListMethod<Object?>('voices')
          .timeout(const Duration(seconds: 20));
      lines.add('系统已安装离线声音数：${voices?.length ?? 0}');
    } // 系统语音查询失败降级为固定提示，仍返回其余可用诊断。
    catch (_) {
      lines.add('系统离线声音：查询未完成，请检查系统语音引擎');
      await record('speech', 'VOICE_QUERY_FAILED');
    }
    lines.add('最近错误（仅本次升级后捕获的固定代码，最多20条）：');
    final errors = data['errors'];
    // 只展示已有安全错误码，空记录明确说明当前没有收集到错误。
    if (errors is List && errors.isNotEmpty) {
      // 不复制异常message；组件和代码也再用本地白名单转成固定中文。
      for (final error in errors) {
        // 异常记录结构跳过，不能让坏诊断阻止摘要生成。
        if (error is! Map) continue;
        final component = const <String, String>{
          'timer': '计时',
          'speech': '听书',
          'alarm': '闹钟',
          'checkin': '签到',
          'boot': '启动',
        }[error['component']];
        final code = const <String, String>{
          'COMMAND_FAILED': '操作应答失败',
          'BACKGROUND_WARNING': '后台警告',
          'SCHEDULE_FAILED': '提醒同步失败',
          'RESTORE_FAILED': '提醒恢复失败',
          'VOICE_QUERY_FAILED': '离线声音查询失败',
        }[error['code']];
        final time = error['time'];
        // 三项白名单数据都有效才展示，未知错误文本不带入摘要。
        if (component != null && code != null && time is num)
          lines.add(
            '${DateTime.fromMillisecondsSinceEpoch(time.toInt()).toLocal()} $component：$code',
          );
      }
    } else {
      lines.add('尚无记录');
    }
    lines.add(
      '摘要不含正文、书名、账目、网址或原始异常。允许/开启只表示当前系统资格，不代表提醒已送达。厂商省电、系统调度延迟和强行停止后的恢复仍需真机检查；本页不会自动修复或请求授权。',
    );
    return lines.join('\n');
  }

  /// 未知状态不等同于未授权；只格式化平台协议中的简单值。
  static String _display(Object? value) => value == null
      ? '未知'
      : value is bool
      ? (value ? '是' : '否')
      : value.toString();
}
