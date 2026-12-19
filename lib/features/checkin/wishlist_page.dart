// ─────────────────────────────────────────────────────────────
// 文件：lib/features/checkin/wishlist_page.dart
// 职责：心愿单（积分兑换）页面：查看积分概况、添加/删除心愿、兑换或取消兑换。
// 对外入口：CheckinWishlistPage。
// 取舍：积分 = 全部已保存打卡记录次数（含补签，每打卡一次 1 分），不另存积分表；
//       可用积分 = 累计打卡次数 − 已兑换心愿积分合计；列表每次写操作后重读数据库，不伪造成功。
// ─────────────────────────────────────────────────────────────

import 'dart:async';

import 'package:flutter/material.dart';

import 'wishlist_repository.dart';

// #region 页面
/// 心愿单与积分兑换页。
class CheckinWishlistPage extends StatefulWidget {
  /// 构造：无业务参数，数据由本页自行加载。
  const CheckinWishlistPage({super.key});

  /// 创建心愿单状态。
  @override
  State<CheckinWishlistPage> createState() => _CheckinWishlistPageState();
}

/// 心愿单页的状态：快照、加载中与忙碌标记、错误提示。
class _CheckinWishlistPageState extends State<CheckinWishlistPage> {
  WishlistSnapshot? _snapshot;
  bool _loading = true;
  bool _busy = false;
  String? _error;

  /// 页面创建后读取心愿单与积分概况。
  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  /// 从数据库重读心愿单快照；失败保留旧快照并显示原因。
  Future<void> _load() async {
    try {
      final WishlistSnapshot snapshot = await WishlistRepository.load();
      // 读取期间页面可能已关闭，此时不再更新 State。
      if (!mounted) return;
      setState(() {
        _snapshot = snapshot;
        _loading = false;
        _error = null;
      });
    } catch (error) {
      // 读取失败时结束加载并显示原因。
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '读取心愿单失败：$error';
      });
    }
  }

  /// 轻提示；页面已销毁时不再使用失效的 context。
  void _message(String text) {
    // 页面未挂载时直接返回。
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  /// 添加心愿：弹窗收集名称、所需积分与备注，校验由仓库完成。
  Future<void> _add() async {
    // 保存/加载中不叠加弹窗。
    if (_busy || _loading) return;
    final TextEditingController name = TextEditingController();
    final TextEditingController cost = TextEditingController();
    final TextEditingController note = TextEditingController();
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: const Text('添加心愿'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              TextField(
                controller: name,
                maxLength: 50,
                decoration: const InputDecoration(
                  labelText: '心愿名称',
                  hintText: '例如：喝一杯奶茶 / 看一场电影',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: cost,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(
                  labelText: '所需积分',
                  hintText: '每完成一次打卡得 1 分',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: note,
                maxLength: 100,
                decoration: const InputDecoration(
                  labelText: '备注（可选）',
                  border: OutlineInputBorder(),
                ),
              ),
            ],
          ),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('添加'),
          ),
        ],
      ),
    );
    final String nameText = name.text;
    final String costText = cost.text;
    final String noteText = note.text;
    name.dispose();
    cost.dispose();
    note.dispose();
    // 用户取消时不做修改。
    if (confirmed != true || !mounted) return;
    final int? points = int.tryParse(costText.trim());
    // 所需积分必须为整数，非数字直接提示而不调用仓库。
    if (points == null) {
      _message('所需积分需为 1 至 100000 的整数');
      return;
    }
    setState(() => _busy = true);
    try {
      await WishlistRepository.add(name: nameText, costPoints: points, note: noteText);
      await _load();
      _message('已添加心愿');
    } catch (error) {
      // 保存失败显示原因，保留原心愿列表。
      _message('添加心愿失败：$error');
    } finally {
      // 恢复按钮可用状态。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 兑换或取消兑换心愿；仓库在事务内复核可用积分。
  Future<void> _toggleRedeem(WishItem item) async {
    final int? id = item.id;
    // 未落库或忙碌中不操作。
    if (_busy || id == null) return;
    setState(() => _busy = true);
    try {
      await WishlistRepository.setRedeemed(id, !item.isRedeemed);
      await _load();
      _message(item.isRedeemed ? '已取消兑换，积分已释放' : '已兑换「${item.name}」');
    } catch (error) {
      // 积分不足或写入失败时提示原因，保持原状态。
      _message('${item.isRedeemed ? '取消兑换' : '兑换'}失败：$error');
    } finally {
      // 恢复按钮可用状态。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 删除心愿（先确认）；已兑换的心愿删除后不回收积分。
  Future<void> _delete(WishItem item) async {
    final int? id = item.id;
    // 未落库或忙碌中不删除。
    if (_busy || id == null) return;
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: const Text('删除这个心愿？'),
        content: Text(
          '「${item.name}」会从心愿单删除，打卡记录与积分不受影响'
          '${item.isRedeemed ? '；已兑换消耗的 ${item.costPoints} 分不会退回' : ''}。',
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    // 用户取消时不做修改。
    if (confirmed != true || !mounted) return;
    setState(() => _busy = true);
    try {
      await WishlistRepository.delete(id);
      await _load();
      _message('已删除心愿');
    } catch (error) {
      // 删除失败时提示原因。
      _message('删除心愿失败：$error');
    } finally {
      // 恢复按钮可用状态。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 页面布局：积分概况卡 + 添加按钮 + 心愿列表 + 规则说明。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final WishlistSnapshot? snapshot = _snapshot;
    return Scaffold(
      appBar: AppBar(title: const Text('心愿单（积分兑换）')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: <Widget>[
          // 读取中显示细进度条。
          if (_loading) const LinearProgressIndicator(minHeight: 2),
          // 有错误时显示原因与重试按钮。
          if (_error != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Row(
                children: <Widget>[
                  Expanded(child: Text(_error!)),
                  TextButton(onPressed: _loading ? null : _load, child: const Text('重试')),
                ],
              ),
            ),
          if (snapshot != null)
            Card(
              margin: const EdgeInsets.only(bottom: 12),
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    Text('可用积分', style: theme.textTheme.bodySmall),
                    const SizedBox(height: 4),
                    Text(
                      '${snapshot.availablePoints} 分',
                      style: theme.textTheme.headlineMedium?.copyWith(
                        color: theme.colorScheme.primary,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      '累计获得 ${snapshot.totalPoints} 分（已保存打卡 ${snapshot.checkinCount} 次 × 1 分）· 已兑换 ${snapshot.spentPoints} 分',
                      style: theme.textTheme.bodySmall,
                    ),
                    const SizedBox(height: 6),
                    Text(
                      '积分规则：每保存一次打卡得 1 分（补签也算），不设过期；可用积分 = 累计打卡次数 − 已兑换心愿的积分合计。'
                      '兑换只标记心愿，不删除打卡记录；取消兑换会释放积分；删除已兑换心愿不退回积分。',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          FilledButton.icon(
            onPressed: _busy || _loading ? null : _add,
            icon: const Icon(Icons.add),
            label: const Text('添加心愿'),
          ),
          const SizedBox(height: 12),
          // 没有心愿时给出引导，不显示空白区域。
          if (!_loading && snapshot != null && snapshot.items.isEmpty)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 24),
              child: Text('还没有心愿。添加一个想要的小奖励，用打卡积分兑换它吧。'),
            ),
          if (snapshot != null)
            // 每个心愿一张卡片：名称/备注、所需积分、进度条与兑换/取消兑换、删除入口。
            for (final WishItem item in snapshot.items)
              Card(
                margin: const EdgeInsets.only(bottom: 8),
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: <Widget>[
                      Row(
                        children: <Widget>[
                          Expanded(
                            child: Text(
                              item.name,
                              style: theme.textTheme.titleMedium,
                            ),
                          ),
                          // 删除入口（已兑换项也可删除，但删除不退回积分）。
                          IconButton(
                            tooltip: '删除心愿',
                            onPressed: _busy ? null : () => _delete(item),
                            icon: const Icon(Icons.delete_outline, size: 20),
                          ),
                        ],
                      ),
                      if (item.note.isNotEmpty)
                        Text(item.note, style: theme.textTheme.bodySmall),
                      const SizedBox(height: 6),
                      ClipRRect(
                        borderRadius: BorderRadius.circular(4),
                        child: LinearProgressIndicator(
                          value: item.costPoints <= 0
                              ? 0
                              : (snapshot.availablePoints / item.costPoints).clamp(0.0, 1.0),
                          minHeight: 8,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Row(
                        children: <Widget>[
                          Expanded(
                            child: Text(
                              item.isRedeemed
                                  ? '已兑换 · 需要 ${item.costPoints} 分'
                                  : '需要 ${item.costPoints} 分，当前可用 ${snapshot.availablePoints} 分',
                              style: theme.textTheme.bodySmall,
                            ),
                          ),
                          // 已兑换可取消兑换释放积分；未兑换在积分足够时可兑换。
                          if (item.isRedeemed)
                            TextButton(
                              onPressed: _busy ? null : () => _toggleRedeem(item),
                              child: const Text('取消兑换'),
                            )
                          else
                            FilledButton.tonal(
                              onPressed: _busy ||
                                      snapshot.availablePoints < item.costPoints
                                  ? null
                                  : () => _toggleRedeem(item),
                              child: Text(
                                snapshot.availablePoints < item.costPoints ? '积分不足' : '兑换',
                              ),
                            ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
        ],
      ),
    );
  }
}
// #endregion
