// ─────────────────────────────────────────────────────────────
// 职责：电子书分组、批注、图文块、批量结果与后台语音的纯值协议。
// 对外入口：EbookGroup、EbookAnnotation、EbookRichBlock、EbookSpeechVoice/State等。
// 取舍：位置一律用当前canonical章内UTF16偏移，图片为零文字位置引用；不读取
//       时钟、数据库、平台或外部图片，避免图文/语音改变已经保存的文字锚点。
// ─────────────────────────────────────────────────────────────

import 'dart:convert';
import 'dart:typed_data';

// #region 分组与批量结果
/// 一本书只关联一个分组；解散分组不删除任何书籍或阅读记录。
class EbookGroup {
  /// 数据库快照只读，编辑通过仓库显式提交。
  const EbookGroup({
    required this.id,
    required this.name,
    required this.createdAt,
  });

  /// 稳定分组身份。
  final int id;

  /// 用户命名。
  final String name;

  /// 创建时刻，只用于展示。
  final DateTime createdAt;

  /// 从存储行恢复。
  factory EbookGroup.fromMap(Map<String, Object?> row) => EbookGroup(
    id: row['id'] as int,
    name: row['name'] as String,
    createdAt: DateTime.fromMillisecondsSinceEpoch(
      row['created_at'] as int,
      isUtc: true,
    ),
  );
}

/// 批量操作每项的失败原因，不能用整体失败掩盖已完成的项目。
class EbookBatchFailure {
  /// 名称快照足够让用户辨认失败项，不依赖被删除的行。
  const EbookBatchFailure({this.id, required this.label, required this.error});

  /// 操作书籍身份，导入失败尚无身份时为空。
  final int? id;

  /// 用户可读项目名。
  final String label;

  /// 具体错误而非静默跳过。
  final String error;
}

/// 批量操作不是未声明的全局回滚，成功和失败分开交付。
class EbookBatchReport {
  /// 复制集合防止 UI 修改已完成结果。
  EbookBatchReport({
    required List<int> successIds,
    required List<EbookBatchFailure> failures,
  }) : successIds = List<int>.unmodifiable(successIds),
       failures = List<EbookBatchFailure>.unmodifiable(failures);

  /// 已完成书籍身份。
  final List<int> successIds;

  /// 尚未完成的项目。
  final List<EbookBatchFailure> failures;
}
// #endregion

// #region 批注与轻量图文
/// 跨书批注查询只增加当前书名，不复制或另建批注的身份与原文位置。
class EbookAnnotationSearchHit {
  /// 联表结果在仓库一次构造，界面仅持有只读摘要。
  const EbookAnnotationSearchHit({
    required this.bookTitle,
    required this.annotation,
  });
  final String bookTitle;
  final EbookAnnotation annotation;
}

/// 高亮颜色只作为阅读器背景，不改变字宽或原文。
enum EbookHighlightColor {
  /// 黄色标记。
  yellow,

  /// 绿色标记。
  green,

  /// 蓝色标记。
  blue,

  /// 粉色标记。
  pink;

  /// 菜单名称。
  String get label => switch (this) {
    yellow => '黄色',
    green => '绿色',
    blue => '蓝色',
    pink => '粉色',
  };

  /// 半透明 ARGB，Flutter 层转换颜色。
  int get argb => switch (this) {
    yellow => 0x66ffd54f,
    green => 0x6681c784,
    blue => 0x6664b5f6,
    pink => 0x66f48fb1,
  };
}

/// 批注保留原文片段和位置，修改备注不改正文或续读锚点。
class EbookAnnotation {
  /// 范围左闭右开，来自用户实际选择而不是搜索相同文字猜测位置。
  const EbookAnnotation({
    required this.id,
    required this.bookId,
    required this.chapterIndex,
    required this.startOffset,
    required this.endOffset,
    required this.color,
    required this.note,
    required this.quote,
    required this.createdAt,
    required this.updatedAt,
  });

  /// 批注身份。
  final int id;

  /// 所属书籍。
  final int bookId;

  /// 当前规范正文章节。
  final int chapterIndex;

  /// 章内起始UTF16偏移。
  final int startOffset;

  /// 不包含的结束偏移。
  final int endOffset;

  /// 用户选择的背景颜色。
  final EbookHighlightColor color;

  /// 备注可空，纯高亮也是有效标记。
  final String note;

  /// 选择时原文快照，不拿它反向定位重复文字。
  final String quote;

  /// 创建时刻。
  final DateTime createdAt;

  /// 最近改备注或颜色的时刻。
  final DateTime updatedAt;

  /// 数据库字段恢复，不读取正文或时钟。
  factory EbookAnnotation.fromMap(Map<String, Object?> row) => EbookAnnotation(
    id: row['id'] as int,
    bookId: row['book_id'] as int,
    chapterIndex: row['chapter_index'] as int,
    startOffset: row['start_offset'] as int,
    endOffset: row['end_offset'] as int,
    color: EbookHighlightColor.values.firstWhere(
      (EbookHighlightColor c) => c.name == row['color'],
      orElse: () => EbookHighlightColor.yellow,
    ),
    note: row['note'] as String,
    quote: row['quote'] as String,
    createdAt: DateTime.fromMillisecondsSinceEpoch(
      row['created_at'] as int,
      isUtc: true,
    ),
    updatedAt: DateTime.fromMillisecondsSinceEpoch(
      row['updated_at'] as int,
      isUtc: true,
    ),
  );
}

/// 图文仅支持基础文字格式和本地图片，复杂CSS不作为原文位置依据。
enum EbookRichBlockKind { text, image }

/// 格式范围使用整章canonical偏移，渲染拆TextSpan时不转换成另一套索引。
class EbookStyleRange {
  /// 只描述粗斜体，不携带可执行CSS或外部资源。
  const EbookStyleRange({
    required this.startOffset,
    required this.endOffset,
    this.bold = false,
    this.italic = false,
  });

  /// 起始位置。
  final int startOffset;

  /// 结束位置。
  final int endOffset;

  /// 基础加粗。
  final bool bold;

  /// 基础斜体。
  final bool italic;
}

/// 当前章节一个连续文字块或一个零宽文字位置的本地图片。
class EbookRichBlock {
  /// 文字必须等于canonical.substring(start,end)，图片start=end不占字符。
  EbookRichBlock({
    required this.kind,
    required this.startOffset,
    required this.endOffset,
    this.text = '',
    List<EbookStyleRange> styles = const <EbookStyleRange>[],
    this.imagePath,
    this.imageAlt = '',
  }) : styles = List<EbookStyleRange>.unmodifiable(styles);

  /// 用类型区分图片与空白文字块。
  final EbookRichBlockKind kind;

  /// canonical章内起点。
  final int startOffset;

  /// canonical章内终点。
  final int endOffset;

  /// 文字片段，图片时为空。
  final String text;

  /// 同一原文范围上的基本格式，不含CSS。
  final List<EbookStyleRange> styles;

  /// 包内规范相对路径，或以 [inlineSvgPathPrefix] 开头的内嵌 SVG 伪路径；绝不能是网络或系统文件地址。
  final String? imagePath;

  /// 图片说明，只显示不加入旧canonical字符数。
  final String imageAlt;

  /// 方便UI判断，避免用路径空值猜测类型。
  bool get isImage => kind == EbookRichBlockKind.image;
}
// #endregion

// #region 内嵌 SVG 伪路径
/// 内嵌 `<svg>` 序列化后的伪图片路径前缀；后面接 UTF-8 字节的 URL-safe Base64。
const String inlineSvgPathPrefix = 'inline-svg:';

/// 把内嵌 SVG 的 UTF-8 字节编码成可存入 [EbookRichBlock.imagePath] 的伪路径。
String encodeInlineSvgPath(List<int> utf8Bytes) =>
    '$inlineSvgPathPrefix${base64Url.encode(utf8Bytes)}';

/// 从内嵌 SVG 伪路径还原原始字节；不是伪路径或 Base64 损坏时返回 null。
Uint8List? decodeInlineSvgPath(String path) {
  // 普通包内路径不属于内嵌 SVG 伪路径，交给原有 EPUB 资源读取流程。
  if (!path.startsWith(inlineSvgPathPrefix)) return null;
  try {
    // 去掉前缀后解码；Base64 损坏或内容非法时统一按不可用处理。
    return base64Url.decode(path.substring(inlineSvgPathPrefix.length));
  } catch (_) {
    // 伪路径损坏只让这一张图回退占位，不应让整章阅读失败。
    return null;
  }
}
// #endregion

// #region 后台离线语音值协议
/// 原生仅返回已安装且不需要网络连接的语音。
class EbookSpeechVoice {
  /// 系统身份不由用户手填URI或文件。
  const EbookSpeechVoice({
    required this.id,
    required this.name,
    required this.locale,
  });

  /// 系统Voice.name稳定标识。
  final String id;

  /// 用户可读声音名称。
  final String name;

  /// BCP47语言标记。
  final String locale;

  /// 从标准平台值恢复。
  factory EbookSpeechVoice.fromMap(Map<Object?, Object?> row) =>
      EbookSpeechVoice(
        id: row['id'] as String,
        name: row['name'] as String,
        locale: row['locale'] as String,
      );
}

/// 后台Dart引擎唯一持有的语音快照，UI不自行推进朗读位置。
class EbookSpeechState {
  /// 未开始时为空会话，不以开启页面自动发声。
  const EbookSpeechState({
    this.bookId,
    this.bookTitle = '',
    this.chapterIndex = 0,
    this.offset = 0,
    this.epoch = 0,
    this.playing = false,
    this.paused = false,
    this.ready = false,
    this.rate = 1,
    this.voiceId,
    this.warning,
    this.error,
    this.sleepRemainingSeconds,
    this.stopAfterChapter,
  });

  /// 当前唯一朗读书籍。
  final int? bookId;

  /// 名称快照用于通知，不显示正文。
  final String bookTitle;

  /// 精确语音所在章。
  final int chapterIndex;

  /// canonical章内UTF16偏移。
  final int offset;

  /// 仓库位置写入代号，旧主界面/旧语音写入不得覆盖它。
  final int epoch;

  /// 正在朗读。
  final bool playing;

  /// 已暂停但通知/会话仍保留。
  final bool paused;

  /// 后台及语音平台是否已准备。
  final bool ready;

  /// 系统语速倍率，允许0.5..2.0。
  final double rate;

  /// 明确选择的离线声音。
  final String? voiceId;

  /// 数据已经保留但平台/焦点可能有错误。
  final String? warning;

  /// 无法开始或继续的原因。
  final String? error;

  /// 后台截止时刻计算的剩余秒数；null 表示没有定时，不由 UI 自行插值。
  final int? sleepRemainingSeconds;

  /// 开启章末停止时固定的章节索引，不随随后跨章或界面位置悄悄改变。
  final int? stopAfterChapter;

  /// 是否还有一项正在播放或暂停的会话。
  bool get hasSession => bookId != null;

  /// 是否本书的当前会话。
  bool isForBook(int id) => bookId == id;

  /// 标准通道输出，原生不解释位置业务。
  Map<String, Object?> toMessage() => <String, Object?>{
    'bookId': bookId,
    'bookTitle': bookTitle,
    'chapterIndex': chapterIndex,
    'offset': offset,
    'epoch': epoch,
    'playing': playing,
    'paused': paused,
    'ready': ready,
    'rate': rate,
    'voiceId': voiceId,
    'warning': warning,
    'error': error,
    'sleepRemainingSeconds': sleepRemainingSeconds,
    'stopAfterChapter': stopAfterChapter,
  };

  /// 还原后台快照，缺失字段明确回到未开始状态。
  factory EbookSpeechState.fromMap(Map<Object?, Object?> row) =>
      EbookSpeechState(
        bookId: (row['bookId'] as num?)?.toInt(),
        bookTitle: row['bookTitle'] as String? ?? '',
        chapterIndex: (row['chapterIndex'] as num?)?.toInt() ?? 0,
        offset: (row['offset'] as num?)?.toInt() ?? 0,
        epoch: (row['epoch'] as num?)?.toInt() ?? 0,
        playing: row['playing'] == true,
        paused: row['paused'] == true,
        ready: row['ready'] == true,
        rate: (row['rate'] as num?)?.toDouble() ?? 1,
        voiceId: row['voiceId'] as String?,
        warning: row['warning'] as String?,
        error: row['error'] as String?,
        sleepRemainingSeconds: (row['sleepRemainingSeconds'] as num?)?.toInt(),
        stopAfterChapter: (row['stopAfterChapter'] as num?)?.toInt(),
      );
}
// #endregion
