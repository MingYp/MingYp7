// 职责：本地模板列表、重命名、删除和选择新建；笔记仍由编辑器显式保存。
// 对外入口：NotesTemplatesPage 返回模板 ID；showNotesTemplateNameDialog 收集合法名称。
// 取舍：操作从弹窗到刷新共用互斥锁；读取失败保留旧列表但禁写，避免误用过期快照。

import 'package:flutter/material.dart';

import 'notes_repository.dart';
import 'notes_template_domain.dart';

/// 统一存为模板与重命名的输入，名称错误留在弹窗内修正。
Future<String?> showNotesTemplateNameDialog(
  BuildContext context, {
  String initial = '',
}) => showDialog<String>(
  context: context,
  builder: (_) => _TemplateNameDialog(initial: initial),
);

// 控制器归弹窗 State 所有，关闭动画结束后才释放，不访问已销毁输入框。
class _TemplateNameDialog extends StatefulWidget {
  // 只填初始名称，不把正文或草稿身份交给命名弹窗。
  const _TemplateNameDialog({required this.initial});
  final String initial;

  // 独立管理错误状态，避免重建父编辑器或丢失正文焦点信息。
  @override
  State<_TemplateNameDialog> createState() => _TemplateNameDialogState();
}

// 名称错误局部展示，不把输入错误传播为编辑器或模板库的持久化失败。
class _TemplateNameDialogState extends State<_TemplateNameDialog> {
  late final TextEditingController _name = TextEditingController(
    text: widget.initial,
  );
  String? _error;
  bool _done = false;

  // 同步验证且一次返回；软键盘提交与按钮连点不能关闭父页面。
  void _submit() {
    // 第一次确认已触发返回后，忽略动画期间的重复输入。
    if (_done) return;
    // 名称不合法留在当前对话框，不让调用方拿到未经校验的值。
    try {
      final String name = notesTemplateName(_name.text);
      _done = true;
      Navigator.of(context).pop(name);
    } on FormatException catch (error) {
      // 仅弹窗错误改变，不触碰编辑器正文与脏状态。
      setState(() => _error = error.message);
    }
  }

  // 取消和确定共用一次返回标记，关闭动画中的重复点击不能关闭模板库或编辑器。
  void _cancel() {
    // 另一个按钮已经触发返回时忽略本次点击，维持单次路由结果。
    if (_done) return;
    _done = true;
    Navigator.of(context).pop();
  }

  // 在控件真正卸载时释放输入资源，兼容弹窗退出动画。
  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  // 滚动内容兼容软键盘、横屏及大字号，不固定弹窗高度。
  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('模板名称'),
    content: SingleChildScrollView(
      child: TextField(
        controller: _name,
        autofocus: true,
        onSubmitted: (_) => _submit(),
        decoration: InputDecoration(
          labelText: '名称（1～80 字）',
          hintText: '例如：每日日记、工作记录',
          errorText: _error,
        ),
      ),
    ),
    actions: <Widget>[
      TextButton(onPressed: _cancel, child: const Text('取消')),
      FilledButton(onPressed: _submit, child: const Text('确定')),
    ],
  );
}

/// 点选模板后返回身份，由调用方进入新建草稿；管理不会改变原笔记。
class NotesTemplatesPage extends StatefulWidget {
  /// 页面不提前加载图片字节，列表打开成本与模板图片大小无关。
  const NotesTemplatesPage({super.key});

  /// 创建仅在当前页面存在的列表与操作锁。
  @override
  State<NotesTemplatesPage> createState() => _NotesTemplatesPageState();
}

// 一次只允许一个读取或确认流程，列表条目身份不会随异步结果错位。
class _NotesTemplatesPageState extends State<NotesTemplatesPage> {
  List<NotesTemplate> _items = <NotesTemplate>[];
  bool _busy = true;
  bool _leaving = false;
  String? _error;

  // 首次进入才读取模板，应用启动不等待本页数据库查询。
  @override
  void initState() {
    super.initState();
    _load();
  }

  // 加载保留旧列表，失败时禁用旧条目的选择和修改，允许明确重试。
  Future<void> _load() async {
    // 页面已卸载时不再启动或接收新的列表读取。
    if (!mounted) return;
    // 锁住读取窗口，避免用户对旧模板列表继续操作。
    setState(() => _busy = true);
    // 读成功才整体替换列表；异常路径不把旧列表清空伪装成空库。
    try {
      final List<NotesTemplate> items = await NotesRepository.listTemplates();
      // 用户已离页时丢弃结果，不访问已销毁 State。
      if (!mounted) return;
      // 同一状态更新发布完整快照，列表和错误提示保持一致。
      setState(() {
        _items = items;
        _error = null;
      });
    } catch (error) {
      // 错误保留供重试，禁用对旧快照的编辑。
      if (mounted) setState(() => _error = '模板读取失败：$error');
    } finally {
      // 成功或失败均解锁刷新，写操作仍由错误状态保护。
      if (mounted) setState(() => _busy = false);
    }
  }

  // 选择只返回一次，路由退出动画中的连点不能再 pop 到上一级。
  void _choose(NotesTemplate item) {
    // 读取/提交中或快照过期时不启动新建。
    if (_busy || _error != null || _leaving) return;
    _leaving = true;
    Navigator.of(context).pop(item.id);
  }

  // 确认、写入、刷新共用一次锁，返回键也在此期间禁用，防止丢失结果。
  Future<void> _manage(NotesTemplate item, {required bool delete}) async {
    // 只允许基于成功加载的列表发起一次管理流程。
    if (_busy || _error != null || _leaving) return;
    // 先锁再弹窗，避免多个确认框交错覆盖同一模板。
    setState(() => _busy = true);
    bool committed = false;
    // 所有失败都保留列表并给出提示，不把未提交操作当作完成。
    try {
      // 删除必须展示明确影响范围，不级联删除已生成的笔记。
      if (delete) {
        bool answered = false;
        final bool? confirmed = await showDialog<bool>(
          context: context,
          builder: (dialogContext) {
            // 只允许一次确认或取消，防止连点在退出动画中误关模板列表。
            void finish(bool value) {
              // 已给出结果的对话框不再发起第二次路由返回。
              if (answered) return;
              answered = true;
              Navigator.of(dialogContext).pop(value);
            }

            return AlertDialog(
              title: const Text('删除模板？'),
              content: SingleChildScrollView(
                child: Text('删除“${item.name}”及模板图片副本。已生成的笔记不受影响。'),
              ),
              actions: <Widget>[
                TextButton(
                  onPressed: () => finish(false),
                  child: const Text('取消'),
                ),
                FilledButton(
                  onPressed: () => finish(true),
                  child: const Text('删除'),
                ),
              ],
            );
          },
        );
        // 取消没有写入副作用，不必重读或改变列表顺序。
        if (confirmed != true || !mounted) return;
        await NotesRepository.deleteTemplate(item.id);
      } else {
        // 重命名只收集名称，正文和图片维持原独立快照。
        final String? name = await showNotesTemplateNameDialog(
          context,
          initial: item.name,
        );
        // 取消或名称未变化不写盘，也不推进更新时间。
        if (name == null || name == item.name || !mounted) return;
        await NotesRepository.renameTemplate(item.id, name);
      }
      committed = true;
      // 提交状态先明确反馈；随后读取失败也不能让用户以为需要再次删除或重命名。
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(delete ? '模板已删除，已生成的笔记不受影响' : '模板已重命名')),
        );
      }
      // 事务成功后再重读名称与顺序，不在内存猜测数据库状态。
      if (mounted) await _load();
    } catch (error) {
      // 若已提交则明确提示刷新失败，避免用户重试造成重复修改。
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('${committed ? '模板已修改，刷新失败' : '模板未修改'}：$error'),
          ),
        );
      }
    } finally {
      // 无论取消还是异常，页面仍挂载时恢复可操作状态。
      if (mounted) setState(() => _busy = false);
    }
  }

  // 名称与操作自然折行，列表懒构建，不把大型模板正文当作副标题渲染。
  @override
  Widget build(BuildContext context) => PopScope<int>(
    canPop: !_busy || _leaving,
    child: Scaffold(
      appBar: AppBar(
        title: const Text('模板／从模板新建'),
        actions: <Widget>[
          IconButton(
            tooltip: '刷新模板',
            onPressed: _busy ? null : _load,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      // 提示、错误和列表共用滚动区，短窗口或大字号时也能到达全部操作。
      body: ListView.builder(
        itemCount: _items.length + 1,
        itemBuilder: (context, index) {
          // 首项只呈现当前状态说明，不占用不可滚动的固定页头高度。
          if (index == 0) {
            return Column(
              children: <Widget>[
                const Padding(
                  padding: EdgeInsets.all(16),
                  child: Text(
                    '点模板填入新草稿，手动保存后才成为笔记。\n在笔记编辑器的更多菜单中，可将正文和标签存为模板。',
                  ),
                ),
                // 忙碌只增加进度提示，保持列表滚动和已有名称可见。
                if (_busy) const LinearProgressIndicator(),
                // 读取失败显示重试入口，旧列表只供查看，不能继续写入。
                if (_error != null)
                  Padding(
                    padding: const EdgeInsets.all(12),
                    child: Column(
                      children: <Widget>[
                        Text(_error!),
                        TextButton(
                          onPressed: _busy ? null : _load,
                          child: const Text('重试读取'),
                        ),
                      ],
                    ),
                  ),
                // 空态只在首次读取结束后出现，避免加载途中误显示没有模板。
                if (_items.isEmpty && !_busy && _error == null)
                  const Padding(
                    padding: EdgeInsets.all(24),
                    child: Center(
                      child: Text(
                        '暂无模板\n先在笔记编辑器中“存为模板”',
                        textAlign: TextAlign.center,
                      ),
                    ),
                  ),
              ],
            );
          }
          // 模板条目按需构建，页面始终只加载名称而非正文或原图字节。
          final NotesTemplate item = _items[index - 1];
          return ListTile(
            leading: const Icon(Icons.note_add_outlined),
            title: Text(item.name),
            subtitle: const Text('点击从模板新建'),
            enabled: !_busy && _error == null,
            onTap: () => _choose(item),
            // 修改与新建共享同一页面锁，不让弹窗后的过期条目继续写入。
            trailing: PopupMenuButton<bool>(
              tooltip: '管理模板',
              enabled: !_busy && _error == null,
              onSelected: (delete) => _manage(item, delete: delete),
              itemBuilder: (_) => const <PopupMenuEntry<bool>>[
                PopupMenuItem(value: false, child: Text('重命名')),
                PopupMenuItem(value: true, child: Text('删除模板')),
              ],
            ),
          );
        },
      ),
    ),
  );
}
