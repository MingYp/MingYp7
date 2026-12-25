// ─────────────────────────────────────────────────────────────
// 文件：lib/features/browser/browser_tools_sheet.dart
// 职责：浏览器增强工具设置弹窗：桌面版、无图、字号、强制暗色、视频倍速、搜索引擎与自定义引擎。
// 对外入口：showBrowserToolsSheet。
// 取舍：弹窗只编辑一份本地草稿，点「保存并应用」才把完整设置交回浏览器页落库与注入；
//       取消或关闭不改变任何已生效设置。自定义引擎在这里校验后加入草稿。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import 'browser_domain.dart';
import 'browser_tools_domain.dart';

// #region 弹窗入口
/// 打开浏览器增强设置弹窗；保存返回新的设置，取消返回 null。
Future<BrowserToolSettings?> showBrowserToolsSheet(
  BuildContext context, {
  required BrowserToolSettings settings,
}) => showModalBottomSheet<BrowserToolSettings>(
  context: context,
  isScrollControlled: true,
  builder: (_) => _BrowserToolsSheet(settings: settings),
);
// #endregion

// #region 设置弹窗
/// 浏览器增强设置弹窗的状态：持有草稿与自定义引擎表单。
class _BrowserToolsSheet extends StatefulWidget {
  /// 构造：传入当前已保存设置作为草稿初值。
  const _BrowserToolsSheet({required this.settings});

  /// 打开弹窗时已生效的设置。
  final BrowserToolSettings settings;

  /// 创建弹窗状态，由它持有可修改的草稿。
  @override
  State<_BrowserToolsSheet> createState() => _BrowserToolsSheetState();
}

/// 设置弹窗的状态：全部增强选项的本地草稿。
class _BrowserToolsSheetState extends State<_BrowserToolsSheet> {
  late BrowserToolSettings _draft = widget.settings;
  final TextEditingController _engineName = TextEditingController();
  final TextEditingController _engineTemplate = TextEditingController();
  String? _engineError;

  /// 释放自定义引擎的两个输入控制器；它们由本 State 创建，关闭弹窗时必须自己释放。
  @override
  void dispose() {
    _engineName.dispose();
    _engineTemplate.dispose();
    super.dispose();
  }

  /// 打开新增自定义搜索引擎表单；校验通过后加入草稿并自动选中。
  Future<void> _addCustomEngine() async {
    _engineName.clear();
    _engineTemplate.clear();
    // 每次打开新增表单都清空上一次的校验错误提示。
    setState(() => _engineError = null);
    final CustomSearchEngine? created = await showDialog<CustomSearchEngine>(
      context: context,
      builder: (BuildContext dialogContext) => StatefulBuilder(
        builder: (BuildContext context, StateSetter setDialogState) =>
            AlertDialog(
              title: const Text('添加自定义搜索引擎'),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  TextField(
                    controller: _engineName,
                    maxLength: 20,
                    decoration: const InputDecoration(
                      labelText: '名称',
                      hintText: '例如：知乎',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 8),
                  TextField(
                    controller: _engineTemplate,
                    maxLines: 3,
                    minLines: 2,
                    decoration: const InputDecoration(
                      labelText: '搜索地址模板（用 %s 表示关键词）',
                      hintText: 'https://example.com/search?q=%s',
                      alignLabelWithHint: true,
                      border: OutlineInputBorder(),
                    ),
                  ),
                  // 有校验错误时才显示提示，正常输入不占额外高度。
                  if (_engineError != null) ...<Widget>[
                    const SizedBox(height: 8),
                    Text(
                      _engineError!,
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                  ],
                ],
              ),
              actions: <Widget>[
                TextButton(
                  onPressed: () => Navigator.of(dialogContext).pop(),
                  child: const Text('取消'),
                ),
                FilledButton(
                  onPressed: () {
                    try {
                      // 校验通过才关闭表单并把新引擎交回弹窗
                      final CustomSearchEngine engine = parseCustomSearchEngine(
                        _engineName.text,
                        _engineTemplate.text,
                      );
                      Navigator.of(dialogContext).pop(engine);
                    } on FormatException catch (error) {
                      // 模板或名称不合法：只在表单里显示原因，不关闭弹窗。
                      setDialogState(() => _engineError = error.message);
                    }
                  },
                  child: const Text('添加'),
                ),
              ],
            ),
      ),
    );
    // 用户取消添加表单时保持原有引擎列表与选中项。
    if (created == null || !mounted) return;
    setState(() {
      // 同名引擎视为修改：先移除旧的同名项再加入新项，避免选择键歧义。
      final List<CustomSearchEngine> next = <CustomSearchEngine>[
        // 保留其他名称的自定义引擎，保持用户原有顺序。
        for (final CustomSearchEngine engine in _draft.customEngines)
          // 只剔除与新增引擎同名的旧项，其余全部保留。
          if (engine.name != created.name) engine,
        created,
      ];
      _draft = _draft.copyWith(
        customEngines: List<CustomSearchEngine>.unmodifiable(next),
        searchEngineKey: 'custom:${created.name}',
      );
    });
  }

  /// 删除一个自定义搜索引擎；若正在使用它则回退到 Bing。
  void _removeCustomEngine(CustomSearchEngine engine) {
    final List<CustomSearchEngine> next = <CustomSearchEngine>[
      // 复制其他自定义引擎，准备从草稿中移除目标引擎。
      for (final CustomSearchEngine item in _draft.customEngines)
        // 只保留名称不同的项，同名目标引擎被移除。
        if (item.name != engine.name) item,
    ];
    // 更新草稿里的引擎列表，并在删除当前选中引擎时回退内置 Bing。
    setState(() {
      _draft = _draft.copyWith(
        customEngines: List<CustomSearchEngine>.unmodifiable(next),
        // 删除当前选中的引擎后不能保留指向已删除项的键。
        searchEngineKey: _draft.searchEngineKey == 'custom:${engine.name}'
            ? 'bing'
            : _draft.searchEngineKey,
      );
    });
  }

  /// 保存并把草稿交回浏览器页；所有选项已在控件范围限制内，无需再弹确认。
  void _save() {
    Navigator.of(context).pop(_draft);
  }

  /// 构建一个小节标题。
  Widget _sectionTitle(BuildContext context, String text) => Padding(
    padding: const EdgeInsets.only(top: 12, bottom: 4),
    child: Text(text, style: Theme.of(context).textTheme.titleSmall),
  );

  /// 构建一个搜索引擎单选行：内置与自定义引擎共用同一种展示。
  Widget _engineTile({
    required String value,
    required String label,
    String? subtitle,
    VoidCallback? onDelete,
  }) => RadioListTile<String>(
    contentPadding: EdgeInsets.zero,
    dense: true,
    value: value,
    // 只有保存后才会生效；草稿选中不会提前改变地址栏。
    groupValue: _draft.searchEngineKey,
    title: Text(label),
    subtitle: subtitle == null ? null : Text(subtitle),
    onChanged: (String? selected) {
      // 单选组清空回调传入 null 时保持当前选择。
      if (selected != null)
        setState(() => _draft = _draft.copyWith(searchEngineKey: selected));
    },
    secondary: onDelete == null
        ? null
        : IconButton(
            tooltip: '删除这个自定义引擎',
            onPressed: onDelete,
            icon: const Icon(Icons.delete_outline, size: 20),
          ),
  );

  /// 弹窗布局：增强开关、字号倍速下拉、搜索引擎选择与自定义引擎管理。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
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
                      '网页工具与搜索引擎',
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
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
                children: <Widget>[
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('桌面版网站'),
                    subtitle: const Text('使用桌面浏览器标识请求网页，部分站点会自动切到电脑版布局'),
                    value: _draft.desktopSite,
                    onChanged: (bool value) {
                      // 桌面版开关只改草稿，保存后由浏览器页更新 UA 并重载。
                      setState(
                        () => _draft = _draft.copyWith(desktopSite: value),
                      );
                    },
                  ),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('无图模式（省流量）'),
                    subtitle: const Text('隐藏网页里的图片、视频与画布；只是不显示，不拦截网络请求'),
                    value: _draft.noImages,
                    onChanged: (bool value) {
                      // 无图模式只改草稿，保存并刷新当前页后生效。
                      setState(() => _draft = _draft.copyWith(noImages: value));
                    },
                  ),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('画布与动画限耗（防卡死）'),
                    subtitle: const Text(
                      '对所有网站生效：画布内部分辨率按比例压到最大边 960px、动画限到约 30fps，缓解 3D/WebGL 重型网页卡顿；保存后刷新当前页生效',
                    ),
                    value: _draft.webglGuard,
                    onChanged: (bool value) {
                      // 通用限耗开关只改草稿，保存并刷新当前页后对新旧页面生效。
                      setState(
                        () => _draft = _draft.copyWith(webglGuard: value),
                      );
                    },
                  ),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('网页强制暗色'),
                    subtitle: const Text('用反色滤镜让浅色网页变暗，图片与视频会再反回原色'),
                    value: _draft.forceDark,
                    onChanged: (bool value) {
                      // 强制暗色只是显示层样式，不改网页源代码或资源。
                      setState(
                        () => _draft = _draft.copyWith(forceDark: value),
                      );
                    },
                  ),
                  const SizedBox(height: 4),
                  DropdownButtonFormField<int>(
                    initialValue: _draft.fontSizePercent,
                    decoration: const InputDecoration(
                      labelText: '网页字号（整页缩放）',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                    items: <DropdownMenuItem<int>>[
                      // 每个字号档位都以百分比展示，100% 为网页原样。
                      for (final int size in kBrowserFontSizes)
                        DropdownMenuItem<int>(
                          value: size,
                          child: Text(size == 100 ? '100%（原样）' : '$size%'),
                        ),
                    ],
                    onChanged: (int? value) {
                      // 下拉框清空回调传入 null 时保持原字号。
                      if (value != null)
                        setState(
                          () =>
                              _draft = _draft.copyWith(fontSizePercent: value),
                        );
                    },
                  ),
                  const SizedBox(height: 10),
                  DropdownButtonFormField<double>(
                    initialValue: _draft.videoSpeed,
                    decoration: const InputDecoration(
                      labelText: '网页视频倍速',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                    items: <DropdownMenuItem<double>>[
                      // 每个倍率显示成「1.5×」这类直观文本。
                      for (final double rate in kBrowserVideoSpeeds)
                        DropdownMenuItem<double>(
                          value: rate,
                          child: Text(rate == 1.0 ? '1.0×（原速）' : '$rate×'),
                        ),
                    ],
                    onChanged: (double? value) {
                      // 下拉框清空回调传入 null 时保持原倍速。
                      if (value != null)
                        setState(
                          () => _draft = _draft.copyWith(videoSpeed: value),
                        );
                    },
                  ),
                  _sectionTitle(context, '地址栏搜索引擎'),
                  // 四个内置引擎始终可用，选择后才在下次搜索时生效。
                  for (final BrowserSearchEngine engine
                      in BrowserSearchEngine.values)
                    _engineTile(
                      value: engine.name,
                      label: searchEngineLabel(engine),
                    ),
                  // 自定义引擎逐条列出，可删除；空列表时不给多余标题。
                  if (_draft.customEngines.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 8, bottom: 2),
                      child: Text('自定义引擎', style: theme.textTheme.labelMedium),
                    ),
                  // 每个自定义引擎一行单选，附带删除按钮便于管理。
                  for (final CustomSearchEngine engine in _draft.customEngines)
                    _engineTile(
                      value: 'custom:${engine.name}',
                      label: engine.name,
                      subtitle: engine.template,
                      onDelete: () => _removeCustomEngine(engine),
                    ),
                  const SizedBox(height: 6),
                  OutlinedButton.icon(
                    onPressed: _addCustomEngine,
                    icon: const Icon(Icons.add),
                    label: const Text('添加自定义搜索引擎'),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    '说明：桌面版与增强样式会重新加载当前网页后生效；搜索引擎只影响地址栏里输入的关键词。'
                    '所有设置保存在本机浏览器设置表，不联网同步。',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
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
                  FilledButton(onPressed: _save, child: const Text('保存并应用')),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
// #endregion
