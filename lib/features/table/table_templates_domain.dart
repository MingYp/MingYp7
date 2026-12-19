// ─────────────────────────────────────────────────────────────
// 文件：lib/features/table/table_templates_domain.dart
// 职责：表格常用模板库的纯数据定义：记账表、待办、考勤、课程表、刷题记录表、学习计划表。
// 对外入口：TableTemplate、kTableTemplates、buildTableTemplate。
// 取舍：模板只是新建时预填的空白表草稿，用户仍需手动保存；不创建任何示例账目或提醒。
//       模板内的下拉列选项随文档一起保存，方便直接按状态/完成度选择。
// ─────────────────────────────────────────────────────────────

import 'table_domain.dart';

// #region 模板模型
/// 一个常用表格模板：名称、说明、是否课程表与草稿构建函数。
class TableTemplate {
  /// 构造：id 稳定标识模板，build 接收用户确认后的表名返回预填草稿。
  const TableTemplate({
    required this.id,
    required this.title,
    required this.subtitle,
    required this.build,
    this.schedule = false,
  });

  /// 模板稳定标识，仅用于界面选择和去重。
  final String id;

  /// 模板默认表名，也是新建时命名弹窗的初始值。
  final String title;

  /// 一句话说明模板用途与列结构。
  final String subtitle;

  /// 是否为课程表类型（决定进入课程表编辑页）。
  final bool schedule;

  /// 按用户确认的表名生成模板草稿。
  final TableDoc Function(String name) build;
}

/// 全部内置模板，顺序即新建面板中的展示顺序。
final List<TableTemplate> kTableTemplates = <TableTemplate>[
  TableTemplate(
    id: 'ledger',
    title: '记账表',
    subtitle: '日期、类别、金额、支付方式、备注',
    build: (String name) => _freeTemplate(
      name,
      headers: <String>['日期', '类别', '金额', '支付方式', '备注'],
      rows: <List<String>>[
        <String>['', '', '', '', ''],
        <String>['', '', '', '', ''],
        <String>['', '', '', '', ''],
        <String>['', '', '', '', ''],
        <String>['', '', '', '', ''],
      ],
    ),
  ),
  TableTemplate(
    id: 'todo',
    title: '待办清单',
    subtitle: '事项、优先级、截止日期、状态、备注',
    build: (String name) => _freeTemplate(
      name,
      headers: <String>['事项', '优先级', '截止日期', '状态', '备注'],
      rows: <List<String>>[
        <String>['', '', '', '', ''],
        <String>['', '', '', '', ''],
        <String>['', '', '', '', ''],
        <String>['', '', '', '', ''],
        <String>['', '', '', '', ''],
      ],
      options: <int, List<String>>{
        1: <String>['高', '中', '低'],
        3: <String>['未开始', '进行中', '已完成'],
      },
    ),
  ),
  TableTemplate(
    id: 'attendance',
    title: '考勤表',
    subtitle: '日期、上班时间、下班时间、工时、备注',
    build: (String name) => _freeTemplate(
      name,
      headers: <String>['日期', '上班', '下班', '工时', '备注'],
      rows: <List<String>>[
        <String>['', '', '', '', ''],
        <String>['', '', '', '', ''],
        <String>['', '', '', '', ''],
        <String>['', '', '', '', ''],
        <String>['', '', '', '', ''],
      ],
    ),
  ),
  TableTemplate(
    id: 'schedule',
    title: '课程表',
    subtitle: '周一至周日 × 节次，20 周，可填课程、地点与单双周',
    schedule: true,
    build: (String name) => TableDoc.blankSchedule(name),
  ),
  TableTemplate(
    id: 'practice',
    title: '刷题记录表',
    subtitle: '日期、题目、难度、状态（未做/做过/已掌握）、错因',
    build: (String name) => _freeTemplate(
      name,
      headers: <String>['日期', '题目', '难度', '状态', '错因/备注'],
      rows: <List<String>>[
        <String>['', '', '', '', ''],
        <String>['', '', '', '', ''],
        <String>['', '', '', '', ''],
        <String>['', '', '', '', ''],
        <String>['', '', '', '', ''],
      ],
      options: <int, List<String>>{
        2: <String>['简单', '中等', '困难'],
        3: <String>['未做', '做过', '已掌握'],
      },
    ),
  ),
  TableTemplate(
    id: 'study_plan',
    title: '学习计划表',
    subtitle: '科目、计划内容、计划日期、完成情况、备注',
    build: (String name) => _freeTemplate(
      name,
      headers: <String>['科目', '计划内容', '计划日期', '完成情况', '备注'],
      rows: <List<String>>[
        <String>['', '', '', '', ''],
        <String>['', '', '', '', ''],
        <String>['', '', '', '', ''],
        <String>['', '', '', '', ''],
        <String>['', '', '', '', ''],
      ],
      options: <int, List<String>>{
        3: <String>['未开始', '进行中', '已完成'],
      },
    ),
  ),
];

/// 按模板标识构建草稿；未知标识返回 null，由调用方忽略而不是新建空表。
TableDoc? buildTableTemplate(String id, String name) {
  // 线性查找内置模板即可，数量固定且顺序有意义。
  for (final TableTemplate template in kTableTemplates) {
    // 标识匹配才调用其构建函数。
    if (template.id == id) return template.build(name);
  }
  return null;
}
// #endregion

// #region 自由表构造
/// 构建一张带表头与预填行的自由表格：表头用主色底与居中，数据行保持默认样式。
TableDoc _freeTemplate(
  String name, {
  required List<String> headers,
  required List<List<String>> rows,
  Map<int, List<String>> options = const <int, List<String>>{},
}) {
  final int cols = headers.length;
  final int rowCount = rows.length + 1;
  final List<List<TableCellData>> cells = <List<TableCellData>>[
    // 第一行是表头：居中、字号稍大、琥珀底色便于区分。
    <TableCellData>[
      for (final String header in headers)
        TableCellData(
          text: header,
          align: TableAlign.center,
          color: TableColor.amber,
          fontSize: 14,
        ),
    ],
    // 后续每行是用户要填写的空行，保持默认排版。
    for (final List<String> row in rows)
      <TableCellData>[
        // 按表头列数生成单元格，缺少的列补空内容，不越界。
        for (int c = 0; c < cols; c++)
          TableCellData(text: c < row.length ? row[c] : ''),
      ],
  ];
  return TableDoc(
    name: name,
    kind: TableKind.free,
    rowCount: rowCount,
    colCount: cols,
    cells: cells,
    columnOptions: options,
  );
}
// #endregion
