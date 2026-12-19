// ─────────────────────────────────────────────────────────────
// 文件：lib/features/browser/browser_block_rules_page.dart
// 职责：屏蔽规则仓库——按站点分组列出全部规则，可勾选站点导出、可导入合并、可单站删除。
// 对外入口：BrowserBlockRulesPage。
// 取舍：规则以「站点」为单位管理，因为用户记住的是「哪个网站有广告」而不是 CSS 选择器；
//       导出只导出勾选的站点，避免把不想分享的站点一起带出去。
//       本页只读写规则，真正的隐藏仍由浏览器页在加载时注入（自动生效，无需回到这里操作）。
// ─────────────────────────────────────────────────────────────

import 'dart:convert';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import 'browser_element_block_domain.dart';
import 'browser_repository.dart';

// #region 页面
/// 屏蔽规则仓库页。
class BrowserBlockRulesPage extends StatefulWidget {
  /// 构造：本页不接收参数，全部规则由自己在 initState 里读取。
  const BrowserBlockRulesPage({super.key});

  /// 创建仓库页状态；规则快照与勾选集都活在下面那个 State 里。
  @override
  State<BrowserBlockRulesPage> createState() => _BrowserBlockRulesPageState();
}

/// 屏蔽规则仓库页的状态：持有全部站点规则、导出勾选集与加载/忙碌状态。
///
/// 勾选集默认全不选：导出与批量删除都基于它，
/// 一进来就默认勾选会让用户一点就误删/误导出全部。
class _BrowserBlockRulesPageState extends State<BrowserBlockRulesPage> {
  // 全部站点的规则，站点名 → 选择器列表。
  Map<String, List<String>> _rules = <String, List<String>>{};
  // 勾选要导出/删除的站点；默认全不选，避免误操作。
  final Set<String> _selected = <String>{};
  bool _loading = true;
  bool _busy = false;
  String? _error;

  /// 首帧前开始读取全部规则；读取期间页面显示加载态。
  @override
  void initState() {
    super.initState();
    _reload();
  }

  // 从仓库读出全部规则；失败保留错误提示，页面仍可重试。
  Future<void> _reload() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final Map<String, List<String>> rules =
          await BrowserRepository.getAllBlockRules();
  if (!mounted) return;
  // 读取成功：替换规则快照，并清掉指向已删站点的勾选，避免导出幽灵条目。
  setState(() {
        _rules = rules;
        // 已不存在的站点从勾选集里移除，避免导出时带上幽灵条目。
        _selected.removeWhere((String site) => !rules.containsKey(site));
        _loading = false;
      });
    } catch (error) {
  if (!mounted) return;
  // 读取失败：显示可读错误并结束加载态，旧列表保留供查看但不能写入。
  setState(() {
        _loading = false;
        _error = '读取屏蔽规则失败：$error';
      });
    }
  }

  // 只导出勾选的站点；一个都没勾时提示而不是导出空文件。
  Future<void> _exportSelected() async {
    if (_busy) return;
    final List<String> sites = _selected.toList()..sort();
    if (sites.isEmpty) {
      _message('先勾选要导出的网站。');
      return;
    }
    setState(() => _busy = true);
    try {
      final Map<String, List<String>> picked = <String, List<String>>{
        for (final String site in sites)
          if (_rules[site] != null) site: _rules[site]!,
      };
      final Uri? saved = await FilePicker.saveFile(
        fileName: 'MingYp屏蔽规则.json',
        bytes: Uint8List.fromList(
          utf8.encode(encodeBlockRulesJson(picked)),
        ),
        mimeType: 'application/json',
        dialogTitle: '导出所选网站的屏蔽规则',
      );
      if (!mounted) return;
      setState(() => _busy = false);
      if (saved != null) {
        final int total = picked.values.fold<int>(
          0,
          (int sum, List<String> list) => sum + list.length,
        );
        _message('已导出 ${picked.length} 个网站、$total 条规则。');
      }
    } catch (error) {
      if (!mounted) return;
      setState(() => _busy = false);
      _message('导出失败：$error');
    }
  }

  // 导入：合并进现有规则（同站点取并集），随后刷新列表。
  Future<void> _import() async {
    // 忙碌时拒绝再次进入，避免两批导入同时合并。
    if (_busy) return;
    setState(() => _busy = true);
    try {
      // 先选文件（只允许 json）；取消就解锁返回。
      final PlatformFile? file = await FilePicker.pickFile(
        dialogTitle: '选择屏蔽规则 JSON',
        type: FileType.custom,
        allowedExtensions: const <String>['json'],
      );
      if (file == null) {
        // 用户取消选文件：只是解锁，不算错误。
        if (mounted) setState(() => _busy = false);
        return;
      }
      final BytesBuilder builder = BytesBuilder(copy: false);
      // 流式读并限体积：超过 2 MiB 立刻中止，防止一次读进超大文件。
      await for (final Uint8List chunk in file.readAsByteStream()) {
        if (builder.length + chunk.length > 2 * 1024 * 1024) {
          throw const FormatException('文件超过 2 MiB，可能选错了文件');
        }
        builder.add(chunk);
      }
      // 解析：非法格式直接抛 FormatException，带中文原因。
      final Map<String, List<String>> parsed = decodeBlockRulesJson(
        utf8.decode(builder.takeBytes(), allowMalformed: true),
      );
      // 合并（同站点取并集），返回真正新增的条数。
      final int added = await BrowserRepository.mergeBlockRules(parsed);
      if (!mounted) return;
      setState(() => _busy = false);
      await _reload();
      if (mounted) {
        // 区分「导入成功但没有新条目」与「合并了 N 条」。
        _message(added == 0 ? '导入完成，没有新增条目。' : '已合并 $added 条新规则。');
      }
    } on FormatException catch (error) {
      // 格式错误：显示解析器给的中文原因，而不是笼统的异常。
      if (!mounted) return;
      setState(() => _busy = false);
      _message('导入失败：${error.message}');
    } catch (error) {
      // 其它错误（读取、写入）：同样提示并解锁。
      if (!mounted) return;
      setState(() => _busy = false);
      _message('导入失败：$error');
    }
  }

  // 删除所选站点的全部规则；删除后该站不再自动隐藏任何内容。
  Future<void> _deleteSelected() async {
    // 没有选中项或忙碌时不执行：避免空操作或并发写。
    if (_busy || _selected.isEmpty) return;
    final int count = _selected.length;
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: Text('删除 $count 个网站的规则？'),
        content: const Text('这些网站刷新后会恢复原样，规则无法撤销。'),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(dialogContext).colorScheme.error,
            ),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    // 取消或页面已卸载：不删除任何规则。
    if (confirmed != true || !mounted) return;
    setState(() => _busy = true);
    try {
      // 逐站写空规则列表：该站不再自动隐藏任何内容。
      for (final String site in _selected.toList()) {
        await BrowserRepository.setBlockSelectors(site, const <String>[]);
      }
      if (!mounted) return;
      _selected.clear();
      setState(() => _busy = false);
      await _reload();
      if (mounted) _message('已删除 $count 个网站的规则。');
    } catch (error) {
      // 中途失败：已删的保留、未删的还在，提示后由用户重试。
      if (!mounted) return;
      setState(() => _busy = false);
      _message('删除失败：$error');
    }
  }

  // 单站删除：列表里每一行自带的删除按钮，不用先勾选。
  Future<void> _deleteSite(String site) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await BrowserRepository.setBlockSelectors(site, const <String>[]);
      if (!mounted) return;
      _selected.remove(site);
      setState(() => _busy = false);
      await _reload();
      if (mounted) _message('已删除 $site 的规则。');
    } catch (error) {
      if (!mounted) return;
      setState(() => _busy = false);
      _message('删除失败：$error');
    }
  }

  void _message(String text) => ScaffoldMessenger.of(context).showSnackBar(
    SnackBar(
      duration: const Duration(milliseconds: 1500),
      content: Text(text, style: const TextStyle(fontSize: 12)),
    ),
  );

  // 全选/取消全选；列表为空时按钮禁用。
  void _toggleAll() {
    setState(() {
      if (_selected.length == _rules.length) {
        _selected.clear();
      } else {
        _selected
          ..clear()
          ..addAll(_rules.keys);
      }
    });
  }

  /// 仓库页布局：顶栏放导入与「导出所选」，正文交给 _body 分状态渲染。
  ///
  /// 导出按钮在没勾选任何站点时禁用，并在提示里直接写「先勾选」，
  /// 避免用户点了一个灰按钮却不知道为什么不能点。
  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('屏蔽规则仓库'),
        actions: <Widget>[
          IconButton(
            tooltip: '导入规则',
            onPressed: _busy ? null : _import,
            icon: const Icon(Icons.file_download_outlined),
          ),
          IconButton(
            tooltip: _selected.isEmpty
                ? '导出所选网站（先勾选）'
                : '导出所选 ${_selected.length} 个网站',
            onPressed: _busy || _selected.isEmpty ? null : _exportSelected,
            icon: const Icon(Icons.ios_share),
          ),
        ],
      ),
      body: SafeArea(child: _body(context)),
    );
  }

  /// 正文分三种状态：加载中 / 读取失败 / 正常列表。
  ///
  /// 失败态提供重试，而不是显示一个空列表——
  /// 「没有规则」和「读不到规则」对用户是完全不同的两件事。
  Widget _body(BuildContext context) {
    // 首次加载：整页转圈。
    if (_loading) return const Center(child: CircularProgressIndicator());
    final String? error = _error;
    // 读取失败：原因 + 重试，不显示成「没有规则」。
    if (error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Text(error, textAlign: TextAlign.center),
              const SizedBox(height: 12),
              FilledButton.tonal(
                onPressed: _reload,
                child: const Text('重试'),
              ),
            ],
          ),
        ),
      );
    }
    // 没有任何规则：说明规则从哪里产生（网页里点选区块）。
    if (_rules.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(
                Icons.filter_alt_off_outlined,
                size: 48,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
              const SizedBox(height: 12),
              const Text('还没有屏蔽规则'),
              const SizedBox(height: 4),
              Text(
                '在上网页的菜单里选「屏蔽广告」，点网页上的区块即可建立规则。',
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      );
    }
    // 站点名排序：列表顺序稳定，不随存储顺序变化。
    final List<String> sites = _rules.keys.toList()..sort();
    return Column(
      children: <Widget>[
        // 顶部操作条：全选、已选数量、批量删除。
        Padding(
          padding: const EdgeInsets.fromLTRB(8, 4, 8, 0),
          child: Row(
            children: <Widget>[
              // 全选/取消全选：按钮文案随当前是否已全选变化。
              TextButton(
                onPressed: _busy ? null : _toggleAll,
                child: Text(
                  _selected.length == _rules.length ? '取消全选' : '全选',
                ),
              ),
              // 已选 / 总数：让批量操作的范围一眼可见。
              Expanded(
                child: Text(
                  '已选 ${_selected.length} / ${_rules.length} 个网站',
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
              // 删除所选：没有选中项或忙碌时禁用。
              TextButton(
                onPressed: _busy || _selected.isEmpty
                    ? null
                    : _deleteSelected,
                child: const Text('删除所选'),
              ),
            ],
          ),
        ),
        const Divider(height: 1),
        Expanded(
          // 每站一行：勾选框 + 站点名 + 规则摘要 + 单站删除。
          child: ListView.separated(
            itemCount: sites.length,
            separatorBuilder: (_, _) => const Divider(height: 1, indent: 16),
            itemBuilder: (BuildContext context, int index) {
              final String site = sites[index];
              final List<String> selectors = _rules[site] ?? const <String>[];
              final bool checked = _selected.contains(site);
              return CheckboxListTile(
                value: checked,
                // 勾选/取消勾选：维护选中站点集合；忙碌时禁用。
                onChanged: _busy
                    ? null
                    : (bool? value) {
                        setState(() {
                          if (value == true) {
                            _selected.add(site);
                          } else {
                            _selected.remove(site);
                          }
                        });
                      },
                title: Text(site),
                // 副标题：规则条数 + 前几条选择器（最多两行，超出省略）。
                subtitle: Text(
                  '${selectors.length} 条规则 · ${selectors.join('，')}',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                // 单站删除：不必先勾选，点图标直接删这个站。
                secondary: IconButton(
                  tooltip: '删除这个网站的规则',
                  onPressed: _busy ? null : () => _deleteSite(site),
                  icon: const Icon(Icons.delete_outline),
                ),
                // 勾选框放左边，与文件名对齐。
                controlAffinity: ListTileControlAffinity.leading,
              );
            },
          ),
        ),
      ],
    );
  }
}
// #endregion
