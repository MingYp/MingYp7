// 职责：把已保存摘录与书名、章节和备注冻结为字面PNG长图；入口showEbookQuoteImage。
// 取舍：只读当前书批注快照，不改原书、阅读位置、批注或朗读会话；原文字面显示。
import 'package:flutter/material.dart';

import '../../theme/app_document_image_export.dart';
import 'ebook_repository.dart';

/// 重新读取实际书名和选中批注，拒绝已删除身份，不用旧菜单快照复活摘录。
Future<void> showEbookQuoteImage(
  BuildContext context, {
  required int bookId,
  required int annotationId,
  required List<String> chapterTitles,
}) => showDocumentImageExport(
  context,
  prepare: () async {
    final snapshot = await EbookRepository.annotationsExportSnapshot(bookId);
    final item = snapshot.annotations
        .where((value) => value.id == annotationId)
        .firstOrNull;
    // 同一书已不存在该批注时明确失败，不取其他摘录代替用户所选。
    if (item == null) throw StateError('该摘录已删除，请返回刷新');
    final chapter =
        item.chapterIndex >= 0 && item.chapterIndex < chapterTitles.length
        ? chapterTitles[item.chapterIndex]
        : '章节标题不可用';
    return DocumentImageSnapshot(
      title: snapshot.title,
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            chapter,
            style: const TextStyle(fontSize: 14, color: Color(0xFF5F6368)),
          ),
          const SizedBox(height: 20),
          const Align(
            alignment: Alignment.centerLeft,
            child: Icon(Icons.format_quote, size: 30, color: Color(0xFF287761)),
          ),
          Text(
            item.quote,
            style: const TextStyle(
              fontSize: 22,
              height: 1.65,
              color: Color(0xFF202124),
            ),
          ),
          // 有真实备注才附上，不把“无备注”之类的界面占位写进摘录图。
          if (item.note.isNotEmpty) ...[
            const Divider(height: 32),
            Text(item.note, style: const TextStyle(fontSize: 16, height: 1.5)),
          ],
        ],
      ),
    );
  },
);
