// ─────────────────────────────────────────────────────────────
// 文件：lib/features/notes/note_editor_page.dart
// 职责：Markdown 编辑与预览、独立模板和原文标题目录；保留篇内查找与显式保存。
// 对外入口：NoteEditorPage；noteId 为 null 表示新建，initialFolderId 仅用于新建；
//           成功写入返回 true 通知列表重读；放弃仅清理本页图片暂存，不提交正文/元数据。
// 取舍：正文仍手动提交；独立恢复草稿和最近20份历史不覆盖正文，恢复后也需显式保存。
//       dirty 和字数分别用 ValueListenableBuilder 局部更新，不随每次敲字重建整页；
//       预览保留原文控件及选区，只有显式切换才构建 Markdown。
//       保存可留页继续编辑；首次提交后沿用新身份，后续插图开启新的图片会话。
// ─────────────────────────────────────────────────────────────

import 'dart:async';

import 'package:flutter/foundation.dart' show debugPrint, setEquals;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../theme/app_theme.dart';
import 'notes_editor_domain.dart';
import 'notes_editor_toolbar.dart';
import 'notes_find_domain.dart';
import 'notes_images_domain.dart';
import 'notes_images_service.dart';
import 'notes_markdown_view.dart';
import 'notes_task_domain.dart';
import 'notes_search_domain.dart';
import 'notes_outline_domain.dart';
import 'notes_attachments_domain.dart';
import 'notes_annotation_page.dart';
import 'notes_image_ocr_domain.dart';
import 'notes_attachments_service.dart';
import '../../platform/ocr_service.dart';
import 'notes_repository.dart';
import 'notes_reminders_dialog.dart';
import 'notes_templates_page.dart';
import 'notes_catalog_page.dart' show NotesFolderChoice, chooseNotesFolder;

// #region 编辑器状态
/// 原文编辑页，保持列表点击直接编辑和用户明确保存的习惯。
class NoteEditorPage extends StatefulWidget {
  /// 新建可沿用当前文件夹；已有笔记只使用仓库读回的归属。
  const NoteEditorPage({
    super.key,
    this.noteId,
    this.initialFolderId,
    this.initialTemplateId,
    this.initialSearchKeyword,
  }) : assert(noteId == null || initialTemplateId == null);

  /// 已有笔记身份；新建不提前写数据库，离页放弃不留下空记录。
  final int? noteId;

  /// 仅供新建的默认归属；无值表示未分类，不覆盖已有笔记归属。
  final int? initialFolderId;

  /// 仅新建时从模板填入草稿；不预建笔记，不将模板内容作为已保存基线。
  final int? initialTemplateId;

  /// 列表搜索点击只要求一次原文定位，不自动改正文或保存新的版本。
  final String? initialSearchKeyword;

  /// 创建笔记编辑页状态；正文草稿、分类与脏标记都活在下面那个 State 里。
  @override
  State<NoteEditorPage> createState() => _NoteEditorPageState();
}

/// 查找栏的局部展示快照；仅索引和选区反馈，不参与正文的已保存基线。
class _NotesFindState {
  const _NotesFindState({
    this.matches = const <NotesFindMatch>[],
    this.index = -1,
  });

  // 纯层已冻结匹配集合，页面不增删其中的原文范围。
  final List<NotesFindMatch> matches;
  // -1 表示尚未点击定位，不能把首处误显示为已经选中。
  final int index;
}

/// 笔记编辑页的状态：正文草稿、标签、分类、图片会话与保存流程。
///
/// 三条关键约定：
/// - 原文编辑与预览共用同一份控制器，切换预览不销毁编辑状态；
/// - 有未保存修改时返回要提醒，所以全程维护一个脏标记；
/// - 图片分「已保存的」与「本次会话新加的」两部分，保存前都只在内存里。
class _NoteEditorPageState extends State<NoteEditorPage>
    with WidgetsBindingObserver {
  // 首次保存后把创建结果留在页面内，不能继续把它当作无主键新草稿。
  late int? _noteId = widget.noteId;
  bool _committed = false;
  // 控制器、焦点和滚动由本页持有；切换预览不销毁原文编辑状态。
  final TextEditingController _contentCtrl = TextEditingController();
  final TextEditingController _tagsCtrl = TextEditingController();
  final FocusNode _contentFocus = FocusNode();
  final ScrollController _editorScroll = ScrollController();
  final ScrollController _previewScroll = ScrollController();
  // 查找只在本次原文编辑会话存在，独立通知栏位，敲字不额外重建整页。
  final TextEditingController _findCtrl = TextEditingController();
  final FocusNode _findFocus = FocusNode();
  final GlobalKey _editorFieldKey = GlobalKey();
  final ValueNotifier<_NotesFindState> _findState =
      ValueNotifier<_NotesFindState>(const _NotesFindState());
  bool _findOpen = false;
  // 输入法和关键词选区也会通知 controller；仅文本变化才扫描，避免失去当前命中索引。
  String _lastFindText = '';
  String _lastFindKeyword = '';
  final ValueNotifier<bool> _dirty = ValueNotifier<bool>(false);
  final ValueNotifier<NotesEditorStatistics> _statistics =
      ValueNotifier<NotesEditorStatistics>(
        const NotesEditorStatistics(characters: 0, lines: 0),
      );
  static const int _unfiledValue = -1;

  // 异步边界独立记录；确认离页期间也冻结输入，避免弹窗后的新输入被丢弃。
  bool _loading = true;
  bool _busy = false;
  bool _confirmingExit = false;
  bool _leaving = false;
  bool _preview = false;
  // 代码编辑模式：等宽字体、Tab 缩进与换行自动缩进，只影响编辑体验，不改正文含义。
  bool _codeMode = false;
  // 折叠只隐藏字段，不清理输入、不创建新草稿。
  bool _detailsOpen = false;
  String? _loadError;
  List<NoteFolder> _folders = const <NoteFolder>[];
  int? _folderId;
  TextSelection _editorSelection = const TextSelection.collapsed(offset: 0);

  // 同一份已加载基线包含 folder；标签按集合比较，纯分隔符修改不算脏。
  String _savedContent = '';
  Set<String> _savedTags = <String>{};
  int? _savedFolderId;
  // 会话只暂存本页新选图片；旧附件由仓库保留，不跟随删引用/放弃编辑清理。
  NotesImageSession? _imageSession;
  // 附件会话：非图片文件（PDF/压缩包等）暂存句柄，保存时随正文一起提交。
  NotesAttachmentSession? _attachmentSession;
  int _savedImageCount = 0;
  String _lastCountedText = '';
  String _lastParsedTagText = '';
  NotesEditorTags _tagInput = parseNotesEditorTags('');
  Timer? _draftDebounce;
  Future<void> _draftWork = Future<void>.value();
  bool _recoveryChecked = false;
  String _lastRecoveryKey = '';

  // 缓存无损解析，正文敲字不反复解析标签；含分隔符名称不会被拆坏。
  NotesEditorTags get _parsedTagInput {
    final String text = _tagsCtrl.text;
    if (text != _lastParsedTagText) {
      _lastParsedTagText = text;
      _tagInput = parseNotesEditorTags(text);
    }
    return _tagInput;
  }

  // 写操作共享锁，工具栏和文件夹控件也不能在快照提交期间改变输入。
  bool get _canAct =>
      !_loading &&
      !_busy &&
      !_leaving &&
      !_confirmingExit &&
      _loadError == null;

  /// 首帧前挂上各输入监听，并加载原笔记（若有）。
  ///
  /// 监听正文与标签是为了维护「是否有未保存修改」的脏标记——
  /// 它决定返回时要不要提醒用户。
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _contentCtrl.addListener(_onContentChanged);
    _tagsCtrl.addListener(_checkDirty);
    _findCtrl.addListener(_refreshFind);
    _load();
  }

  // 正文与文件夹全部读好才建立基线；任一失败不能露出可保存的空白编辑器。
  Future<void> _load() async {
    // 离页、写入或离页确认期间禁止重入加载，避免覆盖用户正在提交的草稿。
    if (!mounted || _busy || _leaving || _confirmingExit) return;
    // 整体进入加载态，旧快照不能继续编辑；成功后才发布完整基线。
    setState(() {
      _loading = true;
      _loadError = null;
    });
    // 加载正文、图片与初始状态：任一步失败都转成 _loadError，不让半成品进入编辑器。
    try {
      final int? id = _noteId;
      final Note? note = id == null ? null : await NotesRepository.getById(id);
      // 跨异步边界后先检查页面存活，再决定如何展示读取结果。
      if (!mounted) return;
      // 已有身份不能降级为空草稿，避免一次保存误建新笔记。
      if (id != null && note == null) throw StateError('笔记已不存在或已移入回收站，请返回列表');
      // 正文损坏时禁写，防止空内容覆盖原文件。
      if (note?.contentError != null) throw StateError(note!.contentError!);
      // 回收站内容必须先恢复，编辑器不隐式更改删除状态。
      if (note?.isDeleted == true) throw StateError('回收站笔记不能编辑，请先恢复');
      // 为升级前已有的保存内容补首个版本，首次覆盖前也能回到原文。
      if (note != null &&
          note.content.trim().isNotEmpty &&
          (await NotesRepository.listRecovery(id, 'history')).isEmpty) {
        await NotesRepository.saveTemplate(
          name: '笔记历史',
          content: note.content,
          tags: note.tags.toList(),
          noteId: id,
          session: null,
          recoveryKind: 'history',
          recoveryFolder: note.folderId,
          rawTags: formatNotesEditorTags(note.tags),
        );
      }
      final List<NoteFolder> folders = await NotesRepository.listFolders();
      // 文件夹读取完成后页面可能已返回，不再发布过期结果。
      if (!mounted) return;
      final int? folderId = id == null
          ? widget.initialFolderId
          : note!.folderId;
      // 不将未知归属静默变成未分类，否则一次正文保存就可能改变已有分类。
      if (folderId != null && !folders.any((folder) => folder.id == folderId)) {
        throw StateError('所属文件夹已变化，请返回列表刷新后重试');
      }
      String content = note?.content ?? '';
      Iterable<String> tags = note?.tags ?? <String>{};
      // 模板在所有基础读取成功后才复制图片，失败不会留下半篇可保存草稿。
      if (id == null && widget.initialTemplateId != null) {
        final (String, List<String>, NotesImageSession?) draft =
            await NotesRepository.draftFromTemplate(widget.initialTemplateId!);
        // 编辑器被系统移除时清理新暂存；模板和源笔记仍保持不变。
        if (!mounted) {
          await NotesRepository.discardImageSession(draft.$3);
          return;
        }
        content = draft.$1;
        tags = draft.$2;
        _imageSession = draft.$3;
      }
      // 新草稿的已保存基线仍为空；模板只填入控制器，退出时必须提醒未保存。
      _savedImageCount = note?.images.length ?? 0;
      _savedContent = note?.content ?? '';
      _savedTags = Set<String>.of(note?.tags ?? <String>{});
      _savedFolderId = folderId;
      _folderId = folderId;
      _folders = List<NoteFolder>.unmodifiable(folders);
      _contentCtrl.value = TextEditingValue(
        text: content,
        selection: const TextSelection.collapsed(offset: 0),
      );
      _tagsCtrl.text = formatNotesEditorTags(tags);
      _dirty.value = false;
    } // 初始读取失败保留错误页，禁止空白编辑器覆盖原笔记。
    catch (error) {
      // 读取或复制失败时冻结编辑器，保留错误并允许用户显式重试。
      if (mounted) setState(() => _loadError = '笔记加载失败：$error');
    } finally {
      // 解锁后再计算脏状态，模板内容不能误显示为已保存。
      if (mounted) {
        // 结束加载后仍由错误状态决定是否开放编辑。
        setState(() => _loading = false);
        _checkDirty();
        // 成功读完原文才询问草稿，不能用恢复结果掩盖原笔记读取失败。
        if (_loadError == null && !_recoveryChecked) {
          _recoveryChecked = true;
          unawaited(_finishOpening());
        }
      }
    }
  }

  /// 先完成恢复草稿选择，再对当前真实输入定位搜索词，避免迟到恢复覆盖选区。
  Future<void> _finishOpening() async {
    await _offerDraft();
    // 读取失败、正在离页或已被其他页面覆盖时不抢回光标。
    if (!mounted || !_canAct || !(ModalRoute.of(context)?.isCurrent ?? false))
      return;
    final keyword = widget.initialSearchKeyword;
    // 普通新建或点击笔记入口不改变默认编辑行为。
    if (keyword == null || keyword.trim().isEmpty) return;
    final match = firstNotesSearchMatch(_contentCtrl.text, keyword);
    // 可能只命中标题或原文已有变化，不用估算位置伪造正文命中。
    if (match == null) {
      _showMessage('当前正文没有该搜索词，可能只命中标题或内容已变化');
      return;
    }
    final selection = TextSelection(
      baseOffset: match.start,
      extentOffset: match.end,
    );
    _contentCtrl.selection = selection;
    _editorSelection = selection;
    _contentFocus.requestFocus();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      // 用户已继续输入或离页后不能再把光标拉回旧搜索结果。
      if (!mounted ||
          !_canAct ||
          _preview ||
          _contentCtrl.selection != selection)
        return;
      final field = _editorFieldKey.currentContext;
      // 真实字段未布局时不猜滚动像素，保持当前选区供用户查看。
      if (field == null) return;

      /// 仅在本编辑框内寻找真实排版状态，用原文选区完成滚动。
      void reveal(Element element) {
        // 使用公开编辑接口，兼容折行、字号变化与键盘遮挡。
        if (element is StatefulElement && element.state is EditableTextState) {
          (element.state as EditableTextState).bringIntoView(selection.base);
          return;
        }
        element.visitChildElements(reveal);
      }

      field.visitChildElements(reveal);
    });
  }

  // 光标和输入法 composing 更新不重算字数；只在正文真正改变时扫描文本。
  void _onContentChanged() {
    if (!mounted) return;
    // 代码模式下输入换行时沿用上一行缩进，普通模式不做任何额外改动。
    if (_codeMode && _canAct && !_preview) _autoIndentNewLine();
    // 只记录仍然有效的选区，避免输入法尚未给出选区时覆盖上次有效位置。
    if (_contentCtrl.selection.isValid) {
      _editorSelection = _contentCtrl.selection;
    }
    final String text = _contentCtrl.text;
    // 只有正文真正变化时才重算字数、脏状态与查找结果，光标移动不触发。
    if (text != _lastCountedText) {
      _lastCountedText = text;
      _statistics.value = notesEditorStatistics(text);
      _checkDirty();
      // 查找条打开时同步刷新匹配结果，避免显示过期高亮。
      if (_findOpen) _refreshFind();
    }
  }

  /// 代码模式下输入换行后自动补上上一行的前导空白；只在恰好插入一个换行时生效。
  void _autoIndentNewLine() {
    final TextSelection selection = _contentCtrl.selection;
    // 只有折叠选区且不在输入法组合态时才自动缩进，避免打断中文输入或替换选区。
    if (!selection.isValid ||
        !selection.isCollapsed ||
        _contentCtrl.value.composing.isValid) {
      return;
    }
    final String text = _contentCtrl.text;
    final int cursor = selection.baseOffset;
    // 光标必须紧跟在换行之后，且总长度只比上次多一个字符。
    if (cursor <= 0 || cursor > text.length || text[cursor - 1] != '\n') {
      return;
    }
    if (text.length != _lastCountedText.length + 1) return;
    // 逐段核对前缀与后缀，确认这次变化只是在光标处插入了一个换行。
    if (text.substring(0, cursor - 1) !=
            _lastCountedText.substring(0, cursor - 1) ||
        text.substring(cursor) != _lastCountedText.substring(cursor - 1)) {
      return;
    }
    // 取上一行开头到行尾之间的前导空白作为新行缩进。
    final int searchFrom = cursor - 2;
    final int previousLineStart = searchFrom < 0
        ? 0
        : _lastCountedText.lastIndexOf('\n', searchFrom) + 1;
    final String previousLine = _lastCountedText.substring(
      previousLineStart,
      cursor - 1,
    );
    final RegExpMatch? match = RegExp(r'^[ \t]*').firstMatch(previousLine);
    final String indent = match?.group(0) ?? '';
    // 上一行没有缩进时不必改写正文，直接让正常监听逻辑处理字数与脏状态。
    if (indent.isEmpty) return;
    final String next =
        text.substring(0, cursor) + indent + text.substring(cursor);
    _contentCtrl.value = TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(offset: cursor + indent.length),
    );
  }

  // 只通知脏状态消费区；撤销正文、标签和归属到基线后允许直接退出。
  void _checkDirty() {
    // 加载、提交或离页期间不计算新草稿，避免捕获含混的过渡状态。
    if (!mounted || _loading || _busy || _leaving || _loadError != null) return;
    final NotesEditorTags tags = _parsedTagInput;
    _dirty.value =
        _contentCtrl.text != _savedContent ||
        tags.error != null ||
        !setEquals(tags.tags, _savedTags) ||
        _folderId != _savedFolderId ||
        (_imageSession?.images.isNotEmpty ?? false);
    // 只暂存独立恢复副本，输入停顿后再捕获，避免每个按键都写图片快照。
    _draftDebounce?.cancel();
    _draftDebounce = Timer(
      const Duration(milliseconds: 900),
      () => unawaited(_captureRecovery('draft')),
    );
  }

  /// 退后台时补一次恢复副本；不改已保存正文，也不自动提交笔记。
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 应用暂停是一次尽力保存时机，强杀仍可能早于最后一次成功暂存。
    if (state == AppLifecycleState.paused) unawaited(_captureRecovery('draft'));
  }

  /// 串行捕获含图草稿或手动保存后的版本，暂存失败不谎报正文保存失败。
  Future<void> _captureRecovery(String kind) async {
    // 加载失败或不可编辑阶段不捕获含混快照；空正文草稿也保留用户删空的意图。
    if (!mounted || _loading || _loadError != null || _leaving) return;
    // 非手动版本捕获只允许在可编辑且有改动时执行。
    if (kind == 'draft' && (!_canAct || !_dirty.value)) return;
    final String content = _contentCtrl.text;
    final String rawTags = _tagsCtrl.text;
    final int? id = _noteId;
    final int? folder = _folderId;
    final session = _imageSession;
    final String key = '$id\u0000$folder\u0000$rawTags\u0000$content';
    // 同一份草稿只写一次，光标移动或未改变的字段不重复复制附件。
    if (kind == 'draft' && key == _lastRecoveryKey) return;
    _draftWork = _draftWork.then((_) async {
      // 副本保存串行等待附件读取，失败在队列内消化以允许下次重试。
      try {
        await NotesRepository.saveTemplate(
          name: kind == 'history' ? '笔记历史' : '恢复草稿',
          content: content,
          tags: parseNotesEditorTags(rawTags).tags.toList(),
          noteId: id,
          session: session,
          recoveryKind: kind,
          recoveryFolder: folder,
          rawTags: rawTags,
        );
        // 成功后才推进草稿去重标记，失败后下一次输入仍可重试。
        if (kind == 'draft') _lastRecoveryKey = key;
      } // 恢复副本失败仅影响恢复保障，不能误报已提交正文丢失。
      catch (error) {
        // 暂存副本失败不影响当前输入；明示最新内容未获得恢复保障。
        _showMessage('${kind == 'history' ? '正文已保存，但历史快照' : '恢复草稿'}未保存：$error');
      }
    });
    await _draftWork;
  }

  /// 下次打开明确选择恢复或丢弃，载入副本不改变当前已保存基线。
  Future<void> _offerDraft() async {
    try {
      final rows = await NotesRepository.listRecovery(_noteId, 'draft');
      // 模板新建应先保留用户刚选择的模板，恢复入口留给普通新建或原笔记。
      if (!mounted || rows.isEmpty || widget.initialTemplateId != null) return;
      // 草稿选择弹窗占编辑锁，避免其后异步结果覆盖用户新输入。
      setState(() => _busy = true);
      final bool? restore = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('发现未保存的恢复草稿'),
          content: const Text(
            '可恢复上次成功暂存的正文、标签、文件夹与图片。恢复只填入编辑器，仍需点保存才提交。强行停止前最后的输入不保证已暂存。',
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('丢弃草稿'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('恢复'),
            ),
          ],
        ),
      );
      // 点击外部或系统返回先保留草稿，不代用户选择丢弃。
      if (restore == null || !mounted) return;
      // 只有用户明确恢复才填回编辑器，明确丢弃才删除独立草稿。
      if (restore) {
        // 恢复副本重新分配附件身份，和旧会话清理互不影响。
        await _applyRecovery(rows.first);
      } else {
        // 用户明确丢弃才删除副本，原笔记与历史均不变。
        await NotesRepository.clearRecoveryDraft(_noteId);
        // 副本已不存在，后续重新编辑成同样文字仍必须重新暂存。
        _lastRecoveryKey = '';
      }
    } // 恢复信息失败不动已保存正文，让用户重试读取。
    catch (error) {
      // 读恢复信息失败不能清掉原正文或自动保存空草稿。
      _showMessage('恢复草稿读取失败：$error');
    } finally {
      // 弹窗返回后重新计算脏状态，恢复内容不能显示成已保存。
      if (mounted) {
        // 弹窗结束先解锁再计算脏状态，恢复内容仍须显式保存。
        setState(() => _busy = false);
        _checkDirty();
      }
    }
  }

  /// 恢复正文及独立图片会话，原文件夹已删除时让用户明确选择新归属。
  Future<void> _applyRecovery(Map<String, Object?> row) async {
    int? folder = row['folder_id'] as int?;
    // 原归属缺失需用户先决定迁移，不能在恢复时暗中改成未分类。
    if (folder != null && !_folders.any((item) => item.id == folder)) {
      _showMessage('快照原文件夹已删除，请为恢复草稿明确选择归属；取消则不恢复。');
      final NotesFolderChoice? choice = await chooseNotesFolder(
        context: context,
        folders: _folders,
      );
      // 取消时保留当前编辑内容与恢复快照，不暗中迁到未分类。
      if (choice == null || !mounted) return;
      folder = choice.folderId;
    }
    final snapshot = await NotesRepository.draftFromTemplate(
      row['template_id'] as int,
      ownerNoteId: _noteId,
    );
    // 路由销毁时释放本次新会话，已持久化的恢复快照仍保留。
    if (!mounted) {
      await NotesRepository.discardImageSession(snapshot.$3);
      return;
    }
    await NotesRepository.discardImageSession(_imageSession);
    _imageSession = snapshot.$3;
    _contentCtrl.text = snapshot.$1;
    _tagsCtrl.text = row['raw_tags'] as String;
    // 控制器已填入恢复正文，原保存基线不变，留待用户显式保存。
    setState(() => _folderId = folder);
  }

  /// 历史列表只读摘要，明确选中后恢复到草稿；当前未保存改动先确认放弃。
  Future<void> _history() async {
    // 新建未提交笔记没有历史，加载/保存中不重复打开。
    if (!_canAct || _noteId == null) return;
    _draftDebounce?.cancel();
    // 历史选择与图片会话替换互斥，防止同时插图或保存。
    setState(() => _busy = true);
    // 等待草稿队列后再读取历史，保证附件副本不与会话清理竞争。
    try {
      await _draftWork;
      final rows = await NotesRepository.listRecovery(_noteId, 'history');
      // 页面销毁后不弹历史列表，已保存副本保持不变。
      if (!mounted) return;
      final selected = await showDialog<Map<String, Object?>>(
        context: context,
        builder: (dialogContext) => SimpleDialog(
          title: const Text('最近20个保存历史'),
          children: <Widget>[
            // 无历史时不伪造一次当前版本，用户下一次显式保存后才创建快照。
            if (rows.isEmpty)
              const Padding(
                padding: EdgeInsets.all(16),
                child: Text('暂无历史；后续每次保存保留一个含图快照。'),
              ),
            // 历史只列时间摘要，选中后才读取含图完整快照。
            for (final row in rows)
              SimpleDialogOption(
                onPressed: () => Navigator.pop(dialogContext, row),
                child: Text(
                  DateTime.fromMillisecondsSinceEpoch(row['captured_at'] as int)
                      .toLocal()
                      .toString(),
                ),
              ),
          ],
        ),
      );
      // 取消不更改编辑器。
      if (selected == null || !mounted) return;
      final bool? yes = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('恢复该历史到编辑器？'),
          content: const Text('将替换当前编辑草稿。已保存正文保持不变，恢复后仍需手动保存。'),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('恢复到草稿'),
            ),
          ],
        ),
      );
      // 用户明确确认才替换当前草稿。
      if (yes == true && mounted) await _applyRecovery(selected);
    } // 恢复失败保留原正文，错误不自动触发手动保存。
    catch (error) {
      // 恢复失败留在编辑器，原持久化内容始终不变。
      _showMessage('历史恢复未完成：$error');
    } finally {
      // 重新计算脏状态并安排新的独立草稿副本。
      if (mounted) {
        // 历史操作结束释放锁，再核对恢复内容是否偏离保存基线。
        setState(() => _busy = false);
        _checkDirty();
      }
    }
  }

  // 提示只访问仍挂载的页面；提交失败不能自动关闭编辑器或清空输入。
  void _showMessage(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  /// 释放全部输入控制器与监听；它们都由本 State 创建，必须逐个释放。
  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _draftDebounce?.cancel();
    _contentCtrl.removeListener(_onContentChanged);
    _tagsCtrl.removeListener(_checkDirty);
    _findCtrl.removeListener(_refreshFind);
    _findCtrl.dispose();
    _findFocus.dispose();
    _findState.dispose();
    _contentCtrl.dispose();
    _tagsCtrl.dispose();
    _contentFocus.dispose();
    _editorScroll.dispose();
    _previewScroll.dispose();
    _dirty.dispose();
    _statistics.dispose();
    // 正常放弃/提交已等待清理；路由外部销毁仅补偿本页暂存，不触碰原附件。
    unawaited(
      _draftWork
          .then((_) => NotesRepository.discardImageSession(_imageSession))
          .catchError(
            (Object error, StackTrace stack) => debugPrint('笔记图片暂存清理失败：$error'),
          ),
    );
    super.dispose();
  }
  // #endregion

  // #region 原文字面查找
  // 关键词和正文改变仅重算命中；不应用选区，不触碰 dirty、基线或任何保存入口。
  void _refreshFind() {
    if (!mounted) return;
    final String text = _contentCtrl.text;
    final String keyword = _findCtrl.text;
    if (text == _lastFindText && keyword == _lastFindKeyword) return;
    _lastFindText = text;
    _lastFindKeyword = keyword;
    _findState.value = _NotesFindState(matches: findNotesText(text, keyword));
  }

  // 预览没有可编辑原文选区，因此只在原文开放；开关不会修改正文或清除关键词。
  void _toggleFind() {
    if (!_canAct || _preview) return;
    setState(() => _findOpen = !_findOpen);
    if (_findOpen) {
      _refreshFind();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        // 仅在查找栏确实打开、非预览且可编辑时抢焦点，避免 build 期间直接聚焦。
        if (mounted && _findOpen && !_preview && _canAct) {
          _findFocus.requestFocus();
        }
      });
    } else {
      _contentFocus.requestFocus();
    }
  }

  // 显式上一/下一才选择命中；活跃输入法组合先拒绝定位，避免跳选区提交或破坏输入。
  void _locateFind({required bool previous}) {
    if (!_canAct || _preview || !_findOpen) return;
    final TextEditingValue value = _contentCtrl.value;
    if (value.composing.isValid && !value.composing.isCollapsed) {
      _showMessage('请先完成当前输入，再定位查找结果');
      return;
    }
    final _NotesFindState old = _findState.value;
    final int index = nextNotesFindIndex(
      count: old.matches.length,
      currentIndex: old.index,
      previous: previous,
    );
    if (index < 0) return;
    final NotesFindMatch match = old.matches[index];
    final TextSelection selection = TextSelection(
      baseOffset: match.start,
      extentOffset: match.end,
    );
    // copyWith 只改变选区，正文监听器已有文本比较，选区变化不计算脏状态。
    _contentCtrl.value = value.copyWith(selection: selection);
    _editorSelection = selection;
    _findState.value = _NotesFindState(matches: old.matches, index: index);
    _contentFocus.requestFocus();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _preview || !_findOpen || !_canAct) return;
      if (_contentCtrl.selection != selection) return;
      final BuildContext? field = _editorFieldKey.currentContext;
      if (field == null) return;
      // TextField 不公开内部 key；只在定位时沿本字段查找公开 EditableTextState，
      // 用真实排版 bringIntoView，不以行数估算高度，兼容折行、字号及软键盘。
      void reveal(Element element) {
        // 只对真正编辑控件执行光标可见性操作，避免误滚动预览组件。
        if (element is StatefulElement && element.state is EditableTextState) {
          (element.state as EditableTextState).bringIntoView(selection.extent);
          return;
        }
        element.visitChildElements(reveal);
      }

      field.visitChildElements(reveal);
    });
  }
  // #endregion

  // #region 纯工具应用与预览
  /// 打开当前已保存笔记的提醒管理弹窗；新笔记需先保存取得稳定身份。
  Future<void> _openReminders() async {
    // 不可操作、保存中或正在离页时不叠加弹窗。
    if (!_canAct || _busy || _leaving) return;
    final int? id = _noteId;
    // 未保存笔记没有数据库主键，无法可靠关联提醒，要求先保存。
    if (id == null) {
      _showMessage('请先保存笔记，再设置提醒');
      return;
    }
    final String rawTitle = _contentCtrl.text
        .trim()
        .split('\n')
        .first
        .replaceFirst(RegExp(r'^#+\s*'), '')
        .trim();
    final String title = rawTitle.runes.length > 30
        ? String.fromCharCodes(rawTitle.runes.take(30))
        : rawTitle;
    await showNotesRemindersDialog(
      context,
      noteId: id,
      noteTitle: title.isEmpty ? '未命名笔记' : title,
    );
  }

  // 工具栏只能变换当前原文；一次设置文本与选区，绝不触发仓库写入。
  void _applyTool(NotesMarkdownTool tool) {
    if (!_canAct || _preview) return;
    // 代码模式下点「代码块」先选择语言，再插入带语言的围栏代码块。
    if (tool == NotesMarkdownTool.codeBlock && _codeMode) {
      unawaited(_insertCodeBlockWithLanguage());
      return;
    }
    final NotesEditorChange change = applyNotesMarkdownTool(
      _contentCtrl.text,
      selectionStart: _editorSelection.baseOffset,
      selectionEnd: _editorSelection.extentOffset,
      tool: tool,
    );
    _contentCtrl.value = TextEditingValue(
      text: change.text,
      selection: TextSelection(
        baseOffset: change.selectionStart,
        extentOffset: change.selectionEnd,
      ),
    );
    _contentFocus.requestFocus();
  }

  /// 切换代码编辑模式；只改变字体、Tab 与自动缩进行为，不修改正文或保存状态。
  void _toggleCodeMode() {
    // 不可操作或正在预览时不允许切换，避免预览与编辑样式不一致。
    if (!_canAct || _preview) return;
    setState(() => _codeMode = !_codeMode);
    // 切换后让正文框重新获得焦点，方便用户继续输入代码。
    _contentFocus.requestFocus();
  }

  /// 弹出语言选择列表并插入带语言的围栏代码块；取消则不改正文。
  Future<void> _insertCodeBlockWithLanguage() async {
    final String? language = await showModalBottomSheet<String>(
      context: context,
      builder: (BuildContext sheet) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: <Widget>[
            const ListTile(
              dense: true,
              title: Text('选择代码块语言'),
            ),
            // 每种语言一行；空串表示不标注语言的普通围栏代码块。
            for (final String option in notesCodeBlockLanguages)
              ListTile(
                title: Text(option.isEmpty ? '无语言（普通代码块）' : option),
                onTap: () => Navigator.of(sheet).pop(option),
              ),
          ],
        ),
      ),
    );
    // 用户关闭列表时不做任何修改。
    if (language == null || !mounted || !_canAct || _preview) return;
    final NotesEditorChange change = applyNotesCodeBlock(
      _contentCtrl.text,
      selectionStart: _editorSelection.baseOffset,
      selectionEnd: _editorSelection.extentOffset,
      language: language,
    );
    _contentCtrl.value = TextEditingValue(
      text: change.text,
      selection: TextSelection(
        baseOffset: change.selectionStart,
        extentOffset: change.selectionEnd,
      ),
    );
    _contentFocus.requestFocus();
  }

  /// 代码模式下把硬件键盘的 Tab 变成插入两个空格，避免焦点跳出正文框。
  KeyEventResult _handleEditorKeyEvent(FocusNode node, KeyEvent event) {
    // 只有代码模式、可编辑且按下 Tab 时才接管按键，其他情况交还默认处理。
    if (!_codeMode || !_canAct || _preview) return KeyEventResult.ignored;
    // 只处理 Tab 的按下事件，其他按键或松开事件交还默认逻辑。
    if (event is! KeyDownEvent ||
        event.logicalKey != LogicalKeyboardKey.tab) {
      return KeyEventResult.ignored;
    }
    final TextSelection selection = _contentCtrl.selection;
    // 选区无效或输入法组合中时不改文本，避免破坏输入法状态。
    if (!selection.isValid || _contentCtrl.value.composing.isValid) {
      return KeyEventResult.ignored;
    }
    final String text = _contentCtrl.text;
    const String inserted = '  ';
    _contentCtrl.value = TextEditingValue(
      text: text.replaceRange(selection.start, selection.end, inserted),
      selection: TextSelection.collapsed(offset: selection.start + inserted.length),
    );
    return KeyEventResult.handled;
  }

  // 选图期间冻结正文/选区；取消不改变会话已有图片，也不提前提交正文或笔记身份。
  Future<void> _insertImage() async {
    // 不可操作或正在预览时不允许插图：预览态里改原文会让两边对不上。
    if (!_canAct || _preview) return;
    // 先记下当前正文与选区：选图期间内容可能变化，插回时按这一份计算。
    final String content = _contentCtrl.text;
    final TextSelection selection = _editorSelection;
    // 插图期间锁正文和保存，附件身份不会和另一提交交错。
    setState(() => _busy = true);
    try {
      // 等待已排队的恢复副本，不能在它读取暂存图片时关闭同一会话。
      _draftDebounce?.cancel();
      await _draftWork;
      // 没有会话就开一个：新图的文件副本归属于它，直到笔记保存才转正。
      final NotesImageSession session =
          _imageSession ??
          await NotesRepository.beginImageSession(noteId: _noteId);
      // 等待选区期间页面已销毁：把这个刚开的会话丢掉，不留孤儿。
      if (!mounted) {
        await NotesRepository.discardImageSession(session);
        return;
      }
      _imageSession = session;
      final NoteImage? image = await NotesImagesService.pickImage(session);
      // 同样再查一次；用户取消选图时 pickImage 返回 null，走下面的 return。
      if (!mounted) {
        await NotesRepository.discardImageSession(session);
        return;
      }
      // 系统选图取消即结束，不创建空图片引用。
      if (image == null) return;
      // 把 Markdown 图片引用插到选区处（不覆盖整篇，只替换选中的那一段）。
      final NotesEditorChange change = insertNotesImage(
        content,
        selectionStart: selection.baseOffset,
        selectionEnd: selection.extentOffset,
        image: image,
      );
      // 用计算好的结果替换正文并把光标移到引用之后，方便继续输入。
      _contentCtrl.value = TextEditingValue(
        text: change.text,
        selection: TextSelection(
          baseOffset: change.selectionStart,
          extentOffset: change.selectionEnd,
        ),
      );
      _contentFocus.requestFocus();
      // 明确告诉用户：图片要显式保存，且删掉正文引用不会自动清理已保存的图。
      _showMessage('图片已插入，显式保存后保留私有副本；删除正文引用不会清理已保存图片。');
    } // 插图失败只报告本次操作，原正文和已保存附件保持可用。
    catch (error) {
      // 插图失败：原正文与已保存的图片都不变，只提示原因。
      _showMessage('插图失败，原正文及已保存图片未修改：$error');
    } finally {
      // 无论成败都解锁，并重算脏状态（正文确实被改过）。
      if (mounted) {
        // 任何选图结果都释放编辑锁，用户仍可继续编辑。
        setState(() => _busy = false);
        _checkDirty();
      }
    }
  }

  /// 插入图片并标注：选图 → 打开标注页画线/圈重点 → 保存为新的私有图片副本。
  Future<void> _insertAnnotatedImage() async {
    // 不可操作或正在预览时不允许标注：预览态里改原文会让两边对不上。
    if (!_canAct || _preview) return;
    // 先记下当前正文与选区：选图与标注期间内容可能变化，插回时按这一份计算。
    final String content = _contentCtrl.text;
    final TextSelection selection = _editorSelection;
    // 选图与标注期间锁正文和保存，附件身份不会和另一提交交错。
    setState(() => _busy = true);
    try {
      // 等待已排队的恢复副本，不能在它读取暂存图片时关闭同一会话。
      _draftDebounce?.cancel();
      await _draftWork;
      // 没有会话就开一个：新图的文件副本归属于它，直到笔记保存才转正。
      final NotesImageSession session =
          _imageSession ??
          await NotesRepository.beginImageSession(noteId: _noteId);
      // 等待选区期间页面已销毁：把这个刚开的会话丢掉，不留孤儿。
      if (!mounted) {
        await NotesRepository.discardImageSession(session);
        return;
      }
      _imageSession = session;
      // 先选一张图；取消选择时结束，不创建任何图片引用。
      final Uint8List? picked = await NotesImagesService.pickImageBytes();
      if (!mounted) { // 选图期间页面已关闭则丢弃会话
        await NotesRepository.discardImageSession(session);
        return;
      }
      if (picked == null) return;
      // 打开标注页；用户取消标注时不保留任何副本。
      final Uint8List? annotated = await showNotesAnnotationPage(
        context,
        imageBytes: picked,
      );
      if (!mounted) { // 标注期间页面已关闭则丢弃会话
        await NotesRepository.discardImageSession(session);
        return;
      }
      // 取消标注时按原图插入，保证「画完取消」与「直接插图」结果一致。
      final Uint8List bytes = annotated ?? picked;
      // 标注后统一以 PNG 存为新的私有副本，原始格式不被破坏。
      final NoteImage image = await NotesRepository.stageImage(
        session,
        bytes,
        annotated == null ? '标注原图.png' : '标注图.png',
      );
      // 把 Markdown 图片引用插到选区处（只替换选中的那一段）。
      final NotesEditorChange change = insertNotesImage(
        content,
        selectionStart: selection.baseOffset,
        selectionEnd: selection.extentOffset,
        image: image,
      );
      // 用计算好的结果替换正文并把光标移到引用之后，方便继续输入。
      _contentCtrl.value = TextEditingValue(
        text: change.text,
        selection: TextSelection(
          baseOffset: change.selectionStart,
          extentOffset: change.selectionEnd,
        ),
      );
      _contentFocus.requestFocus();
      // 明确告诉用户：图片要显式保存，且删掉正文引用不会自动清理已保存的图。
      _showMessage('标注图已插入，显式保存后保留私有副本；删除正文引用不会清理已保存图片。');
    } // 标注或插图失败只报告本次操作，原正文与已保存附件保持可用。
    catch (error) {
      _showMessage('插入标注图失败，原正文及已保存图片未修改：$error');
    } finally {
      // 无论成败都解锁，并重算脏状态（正文确实被改过）。
      if (mounted) {
        setState(() => _busy = false); // 无论成败都解锁编辑
        _checkDirty();
      }
    }
  }

  /// 识别图片文字：选图 → 本地 OCR → 把识别文本插入正文选区处。
  ///
  /// 识别全程在设备上完成，图片不上传；识别结果只是正文草稿，用户可继续编辑。
  Future<void> _recognizeImageText() async {
    // 不可操作或正在预览时不允许识别：预览态里改原文会让两边对不上。
    if (!_canAct || _preview) return;
    // 先记下当前正文与选区：选图与识别期间内容可能变化，插回时按这一份计算。
    final String content = _contentCtrl.text;
    final TextSelection selection = _editorSelection;
    // 选图与识别期间锁正文和保存。
    setState(() => _busy = true);
    try { // 选图、识别与插入失败都只报告本次操作，原正文保持可用
      final Uint8List? bytes = await NotesImagesService.pickImageBytes();
      // 用户取消选图时结束，不写入任何内容。
      if (bytes == null) return;
      // 本地识别：图片与文字都不上传任何服务器。
      final OcrResult result = await OcrService.recognize(bytes);
      // 识别结果为空时明确提示，不插入空白段落。
      final String markdown = buildOcrMarkdown(result.lines);
      if (markdown.trim().isEmpty) { // 识别不出文字时不插入空白段落
        _showMessage('没有识别出文字，换一张更清晰的图片试试');
        return;
      }
      // 选区可能反向（起点大于终点），统一按小的在前计算替换区间。
      final int start = selection.baseOffset < selection.extentOffset
          ? selection.baseOffset
          : selection.extentOffset;
      final int end = selection.baseOffset < selection.extentOffset
          ? selection.extentOffset
          : selection.baseOffset;
      // 把识别文本插到选区处（只替换选中的那一段）。
      final String next = content.replaceRange(start, end, markdown);
      // 用计算好的结果替换正文并把光标移到文本之后。
      _contentCtrl.value = TextEditingValue(
        text: next,
        selection: TextSelection.collapsed(offset: start + markdown.length),
      );
      _contentFocus.requestFocus();
      _showMessage('识别完成，文字已插入正文，可继续编辑');
    } // 识别或插入失败只报告本次操作，原正文保持可用。
    catch (error) {
      _showMessage('识别图片文字失败，原正文未修改：$error');
    } finally {
      // 无论成败都解锁，并重算脏状态（正文确实被改过）。
      if (mounted) {
        setState(() => _busy = false); // 识别结束或失败都恢复可编辑状态
        _checkDirty();
      }
    }
  }

  /// 插入附件：选择非图片文件并暂存，把引用写进正文选区处。
  Future<void> _insertAttachment() async {
    // 不可操作或正在预览时不允许插附件：预览态里改原文会让两边对不上。
    if (!_canAct || _preview) return;
    // 先记下当前正文与选区：选文件期间内容可能变化，插回时按这一份计算。
    final String content = _contentCtrl.text;
    final TextSelection selection = _editorSelection;
    // 附件选择期间锁正文与保存，附件身份不会和另一提交交错。
    setState(() => _busy = true);
    try {
      // 没有会话就开一个：新附件的私有副本归属于它，直到笔记保存才转正。
      final NotesAttachmentSession session =
          _attachmentSession ??=
              await NotesAttachmentsService.beginSession(_noteId);
      final NoteAttachment? attachment =
          await NotesAttachmentsService.pickAndStage(session);
      // 用户取消选择时结束，不写入正文引用。
      if (attachment == null) return;
      // 把附件引用插到选区处（只替换选中的那一段）。
      final NotesEditorChange change = insertNotesAttachment(
        content,
        selectionStart: selection.baseOffset,
        selectionEnd: selection.extentOffset,
        attachment: attachment,
      );
      // 用计算好的结果替换正文并把光标移到引用之后。
      _contentCtrl.value = TextEditingValue(
        text: change.text,
        selection: TextSelection(
          baseOffset: change.selectionStart,
          extentOffset: change.selectionEnd,
        ),
      );
      _contentFocus.requestFocus();
      // 明确告诉用户附件需显式保存，删除正文引用不会清理已保存的附件副本。
      _showMessage('附件已插入，显式保存后保留私有副本；删除正文引用不会清理已保存附件。');
    } // 附件选择或插入失败只报告本次操作，原正文与已保存附件保持可用。
    catch (error) {
      _showMessage('插入附件失败，原正文及已保存附件未修改：$error');
    } finally {
      // 无论成败都解锁，并重算脏状态（正文确实被改过）。
      if (mounted) {
        setState(() => _busy = false); // 无论成败都解锁编辑
        _checkDirty();
      }
    }
  }

  // 控制器与编辑控件一直存活；预览结束恢复选区，不把切换视为一次修改。
  void _togglePreview() {
    if (!_canAct) return;
    if (!_preview) {
      if (_contentCtrl.selection.isValid) {
        _editorSelection = _contentCtrl.selection;
      }
      FocusScope.of(context).unfocus();
    }
    setState(() {
      _preview = !_preview;
      // 查找只面向原文，切预览关闭栏位但保留原文选区和关键词，不提交任何修改。
      if (_preview) _findOpen = false;
    });
    if (!_preview) {
      _contentCtrl.selection = _editorSelection;
      _contentFocus.requestFocus();
    }
  }
  // #endregion

  // #region 模板与目录
  // 从当前正文和标签制作独立快照；不会推进笔记基线或关闭正在编辑的图片会话。
  Future<void> _saveTemplate() async {
    // 与笔记保存共用锁，命名弹窗期间也不能改变待复制快照。
    if (!_canAct) return;
    final String content = _contentCtrl.text;
    final NotesEditorTags tags = _parsedTagInput;
    // 不能把无效标签或空正文存为另一种可持久化格式。
    if (tags.error != null || content.trim().isEmpty) {
      _showMessage(tags.error == null ? '正文为空，未保存模板' : '标签格式有误：${tags.error}');
      return;
    }
    // 先冻结输入再命名，取消与失败都保留当前笔记原来的保存状态。
    setState(() => _busy = true);
    // 弹窗、附件复制和事务作为一个完整流程处理，禁止连点重入。
    try {
      final String? name = await showNotesTemplateNameDialog(context);
      // 用户取消无写入副作用，页面被移除时也不再创建模板。
      if (name == null || !mounted) return;
      await NotesRepository.saveTemplate(
        name: name,
        content: content,
        tags: tags.tags.toList(),
        noteId: _noteId,
        session: _imageSession,
      );
      _showMessage('模板已保存；当前笔记的保存状态未改变');
    } catch (error) {
      // 模板失败不影响草稿与附件会话，用户可直接继续编辑或重试。
      _showMessage('模板未保存：$error');
    } finally {
      // 无论结果如何都恢复原草稿操作权限，并重新核对未保存提示。
      if (mounted) {
        setState(() => _busy = false);
        _checkDirty();
      }
    }
  }

  // 按当前草稿生成目录；点标题后切回原文，用控件真实排版滚动而非估算高度。
  Future<void> _openOutline() async {
    // 目录也参与互斥，避免弹窗期间正文变化让源偏移失效。
    if (!_canAct) return;
    final TextRange composing = _contentCtrl.value.composing;
    // 活跃输入法组合先完成，避免定位把组合文字意外提交。
    if (composing.isValid && !composing.isCollapsed) {
      _showMessage('请先完成当前输入，再打开目录');
      return;
    }
    final List<NotesHeading> headings = notesOutline(_contentCtrl.text);
    // 没有标题时给出写法，不弹出一个无法操作的空列表。
    if (headings.isEmpty) {
      _showMessage('暂无正文标题。可用 # 标题、## 小节或下划线式标题建立目录');
      return;
    }
    // 锁定草稿快照直至用户选定标题或关闭目录。
    setState(() => _busy = true);
    NotesHeading? selected;
    // 弹窗使用懒列表，长篇大量标题也不一次构造全部行。
    try {
      bool picked = false;
      selected = await showModalBottomSheet<NotesHeading>(
        context: context,
        isScrollControlled: true,
        builder: (sheetContext) => SafeArea(
          child: SizedBox(
            height: MediaQuery.sizeOf(sheetContext).height * 0.75,
            // 页头也随目录滚动，横屏或大字号时不会挤没标题列表。
            child: ListView.builder(
              itemCount: headings.length + 1,
              itemBuilder: (_, index) {
                // 首项交代跳转模式，避免预览用户误以为目录直接滚动预览。
                if (index == 0) {
                  return const ListTile(
                    title: Text('标题目录 · 定位原文'),
                    subtitle: Text('正文标题按层级排列；不含列表和引用块中的标题。点击后进入原文位置。'),
                  );
                }
                final NotesHeading heading = headings[index - 1];
                return ListTile(
                  contentPadding: EdgeInsetsDirectional.only(
                    start: 16 + (heading.level - 1) * 12.0,
                    end: 16,
                  ),
                  title: Text(heading.title),
                  subtitle: Text('H${heading.level} · 第 ${heading.line} 行'),
                  onTap: () {
                    // 路由退出动画期间只能选一次，避免再次 pop 关闭编辑器。
                    if (picked) return;
                    picked = true;
                    Navigator.of(sheetContext).pop(heading);
                  },
                );
              },
            ),
          ),
        ),
      );
    } finally {
      // 关闭目录即解除锁；定位只改选区，不提交正文、不改变脏状态。
      if (mounted) setState(() => _busy = false);
    }
    // 取消或离页不改变编辑模式和光标。
    if (!mounted || selected == null || !_canAct) return;
    final NotesHeading heading = selected;
    final TextSelection selection = TextSelection(
      baseOffset: heading.start,
      extentOffset: heading.end,
    );
    // 目录明确定位原文；保留原控制器，切预览回来时不重建正文。
    setState(() {
      _preview = false;
      _findOpen = false;
      _editorSelection = selection;
    });
    _contentCtrl.selection = selection;
    _contentFocus.requestFocus();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      // 用户已继续操作时不抢回光标，只完成仍然有效的本次目录定位。
      if (!mounted ||
          _preview ||
          !_canAct ||
          _contentCtrl.selection != selection) {
        return;
      }
      final BuildContext? field = _editorFieldKey.currentContext;
      // 字段尚未布局或已卸载时不猜测位置，也不滚动其他控件。
      if (field == null) return;
      // TextField 内部状态用公开接口定位，兼容折行、横屏、大字号和软键盘。
      void reveal(Element element) {
        // 找到真实 EditableText 后使用当前布局，不以字符数估算滚动比例。
        if (element is StatefulElement && element.state is EditableTextState) {
          (element.state as EditableTextState).bringIntoView(selection.base);
          return;
        }
        element.visitChildElements(reveal);
      }

      field.visitChildElements(reveal);
    });
  }
  // #endregion

  // #region 保存、回收站与离页
  /// 冻结正文与元数据后显式提交；可继续编辑，也可在成功后退出。
  Future<void> _save({bool leave = false}) async {
    // 确认弹窗或其他操作期间不提交，避免保存含混的半份输入。
    if (!_canAct) return;
    final String content = _contentCtrl.text;
    final String rawTags = _tagsCtrl.text;
    final NotesEditorTags tagInput = _parsedTagInput;
    // 无法解析的标签留在输入框供修正，不擅自删除或拆分用户标签。
    if (tagInput.error != null) {
      _showMessage('标签格式有误，未保存：${tagInput.error}');
      return;
    }
    final List<String> tags = tagInput.tags.toList();
    final int? folderId = _folderId;
    // 正文不能只留空白：给一句明确原因就返回，不提交、不标脏。
    if (content.trim().isEmpty) {
      _showMessage('内容为空，未保存');
      return;
    }
    // 提交期间锁定编辑，成功后才推进基线。
    setState(() => _busy = true);
    try {
      // 保存正文会关闭图片会话，先等待已排队草稿完成附件读取。
      _draftDebounce?.cancel();
      await _draftWork;
      int? savedId = _noteId;
      final int imageCount = _imageCount;
      // 新建只发生一次，仓库直接返回已提交身份，不做提交后额外读盘。
      if (savedId == null) {
        final Note saved = await NotesRepository.create(
          content,
          tags: tags,
          folderId: folderId,
          imageSession: _imageSession,
          attachmentSession: _attachmentSession,
        );
        savedId = saved.id;
      } else { // 已有身份走原子更新
        // 已有身份原子更新；留页保存不会生成第二篇笔记。
        await NotesRepository.update(
          savedId,
          content,
          tags: tags,
          folderId: folderId,
          updateFolder: true,
          imageSession: _imageSession,
          attachmentSession: _attachmentSession,
        );
      }
      // 正文已提交后使用冻结参数建历史，即使宿主此时销毁也继续完成副本保障。
      try {
        await NotesRepository.saveTemplate(
          name: '笔记历史',
          content: content,
          tags: tags,
          noteId: savedId,
          session: null,
          recoveryKind: 'history',
          recoveryFolder: folderId,
          rawTags: rawTags,
        );
      } // 正文已经提交，历史失败单独反馈，不能提示重复新建。
      catch (error) {
        // 历史失败不否认正文提交，用户据此决定是否手动再保存一次。
        _showMessage('正文已保存，但历史快照未保存：$error');
      }
      // 清理只依赖已提交身份，不依赖页面存活，防止下次恢复出过期草稿。
      try {
        await NotesRepository.clearRecoveryDraft(widget.noteId);
        // 首次保存前草稿使用空身份，提交后还需清理新身份的残留副本。
        if (savedId != widget.noteId) {
          await NotesRepository.clearRecoveryDraft(savedId);
        }
        // 去重标记只代表真实存在的草稿，清理后不能阻止相同旧内容再次获得恢复保障。
        _lastRecoveryKey = '';
      } // 清理失败不否认正文提交，只提示可能残留旧恢复草稿。
      catch (error) {
        // 清理异常明确为副本问题，不能让用户误以为正文未提交而重复新建。
        _showMessage('正文已保存，旧草稿清理失败：$error');
      }
      // 数据已提交才更新页面基线；图片会话由仓库关闭，后续选图重新创建。
      if (!mounted) return;
      // 正文、标签、归属与图片会话基线同批推进，后续脏判断才可靠。
      setState(() {
        _noteId = savedId;
        _committed = true;
        _savedContent = content;
        _savedTags = tags.toSet();
        _savedFolderId = folderId;
        _savedImageCount = imageCount;
        _imageSession = null;
        // 附件会话已随正文提交，句柄作废避免重复提交同一批附件。
        _attachmentSession = null;
      });
      _dirty.value = false;
      // 只有用户明确选择退出才关闭路由，普通保存保持光标和滚动位置。
      if (leave) {
        _finish(changed: true);
      } else { // 保存成功后清空附件会话
        _showMessage('已保存，可以继续编辑');
      }
    } // 正文提交失败保留全部输入，用户可以修正后再次保存。
    catch (error) {
      // 失败时正文、标签、文件夹都留在编辑器里，用户可以改完重试。
      _showMessage('保存失败，正文、标签和文件夹修改仍留在编辑器：$error');
    } finally {
      // 无论如何都解锁。
      if (mounted) setState(() => _busy = false);
    }
  }

  // 删除仅把已保存记录移入手动回收站；未保存修改不会伪装成已保存内容。
  Future<void> _delete() async {
    // 只有已保存身份且当前可操作时才允许进入回收站确认。
    if (!_canAct || _noteId == null) return;
    // 从确认前就占锁，避免确认期间正文或目标身份变化。
    setState(() => _busy = true);
    // 回收站提交与副本清理分别捕获，不能把清理失败当成删除未提交。
    try {
      final bool? confirmed = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('移入回收站？'),
          content: Text(
            '已保存的正文、私有图片、标签和文件夹归属会保留，可在回收站恢复；不会自动清理。'
            '${_dirty.value ? '\n当前未保存的修改将放弃，不会写入回收站。' : ''}',
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('取消'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('移入回收站'),
            ),
          ],
        ),
      );
      // 用户取消或路由关闭不提交回收站操作。
      if (!mounted || confirmed != true) return;
      // 删除后仓库会拒绝为非活跃身份读图；先排空恢复任务，再丢弃草稿。
      _draftDebounce?.cancel();
      await _draftWork;
      await NotesRepository.clearRecoveryDraft(_noteId);
      await NotesRepository.delete(_noteId!);
      // 删除已提交，不把暂存清理失败误报为可以重复提交的删除失败。
      try {
        await NotesRepository.discardImageSession(_imageSession);
        _imageSession = null;
      } // 删除已经提交后附件暂存清理失败只给附加提示。
      catch (error) {
        _showMessage('已移入回收站，未保存图片暂存清理失败：$error');
      }
      // 仅在当前页面还存在时结束编辑路由，避免关闭后来打开的页面。
      if (mounted) _finish(changed: true);
    } // 回收站事务失败保留编辑内容，不自动丢弃草稿。
    catch (error) {
      _showMessage('移入回收站失败，编辑内容仍保留：$error');
    } finally {
      // 成功、失败和取消均解锁，避免一次异常永久阻止编辑。
      if (mounted) setState(() => _busy = false);
    }
  }

  // 离页确认唯一且不与写入交错；放弃只关页面，不操作数据库。
  Future<void> _requestLeave() async {
    if (!mounted || _leaving || _confirmingExit) return;
    if (_busy) {
      _showMessage('正在提交，请稍候再返回');
      return;
    }
    if (!_dirty.value) {
      await _discardAndFinish();
      return;
    }
    setState(() => _confirmingExit = true);
    try {
      final String? choice = await showDialog<String>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('修改尚未保存'),
          content: const Text('正文、图片、标签或文件夹的改动尚未保存；放弃仅清理本次新选图片暂存，不删除原有图片。'),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, 'edit'),
              child: const Text('继续编辑'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, 'discard'),
              child: const Text('放弃'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, 'save'),
              child: const Text('保存后退出'),
            ),
          ],
        ),
      );
      // 关闭弹窗后先释放编辑互斥，明确选保存时才进入同一提交链路。
      if (!mounted) return;
      setState(() => _confirmingExit = false);
      if (choice == 'save') {
        await _save(leave: true);
      } else if (choice == 'discard') {
        // 放弃只丢本次未提交修改，之前留页保存的内容仍保留。
        await _discardAndFinish();
      }
    } finally {
      if (mounted) setState(() => _confirmingExit = false);
    }
  }

  // 放弃先等待私有暂存清理；失败留在原页可重试，不提交正文/标签/文件夹。
  Future<void> _discardAndFinish() async {
    // 已经离页时不重复清理，防止返回事件关闭父路由。
    if (!mounted || _leaving) return;
    // 丢弃期间暂停编辑，等待所有草稿副本任务退出。
    setState(() => _busy = true);
    try {
      // 用户明确放弃才清恢复副本，异常销毁不走这里，仍可下次恢复。
      _draftDebounce?.cancel();
      await _draftWork;
      await NotesRepository.clearRecoveryDraft(_noteId);
      await NotesRepository.discardImageSession(_imageSession);
      _imageSession = null;
      // 放弃正文时同样放弃附件暂存，避免遗留未提交副本。
      await NotesAttachmentsService.closeSession(_attachmentSession);
      _attachmentSession = null;
      // 清理完成且页面仍在才真正返回，避免留下过期恢复草稿。
      if (mounted) _finish(changed: false);
    } // 清理失败留在编辑页，用户可重试而非静默遗留附件。
    catch (error) {
      _showMessage('未离开：未保存图片暂存无法清理，请重试。$error');
    } finally {
      // 失败释放锁供重试，成功离页后不再发布状态。
      if (mounted) setState(() => _busy = false);
    }
  }

  // 先通知 PopScope 放行，再帧末退出；只有实际成功提交才向列表返回 changed。
  void _finish({required bool changed}) {
    if (!mounted || _leaving) return;
    setState(() => _leaving = true);
    _dirty.value = false;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      // 即使最后放弃了一轮修改，之前留页提交过也需通知列表刷新。
      if (mounted) Navigator.of(context).pop<bool>(changed || _committed);
    });
  }
  // #endregion

  // #region 界面与局部刷新
  // 原文保持稳定 child；菜单分派显式匹配动作，新增操作不会误入删除流程。
  @override
  Widget build(BuildContext context) {
    // Scaffold 作为稳定 child，正文输入只局部更新脏状态和字数，不重建整页。
    return ValueListenableBuilder<bool>(
      valueListenable: _dirty,
      builder: (context, dirty, child) => PopScope<bool>(
        // 允许直接返回的条件很严：已开始离开、或（没有未保存修改且不忙、
        // 不在确认弹窗中、图片会话已经关闭）。
        // 任何一项不满足都拦住，交给 _requestLeave 走确认/保存流程。
        // 所有返回统一排空草稿任务并清理明确放弃的副本，撤回改动后也不能遗留旧草稿。
        canPop: _leaving,
        onPopInvokedWithResult: (didPop, result) {
          // 被拦住时走统一的离页流程（可能有确认弹窗）。
          if (!didPop) _requestLeave();
        },
        child: child!,
      ),
      child: Scaffold(
        appBar: AppBar(
          // 返回键也走同一套离页流程，不绕过未保存检查。
          leading: BackButton(onPressed: _requestLeave),
          title: Text(
            _noteId == null ? '新建笔记' : '编辑笔记',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          actions: <Widget>[
            // 篇内查找：只在可编辑且不在预览时可用（预览里没有可搜索的原文光标）。
            IconButton(
              tooltip: _findOpen ? '关闭篇内查找' : '查找当前原文（英文不区分大小写）',
              onPressed: _canAct && !_preview ? _toggleFind : null,
              icon: Icon(_findOpen ? Icons.search_off : Icons.search),
            ),
            // 保存选项始终可发现，移入回收站只针对已经落库的身份。
            PopupMenuButton<String>(
              tooltip: '编辑更多操作',
              enabled: _canAct,
              onSelected: (String action) {
                // 所有保存共用同一流程，退出与留页只差成功后的导航。
                if (action == 'saveExit') {
                  _save(leave: true);
                } else // 回收站入口沿用确认流程，不直接删除当前输入。
                if (action == 'trash') {
                  // 删除入口只在已有身份时提供，仍经过原有回收站确认。
                  _delete();
                } else // 模板保存建立独立快照，不替代笔记显式保存。
                if (action == 'template') {
                  // 模板是独立保存，不改变笔记保存基线。
                  _saveTemplate();
                } else // 大纲只定位当前正文，不改保存基线。
                if (action == 'outline') {
                  // 目录按当前草稿生成，不要求先保存笔记。
                  _openOutline();
                } else // 历史入口只恢复到草稿，不能直接覆盖已保存正文。
                if (action == 'history') {
                  // 历史恢复只进入未保存草稿，不立即替换持久化正文。
                  _history();
                } else // 提醒管理只服务已保存笔记，不改正文或保存基线。
                if (action == 'reminders') {
                  _openReminders();
                }
              },
              itemBuilder: (_) => <PopupMenuEntry<String>>[
                // 已有笔记才有稳定身份和保存历史。
                if (_noteId != null)
                  const PopupMenuItem<String>(
                    value: 'history',
                    child: Text('历史版本／恢复'),
                  ),
                const PopupMenuItem<String>(
                  value: 'outline',
                  child: Text('标题目录／定位原文'),
                ),
                const PopupMenuItem<String>(
                  value: 'template',
                  child: Text('存为模板'),
                ),
                // 已保存笔记才可设置提醒（提醒表通过笔记主键关联）。
                if (_noteId != null)
                  const PopupMenuItem<String>(
                    value: 'reminders',
                    child: Text('提醒／复习提醒'),
                  ),
                const PopupMenuItem<String>(
                  value: 'saveExit',
                  child: Text('保存后退出'),
                ),
                // 未保存新笔记没有可移入回收站的记录。
                if (_noteId != null)
                  const PopupMenuItem<String>(
                    value: 'trash',
                    child: ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: Icon(Icons.delete_outline),
                      title: Text('移入回收站'),
                    ),
                  ),
              ],
            ),
            Padding(
              // 保存按钮：保存中显示小转圈并禁用，避免连点重复提交。
              padding: const EdgeInsetsDirectional.only(end: 12),
              child: FilledButton(
                onPressed: _canAct ? _save : null,
                style: FilledButton.styleFrom(
                  minimumSize: const Size(64, 40),
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                ),
                child: _busy
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Text('保存'),
              ),
            ),
          ],
        ),
        // 正文三态：加载中 / 加载失败（错误页可重试）/ 编辑器。
        body: _loading
            ? const Center(child: CircularProgressIndicator())
            : _loadError != null
            ? _buildLoadError()
            : _buildEditor(),
      ),
    );
  }

  // 控制区按窗口剩余高度封顶并允许滚动；键盘弹出、查找或分类展开仍为正文留空间。
  Widget _buildEditor() => SafeArea(
    top: false,
    child: Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 760),
        child: LayoutBuilder(
          builder: (context, limits) {
            // 间距随可用高度收缩：高度很小时贴边，中等时 2，正常时 8。
            final double gap = limits.maxHeight < 32
                ? 0
                : (limits.maxHeight < 100 ? 2 : 8);
            return Padding(
              padding: EdgeInsets.fromLTRB(12, gap, 12, gap),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  // 上半部：编辑控件区，最高占可用高度的 48%，内部可滚动。
                  ConstrainedBox(
                    constraints: BoxConstraints(
                      maxHeight: limits.maxHeight * 0.48,
                    ),
                    child: SingleChildScrollView(
                      primary: false,
                      child: _buildControls(),
                    ),
                  ),
                  SizedBox(height: gap),
                  // 中部：正文纸面，占据剩下的全部高度（这是页面的主体）。
                  Expanded(child: _buildPaper()),
                  SizedBox(height: gap),
                  // 底部：标签/分类/状态等辅助信息，最高占 18%，内部可滚动。
                  ConstrainedBox(
                    constraints: BoxConstraints(
                      maxHeight: limits.maxHeight * 0.18,
                    ),
                    child: SingleChildScrollView(
                      primary: false,
                      child: _editorFooter(),
                    ),
                  ),
                ],
              ),
            );
          },
        ),
      ),
    ),
  );

  int get _imageCount => _savedImageCount + (_imageSession?.images.length ?? 0);

  /// 编辑控件行：格式工具、标签、分类、图片栏入口等。
  ///
  /// 这些控件都围绕正文排布但不占正文编辑区，
  /// 所以用横向 Wrap 而不是固定一列——正文才是主体。
  Widget _buildControls() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: <Widget>[
      Wrap(
        spacing: 6,
        runSpacing: 4,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: <Widget>[
          _modeChip('原文', Icons.edit_outlined, false),
          _modeChip('预览', Icons.preview_outlined, true),
          TextButton.icon(
            onPressed: !_canAct
                ? null
                : () {
                    // 收起详情前先让输入框失焦，避免键盘留在被隐藏的标签输入上。
                    if (_detailsOpen)
                      FocusManager.instance.primaryFocus?.unfocus();
                    // 切换文件夹与标签详情的展开状态，仅影响显示不修改草稿。
                    setState(() => _detailsOpen = !_detailsOpen);
                  },
            icon: Icon(_detailsOpen ? Icons.expand_less : Icons.expand_more),
            label: const Text('文件夹与标签'),
          ),
        ],
      ),
      // 详情展开时显示文件夹与标签选择区，收起后不占用正文空间。
      if (_detailsOpen) _buildDetails(),
      // 查找条只在原文模式且查找打开时显示，预览模式不叠加。
      if (_findOpen && !_preview) ...<Widget>[
        const SizedBox(height: 6),
        _buildFindBar(),
      ],
      // 预览模式下隐藏格式工具栏，避免对只读预览做文本变换。
      if (!_preview) ...<Widget>[
        const SizedBox(height: 4),
        NotesEditorToolbar(
          enabled: _canAct,
          onApply: _applyTool,
          onInsertImage: _insertImage,
          onInsertAttachment: _insertAttachment,
          onAnnotateImage: _insertAnnotatedImage,
          onRecognizeImageText: _recognizeImageText,
          codeMode: _codeMode,
          onToggleCodeMode: _toggleCodeMode,
        ),
      ],
    ],
  );

  // 显示两个模式名称，仍通过原切换方法保留原文选区、焦点和预览只读语义。
  Widget _modeChip(String label, IconData icon, bool preview) => ChoiceChip(
    avatar: Icon(icon, size: 18),
    label: Text(label),
    showCheckmark: false,
    selected: _preview == preview,
    onSelected: _canAct
        ? (bool selected) {
            if (selected && preview != _preview) _togglePreview();
          }
        : null,
  );

  // 仍由本页原控制器持有分类；展开和收起不是保存操作。
  Widget _buildDetails() => Card(
    margin: const EdgeInsets.symmetric(vertical: 6),
    child: Padding(
      padding: const EdgeInsets.all(10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          // 文件夹选择：未分类用哨兵值 _unfiledValue 表示，提交时还原成 null。
          InputDecorator(
            decoration: const InputDecoration(
              labelText: '文件夹',
              isDense: true,
              prefixIcon: Icon(Icons.folder_outlined),
            ),
            child: DropdownButtonHideUnderline(
              child: DropdownButton<int>(
                value: _folderId ?? _unfiledValue,
                isDense: true,
                isExpanded: true,
                items: <DropdownMenuItem<int>>[
                  const DropdownMenuItem<int>(
                    value: _unfiledValue,
                    child: Text('未分类'),
                  ),
                  for (final NoteFolder folder in _folders)
                    DropdownMenuItem<int>(
                      value: folder.id,
                      child: Text(folder.name, overflow: TextOverflow.ellipsis),
                    ),
                ],
                onChanged: !_canAct
                    ? null
                    : (int? value) {
                        // 选到哨兵说明是「未分类」，其余是真实文件夹 ID。
                        if (value == null) return;
                        setState(
                          () =>
                              _folderId = value == _unfiledValue ? null : value,
                        );
                        _checkDirty();
                      },
              ),
            ),
          ),
          const SizedBox(height: 8),
          // 标签输入：只读当保存不可用；提示里说明空格/逗号分隔与转义写法。
          TextField(
            controller: _tagsCtrl,
            readOnly: !_canAct,
            decoration: const InputDecoration(
              labelText: '标签',
              hintText: '空格或逗号分隔，如：工作 灵感',
              helperText: r'含空格/逗号名称用"双引号"；\" 和 \\ 用于转义',
              helperMaxLines: 2,
              isDense: true,
              prefixIcon: Icon(Icons.label_outline),
            ),
          ),
          // 只有存在图片时才显示这一行：数量 + 「删引用不删图」的规则。
          if (_imageCount > 0)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                '私有图片 $_imageCount 张 · 删除引用仍保留，随笔记永久删除',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
        ],
      ),
    ),
  );

  // 保持原文控件和定位 Key 在同一索引位置；换装纸面不能丢弃输入法或内部滚动。
  Widget _buildPaper() {
    final ThemeData theme = Theme.of(context);
    // 纸面容器：浅底 + 细边框 + 圆角，两种模式共用同一个外框。
    return Material(
      color: theme.colorScheme.surfaceContainerLowest,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppTheme.radiusCard),
        side: BorderSide(color: theme.colorScheme.outlineVariant),
      ),
      clipBehavior: Clip.antiAlias,
      // IndexedStack 保住原文输入框的 State：切预览再切回来时输入法与滚动位置不丢。
      child: IndexedStack(
        sizing: StackFit.expand,
        index: _preview ? 1 : 0,
        children: <Widget>[
          Focus(
            canRequestFocus: false,
            onKeyEvent: _handleEditorKeyEvent,
            child: TextField(
              key: _editorFieldKey,
              controller: _contentCtrl,
              focusNode: _contentFocus,
              scrollController: _editorScroll,
              readOnly: !_canAct || _preview,
              maxLines: null,
              expands: true,
              textAlignVertical: TextAlignVertical.top,
              keyboardType: TextInputType.multiline,
              // 代码模式改用等宽字体，普通模式保持原字号与行高。
              style: theme.textTheme.bodyLarge?.copyWith(
                height: _codeMode ? 1.4 : 1.55,
                fontFamily: _codeMode ? 'monospace' : null,
              ),
              decoration: InputDecoration(
                hintText: _codeMode
                    ? '代码模式：Tab 插入两个空格，换行自动缩进；点代码块按钮可选语言'
                    : '开始写正文…（支持 Markdown）',
                contentPadding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
                border: InputBorder.none,
                filled: false,
              ),
            ),
          ),
          // 预览只渲染原来的 Markdown 与私有图片，不写文件，也不提交正文。
          if (_preview)
            ValueListenableBuilder<TextEditingValue>(
              valueListenable: _contentCtrl,
              builder: (context, value, child) => NotesMarkdownView(
                controller: _previewScroll,
                noteId: _noteId,
                session: _imageSession,
                content: value.text,
                onTaskChanged: !_canAct
                    ? null
                    : (offset, checked) {
                        // 编辑预览仅更新控制器草稿，沿用原防抖恢复和显式保存，不直接写正文。
                        if (!_canAct || _contentCtrl.text != value.text) return;
                        final text = toggleNotesTask(
                          value.text,
                          offset,
                          checked,
                        );
                        _contentCtrl.value = TextEditingValue(
                          text: text,
                          selection: TextSelection.collapsed(
                            offset: (offset + 1).clamp(0, text.length),
                          ),
                        );
                      },
              ),
            )
          else
            const SizedBox.expand(),
        ],
      ),
    );
  }

  // 草稿状态和字数各自局部刷新；全空的新建页不冒称已经保存。
  Widget _editorFooter() => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 4),
    child: Wrap(
      alignment: WrapAlignment.spaceBetween,
      spacing: 10,
      runSpacing: 4,
      children: <Widget>[
        ValueListenableBuilder<bool>(
          valueListenable: _dirty,
          builder: (context, dirty, child) => Text(
            '${_preview ? '预览 · ' : ''}${dirty ? '有未保存修改' : (_noteId == null ? '尚未保存' : '无未保存修改')}',
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
              color: dirty ? Theme.of(context).colorScheme.primary : null,
            ),
          ),
        ),
        Tooltip(
          message: '字数包含 Markdown 标记，不计空白；按 Unicode 码点统计。',
          child: ValueListenableBuilder<NotesEditorStatistics>(
            valueListenable: _statistics,
            builder: (context, stats, child) => Text(
              '${stats.characters} 字 · ${stats.lines} 行${_imageCount == 0 ? '' : ' · $_imageCount 张图'}',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ),
        ),
      ],
    ),
  );

  // 窄屏把导航与输入分行；结果局部刷新，数量表示全篇非重叠字面命中而非当前视口。
  Widget _buildFindBar() => ValueListenableBuilder<_NotesFindState>(
    valueListenable: _findState,
    builder: (context, state, child) => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        // 关键词输入：提交（回车）才跳转，不逐字滚动正文。
        TextField(
          controller: _findCtrl,
          focusNode: _findFocus,
          readOnly: !_canAct,
          textInputAction: TextInputAction.search,
          onSubmitted: (_) => _locateFind(previous: false),
          decoration: const InputDecoration(
            labelText: '查找当前原文',
            hintText: '字面匹配；英文不区分大小写',
            isDense: true,
            border: OutlineInputBorder(),
          ),
        ),
        Row(
          children: <Widget>[
            Expanded(
              child: Text(
                // 计数口径：没命中时区分「还没输入」与「0 处命中」；
                // 有命中时显示当前第几处 / 总处数（总数是全篇非重叠命中）。
                state.matches.isEmpty
                    ? (_findCtrl.text.isEmpty ? '输入关键词' : '0 处命中')
                    : '${state.index < 0 ? "—" : state.index + 1} / ${state.matches.length} 处',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
            // 上一处：没有命中或不可编辑时禁用，否则循环跳到上一处。
            IconButton(
              tooltip: '上一处（循环）',
              onPressed: _canAct && state.matches.isNotEmpty
                  ? () => _locateFind(previous: true)
                  : null,
              icon: const Icon(Icons.keyboard_arrow_up),
            ),
            // 下一处：与上一处对称。
            IconButton(
              tooltip: '下一处（循环）',
              onPressed: _canAct && state.matches.isNotEmpty
                  ? () => _locateFind(previous: false)
                  : null,
              icon: const Icon(Icons.keyboard_arrow_down),
            ),
          ],
        ),
      ],
    ),
  );

  // 读取失败只允许重读和返回；不提供保存以防用失败的空内容覆盖旧正文。
  Widget _buildLoadError() => Center(
    child: Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          const Icon(Icons.error_outline, size: 40),
          const SizedBox(height: 12),
          Text(_loadError!, textAlign: TextAlign.center),
          const SizedBox(height: 16),
          FilledButton.icon(
            onPressed: _load,
            icon: const Icon(Icons.refresh),
            label: const Text('重试读取'),
          ),
        ],
      ),
    ),
  );
  // #endregion
}
