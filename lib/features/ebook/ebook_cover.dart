// ─────────────────────────────────────────────────────────────
// 文件：lib/features/ebook/ebook_cover.dart
// 职责：书架封面的异步加载与占位封面组件：优先显示 EPUB 原始封面，没有封面/图片损坏时用书名生成配色封面。
// 对外入口：EbookCoverThumb、loadEbookCover、invalidateEbookCover。
// 取舍：封面按书主键在当前进程缓存 Future（不写数据库、不复制图片）；TXT 或提取失败回退由书名配色生成的封面，
//       仍能一眼区分书籍而不是只显示一行文字；列表重建不会重复解析 EPUB。
// ─────────────────────────────────────────────────────────────

import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import 'ebook_repository.dart';

// #region 封面缓存
// 书主键 → 封面字节 Future；进程内缓存，删除书籍时可失效。
final Map<int, Future<Uint8List?>> _coverFutures = <int, Future<Uint8List?>>{};

/// 读取一本书的封面字节（缓存 Future）；没有封面返回 null。
Future<Uint8List?> loadEbookCover(int bookId) =>
    _coverFutures.putIfAbsent(bookId, () => EbookRepository.readEpubCover(bookId));

/// 清除某本书的封面缓存（例如删除书籍或重新导入同名书后需要重新提取）。
void invalidateEbookCover(int bookId) {
  _coverFutures.remove(bookId);
}
// #endregion

// #region 封面组件
/// 书架封面缩略图：有 EPUB 原封面时显示图片，否则显示由书名生成的配色封面。
class EbookCoverThumb extends StatelessWidget {
  /// 构造：bookId 用于取封面，title 用于占位封面与语义，format 显示格式短标签。
  const EbookCoverThumb({
    super.key,
    required this.bookId,
    required this.title,
    required this.format,
    this.width = 44,
    this.height = 58,
  });

  /// 书籍主键。
  final int bookId;

  /// 书名（占位封面的文字来源）。
  final String title;

  /// 格式（txt/epub），在占位封面底部显示小标签。
  final String format;

  /// 缩略图宽度。
  final double width;

  /// 缩略图高度（3:4 左右的书本比例）。
  final double height;

  /// 构建缩略图：先占位再异步换真实封面，解码失败回退占位封面。
  @override
  Widget build(BuildContext context) => ClipRRect(
    borderRadius: BorderRadius.circular(3),
    child: SizedBox(
      width: width,
      height: height,
      child: FutureBuilder<Uint8List?>(
        future: loadEbookCover(bookId),
        builder: (BuildContext context, AsyncSnapshot<Uint8List?> snapshot) {
          final Uint8List? bytes = snapshot.data;
          // 有真实封面字节时显示图片；加载中或没有封面时显示生成封面。
          if (bytes != null && bytes.isNotEmpty) {
            return Image.memory(
              bytes,
              fit: BoxFit.cover,
              gaplessPlayback: true,
              // 图片解码失败时回退生成封面，不让书架出现错误图标。
              errorBuilder: (_, _, _) => _fallbackCover(),
            );
          }
          return _fallbackCover();
        },
      ),
    ),
  );

  /// 由书名生成配色封面：渐变底色 + 书名首 2 字大字 + 格式小标签。
  Widget _fallbackCover() {
    // 用书名哈希稳定选取一组颜色，同一本书每次显示相同配色。
    final int seed = title.isEmpty ? bookId : title.hashCode.abs();
    final MaterialColor color = Colors.primaries[seed % Colors.primaries.length];
    final String first = title.trim().isEmpty
        ? '书'
        : String.fromCharCodes(title.trim().runes.take(2));
    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: <Color>[color.shade300, color.shade700],
        ),
      ),
      child: Stack(
        fit: StackFit.expand,
        children: <Widget>[
          // 书名首 2 字居中，作为无真实封面时的辨识标记。
          Center(
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 3),
                child: Text(
                  first,
                  style: const TextStyle(
                    color: Colors.white,
                    fontWeight: FontWeight.w700,
                    fontSize: 16,
                    height: 1.1,
                  ),
                ),
              ),
            ),
          ),
          // 底部半透明条显示格式，方便区分 TXT 与 EPUB。
          Align(
            alignment: Alignment.bottomCenter,
            child: Container(
              width: double.infinity,
              color: Colors.black26,
              padding: const EdgeInsets.symmetric(vertical: 1),
              child: Text(
                format.toUpperCase(),
                textAlign: TextAlign.center,
                textScaler: TextScaler.noScaling,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 7,
                  height: 1.1,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
// #endregion
