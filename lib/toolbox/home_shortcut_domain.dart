// ─────────────────────────────────────────────────────────────
// 职责：首页可自选快捷动作的纯描述、身份校验与默认动作集合。
// 对外入口：HomeShortcut、homeShortcuts、normalizeHomeShortcuts。
// 取舍：只保存动作身份，不保存任何业务数据或页面对象；动作目标由首页分发，
//       用户不选时不显示快捷区，不隐式替用户决定常用操作。
// ─────────────────────────────────────────────────────────────

/// 一个可直接进入操作的快捷动作。
class HomeShortcut {
  /// 身份、文案与图标都由本文件固定，设置页与首页共用。
  const HomeShortcut({
    required this.id,
    required this.label,
    required this.iconCodePoint,
    required this.toolId,
    required this.description,
  });

  /// 存档身份，不与工具 ID 或路由名复用。
  final String id;

  /// 首页与设置页显示的短文案。
  final String label;

  /// Material 图标码点，避免本纯值层依赖 Flutter。
  final int iconCodePoint;

  /// 目标工具 ID，首页据此选已注册页面。
  final String toolId;

  /// 设置页说明，讲清点击后直接到哪里。
  final String description;
}

/// 可自选动作目录：三类明确操作 + 三档常用倒计时。
const List<HomeShortcut> homeShortcuts = <HomeShortcut>[
  HomeShortcut(
    id: 'ebook.resume',
    label: '继续阅读',
    iconCodePoint: 0xe865,
    toolId: 'ebook',
    description: '重新查找最近阅读的有效书籍并续读',
  ),
  HomeShortcut(
    id: 'note.new',
    label: '新建笔记',
    iconCodePoint: 0xe3b9,
    toolId: 'notes',
    description: '直接进入空白笔记编辑器，保存方式不变',
  ),
  HomeShortcut(
    id: 'ledger.expense',
    label: '记一笔支出',
    iconCodePoint: 0xe8b0,
    toolId: 'ledger',
    description: '直接进入支出表单，金额仍需手动填写',
  ),
  HomeShortcut(
    id: 'timer.5',
    label: '5 分钟倒计时',
    iconCodePoint: 0xe425,
    toolId: 'timer',
    description: '打开倒计时页并填入 5 分钟，由用户点开始',
  ),
  HomeShortcut(
    id: 'timer.10',
    label: '10 分钟倒计时',
    iconCodePoint: 0xe425,
    toolId: 'timer',
    description: '打开倒计时页并填入 10 分钟，由用户点开始',
  ),
  HomeShortcut(
    id: 'timer.25',
    label: '25 分钟倒计时',
    iconCodePoint: 0xe425,
    toolId: 'timer',
    description: '打开倒计时页并填入 25 分钟，由用户点开始',
  ),
];

/// 首页快捷区最多显示三项，避免占满首屏工具入口。
const int maxHomeShortcuts = 3;

/// 动态快捷项只保存稳定业务身份，不保存正文、金额或运行进度。
HomeShortcut? homeShortcutForId(String id) {
  final fixed = homeShortcuts.where((item) => item.id == id).firstOrNull;
  // 固定动作直接复用目录，不重新解释为动态业务ID。
  if (fixed != null) return fixed;
  final match = RegExp(r'^(goal.record|table.open|cycle.use)\.([1-9][0-9]*)$')
      .firstMatch(id);
  // 无法识别或超出本地整数范围的身份不进入可执行入口。
  if (match == null || int.tryParse(match.group(2)!) == null) return null;
  final key = match.group(2)!;
  return switch (match.group(1)) {
    // 目标记录仍弹出明确数值表单，点击快捷动作不会自动记一笔。
    'goal.record' => HomeShortcut(
      id: id,
      label: '数值目标 #$key',
      iconCodePoint: 0xe145,
      toolId: 'checkin',
      description: '直接填写此数值目标的新记录，提交后才计入',
    ),
    // 指定表格仍读取最新存档，草稿恢复及手动保存规则与原入口相同。
    'table.open' => HomeShortcut(
      id: id,
      label: '表格 #$key',
      iconCodePoint: 0xe8f9,
      toolId: 'table',
      description: '直接打开指定表格，编辑仍需手动保存',
    ),
    // 循环计划只预填确认，不因点击快捷入口立即启动后台计时。
    _ => HomeShortcut(
      id: id,
      label: '循环计划 #$key',
      iconCodePoint: 0xe425,
      toolId: 'timer',
      description: '填入此循环计划，明确点开始才运行',
    ),
  };
}

/// 归一化存档 ID：丢弃无法识别的动作、去重并限制数量。
List<String> normalizeHomeShortcuts(Iterable<String> ids) {
  final Set<String> seen = <String>{};
  final List<String> result = <String>[];
  // 按用户保存顺序取有效动作，不在目录里的旧 ID 直接忽略。
  for (final String id in ids) {
    // 动态目标保留稳定身份，失效时由所属模块打开时明确提示，不自动改成其他记录。
    if (homeShortcutForId(id) != null &&
        seen.add(id) &&
        result.length < maxHomeShortcuts) {
      result.add(id);
    }
  }
  return List<String>.unmodifiable(result);
}
