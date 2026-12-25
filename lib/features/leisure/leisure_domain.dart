// ─────────────────────────────────────────────────────────────
// 文件：lib/features/leisure/leisure_domain.dart
// 职责：HTML 小游戏元数据值对象与纯展示规则（标题、体积、最近游玩排序与时间文案、扩展名校验）。
// 对外入口：LeisureHtmlGame、isLeisureHtmlFileName、leisureDisplayTitle、
//           formatLeisureBytes、compareLeisureHtmlEntries、leisurePlayTimeLabel。
// 取舍：纯 Dart 无副作用，不读时钟、文件系统或数据库；文件落盘与端口分配在 store/server 层。
// ─────────────────────────────────────────────────────────────

/// 一款已导入的本地 HTML 小游戏索引；文件本体放在 `app_flutter/leisure/html_games/<dirToken>/`。
final class LeisureHtmlGame {
  /// 构造：只接收已校验的元数据；不访问 IO 或时钟。
  const LeisureHtmlGame({
    required this.id,
    required this.title,
    required this.dirToken,
    required this.entryName,
    required this.serverPort,
    required this.importedAt,
    required this.byteSize,
    required this.playCount,
    this.lastPlayedAt,
  });

  /// SQLite 自增主键。
  final int id;

  /// 列表展示的游戏名（不含 `.html` 后缀）。
  final String title;

  /// 私有目录下的随机子目录名（32 位十六进制），与用户文件名隔离。
  final String dirToken;

  /// 目录内的入口 HTML 文件名（统一为 `index.html`）。
  final String entryName;

  /// 该游戏专属的本机回环固定端口：决定 `http://127.0.0.1:<端口>` 这个 localStorage 来源。
  final int serverPort;

  /// 导入时间（UTC）。
  final DateTime importedAt;

  /// HTML 文件落盘字节数。
  final int byteSize;

  /// 累计打开次数。
  final int playCount;

  /// 最近一次打开时间（UTC）；未打开过为 null。
  final DateTime? lastPlayedAt;

  /// 从 SQLite 行还原不可变值对象。
  factory LeisureHtmlGame.fromMap(Map<String, Object?> row) => LeisureHtmlGame(
    id: row['id'] as int,
    title: row['title'] as String,
    dirToken: row['dir_token'] as String,
    entryName: row['entry_name'] as String,
    serverPort: row['server_port'] as int,
    importedAt: DateTime.fromMillisecondsSinceEpoch(
      row['imported_at'] as int,
      isUtc: true,
    ),
    byteSize: row['byte_size'] as int,
    playCount: row['play_count'] as int,
    lastPlayedAt: row['last_played_at'] is int
        ? DateTime.fromMillisecondsSinceEpoch(
            row['last_played_at']! as int,
            isUtc: true,
          )
        : null,
  );

  /// 复制并覆盖指定字段，返回新不可变对象。
  LeisureHtmlGame copyWith({
    String? title,
    int? serverPort,
    int? playCount,
    DateTime? lastPlayedAt,
  }) => LeisureHtmlGame(
    id: id,
    title: title ?? this.title,
    dirToken: dirToken,
    entryName: entryName,
    serverPort: serverPort ?? this.serverPort,
    importedAt: importedAt,
    byteSize: byteSize,
    playCount: playCount ?? this.playCount,
    lastPlayedAt: lastPlayedAt ?? this.lastPlayedAt,
  );
}

/// 判断文件名是否为允许导入的单文件 HTML 扩展名（`.html` 或 `.htm`）。
bool isLeisureHtmlFileName(String fileName) {
  final String lower = fileName.trim().toLowerCase();
  return lower.endsWith('.html') || lower.endsWith('.htm');
}

/// 从 HTML 文件名去掉 `.html`/`.htm` 后缀作为游戏标题；空结果退回「未命名小游戏」。
String leisureDisplayTitle(String fileName) {
  final String trimmed = fileName.trim();
  final String lower = trimmed.toLowerCase();
  final String stem = lower.endsWith('.html')
      ? trimmed.substring(0, trimmed.length - 5)
      : lower.endsWith('.htm')
      ? trimmed.substring(0, trimmed.length - 4)
      : trimmed;
  final String clean = stem.trim();
  return clean.isEmpty ? '未命名小游戏' : clean;
}

/// 把字节数格式化为 B/KB/MB 短文案，供列表副标题展示占用空间。
String formatLeisureBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
}

/// 生成「最近玩过 x 前 / 点击即玩」的列表说明文字；当前时刻由调用方传入保持纯函数。
String leisurePlayTimeLabel(DateTime? lastPlayed, DateTime now) {
  if (lastPlayed == null) return '点击即玩';
  final Duration diff = now.difference(lastPlayed.toLocal());
  // 系统时钟回拨导致的负差按刚刚玩过处理，不显示负数。
  if (diff.isNegative || diff.inMinutes < 1) return '刚刚玩过';
  if (diff.inHours < 1) return '${diff.inMinutes} 分钟前玩过';
  if (diff.inDays < 1) return '${diff.inHours} 小时前玩过';
  if (diff.inDays < 30) return '${diff.inDays} 天前玩过';
  return '玩过';
}
