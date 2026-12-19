// ─────────────────────────────────────────────────────────────
// 文件：lib/features/notes/notes_reminders_dialog.dart
// 职责：笔记提醒管理弹窗：查看、添加「到点提醒」与「1/2/4/7/15/30 天复习提醒」、删除提醒。
// 对外入口：showNotesRemindersDialog。
// 取舍：先落库再调度通知；调度失败记录仍保留并提示用户可重试；到期时刻已过的提醒不调度。
//       UI 从数据库重读列表，不在内存中假装保存成功。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import 'notes_reminder_repository.dart';
import 'notes_reminder_service.dart';
import 'notes_reminders_domain.dart';

// #region 入口
/// 打开某篇已保存笔记的提醒管理弹窗；需要稳定的笔记主键与当前标题。
Future<void> showNotesRemindersDialog(
  BuildContext context, {
  required int noteId,
  required String noteTitle,
}) => showDialog<void>(
  context: context,
  builder: (_) => _NotesRemindersDialog(noteId: noteId, noteTitle: noteTitle),
);
// #endregion

// #region 弹窗
/// 提醒管理弹窗的状态：提醒列表、加载/保存标记与错误提示。
class _NotesRemindersDialog extends StatefulWidget {
  /// 构造：传入笔记主键与当前标题，用于列表查询与通知文本。
  const _NotesRemindersDialog({required this.noteId, required this.noteTitle});

  /// 所属笔记主键。
  final int noteId;

  /// 笔记标题，仅用于通知正文展示。
  final String noteTitle;

  /// 创建弹窗状态。
  @override
  State<_NotesRemindersDialog> createState() => _NotesRemindersDialogState();
}

/// 提醒管理弹窗的状态：已保存提醒、加载标记与忙碌标记。
class _NotesRemindersDialogState extends State<_NotesRemindersDialog> {
  List<NoteReminder> _items = <NoteReminder>[];
  bool _loading = true;
  bool _busy = false;
  String? _error;

  /// 弹窗创建后读取该笔记的全部提醒。
  @override
  void initState() {
    super.initState();
    _load();
  }

  /// 从数据库重读提醒列表；失败保留旧列表并显示原因。
  Future<void> _load() async {
    try {
      final List<NoteReminder> items =
          await NotesReminderRepository.listForNote(widget.noteId);
      // 读取期间弹窗可能已关闭，此时不再更新 State。
      if (!mounted) return;
      setState(() {
        _items = items;
        _loading = false;
        _error = null;
      });
    } catch (error) {
      // 读取失败时结束加载并显示可重试提示。
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '读取提醒失败：$error';
      });
    }
  }

  /// 申请通知权限并返回是否已获得授权；异常视为未授权而不阻断记录保存。
  Future<bool> _ensurePermission() async {
    try {
      return await NotesReminderService.requestPermissionIfNeeded();
    } catch (_) {
      return false;
    }
  }

  /// 添加一条一次性笔记提醒：选择日期与时间并保存，随后安排通知。
  Future<void> _addNoteReminder() async {
    // 保存/加载进行中不叠加系统选择器。
    if (_busy) return;
    final DateTime now = DateTime.now();
    final DateTime? date = await showDatePicker(
      context: context,
      initialDate: now,
      firstDate: DateTime(now.year, now.month, now.day),
      lastDate: DateTime(now.year + 5, 12, 31),
    );
    // 用户取消日期选择时不做修改。
    if (date == null || !mounted) return;
    final TimeOfDay? time = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(now.add(const Duration(hours: 1))),
    );
    // 用户取消时间选择时不做修改。
    if (time == null || !mounted) return;
    final DateTime due = DateTime(
      date.year,
      date.month,
      date.day,
      time.hour,
      time.minute,
    );
    // 到点时刻已经过去时提示用户另选时间，不保存一条立刻过期的提醒。
    if (!due.isAfter(DateTime.now())) {
      setState(() => _error = '提醒时间需要晚于现在');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    final bool granted = await _ensurePermission();
    try {
      final int id = await NotesReminderRepository.add(
        noteId: widget.noteId,
        kind: NoteReminderKind.note,
        dueAt: due,
      );
      final NoteReminder created = NoteReminder(
        id: id,
        noteId: widget.noteId,
        kind: NoteReminderKind.note,
        dueAt: due,
      );
      // 记录已保存；调度失败仅提示，不影响已经写入的提醒记录。
      try {
        await NotesReminderService.schedule(created, noteTitle: widget.noteTitle);
      } catch (_) {
        if (mounted) {
          setState(() => _error = '提醒已保存，但系统通知未能安排，请检查通知权限后重试');
        }
      }
      await _load();
      // 保存期间弹窗可能已关闭，此时不再提示。
      if (!mounted) return;
      // 权限被拒绝时明确说明提醒可能不会送达，不假装成功。
      if (!granted) {
        setState(() => _error = '系统通知权限未开启，提醒可能不会送达');
      }
    } catch (error) {
      // 写入数据库失败时显示原因，保留原列表。
      if (!mounted) return;
      setState(() => _error = '保存提醒失败：$error');
    } finally {
      // 无论成功失败都恢复操作按钮可用状态。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 添加间隔复习提醒：以当前时刻为基准推后 1、2、4、7、15、30 天各一条。
  Future<void> _addReviewReminders() async {
    // 保存/加载进行中时不重复添加整组复习提醒。
    if (_busy) return;
    final List<DateTime> times = buildReviewReminderTimes(DateTime.now());
    setState(() {
      _busy = true;
      _error = null;
    });
    final bool granted = await _ensurePermission();
    int saved = 0;
    int scheduleFailed = 0;
    // 逐条落库并调度；单条失败不影响其余提醒保存。
    for (final DateTime due in times) {
      try {
        final int id = await NotesReminderRepository.add(
          noteId: widget.noteId,
          kind: NoteReminderKind.review,
          dueAt: due,
        );
        saved++;
        final NoteReminder created = NoteReminder(
          id: id,
          noteId: widget.noteId,
          kind: NoteReminderKind.review,
          dueAt: due,
        );
        // 单个通知调度失败只计数，最后统一提示用户。
        try {
          await NotesReminderService.schedule(
            created,
            noteTitle: widget.noteTitle,
          );
        } catch (_) {
          scheduleFailed++;
        }
      } catch (_) {
        // 单条数据库写入失败仅跳过该条，其他档位继续保存。
      }
    }
    await _load();
    // 保存期间弹窗可能已关闭，此时不再更新错误提示。
    if (!mounted) return;
    setState(() {
      _busy = false;
      // 根据授权与调度结果给出准确提示，不把未授权说成已送达。
      if (saved == 0) {
        _error = '复习提醒保存失败，请稍后重试';
      } else if (!granted) {
        _error = '已保存 $saved 条复习提醒，但系统通知权限未开启，提醒可能不会送达';
      } else if (scheduleFailed > 0) {
        _error = '已保存 $saved 条复习提醒，其中 $scheduleFailed 条通知未能安排';
      } else {
        _error = null;
      }
    });
  }

  /// 删除一条提醒：先取消对应待触发通知，再删数据库记录并刷新列表。
  Future<void> _delete(NoteReminder reminder) async {
    final int? id = reminder.id;
    // 未落库的记录没有可取消的通知；忙碌时也不并发删除。
    if (_busy || id == null) return;
    setState(() => _busy = true);
    try {
      // 取消通知失败不应阻止删除记录，后面仍会重读列表。
      try {
        await NotesReminderService.cancel(id);
      } catch (_) {
        // 通知插件不可用时仍继续删记录。
      }
      await NotesReminderRepository.delete(id);
      await _load();
    } catch (error) {
      // 删除失败时显示原因，保留原记录。
      if (mounted) setState(() => _error = '删除提醒失败：$error');
    } finally {
      // 恢复按钮可用状态。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 弹窗布局：标题、说明、两个添加入口、提醒列表与错误提示。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return AlertDialog(
      title: Text('提醒 · ${widget.noteTitle.isEmpty ? '未命名笔记' : widget.noteTitle}'),
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            const Text(
              '提醒保存在本机并通过系统通知触发；系统可能延迟送达，关闭通知权限或强行停止应用后可能收不到。',
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: <Widget>[
                FilledButton.icon(
                  // 忙碌中禁用按钮，避免重复添加。
                  onPressed: _busy ? null : _addNoteReminder,
                  icon: const Icon(Icons.alarm_add, size: 18),
                  label: const Text('添加到点提醒'),
                ),
                OutlinedButton.icon(
                  // 一次性添加整组间隔复习提醒，忙碌中禁用。
                  onPressed: _busy ? null : _addReviewReminders,
                  icon: const Icon(Icons.replay, size: 18),
                  label: const Text('加 1/2/4/7/15/30 天复习'),
                ),
              ],
            ),
            // 读取中显示细进度条，不阻塞弹窗框架。
            if (_loading) const LinearProgressIndicator(minHeight: 2),
            // 有错误时显示原因，用户可修正后重试。
            if (_error != null) ...<Widget>[
              const SizedBox(height: 6),
              Text(
                _error!,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.error,
                ),
              ),
            ],
            const SizedBox(height: 10),
            // 提醒可能较多，用可滚动列表限制高度。
            Flexible(
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    // 没有任何提醒时给出说明，不显示空白区域。
                    if (!_loading && _items.isEmpty)
                      const Padding(
                        padding: EdgeInsets.symmetric(vertical: 12),
                        child: Text('还没有提醒。点上面的按钮设置到点提醒或复习提醒。'),
                      ),
                    // 每条提醒显示类型、时间与删除按钮。
                    for (final NoteReminder item in _items)
                      ListTile(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        leading: Icon(
                          item.kind == NoteReminderKind.review
                              ? Icons.replay
                              : Icons.alarm,
                          size: 20,
                        ),
                        title: Text(item.kind.label),
                        subtitle: Text(formatNoteReminderTime(item.dueAt)),
                        trailing: IconButton(
                          tooltip: '删除这条提醒',
                          onPressed: _busy || item.id == null
                              ? null
                              : () => _delete(item),
                          icon: const Icon(Icons.delete_outline, size: 20),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('关闭'),
        ),
      ],
    );
  }
}
// #endregion
