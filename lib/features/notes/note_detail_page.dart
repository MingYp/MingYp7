// ─────────────────────────────────────────────────────────────
// 文件：lib/features/notes/note_detail_page.dart
// 职责：Markdown/私有图片预览与活跃笔记待办直接勾选，回收站始终只读。
// 对外入口：NoteDetailPage；includeDeleted 显式允许回收站预览，默认仅活跃笔记。
// 取舍：只允许活跃笔记待办快捷写；正文读取失败不能显示空笔记或进行勾选。
//       返回只关闭当前路由，回收站页面仍自行负责恢复/删除和确认。
// ─────────────────────────────────────────────────────────────

import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import 'notes_markdown_view.dart';
import 'notes_pdf_export.dart';

import 'notes_editor_domain.dart';
import 'notes_repository.dart';
import 'notes_task_service.dart';
import 'notes_image_export.dart';

// #region 预览与快捷待办
/// 笔记预览页；活跃笔记仅开放待办勾选，回收站始终只读。
class NoteDetailPage extends StatefulWidget {
  /// 回收站调用方须显式允许读取已删除记录，不默认扩大查询范围。
  const NoteDetailPage({
    super.key,
    required this.noteId,
    this.includeDeleted = false,
  });

  /// 从仓库按身份现读，避免只读预览过期的列表正文快照。
  final int noteId;

  /// 是否允许回收站笔记；该入口始终只读，活跃笔记可快捷勾选待办。
  final bool includeDeleted;

  /// 创建笔记详情页状态；正文快照与加载状态都活在下面那个 State 里。
  @override
  State<NoteDetailPage> createState() => _NoteDetailPageState();
}

/// 笔记详情状态：显示完整正文，活跃笔记可勾选待办，回收站保持只读。
///
/// `includeDeleted` 为真时允许读取已删除的笔记，
/// 供回收站预览使用；此时页面不提供任何编辑入口。
class _NoteDetailPageState extends State<NoteDetailPage> {
  // 加载状态独立于内容；null 不同时表示等待和不存在。
  Note? _note;
  bool _loading = true;
  bool _savingTask = false;
  bool _exporting = false;
  final ScrollController _scroll = ScrollController();

  /// 页面拥有阅读位置，待办提交重读后可回到原处。
  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  String? _error;
  String _folderName = '未分类';
  NotesEditorStatistics _statistics = const NotesEditorStatistics(
    characters: 0,
    lines: 0,
  );

  /// 首帧后加载笔记内容。
  @override
  void initState() {
    super.initState();
    _load();
  }

  // 查询明确传 includeDeleted，失败可重试，不把正文错误伪装成空内容。
  Future<void> _load() async {
    if (!mounted) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final Note? note = await NotesRepository.getById(
        widget.noteId,
        includeDeleted: widget.includeDeleted,
      );
      if (!mounted) return;
      if (note == null) throw StateError('笔记已不存在或不在当前范围，请返回列表');
      if (note.contentError != null) throw StateError(note.contentError!);
      final List<NoteFolder> folders = await NotesRepository.listFolders();
      if (!mounted) return;
      String folderName = note.folderId == null ? '未分类' : '文件夹已变化，请返回后刷新';
      for (final NoteFolder folder in folders) {
        if (folder.id == note.folderId) {
          folderName = folder.name;
          break;
        }
      }
      // 加载成功：写入笔记、分类名与统计，页面已销毁则跳过。
      setState(() {
        _note = note;
        _folderName = folderName;
        _statistics = notesEditorStatistics(note.content);
      });
    } catch (error) {
      if (mounted) setState(() => _error = '笔记加载失败：$error');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  /// 详情页布局：标题栏 + 正文 Markdown + 只读的元信息。
  ///
  /// 回收站预览时同样走这里，只是不显示编辑按钮——
  /// 已删除的内容不该还能改。
  @override
  Widget build(BuildContext context) {
    final Note? note = _note;
    return PopScope(
      canPop: !_savingTask && !_exporting,
      child: Scaffold(
        appBar: AppBar(
          title: Text(_loading || _error != null ? '笔记预览' : note!.title),
          actions: [
            IconButton(
              tooltip: '导出完整笔记长图',
              onPressed:
                  _loading ||
                      _savingTask ||
                      _exporting ||
                      _error != null ||
                      note == null
                  ? null
                  : _exportImage,
              icon: const Icon(Icons.image_outlined),
            ),
            // 导出 PDF：只导出纯文字正文，交给系统保存器选位置。
            IconButton(
              tooltip: '导出 PDF（纯文字）',
              onPressed:
                  _loading ||
                      _savingTask ||
                      _exporting ||
                      _error != null ||
                      note == null
                  ? null
                  : _exportPdf,
              icon: const Icon(Icons.picture_as_pdf_outlined),
            ),
          ],
        ),
        body: _loading
            ? const Center(child: CircularProgressIndicator())
            : _error != null
            ? _buildError()
            : _buildPreview(note!),
        bottomNavigationBar: SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: FilledButton.icon(
              onPressed: _savingTask || _exporting
                  ? null
                  : () => Navigator.of(context).pop(),
              icon: const Icon(Icons.arrow_back),
              // 不在回收站预览中误导用户可以直接编辑，恢复入口属于回收站管理页。
              label: const Text('返回上一页'),
            ),
          ),
        ),
      ),
    );
  }

  /// 导出读取已保存完整正文，锁住快捷勾选，避免准备期间两份正文混用。
  Future<void> _exportImage() async {
    // 导航和快捷写入互斥，不能同时修改待办又按旧正文生成图片。
    if (_exporting || _savingTask || _loading || _note == null) return;
    // 返回锁覆盖独立导出路由，不在保存器未返回时关闭宿主。
    setState(() => _exporting = true);
    // 完整正文和图片准备由导出页拥有，宿主页只管理导航互斥。
    try {
      await showNoteImageExport(
        context,
        widget.noteId,
        includeDeleted: widget.includeDeleted,
      );
    } catch (error) {
      // 导出路由错误不改原文，不把图片失败误报为笔记保存失败。
      // 路由异常不改变正文或原图片，实际准备错误由导出页显示。
      if (mounted)
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('长图入口未打开：$error')));
    } finally {
      // 导出、取消和异常都释放快捷写入锁。
      if (mounted) setState(() => _exporting = false);
    }
  }

  /// 导出 PDF：读取已保存正文生成 PDF 字节，交系统保存器保存；不改原文。
  Future<void> _exportPdf() async {
    final Note? note = _note;
    // 导航、导出与快捷写入互斥，避免两份正文混用。
    if (_exporting || _savingTask || _loading || note == null) return;
    setState(() => _exporting = true); // 导出期间锁住快捷写入与重复导出
    try { // 生成或保存失败只提示原因，不改原文
      final Uint8List bytes = encodeNotesPdf(note.title, note.content);
      final String safeName = note.title
          .replaceAll(RegExp(r'[\\/:*?"<>|]'), '_')
          .trim();
      final String fileName = '${safeName.isEmpty ? '笔记' : safeName}.pdf';
      final Uri? saved = await FilePicker.saveFile(
        fileName: fileName,
        bytes: bytes,
        mimeType: 'application/pdf',
        dialogTitle: '保存笔记 PDF',
      );
      // 用户取消保存不提示失败，只在真正保存后提示成功。
      if (mounted && saved != null) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('已导出 PDF（纯文字，不含图片）')),
        );
      }
    } catch (error) {
      // 导出失败不改原文，也不误报为笔记保存失败。
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('导出 PDF 失败：$error')),
        );
      }
    } finally {
      // 导出、取消与异常都释放导出锁。
      if (mounted) setState(() => _exporting = false);
    }
  }

  // 元数据仅占有限高度；多标签区域可滚动，正文仍保持独立阅读区。
  /// 勾选即时提交，先显示真实保存结果，刷新失败不让用户重复切换。
  Future<void> _toggleTask(int offset, bool checked) async {
    final note = _note;
    // 只处理当前活跃快照，提交期间不接受旧复选框事件。
    if (_savingTask ||
        _exporting ||
        _loading ||
        note == null ||
        widget.includeDeleted ||
        note.isDeleted)
      return;
    // 从点击开始锁住返回和全部待办，避免两个快照互相覆盖。
    setState(() => _savingTask = true);
    final position = _scroll.hasClients ? _scroll.offset : 0.0;
    // 历史和正文提交都由服务负责，不能先画成功再碰存储。
    try {
      final warning = await saveNotesTask(note, offset, checked);
      // 历史失败只提示副本问题，不否认已保存的正文状态。
      if (mounted && warning != null)
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(warning)));
    } // 提交失败只报告未保存，不清掉用户原来的笔记内容。
    catch (error) {
      // 快捷提交失败保留原快照，重读前不把勾选状态提前画成成功。
      if (mounted)
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('待办未保存：$error')));
    } finally {
      // 无论结果都重读真实正文，避免旧界面和存档状态分离。
      if (mounted) {
        await _load();
        // 回读结束后才能释放写锁，避免旧勾选再次进入。
        if (mounted) setState(() => _savingTask = false);
        WidgetsBinding.instance.addPostFrameCallback((_) {
          // 正文重新挂载后恢复位置，长清单勾选不会每次跳回第一项。
          if (mounted && _scroll.hasClients)
            _scroll.jumpTo(
              position.clamp(0.0, _scroll.position.maxScrollExtent),
            );
        });
      }
    }
  }

  /// 元数据与正文分开滚动，任务保存期间只冻结写入，不修改附件读取策略。
  Widget _buildPreview(Note note) => SafeArea(
    child: Column(
      children: <Widget>[
        // 已删除的笔记顶部挂一条提示：明确「只读预览、恢复后才能编辑、不会自动删除」。
        if (note.isDeleted)
          Material(
            color: Theme.of(context).colorScheme.secondaryContainer,
            child: const Padding(
              padding: EdgeInsets.all(12),
              child: Row(
                children: <Widget>[
                  Icon(Icons.delete_outline),
                  SizedBox(width: 8),
                  Expanded(child: Text('回收站只读预览：请先恢复再编辑。仅手动清理，不会自动删除。')),
                ],
              ),
            ),
          ),
        // 元数据区（文件夹、图片数、标签）限高 120 并独立滚动：
        // 标签很多时不会把正文挤出屏幕。
        ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 120),
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Wrap(
                spacing: 8,
                runSpacing: 4,
                children: <Widget>[
                  // 所在文件夹；未分类会显示成对应文案（见 _folderName）。
                  Chip(
                    avatar: const Icon(Icons.folder_outlined, size: 18),
                    label: Text(_folderName),
                  ),
                  // 图片数提示：括注「含未引用」，因为正文删掉图片后文件仍可能保留。
                  if (note.images.isNotEmpty)
                    Chip(
                      avatar: const Icon(Icons.image_outlined, size: 18),
                      label: Text('${note.images.length} 张私有图片（含未引用）'),
                    ),
                  // 每个标签一个只读小片。
                  ...note.tags.map((tag) => Chip(label: Text(tag))),
                ],
              ),
            ),
          ),
        ),
        Expanded(
          // 正文 Markdown 预览：共用 NotesMarkdownView，与编辑页预览是同一套渲染。
          child: NotesMarkdownView(
            noteId: note.id,
            content: note.content,
            controller: _scroll,
            onTaskChanged:
                widget.includeDeleted ||
                    note.isDeleted ||
                    _savingTask ||
                    _exporting
                ? null
                : _toggleTask,
          ),
        ),
        // 页脚统计：字数与行数，tooltip 说明口径（含 Markdown 标记、按码点、不计空白）。
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
          child: Tooltip(
            message: '字数包含 Markdown 标记，不计空白；按 Unicode 码点统计。',
            child: Text(
              '${widget.includeDeleted || note.isDeleted
                  ? '只读'
                  : _savingTask
                  ? '正在保存待办'
                  : '预览'} · ${_statistics.characters} 字 · ${_statistics.lines} 行',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ),
        ),
      ],
    ),
  );

  // 错误态不保留旧 Markdown 或元数据展示，避免重试失败后误读上一份快照。
  Widget _buildError() => Center(
    child: Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          const Icon(Icons.error_outline, size: 40),
          const SizedBox(height: 12),
          Text(_error!, textAlign: TextAlign.center),
          const SizedBox(height: 12),
          FilledButton.icon(
            onPressed: _load,
            icon: const Icon(Icons.refresh),
            label: const Text('重试读取'),
          ),
        ],
      ),
    ),
  );
}
// #endregion
