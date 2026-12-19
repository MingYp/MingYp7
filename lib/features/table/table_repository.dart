// ─────────────────────────────────────────────────────────────
// 文件：lib/features/table/table_repository.dart
// 职责：表格模块唯一的持久化入口：列出、新建、更新内容、重命名与删除整张表。
// 对外入口：TableRepository 静态方法。
// 取舍：每次保存整行覆盖（含 cells JSON），不做单元格级增量——单表体积很小，
//       整行写入天然原子，不会出现「改了一半」的中间状态；重命名单独更新元信息，
//       避免列表旧快照中的单元格覆盖已保存的新内容。
// ─────────────────────────────────────────────────────────────

import 'dart:convert';

import 'package:sqflite/sqflite.dart';

import 'table_database.dart';
import 'table_domain.dart';
import 'table_draft_domain.dart';
import 'table_edit_domain.dart';

// #region 仓库
/// 表格持久化边界。
class TableRepository {
  // 不持有界面状态，静态接口避免多页面各自维护仓库实例。
  TableRepository._();

  /// 列出全部表格，最近修改的排在前面。
  static Future<List<TableDoc>> list() async {
    final Database database = await TableDatabase.instance();
    final List<Map<String, Object?>> rows = await database.query(
      'sheets',
      orderBy: 'updated_at DESC',
    );
    return <TableDoc>[
      for (final Map<String, Object?> row in rows) _fromRow(row),
    ];
  }

  /// 统一搜索只取名称元数据，不为匹配表名解码所有单元格或恢复草稿。
  static Future<List<Map<String, Object?>>> searchNames(
    String query, {
    int offset = 0,
  }) async {
    final database = await TableDatabase.instance();
    return database.query(
      'sheets',
      columns: ['id', 'name', 'kind', 'updated_at'],
      where: 'instr(lower(name), lower(?)) > 0',
      whereArgs: [query.trim()],
      orderBy: 'updated_at DESC, id DESC',
      limit: 80,
      offset: offset,
    );
  }

  /// 点击搜索结果后再读完整存档，删除的主键不能被同名新表代替。
  static Future<TableDoc?> get(int id) async {
    final database = await TableDatabase.instance();
    final rows = await database.query(
      'sheets',
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    return rows.isEmpty ? null : _fromRow(rows.single);
  }

  // #region 独立恢复草稿
  /// 只读取所选表的草稿；坏数据明确报错，禁止拿空表覆盖可恢复内容。
  static Future<TableRecoveryDraft?> loadDraft(int id) async {
    final database = await TableDatabase.instance();
    final rows = await database.query(
      'table_drafts',
      where: 'sheet_id = ?',
      whereArgs: [id],
    );
    // 没有草稿属于正常首次打开，不创建占位内容。
    if (rows.isEmpty) return null;
    final row = rows.single;
    final raw = jsonDecode(row['content'] as String);
    // 草稿必须保留完整矩阵；不使用模型的容错补空来掩盖暂存损坏。
    if (raw is! Map ||
        !TableKind.values.any((kind) => kind.name == raw['kind']) ||
        raw['name'] is! String) {
      throw const FormatException('恢复草稿格式损坏，已保留原数据');
    }
    final cells = raw['cells'];
    // 与编辑器现有尺寸保持一致，异常恢复不能绕过资源边界。
    if (cells is! List || cells.isEmpty || cells.length > 60) {
      throw const FormatException('恢复草稿行数无效，已保留原数据');
    }
    int? columns;
    // 每行必须等宽且全部为真实单元格，缺失内容时整份拒绝恢复。
    for (final line in cells) {
      // 任一行损坏都不能静默截掉，再次打开仍保留可排查的草稿。
      if (line is! List ||
          line.isEmpty ||
          line.length > 12 ||
          (columns != null && line.length != columns) ||
          line.any(
            (cell) =>
                cell is! Map ||
                cell['text'] is! String ||
                cell['courses'] is! List ||
                (cell['isFormula'] != null && cell['isFormula'] is! bool),
          )) {
        throw const FormatException('恢复草稿单元格不完整，已保留原数据');
      }
      columns = line.length;
    }
    // 草稿由当前模型完整写出，尺寸声明不符时拒绝容错补空，课程表仍固定七列。
    if (raw['rowCount'] != cells.length ||
        raw['colCount'] != columns ||
        (raw['kind'] == TableKind.schedule.name && columns != 7)) {
      throw const FormatException('恢复草稿尺寸不一致，已保留原数据');
    }
    return TableRecoveryDraft(
      document: TableDoc.fromJson(raw.cast<String, Object?>(), id: id),
      baseContent: row['base_content'] as String,
      baseUpdatedAt: row['base_updated_at'] as int,
      capturedAt: row['captured_at'] as int,
    );
  }

  /// 暂存与存档基线在同一事务核对，迟到的自动写入不能复活已保存或已删除表的旧草稿。
  static Future<void> writeDraft(
    TableDoc document, {
    required String baseContent,
    required int baseUpdatedAt,
  }) async {
    final database = await TableDatabase.instance();
    await database.transaction((txn) async {
      final rows = await txn.query(
        'sheets',
        where: 'id = ?',
        whereArgs: [document.id],
      );
      // 来源身份消失时不创建孤立草稿，也不自动新建正式表格。
      if (rows.isEmpty) throw StateError('原表已删除，草稿暂存未提交');
      final live = _fromRow(rows.single);
      // 时间和内容同时比较，连同值保存也能使旧的排队写入失效。
      if (live.updatedAt != baseUpdatedAt ||
          tableContentKey(live) != baseContent) {
        throw StateError('原存档已变化，请先保存当前内容或重新打开表格');
      }
      // 撤销回正式存档后清除独立草稿，避免下次弹出无意义恢复提示。
      if (tableContentKey(document) == baseContent) {
        await txn.delete(
          'table_drafts',
          where: 'sheet_id = ?',
          whereArgs: [document.id],
        );
        return;
      }
      await txn.insert('table_drafts', {
        'sheet_id': document.id,
        'content': jsonEncode(document.toJson()),
        'base_content': baseContent,
        'base_updated_at': baseUpdatedAt,
        'captured_at': DateTime.now().millisecondsSinceEpoch,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    });
  }

  /// 用户明确放弃后删除所选表的独立草稿，不改变正文、课程或视图设置。
  static Future<void> discardDraft(int id) async {
    final database = await TableDatabase.instance();
    await database.delete(
      'table_drafts',
      where: 'sheet_id = ?',
      whereArgs: [id],
    );
  }
  // #endregion

  /// 新建一张表并回传带主键与时间戳的结果；失败抛中文异常由页面提示。
  static Future<TableDoc> insert(TableDoc doc) async {
    final Database database = await TableDatabase.instance();
    final int now = DateTime.now().millisecondsSinceEpoch;
    // 写入用统一错误边界：数据库细节转成中文异常，页面不必知道 SQL 错误码。
    try {
      final int id = await database.insert('sheets', _toRow(doc, now));
      return doc.copyWith(id: id, updatedAt: now);
    } catch (error) {
      throw StateError('保存表格失败：$error');
    }
  }

  /// 在同一事务复制最新存档及视图设置，副本拥有新身份，修改互不影响。
  static Future<TableDoc> duplicate(int sourceId, String name) async {
    final trimmed = name.trim();
    // 身份和名称都必须有效，不能复制出无来源或不可辨认的空记录。
    if (sourceId <= 0 || trimmed.isEmpty) {
      throw ArgumentError('请选择已保存的表格并填写副本名称');
    }
    final database = await TableDatabase.instance();
    return database.transaction((txn) async {
      final rows = await txn.query(
        'sheets',
        where: 'id = ?',
        whereArgs: [sourceId],
      );
      // 菜单可能持有已删除身份，禁止用过期列表快照复活原表。
      if (rows.isEmpty) throw StateError('原表已删除，请刷新');
      final source = Map<String, Object?>.of(rows.single);
      // 先检查正文可解码，再原样复制原始列，避免复制损坏内容或丢失排版字段。
      _fromRow(source);
      source.remove('id');
      source['name'] = trimmed;
      source['updated_at'] = DateTime.now().millisecondsSinceEpoch;
      final id = await txn.insert('sheets', source);
      final settings = await txn.query(
        'table_view_settings',
        where: 'sheet_id = ?',
        whereArgs: [sourceId],
      );
      // 有独立列宽/冻结偏好才复制，未设置时沿用原表的默认显示。
      if (settings.isNotEmpty) {
        await txn.insert('table_view_settings', {
          'sheet_id': id,
          'value': settings.single['value'],
        });
      }
      return _fromRow({...source, 'id': id});
    });
  }

  /// 按主键覆盖更新；未保存的表直接报错，避免静默丢失内容。
  static Future<TableDoc> update(TableDoc doc) async {
    // 未提交文档不具有可覆盖身份，由新建入口负责首次保存。
    if (doc.id <= 0) throw StateError('这张表还没有保存，不能更新');
    final Database database = await TableDatabase.instance();
    final int now = DateTime.now().millisecondsSinceEpoch;
    // 正式正文与对应草稿同事务收尾，保存成功后不会留下旧恢复入口。
    try {
      return await database.transaction((txn) async {
        final int changed = await txn.update(
          'sheets',
          _toRow(doc, now),
          where: 'id = ?',
          whereArgs: [doc.id],
        );
        // 过期编辑器不能复活已删除身份，草稿清理也随本事务回滚。
        if (changed == 0) throw StateError('这张表已被删除');
        await txn.delete(
          'table_drafts',
          where: 'sheet_id = ?',
          whereArgs: [doc.id],
        );
        return doc.copyWith(updatedAt: now);
      });
    } on StateError {
      // 保留身份失效的可操作原因，不误报为普通磁盘写入失败。
      rethrow;
    } catch (error) {
      // 事务失败同时保留存档和恢复草稿，页面仍可继续编辑重试。
      throw StateError('保存表格失败：$error');
    }
  }

  /// 只更新名称与时间，不把列表快照的单元格或学期设置重新写入数据库。
  static Future<void> rename(int id, String name) async {
    // 拒绝尚未持久化的身份和空名称，不能把无效输入伪装成成功更新。
    if (id <= 0) throw StateError('这张表还没有保存，不能重命名');
    final String trimmed = name.trim();
    // 空白名称没有可辨识信息，保留原名称让调用方修正后重试。
    if (trimmed.isEmpty) throw StateError('表格名称不能为空');
    final Database database = await TableDatabase.instance();
    // 单条更新保持原子性；只提交本次确实修改的两列，保留最新正文。
    try {
      final int changed = await database.update(
        'sheets',
        <String, Object?>{
          'name': trimmed,
          'updated_at': DateTime.now().millisecondsSinceEpoch,
        },
        where: 'id = ?',
        whereArgs: <Object?>[id],
      );
      // 旧菜单可能持有已删除身份，明确报错而不是提示重命名成功。
      if (changed == 0) throw StateError('这张表已被删除');
    } on StateError {
      // 保留身份失效的中文原因，避免再套一层数据库失败描述。
      rethrow;
    } catch (error) {
      // 存储失败交给页面提示，不能返回成功后关闭用户的错误反馈。
      throw StateError('重命名表格失败：$error');
    }
  }

  /// 删除整张表；不存在时视作已完成。
  static Future<void> delete(int id) async {
    // 未提交身份没有可删除存档，直接结束且不生成占位记录。
    if (id <= 0) return;
    final Database database = await TableDatabase.instance();
    // 正文、草稿和独立视图偏好同时删除，避免已删除表留下无主恢复入口。
    await database.transaction((txn) async {
      await txn.delete('table_drafts', where: 'sheet_id = ?', whereArgs: [id]);
      await txn.delete(
        'table_view_settings',
        where: 'sheet_id = ?',
        whereArgs: <Object?>[id],
      );
      await txn.delete('sheets', where: 'id = ?', whereArgs: <Object?>[id]);
    });
  }

  // 行列数与学期日期一起写；矩阵保持原 JSON 结构，升级不会重建课程内容。
  static Map<String, Object?> _toRow(TableDoc doc, int updatedAt) =>
      <String, Object?>{
        'name': doc.name,
        'kind': doc.kind.name,
        'row_count': doc.rowCount,
        'col_count': doc.colCount,
        // 每格的课程和排版仍按原结构写入，日期新增列不重编码旧内容口径。
        'cells': jsonEncode(<List<Map<String, Object?>>>[
          // 逐行保留矩阵，避免行列缩减后使用旧的冗余尺寸重建空格。
          for (final List<TableCellData> row in doc.cells)
            <Map<String, Object?>>[
              // 单元格统一委托模型编码，保持自由表和课程表的数据格式一致。
              for (final TableCellData cell in row) cell.toJson(),
            ],
        ]),
        'start_week': doc.startWeek,
        'week_count': doc.weekCount,
        'current_week': doc.currentWeek,
        'term_start_ms': doc.termStartMs,
        'updated_at': updatedAt,
      };

  // 数据库行还原为文档；坏 JSON 明确报错，不静默给出一张空表覆盖原内容。
  static TableDoc _fromRow(Map<String, Object?> row) {
    final Object? rawCells = row['cells'];
    Object? cells;
    // 单元格在库里是 JSON 字符串，只有字符串才需要解析；其它类型交给下游校验。
    if (rawCells is String) {
      // 解析失败明确报错，不静默给出空表覆盖用户内容。
      try {
        cells = jsonDecode(rawCells);
      } on FormatException {
        // 损坏内容必须报错，不能伪装成空表后被下一次保存覆盖。
        throw const FormatException('表格内容已损坏，无法解析');
      }
    }
    return TableDoc.fromJson(<String, Object?>{
      'name': row['name'],
      'kind': row['kind'],
      'cells': cells,
      'startWeek': row['start_week'],
      'weekCount': row['week_count'],
      'currentWeek': row['current_week'],
      'termStartMs': row['term_start_ms'],
      'updatedAt': row['updated_at'],
    }, id: row['id'] is int ? row['id']! as int : 0);
  }
}
// #endregion
