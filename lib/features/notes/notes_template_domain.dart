// 职责：本地笔记模板列表的纯值与名称校验；不读取文件、数据库或系统时间。
// 对外入口：NotesTemplate、notesTemplateName；正文与图片快照由串行仓库管理。

/// 模板列表只加载摘要，避免打开列表就把全部图片读进内存。
class NotesTemplate {
  /// 接收已持久化身份；同名模板可以并存，不按名字覆盖旧模板。
  const NotesTemplate({required this.id, required this.name});

  /// 模板独立身份，不等于任何笔记 ID。
  final int id;

  /// 用户命名的常用格式，显示时允许自动折行。
  final String name;
}

/// 拒绝空名和过长名称，统一新存与重命名的规则而不静默截断。
String notesTemplateName(String input) {
  final String name = input.trim();
  // 空白或过长名字难以辨识；让用户明确修正而不是替他生成另一个名字。
  if (name.isEmpty || name.runes.length > 80) {
    throw const FormatException('模板名称需为 1～80 个字符');
  }
  return name;
}
