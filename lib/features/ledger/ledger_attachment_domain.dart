// 职责：账目附件的纯数据、修改快照和格式识别；不读取文件、数据库或时钟。
import 'dart:typed_data';

/// 新附件带未提交字节，已保存附件只持元数据，列表不预读整组原图。
class LedgerAttachment {
  /// 新图片身份为0，原名只显示，不参与路径或SQL拼接。
  const LedgerAttachment({
    this.id = 0,
    required this.name,
    required this.byteLength,
    required this.extension,
    this.bytes,
  });
  final int id;
  final String name;
  final int byteLength;
  final String extension;
  final Uint8List? bytes;

  /// 数据库元数据恢复时不同时读取BLOB，防止列表占满CursorWindow。
  factory LedgerAttachment.fromRow(Map<String, Object?> row) =>
      LedgerAttachment(
        id: row['id'] as int,
        name: row['name'] as String,
        byteLength: row['byte_length'] as int,
        extension: row['extension'] as String,
      );
}

/// 原身份集合用于乐观核对，旧编辑器不能悄悄抹掉后来新增的截图。
class LedgerAttachmentChanges {
  /// 冻结修改范围，提交等待期间界面不能再扩大或缩小这次选区。
  LedgerAttachmentChanges({
    required Iterable<LedgerAttachment> items,
    required Iterable<int> expectedIds,
  }) : items = List.unmodifiable(items),
       expectedIds = Set.unmodifiable(expectedIds);
  final List<LedgerAttachment> items;
  final Set<int> expectedIds;
}

/// 每笔的内存与事务技术预算，不改变图片原字节或自动压缩质量。
const ledgerAttachmentMaxBytes = 16 * 1024 * 1024;
const ledgerAttachmentTotalBytes = 32 * 1024 * 1024;

/// 识别常见截图/照片签名，不信任系统选择器的扩展名过滤。
String? ledgerImageExtension(List<int> data) {
  // JPEG以三个签名字节识别，实际解码由Flutter另行核对。
  if (data.length >= 3 && data[0] == 255 && data[1] == 216 && data[2] == 255)
    return 'jpg';
  // PNG完整八字节签名避免仅凭扩展名接受任意文件。
  if (data.length >= 8 && data.take(8).join(',') == '137,80,78,71,13,10,26,10')
    return 'png';
  // GIF允许87a和89a，两者都使用静止首帧预览，原字节不变。
  if (data.length >= 6 &&
      (String.fromCharCodes(data.take(6)) == 'GIF87a' ||
          String.fromCharCodes(data.take(6)) == 'GIF89a'))
    return 'gif';
  // WebP必须同时存在RIFF和WEBP标记，不接受其他RIFF媒体。
  if (data.length >= 12 &&
      String.fromCharCodes(data.take(4)) == 'RIFF' &&
      String.fromCharCodes(data.skip(8).take(4)) == 'WEBP')
    return 'webp';
  return null;
}
