// ─────────────────────────────────────────────────────────────
// 职责：主应用壳设置加载、串行提交与失败提示，供首页和设置页共用同一快照。
// 对外入口：ToolboxController.initialize / setAppearance / setLayout / setLauncher / reorder / recordUse / clearRecent / setShortcuts。
// 取舍：提交成功才发布主题/布局/图标/顺序，失败保持原状态；导航记录失败不阻断工具使用。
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
  /// 成功时把偏好交给监听者（主题、排序、最近使用等）。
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

  /// 首页布局保存成功才生效；只改排列方式，不动入口顺序和最近使用记录。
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

  /// 根导航只传入口身份，最近使用不收集内容、网址、金额或时间。
  Future<bool> recordUse(String id) =>
      _commit((ToolboxPreferences state) => state.used(id));

  /// 只清入口使用顺序，不清各模块记录或文件，也不改变入口排序。
  Future<bool> clearRecent() => _commit(
    (ToolboxPreferences state) => state.copyWith(recent: const <String>[]),
  );

  /// 更新首页自选快捷动作；只有保存成功才在首页显示新选择。
  Future<bool> setShortcuts(Iterable<String> ids) {
    // 复制并归一化由 domain 完成，控制器不决定哪些动作合法。
    final List<String> snapshot = List<String>.of(ids);
    return _commit(
      (ToolboxPreferences state) => state.copyWith(shortcuts: snapshot),
    );
  }

  Future<bool> _commit(
    ToolboxPreferences Function(ToolboxPreferences) transform,
  ) {
    // 根导航和设置可能连续触发，按实际事件顺序变换最新快照，避免丢掉另一字段。
    final Future<bool> operation = _queue.then((_) async {
      if (_disposed || !await initialize() || _disposed) return false;
      bool publish = false;
      try {
        final ToolboxPreferences next = transform(_preferences);
        // 必须在队列内用最新快照比较，避免快速切换工具时跳过真正的顺序变化。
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
