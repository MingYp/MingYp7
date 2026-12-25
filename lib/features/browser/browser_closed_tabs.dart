// 职责：持久保存最近关闭页的网址和标题；入口BrowserClosedTabs，不保存Cookie、表单或WebView现场。
// 取舍：接受HTTP(S)与应用内本地 HTML 地址，关闭与历史访问分开；恢复只重新加载，不伪造网页前进后退栈。
import 'browser_database.dart';
import 'browser_local_html_uri.dart';
import 'url_utils.dart';

/// 数据库身份只用于移除对应关闭记录，不借用网页或收藏主键。
class BrowserClosedTab {
  /// 完整网址不截断，标题仅作列表显示。
  const BrowserClosedTab({
    required this.id,
    required this.url,
    required this.title,
  });
  final int id;
  final String url, title;
}

/// 最近关闭元数据复用原私有库，退出应用后仍可由用户显式选择恢复。
class BrowserClosedTabs {
  /// 静态仓库不持有WebView或页面状态，避免“关闭”后原网页仍被存储层保活。
  BrowserClosedTabs._();
  static const int maxEntries = 20;

  /// 读取失败向页面抛出，不把不能读取的关闭列表当成已经清空。
  static Future<List<BrowserClosedTab>> list() async {
    final db = await BrowserDatabase.instance();
    final rows = await db.query(
      'recently_closed_tabs',
      orderBy: 'id DESC',
      limit: maxEntries,
    );
    return rows
        .map(
          (row) => BrowserClosedTab(
            id: row['id'] as int,
            url: row['url'] as String,
            title: row['title'] as String,
          ),
        )
        .toList(growable: false);
  }

  /// 同一事务记录将关闭的页并裁剪旧元数据，不写或清除原浏览历史。
  static Future<void> addAll(List<({String url, String title})> tabs) async {
    final db = await BrowserDatabase.instance();
    await db.transaction((txn) async {
      // 空白页或无效初始网址不保存为可恢复网页，只收网页与本应用本地 HTML 地址。
      for (final tab in tabs) {
        // 本地 HTML 用应用内地址恢复收藏身份；file 等外部本地路径不进入关闭记录。
        if (!isValidHttpUrl(tab.url) && !isBrowserLocalHtmlUrl(tab.url)) continue;
        // 与现有收藏导入一致约束异常长网址，避免单行CursorWindow溢出。
        if (tab.url.length > 8192)
          throw StateError('网址超过8192字符，无法保存最近关闭页，请先修改地址');
        await txn.insert('recently_closed_tabs', {
          'url': tab.url,
          'title': String.fromCharCodes(tab.title.runes.take(4096)),
          'closed_at': DateTime.now().millisecondsSinceEpoch,
        });
      }
      await txn.rawDelete(
        'DELETE FROM recently_closed_tabs WHERE id NOT IN (SELECT id FROM recently_closed_tabs ORDER BY id DESC LIMIT ?)',
        [maxEntries],
      );
    });
  }

  /// 新标签已经创建后才移除对应关闭条目，恢复准备失败保留原记录供重试。
  static Future<void> remove(int id) async {
    final db = await BrowserDatabase.instance();
    await db.delete('recently_closed_tabs', where: 'id = ?', whereArgs: [id]);
  }

  /// 只清空用户确认的关闭元数据，不碰收藏、普通历史或离线文章。
  static Future<void> clear() async {
    final db = await BrowserDatabase.instance();
    await db.delete('recently_closed_tabs');
  }
}
