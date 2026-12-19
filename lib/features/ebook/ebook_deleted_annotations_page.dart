// 职责：当前书籍最近删除批注的持久恢复入口；对外入口EbookDeletedAnnotationsPage。
// 取舍：删除标记不自动过期，恢复不改原文/阅读进度；整本书删除仍沿用原确认和清理规则。
import 'dart:async';

import 'package:flutter/material.dart';

import 'ebook_features.dart';
import 'ebook_repository.dart';

/// 仅管理所选书籍的已删除批注，避免同名书间混淆恢复身份。
class EbookDeletedAnnotationsPage extends StatefulWidget {
  /// 所属身份来自原批注页，不通过书名或引文反向查找。
  const EbookDeletedAnnotationsPage({super.key, required this.bookId});
  final int bookId;

  /// 读取和恢复使用单一互斥锁，失败保留原列表以便重试。
  @override
  State<EbookDeletedAnnotationsPage> createState() =>
      _EbookDeletedAnnotationsPageState();
}

class _EbookDeletedAnnotationsPageState
    extends State<EbookDeletedAnnotationsPage> {
  List<EbookAnnotation> _items = const [];
  bool _busy = false;
  String? _error;

  /// 挂载后按原书身份读取删除标记，不解析全书或改变位置租约。
  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  /// 读取失败明确展示错误，不能将数据库问题伪装成没有已删除批注。
  Future<void> _load() async {
    // 防止刷新与恢复并发，列表始终对应一份已完成查询。
    if (_busy) return;
    // 恢复列表读取时清除旧错误并冻结写入口，避免使用旧行提交。
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final items = await EbookRepository.listDeletedAnnotations(widget.bookId);
      // 页面关闭后的结果不再发布给旧State。
      if (mounted) setState(() => _items = items);
    } catch (_) {
      // 保留旧列表但不允许用错误状态发起恢复。
      if (mounted) setState(() => _error = '最近删除读取失败，请重试。');
    } finally {
      // 失败同样解锁重试，写入资格由错误状态继续限制。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 恢复成功才移除当前行，刷新失败也不会提示用户再次恢复已经提交的内容。
  Future<void> _restore(EbookAnnotation item) async {
    // 当前列表读取失败或已有请求时不提交旧身份。
    if (_busy || _error != null) return;
    // 恢复请求先锁住列表，防止同一批注被连点恢复或并发刷新。
    setState(() => _busy = true);
    try {
      await EbookRepository.restoreAnnotation(item.id, bookId: widget.bookId);
      // 数据库完成后才改变可见列表，备注、颜色、时间和位置均由原行保留。
      if (mounted) {
        // 提交后按批注身份移除删除列表中的一项，不改其他批注顺序与内容。
        setState(
          () => _items = _items.where((entry) => entry.id != item.id).toList(),
        );
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('批注已恢复，原备注、颜色和位置保留')));
      }
    } catch (_) {
      // 未提交时保持原行可见，避免误认为批注丢失。
      if (mounted)
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('恢复未完成，请刷新后重试')));
    } finally {
      // 页面仍存在才释放按钮，恢复操作本身不会被导航重复提交。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 列表支持完整查看引文和备注，恢复按钮与行身份一一对应。
  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_busy,
    child: Scaffold(
      appBar: AppBar(
        title: const Text('最近删除的批注'),
        actions: [
          IconButton(
            onPressed: _busy ? null : _load,
            tooltip: '刷新',
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: Column(
        children: [
          const Padding(
            padding: EdgeInsets.all(12),
            child: Text('已删除批注不自动过期，可恢复到原书原位置。删除整本书时会同时移除其活跃和已删除批注。'),
          ),
          // 读取和恢复都显示进度，防止重复点击引发状态误判。
          if (_busy) const LinearProgressIndicator(),
          // 错误与空列表分开，保留明确的重试入口。
          if (_error != null)
            ListTile(
              title: Text(_error!),
              trailing: TextButton(
                onPressed: _busy ? null : _load,
                child: const Text('重试'),
              ),
            ),
          Expanded(
            child: _items.isEmpty && !_busy && _error == null
                ? const Center(child: Text('暂无已删除批注'))
                : ListView.builder(
                    itemCount: _items.length,
                    itemBuilder: (context, index) {
                      final item = _items[index];
                      return Card(
                        child: Padding(
                          padding: const EdgeInsets.all(12),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              SelectableText(item.quote),
                              // 原备注允许为空，只有真实内容才展示备注区域。
                              if (item.note.isNotEmpty)
                                Padding(
                                  padding: const EdgeInsets.only(top: 8),
                                  child: SelectableText('备注：${item.note}'),
                                ),
                              Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      '第${item.chapterIndex + 1}章 · ${item.color.label}',
                                    ),
                                  ),
                                  TextButton.icon(
                                    onPressed: _busy || _error != null
                                        ? null
                                        : () => _restore(item),
                                    icon: const Icon(Icons.restore),
                                    label: const Text('恢复批注'),
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    ),
  );
}
