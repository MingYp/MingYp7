// 职责：应用壳层组合跨书汇编、系统导出与明确新建笔记；入口ExcerptCollectionPage。
// 取舍：模块间写入只在用户点击并确认后发生，原书批注和阅读位置始终不改。
import 'dart:convert';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../features/ebook/ebook_collection_domain.dart';
import '../features/ebook/ebook_features.dart';
import '../features/ebook/ebook_annotations_export_domain.dart';
import '../features/notes/notes_repository.dart';

/// 已选择条目由仓库同一事务重查，当前页冻结后只改变汇编标题。
class ExcerptCollectionPage extends StatefulWidget {
  /// 不接收书籍正文或活跃阅读器，防止导出干扰听书位置租约。
  ExcerptCollectionPage({
    super.key,
    required Iterable<EbookAnnotationSearchHit> items,
  }) : items = List.unmodifiable(items);
  final List<EbookAnnotationSearchHit> items;

  /// 标题输入、保存进度和结果只归当前页面。
  @override
  State<ExcerptCollectionPage> createState() => _ExcerptCollectionPageState();
}

class _ExcerptCollectionPageState extends State<ExcerptCollectionPage> {
  final _title = TextEditingController(text: '专题摘录');
  bool _busy = false;
  int? _createdNoteId;
  String? _message;

  /// 明文文件与新笔记分别由用户选择，写入后保留成功身份防止重复连点创建。
  Future<void> _save({required bool note}) async {
    // 单次仅一个保存动作，新笔记成功后禁用同页重复创建但仍可导出。
    if (_busy || (note && _createdNoteId != null)) return;
    // 导出或创建开始时冻结本次汇编并清除旧反馈，防止重复提交。
    setState(() {
      _busy = true;
      _message = null;
    });
    // 生成、体积校验和明确保存动作统一捕获错误，失败保留所选条目。
    try {
      final title = _title.text.trim();
      // 汇编标题为空不能生成难以辨认的文件或笔记，要求先填写。
      if (title.isEmpty) throw const FormatException('请填写汇编标题');
      final content = ebookCollectionMarkdown(title, widget.items);
      // 超过开发预算拒绝整份，不截断原引文造成用户误以为已完整保存。
      if (utf8.encode(content).length > 8 * 1024 * 1024)
        throw const FormatException('本次汇编超过8MiB，请减少条目后重试');
      // 复制成笔记需单独最终确认，导出明文不等于授权写另一模块。
      if (note) {
        final yes = await showDialog<bool>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            title: const Text('复制为一篇新笔记？'),
            content: Text(
              '将${widget.items.length}条摘录和备注复制到“$title”，位于未分类。原书批注不变，之后两者独立。',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext, false),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(dialogContext, true),
                child: const Text('创建新笔记'),
              ),
            ],
          ),
        );
        // 取消不会生成任何笔记文件或记录。
        if (yes != true || !mounted) return;
        final created = await NotesRepository.create(content);
        // 只在原仓库真正提交后记成功身份，不自动再写另一份。
        if (mounted)
          // 记录成功创建的笔记身份并禁用重复创建，防止同页连点生成多份。
          setState(() {
            _createdNoteId = created.id;
            _message = '已创建笔记#${created.id}，可到笔记中查看。';
          });
      } else // 文件导出只交系统保存器选位，不同时创建笔记或修改原书。
      {
        final uri = await FilePicker.saveFile(
          fileName: ebookAnnotationsExportFileName(title)
              .replaceFirst('_高亮与批注', '_跨书汇编'),
          bytes: Uint8List.fromList(utf8.encode(content)),
          mimeType: 'text/markdown',
          dialogTitle: '保存所选跨书摘录（明文Markdown）',
        );
        // SAF取消单独说明，不把取消视为已导出。
        if (mounted)
          // 系统保存器返回取消与成功分别反馈，不能仅凭选了位置宣称完成。
          setState(
            () => _message = uri == null
                ? '已取消导出'
                : '所选${widget.items.length}条摘录已导出',
          );
      }
    } catch (error) {
      // 失败保留标题和冻结内容，用户可修正或另选位置重试。
      if (mounted) setState(() => _message = '保存未完成：$error');
    } finally {
      // 保存器返回后释放页面锁，不留下后台写入。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 控制器仅归当前汇编，不将检索文字或摘录写入壳层偏好。
  @override
  void dispose() {
    _title.dispose();
    super.dispose();
  }

  /// 预览冻结条目，再明确选择导出或新建笔记，长引文可独立展开。
  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_busy,
    child: Scaffold(
      appBar: AppBar(title: const Text('跨书摘录汇编')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          TextField(
            controller: _title,
            enabled: !_busy && _createdNoteId == null,
            decoration: const InputDecoration(labelText: '汇编标题'),
          ),
          Text('已冻结${widget.items.length}条所选活跃批注，不包含未选结果或最近删除。章节以原序号标注。'),
          Wrap(
            spacing: 8,
            children: [
              FilledButton(
                onPressed: _busy ? null : () => _save(note: false),
                child: const Text('导出Markdown'),
              ),
              OutlinedButton(
                onPressed: _busy || _createdNoteId != null
                    ? null
                    : () => _save(note: true),
                child: const Text('复制为新笔记'),
              ),
            ],
          ),
          // 提交与异常持续显示，避免文件选择器关闭后结果不明。
          if (_busy) const LinearProgressIndicator(),
          // 实际结果持续显示在汇编页，用户无需依赖短暂消息判断是否保存。
          if (_message != null) SelectableText(_message!),
          // 仅渲染已选批注文本，不加载书籍、图片或正文排版。
          for (final hit in widget.items)
            ExpansionTile(
              title: Text(
                '${hit.bookTitle} · 第${hit.annotation.chapterIndex + 1}章',
              ),
              subtitle: Text(
                hit.annotation.quote,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              children: [
                Padding(
                  padding: const EdgeInsets.all(12),
                  child: SelectableText(
                    '${hit.annotation.quote}\n\n备注：${hit.annotation.note}',
                  ),
                ),
              ],
            ),
        ],
      ),
    ),
  );
}
