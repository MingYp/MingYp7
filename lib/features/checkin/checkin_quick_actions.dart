// 职责：数值目标的自定义快捷值和单击记录；入口CheckinQuickActions。
// 取舍：没有默认份量；按钮提交时取今天，写入成功才通知父页刷新，不修改历史口径。
import 'dart:async';

import 'package:flutter/material.dart';

import 'checkin_goal_domain.dart';
import 'checkin_repository.dart';

/// 只用于活跃目标，按钮与配置共享本组件的同步锁。
class CheckinQuickActions extends StatefulWidget {
  /// 父页只提供可操作性和提交后的重读回调，仓库仍负责最终校验。
  const CheckinQuickActions({
    super.key,
    required this.goal,
    required this.enabled,
    required this.onRecorded,
  });
  final NumericGoal goal;
  final bool enabled;
  final Future<void> Function() onRecorded;

  /// 快捷值和选择框仅属于当前目标卡片，不混入趋势或历史记录。
  @override
  State<CheckinQuickActions> createState() => _CheckinQuickActionsState();
}

class _CheckinQuickActionsState extends State<CheckinQuickActions> {
  List<int> _values = [];
  bool _busy = true;
  bool _reading = false;
  String? _error;

  /// 首次读取成功前不允许配置默认值，避免覆盖已有按钮。
  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  /// 读取失败可重试，不把失败误认为首次配置。
  Future<void> _load() async {
    // 快捷值失败重试也互斥，不能让两个迟到读取相互覆盖。
    if (_reading || !mounted) return;
    _reading = true;
    // 初始读取和重试都冻结配置，避免默认值覆盖真实存档。
    setState(() => _busy = true);
    // 完整读取成功才替换按钮配置，异常不当作空配置。
    try {
      final values = await CheckinRepository.quickValues(widget.goal.id);
      // 当前卡片仍存在才应用结果，不向其他目标发布旧份量。
      if (mounted)
        // 值和错误同批切换，按钮不会同时显示旧失败和新份量。
        setState(() {
          _values = values;
          _error = null;
        });
    } // 保持失败可见，不能按空配置继续保存。
    catch (_) {
      // 读取错误单独显示，用户可重试但不按空配置写入。
      if (mounted) setState(() => _error = '快捷值读取失败');
    } finally {
      _reading = false;
      // 失败释放等待状态，允许用户显式重读。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 三个可选输入按用户顺序保存；失败留在弹窗，不丢掉已填份量。
  Future<void> _configure() async {
    // 外层读取或提交期间不打开第二个窗口。
    if (_busy || !widget.enabled || _error != null) return;
    // 配置期间卡片互斥，避免同时按下旧份量。
    setState(() => _busy = true);
    final inputs = List.generate(
      3,
      (index) => TextEditingController(
        text: index < _values.length ? formatNumericAmount(_values[index]) : '',
      ),
    );
    String? error;
    bool saving = false;
    // 配置窗口全程留在卡片锁内，保存失败不丢失输入。
    try {
      final route = DialogRoute<void>(
        context: context,
        barrierDismissible: false,
        builder: (dialog) => StatefulBuilder(
          builder: (context, update) => PopScope(
            canPop: !saving,
            child: AlertDialog(
              title: Text('${widget.goal.name} · 快捷数值'),
              content: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    // 空位跳过，允许只设置一个按钮，不替用户决定份量。
                    for (int index = 0; index < 3; index++)
                      TextField(
                        controller: inputs[index],
                        enabled: !saving,
                        keyboardType: const TextInputType.numberWithOptions(
                          decimal: true,
                        ),
                        decoration: InputDecoration(
                          labelText:
                              '快捷值 ${index + 1}${widget.goal.unit.isEmpty ? '' : '（${widget.goal.unit}）'}',
                        ),
                      ),
                    // 错误紧靠输入展示，用户可原地修改而非退出重填。
                    if (error != null) Text(error!),
                  ],
                ),
              ),
              actions: [
                TextButton(
                  onPressed: saving ? null : () => Navigator.pop(dialog),
                  child: const Text('取消'),
                ),
                FilledButton(
                  onPressed: saving
                      ? null
                      : () async {
                          // 提交锁同时冻结文本和返回，不能在等待数据库时改变份量。
                          update(() => saving = true);
                          try {
                            final values = <int>[];
                            // 每个非空值精确到千分之一，失败时留在当前输入窗口。
                            for (final input in inputs) {
                              // 空位是未启用按钮，不把它按零或默认份量保存。
                              if (input.text.trim().isEmpty) continue;
                              final value = parseNumericAmount(input.text);
                              // 超过3位或无效小数不能截断或按0处理。
                              if (value == null)
                                throw ArgumentError('快捷值需为正数且最多3位小数');
                              values.add(value);
                            }
                            await CheckinRepository.saveQuickValues(
                              widget.goal.id,
                              values,
                            );
                            // 弹窗仍在时才关闭，避免迟到结果影响别的路由。
                            if (dialog.mounted) Navigator.pop(dialog);
                          } // 写入失败保留当前三个输入和原按钮定义。
                          catch (cause) {
                            // 保存错误保留全部输入供修正，不声称已经应用。
                            if (dialog.mounted)
                              update(() {
                                error = '未保存：$cause';
                                saving = false;
                              });
                          }
                        },
                  child: const Text('保存'),
                ),
              ],
            ),
          ),
        ),
      );
      await Navigator.of(context).push<void>(route);
      // popped只代表关闭指令，completed才代表退出动画和输入控件卸载完成。
      await route.completed;
    } finally {
      // 路由已退场才逐个释放，不能只等一帧就销毁仍参与动画的输入控制器。
      for (final input in inputs) {
        input.dispose();
      }
      // 返回后重读实际配置，不以弹窗是否关闭推测保存成功。
      if (mounted) await _load();
    }
  }

  /// 记录完成后刷新统计；刷新失败不提示重复写入。
  Future<void> _record(int amount) async {
    // 同一时刻最多提交一笔，父页忙碌也不接受旧按钮事件。
    if (_busy || !widget.enabled) return;
    // 先锁后写，防止连续点击生成非用户预期的多笔记录。
    setState(() => _busy = true);
    // 写入失败和刷新失败分开处理，避免重复记入一笔已提交数据。
    try {
      await CheckinRepository.addQuickRecord(widget.goal.id, amount);
    } // 事务未提交时才提示未记录，成功后不能走这个错误文案。
    catch (error) {
      // 写入失败明确没有完成，本地统计保持不变。
      if (mounted)
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('未记录：$error')));
      // 写入异常也要解锁，用户才能重读或更换配置。
      if (mounted) setState(() => _busy = false);
      return;
    }
    // 先报告真实提交事实，再进行可能失败的界面刷新。
    if (mounted)
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            '已记录 +${formatNumericAmount(amount)}${widget.goal.unit}',
          ),
        ),
      );
    // 已提交后只刷新显示，失败不会重放新增操作。
    try {
      await widget.onRecorded();
    } finally {
      // 卡片可能随刷新被卸载，存在时才结束本地锁。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 份量用数值按钮，设置和重试用熟悉的图标，窄屏自然换行。
  @override
  Widget build(BuildContext context) => Wrap(
    spacing: 8,
    crossAxisAlignment: WrapCrossAlignment.center,
    children: [
      // 读取成功才展示真实按钮，不凭空生成默认数值。
      for (final value in _values)
        FilledButton.tonal(
          onPressed: widget.enabled && !_busy && _error == null
              ? () => _record(value)
              : null,
          child: Text('+${formatNumericAmount(value)}${widget.goal.unit}'),
        ),
      IconButton(
        tooltip: _error ?? '设置快捷数值',
        onPressed: !widget.enabled || _busy
            ? null
            : _error != null
            ? _load
            : _configure,
        icon: Icon(_error == null ? Icons.bolt_outlined : Icons.refresh),
      ),
      // 读取或提交期间明确等待，份量按钮保持不可点击。
      if (_busy)
        const SizedBox(
          width: 16,
          height: 16,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
    ],
  );
}
