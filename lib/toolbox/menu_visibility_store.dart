// ─────────────────────────────────────────────────────────────
// 文件：lib/toolbox/menu_visibility_store.dart
// 职责：各工具菜单可隐藏项的描述值对象，以及隐藏键的内存缓存与 toolbox.db 读写协调。
// 对外入口：MenuVisibilityOption、MenuVisibilityStore.instance。
// 取舍：隐藏配置统一存 toolbox.db preferences 表 id=2 行（随整包备份导出，不升级库版本）；
//       读失败不阻断页面打开（默认全显示），写入失败向调用方抛错由页面提示。
// ─────────────────────────────────────────────────────────────

import 'toolbox_repository.dart';

/// 一个可在设置弹窗里切换显示/隐藏的菜单项说明。
class MenuVisibilityOption {
  /// 构造：key 用于持久化与匹配过滤，label 为开关显示文字，group 为分组标题。
  const MenuVisibilityOption({
    required this.key,
    required this.label,
    this.group = '菜单项',
  });

  /// 稳定持久化键；同一 scope 内唯一。
  final String key;

  /// 设置弹窗中展示的中文名称。
  final String label;

  /// 设置弹窗中的分组名；只有一个分组时弹窗不额外渲染分组标题。
  final String group;
}

/// 菜单隐藏配置的单例内存缓存；所有工具页面共享同一份会话内最新值。
class MenuVisibilityStore {
  /// 私有构造：统一通过 [instance] 访问。
  MenuVisibilityStore._();

  /// 全局唯一实例。
  static final MenuVisibilityStore instance = MenuVisibilityStore._();

  final Map<String, Set<String>> _hiddenByScope = <String, Set<String>>{};
  // 本次会话已成功保存过的作用域：延迟返回的初始读取不能覆盖这些更新值。
  final Set<String> _sessionSavedScopes = <String>{};
  Future<void>? _loading;

  /// 返回某作用域当前的隐藏键集合（未加载或读取失败时为空，即全部显示）。
  Set<String> hiddenFor(String scope) =>
      Set<String>.unmodifiable(_hiddenByScope[scope] ?? const <String>{});

  /// 确保已从 toolbox.db 读取一次；并发调用复用同一 Future，失败后可再次调用重试。
  Future<void> ensureLoaded() => _loading ??= _load();

  /// 从数据库加载并合入缓存；失败时清空在途 Future 以便后续重试，不向调用方抛出。
  Future<void> _load() async {
    try {
      final Map<String, List<String>> saved =
          await ToolboxRepository.readMenuVisibility();
      // 合入非本会话已修改的作用域，避免异步读回旧快照覆盖刚保存的新值。
      for (final MapEntry<String, List<String>> entry in saved.entries) {
        if (!_sessionSavedScopes.contains(entry.key)) {
          _hiddenByScope[entry.key] = Set<String>.of(entry.value);
        }
      }
    } catch (_) {
      // 读取失败保持默认全部可见，清除缓存的 Future 让下次打开页面时能重试。
      _loading = null;
    }
  }

  /// 保存某作用域的隐藏键并更新内存缓存；数据库写入失败时抛错且不修改内存。
  Future<void> saveScope(String scope, List<String> hidden) async {
    await ToolboxRepository.saveMenuHidden(scope, hidden);
    // 落库成功后再发布到内存，保证其他标签/页面下次打开菜单立即看到新配置。
    _hiddenByScope[scope] = Set<String>.of(hidden);
    _sessionSavedScopes.add(scope);
  }
}
