// 职责：读取全书章节的解析结果，按章汇总缺失/不支持图片与纯文本降级信息。
// 对外入口：EbookCompatibilityPage；显式进入后才扫描，原文、进度、批注均不写入。
// 取舍：检查包内资源声明与解析降级，不声称像素解码或实际呈现已成功；SVG 已可渲染，不在此重复声明为不支持。

import 'dart:async';

import 'package:flutter/material.dart';

import 'ebook_features.dart';
import 'ebook_reader_document.dart';

/// 兼容性摘要由用户主动打开，避免每次续读都额外扫描整本书。
class EbookCompatibilityPage extends StatefulWidget {
  /// 复用只读章节提供方，不创建另一份进度所有权。
  const EbookCompatibilityPage({
    super.key,
    required this.document,
    required this.rich,
  });
  final EbookReaderDocument document;
  final bool rich;

  /// 逐章处理并发布扫描进度，离页后停止后续读取。
  @override
  State<EbookCompatibilityPage> createState() => _EbookCompatibilityPageState();
}

/// 保存问题摘要而非复制正文，取消不会留下后台扫描任务。
class _EbookCompatibilityPageState extends State<EbookCompatibilityPage> {
  final List<String> _issues = <String>[];
  int _scanned = 0;
  int _images = 0;
  int _unsupported = 0;
  bool _busy = true;
  String? _error;

  /// 首帧后逐章读取，扫描逻辑不启动朗读或网络请求。
  @override
  void initState() {
    super.initState();
    unawaited(_scan());
  }

  /// 每章检查解析元数据，失败保留已扫数量，不把部分结果冒充全书完整结论。
  Future<void> _scan() async {
    try {
      // 不并发拉取全书，避免一次性建立大量文件读取和章节解码任务。
      for (int index = 0; index < widget.document.chapters.length; index++) {
        // 用户离页立即停止后续扫描，当前只读请求自然结束。
        if (!mounted) return;
        final chapter = await widget.document.inspectChapter(index);
        // 扫描等待期间若页面已关闭就停止发布结果，避免持有无用章节。
        if (!mounted) return;
        final title = widget.document.chapters[index].title;
        final blocks = chapter.blocks;
        // EPUB 缺少图文块时明确说明本章仅按纯文本展示。
        if (widget.rich && blocks == null)
          _issues.add('${index + 1}章 $title：图文结构不可用，按纯文本降级');
        // 图片路径为空是解析器已经确定的缺图/格式限制，ALT含具体原因。
        for (final block in blocks ?? const <EbookRichBlock>[]) {
          // 此处只检查图像资源，普通文字块不计入缺图数量。
          if (block.kind != EbookRichBlockKind.image) continue;
          _images++;
          // 解析器未给出可用图片路径时记录降级摘要，保留ALT供用户定位。
          if (block.imagePath == null) {
            _unsupported++;
            _issues.add(
              '${index + 1}章 $title：${block.imageAlt.isEmpty ? '图片资源不可用' : block.imageAlt}',
            );
          }
        }
        // 完整处理完本章才推进数字，异常时不会把未完成章计入成功扫描。
        setState(() => _scanned = index + 1);
      }
    } // 扫描中断保留已收集条目并提示未完成，不宣称全书兼容。
    catch (error) {
      // 只读失败显示已扫描边界，用户返回重开即可再次扫描。
      if (mounted) setState(() => _error = '扫描未完成：$error');
    } finally {
      // 页面仍在时停止进度条；失败并不表示全书已检查。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 范围说明与问题逐项展示，正常无问题也不声称所有图片已成功渲染。
  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('电子书兼容摘要')),
    body: ListView.builder(
      padding: const EdgeInsets.all(16),
      itemCount: _issues.length + 1,
      itemBuilder: (context, index) {
        // 长书的问题按需构建，不为整份扫描结果一次创建全部卡片。
        if (index > 0)
          return Card(
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: SelectableText(_issues[index - 1]),
            ),
          );
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            const Text(
              '只读扫描包内章节和资源声明；不下载远程图片，不执行脚本。复杂CSS、字体与交互仍不支持；SVG 矢量图可以显示。图片损坏或像素解码问题仍可能在打开图片时才发现。',
            ),
            Text(
              '已扫描 $_scanned / ${widget.document.chapters.length} 章；图片事件 $_images 个，已知不可用 $_unsupported 个。',
            ),
            // 进度和错误均明确，防止把中途取消误认为检查完成。
            if (_busy) const LinearProgressIndicator(),
            // 失败提示与已有摘要并列，避免把部分扫描当作完整结果。
            if (_error != null) Text(_error!),
            // 仅完整扫描且无已知问题时显示此结论，仍不替代像素解码验收。
            if (!_busy && _issues.isEmpty && _error == null)
              const Text('本次解析扫描未发现已知缺图或章节降级。'),
          ],
        );
      },
    ),
  );
}
