// ─────────────────────────────────────────────────────────────
// 职责：通过系统文件选择器读取用户指定的单个本地 HTML，交导入存储写入上网收藏。
// 对外入口：pickBrowserLocalHtmlFile。
// 取舍：只读用户明确选择的本地文件，流式累计并进行 16 MiB 上限检查；
//       取消返回 null 且不写库，任何解析或存储错误继续交给页面统一提示。
// ─────────────────────────────────────────────────────────────

import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';

import 'browser_local_html_store.dart';

// #region 文件选择与流读取
/// 让用户选择一个本地 .html/.htm 文件并返回文件名和原始字节；取消时返回 null。
Future<({String name, Uint8List bytes})?> pickBrowserLocalHtmlFile() async {
  final PlatformFile? selected = await FilePicker.pickFile(
    dialogTitle: '选择要导入收藏的本地 HTML 文件',
    type: FileType.custom,
    allowedExtensions: const <String>['html', 'htm'],
  );
  // 系统面板取消选择时保留收藏不变，不弹错误也不触发数据库打开。
  if (selected == null) return null;
  final String? extension = selected.extension?.toLowerCase();
  // 提供方的扩展名和 URI 都只认本地支持范围，避免误收网络或其他文档类型。
  if ((extension != 'html' && extension != 'htm') ||
      !const <String>{'content', 'file'}.contains(selected.uri.scheme)) {
    throw const FormatException('请选择本地 .html 或 .htm 文件');
  }
  // 元数据给出的体积可能缺失或不准确，读取时仍按真实累计字节数二次设限。
  const FormatException tooLarge = FormatException(
    '本地 HTML 文件超过 16 MiB，请精简后再导入',
  );
  final int? knownLength = selected.lengthSync();
  // 已知大小已超限时不再读取，尽早中止以节省手机内存。
  if (knownLength != null && knownLength > maxBrowserLocalHtmlBytes) {
    throw tooLarge;
  }
  final BytesBuilder bytes = BytesBuilder(copy: false);
  try {
    // 分块读取并在每块到达时核对剩余额度，流式来源也不能绕过体积上限。
    await for (final Uint8List chunk in selected.readAsByteStream()) {
      // 先与剩余额度比较再追加，避免先拼接出一个超限的大缓冲区。
      if (chunk.length > maxBrowserLocalHtmlBytes - bytes.length) {
        throw tooLarge;
      }
      bytes.add(chunk);
    }
  } on FormatException {
    // 体积超限保持业务错误，由页面直接展示给用户，不伪装成平台读盘错误。
    rethrow;
  } catch (_) {
    // 文件提供方断开或临时 URI 失效时提示重新选择，不暴露底层路径和异常栈。
    throw const FormatException('无法读取所选本地 HTML 文件，请重新选择可访问的文件');
  }
  return (name: selected.name, bytes: bytes.takeBytes());
}
// #endregion
