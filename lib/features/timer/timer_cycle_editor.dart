// ─────────────────────────────────────────────────────────────
// 职责：本地循环计划的编辑弹窗，产生已校验的阶段快照交给后台引擎。
// 对外入口：showTimerCycleEditor；本文件不启动计时、不读写数据库。
// 取舍：阶段用「名称 + 分钟 + 秒」编辑，提交前统一用纯规则校验；
//       内置专注/休息与运动间歇模板只填入草稿，用户仍可逐项修改。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import 'timer_cycle_domain.dart';

/// 打开循环编辑器；保存模式只返回定义，启动模式也由调用方明确发送命令。
Future<Map<String, Object?>?> showTimerCycleEditor(
  BuildContext context, {
  CyclePlan? initialPlan,
  bool saveOnly = false,
}) => showDialog<Map<String, Object?>>(
  context: context,
  builder: (_) =>
      _TimerCycleEditor(initialPlan: initialPlan, saveOnly: saveOnly),
);

// 一行可编辑阶段；控制器由父 State 持有，避免重建时丢失正在输入的文字。
class _StageFields {
  /// 把阶段值映射成独立输入框，避免复用计划时持有别的弹窗控制器。
  _StageFields({
    required String name,
    required String minutes,
    required String seconds,
  }) : nameController = TextEditingController(text: name),
       minutesController = TextEditingController(text: minutes),
       secondsController = TextEditingController(text: seconds);

  // 三个控制器共享一行草稿，提交后由父 State 统一释放。
  final TextEditingController nameController;
  final TextEditingController minutesController;
  final TextEditingController secondsController;

  /// 当前输入框内容，未解析的整数留给用户修正，不在这里静默归零。
  String get name => nameController.text;
  String get minutes => minutesController.text;
  String get seconds => secondsController.text;

  /// 释放该行持有的输入控制器，弹窗关闭时由父 State 统一调用。
  void dispose() {
    // 每个控制器独立释放，避免遗漏其中一个造成输入焦点资源泄漏。
    nameController.dispose();
    minutesController.dispose();
    secondsController.dispose();
  }
}

/// 循环编辑弹窗状态：标题、轮数与可增删改的阶段行。
class _TimerCycleEditor extends StatefulWidget {
  /// 可载入计划定义继续编辑，但从不接收或覆盖运行会话。
  const _TimerCycleEditor({this.initialPlan, required this.saveOnly});
  final CyclePlan? initialPlan;
  final bool saveOnly;

  /// 创建编辑状态；输入控制器与错误提示都活在下面那个 State。
  @override
  State<_TimerCycleEditor> createState() => _TimerCycleEditorState();
}

// 编辑弹窗的可变状态：标题、轮数、阶段行草稿与当前校验错误。
class _TimerCycleEditorState extends State<_TimerCycleEditor> {
  final TextEditingController _title = TextEditingController(text: '专注循环');
  final TextEditingController _rounds = TextEditingController(text: '3');
  final List<_StageFields> _stages = <_StageFields>[
    // 默认给一组最常见的专注/休息草稿，用户可再改。
    _StageFields(name: '专注', minutes: '25', seconds: '0'),
    _StageFields(name: '休息', minutes: '5', seconds: '0'),
  ];
  String? _error;

  /// 复用时先释放默认控制器，再用计划值建立本次独立草稿。
  @override
  void initState() {
    super.initState();
    final CyclePlan? plan = widget.initialPlan;
    // 新建保持原专注默认值，编辑或复用则完整恢复用户存下的定义。
    if (plan != null) {
      _title.text = plan.title;
      _rounds.text = plan.rounds.toString();
      // 默认行尚未挂载，初始化阶段可立即释放。
      for (final stage in _stages) {
        stage.dispose();
      }
      _stages.clear();
      // 计划时长按整秒拆分，不进行四舍五入或丢秒。
      for (final stage in plan.stages) {
        _stages.add(
          _StageFields(
            name: stage.name,
            minutes: (stage.seconds ~/ 60).toString(),
            seconds: (stage.seconds % 60).toString(),
          ),
        );
      }
    }
  }

  // 标题与轮数输入在 State 销毁时释放。
  @override
  void dispose() {
    // 先释放固定输入，再逐行释放阶段控制器，不留下活动输入焦点。
    _title.dispose();
    _rounds.dispose();
    for (final _StageFields stage in _stages) {
      stage.dispose();
    }
    super.dispose();
  }

  // 填入模板只改草稿，不提交任何计时命令；已有输入直接覆盖。
  void _applyTemplate(List<(String, int)> stages) {
    setState(() {
      // 先释放旧行控制器，避免被替换的 TextEditingController 泄漏。
      for (final _StageFields stage in _stages) {
        stage.dispose();
      }
      _stages.clear();
      // 秒数拆成分秒两栏，用户可按习惯继续修改。
      for (final (String name, int seconds) in stages) {
        _stages.add(
          _StageFields(
            name: name,
            minutes: (seconds ~/ 60).toString(),
            seconds: (seconds % 60).toString(),
          ),
        );
      }
      _error = null;
    });
  }

  // 解析时/分/秒为整数秒；输入非法明确抛错，不替用户夹到边界值。
  int _parseSeconds(String minutesText, String secondsText, String label) {
    final String minutes = minutesText.trim();
    final String seconds = secondsText.trim();
    // 空串按 0，其余必须是非负整数，避免粘贴小数或负号后悄悄开始。
    final int? parsedMinutes = minutes.isEmpty ? 0 : int.tryParse(minutes);
    final int? parsedSeconds = seconds.isEmpty ? 0 : int.tryParse(seconds);
    if (parsedMinutes == null ||
        parsedMinutes < 0 ||
        parsedMinutes > 59 ||
        parsedSeconds == null ||
        parsedSeconds < 0 ||
        parsedSeconds > 59) {
      throw FormatException('$label 的分秒需为 0～59 的整数');
    }
    return parsedMinutes * 60 + parsedSeconds;
  }

  // 提交前用纯规则校验整份计划，只有完全合法才返回给上层。
  void _submit() {
    try {
      final int rounds = int.tryParse(_rounds.text.trim()) ?? 0;
      final List<(String, int)> stages = <(String, int)>[];
      // 逐行解析当前草稿；任何一行不合法都不生成计划。
      for (final _StageFields stage in _stages) {
        stages.add((
          stage.name,
          _parseSeconds(
            stage.minutes,
            stage.seconds,
            stage.name.isEmpty ? '阶段' : stage.name,
          ),
        ));
      }
      // 统一走领域层校验，含阶段数、轮数、单段与总时长上限。
      final CyclePlan plan = CyclePlan.fromInput(
        title: _title.text,
        stages: stages,
        rounds: rounds,
      );
      // 只返回不可变快照，不把控制器或 State 交给调用方。
      Navigator.of(context).pop(<String, Object?>{
        'title': plan.title,
        'rounds': plan.rounds,
        'stages': plan.stages
            .map((CycleStage stage) => stage.toJson())
            .toList(growable: false),
      });
    } on FormatException catch (error) {
      // 输入错误留在弹窗内修正，不关闭页面也不影响正在运行的计时。
      setState(() => _error = error.message);
    } on ArgumentError catch (error) {
      // 领域层拒绝的轮数/阶段数同样在弹窗内展示。
      setState(() => _error = error.message.toString());
    }
  }

  // 弹窗内容随软键盘滚动，短屏也能编辑完整阶段列表。
  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.saveOnly ? '保存循环计划' : '新建循环计时'),
    content: SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          // 名称与轮数是整份计划的公共参数，和阶段列表分开填写。
          TextField(
            controller: _title,
            decoration: const InputDecoration(labelText: '名称'),
          ),
          TextField(
            controller: _rounds,
            keyboardType: TextInputType.number,
            decoration: const InputDecoration(labelText: '循环轮数（1～999）'),
          ),
          const SizedBox(height: 10),
          // 模板只填入可编辑草稿，用户仍可逐段调整或增删。
          Wrap(
            spacing: 8,
            children: <Widget>[
              OutlinedButton(
                onPressed: () => _applyTemplate(const <(String, int)>[
                  ('专注', 25 * 60),
                  ('休息', 5 * 60),
                ]),
                child: const Text('专注／休息'),
              ),
              OutlinedButton(
                onPressed: () => _applyTemplate(const <(String, int)>[
                  ('运动', 45),
                  ('间歇', 15),
                ]),
                child: const Text('运动间歇'),
              ),
            ],
          ),
          const SizedBox(height: 8),
          // 阶段列表按需构建；阶段数上限由纯规则保证，不会无限拉长。
          for (int index = 0; index < _stages.length; index++)
            _buildStageRow(index, _stages[index]),
          // 未达上限时允许再加一段，删除后至少保留一段。
          if (_stages.length < CyclePlan.maxStages)
            TextButton.icon(
              onPressed: () {
                // 新增行以一秒草稿开始，用户填入想要的时长。
                setState(() {
                  _stages.add(
                    _StageFields(
                      name: '阶段 ${_stages.length + 1}',
                      minutes: '1',
                      seconds: '0',
                    ),
                  );
                  _error = null;
                });
              },
              icon: const Icon(Icons.add),
              label: const Text('添加阶段'),
            ),
          // 校验失败的信息不阻断继续编辑。
          if (_error != null)
            Text(
              _error!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
        ],
      ),
    ),
    actions: <Widget>[
      TextButton(
        onPressed: () => Navigator.of(context).pop(),
        child: const Text('取消'),
      ),
      FilledButton(
        onPressed: _submit,
        child: Text(widget.saveOnly ? '保存计划' : '开始循环'),
      ),
    ],
  );

  // 每行三个输入 + 删除按钮；只有一行以上时才允许删除阶段。
  Widget _buildStageRow(int index, _StageFields stage) => Padding(
    padding: const EdgeInsets.only(bottom: 8),
    child: Row(
      children: <Widget>[
        Expanded(
          flex: 2,
          child: TextField(
            controller: stage.nameController,
            decoration: InputDecoration(labelText: '阶段 ${index + 1}'),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: TextField(
            controller: stage.minutesController,
            keyboardType: TextInputType.number,
            decoration: const InputDecoration(labelText: '分'),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: TextField(
            controller: stage.secondsController,
            keyboardType: TextInputType.number,
            decoration: const InputDecoration(labelText: '秒'),
          ),
        ),
        // 只保留一段时禁用删除，避免产生无阶段的空计划。
        IconButton(
          tooltip: '删除此阶段',
          onPressed: _stages.length <= 1
              ? null
              : () {
                  setState(() {
                    // 先释放被删行的输入控制器，再从列表移除。
                    stage.dispose();
                    _stages.removeAt(index);
                    _error = null;
                  });
                },
          icon: const Icon(Icons.delete_outline),
        ),
      ],
    ),
  );
}
