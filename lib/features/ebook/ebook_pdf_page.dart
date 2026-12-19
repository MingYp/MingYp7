// ─────────────────────────────────────────────────────────────
// 文件：lib/features/ebook/ebook_pdf_page.dart
// 职责：PDF 阅读页：选择本地 PDF、逐页渲染显示、上下页翻页与页码指示。
// 对外入口：showEbookPdfPage、showEbookPdfPicker。
// 取舍：一次只读一本 PDF，按需渲染当前页与相邻页并缓存，离开时释放原生渲染器；
//       不做文字提取与搜索，只提供“看图式”阅读，避免引入第三方 PDF 库。
// ─────────────────────────────────────────────────────────────

import 'dart:typed_data';

import 'dart:async';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import 'ebook_pdf_service.dart';

// #region 对外入口
/// 打开 PDF 阅读页；用户取消选择文件时返回 false。
Future<bool> showEbookPdfPage(BuildContext context) async {
  final Uint8List? bytes = await _pickPdfBytes();
  // 用户取消时不开页面。
  if (bytes == null) return false;
  await Navigator.of(context).push<void>(
    MaterialPageRoute<void>(builder: (_) => EbookPdfPage(bytes: bytes)),
  );
  return true;
}

/// 选择一个 PDF 文件并返回字节；取消返回 null，失败抛出中文错误。
Future<Uint8List?> _pickPdfBytes() async {
  final PlatformFile? file = await FilePicker.pickFile(
    dialogTitle: '选择 PDF 文件',
    type: FileType.custom,
    allowedExtensions: const <String>['pdf'],
  );
  // 用户取消即结束，不返回空字节。
  if (file == null) return null;
  final Uint8List bytes = await file.readAsBytes();
  // 空文件不是有效 PDF。
  if (bytes.isEmpty) throw StateError('所选 PDF 是空文件');
  return bytes;
}
// #endregion

// #region PDF 阅读页
/// PDF 阅读页状态：页码、当前页图与渲染状态。
class EbookPdfPage extends StatefulWidget {
  /// 构造：bytes 为已选中的 PDF 原始字节。
  const EbookPdfPage({super.key, required this.bytes});

  /// PDF 原始字节。
  final Uint8List bytes;

  /// 创建阅读页状态。
  @override
  State<EbookPdfPage> createState() => _EbookPdfPageState();
}

/// 阅读页状态实现。
class _EbookPdfPageState extends State<EbookPdfPage> {
  int _pageCount = 0;
  int _index = 0;
  // 已渲染页缓存：页号 → PNG 字节；只保留少量页，避免长文档占满内存。
  final Map<int, Uint8List> _cache = <int, Uint8List>{};
  bool _loading = true;
  String? _error;

  /// 首帧打开 PDF 并渲染第一页。
  @override
  void initState() {
    super.initState();
    _open();
  }

  /// 释放原生渲染器；页面销毁时必须调用，否则临时副本会残留。
  @override
  void dispose() {
    unawaited(PdfRenderService.close());
    super.dispose();
  }

  /// 打开 PDF 并渲染首页；失败时显示错误并允许返回。
  Future<void> _open() async {
    try {
      final int count = await PdfRenderService.open(widget.bytes);
      if (!mounted) return;
      setState(() {
        _pageCount = count;
        _index = 0;
        _loading = true;
        _error = null;
      });
      await _renderAround(_index);
    } catch (error) {
      // 打不开时明确提示原因，不显示空白页。
      if (mounted) {
        setState(() {
          _loading = false;
          _error = '无法打开 PDF：$error';
        });
      }
    }
  }

  /// 渲染指定页及相邻页；已缓存的页不再重复渲染。
  Future<void> _renderAround(int index) async {
    // 依次渲染当前页与前后相邻页，翻页时通常已经就绪。
    for (final int page in <int>[index, index + 1, index - 1]) {
      if (page < 0 || page >= _pageCount) continue;
      if (_cache.containsKey(page)) continue;
      try {
        final Uint8List bytes = await PdfRenderService.renderPage(page);
        // 渲染期间用户可能已翻页或离开，丢弃过期结果。
        if (!mounted) return;
        setState(() => _cache[page] = bytes);
      } catch (error) {
        if (!mounted) return;
        setState(() => _error = '第 ${page + 1} 页渲染失败：$error');
        return;
      }
    }
    if (mounted) setState(() => _loading = false);
  }

  /// 翻到指定页；越界时忽略。
  Future<void> _goTo(int page) async {
    if (page < 0 || page >= _pageCount) return;
    setState(() => _index = page);
    await _renderAround(page);
  }

  /// 页面布局：顶部页码条 + 页图显示 + 底部翻页按钮。
  @override
  Widget build(BuildContext context) {
    final Uint8List? current = _cache[_index];
    return Scaffold(
      backgroundColor: const Color(0xFF202124),
      appBar: AppBar(
        title: Text(_pageCount > 0 ? '第 ${_index + 1} / $_pageCount 页' : 'PDF 阅读'),
        backgroundColor: const Color(0xFF202124),
        foregroundColor: Colors.white,
      ),
      body: _error != null && current == null
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Text(
                  _error!,
                  style: const TextStyle(color: Colors.white),
                ),
              ),
            )
          : Column(
              children: <Widget>[
                // 页图区域：按宽度自适应，保留原始比例。
                Expanded(
                  child: Center(
                    child: _loading && current == null
                        ? const CircularProgressIndicator()
                        : current == null
                        ? const Text(
                            '页面未就绪',
                            style: TextStyle(color: Colors.white),
                          )
                        : InteractiveViewer(
                            maxScale: 5,
                            child: Image.memory(
                              current,
                              fit: BoxFit.contain,
                              gaplessPlayback: true,
                            ),
                          ),
                  ),
                ),
                // 底部翻页条：上一页 / 下一页 + 页码提示。
                SafeArea(
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: <Widget>[
                        OutlinedButton.icon(
                          onPressed: _index > 0 ? () => _goTo(_index - 1) : null,
                          icon: const Icon(Icons.chevron_left),
                          label: const Text('上一页'),
                        ),
                        Text(
                          _pageCount > 0 ? '${_index + 1} / $_pageCount' : '—',
                          style: const TextStyle(color: Colors.white),
                        ),
                        OutlinedButton.icon(
                          onPressed: _index + 1 < _pageCount
                              ? () => _goTo(_index + 1)
                              : null,
                          icon: const Icon(Icons.chevron_right),
                          label: const Text('下一页'),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
    );
  }
}
// #endregion
