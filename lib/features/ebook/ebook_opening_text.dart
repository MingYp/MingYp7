// 职责：完整分页尚未就绪时，只画已知续读锚点附近的真实原文，不建立临时读书位置。
// 入口：EbookOpeningText；无页码、翻页或持久化回调，完整阅读器准备后直接接管。

import 'package:flutter/material.dart';

import 'ebook_domain.dart';

/// 暂时展示原文片段，区分正在计算页边界与真正读取不到正文。
class EbookOpeningText extends StatelessWidget {
  /// 由已经校验了章节和字符位置的阅读器创建，不推断旧页码。
  const EbookOpeningText({
    super.key,
    required this.chapter,
    required this.offset,
    required this.style,
    required this.locale,
    required this.margin,
  });

  /// 当前已解析的原文、有效字符锚点与现有阅读样式。
  final EbookChapter chapter;
  final int offset;
  final TextStyle style;
  final Locale? locale;
  final double margin;

  /// 首屏过渡内容：先显示当前锚点附近的原文片段，让用户在排版完成前也有内容可看。
  ///
  /// 片段为空时显示「正在排版…」，而不是一块空白——
  /// 空白会让人以为书打不开。
  @override
  Widget build(BuildContext context) {
    final String excerpt = chapterOpeningText(chapter, offset);
    if (excerpt.isEmpty) {
      // 还没解析出正文片段时先给文字提示，避免整页空白像「书打不开」。
      return const Center(child: Text('正在排版…'));
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        const LinearProgressIndicator(minHeight: 2, semanticsLabel: '正在完成分页'),
        Expanded(
          child: ClipRect(
            child: Padding(
              padding: EdgeInsets.all(margin),
              child: Align(
                alignment: Alignment.topLeft,
                child: Text(
                  excerpt,
                  style: style,
                  locale: locale,
                  textDirection: TextDirection.ltr,
                  textScaler: TextScaler.noScaling,
                  overflow: TextOverflow.clip,
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}
