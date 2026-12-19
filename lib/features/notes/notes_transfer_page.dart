// ─────────────────────────────────────────────────────────────
// 文件：lib/features/notes/notes_transfer_page.dart
// 职责：正文导入及 MD/TXT/私有图片 ZIP 逐篇导出对话框，明确格式及部分完成计数。
// 对外入口：showNotesImportDialog()、showNotesExportDialog()，供笔记列表直接调用。
// 取舍：页面不直接读写文件、不逐篇创建笔记；全部副作用交给 transfer service。
//       导入显式确认后一次提交；导出每篇由 Android 系统保存器选位置，不能自动回滚。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import 'notes_domain.dart';
import 'notes_transfer_domain.dart';
import 'notes_transfer_service.dart';

// #region 固定公开入口
/// 返回 null 表示取消；仅在整批 importTexts 已提交后返回新增篇数供列表刷新。
Future<int?> showNotesImportDialog({
  required BuildContext context,
  int? folderId,
}) {
  return showDialog<int>(
    context: context,
    // 显式取消按钮让读取/提交状态不会因误点遮罩而遗失结果。
    barrierDismissible: false,
    builder: (_) => _NotesImportDialog(folderId: folderId),
  );
}

/// 返回已确认独立写出的篇数；对话框自行报告取消/失败，不要求调用方推测结果。
Future<int> showNotesExportDialog({
  required BuildContext context,
  required List<Note> notes,
}) async {
  // 导出范围在入口冻结，外部列表刷新或选择变化不会扩大正在执行的批次。
  final List<Note> snapshot = List<Note>.unmodifiable(notes);
  final int? exported = await showDialog<int>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _NotesExportDialog(notes: snapshot),
  );
  return exported ?? 0;
}
// #endregion

// #region 导入：明确编码、整批读取、确认后一次提交
// 私有对话框只持有本次临时选择，关闭不会留下正文备份或全局导入状态。
class _NotesImportDialog extends StatefulWidget {
  const _NotesImportDialog({this.folderId});

  // 由调用者传入明确的当前文件夹；null 沿用契约表示未分类。
  final int? folderId;

  /// 创建导入弹窗状态；待导入批次与忙碌状态都活在下面那个 State 里。
  @override
  State<_NotesImportDialog> createState() => _NotesImportDialogState();
}

// 忙碌状态同时限制按钮和返回，避免用户在原子提交中误以为已经取消。
class _NotesImportDialogState extends State<_NotesImportDialog> {
  NotesTextEncoding _encoding = NotesTextEncoding.utf8;
  NotesImportBatch? _batch;
  bool _busy = false;
  String? _busyLabel;
  String? _error;

  // 编码变化使旧预读批次失效，必须重新选择读取，不能拿旧正文冒充新编码结果。
  void _changeEncoding(NotesTextEncoding? encoding) {
    if (encoding == null || _busy) return;
    setState(() {
      _encoding = encoding;
      _batch = null;
      _error = null;
    });
  }

  // 来源读取失败只显示错误；服务尚未调用仓库，因此没有部分导入可撤销。
  Future<void> _pick() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _busyLabel = '选择并严格读取全部正文…';
      _batch = null;
      _error = null;
    });
    try {
      final NotesImportBatch? batch =
          await NotesTransferService.pickImportTexts(encoding: _encoding);
      if (!mounted) return;
      if (batch == null) {
        setState(() => _busy = false);
        Navigator.of(context).pop();
        return;
      }
      setState(() => _batch = batch);
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
  } finally {
    if (mounted) {
      // 页面还在才解锁并清进度文案；批次结束后导入列表恢复可编辑。
      setState(() {
          _busy = false;
          _busyLabel = null;
        });
      }
    }
  }

  // 冻结已确认的批次，只调用一次服务提交；失败允许原批重试，不覆盖旧笔记。
  Future<void> _commit() async {
    final NotesImportBatch? batch = _batch;
    if (_busy || batch == null) return;
    // 整批提交前锁住界面并显示正在处理第几篇，避免中途重复点击。
    setState(() {
      _busy = true;
      _busyLabel = '正在一次提交 ${batch.documents.length} 篇新笔记…';
      _error = null;
    });
    try {
      final int imported = await NotesTransferService.importBatch(
        batch,
        folderId: widget.folderId,
      );
      if (!mounted) return;
      setState(() => _busy = false);
      // 返回值只在成功提交后产生，主列表据此刷新，而非把预读成功当导入成功。
      Navigator.of(context).pop(imported);
    } catch (error) {
      // 失败只记在弹窗里：明确说明整批未新增、原笔记没被覆盖，用户可以重试。
      if (mounted) {
        setState(() => _error = '本批导入失败，未新增本批笔记；原笔记未覆盖。原因：$error');
      }
  } finally {
    if (mounted) {
      // 无论成功失败都解锁，让用户能关闭弹窗或重新选择文件。
      setState(() {
          _busy = false;
          _busyLabel = null;
        });
      }
    }
  }

  /// 导入弹窗布局：待导入批次预览 + 冲突处理选项 + 取消/导入。
  ///
  /// 忙碌期间用 PopScope 拦住返回：原子提交进行中关掉弹窗
  /// 会让用户误以为已经取消，实际写入可能还在继续。
  @override
  Widget build(BuildContext context) {
    final NotesImportBatch? batch = _batch;
    return PopScope<int>(
      canPop: !_busy,
      child: AlertDialog(
        title: const Text('导入正文为新笔记'),
        content: SizedBox(
          width: 440,
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                const Text(
                  '仅支持 MD/TXT 正文，不导入 ZIP、标签或备份元数据。'
                  '\n所有文件均新增为独立笔记，不覆盖、不按正文去重；空文件也会新增。',
                ),
                const SizedBox(height: 12),
                // 编码必须在应用可见地选择，默认值不因 UTF-8 失败而偷偷变化。
                InputDecorator(
                  decoration: const InputDecoration(
                    labelText: '本批文件编码',
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                  child: DropdownButtonHideUnderline(
                    // 编码下拉：保存中禁用；切换编码会清掉已选批次（需重新读取文件）。
                    child: DropdownButton<NotesTextEncoding>(
                      value: _encoding,
                      isExpanded: true,
                      isDense: true,
                      onChanged: _busy ? null : _changeEncoding,
                      items: const <DropdownMenuItem<NotesTextEncoding>>[
                        DropdownMenuItem(
                          value: NotesTextEncoding.utf8,
                          child: Text('UTF-8（默认，严格读取）'),
                        ),
                        DropdownMenuItem(
                          value: NotesTextEncoding.gbk,
                          child: Text('GBK（由我明确选择，严格读取）'),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                // 两条口径：编码整批统一；坏字节直接拒绝整批，不做替换掩盖。
                const Text(
                  '编码应用于本批全部文件；不同编码的文件请分批导入。'
                  '\n坏字节会拒绝整批，不会用替换字符掩盖乱码。',
                ),
                const SizedBox(height: 8),
                // 显示导入位置（未分类 / 当前文件夹），让用户确认这批会放哪。
                Text(widget.folderId == null ? '导入位置：未分类' : '导入位置：当前选中的文件夹'),
                const SizedBox(height: 12),
                // 选文件入口：已选过则文案变「重新选择文件」。
                OutlinedButton.icon(
                  onPressed: _busy ? null : _pick,
                  icon: const Icon(Icons.file_open_outlined),
                  label: Text(batch == null ? '选择 MD/TXT 文件（可多选）' : '重新选择文件'),
                ),
                if (batch != null) ...<Widget>[
                  const SizedBox(height: 12),
                  // 批次摘要：读到了几个文件、确认后会新增几篇。
                  Text(
                    '已完整读取 ${batch.documents.length} 个文件；'
                    '确认后一次新增 ${batch.documents.length} 篇。',
                  ),
                  const SizedBox(height: 4),
                  // 文件名和字数用于确认范围，不从来源名生成新的正文标题或标签。
                  for (final NotesImportDocument document in batch.documents)
                    ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      leading: const Icon(Icons.description_outlined),
                      title: Text(document.name),
                      subtitle: Text(
                        // 副标题：正文标题（取正文而非文件名）+ 字数 + 空正文提示。
                        '${extractTitle(document.content)}'
                        ' · ${document.content.runes.length} 字符'
                        '${document.content.isEmpty ? '（空正文，仍会新增）' : ''}',
                      ),
                    ),
                ],
                // 提交中的进度条与当前阶段说明。
                if (_busy) ...<Widget>[
                  const SizedBox(height: 12),
                  const LinearProgressIndicator(),
                  const SizedBox(height: 8),
                  Text(_busyLabel ?? '处理中…'),
                ],
                // 失败原因（如编码不匹配整批拒绝）以错误色显示。
                if (_error != null) ...<Widget>[
                  const SizedBox(height: 12),
                  Text(
                    _error!,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
        actions: <Widget>[
          // 取消：未提交就关闭；提交期间禁用。
          TextButton(
            onPressed: _busy ? null : () => Navigator.of(context).pop(),
            child: const Text('取消'),
          ),
          // 确认新增：必须选过文件（batch 非空），且未在提交中。
          FilledButton(
            onPressed: _busy || batch == null ? null : _commit,
            child: Text(
              batch == null ? '新增笔记' : '确认新增 ${batch.documents.length} 篇',
            ),
          ),
        ],
      ),
    );
  }
}
// #endregion

// #region 导出：逐篇位置选择与不可误报的部分完成结果
// 一次对话框只执行一次导出；部分停止后关闭返回已完成数，不自动重复已导出篇目。
class _NotesExportDialog extends StatefulWidget {
  const _NotesExportDialog({required this.notes});

  // 调用入口已经冻结范围，服务会再次冻结以保证异步操作不读变化的外部列表。
  final List<Note> notes;

  /// 创建导出弹窗状态；导出结果与进行状态都活在下面那个 State 里。
  @override
  State<_NotesExportDialog> createState() => _NotesExportDialogState();
}

// 保存时只接受系统保存器的取消，不让页面离开掩盖正在保存的某一篇。
class _NotesExportDialogState extends State<_NotesExportDialog> {
  NotesExportFormat _format = NotesExportFormat.markdown;
  bool _busy = false;
  int _exported = 0;
  String? _currentFile;
  NotesExportResult? _result;

  // 副作用全部由服务顺序执行；UI 仅展示进度及最后的成功/取消/失败快照。
  Future<void> _start() async {
    if (_busy || _result != null || widget.notes.isEmpty) return;
    setState(() => _busy = true);
    final NotesExportResult result = await NotesTransferService.exportNotes(
      notes: widget.notes,
      format: _format,
      onProgress: (int exported, int total, String fileName) {
    if (!mounted) return;
    // 每导出一篇就更新进度；页面已卸载则不再 setState。
    setState(() {
      _exported = exported;
          _currentFile = fileName;
        });
      },
    );
    if (!mounted) return;
    // 导出完成：解锁、写入最终计数与结果，由结果决定关闭按钮的行为。
    setState(() {
      _busy = false;
      _exported = result.exportedCount;
      _result = result;
      _currentFile = null;
    });
  }

  /// 导出弹窗布局：逐篇保存进度 + 结果列表 + 完成按钮。
  ///
  /// 保存时只把「系统保存器取消」当作正常结束，
  /// 不让页面离开掩盖正在保存的某一篇。
  @override
  Widget build(BuildContext context) {
    final NotesExportResult? result = _result;
    final int total = widget.notes.length;
    return PopScope<int>(
      // 已经导出过文件时必须走明确的关闭按钮：系统返回会把计数丢成 null。
      canPop: !_busy && (result == null || result.exportedCount == 0),
      // 已写出文件后必须用明确的关闭按钮返回计数，系统返回不能把非零结果丢成 null。
      child: AlertDialog(
        title: const Text('逐篇导出正文'),
        content: SizedBox(
          width: 440,
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                // 本次导出的范围：选了几篇、系统会逐篇问保存位置。
                Text('本次选中 $total 篇。每篇单独保存，系统会逐篇询问保存位置。'),
                // 进行中的计数：已导出 / 未导出。
                if (result == null)
                  Text('已导出 $_exported 篇，未导出 ${total - _exported} 篇。'),
                const SizedBox(height: 8),
                // 三种格式的差异与限制一次讲清：正文不带图、ZIP 的组成与 32MiB 上限、
                // 图片缺失会拒导、ZIP 只导出不导入。
                const Text(
                  'MD/TXT 原样写 UTF-8 正文，不携带图片；私有图片引用在应用外可能无法显示。'
                  '\n图片 ZIP 每篇包含 content.md 和该笔记全部私有图片（含已删引用的图片），解压后可离线对应。'
                  '\n每个 ZIP 的全部私有图片原始总量上限 32MiB；超限拒绝打包，仍可导出 MD/TXT 正文。'
                  '\n网络图片不下载；图片 ZIP 遇缺失或不可解码的私有图片会拒绝导出，不含标签/文件夹，不提供 ZIP 导入。',
                ),
                const SizedBox(height: 12),
                // 格式选择：导出进行中或已有结果后不可再改。
                InputDecorator(
                  decoration: const InputDecoration(
                    labelText: '独立文件格式',
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                  child: DropdownButtonHideUnderline(
                    child: DropdownButton<NotesExportFormat>(
                      value: _format,
                      isExpanded: true,
                      isDense: true,
                      onChanged: _busy || result != null
                          ? null
                          : (NotesExportFormat? value) {
                              if (value != null) {
                                setState(() => _format = value);
                              }
                            },
                      items: const <DropdownMenuItem<NotesExportFormat>>[
                        DropdownMenuItem(
                          value: NotesExportFormat.markdown,
                          child: Text('Markdown（.md）'),
                        ),
                        DropdownMenuItem(
                          value: NotesExportFormat.text,
                          child: Text('文本（.txt，原文不转换）'),
                        ),
                        DropdownMenuItem(
                          value: NotesExportFormat.imageZip,
                          child: Text('正文＋私有图片（.zip）'),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                // 取消的语义：停止后续，已写出的不回滚。
                const Text(
                  '取消任一篇会停止后续保存，并报告已导出与未导出数量。'
                  '\n已独立写出的文件不会回滚；保存器允许您修改建议文件名。',
                ),
                // 所选笔记里有读取错误 → 直接明说会拒绝整批，避免导出成空文件。
                if (widget.notes.any(
                  (note) => note.contentError != null,
                )) ...<Widget>[
                  const SizedBox(height: 8),
                  Text(
                    '所选笔记包含正文读取错误，将拒绝整批导出，不能写成空文件。',
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                ],
                // 导出进行中：进度条 + 正在询问位置的是第几篇。
                if (_busy) ...<Widget>[
                  const SizedBox(height: 12),
                  LinearProgressIndicator(
                    value: total == 0 ? 0 : _exported / total,
                  ),
                  const SizedBox(height: 8),
                  Text(
                    '已导出 $_exported/$total 篇；'
                    '正在选择第 ${_exported + 1} 篇位置：${_currentFile ?? '准备中…'}',
                  ),
                ],
                // 结束后的结果：摘要（失败时用错误色）+ 可复制的详细错误。
                if (result != null) ...<Widget>[
                  const SizedBox(height: 12),
                  Text(
                    result.summary,
                    style: TextStyle(
                      fontWeight: FontWeight.w600,
                      color: result.status == NotesExportStatus.failed
                          ? Theme.of(context).colorScheme.error
                          : null,
                    ),
                  ),
                  if (result.error != null) ...<Widget>[
                    const SizedBox(height: 8),
                    SelectableText(result.error!),
                  ],
                ],
                // 没选中任何笔记时明确告知，而不是留一个空对话框。
                if (total == 0) ...<Widget>[
                  const SizedBox(height: 8),
                  const Text('没有选中笔记，已导出 0 篇。'),
                ],
              ],
            ),
          ),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: _busy
                ? null
                : () => Navigator.of(context).pop(result?.exportedCount ?? 0),
            child: Text(result == null ? '取消' : '关闭'),
          ),
          if (result == null)
            FilledButton(
              onPressed: _busy || total == 0 ? null : _start,
              child: const Text('开始逐篇保存'),
            ),
        ],
      ),
    );
  }
}
// #endregion
