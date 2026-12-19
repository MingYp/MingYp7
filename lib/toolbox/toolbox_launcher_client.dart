// ─────────────────────────────────────────────────────────────
// 文件：lib/toolbox/toolbox_launcher_client.dart
// 职责：桌面图标与名称的平台通道封装。把「切换内置图标、导入图片、申请自定义快捷方式、查询桌面现状」
//       转成对安卓原生层的调用，并把结果翻译成有类型的值和中文错误说明。
// 对外入口：ToolboxLauncherClient.instance 的 status / applyBuiltin / importImage / clearImage /
//           imagePreview / requestCustom / sync，以及 launcherErrorText。
// 取舍：本文件不含界面也不保存设置，设置值仍归 ToolboxController；平台失败原样上抛，
//       由调用页面决定提示什么，不在这里猜测结果或静默吞掉。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/services.dart';

import 'toolbox_domain.dart';

// #region 结果类型
/// 自定义快捷方式申请之后的三种结局。
enum LauncherPinResult {
  /// 系统确认框已经弹出，要等用户点「添加」才算生效。
  requested,

  /// 桌面上已有同一个快捷方式，名称或图标已原地更新，没有再弹确认。
  updated,
}

/// 桌面入口的当前实况，来自系统而不是设置值。
class LauncherStatus {
  const LauncherStatus({
    required this.pinSupported,
    required this.pinned,
    required this.activeName,
    required this.defaultName,
  });

  /// 当前桌面是否支持把快捷方式固定到主屏幕；不支持时只能用内置图标。
  final bool pinSupported;

  /// 本应用的自定义快捷方式此刻是否在桌面上。
  final bool pinned;

  /// 桌面上那个自定义快捷方式正在显示的名称；不在桌面上时为 null。
  final String? activeName;

  /// 应用的默认名称，自定义名称留空时用它。
  final String defaultName;
}
// #endregion

// #region 平台通道
/// 与原生 LauncherIconPlugin 对话的唯一入口；通道名与原生常量一致。
class ToolboxLauncherClient {
  ToolboxLauncherClient._();

  /// 进程内只建一次，设置页和应用壳共用同一条通道。
  static final ToolboxLauncherClient instance = ToolboxLauncherClient._();

  static const MethodChannel _channel = MethodChannel(
    'com.love.mingyp/launcher_icon',
  );

  /// 查询桌面入口的实况：是否支持自定义、快捷方式是否已固定、它现在叫什么。
  Future<LauncherStatus> status() async {
    final Map<Object?, Object?> raw = await _call('status');
    return LauncherStatus(
      pinSupported: raw['pinSupported'] == true,
      pinned: raw['pinned'] == true,
      activeName: raw['label'] as String?,
      defaultName: (raw['defaultName'] as String?) ?? 'MingYp',
    );
  }

  /// 切换到某一套内置图标。这是真实的应用图标，切换不需要任何确认。
  Future<void> applyBuiltin(ToolboxLauncherIcon icon) =>
      _channel.invokeMethod<void>(
        'applyBuiltin',
        <String, Object?>{'icon': icon.id},
      );

  /// 把用户选中的图片交给原生层处理并保存，返回用于界面预览的小图。
  Future<Uint8List> importImage(String path) async {
    final Uint8List? bytes = await _channel.invokeMethod<Uint8List>(
      'importImage',
      <String, Object?>{'path': path},
      );
    if (bytes == null || bytes.isEmpty) {
      // 平台没返回字节说明图片读取失败，转成可行动提示，不写空图标。
      throw const LauncherPlatformFailure('图片无法读取，请换一张试试');
    }
    return bytes;
  }

  /// 删除已导入的图片，桌面图标回到所选的内置图标。
  Future<void> clearImage() => _channel.invokeMethod<void>('clearImage');

  /// 读取已导入图片的预览；没有图片时返回 null。
  Future<Uint8List?> imagePreview() =>
      _channel.invokeMethod<Uint8List>('imagePreview');

  /// 申请把自定义名称和图标作为一个快捷方式放到桌面，桌面上原有的内置图标不动。
  /// 已固定过时原地更新，否则弹出系统确认。fallbackIcon 是没有导入图片时沿用的内置图标。
  Future<LauncherPinResult> requestCustom({
    required String name,
    required ToolboxLauncherIcon fallbackIcon,
    required ToolboxIconFit fit,
    required int background,
  }) async {
    final String? result = await _channel.invokeMethod<String>(
      'requestCustom',
      <String, Object?>{
        'name': name,
        'icon': fallbackIcon.id,
        'fit': fit.name,
        'background': background,
      },
    );
    return switch (result) {
      'updated' => LauncherPinResult.updated,
      'requested' => LauncherPinResult.requested,
      // 桌面不支持、或系统拒绝发起确认：由原生层给出具体原因，这里只补一个兜底。
      _ => throw LauncherPlatformFailure(result ?? '当前桌面不支持自定义图标'),
    };
  }

  /// 应用启动时调用：把设置抄一份给原生层，并让桌面入口与之重新一致。
  /// 用来收尾「设置已保存但桌面还没改完」的情况，以及自定义快捷方式被删后把内置图标放回来。
  Future<void> sync(ToolboxLauncher launcher) => _channel.invokeMethod<void>(
    'sync',
    <String, Object?>{
      'icon': launcher.icon.id,
      'custom': launcher.isCustom,
    },
  );

  /// 调用一个不带参数的原生方法，并把结果规整成 Map。
  ///
  /// 原生可能返回 null 或其它类型，这里统一转成 Map，
  /// 让上层不必到处做类型判断。
  Future<Map<Object?, Object?>> _call(String method) async {
    final Object? raw = await _channel.invokeMethod<Object?>(method);
    if (raw is Map<Object?, Object?>) return raw;
    throw const LauncherPlatformFailure('读取桌面图标状态失败');
  }
}
// #endregion

// #region 错误说明
/// 原生层明确报告的失败，message 已是可直接展示的中文。
class LauncherPlatformFailure implements Exception {
  /// 构造：message 是已经转成中文的失败原因。
  const LauncherPlatformFailure(this.message);
  final String message;

  @override
  String toString() => message;
}

/// 把任意异常翻译成一句可展示的中文：原生层给的说明直接用，其余给通用提示并保留原因便于排查。
String launcherErrorText(Object error) {
  if (error is LauncherPlatformFailure) return error.message;
  if (error is PlatformException) {
    return error.message?.trim().isNotEmpty == true
        ? error.message!.trim()
        : '桌面图标操作失败（${error.code}），请重试';
  }
  if (error is MissingPluginException) return '当前平台不支持更改桌面图标';
  return '桌面图标操作失败，请重试';
}
// #endregion
