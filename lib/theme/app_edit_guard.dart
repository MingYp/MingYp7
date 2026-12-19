// 职责：共用的编辑离页保护，统一处理未保存确认与提交期间的交互锁。
// 对外入口：AppEditGuard；页面仍自行校验、保存并返回原有结果。
// 取舍：只在用户明确放弃后关闭当前路由，不自动写库，不把模板保存当成账目保存。

import 'package:flutter/material.dart';

// #region 编辑保护
/// 包住编辑页；输入控制器触发局部刷新，确保系统返回立即看到最新脏状态。
class AppEditGuard extends StatefulWidget {
  /// 接收页面的状态查询，避免共用组件复制或持有业务数据。
  const AppEditGuard({
    super.key,
    required this.hasChanges,
    required this.busy,
    required this.child,
    this.changes = const <Listenable>[],
    this.message = '当前修改尚未保存，离开后将放弃这些修改。',
    this.onDiscard,
  });

  /// 实时比较当前输入和初始或已保存快照，改回原值后可正常返回。
  final bool Function() hasChanges;

  /// 提交或文件导入期间锁住交互，避免返回、重复操作与提交结果交叉。
  final bool busy;

  /// 输入控制器只用于监听；生命周期仍由创建它们的页面负责。
  final List<Listenable> changes;

  /// 按业务说明放弃的范围，避免把离页误认为删除已保存的数据。
  final String message;

  /// 需要清除独立草稿的页面可等待清理完成，失败时保留页面供用户重试。
  final Future<void> Function()? onDiscard;

  /// 原页面保持自己的 Scaffold、保存按钮与导航返回值。
  final Widget child;

  /// 把离页确认的互斥状态留在组件内部，调用方不必重复实现。
  @override
  State<AppEditGuard> createState() => _AppEditGuardState();
}

/// 确认弹窗只允许一个实例，放行也只针对用户刚确认离开的当前路由。
class _AppEditGuardState extends State<AppEditGuard> {
  bool _confirming = false;
  bool _leaving = false;

  /// 系统和标题栏返回共用此流程，提交中不允许把未完成的写入当成取消。
  Future<void> _requestLeave() async {
    // 已有确认或提交正在处理时忽略重复返回，避免连续弹窗或多退一层。
    if (widget.busy || _confirming || _leaving) return;
    // 先占住确认状态，异步弹窗等待期间不再接受第二次离页请求。
    setState(() => _confirming = true);
    // 确认与可选草稿清理统一收尾，任一失败都留在当前编辑页。
    try {
      final bool? discard = await showDialog<bool>(
        context: context,
        builder: (BuildContext dialogContext) => AlertDialog(
          title: const Text('放弃未保存的修改？'),
          content: Text(widget.message),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('继续编辑'),
            ),
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('放弃并离开'),
            ),
          ],
        ),
      );
      // 只在明确确认、没有新提交且页面仍在时放行；取消不会改变业务输入。
      if (!mounted || discard != true || widget.busy) return;
      await widget.onDiscard?.call();
      // 清理期间宿主可能已结束，不能使用迟到的确认关闭新的路由。
      if (!mounted || widget.busy) return;
      // 草稿清理成功才放行，避免明确放弃后下次又提示恢复。
      setState(() => _leaving = true);
      // 等 PopScope 更新后再关闭当前页，避免返回仍被旧的 canPop 拦住。
      WidgetsBinding.instance.addPostFrameCallback((_) {
        // 路由被其他页面覆盖时不替用户关闭新的页面。
        if (mounted && (ModalRoute.of(context)?.isCurrent ?? false)) {
          Navigator.of(context).pop();
        } else if (mounted) {
          // 新路由遮挡时撤销放行状态，返回编辑页后仍可重新请求离开。
          setState(() => _leaving = false);
        }
      });
    } catch (_) {
      // 放弃收尾失败时不离页，未保存内容仍可手动保存或再次尝试。
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('未能完成放弃操作，当前修改已保留，请重试或先保存。')),
        );
      }
    } finally {
      // 无论弹窗取消还是确认，组件仍存在时都释放确认锁。
      if (mounted) setState(() => _confirming = false);
    }
  }

  /// 控制器变化只重建保护层，正文以 child 复用，避免每敲一个字重建整页。
  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge(widget.changes),
    builder: (BuildContext context, Widget? child) => PopScope<Object?>(
      canPop:
          _leaving || (!widget.busy && !_confirming && !widget.hasChanges()),
      onPopInvokedWithResult: (bool didPop, Object? result) {
        // 真正已返回时不再触发确认，保存成功主动 pop 的结果继续交给原调用方。
        if (!didPop) _requestLeave();
      },
      // 确认后的异步清理也冻结输入，避免删除草稿期间又修改或保存同一文档。
      child: AbsorbPointer(
        absorbing: widget.busy || _confirming || _leaving,
        child: child,
      ),
    ),
    child: widget.child,
  );
}
// #endregion
