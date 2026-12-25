// ─────────────────────────────────────────────────────────────
// 文件：lib/features/music/music_repository.dart
// 职责：音乐媒体库的本地持久化与导入流程：复制音频到私有目录、调用原生检索标签与封面、
//       保存用户导入的歌词、写入 music.db，以及删除歌曲时清理私有文件。
// 对外入口：MusicRepository.loadTracks / importFile / saveLyrics / deleteTrack /
//           loadOverlayStyle / saveOverlayStyle / loadPlayMode / savePlayMode /
//           loadLyricsLines / saveLyricsLines / loadQqCookie / saveQqCookie / clearQqCookie /
//           loadQqDownloadMap / saveQqDownloadMap、
//           loadStatusBarConfig / saveStatusBarConfig / loadDesktopConfig / saveDesktopConfig。
// 取舍：导入后只引用应用自己的副本，卸载前一直保留，不依赖系统选择器的临时 URI；
//       标签读取失败不阻断导入，用文件名兜底，避免一首坏标签让整批文件都失败。
// ─────────────────────────────────────────────────────────────

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';

import 'music_database.dart';
import 'music_domain.dart';
import 'music_platform.dart';

/// 音乐媒体库仓库；所有方法都是静态入口，不持有界面状态。
class MusicRepository {
  /// 私有构造，避免创建无意义的仓库实例。
  MusicRepository._();

  /// 私有音频目录名；和封面缓存、数据库文件分开，删除歌曲时只动这里。
  static const String _musicFolder = 'music';

  /// 读取全部歌曲；按导入时间升序，id 作为同一毫秒内的稳定次序。
  static Future<List<MusicTrack>> loadTracks() async {
    final Database database = await MusicDatabase.instance();
    final List<Map<String, Object?>> rows = await database.query(
      'music_tracks',
      orderBy: 'added_at ASC, id ASC',
    );
    // 逐行转换；单行坏数据由 fromDb 的默认值兜底，不会让整个列表加载失败。
    return rows.map(MusicTrack.fromDb).toList(growable: false);
  }

  /// 导入一个音频文件并返回落库后的歌曲。
  ///
  /// 步骤固定为：校验扩展名 → 复制到私有目录 → 读取标签与封面 →
  /// 写入数据库。数据库写入失败时会删掉刚复制的副本，避免留下孤儿文件。
  static Future<MusicTrack> importFile({
    required String sourcePath,
    required String originalName,
    String? lrc,
  }) async {
    // 系统选择器偶尔会给出已被提供方删除的路径，先确认源文件仍存在。
    final File source = File(sourcePath);
    // 源文件已经消失时立即报错，避免复制阶段给出更晦涩的文件系统异常。
    if (!await source.exists()) throw StateError('源文件不存在或已被移动');
    final String extension = p
        .extension(originalName)
        .replaceFirst('.', '')
        .toLowerCase();
    // 选择器之外再挡一次扩展名，防止旧存档或手工路径把非音频复制进来。
    if (!allowedMusicExtensions.contains(extension)) {
      throw StateError('不支持的音频格式：$extension');
    }
    final Directory directory = await _musicDirectory();
    // 时间戳前缀保证同一首歌重复导入不会覆盖旧副本；清理后的原名便于用户辨认。
    final String fileName =
        '${DateTime.now().microsecondsSinceEpoch}_'
        '${sanitizeMusicFileName(originalName)}';
    final File destination = File(p.join(directory.path, fileName));
    await source.copy(destination.path);
    // 复制成功后读取标签与封面；任一步失败都要在下方兜底清理副本。
    try {
      Map<String, Object?> metadata = const <String, Object?>{};
      // 标签由原生检索器读取；个别容器解析失败时只退回空标签，不拒绝导入。
      try {
        metadata = await MusicPlatform.inspect(destination.path) ??
            const <String, Object?>{};
      } catch (_) {
        // 原生检索器不支持某些容器格式时保留空标签，不因此拒绝导入。
      }
      final ({String title, String artist}) guessed = parseTrackFileName(
        originalName,
      );
      // 优先采用内嵌标签；标签缺失时才使用文件名猜测的歌名与歌手。
      final String title = _text(metadata['title']).isEmpty
          ? guessed.title
          : _text(metadata['title']);
      final String artist = _text(metadata['artist']).isEmpty
          ? guessed.artist
          : _text(metadata['artist']);
      final String cleanLrc = lrc?.trim() ?? '';
      final MusicTrack draft = MusicTrack(
        id: 0,
        path: destination.path,
        title: title,
        artist: artist,
        album: _text(metadata['album']),
        durationMs: _int(metadata['durationMs']),
        // 封面路径为空串时统一存 null，避免数据库出现无意义的空路径。
        coverPath: _text(metadata['coverPath']).isEmpty
            ? null
            : _text(metadata['coverPath']),
        // 本地选择器导入没有附带歌词，在线下载则把同步拉到的 LRC 一并写入库。
        lrc: cleanLrc.isEmpty ? null : cleanLrc,
        addedAt: DateTime.now().millisecondsSinceEpoch,
      );
      final Database database = await MusicDatabase.instance();
      final int id = await database.insert('music_tracks', draft.toDbMap());
      return draft.copyWith(id: id);
    } catch (_) {
      // 数据库或后续步骤失败时删除已复制的音频，避免私有目录越积越多。
      // 清理动作单独包一层异常处理，不能覆盖真正的导入错误。
      try {
        await destination.delete();
      } catch (_) {
        // 删除失败只影响清理，不覆盖真正的导入错误。
      }
      rethrow;
    }
  }

  /// 保存用户为指定歌曲显式导入的歌词正文；找不到记录时返回 false。
  ///
  /// 只更新 music_tracks.lrc 一列，不动音频副本、封面与标题；返回是否真的更新了一行。
  static Future<bool> saveLyrics(int trackId, String lrc) async {
    // 主键为 0 的记录只是尚未落库的草稿，数据库里没有可更新的歌曲。
    if (trackId <= 0) return false;
    final Database database = await MusicDatabase.instance();
    // 按主键精准更新，避免按路径误改到重复导入的同一首歌。
    final int updated = await database.update(
      'music_tracks',
      <String, Object?>{'lrc': lrc},
      where: 'id = ?',
      whereArgs: <Object?>[trackId],
    );
    // 影响行数为 0 表示歌曲已被删除或 id 失效，交给调用方提示而不是假装成功。
    return updated > 0;
  }

  /// 删除一首歌曲：先删数据库记录，再尽力清理音频和封面文件。
  ///
  /// 文件删除失败不抛出：记录已移除，用户不会在列表里再看到它；
  /// 残留文件留给系统或后续清理，不因一个只读文件卡住整个操作。
  static Future<void> deleteTrack(MusicTrack track) async {
    final Database database = await MusicDatabase.instance();
    await database.delete(
      'music_tracks',
      where: 'id = ?',
      whereArgs: <Object?>[track.id],
    );
    await _deleteInsideMusicFolder(track.path);
    await _deleteCover(track.coverPath);
  }

  /// 读取悬浮窗样式；没有保存过时返回迷你播放器。
  static Future<MusicOverlayStyle> loadOverlayStyle() async =>
      MusicOverlayStyle.fromId(await _readPref('overlay_style'));

  /// 保存悬浮窗样式；只写一个短字符串，不触碰歌曲表。
  static Future<void> saveOverlayStyle(MusicOverlayStyle style) =>
      _writePref('overlay_style', style.id);

  /// 读取状态栏歌词参数；无记录或损坏 JSON 时返回默认小字纯字配置。
  static Future<StatusBarLyricConfig> loadStatusBarConfig() async {
    final String? raw = await _readPref('status_bar_config_v1');
    if (raw == null || raw.isEmpty) return const StatusBarLyricConfig();
    try {
      final Object? decoded = jsonDecode(raw);
      return StatusBarLyricConfig.fromJson(
        decoded is Map ? decoded.cast<Object?, Object?>() : null,
      );
    } catch (_) {
      // JSON 解析异常忽略并回落默认值。
      return const StatusBarLyricConfig();
    }
  }

  /// 保存状态栏歌词参数到 music_prefs（不改表结构）。
  static Future<void> saveStatusBarConfig(StatusBarLyricConfig config) =>
      _writePref('status_bar_config_v1', jsonEncode(config.toJson()));

  /// 读取桌面歌词（透明可展开）参数；无记录或损坏 JSON 时返回默认配置。
  static Future<DesktopLyricConfig> loadDesktopConfig() async {
    final String? raw = await _readPref('desktop_lyric_config_v1');
    if (raw == null || raw.isEmpty) return const DesktopLyricConfig();
    try {
      final Object? decoded = jsonDecode(raw);
      return DesktopLyricConfig.fromJson(
        decoded is Map ? decoded.cast<Object?, Object?>() : null,
      );
    } catch (_) {
      return const DesktopLyricConfig();
    }
  }

  /// 保存桌面歌词参数到 music_prefs（不改表结构）。
  static Future<void> saveDesktopConfig(DesktopLyricConfig config) =>
      _writePref('desktop_lyric_config_v1', jsonEncode(config.toJson()));

  /// 读取播放模式；没有保存过时返回列表循环。
  static Future<MusicPlayMode> loadPlayMode() async =>
      MusicPlayMode.fromId(await _readPref('play_mode'));

  /// 保存播放模式；下次进入音乐页或原生服务重建时继续沿用。
  static Future<void> savePlayMode(MusicPlayMode mode) =>
      _writePref('play_mode', mode.id);

  /// 读取歌词显示行数；未保存过或值异常时默认双行。
  static Future<int> loadLyricsLines() async {
    final String? raw = await _readPref('lyrics_lines');
    // 只认已保存的 1 行，其它值（含没保存过）统一回落双行，避免界面按 0 行渲染。
    return raw == '1' ? 1 : 2;
  }

  /// 保存歌词显示行数；只接受 1 或 2，其它值归一为双行。
  static Future<void> saveLyricsLines(int lines) =>
      _writePref('lyrics_lines', lines == 1 ? '1' : '2');

  /// 读取保存的 QQ 音乐 Cookie 快照；没有保存过或为空串时返回 null。
  ///
  /// 复用 music_prefs 表（music.db 保持 v1 不迁移）；用户已确认 Cookie 随备份白名单导出。
  static Future<String?> loadQqCookie() async {
    final String? raw = await _readPref('qq_cookie');
    // 空串视为没有登录快照，统一返回 null。
    if (raw == null || raw.trim().isEmpty) return null;
    return raw;
  }

  /// 把登录后的 QQ Cookie 快照写入 music_prefs，供下次进入音乐页自动恢复。
  static Future<void> saveQqCookie(String cookie) =>
      _writePref('qq_cookie', cookie.trim());

  /// 退出 QQ 登录：只删除 music_prefs 里的快照键，不动全局 WebView Cookie。
  static Future<void> clearQqCookie() async {
    final Database database = await MusicDatabase.instance();
    await database.delete(
      'music_prefs',
      where: 'key = ?',
      whereArgs: <Object?>['qq_cookie'],
    );
  }

  /// 读取已下载在线歌曲的 songmid → 本地文件路径映射；用于在线页标记「已下载」并在删本地歌后自动失效。
  static Future<Map<String, String>> loadQqDownloadMap() async {
    final String? raw = await _readPref('qq_downloaded_paths');
    if (raw == null || raw.trim().isEmpty) return <String, String>{};
    // JSON 损坏时返回空映射，不影响媒体库正常使用。
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return <String, String>{};
      final Map<String, String> result = <String, String>{};
      // 只保留值是字符串的合法键值对。
      decoded.forEach((String key, Object? value) {
        if (key.isNotEmpty && value is String && value.isNotEmpty) {
          result[key] = value;
        }
      });
      return result;
    } catch (_) {
      return <String, String>{};
    }
  }

  /// 保存已下载在线歌曲映射到 music_prefs；不升级 music.db 表结构。
  static Future<void> saveQqDownloadMap(Map<String, String> map) =>
      _writePref('qq_downloaded_paths', jsonEncode(map));

  /// 应用私有音乐目录；不存在时递归创建。
  static Future<Directory> _musicDirectory() async {
    final Directory documents = await getApplicationDocumentsDirectory();
    final Directory directory = Directory(p.join(documents.path, _musicFolder));
    await directory.create(recursive: true);
    return directory;
  }

  /// 只删除私有音乐目录内的文件；数据库里的异常路径不能删到用户其它文件。
  static Future<void> _deleteInsideMusicFolder(String path) async {
    // 空路径没有可删除内容。
    if (path.trim().isEmpty) return;
    // 文件系统清理失败只影响残留文件，不能把已完成删除的数据库记录又报错。
    try {
      final Directory directory = await _musicDirectory();
      final String normalized = p.normalize(path);
      // 只允许删除目录内的文件，目录本身或目录外路径都跳过。
      if (!p.isWithin(directory.path, normalized)) return;
      final File file = File(normalized);
      // 文件可能已被用户或系统清理，存在才删。
      if (await file.exists()) await file.delete();
    } catch (_) {
      // 文件清理失败不影响数据库记录已经删除的事实。
    }
  }

  /// 删除原生写入的封面缓存；只认 music_covers 目录，避免误删其它缓存。
  static Future<void> _deleteCover(String? coverPath) async {
    // 没有封面路径时无需清理。
    if (coverPath == null || coverPath.trim().isEmpty) return;
    // 封面缓存清理同样吞掉异常，默认删除歌曲成功优先于清理残留。
    try {
      final String normalized = p.normalize(coverPath);
      // 封面路径必须包含独立目录名，防止旧存档指向别的图片。
      if (!normalized.contains(
        '${p.separator}music_covers${p.separator}',
      )) {
        return;
      }
      final File file = File(normalized);
      // 系统可能已经清掉缓存文件，存在才删。
      if (await file.exists()) await file.delete();
    } catch (_) {
      // 封面清理失败不影响歌曲删除。
    }
  }

  /// 读取一个偏好值；不存在时返回 null。
  static Future<String?> _readPref(String key) async {
    final Database database = await MusicDatabase.instance();
    final List<Map<String, Object?>> rows = await database.query(
      'music_prefs',
      columns: <String>['value'],
      where: 'key = ?',
      whereArgs: <Object?>[key],
      limit: 1,
    );
    // 没有记录表示用户还没设置过，由调用方使用默认值。
    if (rows.isEmpty) return null;
    return rows.first['value'] as String?;
  }

  /// 写入或覆盖一个偏好值；用 replace 避免同一 key 出现多行。
  static Future<void> _writePref(String key, String value) async {
    final Database database = await MusicDatabase.instance();
    await database.insert(
      'music_prefs',
      <String, Object?>{'key': key, 'value': value},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  /// 把原生返回值转成去空白字符串；非字符串或 null 一律当空串。
  static String _text(Object? value) =>
      value is String ? value.trim() : '';

  /// 把原生返回值转成整数；非数字或 null 一律当 0。
  static int _int(Object? value) =>
      value is num ? value.toInt() : 0;
}
