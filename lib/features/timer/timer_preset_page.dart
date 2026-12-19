// ─────────────────────────────────────────────────────────────
// 文件：lib/features/timer/timer_preset_page.dart
// 职责：倒计时预设列表及精确到秒的新增/编辑/删除，不启动计时引擎。
// 对外入口：TimerPresetPage，由倒计时标签的“管理预设”入口打开。
// 取舍：定义读写直接走主引擎仓库；读失败禁写且可重试，写入和弹窗防重入。
//       编辑错误保留输入，提交期间禁止退出；提交成功但刷新失败明确区分。
//       修改/删除只改预设定义，已经启动的倒计时保留自己的名称和时长快照。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import 'countdown_duration_fields.dart';
import 'timer_preset_domain.dart';
import 'timer_preset_repository.dart';

// #region 预设列表与管理入口
/// 主应用中的预设管理页；不依赖 TimerClient 或后台控制器。
class TimerPresetPage extends StatefulWidget {
  /// 原倒计时页导航到此独立页面，退出后由来源页重读最新预设。
  const TimerPresetPage({super.key});

  /// 创建预设管理页状态；列表快照与写锁都活在下面那个 State 里。
  @override
  State<TimerPresetPage> createState() => _TimerPresetPageState();
}

// 列表读状态和整个编辑/删除流程的写锁分开，失败不能把旧列表当成最新数据。
/// 倒计时预设管理页的状态：读取、新增、修改、删除。
///
/// 一个容易忽略的规则：读取失败时**隐藏所有写入口**，
/// 用户必须明确重试成功后才能继续写——否则会在过期列表上改名或删除。
class _TimerPresetPageState extends State<TimerPresetPage> {
  // 预设列表快照与读取状态。
  List<TimerPreset> _presets = const <TimerPreset>[];
  bool _loading = true;
  bool _busy = false;
  String? _error;

  /// 是否允许写：不在读取、不在执行、且没有读取错误。
  bool get _canWrite => !_loading && !_busy && _error == null;

  /// 首帧后读取一次预设列表。
  @override
  void initState() {
    super.initState();
    _reload();
  }

  // 不清空旧内存记录，但读失败隐藏操作入口，用户明确重试后才恢复写入。
  /// 重新读取预设列表；`afterWrite` 表示这是一次写入成功后的刷新。
  ///
  /// 这个参数决定失败时的措辞：写入后的刷新失败必须说「更改已保存，但刷新失败」，
  /// 不能和「读取失败」混为一谈，否则用户会以为刚才的修改没保存。
  Future<void> _reload({bool afterWrite = false}) async {
    if (!mounted) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final List<TimerPreset> presets = await TimerPresetRepository.list();
      if (mounted) setState(() => _presets = presets);
    } catch (error) {
      if (mounted) {
        // 提交失败：保留弹窗与输入，让用户改名重试或取消。
        setState(
          () =>
              // 写入后的刷新失败：强调「已保存」，把两件事分开说。
              _error = afterWrite ? '更改已保存，但预设列表刷新失败：$error' : '预设读取失败：$error',
        );
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  /// 页面内提示；已销毁时静默丢弃。
  void _showMessage(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  // 父页锁覆盖弹窗与成功后的刷新，防止同一次界面重复开启两个写入流程。
  Future<void> _edit([TimerPreset? preset]) async {
    if (!_canWrite) return;
    setState(() => _busy = true);
    try {
      final bool? saved = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (context) => _TimerPresetEditor(preset: preset),
      );
      if (!mounted || saved != true) return;
      _showMessage(preset == null ? '预设已新增' : '预设已修改');
      await _reload(afterWrite: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  // 确认时明确“不影响已启动倒计时”，删除只提交当前列表的稳定 id。
  Future<void> _remove(TimerPreset preset) async {
    if (!_canWrite) return;
    setState(() => _busy = true);
    try {
      final bool? confirmed = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('删除预设？'),
          content: Text('删除“${preset.name}”？\n已启动的倒计时不受影响。'),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('取消'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('删除'),
            ),
          ],
        ),
      );
      if (!mounted || confirmed != true) return;
      await TimerPresetRepository.remove(preset.id);
      _showMessage('预设已删除');
      await _reload(afterWrite: true);
    } catch (error) {
      _showMessage('删除失败，预设未删除：$error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 预设管理页布局：列表 + 新增悬浮按钮；写入过程中禁止返回。
  ///
  /// 拦住返回是为了不让用户在半途关掉页面：写入可能已经提交，
  /// 但刷新与提示还没走完，关掉之后他就看不到结果了。
  @override
  Widget build(BuildContext context) => PopScope(
    // 正在提交或等待编辑结果时禁止退出父页，避免失去结果和刷新提示。
    canPop: !_busy,
    child: Scaffold(
      appBar: AppBar(
        title: const Text('倒计时预设'),
        actions: <Widget>[
          IconButton(
            tooltip: '刷新预设',
            onPressed: _busy || _loading ? null : () => _reload(),
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: _canWrite ? () => _edit() : null,
        icon: const Icon(Icons.add),
        label: const Text('新增预设'),
      ),
      body: SafeArea(
        child: Column(
          children: <Widget>[
            const Padding(
              padding: EdgeInsets.all(16),
              child: Text(
                '按创建顺序展示；名称不能重复，时长可以相同。\n'
                '修改或删除预设，不影响已启动倒计时的名称和时长。',
              ),
            ),
            if (_busy) const LinearProgressIndicator(),
            Expanded(child: _buildList()),
          ],
        ),
      ),
    ),
  );

  // 空表是用户可主动达到的状态，入口仍能新增，但不会自动恢复八项种子。
  Widget _buildList() {
    // 首次加载：整页转圈。
    if (_loading) return const Center(child: CircularProgressIndicator());
    // 读取失败：显示原因与「重试」，不给写入口（见 _canWrite）。
    if (_error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Text(_error!, textAlign: TextAlign.center),
              const SizedBox(height: 12),
              FilledButton.icon(
                // 重试只在没有别的操作进行时可用。
                onPressed: _busy ? null : () => _reload(),
                icon: const Icon(Icons.refresh),
                label: const Text('重试读取预设'),
              ),
            ],
          ),
        ),
      );
    }
    // 空表是用户可主动达到的状态：给空态引导，入口仍可新增。
    if (_presets.isEmpty) {
      return const Center(child: Text('暂无预设，点击“新增预设”创建'));
    }
    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 88),
      itemCount: _presets.length,
      itemBuilder: (context, index) {
        final TimerPreset preset = _presets[index];
        return Card(
          key: ValueKey<int>(preset.id),
          child: ListTile(
            title: Text(preset.name),
            subtitle: Text(preset.duration.label),
            onTap: _canWrite ? () => _edit(preset) : null,
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                IconButton(
                  tooltip: '编辑 ${preset.name}',
                  onPressed: _canWrite ? () => _edit(preset) : null,
                  icon: const Icon(Icons.edit_outlined),
                ),
                IconButton(
                  tooltip: '删除 ${preset.name}',
                  onPressed: _canWrite ? () => _remove(preset) : null,
                  icon: const Icon(Icons.delete_outline),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}
// #endregion

// #region 保留输入的编辑弹窗
// 独立有状态弹窗在自身 route 卸载时释放输入控制器，不依赖人为动画延时。
class _TimerPresetEditor extends StatefulWidget {
  /// 构造：preset 为空表示新增，否则是编辑该预设。
  const _TimerPresetEditor({this.preset});

  /// 要编辑的预设；null 表示新增。
  final TimerPreset? preset;

  /// 创建编辑弹窗状态；名称输入与时长都活在下面那个 State 里。
  @override
  State<_TimerPresetEditor> createState() => _TimerPresetEditorState();
}

// 保存期间禁止再次提交或关闭；领域错误和仓库错误都只更新提示，不重置文本。
/// 预设编辑弹窗的状态：名称 + 时长输入。
///
/// 保存失败时保留全部输入、留在弹窗里，用户可以改完重试；
/// 成功后退场动画期间仍保持保存锁，避免再点一次造成重复新增。
class _TimerPresetEditorState extends State<_TimerPresetEditor> {
  // 名称输入控制器；按原预设名或空值初始化。
  late final TextEditingController _name = TextEditingController(
    text: widget.preset?.name ?? '',
  );
  // 与一次性倒计时使用同一组控件，旧分钟预设按原时长精确回填。
  late final CountdownDurationInputs _duration = CountdownDurationInputs(
    widget.preset?.duration,
  );
  // 保存中标志与错误提示。
  bool _saving = false;
  String? _error;

  /// 保存预设：领域校验 → 写入 → 成功退场 / 失败留窗。
  ///
  /// 分两段捕获异常：
  /// - 领域校验失败（名称为空、时长非法）只显示业务提示；
  /// - 仓库失败显示「保存失败」。
  /// 两者都不重置文本，用户的原输入始终保留。
  Future<void> _save() async {
    // 正在保存时不重复提交。
    if (_saving) return;
    final TimerPresetInput input;
    try {
      input = TimerPresetInput.fromValues(
        name: _name.text,
        duration: _duration.parse(),
      );
    } on TimerPresetValidationException catch (error) {
      // 业务校验失败：只提示，不算保存中。
      setState(() => _error = error.message);
      return;
    }
    // 保存前锁住按钮并清掉旧错误，避免连点重复提交。
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final TimerPreset? preset = widget.preset;
      if (preset == null) {
        // 新增：直接插入一条新预设。
        await TimerPresetRepository.add(input);
      } else {
        // 编辑：按原 ID 更新，保持列表顺序不变。
        await TimerPresetRepository.update(preset.id, input);
      }
      if (mounted) Navigator.pop(context, true);
    } catch (error) {
      // 保存失败：保留输入并解锁，让用户修改后重试。
      if (mounted) {
        setState(() {
          _error = '保存失败：$error';
          _saving = false;
        });
      }
    }
    // 成功后保持保存锁直到弹窗卸载，避免退场动画中再次点击造成重复新增。
  }

  /// 释放名称输入与时长输入；两者都由本 State 创建，必须自己释放。
  @override
  void dispose() {
    _name.dispose();
    _duration.dispose();
    super.dispose();
  }

  /// 编辑弹窗布局：名称、时与分（秒）输入 + 错误提示 + 取消/保存。
  ///
  /// 保存进行中用 PopScope 拦住返回，避免写入途中关掉弹窗导致状态不明。
  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_saving,
    child: AlertDialog(
      title: Text(widget.preset == null ? '新增预设' : '编辑预设'),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              // 名称：编辑时预填原名；新建时为空并自动聚焦。
              TextField(
                controller: _name,
                autofocus: true,
                enabled: !_saving,
                textInputAction: TextInputAction.next,
                decoration: const InputDecoration(
                  labelText: '名称',
                  hintText: '如：煮面',
                ),
              ),
              const SizedBox(height: 16),
              // 时长：与一次性倒计时共用同一组输入控件（时 / 分 / 秒）。
              CountdownDurationFields(inputs: _duration, enabled: !_saving),
              // 领域校验或保存失败的原因：保留输入，等用户修改后重试。
              if (_error != null) ...<Widget>[
                const SizedBox(height: 12),
                Text(
                  _error!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: <Widget>[
        // 取消：回传 false，父页面据此知道没有保存。
        TextButton(
          onPressed: _saving ? null : () => Navigator.pop(context, false),
          child: const Text('取消'),
        ),
        // 保存：保存中禁用并显示小转圈。
        FilledButton(
          onPressed: _saving ? null : _save,
          child: _saving
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Text('保存'),
        ),
      ],
    ),
  );
}
// #endregion
