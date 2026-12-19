// ─────────────────────────────────────────────────────────────
// 文件：lib/features/notes/notes_editor_toolbar.dart
// 职责：常用 Markdown 操作入口；不持有正文、不读写仓库、不触发保存。
// 对外入口：NotesEditorToolbar；通过 onApply/onInsertImage 将操作交给页面。
// 取舍：横向滚动兼容窄屏和软键盘，不把全部按钮挤成不可点击的小目标。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import 'notes_editor_domain.dart';

/// 无状态编辑工具栏；预览、加载和提交时由页面明确禁用。
class NotesEditorToolbar extends StatelessWidget {
  /// 接受操作回调而非控制器，避免展示层隐式修改或保存正文。
  const NotesEditorToolbar({
    super.key,
    required this.enabled,
    required this.onApply,
    required this.onInsertImage,
    required this.onInsertAttachment,
    required this.onAnnotateImage,
    required this.onRecognizeImageText,
    required this.codeMode,
    required this.onToggleCodeMode,
  });

  /// 只有可编辑时才允许操作，异步保存期间不产生未快照的新文本。
  final bool enabled;

  /// 用户明确点击后的工具标识；变换及选区恢复由页面统一执行。
  final ValueChanged<NotesMarkdownTool> onApply;

  /// 本地选图由页面处理异步边界，工具栏不写文件或提前保存笔记。
  final VoidCallback onInsertImage;

  /// 插入非图片附件（PDF、压缩包等）的回调；由页面负责选择文件与写入正文。
  final VoidCallback onInsertAttachment;

  /// 插入图片并做标注的回调；由页面负责选图、打开标注页与写回正文。
  final VoidCallback onAnnotateImage;

  /// 识别图片文字的回调；由页面负责选图、调用识别并把文本写回正文。
  final VoidCallback onRecognizeImageText;

  /// 当前是否处于代码编辑模式（等宽字体、Tab 缩进、换行自动缩进）。
  final bool codeMode;

  /// 切换代码编辑模式的回调；只改页面显示选项，不修改正文。
  final VoidCallback onToggleCodeMode;

  /// 编辑工具栏布局：一排可横向滚动的格式按钮 + 插入图片入口。
  ///
  /// 工具栏只负责「发出意图」，真正的文本变换与选区恢复由页面统一执行，
  /// 这样工具本身不持有正文状态，也不会在异步保存期间改出未快照的新文本。
  @override
  Widget build(BuildContext context) {
    return Material(
      color: Theme.of(context).colorScheme.surfaceContainerLow,
      borderRadius: BorderRadius.circular(8),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: <Widget>[
            _button(NotesMarkdownTool.heading, Icons.title, '一级标题'),
            _button(NotesMarkdownTool.bold, Icons.format_bold, '加粗'),
            _button(NotesMarkdownTool.italic, Icons.format_italic, '斜体'),
            _button(NotesMarkdownTool.strikethrough, Icons.strikethrough_s, '删除线'),
            _button(NotesMarkdownTool.quote, Icons.format_quote, '引用'),
            _button(
              NotesMarkdownTool.bulletList,
              Icons.format_list_bulleted,
              '无序列表',
            ),
            _button(
              NotesMarkdownTool.numberedList,
              Icons.format_list_numbered,
              '有序列表',
            ),
            _button(NotesMarkdownTool.taskList, Icons.checklist, '任务列表'),
            _button(NotesMarkdownTool.inlineCode, Icons.code, '行内代码'),
            _button(NotesMarkdownTool.codeBlock, Icons.data_object, '代码块'),
            // 数学公式：选中文字用 $...$ 包裹，预览中渲染为简易公式。
            _button(NotesMarkdownTool.math, Icons.functions, '数学公式（美元符包裹）'),
            _button(NotesMarkdownTool.horizontalRule, Icons.horizontal_rule, '分割线'),
            _button(NotesMarkdownTool.table, Icons.table_chart_outlined, '插入表格'),
            _button(NotesMarkdownTool.link, Icons.link, '链接（填写地址）'),
            IconButton(
              tooltip: codeMode
                  ? '退出代码编辑模式（等宽字体、Tab 与自动缩进）'
                  : '代码编辑模式（等宽字体、Tab 与自动缩进）',
              onPressed: enabled ? onToggleCodeMode : null,
              icon: Icon(
                Icons.terminal,
                size: 22,
                color: codeMode ? Theme.of(context).colorScheme.primary : null,
              ),
            ),
            IconButton(
              tooltip: '插入本地图片（保存私有副本）',
              onPressed: enabled ? onInsertImage : null,
              icon: const Icon(Icons.add_photo_alternate_outlined, size: 22),
            ),
            IconButton(
              tooltip: '识别图片文字（把截图或照片里的文字变成正文）',
              onPressed: enabled ? onRecognizeImageText : null,
              icon: const Icon(Icons.text_snippet_outlined, size: 22),
            ),
            IconButton(
              tooltip: '插入图片并标注（画线、圈重点）',
              onPressed: enabled ? onAnnotateImage : null,
              icon: const Icon(Icons.gesture_outlined, size: 22),
            ),
            IconButton(
              tooltip: '插入附件（PDF、压缩包等，保存私有副本）',
              onPressed: enabled ? onInsertAttachment : null,
              icon: const Icon(Icons.attach_file, size: 22),
            ),
          ],
        ),
      ),
    );
  }

  // 禁用直接体现在按钮语义上，不让加载/预览状态仍出现可点击的假入口。
  Widget _button(NotesMarkdownTool tool, IconData icon, String label) =>
      IconButton(
        tooltip: label,
        onPressed: enabled ? () => onApply(tool) : null,
        icon: Icon(icon, size: 22),
      );
}
