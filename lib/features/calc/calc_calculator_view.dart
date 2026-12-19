// 职责：计算器算式选区编辑、自带键盘、科学模式、结果复制与历史回填。
// 对外入口：CalcCalculatorView；公式仍只交给纯求值器，按等号才计算。
// 取舍：算式栏横向滚动并允许定位光标，不唤起系统键盘；按数字开新式、运算符接结果。
//       在同一计算工具内切换分页保留输入，剪贴板操作必须由用户明确点击触发。

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'calc_edit_domain.dart';
import 'calc_expression.dart';
import 'calc_formula_page.dart';
import 'calc_history_domain.dart';
import 'calc_history_page.dart';
import 'calc_history_repository.dart';

// #region 按键与入口
// 按键定义保持固定，函数键与普通数字只在输入语义上区分。
enum _KeyKind { digit, operator, function, clear, backspace, equals }

typedef _Key = (String, String, _KeyKind);

/// 计算器分页；输入在本页会话保留，只有成功计算的历史落库。
class CalcCalculatorView extends StatefulWidget {
  /// 沿用原分页入口，不要求调用方传入表达式或外部控制器。
  const CalcCalculatorView({super.key});

  /// 状态由当前分页持有，其他工具不能覆盖输入。
  @override
  State<CalcCalculatorView> createState() => _CalcCalculatorViewState();
}
// #endregion

// #region 输入与结果
/// 控制器唯一持有算式及选区，键盘、粘贴和历史回填使用同一编辑结果。
class _CalcCalculatorViewState extends State<CalcCalculatorView>
    with AutomaticKeepAliveClientMixin<CalcCalculatorView> {
  final TextEditingController _input = TextEditingController();
  String _result = '';
  String? _error;
  bool _scientific = false;
  CalcAngleMode _angle = CalcAngleMode.degree;
  bool _justEvaluated = false;

  /// 切换计算分页不销毁当前输入，退出整个工具后仍自然释放。
  @override
  bool get wantKeepAlive => true;

  /// 输入控制器只属于本页，关闭整个工具后释放资源。
  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  /// 用纯层结果一次更新文本与选区，下一键在新光标处继续输入。
  void _applyEdit(CalcExpressionEdit edit) {
    // 文本变化使旧结果失效，避免错误地把上一次结果关联到新算式。
    setState(() {
      _input.value = TextEditingValue(
        text: edit.text,
        selection: TextSelection.collapsed(offset: edit.cursor),
      );
      _result = '';
      _error = null;
      _justEvaluated = false;
    });
  }

  /// 选区内替换、光标处插入；刚求值后的数字与运算符沿用原连续计算约定。
  void _append(String text) {
    // 只有尚未主动定位编辑时才使用连续计算语义。
    if (_justEvaluated) {
      final bool continues = _isOperator(text) && _result.isNotEmpty;
      final String next = continues ? '$_result$text' : text;
      _applyEdit(CalcExpressionEdit(next, next.length));
      return;
    }
    final TextSelection selection = _input.selection;
    _applyEdit(
      replaceCalcSelection(
        _input.text,
        text,
        selection.baseOffset,
        selection.extentOffset,
      ),
    );
  }

  /// 这些运算符在等号之后继续上一次结果，数字和函数则新开一式。
  bool _isOperator(String text) => const <String>{
    '+',
    '-',
    '*',
    '/',
    '%',
    '^',
    '×',
    '÷',
    '−',
  }.contains(text);

  /// 清空算式和结果，并把光标放到起点，避免残留越界选区。
  void _clear() => _applyEdit(const CalcExpressionEdit('', 0));

  /// 优先删除选区，否则删除光标前字符；未主动编辑的等号结果仍按原规则清空。
  void _backspace() {
    // 刚算完直接退格保持旧行为，点击算式定位后才进入局部修改。
    if (_justEvaluated) {
      _clear();
      return;
    }
    _applyEdit(
      deleteCalcSelection(
        _input.text,
        _input.selection.baseOffset,
        _input.selection.extentOffset,
      ),
    );
  }

  /// 只在完整输入后按等号求值，失败保留原文及光标供用户修正。
  void _equals() {
    // 重复等号不产生重复历史，空输入也不伪造一条零结果。
    if (_justEvaluated || _input.text.trim().isEmpty) return;
    // 求值失败只更新错误区，不触碰原算式和当前选区。
    try {
      final String expression = _input.text;
      final String result = formatCalcNumber(
        evaluateExpression(expression, angle: _angle),
      );
      // 求值成功后才进入连续计算状态，历史写入不阻塞下一次按键。
      setState(() {
        _result = result;
        _error = null;
        _justEvaluated = true;
      });
      unawaited(_record(expression, result));
    } on CalcException catch (error) {
      // 保留错误算式，不把半成品写入历史。
      setState(() {
        _error = error.message;
        _result = '';
        _justEvaluated = false;
      });
    }
  }

  /// 历史只是辅助记录，写入失败不阻断本次已经算出的有效结果。
  Future<void> _record(String expression, String result) async {
    try {
      await CalcHistoryRepository.add(expression: expression, result: result);
    } catch (_) {
      // 沿用原策略：不让历史存储故障打断连续计算。
    }
  }

  /// 读取剪贴板由明确点击触发，原文替换选区；不会在打开计算器时自动读取。
  Future<void> _pasteExpression() async {
    final TextEditingValue before = _input.value;
    try {
      final ClipboardData? clipboard = await Clipboard.getData(
        Clipboard.kTextPlain,
      );
      // 等待剪贴板期间有新输入或新选区时不覆盖，避免迟到粘贴破坏用户操作。
      if (!mounted || clipboard?.text == null || _input.value != before) return;
      _append(clipboard!.text!);
    } catch (_) {
      // 读取失败保留原文，明确告知本次没有完成粘贴。
      if (mounted) _message('读取剪贴板失败，原算式保持不变');
    }
  }

  /// 只复制当前成功结果，报错或还没计算时按钮禁用。
  Future<void> _copyResult() async {
    final String result = _result;
    // 不把输入提示或错误文字复制成计算结果。
    if (result.isEmpty) return;
    try {
      await Clipboard.setData(ClipboardData(text: result));
      if (mounted) _message('已复制结果');
    } catch (_) {
      // 复制失败只提示，不清掉可继续使用的结果。
      if (mounted) _message('复制失败，请重试');
    }
  }

  /// 替换过期提示，计算操作频繁时不积压多条已失效反馈。
  void _message(String text) => ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(text)));

  /// 历史回填保留原算式，光标放末尾，用户也可以再点任意位置修改。
  Future<void> _openHistory() async {
    final CalcHistoryEntry? entry = await Navigator.of(context)
        .push<CalcHistoryEntry>(
          MaterialPageRoute<CalcHistoryEntry>(
            builder: (_) => const CalcHistoryPage(),
          ),
        );
    // 取消或路由销毁不改变当前输入。
    if (!mounted || entry == null) return;
    _applyEdit(CalcExpressionEdit(entry.expression, entry.expression.length));
    // 回填结果供直接复制，但不冒充本次新求值或重复记一条历史。
    setState(() => _result = entry.result);
  }

  /// 切换角度制后旧结果不再代表新模式，清掉结果但保留待重算的算式。
  void _changeAngle(Set<CalcAngleMode> selection) {
    setState(() {
      _angle = selection.first;
      _result = '';
      _error = null;
      _justEvaluated = false;
    });
  }

  /// 打开命名公式：可收藏当前算式，也可填参数计算后回填结果。
  Future<void> _openFormulas() async {
    // 收藏时把当前输入快照交给公式页，不在这里改算式或写历史。
    final String? result = await showCalcFormulaPage(
      context,
      currentExpression: _input.text.trim().isEmpty ? null : _input.text,
    );
    // 取消不改变计算器；有结果只作为可复制读数展示，不冒充本次等号求值。
    if (!mounted || result == null) return;
    setState(() {
      _result = result;
      _error = null;
      _justEvaluated = false;
    });
  }
  // #endregion

  // #region 适配布局
  /// 显示与设置按可用高度分配，自带键盘吸收余下空间，等号始终在右下角。
  @override
  Widget build(BuildContext context) {
    super.build(context);
    final ThemeData theme = Theme.of(context);
    // 显示区与设置区按可用高度封顶，自带键盘独占剩余空间，避免挤出等号。
    return SafeArea(
      top: false,
      child: LayoutBuilder(
        builder: (BuildContext context, BoxConstraints limits) {
          final double displayHeight = (limits.maxHeight * 0.24).clamp(
            0.0,
            124.0,
          );
          final double settingsHeight = (limits.maxHeight * 0.14).clamp(
            0.0,
            MediaQuery.textScalerOf(context).scale(20) + 24,
          );
          final double gap = limits.maxHeight < 180 ? 0 : 6;
          // 窄屏时设置行允许横向滚动，短窗口收紧间距给键盘留下可点高度。
          return Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Column(
              children: <Widget>[
                SizedBox(height: displayHeight, child: _display(theme)),
                SizedBox(height: gap),
                // 只缩放设置行高度，不压缩字号到难辨认；正文算式独立横向滚动。
                SizedBox(
                  height: settingsHeight,
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: _settings(theme),
                    ),
                  ),
                ),
                SizedBox(height: gap),
                // 键盘使用 Expanded 填满余下高度，整页本身不滚动。
                Expanded(child: _keypad()),
              ],
            ),
          );
        },
      ),
    );
  }

  /// 算式使用单行文本控件横向滚动，保留可读字号，不再整体缩成难辨认的小字。
  Widget _display(ThemeData theme) => Card(
    margin: EdgeInsets.zero,
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
      child: Column(
        children: <Widget>[
          Expanded(
            child: TextField(
              controller: _input,
              readOnly: true,
              showCursor: true,
              keyboardType: TextInputType.none,
              maxLines: 1,
              // 点算式表示主动定位修改，下一次按键遵循当前选区而不是等号续算规则。
              onTap: () => setState(() => _justEvaluated = false),
              textAlign: TextAlign.right,
              style: theme.textTheme.headlineSmall,
              decoration: const InputDecoration(
                hintText: '0',
                border: InputBorder.none,
                filled: false,
                isDense: true,
                contentPadding: EdgeInsets.zero,
              ),
            ),
          ),
          Expanded(
            child: Align(
              alignment: Alignment.centerRight,
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Text(
                  _error ?? (_result.isEmpty ? '点算式可定位修改' : '= $_result'),
                  style: theme.textTheme.titleMedium?.copyWith(
                    color: _error == null
                        ? theme.colorScheme.primary
                        : theme.colorScheme.error,
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    ),
  );

  /// 模式、粘贴、复制与历史横向排列，短窗口不因多行设置把键盘挤走。
  Widget _settings(ThemeData theme) => Row(
    children: <Widget>[
      FilterChip(
        selected: _scientific,
        label: const Text('科学函数'),
        showCheckmark: false,
        onSelected: (bool value) => setState(() => _scientific = value),
      ),
      const SizedBox(width: 8),
      SegmentedButton<CalcAngleMode>(
        segments: const <ButtonSegment<CalcAngleMode>>[
          ButtonSegment(value: CalcAngleMode.degree, label: Text('角度')),
          ButtonSegment(value: CalcAngleMode.radian, label: Text('弧度')),
        ],
        selected: <CalcAngleMode>{_angle},
        onSelectionChanged: _changeAngle,
      ),
      IconButton(
        tooltip: '粘贴算式到光标处',
        onPressed: _pasteExpression,
        icon: const Icon(Icons.content_paste),
      ),
      IconButton(
        tooltip: '复制结果',
        onPressed: _result.isEmpty ? null : _copyResult,
        icon: const Icon(Icons.copy),
      ),
      TextButton.icon(
        onPressed: _openHistory,
        icon: const Icon(Icons.history, size: 18),
        label: const Text('历史'),
      ),
      // 公式收藏按钮常驻，不依赖当前是否有有效算式；无算式时只管理已有收藏。
      TextButton.icon(
        onPressed: _openFormulas,
        icon: const Icon(Icons.bookmarks_outlined, size: 18),
        label: const Text('公式'),
      ),
    ],
  );
  // #endregion

  // #region 键盘
  // 行清单按当前模式拼：科学模式多两行，其余固定；每行等分剩余高度。
  List<List<_Key>> get _rows => <List<_Key>>[
    // 科学计算模式额外在最上方加两行：三角函数与指数对数/幂。
    if (_scientific) ...<List<_Key>>[
      const <_Key>[
        ('sin', 'sin(', _KeyKind.function),
        ('cos', 'cos(', _KeyKind.function),
        ('tan', 'tan(', _KeyKind.function),
        ('√', 'sqrt(', _KeyKind.function),
      ],
      const <_Key>[
        ('exp', 'exp(', _KeyKind.function),
        ('ln', 'ln(', _KeyKind.function),
        ('log', 'log(', _KeyKind.function),
        ('^', '^', _KeyKind.function),
      ],
    ],
    // 功能行：清空、退格、左右括号。
    const <_Key>[
      ('C', '', _KeyKind.clear),
      ('⌫', '', _KeyKind.backspace),
      ('(', '(', _KeyKind.function),
      (')', ')', _KeyKind.function),
    ],
    // 常数与符号行：自然常数 e、圆周率 π、阶乘、百分号。
    const <_Key>[
      ('e', 'e', _KeyKind.function),
      ('π', 'π', _KeyKind.function),
      ('!', '!', _KeyKind.function),
      ('%', '%', _KeyKind.operator),
    ],
    // 数字区前三行：7-9、4-6、1-3，每行右侧一个运算符。
    const <_Key>[
      ('7', '7', _KeyKind.digit),
      ('8', '8', _KeyKind.digit),
      ('9', '9', _KeyKind.digit),
      ('÷', '÷', _KeyKind.operator),
    ],
    const <_Key>[
      ('4', '4', _KeyKind.digit),
      ('5', '5', _KeyKind.digit),
      ('6', '6', _KeyKind.digit),
      ('×', '×', _KeyKind.operator),
    ],
    const <_Key>[
      ('1', '1', _KeyKind.digit),
      ('2', '2', _KeyKind.digit),
      ('3', '3', _KeyKind.digit),
      ('−', '−', _KeyKind.operator),
    ],
    // 末行固定以等号收尾：等号在右下角，符合常见计算器的肌肉记忆。
    const <_Key>[
      ('0', '0', _KeyKind.digit),
      ('.', '.', _KeyKind.digit),
      ('+', '+', _KeyKind.operator),
      ('=', '', _KeyKind.equals),
    ],
  ];

  // 键盘：每一行按行数等分高度，行宽由 Expanded 均分，整体铺满显示区以下的空间。
  Widget _keypad() {
    final List<List<_Key>> rows = _rows;
    return Column(
      children: <Widget>[
        for (int index = 0; index < rows.length; index++) ...<Widget>[
          if (index > 0) const SizedBox(height: 6),
          Expanded(child: _keyRow(rows[index])),
        ],
      ],
    );
  }

  // 一行四个等宽按键；stretch 让按钮撑满该行分到的高度。
  Widget _keyRow(List<_Key> keys) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        for (int index = 0; index < keys.length; index++) ...<Widget>[
          if (index > 0) const SizedBox(width: 8),
          Expanded(child: _buildKey(keys[index])),
        ],
      ],
    );
  }

  /// 构造一个按键：按类型分派到清空、删除、求值或追加文本。
  ///
  /// 按键是常量定义（标签、输入文本、类型），这里只负责渲染与绑定动作，
  /// 新增按键只要在常量表里加一行即可。
  Widget _buildKey(_Key key) {
    final (String label, String text, _KeyKind kind) = key;
    final VoidCallback onPressed = switch (kind) {
      _KeyKind.clear => _clear,
      _KeyKind.backspace => _backspace,
      _KeyKind.equals => _equals,
      _ => () => _append(text),
    };
    // 等号是主操作，用实心按钮；其余用淡色底，视觉上一眼分得清。
    final Widget child = FittedBox(
      fit: BoxFit.scaleDown,
      child: Text(
        label,
        style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w600),
      ),
    );
    // 去掉默认最小尺寸与内边距，让按钮完全由 Expanded 决定大小。
    final ButtonStyle style = FilledButton.styleFrom(
      padding: EdgeInsets.zero,
      minimumSize: Size.zero,
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    );
    return kind == _KeyKind.equals
        ? FilledButton(onPressed: onPressed, style: style, child: child)
        : FilledButton.tonal(onPressed: onPressed, style: style, child: child);
  }
  // #endregion
}
// #endregion
