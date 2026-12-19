// 职责：已保存笔记的待办直接勾选及含图历史保障；入口saveNotesTask。
// 取舍：正文先提交，后续历史副本失败单独回报，不让用户误以为需重复勾选。
import 'notes_repository.dart';
import 'notes_task_domain.dart';

/// 勾选只改变正文一字；标签、归属、附件和已有恢复草稿保持原样。
Future<String?> saveNotesTask(Note note, int offset, bool checked) async {
  // 回收站、不可读正文不开放快捷写，避免错误内容覆盖原文。
  if (note.isDeleted || note.contentError != null)
    throw StateError('此笔记不能勾选待办');
  final content = toggleNotesTask(note.content, offset, checked);
  // 状态没有改变不制造多余历史或更新时间。
  if (content == note.content) return null;
  final tags = note.tags.toList();
  // 原笔记尚无历史时先留下基线，再允许快捷提交覆盖正文。
  if ((await NotesRepository.listRecovery(note.id, 'history')).isEmpty) {
    await NotesRepository.saveTemplate(
      name: '笔记历史',
      content: note.content,
      tags: tags,
      noteId: note.id,
      session: null,
      recoveryKind: 'history',
      recoveryFolder: note.folderId,
    );
  }
  await NotesRepository.update(note.id, content, expectedContent: note.content);
  // 正文提交之后历史是独立保障阶段，失败必须如实说明边界。
  try {
    await NotesRepository.saveTemplate(
      name: '笔记历史',
      content: content,
      tags: tags,
      noteId: note.id,
      session: null,
      recoveryKind: 'history',
      recoveryFolder: note.folderId,
    );
    return null;
  } // 历史副本失败不回滚已提交正文，也不能诱导再切换一次待办。
  catch (_) {
    // 正文已提交，历史失败不能当作勾选未保存或诱导重做。
    return '待办已保存，但历史快照未保存，请稍后重试保存历史。';
  }
}
