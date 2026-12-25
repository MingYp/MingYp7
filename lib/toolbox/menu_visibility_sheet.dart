// ─────────────────────────────────────────────────────────────
// 文件：lib/toolbox/menu_visibility_sheet.dart
// 职责：通用的菜单显示设置弹窗与可配置 PopupMenu 列表过滤器。
// 对外入口：showMenuVisibilitySheet、buildConfigurableMenuItems。
// 取舍：弹窗只编辑隐藏键草稿，点保存才返回新列表；菜单过滤器只在非空项之间保留分隔线，
//       并在末尾追加固定的「菜单显示设置…」入口，避免全部隐藏后无法恢复。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import 'menu_visibility_store.dart';

/// 打开通用菜单显示设置弹窗；保存返回按 options 顺序排列的隐藏键列表，取消返回 null。
Future<List<String>?> showMenuVisibilitySheet(
  BuildContext context, {
  required String title,
  required List<MenuVisibilityOption> options,
  required List<String> hiddenKeys,
}) => showModalBottomSheet<List<String>>(
  context: context,
  isScrollControlled: true,
  builder: (_) => _MenuVisibilitySheet(
    title: title,
    options: options,
    hiddenKeys: hiddenKeys,
  ),
);

/// 过滤掉 hiddenKeys 中的菜单项并清理多余分隔线，末尾追加固定显示设置项。
List<PopupMenuEntry<T>> buildConfigurableMenuItems<T>({
  required List<PopupMenuEntry<T>> entries,
  required Set<String> hiddenKeys,
  required String Function(T value) keyOf,
  required T settingsValue,
  String settingsLabel = '菜单显示设置…',
}) {
  final List<PopupMenuEntry<T>> result = <PopupMenuEntry<T>>[];
  final List<PopupMenuEntry<T>> pendingDividers = <PopupMenuEntry<T>>[];
  // 分隔线先暂存，只有后面紧跟可见菜单项时才真正写入，避免隐藏项留下空分隔线。
  for (final PopupMenuEntry<T> entry in entries) {
    if (entry is PopupMenuDivider) {
      if (result.isNotEmpty) pendingDividers.add(entry);
      continue;
    }
    if (entry is PopupMenuItem<T>) {
      final T? value = entry.value;
      if (value != null && hiddenKeys.contains(keyOf(value))) {
        pendingDividers.clear();
        continue;
      }
    }
    if (result.isNotEmpty) result.addAll(pendingDividers);
    pendingDividers.clear();
    result.add(entry);
  }
  // 固定设置入口始终显示且不可被隐藏，前面按需补一条分隔线。
  if (result.isNotEmpty) result.add(const PopupMenuDivider());
  result.add(
    PopupMenuItem<T>(value: settingsValue, child: Text(settingsLabel)),
  );
  return result;
}

/// 菜单显示设置弹窗：开关打开表示显示（移出隐藏集合），关闭表示隐藏。
class _MenuVisibilitySheet extends StatefulWidget {
  /// 构造：接收标题、可配置项清单与初始隐藏键。
  const _MenuVisibilitySheet({
    required this.title,
    required this.options,
    required this.hiddenKeys,
  });

  /// 弹窗顶部标题（如「菜单显示设置」）。
  final String title;

  /// 允许切换的菜单项清单。
  final List<MenuVisibilityOption> options;

  /// 初始已隐藏的键列表。
  final List<String> hiddenKeys;

  /// 创建持有草稿的状态对象。
  @override
  State<_MenuVisibilitySheet> createState() => _MenuVisibilitySheetState();
}

/// 菜单显示设置弹窗状态：以 Set 管理草稿隐藏键。
class _MenuVisibilitySheetState extends State<_MenuVisibilitySheet> {
  late final Set<String> _hidden = <String>{...widget.hiddenKeys};

  /// 更新单个菜单项的显示开关；visible 为 true 表示显示。
  void _setVisible(String key, bool visible) {
    setState(() {
      if (visible) {
        _hidden.remove(key);
      } else {
        _hidden.add(key);
      }
    });
  }

  /// 一键全部显示或全部隐藏清单中的项目（不影响固定恢复入口）。
  void _setAll(bool visible) {
    setState(() {
      _hidden.clear();
      // 全部隐藏时加入清单全部键；全显时保持空集合即可。
      if (!visible) {
        for (final MenuVisibilityOption option in widget.options) {
          _hidden.add(option.key);
        }
      }
    });
  }

  /// 按 options 原始顺序返回隐藏键列表并关闭弹窗。
  void _save() {
    Navigator.of(context).pop(<String>[
      for (final MenuVisibilityOption option in widget.options)
        if (_hidden.contains(option.key)) option.key,
    ]);
  }

  /// 构建单个开关行。
  Widget _optionTile(MenuVisibilityOption option) => SwitchListTile(
    contentPadding: EdgeInsets.zero,
    dense: true,
    title: Text(option.label),
    value: !_hidden.contains(option.key),
    onChanged: (bool visible) => _setVisible(option.key, visible),
  );

  /// 弹窗布局：固定底部按钮栏与可滚动的分组开关列表。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final List<String> groups = <String>[];
    // 按 options 首次出现顺序收集去重分组名，保持清单原始分组顺序。
    for (final MenuVisibilityOption option in widget.options) {
      if (!groups.contains(option.group)) groups.add(option.group);
    }
    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.86,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 8, 0),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      widget.title,
                      style: theme.textTheme.titleMedium,
                    ),
                  ),
                  IconButton(
                    tooltip: '关闭',
                    onPressed: () => Navigator.of(context).pop(),
                    icon: const Icon(Icons.close),
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
            Flexible(
              child: ListView(
                shrinkWrap: true,
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                children: <Widget>[
                  Text(
                    '开关打开表示在菜单中显示，关闭表示隐藏。菜单底部「菜单显示设置…」固定保留，随时可改回。',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                  Row(
                    children: <Widget>[
                      TextButton(
                        onPressed: () => _setAll(true),
                        child: const Text('全部显示'),
                      ),
                      const SizedBox(width: 8),
                      TextButton(
                        onPressed: () => _setAll(false),
                        child: const Text('全部隐藏'),
                      ),
                    ],
                  ),
                  for (final String group in groups) ...<Widget>[
                    // 只有多个分组时才渲染分组标题，避免单组菜单多一行冗余标题。
                    if (groups.length > 1)
                      Padding(
                        padding: const EdgeInsets.only(top: 10, bottom: 2),
                        child: Text(group, style: theme.textTheme.titleSmall),
                      ),
                    for (final MenuVisibilityOption option in widget.options)
                      if (option.group == group) _optionTile(option),
                  ],
                ],
              ),
            ),
            const Divider(height: 1),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: <Widget>[
                  TextButton(
                    onPressed: () => Navigator.of(context).pop(),
                    child: const Text('取消'),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(onPressed: _save, child: const Text('保存')),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
