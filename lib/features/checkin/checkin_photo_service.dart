// ─────────────────────────────────────────────────────────────
// 文件：lib/features/checkin/checkin_photo_service.dart
// 职责：打卡照片的选择、私有副本保存、读取与删除（checkin.db v13 record_photos + 文档目录 checkin/photos）。
// 对外入口：CheckinPhoto、CheckinPhotoService。
// 取舍：每条打卡最多一张照片；选择图片后复制到应用私有目录，不依赖 SAF 长期访问权限；
//       只接受 jpg/jpeg/png/webp/gif 扩展名并核对字节非空；替换/删除时清理旧文件；数据库失败尽量回滚文件。
// ─────────────────────────────────────────────────────────────

import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';

import 'checkin_database.dart';

// #region 模型
/// 一条打卡记录的照片：记录主键、私有文件名、原显示名与完整本地路径。
class CheckinPhoto {
  /// 构造：recordId 关联 records 主键，filePath 是应用私有目录中的绝对路径。
  const CheckinPhoto({
    required this.recordId,
    required this.fileName,
    required this.originalName,
    required this.filePath,
    required this.updatedAt,
  });

  /// 所属打卡记录主键。
  final int recordId;

  /// 应用私有目录中的文件名（不含目录）。
  final String fileName;

  /// 用户选择时的原始文件名（仅作提示，不参与路径）。
  final String originalName;

  /// 照片的完整本地路径（用于 Image.file 展示）。
  final String filePath;

  /// 最近更新时间毫秒时间戳。
  final int updatedAt;
}
// #endregion

// #region 服务
/// 打卡照片的本地读写服务。
abstract final class CheckinPhotoService {
  /// 返回照片私有目录（应用文档目录下的 checkin/photos），不存在时创建。
  static Future<Directory> _photoDir() async {
    final Directory docs = await getApplicationDocumentsDirectory();
    final Directory dir = Directory(p.join(docs.path, 'checkin', 'photos'));
    // 目录不存在时递归创建，已存在时 create 会直接返回。
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  /// 读取全部打卡照片索引（返回 recordId → CheckinPhoto）；文件不存在的记录跳过。
  static Future<Map<int, CheckinPhoto>> loadAll() async {
    final Database db = await CheckinDatabase.instance();
    final List<Map<String, Object?>> rows = await db.query(
      'record_photos',
      orderBy: 'record_id ASC',
    );
    final Directory dir = await _photoDir();
    final Map<int, CheckinPhoto> result = <int, CheckinPhoto>{};
    // 逐行构建照片对象，只保留磁盘上真实存在的文件。
    for (final Map<String, Object?> row in rows) {
      final String fileName = row['file_name'] as String;
      final String filePath = p.join(dir.path, fileName);
      // 文件已被清理时忽略该索引，避免界面显示破图。
      if (!await File(filePath).exists()) continue;
      result[row['record_id'] as int] = CheckinPhoto(
        recordId: row['record_id'] as int,
        fileName: fileName,
        originalName: (row['original_name'] as String?) ?? '',
        filePath: filePath,
        updatedAt: (row['updated_at'] as int?) ?? 0,
      );
    }
    return result;
  }

  /// 选择一张图片并保存为该打卡的照片（已存在则替换）；取消选择返回 null。
  ///
  /// 读取失败或非图片扩展名时抛出异常，界面保留原有照片索引。
  static Future<CheckinPhoto?> pickAndSave(int recordId) async {
    final PlatformFile? file = await FilePicker.pickFile(
      dialogTitle: '选择打卡照片（保存私有副本）',
      type: FileType.custom,
      allowedExtensions: const <String>['jpg', 'jpeg', 'png', 'webp', 'gif'],
    );
    // 用户取消系统选择器时不做任何修改。
    if (file == null) return null;
    final Uint8List bytes = await file.readAsBytes();
    // 空文件不是可用图片，直接拒绝而不写入空副本。
    if (bytes.isEmpty) throw const FormatException('选择的图片为空文件');
    final String lower = file.name.toLowerCase();
    final int dot = lower.lastIndexOf('.');
    final String extension = dot >= 0 ? lower.substring(dot + 1) : '';
    // 再次核对扩展名，防止选择器返回不支持的类型。
    if (!const <String>['jpg', 'jpeg', 'png', 'webp', 'gif'].contains(extension)) {
      throw const FormatException('仅支持 jpg/jpeg/png/webp/gif 图片');
    }
    final Directory dir = await _photoDir();
    final String newName =
        'record_${recordId}_${DateTime.now().millisecondsSinceEpoch}.$extension';
    final File newFile = File(p.join(dir.path, newName));
    // 先写入新文件，成功后再原子切换数据库索引。
    await newFile.writeAsBytes(bytes, flush: true);
    final Database db = await CheckinDatabase.instance();
    final List<Map<String, Object?>> oldRows = await db.query(
      'record_photos',
      columns: <String>['file_name'],
      where: 'record_id = ?',
      whereArgs: <Object?>[recordId],
      limit: 1,
    );
    try {
      await db.insert(
        'record_photos',
        <String, Object?>{
          'record_id': recordId,
          'file_name': newName,
          'original_name': file.name,
          'updated_at': DateTime.now().millisecondsSinceEpoch,
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    } catch (_) {
      // 数据库写入失败时删除刚写的新文件，避免留下孤儿副本。
      try {
        await newFile.delete();
      } catch (_) {
        // 删除清理失败不掩盖原数据库错误。
      }
      rethrow;
    }
    // 旧照片索引成功替换后再删除旧文件，失败不影响新照片使用。
    for (final Map<String, Object?> old in oldRows) {
      final String oldName = old['file_name'] as String;
      // 新文件名与旧文件相同的极端情况不删除新文件。
      if (oldName == newName) continue;
      try {
        await File(p.join(dir.path, oldName)).delete();
      } catch (_) {
        // 旧文件已不存在或删除失败时忽略，不阻断替换。
      }
    }
    return CheckinPhoto(
      recordId: recordId,
      fileName: newName,
      originalName: file.name,
      filePath: newFile.path,
      updatedAt: DateTime.now().millisecondsSinceEpoch,
    );
  }

  /// 删除某条打卡的照片（数据库索引与磁盘副本）；没有照片时视为成功。
  static Future<void> remove(int recordId) async {
    final Database db = await CheckinDatabase.instance();
    final List<Map<String, Object?>> rows = await db.query(
      'record_photos',
      columns: <String>['file_name'],
      where: 'record_id = ?',
      whereArgs: <Object?>[recordId],
      limit: 1,
    );
    await db.delete(
      'record_photos',
      where: 'record_id = ?',
      whereArgs: <Object?>[recordId],
    );
    // 数据库索引删除后再清理磁盘文件；文件缺失不报错。
    if (rows.isEmpty) return;
    try {
      final Directory dir = await _photoDir();
      await File(p.join(dir.path, rows.single['file_name'] as String)).delete();
    } catch (_) {
      // 文件清理失败只留下孤儿文件，不影响记录/索引状态。
    }
  }
}
// #endregion
