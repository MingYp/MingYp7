// ─────────────────────────────────────────────────────────────
// 职责：签到模块的 Android App 列表与显式打开边界，不实现签到记录或界面。
// 对外入口：CheckinApp、CheckinApps.listLaunchableApps/openApp。
// 取舍：只查询有桌面启动入口的 App，不申请全部应用可见权限；名称与搜索
//       交给 Flutter，原生只适配 PackageManager 和用户主动的 App 启动。
//       不接收深链，不自动记录签到，目标被卸载时交给界面提示重新选择。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

// #region 列表值对象
/// 一个可启动的 App；用包名保持稳定身份，名称只用于选择和卡片展示。
class CheckinApp {
  /// 从系统列表转换的只读结果，不在数据对象中执行查询或启动。
  const CheckinApp({required this.packageName, required this.name});

  /// Android 包名，不是 URI 或网页地址，用户不需要手工输入。
  final String packageName;

  /// 系统提供的应用名称，没有名称时回退包名。
  final String name;
}
// #endregion

// #region 独立 Android 平台适配
/// 签到自己的平台通道，不依赖浏览器模块，也不触碰计时后台引擎。
class CheckinApps {
  CheckinApps._();

  // 通道只在主引擎注册，避免独立计时引擎承担其它工具的系统查询。
  static const MethodChannel _channel = MethodChannel(
    'com.love.mingyp/checkin_apps',
  );

  /// 每次打开选择器重新查询，反映安装/卸载后的变化，不长期缓存手机应用列表。
  static Future<List<CheckinApp>> listLaunchableApps() async {
    _requireAndroid();
    final List<dynamic>? rows = await _channel.invokeListMethod<dynamic>(
      'listApps',
    );
    final Map<String, CheckinApp> byPackage = <String, CheckinApp>{};
    for (final dynamic row in rows ?? <dynamic>[]) {
      // 严格检查平台返回形状，异常交给选择器重试，不把坏数据伪装成空列表。
      if (row is! Map) throw const FormatException('系统 App 列表格式不正确');
      final Object? package = row['packageName'];
  final Object? label = row['name'];
  if (package is! String || package.trim().isEmpty || label is! String) {
    // 系统返回的行缺少包名或名称时无法建立可用入口，跳过前先拒绝这条数据。
    throw const FormatException('系统 App 信息不完整');
      }
      byPackage[package] = CheckinApp(
        packageName: package,
        name: label.trim().isEmpty ? package : label.trim(),
      );
    }
    final List<CheckinApp> apps = byPackage.values.toList()
      ..sort((CheckinApp first, CheckinApp second) {
        final int byName = first.name.compareTo(second.name);
        return byName == 0
            ? first.packageName.compareTo(second.packageName)
            : byName;
      });
    return List<CheckinApp>.unmodifiable(apps);
  }

  /// 仅打开已选择 App 的启动页；启动失败抛出中文平台异常，原选择保持不变。
  static Future<void> openApp(String packageName) async {
    _requireAndroid();
  final String package = packageName.trim();
  if (!RegExp(r'^[A-Za-z0-9_]+(?:\.[A-Za-z0-9_]+)*$').hasMatch(package)) {
    // 包名只允许字母数字下划线与点；非法字符可能是注入，拒绝写入设置。
    throw ArgumentError('目标 App 包名无效，请重新选择 App');
    }
    await _channel.invokeMethod<void>('openApp', <String, Object?>{
      'packageName': package,
    });
  }

  /// 明确只支持 Android，避免其它平台把缺少本地通道误报成应用列表为空。
  static void _requireAndroid() {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
      throw UnsupportedError('打卡 App 跳转仅支持 Android');
    }
  }
}
// #endregion
