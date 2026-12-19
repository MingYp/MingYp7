// ─────────────────────────────────────────────────────────────
// 职责：命名公式收藏列表、保存当前算式、填写参数计算与编辑删除。
// 对外入口：showCalcFormulaPage；计算只调用纯求值器，不写计算历史。
// 取舍：公式按角度制求值（与命名公式的常规用途一致），参数只在本次使用填写；
//       页面返回结果文本供计算器显示，是否记入历史仍由用户按等号决定。
// ─────────────────────────────────────────────────────────────

import 'dart:async';

import 'package:flutter/material.dart';

import 'calc_expression.dart';
import 'calc_formula_domain.dart';
import 'calc_history_repository.dart';
import 'calc_saved_page.dart';

/// 打开公式收藏页；`currentExpression` 非空时提供“存为公式”入口。
Future<String?> showCalcFormulaPage(
  BuildContext context, {
  String? currentExpression,
}) => Navigator.of(context).push<String>(
  MaterialPageRoute<String>(
    builder: (_) => CalcFormulaPage(currentExpression: currentExpression),
  ),
);

/// 命名公式管理页；只读写公式表，不改变计算器当前输入。
class CalcFormulaPage extends StatefulWidget {
  /// 当前算式仅用于保存草稿，不自动写入收藏。
  const CalcFormulaPage({super.key, this.currentExpression});

  /// 传入时显示“存为公式”入口；为空表示只管理和调用已有公式。
  final String? currentExpression;

  /// 创建页面状态；公式列表与操作锁都活在下面那个 State 里。
  @override
  State<CalcFormulaPage> createState() => _CalcFormulaPageState();
}

// 公式页状态：收藏列表、读取错误与防重入锁，所有写入经仓库后统一刷新。
class _CalcFormulaPageState extends State<CalcFormulaPage> {
  List<CalcFormula> _formulas = const <CalcFormula>[];
  bool _loading = true;
  bool _busy = false;
  String? _error;

  /// 首帧后读取命名公式列表。
  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  /// 读取公式；失败保留旧列表并禁用写入口。
  Future<void> _load() async {
    if (!mounted) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final List<CalcFormula> formulas =
          await CalcHistoryRepository.listFormulas();
      if (!mounted) return;
      // 列表与加载标志同批发布，避免界面短暂显示新旧混合的收藏状态。
      setState(() {
        _formulas = formulas;
        _loading = false;
      });
    } catch (error) {
      // 失败时不把列表清空伪装成没有公式，显示错误供重试。
      if (mounted)
        setState(() {
          _loading = false;
          _error = '公式读取失败：$error';
        });
    }
  }

  /// 操作期间冻结按钮，避免连点产生重复收藏或重复删除。
  bool get _canAct => mounted && !_loading && !_busy && _error == null;

  /// 页面内提示；销毁后静默丢弃。
  void _message(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  /// 统一包住写操作：锁按钮、显示错误、成功后刷新列表。
  Future<void> _act(Future<void> Function() action, String success) async {
    if (!_canAct) return;
    setState(() => _busy = true);
    try {
      await action();
      if (mounted) _message(success);
      await _load();
    } catch (error) {
      // 失败保留原列表和输入，明确告诉用户尚未提交。
      if (mounted) _message('操作未完成：$error');
    } finally {
      // 无论结果如何都解锁，用户可重试或取消。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 保存当前算式；校验失败时错误留在弹窗，不写入公式表。
  Future<void> _saveCurrent() async {
    final String? expression = widget.currentExpression;
    // 没有算式时不显示入口，这里只做防御性复核。
    if (expression == null || expression.trim().isEmpty) return;
    final CalcFormulaInput? input = await showDialog<CalcFormulaInput>(
      context: context,
      builder: (_) => _FormulaEditor(expression: expression),
    );
    // 用户取消或页面销毁时不写库。
    if (!mounted || input == null) return;
    await _act(
      () => CalcHistoryRepository.addFormula(input),
      '公式已收藏；下次填写参数即可计算',
    );
  }

  /// 选择公式并填写参数；成功后把结果返回给调用方。
  Future<void> _useFormula(CalcFormula formula) async {
    final String? result = await showDialog<String>(
      context: context,
      builder: (_) => _ParameterDialog(formula: formula),
    );
    // 取消不修改计算器，也不退出公式列表，方便继续试另一条公式。
    if (!mounted || result == null) return;
    Navigator.of(context).pop(result);
  }

  /// 编辑已有公式；表达式与参数重新走统一校验。
  Future<void> _editFormula(CalcFormula formula) async {
    final CalcFormulaInput? input = await showDialog<CalcFormulaInput>(
      context: context,
      builder: (_) => _FormulaEditor(
        expression: formula.expression,
        originalName: formula.name,
        original: formula,
      ),
    );
    // 取消编辑或宿主销毁不提交，避免关闭窗口也改动收藏。
    if (!mounted || input == null) return;
    await _act(
      () => CalcHistoryRepository.updateFormula(formula.id, input),
      '公式已更新',
    );
  }

  /// 删除公式前确认，不影响历史与计算器当前输入。
  Future<void> _deleteFormula(CalcFormula formula) async {
    final bool? yes = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('删除收藏公式？'),
        content: Text('“${formula.name}”将从收藏中移除，已有计算历史不受影响。'),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (!mounted || yes != true) return;
    await _act(() => CalcHistoryRepository.deleteFormula(formula.id), '公式已删除');
  }

  /// 公式列表布局：保存入口 + 收藏卡片。
  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('公式收藏')),
    floatingActionButton: widget.currentExpression == null
        ? null
        : FloatingActionButton.extended(
            heroTag: 'calc-formula-save',
            onPressed: _canAct ? _saveCurrent : null,
            icon: const Icon(Icons.bookmark_add_outlined),
            label: const Text('存为公式'),
          ),
    body: ListView(
      padding: const EdgeInsets.all(12),
      children: <Widget>[
        // 说明参数来源和角度口径，避免用户误以为会自动记账或自动填值。
        const Card(
          child: Padding(
            padding: EdgeInsets.all(12),
            child: Text(
              '公式只保存算式与自定义参数，不保存参数值。下次打开时填写参数即可计算；'
              '命名公式按角度制取值，结果只在页面显示，是否写入历史仍由计算器的等号决定。',
            ),
          ),
        ),
        // 读取失败保留旧列表，但按钮禁用，直到重试成功。
        if (_error != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Row(
              children: <Widget>[
                Expanded(child: Text(_error!)),
                TextButton(
                  onPressed: _canAct ? null : _load,
                  child: const Text('重试'),
                ),
              ],
            ),
          ),
        if (_loading) const LinearProgressIndicator(),
        const SizedBox(height: 8),
        if (_formulas.isEmpty && !_loading)
          const Padding(
            padding: EdgeInsets.all(16),
            child: Text('暂无收藏。可把含参数的算式（如 pi*r^2）命名保存。'),
          ),
        // 每条公式独立卡片，点卡片进入参数填写，菜单负责编辑与删除。
        for (final CalcFormula formula in _formulas)
          Card(
            key: ValueKey<int>(formula.id),
            margin: const EdgeInsets.only(bottom: 8),
            child: ListTile(
              title: Text(formula.name),
              subtitle: Text(
                '${formula.expression}\n参数：${formula.variables.join('、')}',
              ),
              isThreeLine: true,
              onTap: _canAct ? () => _useFormula(formula) : null,
              trailing: PopupMenuButton<String>(
                enabled: _canAct,
                onSelected: (String action) {
                  // 编辑和删除共用操作锁，弹窗期间不会叠出第二个窗口。
                  if (action == 'edit')
                    unawaited(_editFormula(formula));
                  else
                    unawaited(_deleteFormula(formula));
                },
                itemBuilder: (_) => const <PopupMenuEntry<String>>[
                  PopupMenuItem<String>(value: 'edit', child: Text('编辑')),
                  PopupMenuItem<String>(value: 'delete', child: Text('删除')),
                ],
              ),
            ),
          ),
      ],
    ),
  );
}

// #region 弹窗
/// 公式保存/编辑弹窗；复用纯校验，返回可持久化的不可变输入。
class _FormulaEditor extends StatefulWidget {
  /// 编辑时传原名称，新增时留空。
  const _FormulaEditor({
    required this.expression,
    this.originalName,
    this.original,
  });
  final CalcFormula? original;

  /// 要收藏的算式，编辑时即原公式表达式。
  final String expression;

  /// 原名称，新增时为 null。
  final String? originalName;

  /// 创建编辑状态。
  @override
  State<_FormulaEditor> createState() => _FormulaEditorState();
}

// 公式编辑状态：只持有名称输入与校验错误，算式来自调用方且只读。
class _FormulaEditorState extends State<_FormulaEditor> {
  // 名称控制器随弹窗释放；算式只读展示，防止收藏时偷偷改掉参数。
  final TextEditingController _name = TextEditingController();
  String? _error;
  final Map<String, TextEditingController> _hints = {};
  final Map<String, TextEditingController> _units = {};
  List<String> _variables = <String>[];
  int? _decimals;

  /// 首帧填入原名称或空串。
  @override
  void initState() {
    super.initState();
    _name.text = widget.originalName ?? '';
    _decimals = widget.original?.decimalPlaces;
    // 元数据输入按实际参数建立，坏算式仍由保存时的统一规则说明原因。
    try {
      _variables = calcExpressionVariables(widget.expression);
      // 每个参数独立控制器，不持久化用户计算时的具体数值。
      for (final name in _variables) {
        _hints[name] = TextEditingController(
          text: widget.original?.hints[name] ?? '',
        );
        _units[name] = TextEditingController(
          text: widget.original?.units[name] ?? '',
        );
      }
    } // 坏表达式留在编辑器显示原因，不伪造空参数公式。
    on CalcException catch (error) {
      // 保留错误在编辑器，防止坏算式建立一份提示与参数不一致的收藏。
      _error = error.message;
    }
  }

  /// 释放输入控制器。
  @override
  void dispose() {
    _name.dispose();
    // 参数提示控制器与弹窗同寿命，关闭时逐个释放。
    for (final controller in <TextEditingController>[
      ..._hints.values,
      ..._units.values,
    ]) {
      controller.dispose();
    }
    super.dispose();
  }

  // 由统一校验工厂生成公式输入，错误留在弹窗里修正。
  void _submit() {
    // 名称与全部参数提示一起校验后返回，避免部分字段先保存。
    try {
      final CalcFormulaInput input = CalcFormulaInput.fromValues(
        name: _name.text,
        expression: widget.expression,
        hints: {
          // 参数说明按表达式顺序收集，提示控制器不能混到别的变量。
          for (final name in _variables) name: _hints[name]!.text,
        },
        units: {
          // 单位使用相同变量身份，避免只改标签却关联错参数。
          for (final name in _variables) name: _units[name]!.text,
        },
        decimalPlaces: _decimals,
      );
      Navigator.of(context).pop(input);
    } // 校验失败保留输入供修正，不让用户重填整份定义。
    on CalcFormulaValidationException catch (error) {
      // 不关闭弹窗，用户可直接改名或回去修改算式再试。
      setState(() => _error = error.message);
    }
  }

  /// 编辑弹窗布局。
  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.originalName == null ? '存为公式' : '编辑公式'),
    content: SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          TextField(
            controller: _name,
            decoration: InputDecoration(labelText: '公式名称', errorText: _error),
          ),
          const SizedBox(height: 8),
          // 算式只读，避免收藏时误改参数导致校验与列表不一致。
          SelectableText('算式：${widget.expression}'),
          const Text('单位仅作填写提示，不自动换算；显示位数不改变计算过程。'),
          DropdownButton<int>(
            value: _decimals ?? -1,
            isExpanded: true,
            items: <DropdownMenuItem<int>>[
              const DropdownMenuItem(value: -1, child: Text('结果精度：自动')),
              // 位数范围与纯模型一致，避免界面保存无法再次读取的定义。
              for (int n = 0; n <= 12; n++)
                DropdownMenuItem(value: n, child: Text('结果保留 $n 位小数')),
            ],
            onChanged: (value) {
              // 只更新本次草稿，按保存才提交公式定义。
              setState(() => _decimals = value == -1 ? null : value);
            },
          ),
          // 按公式出现顺序填写提示，不允许出现算式里没有的幽灵参数。
          for (final name in _variables) ...<Widget>[
            TextField(
              controller: _hints[name],
              decoration: InputDecoration(labelText: '$name 的说明（可选）'),
            ),
            TextField(
              controller: _units[name],
              decoration: InputDecoration(labelText: '$name 的单位（可选）'),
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
      FilledButton(onPressed: _submit, child: const Text('保存')),
    ],
  );
}

/// 参数填写弹窗；未填全不计算，结果由纯求值器给出。
class _ParameterDialog extends StatefulWidget {
  /// 参数输入框按公式保存的顺序生成。
  const _ParameterDialog({required this.formula});

  /// 要调用的命名公式。
  final CalcFormula formula;

  /// 创建参数输入状态。
  @override
  State<_ParameterDialog> createState() => _ParameterDialogState();
}

// 参数填写状态：按公式参数顺序保存输入控制器，全部填全才调用求值器。
class _ParameterDialogState extends State<_ParameterDialog> {
  // 每个参数一个控制器，按名字映射；关闭时逐个释放。
  final Map<String, TextEditingController> _inputs =
      <String, TextEditingController>{};
  String? _error;
  bool _savingCalculation = false;

  /// 首先为每个参数建立独立输入控制器。
  @override
  void initState() {
    super.initState();
    // 参数名由公式保存时冻结，重复名字已去重，映射不会互相覆盖。
    for (final String name in widget.formula.variables) {
      _inputs[name] = TextEditingController();
    }
  }

  /// 释放所有参数控制器。
  @override
  void dispose() {
    // 逐个释放，避免遗漏某个参数导致输入资源泄漏。
    for (final TextEditingController controller in _inputs.values) {
      controller.dispose();
    }
    super.dispose();
  }

  // 同一次参数快照求值后可主动收藏，普通计算仍只返回结果而不自动写历史或参数。
  Future<void> _calculate({bool save = false}) async {
    // 收藏表单或求值处理中不允许再次计算，避免参数与结果错配。
    if (_savingCalculation) return;
    final Map<String, double> variables = <String, double>{};
    // 所有参数都必须能解析为有限数字，空串不按 0 处理。
    for (final String name in widget.formula.variables) {
      final double? value = double.tryParse(_inputs[name]!.text.trim());
      // 空值与无穷值都拒绝求值，不能默认为零产生误导结果。
      if (value == null || !value.isFinite) {
        // 字段错误即时留在当前弹窗，已有参数输入保持不变。
        setState(() => _error = '参数 $name 需要填写有效数字');
        return;
      }
      variables[name] = value;
    }
    // 求值与收藏都基于同一份已冻结参数，等待表单期间禁止改动输入。
    setState(() => _savingCalculation = true);
    // 先计算有效结果再按用户选择收藏，计算或保存异常保留原参数表单。
    try {
      final double value = evaluateExpression(
        widget.formula.expression,
        variables: variables,
      );
      // 显示精度只格式化结果，收藏保留当时显示文本而不再次求值。
      final int? places = widget.formula.decimalPlaces;
      final String result = places == null
          ? formatCalcNumber(value)
          : value.toStringAsFixed(places);
      // 用户明确选择计算并收藏才保存参数值，取消收藏仍留在原参数表单。
      if (save) {
        final stored = await showSaveCalculation(
          context,
          expression: widget.formula.expression,
          result: result,
          initialTitle: widget.formula.name,
          inputValues: {
            // 原参数名和值同时冻结，后续复算不从显示标签猜测数值来源。
            for (final name in widget.formula.variables)
              name: _inputs[name]!.text.trim(),
          },
          units: widget.formula.units,
          hints: widget.formula.hints,
          angleMode: 'degree',
          decimalPlaces: widget.formula.decimalPlaces,
          parameters: {
            // 参数说明与单位留作当时快照，公式后来修改不影响旧计算单。
            for (final name in widget.formula.variables)
              '$name${(widget.formula.units[name] ?? '').isEmpty ? '' : '（${widget.formula.units[name]}）'}${(widget.formula.hints[name] ?? '').isEmpty ? '' : ' · ${widget.formula.hints[name]}'}':
                  _inputs[name]!.text.trim(),
          },
        );
        // 取消或路由销毁不返回计算器，也不伪报收藏成功。
        if (!mounted || stored != true) return;
      }
      // 普通计算与成功收藏均回填本次结果，原历史写入仍由等号动作决定。
      if (mounted) Navigator.of(context).pop(result);
    } // 定义域失败保留输入，用户可在同一窗口调整参数。
    on CalcException catch (error) {
      // 定义域或语法错误不关闭弹窗，用户可改参数后重试。
      if (mounted) setState(() => _error = error.message);
    } finally {
      // 取消收藏或求值失败都恢复原输入，成功返回后由路由正常释放控制器。
      if (mounted) setState(() => _savingCalculation = false);
    }
  }

  /// 参数输入布局。
  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_savingCalculation,
    child: AlertDialog(
      title: Text(widget.formula.name),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            // 展示原算式，让用户知道每个参数进入哪个位置。
            SelectableText(widget.formula.expression),
            const SizedBox(height: 8),
            // 按保存顺序生成输入框，不会因为 map 遍历顺序变化而换位置。
            for (final String name in widget.formula.variables)
              TextField(
                controller: _inputs[name],
                enabled: !_savingCalculation,
                keyboardType: TextInputType.number,
                decoration: InputDecoration(
                  labelText:
                      '参数 $name${(widget.formula.units[name] ?? '').isEmpty ? '' : '（${widget.formula.units[name]}）'}',
                  helperText: (widget.formula.hints[name] ?? '').isEmpty
                      ? null
                      : widget.formula.hints[name],
                  helperMaxLines: 3,
                ),
              ),
            // 只有实际失败才展示错误提示，不用占位文本干扰正常填写。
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
          onPressed: _savingCalculation ? null : () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        TextButton(
          onPressed: _savingCalculation ? null : () => _calculate(save: true),
          child: const Text('计算并收藏'),
        ),
        FilledButton(
          onPressed: _savingCalculation ? null : () => _calculate(),
          child: const Text('计算'),
        ),
      ],
    ),
  );
}
// #endregion
