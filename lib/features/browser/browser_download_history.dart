// 职责：持久下载元数据列表与逐条移除；入口BrowserDownloadHistory，不管理网络或外部文件。
// 取舍：不保存Cookie/UA/SAF URI或临时路径，已开始但无收尾只说明结束状态未知。
import 'browser_database.dart';

/// 每次明确开始单独建行，重试与重新下载不能篡改上一次成功记录。
abstract final class BrowserDownloadHistory {
  /// 开始记录成功才发起网络，失败时用户可在原确认页重试。
  static Future<int> begin(String url, String name) async {
    final uri = Uri.tryParse(url);
    // 协议、身份头或超长网址不可重放为普通下载，写记录前整次拒绝。
    if (uri == null ||
        !{'http', 'https'}.contains(uri.scheme) ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        url.length > 65536)
      throw const FormatException('下载网址无效或过长');
    final db = await BrowserDatabase.instance();
    final now = DateTime.now().millisecondsSinceEpoch;
    return db.insert('download_history', {
      'url': url,
      'name': name,
      'status': 'started',
      'started_at': now,
      'updated_at': now,
    });
  }

  /// 只写本次实际状态，传输完整与系统另存成功分开记录。
  static Future<void> finish(
    int id, {
    required String status,
    required String name,
    required int received,
    required int total,
  }) async {
    // 状态和字节数必须来自合法下载结果，拒绝把异常计数写成成功清单。
    if (!{'downloaded', 'saved', 'failed', 'cancelled'}.contains(status) ||
        received < 0 ||
        total < -1)
      throw const FormatException('下载记录状态无效');
    final db = await BrowserDatabase.instance();
    final changed = await db.update(
      'download_history',
      {
        'status': status,
        'name': name,
        'received': received,
        'total': total,
        'updated_at': DateTime.now().millisecondsSinceEpoch,
      },
      where: 'id = ?',
      whereArgs: [id],
    );
    // 记录已被移除时明确失败，不重建一条失去原下载身份的记录。
    if (changed != 1) throw StateError('下载清单记录已不存在');
  }

  /// 名称/网址按字面搜索并分页，首批100条不等于保留上限。
  static Future<List<Map<String, Object?>>> list({
    String query = '',
    int offset = 0,
  }) async {
    final db = await BrowserDatabase.instance();
    return db.query(
      'download_history',
      where: query.trim().isEmpty
          ? null
          : 'instr(lower(name || char(10) || url), lower(?)) > 0',
      whereArgs: query.trim().isEmpty ? null : [query.trim()],
      orderBy: 'started_at DESC, id DESC',
      limit: 100,
      offset: offset,
    );
  }

  /// 删除的只是清单行，应用不会凭旧记录删除用户已经另存的文件。
  static Future<void> remove(int id) async {
    final db = await BrowserDatabase.instance();
    final changed = await db.delete(
      'download_history',
      where: 'id = ?',
      whereArgs: [id],
    );
    // 只有精确删除一条才算完成，过期身份需刷新不能假报成功。
    if (changed != 1) throw StateError('下载记录已不存在，请刷新');
  }
}
