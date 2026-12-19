// 职责：计算单名称/用途/分组整理与从旧快照复算新单；入口showCalcSavedMetadata、CalcSavedReusePage。
// 取舍：不依赖当前公式定义，旧快照永久不改；旧角度未知时必须显式选择后才能复算。
import 'package:flutter/material.dart';

import 'calc_expression.dart';
import 'calc_saved_domain.dart';
import 'calc_saved_repository.dart';
import 'calc_saved_page.dart';

/// 弹窗自行持有控制器并等待写入成功，失败保留输入而不关闭。
Future<bool?> showCalcSavedMetadata(
  BuildContext context,
  CalcSavedCalculation item,
  List<String> groups,
) => showDialog<bool>(
  context: context,
  barrierDismissible: false,
  builder: (_) => _MetadataDialog(item: item, groups: groups),
);

/// 组织字段可编辑，算式与结果不出现在可写表单中。
class _MetadataDialog extends StatefulWidget {
  /// 明确冻结当前条目，提交只更新同一稳定主键。
  const _MetadataDialog({required this.item, required this.groups});
  final CalcSavedCalculation item;
  final List<String> groups;

  /// 路由卸载时再释放控制器，避免关闭动画期间访问已销毁对象。
  @override
  State<_MetadataDialog> createState() => _MetadataDialogState();
}

class _MetadataDialogState extends State<_MetadataDialog> {
  late final _title = TextEditingController(text: widget.item.title);
  late final _note = TextEditingController(text: widget.item.note);
  late final _group = TextEditingController(text: widget.item.group);
  bool _busy = false;
  String? _error;

  /// 仅提交元数据，失败不丢用户刚修改的文字。
  Future<void> _save() async {
    // 提交互斥，避免双击把同一份新名称重复覆盖。
    if (_busy) return;
    // 清除旧错误并锁定表单，成功前不允许退出造成保存结果不明。
    setState(() {
      _busy = true;
      _error = null;
    });
    // 元数据提交成功才关闭，存储异常保留名称和用途输入。
    try {
      await CalcSavedRepository.organize(
        widget.item.id,
        title: _title.text,
        note: _note.text,
        group: _group.text,
        pinned: widget.item.pinned,
      );
      // 真实提交后才返回成功，调用方据此重查排序及分组。
      if (mounted) Navigator.pop(context, true);
    } catch (error) {
      // 存储失败与校验失败同样留在表单，不以空提示冒充成功。
      if (mounted) setState(() => _error = '$error');
    } finally {
      // 失败允许修正；成功退场期间也不再发起第二次提交。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 控制器仅归当前弹窗，关闭后不保留私人用途内容。
  @override
  void dispose() {
    _title.dispose();
    _note.dispose();
    _group.dispose();
    super.dispose();
  }

  /// 单滚动表单适应大字体与键盘，分组可选已有名或输入新名。
  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_busy,
    child: AlertDialog(
      title: const Text('整理计算单'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: _title,
              enabled: !_busy,
              decoration: const InputDecoration(labelText: '名称'),
            ),
            TextField(
              controller: _group,
              enabled: !_busy,
              decoration: const InputDecoration(labelText: '分组（留空为未分组）'),
            ),
            Wrap(
              spacing: 6,
              children: [
                // 已有分组只作输入建议，不按序号移动资料。
                for (final group in widget.groups)
                  ActionChip(
                    label: Text(group),
                    onPressed: _busy ? null : () => _group.text = group,
                  ),
              ],
            ),
            TextField(
              controller: _note,
              enabled: !_busy,
              minLines: 2,
              maxLines: 8,
              decoration: const InputDecoration(labelText: '用途'),
            ),
            // 写入失败持续显示，用户修正后再试。
            if (_error != null) Text(_error!),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: _busy ? null : _save,
          child: const Text('保存整理'),
        ),
      ],
    ),
  );
}

/// 复算是独立新计算，旧参数与结果始终仅供核对。
class CalcSavedReusePage extends StatefulWidget {
  /// 从原快照初始化，不读取可能已经修改或删除的公式定义。
  const CalcSavedReusePage({super.key, required this.original});
  final CalcSavedCalculation original;

  /// 输入与复算结果只在本页存活，未收藏即不落库。
  @override
  State<CalcSavedReusePage> createState() => _CalcSavedReusePageState();
}

class _CalcSavedReusePageState extends State<CalcSavedReusePage> {
  final Map<String, TextEditingController> _inputs = {};
  // 被移除的参数等当前帧卸载输入框后再释放，防止编辑控件仍访问旧控制器。
  final Set<TextEditingController> _retiredInputs = {};
  late final _expression = TextEditingController(
    text: widget.original.expression,
  );
  String? _angle, _result, _error;
  int? _places;
  bool _busy = false;

  /// 参数由同一求值器识别，无法识别的旧算式显示错误而不猜参数名称。
  @override
  void initState() {
    super.initState();
    _angle = widget.original.angleMode;
    _places = widget.original.decimalPlaces;
    _rebuildInputs();
  }

  /// 用户明确更新参数时复用同名控制器，已移除参数等输入框卸载后再释放。
  void _rebuildInputs() {
    // 按统一求值器提取参数，识别失败保留原算式供修正。
    try {
      final variables = calcExpressionVariables(_expression.text);
      final next = <String, TextEditingController>{
        // 同名参数保留控制器和光标，新参数才按旧快照或空值创建输入。
        for (final name in variables)
          name:
              _inputs[name] ??
              TextEditingController(text: widget.original.valueFor(name)),
      };
      final removed = _inputs.entries
          .where((entry) => !next.containsKey(entry.key))
          .map((entry) => entry.value)
          .toList(growable: false);
      _inputs
        ..clear()
        ..addAll(next);
      _retiredInputs.addAll(removed);
      // 仅有移除参数才安排帧后释放，初始化时无须额外回调。
      if (removed.isNotEmpty) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          // 多次更新及页面提前关闭都可能碰到同一控制器，用集合确保只释放一次。
          for (final controller in removed) {
            // 页面dispose已清理的对象不再释放，避免重复销毁。
            if (_retiredInputs.remove(controller)) controller.dispose();
          }
        });
      }
      _error = null;
    } catch (error) {
      // 原算式不受支持时保留可编辑文本，等待用户修正。
      _error = '参数识别失败：$error';
    }
    _result = null;
  }

  /// 先冻结所有输入再求值，收藏必须与当前显示结果来自同一组参数。
  Future<void> _calculate({bool save = false}) async {
    // 旧角度未知时不默认选角度制，要求用户明确决定这次复算的模式。
    if (_busy) return;
    // 本次求值开始冻结参数并清错，避免新输入与旧结果配对收藏。
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      // 原参数表可能与编辑后的算式不同，必须先核对再允许求值。
      final variables = calcExpressionVariables(_expression.text);
      // 角度未知或参数列表未更新时拒绝求值，不能猜历史计算条件。
      if (_angle == null ||
          variables.length != _inputs.length ||
          variables.any((name) => !_inputs.containsKey(name))) {
        throw const FormatException('请选择角度模式，修改算式后请先点“更新参数”');
      }
      final values = <String, double>{};
      // 逐项有限数校验，不将留空、NaN或无穷值传给求值器。
      for (final name in variables) {
        final value = double.tryParse(_inputs[name]!.text.trim());
        // 每个参数必须是有限数字，空值与无穷值不按零处理。
        if (value == null || !value.isFinite)
          throw FormatException('参数$name需要有效数字');
        values[name] = value;
      }
      final value = evaluateExpression(
        _expression.text,
        variables: values,
        angle: _angle == 'degree' ? CalcAngleMode.degree : CalcAngleMode.radian,
      );
      final result = _places == null
          ? formatCalcNumber(value)
          : value.toStringAsFixed(_places!);
      // 当前结果只属于本页，不反写原计算器历史或旧收藏。
      if (mounted) setState(() => _result = result);
      // 用户选择收藏才生成新单，取消收藏不改变旧快照。
      if (save && mounted) {
        await showSaveCalculation(
          context,
          expression: _expression.text,
          result: result,
          initialTitle: '${widget.original.title}（复算）',
          initialNote: widget.original.note,
          group: widget.original.group,
          inputValues: {
            // 新计算单保存本次原始参数值，未来定义修改不改变该快照。
            for (final name in variables) name: _inputs[name]!.text.trim(),
          },
          units: widget.original.units,
          hints: widget.original.hints,
          angleMode: _angle,
          decimalPlaces: _places,
          parameters: {
            // 参数说明和单位只作旧快照提示，实际输入与结果共同保存。
            for (final name in variables)
              '$name${(widget.original.units[name] ?? '').isEmpty ? '' : '（${widget.original.units[name]}）'}${(widget.original.hints[name] ?? '').isEmpty ? '' : ' · ${widget.original.hints[name]}'}':
                  _inputs[name]!.text.trim(),
          },
        );
      }
    } catch (error) {
      // 求值或保存失败不关闭页面，用户可修正输入后重试。
      if (mounted)
        // 求值失败同时清除旧预览，避免把上次成功读数误当本次结果。
        setState(() {
          _error = '$error';
          _result = null;
        });
    } finally {
      // 取消或失败都释放操作锁，输入资源仍归本页。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 释放动态参数与算式控制器，复算没有后台任务可继续运行。
  @override
  void dispose() {
    // 每个实际挂载参数都必须单独释放。
    for (final controller in _inputs.values) {
      controller.dispose();
    }
    // 页面可能在帧后回调前关闭，此处接管尚未卸载的旧参数资源。
    for (final controller in _retiredInputs) {
      controller.dispose();
    }
    _retiredInputs.clear();
    _expression.dispose();
    super.dispose();
  }

  /// 明示未知角度和旧结果，操作入口使用换行布局适应窄屏。
  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_busy,
    child: Scaffold(
      appBar: AppBar(title: const Text('从计算单复算新单')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text('原结果：${widget.original.result}。本次计算独立保存，原单保留。'),
          TextField(
            controller: _expression,
            enabled: !_busy,
            onChanged:
                (_) => // 算式文字变化立即撤掉旧结果，重新求值后才可核对。
                    setState(() => _result = null),
            decoration: const InputDecoration(labelText: '本次算式'),
          ),
          TextButton(
            onPressed: _busy
                ? null
                : () => // 用户明确更新参数才重建输入框，不在每次敲字时丢失焦点。
                      setState(_rebuildInputs),
            child: const Text('更新参数'),
          ),
          DropdownButtonFormField<String>(
            initialValue: _angle,
            decoration: InputDecoration(
              labelText: _angle == null ? '旧单未保存角度，请明确选择' : '角度模式',
            ),
            items: const [
              DropdownMenuItem(value: 'degree', child: Text('角度制')),
              DropdownMenuItem(value: 'radian', child: Text('弧度制')),
            ],
            onChanged: _busy
                ? null
                : (value) => // 角度改变使旧结果失效，下一次必须按新模式求值。
                  setState(() {
                    _angle = value;
                    _result = null;
                  }),
          ),
          DropdownButtonFormField<int>(
            initialValue: _places ?? -1,
            decoration: const InputDecoration(labelText: '结果显示精度'),
            items: [
              const DropdownMenuItem(value: -1, child: Text('自动')),
              // 精度上限与原公式口径一致，不改变求值精度。
              for (var n = 0; n <= 12; n++)
                DropdownMenuItem(value: n, child: Text('$n位小数')),
            ],
            onChanged: _busy
                ? null
                : (value) => // 显示精度改变后清旧读数，防止收藏与当前精度不一致的文本。
                  setState(() {
                    _places = value == -1 ? null : value;
                    _result = null;
                  }),
          ),
          // 所有参数都从冻结算式生成，说明仅供参考不参与单位换算。
          for (final entry in _inputs.entries)
            TextField(
              key: ValueKey(entry.key),
              controller: entry.value,
              enabled: !_busy,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
                signed: true,
              ),
              onChanged:
                  (_) => // 任一参数改动都使旧结果失效，显示值必须对应当前输入。
                      setState(() => _result = null),
              decoration: InputDecoration(
                labelText:
                    '${entry.key} ${widget.original.units[entry.key] ?? ''}',
                helperText: widget.original.hints[entry.key],
              ),
            ),
          // 错误和结果互斥展示，不能误把旧结果当成修正后输入的结果。
          if (_error != null) Text(_error!),
          // 只展示本次成功求值的结果，失败时不保留过期读数。
          if (_result != null) SelectableText('本次结果：$_result'),
          Wrap(
            spacing: 8,
            children: [
              FilledButton(
                onPressed: _busy ? null : () => _calculate(),
                child: const Text('计算预览'),
              ),
              FilledButton.tonal(
                onPressed: _busy ? null : () => _calculate(save: true),
                child: const Text('计算并收藏新单'),
              ),
            ],
          ),
        ],
      ),
    ),
  );
}
