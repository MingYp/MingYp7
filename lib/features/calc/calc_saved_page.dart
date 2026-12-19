// 职责：重要计算单主动收藏表单及独立回看/复制/删除；入口showSaveCalculation和CalcSavedPage。
// 取舍：计算单只保留用户确认的文本快照，不自动重算、不回写公式，也不参与最近100条历史裁剪。
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'calc_saved_domain.dart';
import 'calc_saved_repository.dart';
import 'calc_saved_manage.dart';

/// 冻结本次输入快照再打开收藏表单，取消不写入任何记录。
Future<bool?> showSaveCalculation(
  BuildContext context, {
  required String expression,
  required String result,
  Map<String, String> parameters = const {},
  String initialTitle = '',
  String initialNote = '',
  String group = '',
  Map<String, String> inputValues = const {},
  Map<String, String> units = const {},
  Map<String, String> hints = const {},
  String? angleMode,
  int? decimalPlaces,
}) => showDialog<bool>(
  context: context,
  barrierDismissible: false,
  builder: (_) => _SaveCalculationDialog(
    expression: expression,
    result: result,
    parameters: Map.unmodifiable(parameters),
    initialTitle: initialTitle,
    initialNote: initialNote,
    group: group,
    inputValues: inputValues,
    units: units,
    hints: hints,
    angleMode: angleMode,
    decimalPlaces: decimalPlaces,
  ),
);

/// 收藏名称与用途由独立State持有，写入失败保留表单供修正。
class _SaveCalculationDialog extends StatefulWidget {
  /// 算式、参数与结果仅供核对，用户在这里不能修改成另一份计算。
  const _SaveCalculationDialog({
    required this.expression,
    required this.result,
    required this.parameters,
    required this.initialTitle,
    required this.initialNote,
    required this.group,
    required this.inputValues,
    required this.units,
    required this.hints,
    required this.angleMode,
    required this.decimalPlaces,
  });
  final String expression, result, initialTitle, initialNote;
  final Map<String, String> parameters;
  final String group;
  final Map<String, String> inputValues, units, hints;
  final String? angleMode;
  final int? decimalPlaces;

  /// 控制器在路由真正卸载时释放，避免关闭动画期间访问已销毁输入对象。
  @override
  State<_SaveCalculationDialog> createState() => _SaveCalculationDialogState();
}

class _SaveCalculationDialogState extends State<_SaveCalculationDialog> {
  late final _title = TextEditingController(text: widget.initialTitle);
  late final _note = TextEditingController(text: widget.initialNote);
  bool _saving = false;
  String? _error;

  /// 只有真正写入后才关闭；公式参数仍保留在调用方用于取消后继续调整。
  Future<void> _save() async {
    // 防止相同计算因连点重复收藏，提交过程中不允许退出表单。
    if (_saving) return;
    // 提交收藏时同时清除旧错误并冻结表单，失败后仍保留名称与用途输入。
    setState(() {
      _saving = true;
      _error = null;
    });
    // 仓库提交成功才关闭表单，写入失败留在原地供修正和重试。
    try {
      await CalcSavedRepository.add(
        title: _title.text,
        expression: widget.expression,
        result: widget.result,
        parameters: widget.parameters,
        note: _note.text,
        group: widget.group,
        inputValues: widget.inputValues,
        units: widget.units,
        hints: widget.hints,
        angleMode: widget.angleMode,
        decimalPlaces: widget.decimalPlaces,
      );
      // 页面仍在才返回成功，调用方据此决定是否回填结果。
      if (mounted) Navigator.pop(context, true);
    } catch (error) {
      // 错误留在原表单，不清除用户刚输入的名称和用途。
      if (mounted) setState(() => _error = '计算单未收藏：$error');
    } finally {
      // 失败允许修正，成功正在退场也不再提交第二次。
      if (mounted) setState(() => _saving = false);
    }
  }

  /// 输入控制器只属于这一次收藏表单。
  @override
  void dispose() {
    _title.dispose();
    _note.dispose();
    super.dispose();
  }

  /// 完整快照支持滚动核对，收藏和取消按钮在提交时同步禁用。
  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_saving,
    child: AlertDialog(
      title: const Text('收藏重要计算单'),
      content: SizedBox(
        width: 440,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TextField(
                controller: _title,
                enabled: !_saving,
                decoration: const InputDecoration(labelText: '计算单名称'),
              ),
              SelectableText('算式：${widget.expression}'),
              // 参数保留实际输入及单位说明，不在此表单偷偷做单位换算。
              for (final entry in widget.parameters.entries)
                SelectableText('${entry.key} = ${entry.value}'),
              SelectableText('结果：${widget.result}'),
              TextField(
                controller: _note,
                enabled: !_saving,
                minLines: 2,
                maxLines: 6,
                decoration: const InputDecoration(labelText: '用途（可选）'),
              ),
              const Text('独立收藏，不随最近100条历史裁剪；不会改变原公式。'),
              // 错误持续显示在输入附近，避免用户把未收藏的表单当作已提交。
              if (_error != null) Text(_error!),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _saving ? null : () => Navigator.pop(context, false),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: _saving ? null : _save,
          child: const Text('收藏计算单'),
        ),
      ],
    ),
  );
}

/// 主动收藏的记录长期保留，用户逐份确认删除，不做自动裁剪。
class CalcSavedPage extends StatefulWidget {
  /// 读取独立计算单表，不要求历史仍在或公式定义仍存在。
  const CalcSavedPage({super.key, this.initialId});
  final int? initialId;

  /// 分页、读取失败与删除互斥只属于当前列表会话。
  @override
  State<CalcSavedPage> createState() => _CalcSavedPageState();
}

class _CalcSavedPageState extends State<CalcSavedPage> {
  List<CalcSavedCalculation> _items = const [];
  final _search = TextEditingController();
  List<String> _groups = const [];
  String? _group;
  bool _busy = false, _more = true;
  String? _error;
  late int? _focusId = widget.initialId;
  String _submittedQuery = '';

  /// 页面进入后才读取收藏，不给普通计算首次进入增加数据库工作量。
  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  /// 搜索仅在显式提交时读取，离页释放输入资源不保留私人查询。
  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  /// 分页读取失败保留旧结果，明确首批数量不代表收藏上限。
  Future<void> _load({bool append = false}) async {
    // 同一列表只处理一个平台请求，避免追加与删除交错重复分页。
    if (_busy) return;
    // 分页请求开始统一进入忙碌态，清除旧错误后再等待完整批次。
    setState(() {
      _busy = true;
      _error = null;
    });
    // 读取成功与失败分别处理，旧条目保留可查看，不能把异常显示成没有收藏。
    try {
      // 追加必须沿用已经提交的关键词，输入框未提交的变化不能混入下一页。
      if (!append) _submittedQuery = _search.text;
      final focused = _focusId == null
          ? null
          : await CalcSavedRepository.get(_focusId!);
      final items = _focusId != null
          ? <CalcSavedCalculation>[
              // 指定身份消失时保留明确空态，不以其他同名计算单补位。
              if (focused != null) focused,
            ]
          : await CalcSavedRepository.list(
              offset: append ? _items.length : 0,
              query: _submittedQuery,
              group: _group,
            );
      final groups = await CalcSavedRepository.groups();
      // 路由销毁后不发布旧数据库结果。
      if (mounted)
        // 一批结果与是否还有下一页同时发布，分页按钮不会基于新旧混合状态判断。
        setState(() {
          _items = append ? [..._items, ...items] : items;
          _more = _focusId == null && items.length == 100;
          _groups = groups;
        });
    } catch (_) {
      // 读取错误不显示为没有收藏，用户可明确刷新重试。
      if (mounted) setState(() => _error = '收藏读取失败，请刷新重试。');
    } finally {
      // 失败仍释放刷新资格，写入口继续检查错误状态。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 剪贴板操作必须由用户点击触发，失败不改变任何收藏内容。
  Future<void> _copy(CalcSavedCalculation item) async {
    try {
      await Clipboard.setData(ClipboardData(text: item.copyText));
      // 仅当前路由还在时反馈复制完成。
      if (mounted)
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('完整计算单已复制')));
    } catch (_) {
      // 系统剪贴板异常不会影响收藏的持久内容。
      if (mounted)
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('复制未完成，请重试')));
    }
  }

  /// 删除确认明确仅作用于此计算单，原公式和计算历史均保持独立。
  Future<void> _delete(CalcSavedCalculation item) async {
    // 错误或忙碌时不提交旧身份，避免用户重复确认不同记录。
    if (_busy || _error != null) return;
    // 从删除确认起独占列表，避免确认期间被另一笔删除或分页改变目标。
    setState(() => _busy = true);
    // 确认、删除和错误反馈属于同一操作，失败保留原条目以便重新核对。
    try {
      final yes = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('删除此计算单？'),
          content: Text('“${item.title}”将永久移除。原公式、普通历史和当前计算器输入保留。'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('保留'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('删除此计算单'),
            ),
          ],
        ),
      );
      // 只有明确确认才删除，取消不清理任何内容。
      if (yes != true || !mounted) return;
      await CalcSavedRepository.delete(item.id);
      // 提交完成后立即移除该身份，后续分页刷新不会让用户重复删除。
      if (mounted) {
        // 删除后从第一页重查，防止旧offset跳过下一页记录。
        setState(() => _busy = false);
        await _load();
      }
    } catch (_) {
      // 删除未完成时保留原行供刷新，不虚报成功。
      if (mounted)
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('删除未完成，请刷新重试')));
    } finally {
      // 对话框退出、提交失败和成功都释放列表锁。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 元数据与置顶沿用同一操作锁，提交后重查排序及分组而不改原计算快照。
  Future<void> _manage(CalcSavedCalculation item, {bool pin = false}) async {
    // 列表未成功读取或已有操作时，不提交不完整旧状态。
    if (_busy || _error != null) return;
    // 编辑确认期间冻结筛选和分页，目标始终是这份计算单的真实身份。
    setState(() => _busy = true);
    try {
      // 置顶直接只改组织信息；其余字段由独立弹窗保留输入及失败原因。
      if (pin) {
        await CalcSavedRepository.organize(
          item.id,
          title: item.title,
          note: item.note,
          group: item.group,
          pinned: !item.pinned,
        );
      } else // 普通整理进入独立表单，不能顺带翻转置顶状态。
      {
        await showCalcSavedMetadata(context, item, _groups);
      }
      // 释放本次写锁后以最新排序重读，不能将已置顶项目留在旧页位置。
      if (mounted) {
        // 写入完成先释放当前锁再刷新，避免重查被自身锁挡住。
        setState(() => _busy = false);
        await _load();
      }
    } catch (error) {
      // 写入错误持续可见，已有完整快照仍保留以便用户核对。
      if (mounted) setState(() => _error = '整理未完成：$error');
    } finally {
      // 关闭弹窗或异常都允许刷新恢复，不永久锁住资料库。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 复算进入独立页面，新计算单由用户再次收藏，旧结果不会被覆盖。
  Future<void> _reuse(CalcSavedCalculation item) async {
    // 防止连点叠出多个复算表单，返回前保留当前查询与滚动。
    if (_busy) return;
    // 复算路由独占列表，连点不生成多个相互混淆的新单表单。
    setState(() => _busy = true);
    // 完整等待复算页面返回，再重新读取可能新增的收藏。
    try {
      await Navigator.of(context).push<void>(
        MaterialPageRoute(builder: (_) => CalcSavedReusePage(original: item)),
      );
      // 新收藏可能进入当前分组，返回后重新读取而不假定一定有新数据。
      if (mounted) {
        // 解除复算导航互斥后刷新，原单快照继续保留。
        setState(() => _busy = false);
        await _load();
      }
    } finally {
      // 返回或导航异常均释放只属于本页的操作锁。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 每份计算单展示完整参数、结果及用途，复制和删除是独立按钮。
  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_busy,
    child: Scaffold(
      appBar: AppBar(
        title: const Text('重要计算单'),
        actions: [
          IconButton(
            onPressed: _busy ? null : () => _load(),
            tooltip: '刷新',
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: ListView(
        children: [
          Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              children: [
                TextField(
                  controller: _search,
                  enabled: !_busy,
                  onSubmitted: (_) {
                    _focusId = null;
                    _load();
                  },
                  decoration: InputDecoration(
                    labelText: '搜索名称、用途、算式或参数',
                    suffixIcon: IconButton(
                      onPressed: _busy
                          ? null
                          : () {
                              _focusId = null;
                              _load();
                            },
                      icon: const Icon(Icons.search),
                    ),
                  ),
                ),
                DropdownButtonFormField<String>(
                  key: ValueKey(_group),
                  initialValue: _group ?? '\u0000all',
                  isExpanded: true,
                  decoration: const InputDecoration(labelText: '计算单分组'),
                  items: [
                    const DropdownMenuItem(
                      value: '\u0000all',
                      child: Text('全部分组'),
                    ),
                    const DropdownMenuItem(value: '', child: Text('未分组')),
                    // 原分组被清空后仍保留筛选占位，避免自动把范围改成其他组。
                    if (_group != null &&
                        _group!.isNotEmpty &&
                        !_groups.contains(_group))
                      DropdownMenuItem(
                        value: _group,
                        child: Text('$_group（暂无记录）'),
                      ),
                    // 每个分组按原文字查询，不以排序下标作为身份。
                    for (final group in _groups)
                      DropdownMenuItem(value: group, child: Text(group)),
                  ],
                  onChanged: _busy
                      ? null
                      : (value) {
                          // 切组先更新明确范围，再从第一页重读，原数据不发生移动。
                          setState(() {
                            _focusId = null;
                            _group = value == '\u0000all' ? null : value;
                          });
                          unawaited(_load());
                        },
                ),
                // 统一搜索只读一份主键时提供明确退出该范围的入口，刷新仍保留所选身份。
                if (_focusId != null)
                  TextButton(
                    onPressed: _busy
                        ? null
                        : () {
                            _focusId = null;
                            _load();
                          },
                    child: const Text('查看全部计算单'),
                  ),
                // 明确展示已提交关键词，未提交输入不能冒充当前结果条件。
                if (_submittedQuery.isNotEmpty) Text('结果关键词：$_submittedQuery'),
              ],
            ),
          ),
          // 忙碌进度说明正在读取或提交，所有写入按钮沿用同一锁。
          if (_busy) const LinearProgressIndicator(),
          // 读取错误单独展示，已有收藏不因一次错误从界面消失。
          if (_error != null)
            Padding(padding: const EdgeInsets.all(16), child: Text(_error!)),
          // 只有本次读取成功且为空才显示引导，避免把数据库错误解释成没有收藏。
          if (!_busy && _error == null && _items.isEmpty)
            const Padding(
              padding: EdgeInsets.all(24),
              child: Text('暂无计算单。可从计算历史收藏，或在公式参数页选择“计算并收藏”。'),
            ),
          // 逐份展示完整快照，复制和删除各自按真实收藏身份操作。
          for (final item in _items)
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '${item.pinned ? '已置顶 · ' : ''}${item.group.isEmpty ? '未分组' : item.group}',
                    ),
                    SelectableText(item.copyText),
                    Text(
                      '收藏时间：${DateTime.fromMillisecondsSinceEpoch(item.createdAt).toLocal()}',
                    ),
                    Wrap(
                      alignment: WrapAlignment.end,
                      children: [
                        TextButton(
                          onPressed: _busy || _error != null
                              ? null
                              : () => _manage(item, pin: true),
                          child: Text(item.pinned ? '取消置顶' : '置顶'),
                        ),
                        TextButton(
                          onPressed: _busy || _error != null
                              ? null
                              : () => _manage(item),
                          child: const Text('整理'),
                        ),
                        TextButton(
                          onPressed: _busy || _error != null
                              ? null
                              : () => _reuse(item),
                          child: const Text('复算新单'),
                        ),
                        TextButton.icon(
                          onPressed: _busy ? null : () => _copy(item),
                          icon: const Icon(Icons.copy),
                          label: const Text('复制'),
                        ),
                        TextButton.icon(
                          onPressed: _busy || _error != null
                              ? null
                              : () => _delete(item),
                          icon: const Icon(Icons.delete_outline),
                          label: const Text('删除'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          // 分批读取和保留数量分开，超过100份仍可继续查看。
          if (_more && _items.isNotEmpty)
            TextButton(
              onPressed: _busy ? null : () => _load(append: true),
              child: const Text('加载更多计算单'),
            ),
        ],
      ),
    ),
  );
}
