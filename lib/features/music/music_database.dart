// ─────────────────────────────────────────────────────────────
// 文件：lib/features/music/music_database.dart
// 职责：音乐模块独立的 music.db 单连接与建表；保存已导入歌曲、歌词和少量界面偏好。
// 对外入口：MusicDatabase.instance()。
// 取舍：不透支其它工具的数据库文件，也不保存正在播放的进度或队列——
//       播放状态由原生前台服务持有，库只记录资料，进程死亡后仍能重新选歌播放。
// ─────────────────────────────────────────────────────────────

import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

/// 音乐模块独立数据库；只允许通过静态 [instance] 取连接。
class MusicDatabase {
  /// 私有构造，避免业务层创建第二个连接持有者。
  MusicDatabase._();

  /// 已打开连接缓存；连接被系统关闭时下次重新打开。
  static Database? _cache;

  /// 首次打开中的 Future，防止并发加载重复建库或触发两次升级。
  static Future<Database>? _opening;

  /// 获取数据库连接；失败时清掉进行中记录，便于用户重试。
  static Future<Database> instance() async {
    final Database? cached = _cache;
    // 缓存连接仍打开时直接复用，避免每次刷新列表都走一次 openDatabase。
    if (cached != null && cached.isOpen) return cached;
    final Future<Database> opening = _opening ??= _open();
    // 等待共享的打开任务；成功后回填缓存，失败则把异常交给调用方重试。
    try {
      final Database database = await opening;
      _cache = database;
      // 只有当前这次初始化仍是最新请求时才清空进行中标记。
      if (identical(_opening, opening)) _opening = null;
      return database;
    } catch (_) {
      // 打开失败时不保留失败 Future，否则后续重试永远得到同一个异常。
      if (identical(_opening, opening)) _opening = null;
      rethrow;
    }
  }

  /// 打开 music.db；当前只有 v1，升级时再按版本追加迁移。
  static Future<Database> _open() async {
    final String directory = await getDatabasesPath();
    return openDatabase(
      p.join(directory, 'music.db'),
      version: 1,
      // 建表只在首次创建时执行：先建歌曲表，再建排序索引与偏好表。
      onCreate: (Database database, int version) async {
        // 歌曲表保存导入副本的路径与元数据；lrc 正文直接入库，删除歌曲时可一并清理。
        await database.execute('''
          CREATE TABLE music_tracks (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            path TEXT NOT NULL,
            title TEXT NOT NULL DEFAULT '',
            artist TEXT NOT NULL DEFAULT '',
            album TEXT NOT NULL DEFAULT '',
            duration_ms INTEGER NOT NULL DEFAULT 0,
            cover_path TEXT,
            lrc TEXT,
            added_at INTEGER NOT NULL
          )
        ''');
        // 列表按导入时间排序，id 作为同一毫秒内的稳定次序。
        await database.execute('''
          CREATE INDEX idx_music_tracks_added
          ON music_tracks (added_at, id)
        ''');
        // 偏好表只存悬浮样式和播放模式这类短字符串，不混入业务表。
        await database.execute('''
          CREATE TABLE music_prefs (
            key TEXT PRIMARY KEY,
            value TEXT NOT NULL
          )
        ''');
      },
    );
  }
}
