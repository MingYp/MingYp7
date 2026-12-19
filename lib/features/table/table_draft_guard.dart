// 职责：自由表与课表共用的草稿暂存、恢复选择及放弃收尾；入口TableDraftGuard。
// 取舍：只暂存已经确认到整表的编辑；弹窗尚未确认的输入不在快照内，手动保存仍是正式提交。
import 'dart:async';

import 'package:flutter/material.dart';

import '../../theme/app_edit_guard.dart';
import 'table_domain.dart';
import 'table_edit_domain.dart';
import 'table_repository.dart';

/// 用独立草稿保护异常退出，初次读取或恢复选择完成前禁止覆盖旧草稿。
class TableDraftGuard extends StatefulWidget {
  /// 内容仍由原编辑页持有，本组件只管理恢复副本与离页顺序。
  const TableDraftGuard({
    super.key,
    required this.document,
    required this.savedContent,
    required this.busy,
    required this.onRestore,
    required this.child,
    required this.message,
  });

  final TableDoc document;
  final String savedContent;
  final bool busy;
  final ValueChanged<TableDoc> onRestore;
  final Widget child;
  final String message;

  /// 每个编辑会话独立排队，避免不同表格的迟到写入互相清理。
  @override
  State<TableDraftGuard> createState() => _TableDraftGuardState();
}

class _TableDraftGuardState extends State<TableDraftGuard>
    with WidgetsBindingObserver {
  bool _ready = false, _loading = true, _discarded = false, _leaving = false;
  String? _readError, _writeError, _queuedKey;
  String _status = '正在检查恢复草稿…';
  Timer? _debounce;
  Future<void> _queue = Future<void>.value();
  int _generation = 0;

  /// 先读旧草稿再启用自动写入，恢复前的默认表格不能反盖上次内容。
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      // 对话框依赖当前路由，首帧前不尝试导航。
      if (mounted) unawaited(_initialize());
    });
  }

  /// 初次读取失败保留旧草稿，只有用户恢复或明确丢弃后才开放编辑。
  Future<void> _initialize() async {
    // 重试期间沿用同一阻断层，避免用户编辑与旧草稿读取交错。
    setState(() {
      _loading = true;
      _readError = null;
    });
    try {
      final draft = await TableRepository.loadDraft(widget.document.id);
      // 路由已结束时不弹窗，也不清除尚未处理的恢复副本。
      if (!mounted) return;
      // 有独立内容时明确选择；与存档相同的副本留待正常同步清除。
      if (draft != null &&
          tableContentKey(draft.document) != widget.savedContent) {
        final changed =
            draft.baseContent != widget.savedContent ||
            draft.baseUpdatedAt != widget.document.updatedAt;
        final time = DateTime.fromMillisecondsSinceEpoch(draft.capturedAt)
            .toLocal();
        final choice = await showDialog<String>(
          context: context,
          barrierDismissible: false,
          builder: (dialogContext) => AlertDialog(
            title: const Text('发现未保存的表格草稿'),
            content: SingleChildScrollView(
              child: Text(
                '暂存时间：$time\n${draft.document.name} · ${draft.document.rowCount}行 × ${draft.document.colCount}列\n\n'
                '${changed ? '正式存档在暂存后已有变化，请核对后再保存恢复内容。\n\n' : ''}'
                '恢复只填入编辑器，仍需手动保存；撤销历史不跨会话恢复。',
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext, 'later'),
                child: const Text('稍后处理'),
              ),
              TextButton(
                onPressed: () => Navigator.pop(dialogContext, 'discard'),
                child: const Text('丢弃草稿'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(dialogContext, 'restore'),
                child: const Text('恢复到编辑器'),
              ),
            ],
          ),
        );
        // 稍后处理直接返回列表，不开放可能覆盖旧草稿的新编辑。
        if (!mounted) return;
        // 系统返回同样视为稍后，不把取消当作丢弃。
        if (choice == null || choice == 'later') {
          _leaveWithoutDiscard();
          return;
        }
        // 只有明确丢弃才删除旧副本，失败仍停留在阻断状态。
        if (choice == 'discard') {
          await TableRepository.discardDraft(widget.document.id);
        } else {
          // 恢复沿用当前存档身份与时间，后续暂存核对最新基线而非旧时间戳。
          widget.onRestore(
            draft.document.copyWith(
              id: widget.document.id,
              updatedAt: widget.document.updatedAt,
            ),
          );
        }
      }
      // 读取与选择都完成才启用快照监听，正式保存口径保持不变。
      if (mounted) {
        // 恢复选择完成后一次开放编辑并更新保护提示，旧默认内容不抢先写草稿。
        setState(() {
          _ready = true;
          _loading = false;
          _status = '草稿保护已启用 · 正式内容仍需手动保存';
        });
        _schedule();
      }
    } catch (_) {
      // 无法读取时禁止默认内容覆盖旧副本，用户可重试或返回。
      if (mounted)
        // 读取失败撤加载但继续阻断编辑，原草稿保留供重试而不被默认表覆盖。
        setState(() {
          _loading = false;
          _readError = '恢复草稿读取未完成，原存档和草稿均保留。请重试或返回。';
        });
    }
  }

  /// 损坏草稿无法恢复时允许明确丢弃，正式存档仍可继续编辑，不因副本错误困住整张表。
  Future<void> _discardUnreadDraft() async {
    // 正在检查或页面已结束时不叠加破坏性确认，旧副本继续保留。
    if (_loading || !mounted) return;
    final yes = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('丢弃这张表的恢复草稿？'),
        content: const Text('草稿当前无法读取。确认后只删除这张表的独立草稿，无法撤销；正式保存的表格内容保留。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('保留草稿'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('丢弃草稿'),
          ),
        ],
      ),
    );
    // 系统返回与取消都保留损坏副本，不能自行推断用户放弃未保存内容。
    if (yes != true || !mounted) return;
    // 确认后冻结遮罩按钮，删除失败仍保留可再次重试的错误页。
    setState(() => _loading = true);
    // 先完成删除再重走初始化，任何异常都不开放基于未知副本的编辑。
    try {
      await TableRepository.discardDraft(widget.document.id);
      // 页面存在才重新初始化，正式表格没有被删除或重建。
      if (mounted) await _initialize();
    } catch (_) {
      // 只反馈草稿清理失败，不用默认内容覆盖可能仍可恢复的旧副本。
      if (mounted) {
        // 一次更新遮罩忙碌态和错误，失败后重新开放重试与保留返回入口。
        setState(() {
          _loading = false;
          _readError = '草稿丢弃未完成，正式存档与尚存草稿均保留，请重试或返回。';
        });
      }
    }
  }

  /// 稍后处理只关闭当前编辑路由，保留旧草稿供下次选择。
  void _leaveWithoutDiscard() {
    // 放行状态先重建PopScope，再在下一帧返回，避免返回被旧保护层吞掉。
    setState(() {
      _leaving = true;
      _loading = false;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      // 仅关闭仍为当前的编辑页，不误关上方闹钟或其他覆盖路由。
      if (mounted && (ModalRoute.of(context)?.isCurrent ?? false)) {
        Navigator.pop(context);
      } else if (mounted) {
        // 外部路由抢先覆盖时重新显示阻断层，防止稍后处理后留在未启用保护的编辑器。
        setState(() {
          _leaving = false;
          _ready = false;
          _readError = '返回被其他页面打断，恢复草稿仍保留。请返回并保留草稿，或重新读取。';
        });
      }
    });
  }

  /// 正式保存改变基线后废弃旧的防抖请求，其余内容修改合并为最新快照。
  @override
  void didUpdateWidget(covariant TableDraftGuard oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 放弃后若被外部路由打断退出，后续新编辑重新启用保护，不永久停掉本会话暂存。
    if (_discarded &&
        tableContentKey(oldWidget.document) !=
            tableContentKey(widget.document)) {
      _discarded = false;
      _queuedKey = null;
      _writeError = null;
    }
    // 时间戳一并判断，同值保存也使保存前排队的草稿资格失效。
    if (oldWidget.savedContent != widget.savedContent ||
        oldWidget.document.updatedAt != widget.document.updatedAt) {
      _generation++;
      _debounce?.cancel();
      _queuedKey = null;
      _writeError = null;
      _status = '正式内容已保存';
    }
    _schedule();
  }

  /// 防抖仅覆盖整表已确认快照，不为光标、切周或视图偏好反复写库。
  void _schedule() {
    // 初次恢复选择未完成或已经明确放弃时绝不写入。
    if (!_ready || _discarded || _leaving) return;
    final key = tableContentKey(widget.document);
    // 相同内容共享现有排队任务，避免保存状态重建导致无限循环。
    if (key == _queuedKey) return;
    _debounce?.cancel();
    _status = key == widget.savedContent ? '内容与正式存档一致' : '等待暂存草稿…';
    _debounce = Timer(
      const Duration(milliseconds: 700),
      () => unawaited(_flush()),
    );
  }

  /// 冻结输入后串行写入，旧请求失败只反馈暂存问题，不否认正式保存。
  Future<void> _flush() async {
    _debounce?.cancel();
    // 关闭前的失败读取或明确丢弃不具有生成新草稿的资格。
    if (!_ready || _discarded || _leaving) return;
    final document = widget.document;
    final baseContent = widget.savedContent;
    final baseUpdatedAt = document.updatedAt;
    final key = tableContentKey(document);
    // 最近一次已入队的同内容不重复提交；失败会清除此标记以便重试。
    if (_queuedKey == key) {
      await _queue;
      return;
    }
    _queuedKey = key;
    final generation = _generation;
    _queue = _queue.then((_) async {
      // 正式保存或放弃已经换代时跳过尚未开始的旧任务。
      if (generation != _generation || _discarded) return;
      // 独立草稿写入有自己的错误反馈，不能因副本失败否认正式内容保存。
      try {
        await TableRepository.writeDraft(
          document,
          baseContent: baseContent,
          baseUpdatedAt: baseUpdatedAt,
        );
        // 只发布当前代次结果，旧草稿完成不能覆盖新保存提示。
        if (mounted && generation == _generation && _queuedKey == key) {
          // 仅当前代次结果更新暂存提示，旧请求不能覆盖后来手动保存的状态。
          setState(() {
            _writeError = null;
            _status = key == baseContent ? '内容与正式存档一致' : '草稿已暂存 · 正式内容仍需手动保存';
          });
        }
      } catch (_) {
        // 保留内存编辑供手动保存，失败不虚报草稿已经落盘。
        if (generation == _generation) {
          _queuedKey = null;
          _writeError = '草稿未能暂存，请重试或先手动保存';
          // 页面还在时才发布错误，销毁后的写入仍由队列收尾。
          if (mounted) setState(() {});
        }
      }
    });
    await _queue;
  }

  /// 用户确认放弃后先排空旧写入，再清除副本，防止清理后旧任务重新写回。
  Future<void> _discard() async {
    _debounce?.cancel();
    _generation++;
    // 等待旧写入结束再清理；清理失败保持自动保护可重试，而不是卡住去重标记。
    try {
      await _queue;
      await TableRepository.discardDraft(widget.document.id);
      _discarded = true;
    } catch (_) {
      // 放弃未完成仍留在编辑器，后续相同内容必须可以重新暂存。
      _queuedKey = null;
      _writeError = '草稿清理未完成，当前编辑已保留，可重试暂存或手动保存';
      rethrow;
    }
  }

  /// 退后台补写最近的已确认快照；系统强杀前的最后输入仍可能来不及暂存。
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 前台不重复触发写入，其余状态尽力缩短防抖留下的窗口。
    if (state != AppLifecycleState.resumed) unawaited(_flush());
  }

  /// 移除观察器并补交最终快照，明确放弃的会话不会在销毁时复活草稿。
  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _debounce?.cancel();
    unawaited(_flush());
    super.dispose();
  }

  /// 初始失败使用可重试遮罩，底部持续显示暂存与正式保存的区别。
  @override
  Widget build(BuildContext context) => AppEditGuard(
    hasChanges: () =>
        _ready &&
        !_leaving &&
        tableContentKey(widget.document) != widget.savedContent,
    busy: !_leaving && (widget.busy || _loading),
    message: '${widget.message}\n确认放弃会同时删除这张表的独立恢复草稿。',
    onDiscard: _discard,
    child: Stack(
      children: [
        Column(
          children: [
            Expanded(child: widget.child),
            Material(
              child: SafeArea(
                top: false,
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 4,
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          _writeError ?? _status,
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ),
                      // 暂存失败仅重试副本，不自动提交正式内容。
                      if (_writeError != null)
                        TextButton(
                          onPressed: widget.busy ? null : _flush,
                          child: const Text('重试暂存'),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
        // 错误遮罩自己接收重试/返回；下层编辑必须等待旧草稿读清楚。
        if (_readError != null)
          Positioned.fill(
            child: Material(
              child: Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(_readError!),
                      TextButton(
                        onPressed: _initialize,
                        child: const Text('重试读取'),
                      ),
                      TextButton(
                        onPressed: _leaveWithoutDiscard,
                        child: const Text('返回并保留草稿'),
                      ),
                      TextButton(
                        onPressed: _discardUnreadDraft,
                        child: const Text('丢弃这张表的恢复草稿'),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        // 初读期间用进度提示解释为何暂时不能编辑。
        if (_loading)
          const Positioned.fill(
            child: ColoredBox(
              color: Color(0x66000000),
              child: Center(child: CircularProgressIndicator()),
            ),
          ),
      ],
    ),
  );
}
