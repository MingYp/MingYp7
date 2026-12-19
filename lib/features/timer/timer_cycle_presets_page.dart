// 职责：循环计划的保存、编辑、确认删除和填入复用；不自行启动后台计时。
// 对外入口：TimerCyclePresetsPage；选择复用返回纯计划，由时间主页再次确认后启动。
// 取舍：定义存私有新表，运行会话互不影响；页面锁覆盖选择器、弹窗、写入与刷新。

import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';

import 'timer_cycle_domain.dart';
import 'timer_cycle_editor.dart';
import 'timer_database.dart';

/// 计划管理页可独立保存和修改定义，返回不携带任何运行进度。
class TimerCyclePresetsPage extends StatefulWidget {
  /// 不接收客户端或控制器，避免管理动作启动计时服务。
  const TimerCyclePresetsPage({super.key});

  /// 页面独占计划列表和操作锁。
  @override
  State<TimerCyclePresetsPage> createState() => _TimerCyclePresetsPageState();
}

/// 数据库只保存验证过的 JSON；旧计划损坏时明确报错而不重建。
class _TimerCyclePresetsPageState extends State<TimerCyclePresetsPage> {
  List<({int id, CyclePlan plan})> _plans = [];
  bool _busy = false;
  String? _error;

  /// 首帧读取本地计划，不请求权限或连接后台引擎。
  @override
  void initState() {
    super.initState();
    unawaited(_run(_reload));
  }

  /// 冻结整个管理流程，防止旧列表并行打开两个编辑弹窗。
  Future<void> _run(Future<void> Function() action) async {
    // 已有操作时不重入。
    if (_busy || !mounted) return;
    // 计划读写统一先占锁并清旧错误，避免重复弹窗或重复保存。
    setState(() {
      _busy = true;
      _error = null;
    });
    // 管理页所有流程统一捕获异常，失败不影响运行会话。
    try {
      await action();
    } // 保留旧计划并展示原因，不能把失败伪装成计划库为空。
    catch (error) {
      // 存储失败留在页面，原会话和其他计划不受影响。
      if (mounted) setState(() => _error = '循环计划操作未完成：$error');
    } finally {
      // 取消、成功、失败都允许后续重试。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 计划体积受阶段数限制，逐条校验读取并保持稳定更新时间顺序。
  Future<void> _reload() async {
    final db = await TimerDatabase.instance();
    final rows = await db.query(
      'timer_cycle_presets',
      orderBy: 'updated_at DESC, id DESC',
    );
    final plans = rows
        .map(
          (row) => (
            id: row['id'] as int,
            plan: CyclePlan.fromJson(
              (jsonDecode(row['plan_json'] as String) as Map)
                  .cast<String, Object?>(),
            ),
          ),
        )
        .toList();
    // 页面仍在才发布完整列表，失败不伪装成没有计划。
    if (mounted) setState(() => _plans = plans);
  }

  /// 编辑器只收集定义，保存成功才重读列表；传入空身份表示新建。
  Future<void> _edit({int? id, CyclePlan? plan}) => _run(() async {
    final values = await showTimerCycleEditor(
      context,
      initialPlan: plan,
      saveOnly: true,
    );
    // 取消编辑不写库，运行会话始终不参与计划保存。
    if (values == null || !mounted) return;
    final checked = CyclePlan.fromJson(values);
    final db = await TimerDatabase.instance();
    final data = <String, Object?>{
      'plan_json': jsonEncode(checked.toJson()),
      'updated_at': DateTime.now().millisecondsSinceEpoch,
    };
    // 新建分配独立身份，编辑只改已存在的那条计划。
    if (id == null) {
      await db.insert('timer_cycle_presets', data);
    } else {
      final changed = await db.update(
        'timer_cycle_presets',
        data,
        where: 'id = ?',
        whereArgs: <Object?>[id],
      );
      // 过期编辑不能复活已删除计划。
      if (changed != 1) throw StateError('计划已不存在，请刷新');
    }
    await _reload();
  });

  /// 删除只作用于计划定义，已有循环仍持有启动时的快照。
  Future<void> _delete(int id, CyclePlan plan) => _run(() async {
    final bool? yes = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('删除保存的循环计划？'),
        content: Text('删除“${plan.title}”的定义，正在运行的循环不变。'),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    // 取消确认不更改任何数据。
    if (yes != true || !mounted) return;
    final db = await TimerDatabase.instance();
    await db.delete(
      'timer_cycle_presets',
      where: 'id = ?',
      whereArgs: <Object?>[id],
    );
    await _reload();
  });

  /// 列表提供复用、编辑、删除；复用返回父页后仍经过完整启动确认。
  @override
  Widget build(BuildContext context) => PopScope<CyclePlan>(
    canPop: !_busy,
    child: Scaffold(
      appBar: AppBar(
        title: const Text('保存的循环计划'),
        actions: <Widget>[
          IconButton(
            tooltip: '刷新',
            onPressed: _busy ? null : () => _run(_reload),
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: _busy ? null : () => _edit(),
        label: const Text('新建计划'),
        icon: const Icon(Icons.add),
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(12, 12, 12, 96),
        children: <Widget>[
          const Text('保存与编辑不启动计时；点“复用”后可修改，再明确开始。'),
          // 错误与进度保持可见，用户不会把失败当成空计划库。
          if (_error != null) Text(_error!),
          // 读写期间给出进度，复用和编辑按钮保持冻结。
          if (_busy) const LinearProgressIndicator(),
          // 完整读取后的空列表才给新建提示，加载中不误报丢失计划。
          if (_plans.isEmpty && !_busy) const Text('尚未保存自定义循环计划。'),
          // 每张卡片展示全部阶段摘要，避免复用时只凭名称猜计划内容。
          for (final item in _plans)
            Card(
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text('${item.plan.title} · ${item.plan.rounds} 轮'),
                    Text(
                      item.plan.stages
                          .map((stage) => '${stage.name} ${stage.seconds}秒')
                          .join(' → '),
                    ),
                    Wrap(
                      children: <Widget>[
                        TextButton(
                          onPressed: _busy
                              ? null
                              : () => Navigator.pop(context, item.plan),
                          child: const Text('复用'),
                        ),
                        TextButton(
                          onPressed: _busy
                              ? null
                              : () => _edit(id: item.id, plan: item.plan),
                          child: const Text('编辑'),
                        ),
                        TextButton(
                          onPressed: _busy
                              ? null
                              : () => _delete(item.id, item.plan),
                          child: const Text('删除'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    ),
  );
}
