// ─────────────────────────────────────────────────────────────
// 文件：lib/features/calc/calc_gpa_page.dart
// 职责：绩点计算工具页：录入多门课程的成绩与学分，选择制度后实时计算加权绩点。
// 对外入口：CalcGpaPage。
// 取舍：课程行用独立控制器保存原文，只在整行有效时计入；某行未填完只影响该行，
//       不把空成绩当成零分，也不阻断其他已填完课程的输入。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import 'calc_fields.dart';
import 'calc_gpa_domain.dart';
import 'calc_input_domain.dart';
import 'calc_tool_scaffold.dart';

// #region 课程行控制器
/// 一门课程的三个输入控制器；随行增删，由页面统一释放。
class _CourseDraft {
  /// 构造：可传入默认文本，未传的字段使用常见值（学分默认 2）。
  _CourseDraft({String name = '', String score = '', String credits = '2'})
    : name = TextEditingController(text: name),
      score = TextEditingController(text: score),
      credits = TextEditingController(text: credits);

  /// 课程名称输入。
  final TextEditingController name;

  /// 百分制成绩输入。
  final TextEditingController score;

  /// 学分输入。
  final TextEditingController credits;

  /// 释放三个控制器；行被删除或页面关闭时必须调用，避免内存泄漏。
  void dispose() {
    name.dispose();
    score.dispose();
    credits.dispose();
  }
}
// #endregion

// #region 页面
/// 绩点计算工具页。
class CalcGpaPage extends StatefulWidget {
  /// 构造：页面无外部参数，课程列表与制度由本页状态持有。
  const CalcGpaPage({super.key});

  /// 创建绩点计算状态，预置两门示例课程便于直接查看结果。
  @override
  State<CalcGpaPage> createState() => _CalcGpaPageState();
}

/// 绩点页的状态：课程行列表与所选绩点制度。
class _CalcGpaPageState extends State<CalcGpaPage> {
  final List<_CourseDraft> _courses = <_CourseDraft>[
    _CourseDraft(name: '高等数学', score: '85', credits: '4'),
    _CourseDraft(name: '大学英语', score: '78', credits: '2'),
  ];
  GpaScale _scale = GpaScale.four;

  /// 释放所有课程行的控制器；它们由本 State 创建，离开页面时必须自己释放。
  @override
  void dispose() {
    // 逐行释放课程控制器，页面关闭后这些 TextEditingController 不再被引用。
    for (final _CourseDraft course in _courses) {
      course.dispose();
    }
    super.dispose();
  }

  /// 在列表末尾追加一门空白课程，默认 2 学分，便于连续录入。
  void _addCourse() {
    // 新增一行后立即刷新课程列表，空行默认 2 学分等待填写成绩。
    setState(() => _courses.add(_CourseDraft()));
  }

  /// 删除指定下标的一门课程，先释放其控制器再从列表移除。
  void _removeCourse(int index) {
    // 防御越界：并发删除或列表已为空时不做任何事。
    if (index < 0 || index >= _courses.length) return;
    final _CourseDraft removed = _courses[index];
    // 先释放再移除，保证被删行的输入控制器不会残留到页面关闭之后。
    removed.dispose();
    // 从列表移除后刷新界面，其余行的控制器保持不变。
    setState(() => _courses.removeAt(index));
  }

  /// 页面布局：课程列表 + 制度选择 + 加权结果。
  @override
  Widget build(BuildContext context) {
    final List<CalcNumberInput> scores = <CalcNumberInput>[];
    final List<CalcNumberInput> credits = <CalcNumberInput>[];
    final List<GpaCourse> validCourses = <GpaCourse>[];
    bool allValid = true;
    // 逐行解析成绩与学分：行内任一错误都只影响该行，不会把空值当成 0 分。
    for (int index = 0; index < _courses.length; index++) {
      final _CourseDraft draft = _courses[index];
      final CalcNumberInput score = parseCalcNumber(draft.score.text, min: 0, max: 100);
      final CalcNumberInput credit = parseCalcNumber(draft.credits.text, min: 0.01, max: 100);
      scores.add(score);
      credits.add(credit);
      // 只有成绩与学分都有效才把这一行计入加权结果。
      if (score.error == null && credit.error == null) {
        final String name = draft.name.text.trim();
        validCourses.add(
          GpaCourse(
            name: name.isEmpty ? '第 ${index + 1} 门课' : name,
            score: score.value!,
            credits: credit.value!,
          ),
        );
      // 任一行有错误就标记整体无效，结果区不展示缺行的偏低绩点。
      } else {
        allValid = false;
      }
    }
    final GpaResult? result = allValid
        ? calculateGpa(validCourses, _scale)
        : null;
    return CalcToolScaffold(
      title: '绩点计算',
      children: <Widget>[
        CalcSectionCard(
          title: '课程列表',
          children: <Widget>[
            // 每一行包含名称、成绩、学分与删除按钮，删除仅作用于当前行。
            for (int index = 0; index < _courses.length; index++)
              Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    Row(
                      children: <Widget>[
                        Expanded(
                          child: TextField(
                            controller: _courses[index].name,
                            onChanged: (_) => setState(() {}), // 课程名称只用于展示，改动后刷新占位名
                            decoration: InputDecoration(
                              labelText: '课程 ${index + 1} 名称',
                              isDense: true,
                              border: const OutlineInputBorder(),
                            ),
                          ),
                        ),
                        IconButton(
                          tooltip: '删除这门课',
                          onPressed: () => _removeCourse(index),
                          icon: const Icon(Icons.delete_outline),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Expanded(
                          child: TextField(
                            controller: _courses[index].score,
                            keyboardType: const TextInputType.numberWithOptions(decimal: true),
                            onChanged: (_) => setState(() {}), // 成绩变化后立即重算绩点
                            decoration: InputDecoration(
                              labelText: '成绩（0～100）',
                              errorText: scores[index].error,
                              errorMaxLines: 2,
                              isDense: true,
                              border: const OutlineInputBorder(),
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: TextField(
                            controller: _courses[index].credits,
                            keyboardType: const TextInputType.numberWithOptions(decimal: true),
                            onChanged: (_) => setState(() {}), // 学分变化后立即重算加权结果
                            decoration: InputDecoration(
                              labelText: '学分',
                              errorText: credits[index].error,
                              errorMaxLines: 2,
                              isDense: true,
                              border: const OutlineInputBorder(),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            OutlinedButton.icon(
              onPressed: _addCourse,
              icon: const Icon(Icons.add),
              label: const Text('添加一门课程'),
            ),
          ],
        ),
        CalcSectionCard(
          title: '绩点制度',
          children: <Widget>[
            SegmentedButton<GpaScale>(
              segments: <ButtonSegment<GpaScale>>[
                // 两种制度并排展示，标签自带换算口径，避免选错。
                for (final GpaScale scale in GpaScale.values)
                  ButtonSegment<GpaScale>(value: scale, label: Text(scale.label)),
              ],
              selected: <GpaScale>{_scale},
              onSelectionChanged: (Set<GpaScale> selected) {
                // 单选分段按钮只会给出一个值，取第一个即可。
                if (selected.isNotEmpty) setState(() => _scale = selected.first);
              },
            ),
          ],
        ),
        CalcSectionCard(
          title: '结果',
          children: <Widget>[
            // 有课程为空或非法时整块结果不显示，避免给出缺少课程的偏低绩点。
            if (result == null)
              const Text('请先添加至少一门课程，并修正标红的成绩或学分。')
            else ...<Widget>[
              CalcInfoRow(
                label: '加权平均绩点',
                value: result.gpa.toStringAsFixed(2),
                emphasize: true,
              ),
              CalcInfoRow(
                label: '加权平均分',
                value: result.weightedAverage.toStringAsFixed(2),
              ),
              CalcInfoRow(label: '总学分', value: result.totalCredits.toStringAsFixed(2)),
              CalcInfoRow(
                label: '总学分绩点',
                value: result.totalGradePoints.toStringAsFixed(2),
                ),
            ],
          ],
        ),
        const CalcHint(
          '4.0 制常用分段：90 及以上 4.0，85 起 3.7，82 起 3.3，78 起 3.0，75 起 2.7，'
          '72 起 2.3，68 起 2.0，64 起 1.5，60 起 1.0，不及格 0；'
          '5.0 制：成绩 ÷ 10 − 5，不及格 0。加权绩点 = Σ(单科绩点 × 学分) ÷ 总学分。'
          '各校换算规则可能不同，以学校教务规定为准。',
        ),
      ],
    );
  }
}
// #endregion
