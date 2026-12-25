// ─────────────────────────────────────────────────────────────
// 职责：收藏/文件夹/历史/偏好的持久化，以及书签导出快照、只新增的原子导入。
// 对外入口：BrowserRepository 静态 API，并重新导出 domain 兼容旧模型 import。
// 取舍：每次写入的校验、关联检查和提交都放同一事务；旧 URL 键、ID 和时间不
//       自动改写，同网址再次收藏不 replace，标题只有显式编辑才允许改变。
//       历史只接收 HTTP(s)，是否真正完成/是否纯锚点由外壳判断；epoch 防旧回调
//       在清空后回写。时间只在持久化边界产生，domain 始终是 UTC 纯值转换。
// ─────────────────────────────────────────────────────────────

import 'dart:convert';

import 'package:sqflite/sqflite.dart';

import 'browser_bookmark_export.dart';
import 'browser_bookmark_import.dart';
import 'browser_database.dart';
import 'browser_domain.dart';
import 'browser_reader_domain.dart';
import 'browser_element_block_domain.dart';
import 'browser_local_html_uri.dart';
import 'browser_tools_domain.dart';

export 'browser_domain.dart';

// #region 事务仓库
/// 本模块独立的数据入口；连接由数据库层复用，界面不持有 SQLite 事务。
class BrowserRepository {
  /// 私有构造：本类只有静态成员，不允许被实例化。
  BrowserRepository._();

  // 设置使用稳定英文键/枚举值，中文展示文案和平台状态不写入数据库。
  static const String _historyEpochKey = 'history_epoch';
  static const String _searchEngineKey = 'search_engine';
  // 元素屏蔽规则按站点存，键名带前缀 + 站点键，值是一行一条的选择器列表。
  static const String _blockRulePrefix = 'block:';
  static final RegExp _explicitHttp = RegExp(
    r'^https?://',
    caseSensitive: false,
  );

  /// 按原网址唯一键读取收藏态，兼容旧行而不在查询时悄悄重写 URL。
  static Future<bool> isBookmarked(String url) =>
      _withDatabase<bool>('读取收藏状态', (Database db) async {
        final List<Map<String, Object?>> rows = await db.query(
          'bookmarks',
          columns: <String>['id'],
          where: 'url = ?',
          whereArgs: <Object?>[url],
          limit: 1,
        );
        return rows.isNotEmpty;
      });

  /// 新增收藏；同 URL 默认无修改成功，不覆盖旧标题/文件夹/ID/created_at。
  /// 表单可要求重复时明确报错；复核与写入同事务，避免预查询后竞态造成假保存。
  /// 旧两参数调用保持可用；新收藏不传 folderId 即归默认收藏。
  static Future<void> addBookmark(
    String url,
    String title, {
    int? folderId,
    bool rejectExisting = false,
  }) => _write<void>('添加收藏', (Transaction txn) async {
    final String address = _requireHttpUrl(url);
    await _requireFolder(txn, folderId);
    final List<Map<String, Object?>> existing = await txn.query(
      'bookmarks',
      columns: <String>['id'],
      // 同时照顾旧调用方原键；不为“补协议/去外围空白”而重建旧记录。
      where: 'url = ? OR url = ?',
      whereArgs: <Object?>[address, url],
      limit: 1,
    );
    if (existing.isNotEmpty) {
      // 网址重复时按调用方意图处理：拒绝新增，不擅自覆盖已保存的标题和文件夹。
      if (rejectExisting) {
        throw const _BrowserRepositoryException(
          '该网址已在收藏中，原标题和文件夹保持不变；如需修改请编辑原收藏',
        );
      }
      // 复用旧记录时直接结束，不重复插入。
      return;
    }
    await txn.insert('bookmarks', <String, Object?>{
      'url': address,
      'title': title,
      'created_at': DateTime.now().millisecondsSinceEpoch,
      'folder_id': folderId,
    });
  });

  /// 显式编辑收藏；只改用户可编辑字段，URL 与另一条冲突时整个事务拒绝。
  /// 无论修改标题还是移动文件夹都不重建身份、不刷新最初收藏时间。
  static Future<void> updateBookmark({
    required int id,
    required String url,
    required String title,
    int? folderId,
  }) => _write<void>('编辑收藏', (Transaction txn) async {
    _requirePositiveId(id, '收藏');
    final String address = _requireHttpUrl(url);
    final List<Map<String, Object?>> current = await txn.query(
      'bookmarks',
      columns: <String>['id'],
      where: 'id = ?',
      whereArgs: <Object?>[id],
      limit: 1,
    );
    if (current.isEmpty) {
      // 记录已被别处删除：保留原数据不误建新记录，提示刷新后重试。
      throw const _BrowserRepositoryException('这条收藏已不存在，请刷新后重试');
    }
    await _requireFolder(txn, folderId);
    final List<Map<String, Object?>> conflict = await txn.query(
      'bookmarks',
      columns: <String>['id'],
      where: '(url = ? OR url = ?) AND id <> ?',
      whereArgs: <Object?>[address, url, id],
      limit: 1,
    );
    if (conflict.isNotEmpty) {
      // 改网址时撞上另一条已有收藏：保持两条原样，避免网址重复。
      throw const _BrowserRepositoryException('这个网址已被另一条收藏使用，请保留原记录或修改网址');
    }
    await txn.update(
      'bookmarks',
      <String, Object?>{'url': address, 'title': title, 'folder_id': folderId},
      where: 'id = ?',
      whereArgs: <Object?>[id],
    );
  });

  /// 按旧网址键取消收藏；删除不导航，因此旧的无效网址也可以安全移除。
  /// 不要求规范化或验证可导航性，连旧版可能留下的空键也可按原键幂等删除。
  static Future<void> removeBookmark(String url) => _write<void>('删除收藏', (
    Transaction txn,
  ) async {
    await txn.delete('bookmarks', where: 'url = ?', whereArgs: <Object?>[url]);
  });

  /// 查询收藏快照；不传筛选仍兼容旧入口，默认收藏通过 unfiledOnly 明确表达。
  /// URL/标题作字面子串搜索，通配符已转义；相同时间用 ID 保持稳定降序。
  static Future<List<BookmarkItem>> listBookmarks({
    String query = '',
    int? folderId,
    bool unfiledOnly = false,
    int? limit,
    int? offset,
  }) => _withDatabase<List<BookmarkItem>>('读取收藏', (Database db) async {
    if (folderId != null && unfiledOnly) {
      // 两个筛选条件互相矛盾，同时给出会筛出空集，直接拒绝避免误导。
      throw const _BrowserRepositoryException('默认收藏和指定文件夹不能同时筛选');
    }
    final List<String> clauses = <String>[];
    final List<Object?> arguments = <Object?>[];
    _addSearch(clauses, arguments, query);
    // 未分类范围使用空关联条件，不能与具体文件夹筛选混用。
    if (unfiledOnly) {
      clauses.add('folder_id IS NULL');
    } else // 明确选择真实文件夹才按其主键查询，不以排序位置决定归属。
    if (folderId != null) {
      _requirePositiveId(folderId, '文件夹');
      clauses.add('folder_id = ?');
      arguments.add(folderId);
    }
    final List<Map<String, Object?>> rows = await db.query(
      'bookmarks',
      where: _where(clauses),
      whereArgs: arguments,
      orderBy: 'created_at DESC, id DESC',
      limit: limit,
      offset: offset,
    );
    return List<BookmarkItem>.unmodifiable(rows.map(BookmarkItem.fromMap));
  });

  /// 全局搜索点击后按原主键复核，收藏被编辑时导航到最新明确保存的网址。
  static Future<BookmarkItem?> bookmarkById(int id) =>
      _withDatabase('读取指定收藏', (Database db) async {
        final rows = await db.query(
          'bookmarks',
          where: 'id = ?',
          whereArgs: [id],
          limit: 1,
        );
        return rows.isEmpty ? null : BookmarkItem.fromMap(rows.single);
      });

  /// 查询手动创建的单层文件夹；不预置默认文件夹，改名不改变创建排序。
  static Future<List<BookmarkFolder>> listFolders() =>
      _withDatabase<List<BookmarkFolder>>('读取文件夹', (Database db) async {
        final List<Map<String, Object?>> rows = await db.query(
          'bookmark_folders',
          orderBy: 'created_at DESC, id DESC',
        );
        return List<BookmarkFolder>.unmodifiable(
          rows.map(BookmarkFolder.fromMap),
        );
      });

  /// 在同一只读事务冻结全部收藏与文件夹，避免两次查询之间改目录造成导出漏项。
  /// 不复用当前页筛选，不持有事务等待系统保存器，也不读取历史或 Cookie。
  static Future<BrowserBookmarkExportSnapshot> bookmarkExportSnapshot() =>
      _withDatabase<BrowserBookmarkExportSnapshot>(
        '读取全部书签导出快照',
        (Database db) => db.transaction<BrowserBookmarkExportSnapshot>((
          Transaction txn,
        ) async {
          final List<Map<String, Object?>> folders = await txn.query(
            'bookmark_folders',
            orderBy: 'created_at DESC, id DESC',
          );
          final List<Map<String, Object?>> bookmarks = await txn.query(
            'bookmarks',
            orderBy: 'created_at DESC, id DESC',
          );
          return BrowserBookmarkExportSnapshot(
            bookmarks: bookmarks.map(BookmarkItem.fromMap),
            folders: folders.map(BookmarkFolder.fromMap),
          );
        }),
      );

  /// 为本地 HTML 书签生成只读清单；搜索与当前目录不能改变一次导入的范围。
  static Future<BrowserBookmarkImportPreview> previewBookmarkImport(
    BrowserBookmarkImportFile file,
  ) => _withDatabase<BrowserBookmarkImportPreview>(
    '读取书签导入预览',
    (Database db) => db.transaction<BrowserBookmarkImportPreview>(
      (Transaction txn) async => _planImport(txn, file, await _folderIds(txn)),
    ),
  );

  /// 用户确认后在同一事务内复核并只插入清单中的内容；任一写入失败则整体回滚。
  static Future<void> importBookmarks(BrowserBookmarkImportPreview preview) =>
      _write<void>('导入书签', (Transaction txn) async {
        Map<String, int> folders = await _folderIds(txn);
        final BrowserBookmarkImportPreview current = await _planImport(
          txn,
          preview.file,
          folders,
        );
        if (!preview.sameChangesAs(current)) {
          // 预览后清单已变：不能把旧的确认结果写进去，否则会导入用户没看到的条目。
          throw const _BrowserRepositoryException('预览后收藏已变化，请重新选择文件确认新清单');
        }
        final int importedAt = DateTime.now().millisecondsSinceEpoch;
        if (current.foldersToAdd.isNotEmpty) {
          final Batch batch = txn.batch();
          for (final String name in current.foldersToAdd) {
            batch.insert('bookmark_folders', <String, Object?>{
              'name': name,
              'created_at': current.file.folders[name] ?? importedAt,
            });
          }
          // 事务的 Batch 仍在外层提交前；读回 id 跟随 INSERT，不更新旧文件夹。
          await batch.commit(noResult: true);
          folders = await _folderIds(txn);
        }
        if (current.bookmarksToAdd.isEmpty) return;
        final Batch batch = txn.batch();
        // 逐条导入：文件夹名必须能解析成已建的 ID，否则宁可不写这一批。
        for (final BrowserImportBookmark item in current.bookmarksToAdd) {
          final String? folderName = item.folderName;
          final int? folderId = folders[folderName];
          if (folderName != null && folderId == null) {
            // 导入清单引用了不存在的文件夹：说明清单与当前库不一致，整批拒绝。
            throw const _BrowserRepositoryException('无法确定导入的文件夹归属，未写入书签');
          }
          // SQL 唯一约束仍是最后防线；不使用 REPLACE 或忽略错误来掩盖部分提交。
          batch.insert('bookmarks', <String, Object?>{
            'url': item.url,
            'title': item.title,
            'created_at': item.createdAtMillis ?? importedAt,
            'folder_id': folderId,
          });
        }
        await batch.commit(noResult: true);
      });

  // 只收集查重所需列，预览与确认的数据库快照都在同一事务内取得。
  static Future<Map<String, int>> _folderIds(Transaction txn) async {
    final List<Map<String, Object?>> rows = await txn.query(
      'bookmark_folders',
      columns: <String>['id', 'name'],
    );
    return <String, int>{
      for (final Map<String, Object?> row in rows)
        (row['name'] as String): row['id'] as int,
    };
  }

  static Future<BrowserBookmarkImportPreview> _planImport(
    Transaction txn,
    BrowserBookmarkImportFile file,
    Map<String, int> folders,
  ) async {
    final List<Map<String, Object?>> rows = await txn.query(
      'bookmarks',
      columns: <String>['url'],
    );
    return planBrowserBookmarkImport(
      file: file,
      existingUrls: rows.map(
        (Map<String, Object?> row) => row['url'] as String,
      ),
      existingFolderNames: folders.keys.toSet(),
    );
  }

  /// 手动创建/改名文件夹；名称去外围空白后非空且唯一，改名只更新 name。
  /// 唯一性检查与写入同事务，错误保留原文件夹和所有书签关联。
  static Future<void> saveFolder({int? id, required String name}) =>
      _write<void>('保存文件夹', (Transaction txn) async {
        final String value = name.trim();
        if (value.isEmpty) {
          // 文件夹名去空白后为空不算合法名称。
          throw const _BrowserRepositoryException('请输入文件夹名称');
        }
        if (id != null) await _requireFolder(txn, id);
        final List<Map<String, Object?>> duplicate = await txn.query(
          'bookmark_folders',
          columns: <String>['id'],
          where: id == null ? 'name = ?' : 'name = ? AND id <> ?',
          whereArgs: id == null ? <Object?>[value] : <Object?>[value, id],
          limit: 1,
        );
        if (duplicate.isNotEmpty) {
          // 同一层级不允许重名文件夹，重命名也要检查（排除自身）。
          throw const _BrowserRepositoryException('已有同名文件夹，请使用不同名称');
        }
        if (id == null) {
          await txn.insert('bookmark_folders', <String, Object?>{
            'name': value,
            'created_at': DateTime.now().millisecondsSinceEpoch,
          });
        } else {
          await txn.update(
            'bookmark_folders',
            <String, Object?>{'name': value},
            where: 'id = ?',
            whereArgs: <Object?>[id],
          );
        }
      });

  /// 界面确认后删除文件夹；先把关联收藏移回 null，再删文件夹，绝不删收藏。
  /// 显式迁移和删除同事务，外键 SET NULL 是防孤立引用的第二道保护。
  static Future<void> deleteFolder(int id) =>
      _write<void>('删除文件夹', (Transaction txn) async {
        await _requireFolder(txn, id);
        await txn.update(
          'bookmarks',
          <String, Object?>{'folder_id': null},
          where: 'folder_id = ?',
          whereArgs: <Object?>[id],
        );
        await txn.delete(
          'bookmark_folders',
          where: 'id = ?',
          whereArgs: <Object?>[id],
        );
      });

  /// 保存当次完成访问，重复 URL 不去重；旧两参数即时调用仍可不带 epoch。
  /// 新外壳必须传导航开始时取得的 epoch，代数不一致就跳过而不产生新时间/行。
  static Future<void> recordHistory(
    String url,
    String title, {
    int? expectedEpoch,
  }) => _write<void>('记录历史', (Transaction txn) async {
    if (expectedEpoch != null) {
      // 带了期望代号才做 CAS：代号不匹配说明页面换了历史区间，这次写入作废。
      if (expectedEpoch < 0) {
        // 负数不是合法代号，视为调用方状态损坏。
        throw const _BrowserRepositoryException('历史记录代数无效，请重新打开页面');
      }
      if (expectedEpoch != await _readHistoryEpoch(txn)) return;
    }
    // 本地 HTML 收藏只在应用内用虚拟地址记录访问，绝不写入真实 file 路径。
    final String address = isBrowserLocalHtmlUrl(url)
        ? url.trim()
        : _requireHttpUrl(url);
    await txn.insert('history', <String, Object?>{
      'url': address,
      'title': title,
      'visited_at': DateTime.now().millisecondsSinceEpoch,
    });
  });

  /// 全库搜索的锚点分页；默认 200 条兼容旧调用，before 为上一页最后一行。
  /// 时间/ID 严格降序避免同毫秒丢行，也避免新增访问导致 offset 翻页重复。
  static Future<List<HistoryItem>> listHistory({
    int limit = 200,
    String query = '',
    HistoryCursor? before,
  }) => _withDatabase<List<HistoryItem>>('读取历史', (Database db) async {
    if (limit <= 0) {
      // 分页每页条数必须为正，否则 LIMIT 0 会读不到任何记录却像「没有历史」。
      throw const _BrowserRepositoryException('历史每页条数必须大于零');
    }
    final List<String> clauses = <String>[];
    final List<Object?> arguments = <Object?>[];
    _addSearch(clauses, arguments, query);
    if (before != null) {
      _requirePositiveId(before.id, '历史分页锚点');
      clauses.add('(visited_at < ? OR (visited_at = ? AND id < ?))');
      arguments.addAll(<Object?>[
        before.visitedAtMillis,
        before.visitedAtMillis,
        before.id,
      ]);
    }
    final List<Map<String, Object?>> rows = await db.query(
      'history',
      where: _where(clauses),
      whereArgs: arguments,
      orderBy: 'visited_at DESC, id DESC',
      limit: limit,
    );
    return List<HistoryItem>.unmodifiable(rows.map(HistoryItem.fromMap));
  });

  /// 统计同一字面搜索条件的全库历史数，不把当前页条数当搜索总数。
  static Future<int> historyCount({String query = ''}) =>
      _withDatabase<int>('统计历史', (Database db) async {
        final List<String> clauses = <String>[];
        final List<Object?> arguments = <Object?>[];
        _addSearch(clauses, arguments, query);
        final String? filter = _where(clauses);
        final List<Map<String, Object?>> rows = await db.rawQuery(
          'SELECT COUNT(*) AS total FROM history'
          '${filter == null ? '' : ' WHERE $filter'}',
          arguments,
        );
        return rows.single['total'] as int;
      });

  /// 按 ID 删除一条历史；旧接口保留幂等删除，不影响其它相同 URL 的访问。
  static Future<void> deleteHistory(int id) =>
      _write<void>('删除历史', (Transaction txn) async {
        _requirePositiveId(id, '历史记录');
        await txn.delete('history', where: 'id = ?', whereArgs: <Object?>[id]);
      });

  /// 按明确选中的访问 ID 批量删除；同 URL 未选中的其它访问永远不在删除范围。
  /// 先快照、去重并校验全部 ID，再分块绑定参数；所有分块同事务，失败整体回滚。
  /// 不增加清空代数，后续完成的新访问不是这次勾选的历史，仍可正常记录。
  static Future<void> deleteHistories(Iterable<int> ids) {
    // 在进入异步事务前固定选区，防止调用方后续修改集合扩大或替换删除目标。
    final List<int> selectedIds = List<int>.unmodifiable(ids.toSet());
    return _write<void>('删除所选历史', (Transaction txn) async {
      if (selectedIds.isEmpty) {
        throw const _BrowserRepositoryException('请先勾选要删除的历史记录');
      }
      for (final int id in selectedIds) {
        _requirePositiveId(id, '历史记录');
      }
      // 已加载页数不限；每块最多 400 个参数，兼容较低的 SQLite 绑定参数上限。
      const int chunkSize = 400;
      for (int start = 0; start < selectedIds.length; start += chunkSize) {
        final int proposedEnd = start + chunkSize;
        final int end = proposedEnd < selectedIds.length
            ? proposedEnd
            : selectedIds.length;
        final List<int> chunk = selectedIds.sublist(start, end);
        final String placeholders = List<String>.filled(
          chunk.length,
          '?',
        ).join(',');
        await txn.delete(
          'history',
          where: 'id IN ($placeholders)',
          whereArgs: chunk,
        );
      }
    });
  }

  /// 清空全部历史并同事务增加代数，搜索/分页条件不能缩小“全部”的含义。
  /// 即使表为空也增加代数，确保清空前尚未完成的访问不能稍后回写。
  static Future<void> clearHistory() =>
      _write<void>('清空全部历史', (Transaction txn) async {
        final int epoch = await _readHistoryEpoch(txn);
        final int next = epoch + 1;
        if (next <= epoch) {
          // 整数溢出保护：代号到上限时不能再加，宁可拒绝清空也不回绕到负数。
          throw const _BrowserRepositoryException('历史清空代数已超出安全范围，无法清空');
        }
        await txn.delete('history');
        await _writeSetting(txn, _historyEpochKey, next.toString());
      });

  /// 读取当前清空代数；仅缺失设置视为初始 0，坏值不能回退而绕过清空保护。
  static Future<int> getHistoryEpoch() =>
      _withDatabase<int>('读取历史记录状态', (Database db) => _readHistoryEpoch(db));

  /// 读取搜索偏好，未知/缺失通过纯解析回到用户已确认的 Bing；不会自动访问。
  static Future<BrowserSearchEngine> getSearchEngine() =>
      _withDatabase<BrowserSearchEngine>('读取搜索引擎', (Database db) async {
        final List<Map<String, Object?>> rows = await db.query(
          'settings',
          columns: <String>['value'],
          where: 'key = ?',
          whereArgs: <Object?>[_searchEngineKey],
          limit: 1,
        );
        return parseSearchEngine(
          rows.isEmpty ? null : rows.first['value'] as String?,
        );
      });

  /// 用户显式切换时保存稳定枚举值；设置更新不清历史、cookie 或缓存。
  static Future<void> setSearchEngine(BrowserSearchEngine engine) =>
      _write<void>('保存搜索引擎', (Transaction txn) async {
        await _writeSetting(txn, _searchEngineKey, engine.name);
      });

  /// 读取某站点已屏蔽的元素选择器；没有规则时返回空列表。
  static Future<List<String>> getBlockSelectors(String siteKey) async {
    if (siteKey.isEmpty) return const <String>[];
    return _withDatabase<List<String>>('读取元素屏蔽规则', (Database db) async {
      final List<Map<String, Object?>> rows = await db.query(
        'settings',
        columns: <String>['value'],
        where: 'key = ?',
        whereArgs: <Object?>['$_blockRulePrefix$siteKey'],
        limit: 1,
      );
      return decodeBlockSelectors(
        rows.isEmpty ? null : rows.first['value'] as String?,
      );
    });
  }

  /// 覆盖写入某站点的屏蔽规则；传空列表等于清除该站规则。
  static Future<void> setBlockSelectors(
    String siteKey,
    List<String> selectors,
  ) => _write<void>('保存元素屏蔽规则', (Transaction txn) async {
    final String key = '$_blockRulePrefix$siteKey';
    final String encoded = encodeBlockSelectors(selectors);
    if (encoded.isEmpty) {
      // 规则清空时删除整行，不留下无意义的空设置。
      await txn.delete('settings', where: 'key = ?', whereArgs: <Object?>[key]);
      return;
    }
    await _writeSetting(txn, key, encoded);
  });

  /// 读取全部站点的屏蔽规则，供导出备份；没有规则时返回空表。
  static Future<Map<String, List<String>>> getAllBlockRules() =>
      _withDatabase<Map<String, List<String>>>('读取全部屏蔽规则', (Database db) async {
        // 只取 block: 前缀的键，其他设置不参与导出。
        final List<Map<String, Object?>> rows = await db.query(
          'settings',
          columns: <String>['key', 'value'],
          where: 'key LIKE ?',
          whereArgs: <Object?>['$_blockRulePrefix%'],
        );
        final Map<String, List<String>> rules = <String, List<String>>{};
        for (final Map<String, Object?> row in rows) {
          final Object? rawKey = row['key'];
          if (rawKey is! String) continue;
          final String site = rawKey.substring(_blockRulePrefix.length);
          if (site.isEmpty) continue;
          final List<String> selectors = decodeBlockSelectors(
            row['value'] as String?,
          );
          if (selectors.isNotEmpty) rules[site] = selectors;
        }
        return rules;
      });

  /// 合并导入规则：同站点取并集，不覆盖用户已有规则。
  /// 返回实际新增的规则条数，供界面给出「导入了几条」的反馈。
  static Future<int> mergeBlockRules(Map<String, List<String>> incoming) =>
      _write<int>('导入屏蔽规则', (Transaction txn) async {
        int added = 0;
        for (final MapEntry<String, List<String>> entry in incoming.entries) {
          final String site = entry.key;
          if (site.isEmpty) continue;
          final String key = '$_blockRulePrefix$site';
          // 事务内读取现值，避免导入与手动屏蔽同时发生时互相覆盖。
          final List<Map<String, Object?>> rows = await txn.query(
            'settings',
            columns: <String>['value'],
            where: 'key = ?',
            whereArgs: <Object?>[key],
            limit: 1,
          );
          final List<String> existing = decodeBlockSelectors(
            rows.isEmpty ? null : rows.first['value'] as String?,
          );
          final List<String> merged = <String>[...existing];
          for (final String selector in entry.value) {
            if (!merged.contains(selector)) {
              merged.add(selector);
              added++;
            }
          }
          if (merged.length != existing.length) {
            await _writeSetting(txn, key, encodeBlockSelectors(merged));
          }
        }
        return added;
      });

  // 所有读写共用中文错误边界；数据库层不会缓存失败打开过程，因此重试有效。
  // 校验错误原样显示，SQLite/平台细节仅留作内部原因，不直接泄露 SQL/系统路径。
  static Future<T> _withDatabase<T>(
    String operation,
    Future<T> Function(Database db) work,
  ) async {
    // 统一的数据库包装：业务异常原样上抛，其它异常转成带中文说明的仓库异常。
    try {
      final Database db = await BrowserDatabase.instance();
      return await work(db);
    } on _BrowserRepositoryException {
      rethrow;
    } catch (error) {
      throw _BrowserRepositoryException('$operation失败，请稍后重试', error);
    }
  }

  // 校验必须在此回调内执行，异常抛出后 sqflite 会整体回滚，而非半提交关联操作。
  static Future<T> _write<T>(
    String operation,
    Future<T> Function(Transaction txn) work,
  ) => _withDatabase<T>(operation, (Database db) => db.transaction<T>(work));

  // 验证完整地址但不重写已有显式 HTTP(s) 字符串；只给缺省协议补 HTTPS。
  // 路径/查询/fragment 不排序、不删除，唯一键仍对应旧表中的原网址文本。
  static String _requireHttpUrl(String value) {
    final String text = value.trim();
    final Uri? parsed = parseHttpAddress(text);
    if (parsed == null) {
      // 只接受 HTTP/HTTPS；其它协议（如外部应用链接）一律拒绝，不让浏览器打开。
      throw const _BrowserRepositoryException('请输入有效的 HTTP 或 HTTPS 网址');
    }
    return _explicitHttp.hasMatch(text) ? text : parsed.toString();
  }

  // 主键校验不将负数或默认收藏 null 误作真实文件夹/条目身份。
  static void _requirePositiveId(int id, String kind) {
    if (id <= 0) {
      throw _BrowserRepositoryException('$kind身份无效，请刷新后重试');
    }
  }

  // 默认收藏无需建表行；非空文件夹必须在同一事务中存在，防止写入失效关联。
  static Future<void> _requireFolder(Transaction txn, int? id) async {
    if (id == null) return;
    _requirePositiveId(id, '文件夹');
    final List<Map<String, Object?>> rows = await txn.query(
      'bookmark_folders',
      columns: <String>['id'],
      where: 'id = ?',
      whereArgs: <Object?>[id],
      limit: 1,
    );
    if (rows.isEmpty) {
      // 文件夹已被别处删除：拒绝写入，避免收藏指向不存在的文件夹。
      throw const _BrowserRepositoryException('这个文件夹已不存在，请刷新后重试');
    }
  }

  // 统一字面 LIKE：先转义转义符，再转义 %/_，参数绑定避免用户文本成为 SQL。
  static void _addSearch(
    List<String> clauses,
    List<Object?> arguments,
    String query,
  ) {
    final String text = query.trim();
    if (text.isEmpty) return;
    final String escaped = text
        .replaceAll('\\', '\\\\')
        .replaceAll('%', '\\%')
        .replaceAll('_', '\\_');
    clauses.add(r"(url LIKE ? ESCAPE '\' OR title LIKE ? ESCAPE '\')");
    arguments.addAll(<Object?>['%$escaped%', '%$escaped%']);
  }

  // 无条件时返回 null 而不是空 SQL；搜索与锚点/文件夹条件始终用 AND 组合。
  static String? _where(List<String> clauses) =>
      clauses.isEmpty ? null : clauses.join(' AND ');

  // 事务和普通读取共用同一代数解析；损坏值必须报错，不能把清空历史的保护归零。
  static Future<int> _readHistoryEpoch(DatabaseExecutor db) async {
    final List<Map<String, Object?>> rows = await db.query(
      'settings',
      columns: <String>['value'],
      where: 'key = ?',
      whereArgs: <Object?>[_historyEpochKey],
      limit: 1,
    );
    if (rows.isEmpty) return 0;
    final Object? value = rows.first['value'];
    final int? epoch = value is String ? int.tryParse(value) : null;
    if (epoch == null || epoch < 0) {
      // 代号损坏或缺失时停止写入历史，宁可不记也不要弄乱代数。
      throw const _BrowserRepositoryException('历史记录状态无效，已停止写入，请重试');
    }
    return epoch;
  }

  // 只有设置采用 replace：没有书签身份/创建时间可丢失，不可用于收藏或文件夹。
  static Future<void> _writeSetting(
    Transaction txn,
    String key,
    String value,
  ) async {
    await txn.insert('settings', <String, Object?>{
      'key': key,
      'value': value,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  // #region 阅读模式显示设置
  // 与屏蔽规则同表不同键，既有设置不受影响。
  static const String _readerSettingsKey = 'reader_settings';

  /// 读取阅读设置；第一次使用时返回适中的默认值，不写库。
  static Future<ReaderSettings> getReaderSettings() async {
    return _withDatabase<ReaderSettings>('读取阅读设置', (Database db) async {
      final List<Map<String, Object?>> rows = await db.query(
        'settings',
        columns: <String>['value'],
        where: 'key = ?',
        whereArgs: <Object?>[_readerSettingsKey],
        limit: 1,
      );
      // 没有存档时返回默认值；有内容时按同一份校验规则恢复。
      if (rows.isEmpty) return const ReaderSettings();
      final Object? decoded = jsonDecode(rows.single['value'] as String);
      if (decoded is! Map) throw const FormatException('阅读模式设置损坏');
      return ReaderSettings.fromJson(decoded.cast<String, Object?>());
    });
  }

  /// 保存阅读设置；只覆盖自己的键，不影响搜索或屏蔽规则。
  static Future<void> setReaderSettings(ReaderSettings settings) async {
    await _write<void>('保存阅读设置', (Transaction txn) async {
      await _writeSetting(
        txn,
        _readerSettingsKey,
        jsonEncode(settings.toJson()),
      );
    });
  }
  // #endregion

  // #region 浏览器增强工具设置
  // 与阅读设置同表不同键，不新增数据库结构，也不改动既有设置行。
  static const String _toolSettingsKey = 'browser_tool_settings';

  /// 读取浏览器增强工具设置；没有保存过或内容损坏时返回全默认设置。
  static Future<BrowserToolSettings> getToolSettings() async {
    return _withDatabase<BrowserToolSettings>('读取浏览器工具设置', (Database db) async {
      final List<Map<String, Object?>> rows = await db.query(
        'settings',
        columns: <String>['value'],
        where: 'key = ?',
        whereArgs: <Object?>[_toolSettingsKey],
        limit: 1,
      );
      // 首次使用没有该键，直接返回默认值且不写库。
      if (rows.isEmpty) return const BrowserToolSettings();
      try { // JSON 损坏或字段异常时由下方 catch 回退默认设置
        return BrowserToolSettings.fromJson(
          jsonDecode(rows.single['value'] as String),
        );
      } on FormatException {
        // 保存的 JSON 语法损坏时回退默认设置，不让浏览器打不开。
        return const BrowserToolSettings();
      }
    });
  }

  /// 保存浏览器增强工具设置；只覆盖自己的键，不影响搜索或屏蔽规则。
  static Future<void> setToolSettings(BrowserToolSettings settings) async {
    await _write<void>('保存浏览器工具设置', (Transaction txn) async {
      await _writeSetting(txn, _toolSettingsKey, jsonEncode(settings.toJson()));
    });
  }
  // #endregion
}
// #endregion

// #region 中文仓库错误
// 私有异常仅向界面提供可行动的中文文案，保留底层原因便于集中诊断而不改公开 API。
class _BrowserRepositoryException implements Exception {
  /// 构造：message 是给用户看的可行动文案，cause 是原始异常。
  const _BrowserRepositoryException(this.message, [this.cause]);

  /// 面向用户的中文说明，会被直接显示在提示里。
  final String message;

  /// 底层原始异常；只用于诊断，可选。
  final Object? cause;

  /// 直接返回中文文案，避免界面拿到带类型前缀的英文异常串。
  @override
  String toString() => message;
}
// #endregion
