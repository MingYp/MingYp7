// 职责：账目截图元数据与分块原图读写；入口LedgerAttachmentRepository。
// 取舍：原字节进入ledger.db，因此整包备份天然包含；128KiB分块避开Android CursorWindow大行。
import 'dart:typed_data';

import 'package:sqflite/sqflite.dart';

import 'ledger_attachment_domain.dart';
import 'ledger_database.dart';

/// 附件修改由原账目事务调用，不能把图片保存与金额提交分成两个成功状态。
class LedgerAttachmentRepository {
  /// 仓库不创建第二份数据库连接或全局原图缓存。
  LedgerAttachmentRepository._();
  static const _chunkBytes = 128 * 1024;

  /// 只读元数据，entryId与transferId必须精确选择其中一种归属。
  static Future<List<LedgerAttachment>> list({
    int? entryId,
    int? transferId,
  }) async {
    // 新建草稿还没有身份，默认没有永久附件，不读取无主数据。
    if (entryId == null && transferId == null) return [];
    final db = await LedgerDatabase.instance();
    return (await db.query(
      'ledger_attachments',
      where: _where(entryId, transferId),
      whereArgs: [entryId ?? transferId],
      orderBy: 'sort_order, id',
    )).map(LedgerAttachment.fromRow).toList(growable: false);
  }

  /// 归属列只来自固定枚举逻辑，不能把调用方输入拼进SQL标识符。
  static String _where(int? entryId, int? transferId) {
    // 两种身份同时传入或都无效时拒绝，避免读到其他流水的截图。
    if ((entryId == null) == (transferId == null) ||
        (entryId ?? transferId!) <= 0)
      throw ArgumentError('附件归属无效');
    return entryId != null ? 'entry_id = ?' : 'transfer_id = ?';
  }

  /// 逐块核对连续序号和总长度，读取失败不返回可误认为完整原图的半截字节。
  static Future<Uint8List> read(
    LedgerAttachment item, {
    int? entryId,
    int? transferId,
  }) async {
    // 尚未提交的图片仅属于当前编辑草稿，不访问永久库。
    if (item.bytes != null) return item.bytes!;
    final db = await LedgerDatabase.instance();
    return db.transaction((txn) async {
      final rows = await txn.query(
        'ledger_attachments',
        where: 'id = ? AND ${_where(entryId, transferId)}',
        whereArgs: [item.id, entryId ?? transferId],
      );
      // 归属和元数据都必须仍一致，旧界面不能读取别的流水附件。
      if (rows.length != 1 ||
          rows.single['byte_length'] != item.byteLength ||
          item.byteLength <= 0 ||
          item.byteLength > ledgerAttachmentMaxBytes)
        throw StateError('附件已变化或不属于该账目');
      final bytes = BytesBuilder(copy: false);
      final count = (item.byteLength + _chunkBytes - 1) ~/ _chunkBytes;
      // 每次查询只返回一个小BLOB，不能让多块在同一个CursorWindow累积。
      for (int index = 0; index < count; index++) {
        final chunks = await txn.query(
          'ledger_attachment_chunks',
          columns: ['data'],
          where: 'attachment_id = ? AND chunk_index = ?',
          whereArgs: [item.id, index],
        );
        // 缺块、空块或超预算都拒绝，不能在末尾补零伪造完整图片。
        if (chunks.length != 1 || chunks.single['data'] is! Uint8List)
          throw StateError('附件数据缺块');
        final chunk = chunks.single['data'] as Uint8List;
        // 原始分块长度必须准确，避免恶意或损坏大行冲破总预算。
        if (chunk.length !=
            (index == count - 1
                ? item.byteLength - index * _chunkBytes
                : _chunkBytes))
          throw StateError('附件分块长度不符');
        bytes.add(chunk);
      }
      final actualCount = Sqflite.firstIntValue(
        await txn.rawQuery(
          'SELECT COUNT(*) FROM ledger_attachment_chunks WHERE attachment_id = ?',
          [item.id],
        ),
      );
      // 多余尾块也视为损坏，不能只读到“足够长”就假装校验完整。
      if (actualCount != count || bytes.length != item.byteLength)
        throw StateError('附件数据长度不符');
      return bytes.takeBytes();
    });
  }

  /// 与新增/编辑账目共用事务，全部原图和元数据失败时金额修改也一起回滚。
  static Future<void> replace(
    DatabaseExecutor txn,
    LedgerAttachmentChanges changes, {
    int? entryId,
    int? transferId,
  }) async {
    final where = _where(entryId, transferId);
    final owner = entryId ?? transferId;
    final current = await txn.query(
      'ledger_attachments',
      where: where,
      whereArgs: [owner],
    );
    final ids = current.map((row) => row['id'] as int).toSet();
    // 旧编辑器的附件集合必须与当前一致，防止覆盖后来加入或移除的截图。
    if (ids.length != changes.expectedIds.length ||
        !ids.containsAll(changes.expectedIds))
      throw StateError('账目附件已变化，请重新打开编辑');
    final retained = changes.items
        .where((item) => item.id > 0)
        .map((item) => item.id)
        .toSet();
    // 不允许借主键关联另一笔账目，也不能一张图重复占据多个槽位。
    if (!ids.containsAll(retained) ||
        retained.length != changes.items.where((item) => item.id > 0).length)
      throw StateError('附件身份无效');
    final total = changes.items.fold<int>(
      0,
      (sum, item) => sum + item.byteLength,
    );
    // 保存原字节且有明确技术预算，超限整次拒绝，不静默压缩或丢弃后面的图片。
    if (total > ledgerAttachmentTotalBytes ||
        changes.items.any(
          (item) =>
              item.byteLength <= 0 ||
              item.byteLength > ledgerAttachmentMaxBytes,
        ))
      throw StateError('每张截图最多16MiB，每笔附件合计最多32MiB');
    // 移除只在用户保存账目时提交，外键会在同事务清理对应图片块。
    for (final id in ids.difference(retained)) {
      await txn.delete('ledger_attachments', where: 'id = ?', whereArgs: [id]);
    }
    // 顺序与表单一致，保留项只改排序，不读取或重写大图。
    for (int index = 0; index < changes.items.length; index++) {
      final item = changes.items[index];
      // 已有身份必须仍对应原元数据，不能假借保留原图改变字节数或类型。
      if (item.id > 0) {
        final old = current.singleWhere((row) => row['id'] == item.id);
        // 元数据变化说明快照过时或调用错误，拒绝覆盖而非猜测修复。
        if (old['byte_length'] != item.byteLength ||
            old['extension'] != item.extension)
          throw StateError('附件元数据已变化');
        await txn.update(
          'ledger_attachments',
          {'sort_order': index},
          where: 'id = ?',
          whereArgs: [item.id],
        );
      } else {
        // 新图片必须有完整字节且格式与元数据一致，不能创建只有名字的空附件。
        final bytes = item.bytes;
        // 新图内容和声明长度都复核，防止调用方绕过表单提交空数据。
        if (bytes == null ||
            bytes.length != item.byteLength ||
            ledgerImageExtension(bytes) != item.extension)
          throw StateError('新附件内容不完整或格式不符');
        final id = await txn.insert('ledger_attachments', {
          'entry_id': entryId,
          'transfer_id': transferId,
          'name': item.name,
          'byte_length': bytes.length,
          'extension': item.extension,
          'sort_order': index,
        });
        // 按固定上限写BLOB，恢复时可逐块核对完整性与归属。
        for (int offset = 0; offset < bytes.length; offset += _chunkBytes) {
          final end = (offset + _chunkBytes).clamp(0, bytes.length);
          await txn.insert('ledger_attachment_chunks', {
            'attachment_id': id,
            'chunk_index': offset ~/ _chunkBytes,
            'data': Uint8List.sublistView(bytes, offset, end),
          });
        }
      }
    }
  }
}
