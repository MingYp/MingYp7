// ─────────────────────────────────────────────────────────────
// 文件：lib/features/notes/notes_domain.dart
// 职责：笔记及私有图片、分类和回收站的纯值模型，以及文本提取、筛选与排序。
// 对外入口：Note、NoteFolder、NoteTag、NotesSnapshot、NoteSortOrder、filterNotes()及既有文本函数。
// 取舍：模型的正文与时间都由仓库传入，不碰 DB/UI/文件/时钟；不可变集合隔离
//       页面快照。回收站只是状态，不在纯层触发清理；标题/摘要保留旧长度上限，
//       截断退到完整 Unicode 字符边界，避免生成孤立代理字符；标签规则保持兼容。
// ─────────────────────────────────────────────────────────────

import 'notes_images_domain.dart';

// #region 不可变值模型
/// 一篇笔记的完整值快照；文件读取失败必须以 contentError 区分，不能拿空串覆盖。
class Note {
  /// 所有副作用在仓库发生；构造只冻结标签，旧调用不传新增字段仍保持兼容。
  Note({
    required this.id,
    required this.fileName,
    required this.title,
    required this.content,
    required this.pinned,
    required this.createdAt,
    required this.updatedAt,
    required Set<String> tags,
    this.contentError,
    this.folderId,
    this.deletedAt,
    Iterable<NoteImage> images = const <NoteImage>[],
  }) : tags = Set<String>.unmodifiable(tags),
       images = List<NoteImage>.unmodifiable(images);

  /// 稳定的本地主键，编辑和批量管理均不能用标题代替身份。
  final int id;

  /// 应用私有 notes 目录内的相对路径，仅持久化层解释路径。
  final String fileName;

  /// 正文首行派生的标题；读取失败时使用元数据标题提示。
  final String title;

  /// Markdown 原文，contentError 非空时并非可编辑的空正文。
  final String content;

  /// 用户置顶选择，移入回收站和恢复不擅自重置。
  final bool pinned;

  /// 创建时间由调用边界提供，更新和恢复不改写。
  final DateTime createdAt;

  /// 最近成功编辑的时间，不以切换分类或标签伪造正文更新。
  final DateTime updatedAt;

  /// 不可变标签集合，大小写含义保持原有规则。
  final Set<String> tags;

  /// 正文读取错误；null 才表示本次读取成功。
  final String? contentError;

  /// 单层文件夹身份；null 表示未分类，而不是虚构文件夹 ID。
  final int? folderId;

  /// 移入回收站的时间；null 表示活跃笔记，不含自动到期语义。
  final DateTime? deletedAt;

  /// 此笔记已保存的私有图片，包含正文已不引用的附件；仅永久删除时清理。
  final List<NoteImage> images;

  /// 回收站状态由快照字段派生，不读取系统时钟。
  bool get isDeleted => deletedAt != null;
}

/// 单层文件夹值，删除文件夹只迁移笔记归属，不表达正文删除。
class NoteFolder {
  /// 文件夹身份与时间均来自仓库，本构造不创建目录或取时间。
  const NoteFolder({
    required this.id,
    required this.name,
    required this.createdAt,
  });

  /// 稳定文件夹主键，与未分类的 null 明确区分。
  final int id;

  /// 用户输入的完整名称，只在界面展示时裁剪。
  final String name;

  /// 原始创建时间，重命名不重置。
  final DateTime createdAt;
}

/// 标签档案与两类引用数，管理页可以明确提示对回收站的影响。
class NoteTag {
  /// 引用数由同一快照提供，模型不发起额外查询。
  const NoteTag({
    required this.id,
    required this.name,
    required this.activeCount,
    required this.deletedCount,
  });

  /// 稳定标签身份，重命名不另建档案；合并由仓库显式处理。
  final int id;

  /// 保留原大小写的标签名。
  final String name;

  /// 活跃笔记的引用数，不将回收站混入普通列表统计。
  final int activeCount;

  /// 回收站笔记的引用数，用于删除或合并前说明影响。
  final int deletedCount;
}

/// 完整且不可变的资料快照，避免列表和管理页依赖不同时间的档案。
class NotesSnapshot {
  /// 冻结所有集合；正文错误仍保留对应笔记，而不是丢弃记录。
  NotesSnapshot({
    required Iterable<Note> notes,
    required Iterable<NoteFolder> folders,
    required Iterable<NoteTag> tags,
  }) : notes = List<Note>.unmodifiable(notes),
       folders = List<NoteFolder>.unmodifiable(folders),
       tags = List<NoteTag>.unmodifiable(tags);

  /// 全部笔记，包含回收站，以便在同一快照计算管理引用数。
  final List<Note> notes;

  /// 全部单层文件夹，不为未分类生成伪记录。
  final List<NoteFolder> folders;

  /// 全部标签档案，未引用标签也保留供管理。
  final List<NoteTag> tags;

  /// 正常列表的候选集；筛选不修改完整快照。
  List<Note> get activeNotes =>
      List<Note>.unmodifiable(notes.where((note) => !note.isDeleted));

  /// 手动回收站的候选集，读此属性绝不会自动清理。
  List<Note> get deletedNotes =>
      List<Note>.unmodifiable(notes.where((note) => note.isDeleted));
}

/// 普通列表的分页摘要快照；正文只在编辑、搜索或导出时按需读取。
class NotesListSnapshot {
  /// 分类与活跃笔记均由仓库在同一读事务内冻结。
  NotesListSnapshot({
    required Iterable<Note> activeNotes,
    required Iterable<NoteFolder> folders,
    required Iterable<NoteTag> tags,
    required this.deletedCount,
    this.totalCount = 0,
    this.nextOffset = 0,
    this.hasMore = false,
  }) : activeNotes = List<Note>.unmodifiable(activeNotes),
       folders = List<NoteFolder>.unmodifiable(folders),
       tags = List<NoteTag>.unmodifiable(tags);

  /// 此入口的 content 仅用于卡片摘要，导出必须用真实身份重读全文。
  final List<Note> activeNotes;

  /// 全部活跃笔记总数，不把已加载数误作搜索结果总数。
  final int totalCount;

  /// 已扫描的元数据偏移；正文搜索无命中也会推进，避免反复扫描同一页。
  final int nextOffset;

  /// 当前条件下仍有元数据未扫描，不承诺下一页必然有关键词匹配。
  final bool hasMore;

  /// 保留原分类选择与排序。
  final List<NoteFolder> folders;

  /// 标签统计仍区分活跃引用与回收站引用。
  final List<NoteTag> tags;

  /// 来自同一次读取的回收站数量；查看回收站时另读笔记本体。
  final int deletedCount;
}
// #endregion

// #region 常量
/// 标题长度上限沿用 UTF-16 计量；超长时在完整字符边界加省略号，不拆坏 emoji。
const int kNoteTitleLimit = 30;

/// 摘要沿用原 UTF-16 长度上限，同样不在代理对中间截断。
const int kNoteExcerptLimit = 80;
// #endregion

// #region 文本工具
/// 去掉行首的 Markdown 标记（标题#/列表-/引用>），让纯文本更干净。
/// 只处理三种最常见标记：完整解析属于渲染层（flutter_markdown）的职责。
String _stripMarkers(String line) {
  return line
      .replaceFirst(RegExp(r'^#{1,6}\s*'), '')
      .replaceFirst(RegExp(r'^[-*]\s+'), '')
      .replaceFirst(RegExp(r'^>\s*'), '');
}

/// 沿用 UTF-16 长度上限，但截断必须保留完整代理对，避免合法 emoji 让整行渲染异常。
String _truncate(String s, int limit) {
  if (s.length <= limit) return s;
  int end = limit;
  // 上限恰好落在高、低代理字符之间时，退到 emoji 之前；正文和原数字上限均不改变。
  if (end > 0) {
    final int left = s.codeUnitAt(end - 1);
    final int right = s.codeUnitAt(end);
    if (left >= 0xd800 &&
        left <= 0xdbff &&
        right >= 0xdc00 &&
        right <= 0xdfff) {
      end--;
    }
  }
  return '${s.substring(0, end)}…';
}
// #endregion

// #region 摘要提取
/// 从 Markdown 原文提取标题：取第一个非空行，去标记后截到 30 字。
/// 不要求用户写 # 标题——第一行是普通文字就摘普通文字；
/// 空笔记返回「(空笔记)」占位：列表里空标题会变成不可辨识的视觉黑洞。
String extractTitle(String content) {
  for (final String line in content.split('\n')) {
    final String t = line.trim();
    if (t.isEmpty) continue;
    final String cleaned = _stripMarkers(t);
    if (cleaned.isNotEmpty) return _truncate(cleaned, kNoteTitleLimit);
  }
  return '(空笔记)';
}

/// 从 Markdown 原文提取摘要：跳过标题行（# 开头），取其后第一个非空行，
/// 截到 80 字；只有标题没有正文时返回空串。
String extractExcerpt(String content) {
  for (final String line in content.split('\n')) {
    final String t = line.trim();
    if (t.isEmpty) continue;
    if (t.startsWith('#')) continue; // 标题行不进摘要
    final String cleaned = _stripMarkers(t);
    if (cleaned.isNotEmpty) return _truncate(cleaned, kNoteExcerptLimit);
  }
  return '';
}
// #endregion

// #region 过滤与排序
/// 标签规范化沿用旧输入含义：只去外围空白、空名和重复，不合并大小写。
Set<String> normalizeNoteTags(Iterable<String> names) =>
    names.map((name) => name.trim()).where((name) => name.isNotEmpty).toSet();

/// 主列表在置顶组内使用的时间口径，切换只改变展示顺序。
enum NoteSortOrder {
  /// 默认沿用先显示最近修改的笔记。
  updated,

  /// 用原创建时间查找新建笔记，不受后来编辑影响。
  created;

  /// 主列表菜单使用统一中文名称。
  String get label => switch (this) {
    updated => '最近修改',
    created => '新建时间',
  };

  /// 排序和卡片显示共用同一个已有时间戳，不从当前时间推导。
  DateTime timeOf(Note note) => switch (this) {
    updated => note.updatedAt,
    created => note.createdAt,
  };
}

/// 在同一不可变快照上叠加正文搜索、标签、文件夹和回收站状态，排序不依赖时钟。
/// 回收站忽略主列表的 [sortOrder]，以便始终按删除时间浏览。
List<Note> filterNotes(
  Iterable<Note> notes, {
  String keyword = '',
  String? tag,
  int? folderId,
  bool unfiledOnly = false,
  bool deletedOnly = false,
  NoteSortOrder sortOrder = NoteSortOrder.updated,
}) {
  final String query = keyword.trim().toLowerCase();
  final List<Note> result = notes.where((note) {
    if (note.isDeleted != deletedOnly) return false;
    if (unfiledOnly && note.folderId != null) return false;
    if (folderId != null && note.folderId != folderId) return false;
    if (tag != null && tag.isNotEmpty && !note.tags.contains(tag)) return false;
    return query.isEmpty ||
        note.title.toLowerCase().contains(query) ||
        note.content.toLowerCase().contains(query);
  }).toList();
  result.sort((a, b) {
    // 回收站保持删除时间倒序；主列表两种时间都服从置顶优先，同时间仍按 ID 降序。
    final int order = deletedOnly
        ? b.deletedAt!.compareTo(a.deletedAt!)
        : _comparePinnedNotes(
            aPinned: a.pinned,
            bPinned: b.pinned,
            aTime: sortOrder.timeOf(a),
            bTime: sortOrder.timeOf(b),
          );
    return order != 0 ? order : b.id.compareTo(a.id);
  });
  return result;
}

/// 按标签名过滤笔记。tag 传 null 或空串 = 不过滤，原样返回。
/// 保留泛型过滤入口，调用方提供标签读取器，不要求继承或反向依赖持久化层。
List<T> filterByTag<T>(
  List<T> notes,
  String? tag, {
  required Set<String> Function(T) tagsOf,
}) {
  if (tag == null || tag.isEmpty) return notes;
  return notes.where((T n) => tagsOf(n).contains(tag)).toList();
}

/// 沿用「置顶优先，再按更新时间倒序」的比较入口，a 在前返回负数。
int compareNotes({
  required bool aPinned,
  required bool bPinned,
  required DateTime aUpdated,
  required DateTime bUpdated,
}) => _comparePinnedNotes(
  aPinned: aPinned,
  bPinned: bPinned,
  aTime: aUpdated,
  bTime: bUpdated,
);

// 时间只决定置顶组内的顺序，避免切换时间口径后置顶笔记掉到普通笔记下方。
int _comparePinnedNotes({
  required bool aPinned,
  required bool bPinned,
  required DateTime aTime,
  required DateTime bTime,
}) {
  if (aPinned != bPinned) return aPinned ? -1 : 1;
  return bTime.compareTo(aTime);
}
// #endregion
