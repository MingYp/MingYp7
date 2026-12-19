// ─────────────────────────────────────────────────────────────
// 职责：复用自定义倒计时和预设编辑的时、分、秒字段，统一输入与错误反馈的基础布局。
// 对外入口：CountdownDurationFields、CountdownDurationInputs、showCountdownDurationDialog。
// 取舍：控制器由各自弹窗随路由释放，输入只生成领域值，绝不自行启动或写库。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import 'timer_preset_domain.dart';

// #region 输入所有权
/// 每个弹窗只持有自己的一组输入；编辑原预设时保留完整时长，不截断整小时。
final class CountdownDurationInputs {
  /// 新建字段默认留空，填写任一单位即可；旧预设会按时分秒精确回填。
  CountdownDurationInputs([CountdownDuration? initial])
    : _hours = TextEditingController(text: initial?.hours.toString()),
      _minutes = TextEditingController(text: initial?.minutes.toString()),
      _seconds = TextEditingController(text: initial?.seconds.toString());

  final TextEditingController _hours;
  final TextEditingController _minutes;
  final TextEditingController _seconds;

  /// 共用纯规则检查负数、小数、分秒越界和整零时长。
  CountdownDuration parse() => CountdownDuration.parse(
    hoursText: _hours.text,
    minutesText: _minutes.text,
    secondsText: _seconds.text,
  );

  /// 弹窗卸载时释放输入，避免在退出动画中提前丢失控制器。
  void dispose() {
    _hours.dispose();
    _minutes.dispose();
    _seconds.dispose();
  }
}

/// 时分秒的通用 UI：足够宽就并排，否则使用纵向字段以兼顾大字号与窄屏。
final class CountdownDurationFields extends StatelessWidget {
  /// 保存期间禁用整组输入，防止已提交快照与屏幕文字不一致。
  const CountdownDurationFields({
    super.key,
    required this.inputs,
    this.enabled = true,
    this.autofocus = false,
  });

  /// 对应当前弹窗，不在子组件中重新创建控制器。
  final CountdownDurationInputs inputs;

  /// 保存或提交期间关闭软键盘编辑，但保留文本供错误后重试。
  final bool enabled;

  /// 单次自定义可聚焦常用的分钟字段；编辑预设时由名称先取得焦点。
  final bool autofocus;

  /// 时长输入布局：时/分/秒三个框，宽屏一行、窄屏竖排。
  ///
  /// 按文字缩放后的最小宽度 250 判断要不要换行：
  /// 大字号下三个框挤在一行会点不准，竖排更稳。
  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: <Widget>[
      LayoutBuilder(
        builder: (BuildContext context, BoxConstraints limits) {
          final List<Widget> fields = <Widget>[
            _field(inputs._hours, '小时'),
            _field(inputs._minutes, '分钟', focus: autofocus),
            _field(inputs._seconds, '秒', last: true),
          ];
          final double minimumWidth = MediaQuery.textScalerOf(context)
              .scale(250);
          if (limits.maxWidth >= minimumWidth) {
            // 宽屏一行放下三个框；窄屏改成竖排，避免挤压到看不清。
            return Row(
              spacing: 8,
              children: <Widget>[
                for (final Widget field in fields) Expanded(child: field),
              ],
            );
          }
          return Column(spacing: 8, children: fields);
        },
      ),
      const SizedBox(height: 8),
      const Text('空白按 0，分钟和秒为 0～59，总时长须大于 0。'),
    ],
  );

  // 只建议数字键盘，不用过滤器把粘贴的负数或小数悄悄改成另一个合法时长。
  Widget _field(
    TextEditingController controller,
    String label, {
    bool focus = false,
    bool last = false,
  }) => TextField(
    controller: controller,
    enabled: enabled,
    autofocus: focus,
    keyboardType: TextInputType.number,
    textInputAction: last ? TextInputAction.done : TextInputAction.next,
    decoration: InputDecoration(labelText: label),
  );
}
// #endregion

// #region 单次自定义弹窗
/// 用户确认并通过校验后返回时长；任何返回或取消都不会启动计时。
Future<CountdownDuration?> showCountdownDurationDialog(
  BuildContext context, {
  CountdownDuration? initial,
}) => showDialog<CountdownDuration>(
  context: context,
  // 快捷动作可预填时长；普通自定义仍从空白开始。
  builder: (_) => _CountdownDurationDialog(initial: initial),
);

/// 自定义倒计时时长弹窗：时/分/秒三个输入 + 校验错误。
///
/// 校验失败时留在同一弹窗、不清输入，也不提前请求提醒权限——
/// 时长都不合法就没必要走后面那串流程。
class _CountdownDurationDialog extends StatefulWidget {
  /// 预填时长只用于快捷动作，普通入口传 null。
  const _CountdownDurationDialog({this.initial});

  /// 可选的预填时长；不会自动开始，用户仍需点“开始”。
  final CountdownDuration? initial;

  /// 创建时长弹窗状态；输入与错误提示都活在下面那个 State 里。
  @override
  State<_CountdownDurationDialog> createState() =>
      _CountdownDurationDialogState();
}

/// 自定义倒计时弹窗的状态：时/分/秒输入 + 校验错误。
///
/// 校验失败时留在同一弹窗、不清输入，也不先请求提醒权限——
/// 时长都不合法就没必要开始后面那串流程。
class _CountdownDurationDialogState extends State<_CountdownDurationDialog> {
  // 有预填值时按原精确秒数拆回时分秒，没有则保持空白。
  late final CountdownDurationInputs _inputs;
  String? _error;

  /// 首帧把快捷动作时长填入输入，用户仍可修改后再开始。
  @override
  void initState() {
    super.initState();
    // 预填值与空白输入共用同一套控制器生命周期，避免重复释放。
    _inputs = CountdownDurationInputs(widget.initial);
  }

  // 无法解析时留在同一弹窗，不清输入、不先请求提醒权限。
  void _confirm() {
    try {
      final CountdownDuration duration = _inputs.parse();
      Navigator.pop(context, duration);
    } on TimerPresetValidationException catch (error) {
      setState(() => _error = error.message);
    }
  }

  /// 释放时长输入控制器组；它们由本 State 创建，必须自己释放。
  @override
  void dispose() {
    _inputs.dispose();
    super.dispose();
  }

  /// 弹窗布局：时长输入 + 错误提示（实时播报）+ 取消/确定。
  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('自定义倒计时'),
    scrollable: true,
    content: SizedBox(
      width: 420,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          CountdownDurationFields(inputs: _inputs, autofocus: true),
          if (_error != null) ...<Widget>[
            const SizedBox(height: 12),
            Semantics(
              liveRegion: true,
              child: Text(
                _error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ),
          ],
        ],
      ),
    ),
    actions: <Widget>[
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(onPressed: _confirm, child: const Text('开始')),
    ],
  );
}
// #endregion
