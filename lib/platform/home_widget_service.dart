// ─────────────────────────────────────────────────────────────
// 文件：lib/platform/home_widget_service.dart
// 职责：桌面小组件的 Dart 边界：把打卡/倒计时/新笔记的显示内容写给原生，并接收小组件点击动作。
// 对外入口：HomeWidgetService、HomeWidgetAction。
// 取舍：只写文案快照给原生，由原生 RemoteViews 渲染；本层不申请权限、不做后台常驻；
//       通道不可用（如桌面运行）时静默失败，不阻断应用功能。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/services.dart';

// #region 小组件动作
/// 小组件点击后要求应用打开的目标页面。
enum HomeWidgetAction {
  /// 打开签到中心。
  checkin('checkin'),

  /// 打开计时器。
  timer('timer'),

  /// 新建一篇笔记。
  newNote('new_note');

  const HomeWidgetAction(this.id);

  /// 与原生约定的动作标识。
  final String id;

  /// 从原生传来的标识还原动作；未知标识返回 null。
  static HomeWidgetAction? fromId(String? id) {
    // 空标识视为无动作。
    if (id == null || id.isEmpty) return null;
    for (final HomeWidgetAction action in HomeWidgetAction.values) {
      if (action.id == id) return action;
    }
    return null;
  }
}
// #endregion

// #region 小组件服务
/// 桌面小组件服务。
abstract final class HomeWidgetService {
  static const MethodChannel _channel = MethodChannel(
    'com.love.mingyp/home_widget',
  );
  static bool _attached = false;

  /// 注册暖启动回调（原生收到小组件点击时调用）；重复调用只保留第一次注册。
  static void attach(void Function(HomeWidgetAction action) onAction) {
    // 通道只挂一次处理器，避免配置重建后出现重复回调。
    if (_attached) return;
    _attached = true;
    _channel.setMethodCallHandler((MethodCall call) async {
      // 只关心小组件动作事件，其它方法名一律忽略。
      if (call.method != 'widgetAction') return;
      final Object? raw = call.arguments;
      final String? id = raw is String ? raw : null;
      final HomeWidgetAction? action = HomeWidgetAction.fromId(id);
      // 未知动作不触发导航，避免打开错误页面。
      if (action != null) onAction(action);
    });
  }

  /// 领取冷启动时缓存的小组件动作；没有待处理动作时返回 null。
  static Future<HomeWidgetAction?> consumePending() async {
    try {
      final Object? raw = await _channel.invokeMethod<Object?>('consumeAction');
      final String? id = raw is String ? raw : null;
      return HomeWidgetAction.fromId(id);
    } catch (_) {
      // 通道不可用时返回 null，不影响应用启动。
      return null;
    }
  }

  /// 把当前显示内容写给原生并请求刷新小组件。
  ///
  /// 三个文案都必填：原生只按快照渲染，不自己推断业务状态。
  static Future<void> update({
    required String checkinText,
    required String checkinSub,
    required String timerText,
    required String timerSub,
    required String noteText,
  }) async {
    try {
      await _channel.invokeMethod<void>('update', <String, Object?>{
        'checkinText': checkinText,
        'checkinSub': checkinSub,
        'timerText': timerText,
        'timerSub': timerSub,
        'noteText': noteText,
      });
    } catch (_) {
      // 桌面运行或通道不可用时忽略，不影响应用本体。
    }
  }
}
// #endregion
