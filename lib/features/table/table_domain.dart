// ─────────────────────────────────────────────────────────────
// 文件：lib/features/table/table_domain.dart
// 职责：表格工具的值对象与纯变换：自由表格、课程表、单双周筛选、JSON 存档与 CSV 互转。
// 对外入口：TableKind、TableColor、WeekParity、TableAlign、ScheduleCourse、TableCellData、TableDoc、
//           encodeTableCsv、decodeFreeTableCsv。
// 取舍：一张表用一个 JSON 单元格矩阵存，行列增删只改矩阵，不为每种表格再建一套表结构；
//       课程表按「一节 × 星期几」固定列数，单双周与周次区间写在课程上而不是格子上，
//       同一格允许放多门课，符合真实课表里同一时段不同周次不同课的情况。
// ─────────────────────────────────────────────────────────────

import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

// #region 类型与配色
/// 表格类型：自由表格或课程表；决定编辑页和服务端列数口径。
enum TableKind {
  /// 任意行列，单元格只存文字与底色。
  free,

  /// 固定七列（周一到周日），行是节次，单元格存课程。
  schedule,
}

/// 类型的中文名称。
extension TableKindLabel on TableKind {
  /// 页面显示用名称。
  String get label => switch (this) {
    // 自由表格类型保留原名称，公式仅扩展单元格能力不改变文档分类。
    TableKind.free => '自由表格',
    // 课程表继续单独命名，避免被当作自由公式表格处理。
    TableKind.schedule => '课程表',
  };
}

/// 单元格底色：固定几种，保证深色浅色下都能看清，也避免用户自己调出刺眼的颜色。
enum TableColor { none, amber, indigo, green, rose, cyan, violet }

/// 配色名称，供编辑对话框选择。
extension TableColorLabel on TableColor {
  /// 中文名称。
  String get label => switch (this) {
    // 无底色明确展示为空样式，不从主题颜色推断用户选色。
    TableColor.none => '无',
    // 琥珀使用稳定颜色名，保存枚举与主题显示解耦。
    TableColor.amber => '琥珀',
    // 靛紫保留原颜色身份，改主题不会把历史样式改成另一个颜色。
    TableColor.indigo => '靛紫',
    // 绿色名称与固定枚举一致，便于编辑器和导出共同识别。
    TableColor.green => '绿',
    // 玫红保留原展示含义，不按当前系统强调色重新命名。
    TableColor.rose => '玫红',
    // 青色按稳定枚举展示，跨会话恢复仍能识别原选择。
    TableColor.cyan => '青',
    // 紫罗兰沿用历史色名，避免草稿恢复时显示陌生代号。
    TableColor.violet => '紫罗兰',
  };
}

/// 单双周：每周、仅单周、仅双周。
enum WeekParity { all, odd, even }

/// 单双周名称。
extension WeekParityLabel on WeekParity {
  /// 中文名称。
  String get label => switch (this) {
    // 每周课不依赖周奇偶，保持原课程排布语义。
    WeekParity.all => '每周',
    // 单周标记以课程定义保存，不由当前日期猜测。
    WeekParity.odd => '单周',
    // 双周与单周分开显示，切周只影响视图而不改课程内容。
    WeekParity.even => '双周',
  };
}

/// 单元格文字对齐；课程表与自由表格共用同一套值。
enum TableAlign { start, center, end }

/// 对齐名称，编辑对话框里用单字按钮展示。
extension TableAlignLabel on TableAlign {
  /// 中文名称。
  String get label => switch (this) {
    // 起始对齐明确显示为左，和现有绘图导出保持相同方向。
    TableAlign.start => '左',
    // 居中对齐独立命名，恢复草稿后仍对应原文字布局。
    TableAlign.center => '中',
    // 末尾对齐显示为右，避免将文字方向当作另一个样式值。
    TableAlign.end => '右',
  };
}

/// 单元格文字的纵向对齐；与横向分开设，才能做「左下角标注」这类排版。
enum TableVAlign { top, middle, bottom }

/// 纵向对齐名称，编辑对话框里用单字按钮展示。
extension TableVAlignLabel on TableVAlign {
  /// 中文名称。
  String get label => switch (this) {
    TableVAlign.top => '上',
    TableVAlign.middle => '中',
    TableVAlign.bottom => '下',
  };
}
// #endregion

// #region 课程
/// 一门课：名称、地点、起止周与单双周；同一格可以有多门。
class ScheduleCourse {
  const ScheduleCourse({
    required this.name,
    this.location = '',
    required this.startWeek,
    required this.endWeek,
    this.parity = WeekParity.all,
    this.color = TableColor.none,
  });

  /// 课程名，例如「高等数学」。
  final String name;

  /// 上课地点，可为空。
  final String location;

  /// 起始周（含）。
  final int startWeek;

  /// 结束周（含）。
  final int endWeek;

  /// 单双周限制。
  final WeekParity parity;

  /// 单元格底色。
  final TableColor color;

  /// 该课程在第 [week] 周是否要上；区间与单双周同时满足才算。
  bool visibleInWeek(int week) {
    if (week < startWeek || week > endWeek) return false;
    return switch (parity) {
      WeekParity.all => true,
      WeekParity.odd => week.isOdd,
      WeekParity.even => week.isEven,
    };
  }

  /// 「1-16周 单周」这类周次摘要，格子里和 CSV 里都用它。
  String get weekSummary {
    final String parityText = parity == WeekParity.all
        ? ''
        : ' ${parity.label}';
    return '$startWeek-$endWeek周$parityText';
  }

  /// 纯复制只改指定字段。
  ScheduleCourse copyWith({
    String? name,
    String? location,
    int? startWeek,
    int? endWeek,
    WeekParity? parity,
    TableColor? color,
  }) => ScheduleCourse(
    name: name ?? this.name,
    location: location ?? this.location,
    startWeek: startWeek ?? this.startWeek,
    endWeek: endWeek ?? this.endWeek,
    parity: parity ?? this.parity,
    color: color ?? this.color,
  );

  /// 存档用：枚举存 name，读取时按名字还原。
  Map<String, Object?> toJson() => <String, Object?>{
    'name': name,
    'location': location,
    'startWeek': startWeek,
    'endWeek': endWeek,
    'parity': parity.name,
    'color': color.name,
  };

  /// 认不出的单双周或颜色回落到默认值：单个格子写坏不应让整张表打不开。
  factory ScheduleCourse.fromJson(Map<String, Object?> json) {
    final WeekParity parity =
        WeekParity.values
            .where((WeekParity value) => value.name == json['parity'])
            .firstOrNull ??
        WeekParity.all;
    final TableColor color =
        TableColor.values
            .where((TableColor value) => value.name == json['color'])
            .firstOrNull ??
        TableColor.none;
    final int startWeek = json['startWeek'] is int
        ? json['startWeek']! as int
        : 1;
    final int endWeek = json['endWeek'] is int
        ? json['endWeek']! as int
        : startWeek;
    return ScheduleCourse(
      name: json['name'] is String ? json['name']! as String : '',
      location: json['location'] is String ? json['location']! as String : '',
      startWeek: startWeek,
      endWeek: endWeek < startWeek ? startWeek : endWeek,
      parity: parity,
      color: color,
    );
  }
}
// #endregion

// #region 临时调课
/// 某一天针对某门课的临时调整：按原节次与课程名匹配，可取消、换节次或换地点。
class ScheduleOverride {
  /// 构造：originalRow/courseName 定位原课程；newRow/newLocation 为空表示保持原值。
  const ScheduleOverride({
    required this.originalRow,
    required this.courseName,
    this.newRow,
    this.newLocation,
    this.cancelled = false,
    this.note = '',
  });

  /// 原课程所在节次行下标（0 基）。
  final int originalRow;

  /// 原课程名称（用于在同格多门课中匹配）。
  final String courseName;

  /// 临时调整后的节次行下标；空表示保持原节次。
  final int? newRow;

  /// 临时调整后的地点；空表示保持原地点。
  final String? newLocation;

  /// 是否取消当天这次课。
  final bool cancelled;

  /// 调课备注，例如「调至周三第 2 节」。
  final String note;

  /// 存档用：只保存非空字段，字段名简短易懂。
  Map<String, Object?> toJson() => <String, Object?>{
    'originalRow': originalRow,
    'courseName': courseName,
    'newRow': newRow,
    'newLocation': newLocation,
    'cancelled': cancelled,
    'note': note,
  };

  /// 读档：缺字段或类型不对时用安全默认值，不让单个坏覆盖让整张表打不开。
  factory ScheduleOverride.fromJson(Map<String, Object?> json) => ScheduleOverride(
    originalRow: json['originalRow'] is int ? json['originalRow']! as int : 0,
    courseName: json['courseName'] is String ? json['courseName']! as String : '',
    newRow: json['newRow'] is int ? json['newRow']! as int : null,
    newLocation: json['newLocation'] is String ? json['newLocation']! as String : null,
    cancelled: json['cancelled'] == true,
    note: json['note'] is String ? json['note']! as String : '',
  );
}
// #endregion

// #region 单元格与整表
/// 一个单元格：自由表格用文字与底色，课程表用课程列表。
class TableCellData {
  /// 新增公式标记默认关闭，旧文字不会因升级被自动解释成算式。
  const TableCellData({
    this.text = '',
    this.color = TableColor.none,
    this.courses = const <ScheduleCourse>[],
    this.align = TableAlign.start,
    this.vAlign = TableVAlign.top,
    this.fontSize = defaultFontSize,
    this.isFormula = false,
    this.comment = '',
    this.hidden = false,
  });

  /// 自由表格的正文。
  final String text;

  /// 仅自由表格显式开启时按基础公式求值，原始text仍保留供编辑和备份。
  final bool isFormula;

  /// 底色；课程表取第一门课的颜色。
  final TableColor color;

  /// 课程表里的课程；自由表格恒为空。
  final List<ScheduleCourse> courses;

  /// 文字对齐；默认左对齐，符合「先写完再决定居中」的编辑习惯。
  final TableAlign align;

  /// 纵向对齐；默认靠上，多行内容从上往下读更自然。
  final TableVAlign vAlign;

  /// 字号；每格可单独调，标题与正文因此能在一张表里共存。
  final int fontSize;

  /// 单元格批注（备注）；空串表示没有批注。仅自由表格使用。
  final String comment;

  /// 该格是否被隐藏；隐藏的格子在网格中不显示，但内容保留、可恢复。
  final bool hidden;

  /// 默认字号：比原先硬编码的 12 略大一点，小屏上也看得清。
  static const int defaultFontSize = 12;

  /// 字号允许范围；过小看不清，过大格子放不下。
  static const int minFontSize = 9;
  static const int maxFontSize = 32;

  /// 单元格是否没有任何内容。
  bool get isEmpty => text.trim().isEmpty && courses.isEmpty;

  /// 该格在第 [week] 周要显示的课程。
  List<ScheduleCourse> coursesInWeek(int week) => <ScheduleCourse>[
    for (final ScheduleCourse course in courses)
      if (course.visibleInWeek(week)) course,
  ];

  /// 纯复制只改指定字段。
  TableCellData copyWith({
    String? text,
    TableColor? color,
    List<ScheduleCourse>? courses,
    TableAlign? align,
    TableVAlign? vAlign,
    int? fontSize,
    bool? isFormula,
    String? comment,
    bool? hidden,
  }) => TableCellData(
    text: text ?? this.text,
    color: color ?? this.color,
    courses: courses ?? this.courses,
    align: align ?? this.align,
    vAlign: vAlign ?? this.vAlign,
    fontSize: fontSize ?? this.fontSize,
    isFormula: isFormula ?? this.isFormula,
    comment: comment ?? this.comment,
    hidden: hidden ?? this.hidden,
  );

  /// 存档用。
  Map<String, Object?> toJson() => <String, Object?>{
    'text': text,
    'isFormula': isFormula,
    'color': color.name,
    'align': align.name,
    'vAlign': vAlign.name,
    'fontSize': fontSize,
    'comment': comment,
    'hidden': hidden,
    'courses': <Map<String, Object?>>[
      // 课程按当前顺序完整序列化，草稿恢复不丢单周或双周定义。
      for (final ScheduleCourse course in courses) course.toJson(),
    ],
  };

  /// 读档：字段缺失按空单元格处理。
  factory TableCellData.fromJson(Map<String, Object?> json) {
    final TableColor color =
        TableColor.values
            .where((TableColor value) => value.name == json['color'])
            .firstOrNull ??
        TableColor.none;
    // 对齐与字号是后加的字段：旧存档没有时用默认值，已有值越界则夹回合法范围。
    final TableAlign align =
        TableAlign.values
            .where((TableAlign value) => value.name == json['align'])
            .firstOrNull ??
        TableAlign.start;
    final TableVAlign vAlign =
        TableVAlign.values
            .where((TableVAlign value) => value.name == json['vAlign'])
            .firstOrNull ??
        TableVAlign.top;
    final int fontSize = json['fontSize'] is int
        ? (json['fontSize']! as int).clamp(minFontSize, maxFontSize).toInt()
        : defaultFontSize;
    final List<ScheduleCourse> courses = <ScheduleCourse>[];
    final Object? rawCourses = json['courses'];
    // 有课程列表时逐项恢复，旧自由表没有课程仍保持空集合。
    if (rawCourses is List) {
      // 每门课独立解码，保留既有课程数据及其周次口径。
      for (final Object? item in rawCourses) {
        // jsonDecode 给的是 Map<String, dynamic>，先按 Map 判型再转键类型。
        if (item is Map) {
          courses.add(ScheduleCourse.fromJson(item.cast<String, Object?>()));
        }
      }
    }
    return TableCellData(
      text: json['text'] is String ? json['text']! as String : '',
      color: color,
      courses: List<ScheduleCourse>.unmodifiable(courses),
      align: align,
      vAlign: vAlign,
      fontSize: fontSize,
      isFormula: json['isFormula'] == true,
      comment: json['comment'] is String ? json['comment']! as String : '',
      hidden: json['hidden'] == true,
    );
  }
}

/// 一张表里的一个工作表：名称、行列数与自己的单元格矩阵。
class TableSheet {
  /// 构造：名称用于标签显示与切换定位；行列数与矩阵必须自洽。
  const TableSheet({
    required this.name,
    required this.rowCount,
    required this.colCount,
    required this.cells,
  });

  /// 工作表名称，同一张表内唯一。
  final String name;

  /// 行数。
  final int rowCount;

  /// 列数。
  final int colCount;

  /// 该工作表的单元格矩阵。
  final List<List<TableCellData>> cells;

  /// 只改名称与尺寸内容的副本；其余字段保持不变。
  TableSheet copyWith({
    String? name,
    int? rowCount,
    int? colCount,
    List<List<TableCellData>>? cells,
  }) => TableSheet(
    name: name ?? this.name,
    rowCount: rowCount ?? this.rowCount,
    colCount: colCount ?? this.colCount,
    cells: cells ?? this.cells,
  );

  /// 存档用：只保存该工作表自己的内容。
  Map<String, Object?> toJson() => <String, Object?>{
    'name': name,
    'rowCount': rowCount,
    'colCount': colCount,
    'cells': <List<Map<String, Object?>>>[
      for (final List<TableCellData> row in cells) // 逐行序列化该工作表的单元格
        <Map<String, Object?>>[
          for (final TableCellData cell in row) cell.toJson(), // 每个格子独立序列化
        ],
    ],
  };

  /// 读档：缺字段或结构损坏时退回一张最小可用工作表。
  factory TableSheet.fromJson(Map<String, Object?> json) {
    final List<List<TableCellData>> cells = <List<TableCellData>>[];
    final Object? rawCells = json['cells'];
    // 只有列表才可能是矩阵，类型不对时按空矩阵处理。
    if (rawCells is List) {
      for (final Object? row in rawCells) {
        // 非列表行跳过，不影响其它行。
        if (row is! List) continue;
        cells.add(<TableCellData>[
          // 每个格子独立解析，坏格子用空白占位保持矩形。
          for (final Object? cell in row)
            if (cell is Map) // 映射形式的格子才调用 fromJson
              TableCellData.fromJson(cell.cast<String, Object?>())
            else
              const TableCellData(),
        ]);
      }
    }
    // 空矩阵补成 1×1，避免出现没有任何单元格的表。
    if (cells.isEmpty) cells.addAll(TableDoc.emptyCells(1, 1));
    final int cols = cells
        .map((List<TableCellData> row) => row.length)
        .reduce(math.max);
    final List<List<TableCellData>> normalized = <List<TableCellData>>[
      // 补齐每行长度，保证按行列直接索引安全。
      for (final List<TableCellData> row in cells)
        <TableCellData>[
          ...row,
          for (int c = row.length; c < cols; c) const TableCellData(), // 短行末尾补空白格保持矩形
        ],
    ];
    return TableSheet(
      name: json['name'] is String && (json['name']! as String).trim().isNotEmpty
          ? (json['name']! as String).trim()
          : '工作表1',
      rowCount: json['rowCount'] is int ? json['rowCount']! as int : normalized.length,
      colCount: json['colCount'] is int ? json['colCount']! as int : cols,
      cells: normalized,
    );
  }
}

/// 一张表：名称、类型、行列数与单元格矩阵，外加课程表用的周次设置。
class TableDoc {
  /// 构造：矩阵与行列数为必填；筛选、隐藏与合并元数据缺省为空，旧调用保持兼容。
  const TableDoc({
    this.id = 0,
    required this.name,
    required this.kind,
    required this.rowCount,
    required this.colCount,
    required this.cells,
    this.startWeek = 1,
    this.weekCount = 20,
    this.currentWeek = 1,
    this.termStartMs = 0,
    this.updatedAt = 0,
    this.filterColumn = -1,
    this.filterValue = '',
    this.hiddenRows = const <int>{},
    this.hiddenCols = const <int>{},
    this.mergedCells = const <String, List<int>>{},
    this.columnOptions = const <int, List<String>>{},
    this.scheduleOverrides = const <String, List<ScheduleOverride>>{},
    this.sheets = const <TableSheet>[],
    this.activeSheetName = '',
  });

  /// 数据库主键；0 表示还没保存。
  final int id;

  /// 表格名称，首页列表显示。
  final String name;

  /// 表格类型。
  final TableKind kind;

  /// 行数；课程表里是节次数。
  final int rowCount;

  /// 列数；课程表固定 7。
  final int colCount;

  /// 单元格矩阵，尺寸与行列数一致。
  final List<List<TableCellData>> cells;

  /// 课程表第一周是开学第几周（只影响显示，不改变周次编号）。
  final int startWeek;

  /// 课程表总周数，默认 20 周。
  final int weekCount;

  /// 当前查看第几周；课程表按它过滤单双周与周次范围。
  final int currentWeek;

  /// 开学第一周周一的日期（毫秒时间戳）；0 表示还没设置。
  /// 单独记日期而不是只记周次，才能把「第几周」换算成真实日期显示。
  final int termStartMs;

  /// 最后修改时间（毫秒），列表排序用。
  final int updatedAt;

  /// 筛选列（0 基）；-1 表示没有启用筛选。
  final int filterColumn;

  /// 筛选值：只显示该列文本包含此值的行；空串表示不筛选。
  final String filterValue;

  /// 被隐藏的行下标集合；内容保留，可一键取消隐藏。
  final Set<int> hiddenRows;

  /// 被隐藏的列下标集合；内容保留，可一键取消隐藏。
  final Set<int> hiddenCols;

  /// 合并单元格：键为「左上角行,列」，值为合并的矩形 [rowSpan, colSpan]。
  final Map<String, List<int>> mergedCells;

  /// 列下拉选项：键为 0 基列下标，值为该列允许填写的固定文本列表（空列表表示不限）。
  final Map<int, List<String>> columnOptions;

  /// 临时调课覆盖：键为日期 yyyy-MM-dd，值为当天针对具体课程的调整列表。
  final Map<String, List<ScheduleOverride>> scheduleOverrides;

  /// 一张表里的多个工作表；为空表示只有默认一张（由当前 cells 合成）。
  final List<TableSheet> sheets;

  /// 当前正在编辑的工作表名称；空表示默认工作表（由当前 cells 合成）。
  final String activeSheetName;

  /// 实际工作表列表：未设置多表时按当前 cells 合成一张默认表。
  List<TableSheet> get effectiveSheets {
    // 已有多表时直接返回，名称与内容都已持久化。
    if (sheets.isNotEmpty) return sheets;
    return <TableSheet>[
      TableSheet(
        name: '工作表1',
        rowCount: rowCount,
        colCount: colCount,
        cells: cells,
      ),
    ];
  }

  /// 切换到指定工作表：把当前编辑内容存回原工作表，再载入目标工作表的行列与内容。
  ///
  /// 目标不存在时返回原文档，不丢当前编辑内容。
  TableDoc switchSheet(String name) {
    final List<TableSheet> current = effectiveSheets;
    // 找不到同名工作表时保持原样，避免误切丢内容。
    final TableSheet? target = current
        .where((TableSheet sheet) => sheet.name == name)
        .firstOrNull;
    if (target == null) return this;
    // 先把当前编辑内容写回当前工作表，切换后原表内容不丢。
    final List<TableSheet> updated = <TableSheet>[
      for (final TableSheet sheet in current) // 逐表还原切换时的内容写回
        sheet.name == activeSheetName
            ? sheet.copyWith(
                rowCount: rowCount,
                colCount: colCount,
                cells: cells,
              )
            : sheet,
    ];
    return copyWith(
      rowCount: target.rowCount,
      colCount: target.colCount,
      cells: target.cells,
      sheets: updated,
      activeSheetName: target.name,
    );
  }

  /// 更新某个工作表的名称（重命名）；找不到或名称冲突时保持原样。
  TableDoc renameSheet(String oldName, String newName) {
    final String clean = newName.trim();
    // 名称为空或过长时不重命名，也不改任何工作表内容。
    if (clean.isEmpty || clean.length > 30) return this;
    final List<TableSheet> current = effectiveSheets;
    // 名称冲突时拒绝重命名，避免两张表同名导致切换错乱。
    if (current.any(
      (TableSheet sheet) => sheet.name == clean && sheet.name != oldName,
    )) {
      return this;
    }
    return copyWith(
      sheets: <TableSheet>[
        for (final TableSheet sheet in current) // 逐表应用重命名
          sheet.name == oldName ? sheet.copyWith(name: clean) : sheet,
      ],
      activeSheetName: activeSheetName == oldName ? clean : activeSheetName,
    );
  }

  /// 新增一张空工作表并切换过去；同名已存在时只切换不重复创建。
  TableDoc addSheet(String name) {
    final String clean = name.trim();
    // 名称为空或过长时不新建，直接返回原文档。
    if (clean.isEmpty || clean.length > 30) return this;
    final List<TableSheet> current = effectiveSheets;
    // 同名工作表已存在时切换过去，不重复创建。
    if (current.any((TableSheet sheet) => sheet.name == clean)) {
      return switchSheet(clean);
    }
    return copyWith(
      sheets: <TableSheet>[
        ...current,
        TableSheet(
          name: clean,
          rowCount: 5,
          colCount: 4,
          cells: TableDoc.emptyCells(5, 4),
        ),
      ],
      activeSheetName: clean,
      rowCount: 5,
      colCount: 4,
      cells: TableDoc.emptyCells(5, 4),
    );
  }

  /// 删除一张工作表；至少保留一张，且不删除当前正在编辑的那张。
  TableDoc removeSheet(String name) {
    final List<TableSheet> current = effectiveSheets;
    // 只剩一张时不删，避免出现没有工作表的文档。
    if (current.length <= 1) return this;
    // 不允许删掉正在编辑的工作表，避免内容与标签不同步。
    if (name == activeSheetName) return this;
    return copyWith(
      sheets: <TableSheet>[
        for (final TableSheet sheet in current) // 逐表过滤掉被删除的那张
          if (sheet.name != name) sheet, // 只保留未被删除的工作表
      ],
    );
  }

  /// 新建空白自由表格：5 行 4 列够常见场景起步，可再增删。
  factory TableDoc.blankFree(String name) => TableDoc(
    name: name,
    kind: TableKind.free,
    rowCount: 5,
    colCount: 4,
    cells: emptyCells(5, 4),
  );

  /// 新建课程表模板：8 节 × 周一至周日，20 周。
  factory TableDoc.blankSchedule(String name, {int termStartMs = 0}) =>
      TableDoc(
        name: name,
        kind: TableKind.schedule,
        rowCount: 8,
        colCount: 7,
        cells: emptyCells(8, 7),
        termStartMs: termStartMs,
      );

  /// 生成指定尺寸的空矩阵；新行新列都从空格开始。
  static List<List<TableCellData>> emptyCells(int rows, int cols) =>
      List<List<TableCellData>>.generate(
        rows,
        (_) => List<TableCellData>.generate(cols, (_) => const TableCellData()),
        growable: false,
      );

  /// 课程表固定七列，标题用周一至周日。
  static const List<String> weekdayLabels = <String>[
    '周一',
    '周二',
    '周三',
    '周四',
    '周五',
    '周六',
    '周日',
  ];

  /// 纯复制只改指定字段。
  TableDoc copyWith({
    int? id,
    String? name,
    TableKind? kind,
    int? rowCount,
    int? colCount,
    List<List<TableCellData>>? cells,
    int? startWeek,
    int? weekCount,
    int? currentWeek,
    int? termStartMs,
    int? updatedAt,
    int? filterColumn,
    String? filterValue,
    Set<int>? hiddenRows,
    Set<int>? hiddenCols,
    Map<String, List<int>>? mergedCells,
    Map<int, List<String>>? columnOptions,
    Map<String, List<ScheduleOverride>>? scheduleOverrides,
    List<TableSheet>? sheets,
    String? activeSheetName,
  }) => TableDoc(
    id: id ?? this.id,
    name: name ?? this.name,
    kind: kind ?? this.kind,
    rowCount: rowCount ?? this.rowCount,
    colCount: colCount ?? this.colCount,
    cells: cells ?? this.cells,
    startWeek: startWeek ?? this.startWeek,
    weekCount: weekCount ?? this.weekCount,
    currentWeek: currentWeek ?? this.currentWeek,
    termStartMs: termStartMs ?? this.termStartMs,
    updatedAt: updatedAt ?? this.updatedAt,
    filterColumn: filterColumn ?? this.filterColumn,
    filterValue: filterValue ?? this.filterValue,
    hiddenRows: hiddenRows ?? this.hiddenRows,
    hiddenCols: hiddenCols ?? this.hiddenCols,
    mergedCells: mergedCells ?? this.mergedCells,
    columnOptions: columnOptions ?? this.columnOptions,
    scheduleOverrides: scheduleOverrides ?? this.scheduleOverrides,
    sheets: sheets ?? this.sheets,
    activeSheetName: activeSheetName ?? this.activeSheetName,
  );

  /// 开学第一周的周一（只保留日期部分）；未设置时为 null。
  DateTime? get termStartDate {
    if (termStartMs <= 0) return null;
    final DateTime raw = DateTime.fromMillisecondsSinceEpoch(termStartMs);
    return DateTime(raw.year, raw.month, raw.day);
  }

  /// 第 [week] 周的周一日期；未设置开学日期时为 null。
  DateTime? weekStartDate(int week) {
    final DateTime? start = termStartDate;
    if (start == null) return null;
    final DateTime raw = start.add(Duration(days: (week - 1) * 7));
    // 跨夏令时或时区变化后仍归一到当天零点，显示与比较都按日期走。
    return DateTime(raw.year, raw.month, raw.day);
  }

  /// 第 [week] 周的周日日期；未设置开学日期时为 null。
  DateTime? weekEndDate(int week) {
    final DateTime? monday = weekStartDate(week);
    if (monday == null) return null;
    final DateTime raw = monday.add(const Duration(days: 6));
    return DateTime(raw.year, raw.month, raw.day);
  }

  /// 取一格；越界时返回空格而不是抛错，编辑页在增删行列过程中可能短暂越界。
  TableCellData cellAt(int row, int col) {
    if (row < 0 || row >= cells.length) return const TableCellData();
    final List<TableCellData> line = cells[row];
    if (col < 0 || col >= line.length) return const TableCellData();
    return line[col];
  }

  /// 写一格：复制整行再替换，保持原快照不可变。
  TableDoc withCell(int row, int col, TableCellData data) {
    if (row < 0 || row >= cells.length) return this;
    if (col < 0 || col >= cells[row].length) return this;
    final List<List<TableCellData>> next = <List<TableCellData>>[
      for (int r = 0; r < cells.length; r++)
        r == row
            ? <TableCellData>[
                for (int c = 0; c < cells[r].length; c++)
                  c == col ? data : cells[r][c],
              ]
            : cells[r],
    ];
    return copyWith(cells: next);
  }

  /// 增删行列：扩张补空格，收缩直接截断；课程表列数不允许变，由页面拦截。
  TableDoc resized({int? rows, int? cols}) {
    final int nextRows = (rows ?? rowCount).clamp(1, 60).toInt();
    final int nextCols = (cols ?? colCount).clamp(1, 12).toInt();
    final List<List<TableCellData>> next = List<List<TableCellData>>.generate(
      nextRows,
      (int r) => List<TableCellData>.generate(
        nextCols,
        (int c) => cellAt(r, c),
        growable: false,
      ),
      growable: false,
    );
    return copyWith(rowCount: nextRows, colCount: nextCols, cells: next);
  }

  /// 存档用；id 由数据库维护，不写进 JSON。
  Map<String, Object?> toJson() => <String, Object?>{
    'name': name,
    'kind': kind.name,
    'rowCount': rowCount,
    'colCount': colCount,
    'cells': <List<Map<String, Object?>>>[
      // 逐行把单元格序列化为 JSON 对象，保持行列顺序与完整排版。
      for (final List<TableCellData> row in cells)
        <Map<String, Object?>>[
          // 每个格子独立序列化，公式标记、批注与隐藏状态都会随存档保留。
          for (final TableCellData cell in row) cell.toJson(),
        ],
    ],
    'startWeek': startWeek,
    'weekCount': weekCount,
    'currentWeek': currentWeek,
    'termStartMs': termStartMs,
    'updatedAt': updatedAt,
    'filterColumn': filterColumn,
    'filterValue': filterValue,
    'hiddenRows': hiddenRows.toList()..sort(),
    'hiddenCols': hiddenCols.toList()..sort(),
    'mergedCells': <String, Object?>{
      // 每个合并区只保存左上角坐标与行列跨度，旧表没有该字段时按空映射处理。
      for (final MapEntry<String, List<int>> entry in mergedCells.entries)
        entry.key: List<int>.from(entry.value),
    },
    'columnOptions': <String, Object?>{
      // 列下拉选项以列下标文本为键、字符串列表为值，空列表不写进存档。
      for (final MapEntry<int, List<String>> entry in columnOptions.entries)
        // 空选项列表等于没有限制，不写入存档减少噪音。
        if (entry.value.isNotEmpty) '${entry.key}': List<String>.from(entry.value),
    },
    'sheets': <Map<String, Object?>>[
      // 多表时把当前工作表内容写回并逐表存档，保证切回后内容一致。
      for (final TableSheet sheet in effectiveSheets)
        (sheet.name == activeSheetName
                ? sheet.copyWith(
                    rowCount: rowCount,
                    colCount: colCount,
                    cells: cells,
                  )
                : sheet)
            .toJson(),
    ],
    'activeSheet': activeSheetName.isEmpty
        ? (effectiveSheets.isEmpty ? '工作表1' : effectiveSheets.first.name)
        : activeSheetName,
    'scheduleOverrides': <String, Object?>{
      // 临时调课仅在用户设置后才写入存档，按日期键保存覆盖列表。
      for (final MapEntry<String, List<ScheduleOverride>> entry in scheduleOverrides.entries)
        if (entry.value.isNotEmpty) // 空覆盖列表不写入存档
          entry.key: <Map<String, Object?>>[
            for (final ScheduleOverride override in entry.value) override.toJson(), // 逐条覆盖转 JSON
          ],
    },
  };

  /// 读档：行列数以矩阵实际尺寸为准，避免存档里行列数写错导致越界。
  factory TableDoc.fromJson(Map<String, Object?> json, {int id = 0}) {
    final TableKind kind =
        TableKind.values
            .where((TableKind value) => value.name == json['kind'])
            .firstOrNull ??
        TableKind.free;
    final List<List<TableCellData>> cells = <List<TableCellData>>[];
    final Object? rawCells = json['cells'];
    // 只有列表才可能是单元格矩阵，缺失或类型错误时按空矩阵处理并在下面补齐。
    if (rawCells is List) {
      // 逐行读取矩阵，每行都按单元格列表解析。
      for (final Object? row in rawCells) {
        // 非列表的行无法解析，跳过该行保留其他有效内容。
        if (row is! List) continue;
        cells.add(<TableCellData>[
          // 每个格子独立解析，非映射的坏格子用空白格占位保持矩形。
          for (final Object? cell in row)
            // 映射形式的格子才调用 fromJson，其余类型用空白格兜底。
            if (cell is Map)
              TableCellData.fromJson(cell.cast<String, Object?>())
            else
              const TableCellData(),
        ]);
      }
    }
    // 空矩阵没有意义，退回一张最小可用表，保证页面不会因为坏数据崩溃。
    if (cells.isEmpty) {
      cells.addAll(emptyCells(1, 1));
    }
    final int cols = cells
        .map((List<TableCellData> row) => row.length)
        .reduce(math.max);
    // 补齐每行长度，后续始终可以按 rowCount × colCount 直接索引。
    final List<List<TableCellData>> normalized = <List<TableCellData>>[
      // 逐行补齐到最大列数，短行末尾用空白格填充。
      for (final List<TableCellData> row in cells)
        <TableCellData>[
          ...row,
          // 缺少的列补空白格，让所有行长度一致便于按坐标索引。
          for (int c = row.length; c < cols; c++) const TableCellData(),
        ],
    ];
    return TableDoc(
      id: id,
      name: json['name'] is String ? json['name']! as String : '未命名表格',
      kind: kind,
      rowCount: normalized.length,
      colCount: cols,
      cells: normalized,
      startWeek: json['startWeek'] is int ? json['startWeek']! as int : 1,
      weekCount: json['weekCount'] is int ? json['weekCount']! as int : 20,
      currentWeek: json['currentWeek'] is int ? json['currentWeek']! as int : 1,
      termStartMs: json['termStartMs'] is int ? json['termStartMs']! as int : 0,
      updatedAt: json['updatedAt'] is int ? json['updatedAt']! as int : 0,
      filterColumn: json['filterColumn'] is int ? json['filterColumn']! as int : -1,
      filterValue: json['filterValue'] is String ? json['filterValue']! as String : '',
      hiddenRows: _intSet(json['hiddenRows']),
      hiddenCols: _intSet(json['hiddenCols']),
      mergedCells: _mergedMap(json['mergedCells']),
      columnOptions: _columnOptionsMap(json['columnOptions']),
      scheduleOverrides: _scheduleOverridesMap(json['scheduleOverrides']),
      sheets: _sheetsFromJson(json['sheets']),
      activeSheetName: json['activeSheet'] is String
          ? json['activeSheet']! as String
          : '',
    );
  }

  /// 还原工作表列表：只接受列表形式；单张损坏时跳过，不影响其它工作表。
  static List<TableSheet> _sheetsFromJson(Object? raw) {
    final List<TableSheet> sheets = <TableSheet>[];
    // 只有列表才可能是工作表数组。
    if (raw is! List) return sheets;
    for (final Object? item in raw) {
      // 非映射项跳过。
      if (item is! Map) continue;
      try { // 单张工作表解析失败时跳过
        sheets.add(TableSheet.fromJson(item.cast<String, Object?>()));
      } catch (_) {
        // 单张损坏时跳过它，其余工作表照常恢复。
      }
    }
    return List<TableSheet>.unmodifiable(sheets);
  }

  /// 还原临时调课覆盖：只接受映射形式与合法日期键，单个覆盖解析失败时跳过。
  static Map<String, List<ScheduleOverride>> _scheduleOverridesMap(Object? raw) {
    final Map<String, List<ScheduleOverride>> result = <String, List<ScheduleOverride>>{};
    // 只有映射且键为 yyyy-MM-dd 的日期才解析；其他结构视为没有调课覆盖。
    if (raw is Map) {
      raw.forEach((Object? key, Object? value) {
        // 日期键无效或值不是列表时跳过。
        if (key is! String || !RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(key) || value is! List) return;
        final List<ScheduleOverride> list = <ScheduleOverride>[];
        // 每个覆盖对象必须是映射，异常项忽略不影响其他覆盖。
        for (final Object? item in value) {
          if (item is! Map) continue; // 非映射项跳过，不影响其他覆盖
          try { // 单条覆盖解析异常时跳过
            list.add(ScheduleOverride.fromJson(item.cast<String, Object?>()));
          } catch (_) {
            // 单个覆盖损坏时跳过它，保留同日期其他调课记录。
          }
        }
        if (list.isNotEmpty) result[key] = List<ScheduleOverride>.unmodifiable(list); // 有有效覆盖才写入该日期
      });
    }
    return result;
  }

  /// 还原列下拉选项：键必须是列下标文本，值为去空去重后的字符串列表。
  static Map<int, List<String>> _columnOptionsMap(Object? raw) {
    final Map<int, List<String>> result = <int, List<String>>{};
    // 只有映射形式才可能包含列选项定义。
    if (raw is Map) {
      raw.forEach((Object? key, Object? value) {
        // 键必须能解析为非负整数、值必须是列表，否则跳过该列。
        final int? column = key is String ? int.tryParse(key) : null;
        // 列下标无效或值不是列表时跳过该条，不让坏数据阻断整表读取。
        if (column == null || column < 0 || value is! List) return;
        final List<String> options = <String>[];
        // 逐个收集非空字符串选项，去首尾空白并跳过重复项。
        for (final Object? item in value) {
          // 非字符串选项无法作为固定文本，直接跳过。
          if (item is! String) continue;
          final String clean = item.trim();
          // 只保留非空且未重复的选项，保持用户输入顺序。
          if (clean.isNotEmpty && !options.contains(clean)) options.add(clean);
        }
        // 空选项列表等同于没有限制，不写入映射。
        if (options.isNotEmpty) {
          result[column] = List<String>.unmodifiable(options);
        }
      });
    }
    return result;
  }

  /// 把存档里的整数列表还原为集合；非法条目忽略，避免坏数据阻止打开表格。
  static Set<int> _intSet(Object? raw) {
    final Set<int> result = <int>{};
    // 只接收列表形式，其他类型视为没有隐藏行列。
    if (raw is List) {
      // 逐项检查类型，非整数项直接跳过。
      for (final Object? item in raw) {
        // 只收集整数下标，其他类型不猜测转换。
        if (item is int) result.add(item);
      }
    }
    return result;
  }

  /// 把存档里的合并区映射还原为「行,列 → [行跨度, 列跨度]」。
  static Map<String, List<int>> _mergedMap(Object? raw) {
    final Map<String, List<int>> result = <String, List<int>>{};
    // 只有映射形式才可能包含合并区定义。
    if (raw is Map) {
      // 逐项检查值是否为两个正整数的列表，非法项跳过。
      raw.forEach((Object? key, Object? value) {
        // 键必须是字符串、值必须是长度 2 的整数列表且跨度为正。
        if (key is String && value is List && value.length == 2) {
          final Object? rows = value[0];
          final Object? cols = value[1];
          // 行列跨度都为正整数才保留，防止零或负跨度造成布局异常。
          if (rows is int && cols is int && rows >= 1 && cols >= 1) {
            result[key] = <int>[rows, cols];
          }
        }
      });
    }
    return result;
  }
}
// #endregion

// #region CSV
/// 导出 CSV：自由表格按单元格文字原样导出；课程表导成「节次 × 星期」，格内多门课用斜杠分隔。
Uint8List encodeTableCsv(TableDoc doc) {
  final StringBuffer csv = StringBuffer('\uFEFF');
  if (doc.kind == TableKind.free) {
    for (final List<TableCellData> row in doc.cells) {
      _writeCsvRow(csv, <String>[
        for (final TableCellData cell in row) cell.text,
      ]);
    }
  } else {
    _writeCsvRow(csv, <String>['节次', ...TableDoc.weekdayLabels]);
    for (int r = 0; r < doc.rowCount; r++) {
      final List<String> line = <String>['第${r + 1}节'];
      for (int c = 0; c < doc.colCount; c++) {
        line.add(
          doc
              .cellAt(r, c)
              .courses
              .map(
                (ScheduleCourse course) =>
                    '${course.name}(${course.weekSummary})'
                    '${course.location.isEmpty ? '' : '·${course.location}'}',
              )
              .join(' / '),
        );
      }
      _writeCsvRow(csv, line);
    }
  }
  return Uint8List.fromList(utf8.encode(csv.toString()));
}

// 字段统一加引号并转义内部引号，CRLF 保持通用 CSV 行格式。
void _writeCsvRow(StringBuffer csv, List<String> fields) {
  csv.write(
    fields.map((String field) => '"${field.replaceAll('"', '""')}"').join(','),
  );
  csv.write('\r\n');
}

/// 严格解析 CSV 的引号与行尾；拒绝残缺字段，避免损坏文件被当作完整导入。
List<List<String>> parseTableCsv(String text) {
  final List<List<String>> rows = <List<String>>[];
  List<String> current = <String>[];
  final StringBuffer field = StringBuffer();
  bool inQuotes = false;
  bool closedQuote = false;
  bool pendingField = false;
  // 去掉 BOM，避免第一格带上不可见字符。
  final String source = text.startsWith('\uFEFF') ? text.substring(1) : text;
  // 按字符维护字段边界，保留引号内的逗号、换行和空字符串。
  for (int index = 0; index < source.length; index++) {
    final String char = source[index];
    // 引号内只解释双引号转义，其他字符都是原文。
    if (inQuotes) {
      // 单个双引号结束字段，连续两个则还原成一个文字双引号。
      if (char == '"') {
        // 连续两个引号表示一个真正的引号。
        if (index + 1 < source.length && source[index + 1] == '"') {
          field.write('"');
          index++;
        } else {
          // 已结束的引号字段后只允许分隔符，防止悄悄拼接畸形 CSV。
          inQuotes = false;
          closedQuote = true;
        }
      } else {
        // 引号内的换行属于格内文字，不能拆成下一条记录。
        field.write(char);
      }
      continue;
    }
    // 闭合引号后继续出现正文属于格式错误，必须在任何入库之前拒绝。
    if (closedQuote && char != ',' && char != '\r' && char != '\n') {
      throw const FormatException('CSV 引号结束后含多余字符，请检查文件格式；未导入');
    }
    // 引号外按字段、行尾分派；同时支持 CRLF、LF 与单独 CR。
    switch (char) {
      case '"':
        // 双引号必须位于字段开头，不能吞掉普通文字中的残缺引号。
        if (field.isNotEmpty) {
          throw const FormatException('CSV 字段中的双引号未正确转义；未导入');
        }
        inQuotes = true;
        pendingField = true;
      case ',':
        // 分隔符提交当前格，末尾逗号还意味着后面存在一个空格。
        current.add(field.toString());
        field.clear();
        closedQuote = false;
        pendingField = true;
      case '\r':
      case '\n':
        // CRLF 只提交一次；单独 CR 也视为有效记录结束符。
        current.add(field.toString());
        field.clear();
        rows.add(current);
        current = <String>[];
        closedQuote = false;
        pendingField = false;
        // 只跳过 CR 后紧邻的 LF，避免合并真正的空白行。
        if (char == '\r' &&
            index + 1 < source.length &&
            source[index + 1] == '\n') {
          index++;
        }
      default:
        // 普通字符原样保留，不修剪空白或猜测数字格式。
        field.write(char);
        pendingField = true;
    }
  }
  // 未闭合引号意味着整份文件不完整，不能以部分解析结果继续创建表格。
  if (inQuotes) {
    throw const FormatException('CSV 存在未闭合的双引号；未导入');
  }
  // 空引号字段同样需要收尾；文件末尾的换行本身不额外生成一行。
  if (pendingField) {
    current.add(field.toString());
    rows.add(current);
  }
  return rows;
}

/// 整份校验 CSV 尺寸后构建自由表格；超限明确拒绝，不截断任何有效行列。
TableDoc decodeFreeTableCsv(String text, {required String name}) {
  final List<List<String>> raw = parseTableCsv(text);
  // 去掉尾部全空行，用户从表格软件导出时常带一堆空行。
  while (raw.isNotEmpty &&
      raw.last.every((String field) => field.trim().isEmpty)) {
    raw.removeLast();
  }
  // 空 CSV 没有可导入的行，明确拒绝而不是创建看似导入成功的空表。
  if (raw.isEmpty) {
    throw const FormatException('CSV 内容为空，没有可导入的行');
  }
  // 先报告真实尺寸再决定能否建表，不能先 clamp/take 后丢失超限证据。
  final int cols = raw.map((List<String> row) => row.length).reduce(math.max);
  // 与编辑器原有容量一致，整批拒绝让用户拆分源文件而非接收残缺表格。
  if (raw.length > 60 || cols > 12) {
    throw FormatException(
      'CSV 实际为 ${raw.length} 行 × $cols 列，超过 60 行 × 12 列上限；'
      '本次未导入，请拆分文件后重试',
    );
  }
  // 在全部行列通过校验后保留完整矩阵，短行仅补空格以满足表格矩形约束。
  final List<List<TableCellData>> cells = <List<TableCellData>>[
    for (final List<String> row in raw)
      <TableCellData>[
        for (int c = 0; c < cols; c++)
          TableCellData(text: c < row.length ? row[c] : ''),
      ],
  ];
  return TableDoc(
    name: name,
    kind: TableKind.free,
    rowCount: cells.length,
    colCount: cols,
    cells: cells,
  );
}
// #endregion
