// 职责：给同一阅读会话提供统一的目录与按章正文；旧书可以沿用已完整解析的原数据。
// 入口：EbookReaderDocument.legacy / indexed、available、load；不持有原件写权限或阅读进度。

import 'ebook_disk_cache.dart' show EbookReaderChapter;
import 'ebook_domain.dart';
import 'ebook_models.dart';

/// 章目录和正文分开，首次显示仅需当前章；同一会话重复切章不反复读盘。
class EbookReaderDocument {
  /// 没有有效转换副本或尚待旧页迁移时，保留完整原解析结果。
  EbookReaderDocument.legacy(EbookContent content)
    : original = content,
      chapters = List<EbookChapterInfo>.unmodifiable([
        for (final chapter in content.chapters)
          EbookChapterInfo(
            title: chapter.title,
            textLength: chapter.textLength,
          ),
      ]),
      _fetch = null;

  /// 有索引时只取目录，未访问的正文不进入内存；I/O 与检查由仓库提供。
  EbookReaderDocument.indexed(
    List<EbookChapterInfo> directory,
    Future<EbookReaderChapter> Function(int) fetch,
  ) : chapters = directory,
      _fetch = fetch,
      original = null;

  final EbookContent? original;
  final List<EbookChapterInfo> chapters;
  final Future<EbookReaderChapter> Function(int)? _fetch;
  final Map<int, EbookReaderChapter> _loaded = <int, EbookReaderChapter>{};
  final Map<int, Future<EbookReaderChapter>> _pending =
      <int, Future<EbookReaderChapter>>{};

  /// 页面 build 只看已加载的正文，不在 UI 调用栈里打开磁盘文件。
  EbookReaderChapter? available(int index) {
    final EbookContent? legacy = original;
    return legacy == null
        ? _loaded[index]
        : EbookReaderChapter(
            legacy.chapters[index],
            legacy.richChapters?[index],
          );
  }

  /// 预览、分页、跳转遇到同章缺失时共用同一次读取，失败后可重试。
  Future<EbookReaderChapter> load(int index) async {
    final EbookReaderChapter? cached = available(index);
    if (cached != null) return cached;
    return _pending.putIfAbsent(index, () => _read(index));
  }

  /// 兼容摘要逐章检查但不扩大阅读会话缓存；已有加载仍复用，避免整书扫描常驻全文。
  Future<EbookReaderChapter> inspectChapter(int index) async {
    final cached = available(index);
    // 当前已在阅读缓存中的章无需重读，也不逐出正在显示的内容。
    if (cached != null) return cached;
    final pending = _pending[index];
    // 阅读页已有同章在途任务时复用；否则只返回本次临时解析对象。
    if (pending != null) return pending;
    return _fetch!(index);
  }

  /// 真正读取并解析一章；同章并发请求由上面的 _pending 合并，这里只跑一次。
  ///
  /// 失败时不把失败结果留在缓存里，否则同一章会永远拿不到第二次机会。
  Future<EbookReaderChapter> _read(int index) async {
    try {
      final EbookReaderChapter chapter = await _fetch!(index);
      _loaded[index] = chapter;
      return chapter;
    } finally {
      _pending.remove(index);
    }
  }
}
