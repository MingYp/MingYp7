// ─────────────────────────────────────────────────────────────
// 文件：lib/features/ledger/ledger_screenshot_page.dart
// 职责：截图识别记账：选一张支付截图 → 本地 OCR → 解析金额/日期/时间 → 预填收支表单。
// 对外入口：showLedgerScreenshotEntry。
// 取舍：识别全程在设备上完成，截图不上传；识别到的值只是「预填」，
//       用户必须在表单里确认后才真正记账；金额解析不确定时留空并提示，不猜金额。
// ─────────────────────────────────────────────────────────────

import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../../platform/ocr_service.dart';
import 'ledger_domain.dart';
import 'ledger_entry_editor.dart';
import 'ledger_screenshot_domain.dart';

// #region 对外入口
/// 打开截图识别记账：选图 → 识别 → 预填收支表单；返回保存的日期或 null。
///
/// [snapshot] 提供分类与账户档案，用于校验识别结果能否落到现有分类上。
Future<String?> showLedgerScreenshotEntry(
  BuildContext context, {
  required LedgerSnapshot snapshot,
}) async {
  final PlatformFile? file = await FilePicker.pickFile(
    dialogTitle: '选择支付截图',
    type: FileType.custom,
    allowedExtensions: const <String>['png', 'jpg', 'jpeg', 'webp'],
  );
  // 用户取消即结束，不打开表单。
  if (file == null) return null;
  final Uint8List bytes = await file.readAsBytes();
  // 空截图没有可识别内容。
  if (bytes.isEmpty) {
    throw const FormatException('所选截图是空文件');
  }
  // 识别在设备上完成；失败由调用方提示，不打开空表单。
  final OcrResult result = await OcrService.recognize(bytes);
  final ScreenshotPayment payment = parseScreenshotPayment(
    result.lines,
    bigLines: result.bigLines,
  );
  if (!context.mounted) return null;
  // 把识别结果作为草稿带进表单，用户确认后才保存。
  return showLedgerEntryEditor(
    context: context,
    snapshot: snapshot,
    initialType: 0,
    draft: LedgerEntryDraft(
      type: 0,
      categoryId: snapshot.categories.isEmpty ? 0 : snapshot.categories.first.id,
      accountId: null,
      note: payment.note ?? '截图识别',
      amountCents: payment.amountCents,
    ),
    // 识别出的日期与时间按草稿日期预填；没有识别到时用今天。
    dateKey: payment.date,
  );
}
// #endregion
