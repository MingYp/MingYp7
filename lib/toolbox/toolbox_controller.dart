// ─────────────────────────────────────────────────────────────
// 职责：主应用壳设置加载、串行提交与失败提示，供首页和设置页共用同一快照。
// 对外入口：ToolboxController.initialize / setAppearance / setLayout / setLauncher / reorder / setShortcuts。
// 取舍：提交成功才发布主题/布局/图标/顺序，失败保持原状态；导航不依赖设置写入。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/foundation.dart';

import 'toolbox_domain.dart';
import 'toolbox_repository.dart';

/// 根应用持有本实例，设置页不会创建另一份可相互覆盖的状态。
class ToolboxController extends ChangeNotifier {
  ToolboxPreferences _preferences = ToolboxPreferences();
  Future<bool>? _initializing;
  Future<void> _queue = Future<void>.value();
  bool _disposed = false;
  bool _loaded = false;
  bool _busy = false;
  String? _error;

  /// 只有提交成功的不可变设置可见，默认值只负责加载期间的安全显示。
  ToolboxPreferences get preferences => _preferences;

  /// 加载失败时不允许用默认值覆盖原有无法解读的存储。
  bool get loaded => _loaded;

  /// 同一次写入期间设置按钮不可重复提交，导航本身仍可使用。
  bool get busy => _busy;

  /// 错误保持到下一次成功操作，首页与设置页都能看到重试入口。
  String? get error => _error;

  /// 成功初始化复用 Future；失败清缓存允许显式重试。
  Future<bool> initialize() => _initializing ??= _load();

  /// 真正从仓库读取壳设置；失败不抛错，只返回 false 让调用方能重试。
  ///
  /// 读取期间若控制器已被销毁，直接放弃且不通知；
  /// 成功时把偏好交给监听者（主题、排序、快捷动作等）。
  Future<bool> _load() async {
    try {
      final ToolboxPreferences saved = await ToolboxRepository.read();
      if (_disposed) return false;
      _preferences = saved;
      _loaded = true;
      _error = null;
      _notify();
      return true;
    } catch (error) {
      _initializing = null;
      // 已销毁的控制器不再更新错误或通知，避免向已卸载的界面派发状态。
      if (!_disposed) {
        _error = '工具箱设置加载失败：$error';
        _notify();
      }
      return false;
    }
  }

  /// 主题持久化成功才应用，不影响任何模块保存数据或电子书纸面主题。
  Future<bool> setAppearance(ToolboxAppearance appearance) => _commit(
    (ToolboxPreferences state) => state.copyWith(appearance: appearance),
  );

  /// 首页布局保存成功才生效；只改排列方式，不动入口顺序。
  Future<bool> setLayout(ToolboxLayout layout) =>
      _commit((ToolboxPreferences state) => state.copyWith(layout: layout));

  /// 桌面图标与名称保存成功才生效。这里只记设置值，真正的桌面改动由平台层随后执行。
  Future<bool> setLauncher(ToolboxLauncher launcher) =>
      _commit((ToolboxPreferences state) => state.copyWith(launcher: launcher));

  /// 接收完整入口顺序，domain 负责补齐及去重，不让工具被误隐藏。
  Future<bool> reorder(Iterable<String> ids) {
    final List<String> snapshot = List<String>.of(ids);
    return _commit(
      (ToolboxPreferences state) => state.copyWith(order: snapshot),
    );
  }

  /// 更新首页自选快捷动作；只有保存成功才在首页显示新选择。
  Future<bool> setShortcuts(Iterable<String> ids) {
    // 复制并归一化由 domain 完成，控制器不决定哪些动作合法。
    final List<String> snapshot = List<String>.of(ids);
    return _commit(
      (ToolboxPreferences state) => state.copyWith(shortcuts: snapshot),
    );
  }

  /// 更新首页模块显示与顺序；保存成功后首页按新列表重排。
  Future<bool> setHomeSections(Iterable<String> ids) {
    // 复制快照后交给 domain 归一化，避免调用方后续改动影响在途提交。
    final List<String> snapshot = List<String>.of(ids);
    return _commit(
      (ToolboxPreferences state) => state.copyWith(homeSections: snapshot),
    );
  }

  /// 保存首页常用工具自选并退出默认模式；一次提交保证列表与标记同步生效。
  Future<bool> setCommonToolsSelection(Iterable<String> ids) {
    final List<String> snapshot = List<String>.of(ids);
    return _commit(
      (ToolboxPreferences state) => state.copyWith(
        commonTools: snapshot,
        commonToolsDefault: false,
      ),
    );
  }

  /// 恢复常用工具默认（跟随工具顺序前 6 个），清空自选列表。
  Future<bool> resetCommonTools() => _commit(
    (ToolboxPreferences state) =>
        state.copyWith(commonTools: const <String>[], commonToolsDefault: true),
  );

  /// 保存首页常用工具列数（2 或 3）；domain 不校验数值，由调用方只传合法值。
  Future<bool> setHomeToolColumns(int columns) => _commit(
    (ToolboxPreferences state) => state.copyWith(homeToolColumns: columns),
  );

  /// 保存首页常用工具展示样式（宫格或卡片）。
  Future<bool> setHomeToolStyle(ToolboxHomeToolStyle style) => _commit(
    (ToolboxPreferences state) => state.copyWith(homeToolStyle: style),
  );

  /// 保存首页问候语自定义称呼；空串表示恢复跟随桌面名称。
  Future<bool> setHomeGreetingName(String name) => _commit(
    (ToolboxPreferences state) => state.copyWith(homeGreetingName: name.trim()),
  );

  /// 保存 HDR 玻璃高光总开关；关闭后底栏与玻璃卡片回到基础高光亮度。
  Future<bool> setHdrHighlightsEnabled(bool enabled) => _commit(
    (ToolboxPreferences state) => state.copyWith(hdrHighlightsEnabled: enabled),
  );

  /// 保存底栏玻璃高光亮度（0..1），超界自动收拢。
  Future<bool> setHdrDockBrightness(double value) => _commit(
    (ToolboxPreferences state) =>
        state.copyWith(hdrDockBrightness: value.clamp(0.0, 1.0)),
  );

  /// 保存玻璃卡片高光亮度（0..1），超界自动收拢。
  Future<bool> setHdrCardBrightness(double value) => _commit(
    (ToolboxPreferences state) =>
        state.copyWith(hdrCardBrightness: value.clamp(0.0, 1.0)),
  );

  /// 保存底栏拖动胶囊透明度（0..1），1 最透明、0 近乎不透明，超界自动收拢。
  Future<bool> setDockLensTransparency(double value) => _commit(
    (ToolboxPreferences state) =>
        state.copyWith(dockLensTransparency: value.clamp(0.0, 1.0)),
  );

  Future<bool> _commit(
    ToolboxPreferences Function(ToolboxPreferences) transform,
  ) {
    // 设置页和快捷动作可能连续提交，按实际事件顺序变换最新快照，避免丢掉另一字段。
    final Future<bool> operation = _queue.then((_) async {
      if (_disposed || !await initialize() || _disposed) return false;
      bool publish = false;
      try {
        final ToolboxPreferences next = transform(_preferences);
        // 必须在队列内用最新快照比较，避免快速连续操作时跳过真正的变化。
        if (identical(next, _preferences) && _error == null) return true;
        _busy = true;
        publish = true;
        _notify();
        await ToolboxRepository.save(next);
        if (_disposed) return false;
        _preferences = next;
        _error = null;
        return true;
      } catch (error) {
        if (!_disposed) _error = '工具箱设置未保存：$error';
        publish = true;
        return false;
      } finally {
        _busy = false;
        if (publish) _notify();
      }
    });
    // 队列尾只负责等待，内部所有仓库失败都转成 false，不生成未处理异常。
    _queue = operation.then<void>((bool _) {});
    return operation;
  }

  /// 安全地通知监听者：控制器已销毁时静默跳过，避免向已卸载的界面派发通知。
  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  /// 标记已销毁并让父类收尾。
  ///
  /// 只置标记不取消在途写入：用户已经确认的保存仍应落盘，
  /// 只是之后不能再通知已经卸载的控件。
  void dispose() {
    // 退出壳后挂起的数据库完成仍可落盘，但不能再通知已卸载控件。
    _disposed = true;
    super.dispose();
  }
}
