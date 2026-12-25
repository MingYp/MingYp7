// 职责：当前与上次标签组的网址/标题快照；入口BrowserSessionStore。
// 取舍：保存HTTP(S)与应用内本地 HTML 地址，恢复重新加载，不承诺表单、滚动、POST体或登录现场恢复。
import 'dart:convert';

import 'package:sqflite/sqflite.dart';

import 'browser_database.dart';
import 'browser_local_html_uri.dart';
import 'url_utils.dart';

/// 复用settings保存小型快照，不为会话元数据创建另一套数据库连接。
abstract final class BrowserSessionStore {
  /// 进入工作区时将上次快照固定为previous，防止当前首页加载覆盖可恢复集合。
  static Future<List<({String url, String title})>> begin() async {
    final db = await BrowserDatabase.instance();
    return db.transaction((txn) async {
      final rows = await txn.query(
        'settings',
        where: 'key IN (?, ?)',
        whereArgs: ['tabs.current', 'tabs.previous'],
      );
      // 从未保存过标签组时不创建虚假的首页恢复记录。
      if (rows.isEmpty) return <({String url, String title})>[];
      // 按稳定设置键组装快照，查询返回顺序不能决定哪个标签组是当前组。
      final values = {for (final row in rows) row['key']: row['value']};
      var value = (values['tabs.current'] ?? values['tabs.previous']) as String;
      var decoded = jsonDecode(value);
      // 早期空快照不应吞掉仍存在的上次有效组，空页不能充当恢复结果。
      if (decoded is List &&
          decoded.isEmpty &&
          values['tabs.previous'] != null) {
        value = values['tabs.previous'] as String;
        decoded = jsonDecode(value);
      }
      // 结构损坏明确失败，不能显示空组后覆盖已有恢复依据。
      if (decoded is! List || decoded.length > 12)
        throw StateError('上次标签组格式损坏');
      final tabs = <({String url, String title})>[];
      // 每条网址严格检查，不能截断或替换后加载到另一个目的地。
      for (final raw in decoded) {
        // 只接受 HTTP(S) 或本应用生成的本地 HTML 地址，file 等其他本地协议不会在恢复时执行。
        if (raw is! Map ||
            raw['url'] is! String ||
            (!isValidHttpUrl(raw['url'] as String) &&
                !isBrowserLocalHtmlUrl(raw['url'] as String)) ||
            (raw['url'] as String).length > 8192 ||
            (raw['title'] != null && raw['title'] is! String))
          throw StateError('上次标签网址无效');
        tabs.add((
          url: raw['url'] as String,
          title: raw['title'] as String? ?? '',
        ));
      }
      await txn.insert('settings', {
        'key': 'tabs.previous',
        'value': value,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      return tabs;
    });
  }

  /// 快照由工作区串行提交，后台标题变化不会反盖更新的网址集合。
  static Future<void> save(List<({String url, String title})> tabs) async {
    final rows = <Map<String, String>>[];
    // 空白视图不构成可恢复标签，只保留网页或本应用本地 HTML 地址，不截断有效URL。
    for (final tab in tabs) {
      // 应用内本地 HTML 地址同样属于可恢复浏览页；其它非网页协议仍不保存。
      if (!isValidHttpUrl(tab.url) && !isBrowserLocalHtmlUrl(tab.url)) continue;
      // 单地址上限沿用最近关闭记录的口径。
      if (tab.url.length > 8192) throw StateError('网址过长，标签组尚未保存');
      rows.add({
        'url': tab.url,
        'title': String.fromCharCodes(tab.title.runes.take(2048)),
      });
    }
    // 当前只有未就绪空页时保留上次成功快照，不能用初始化占位页擦掉恢复依据。
    if (rows.isEmpty) return;
    final db = await BrowserDatabase.instance();
    await db.insert('settings', {
      'key': 'tabs.current',
      'value': jsonEncode(rows),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }
}
