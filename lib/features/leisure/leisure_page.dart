// ─────────────────────────────────────────────────────────────
// 文件：lib/features/leisure/leisure_page.dart
// 职责：休闲工具对外唯一入口页——「内置游戏」（5 款原生小游戏）与「HTML 游戏」
//       （导入、搜索、重命名、删除、点击游玩本地 HTML 小游戏）两个分页。
// 对外入口：LeisurePage（首页与工具切换器引用）。
// 取舍：HTML 游戏文件与索引归休闲自己的 LeisureHtmlStore（存 app_flutter/leisure），
//       游玩页复用上网 BrowserTabPage 但加载各自固定回环 http 端口以保存 localStorage 存档；
//       内置游戏最高纪录存 leisure.db 的 leisure_prefs。
// ─────────────────────────────────────────────────────────────

import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../../pages/tool_switcher.dart';
import '../browser/browser_local_html_import_flow.dart';
import 'builtin/g2048_page.dart';
import 'builtin/memory_match_page.dart';
import 'builtin/minesweeper_page.dart';
import 'builtin/slide_puzzle_page.dart';
import 'builtin/snake_page.dart';
import 'lan/lan_room_manager.dart';
import 'leisure_domain.dart';
import 'leisure_html_player_page.dart';
import 'leisure_html_store.dart';
import 'leisure_store.dart';

// #region 内置游戏目录
/// 内置小游戏卡片元数据：标题、一句话玩法说明、图标、主题色与页面构造器。
final class _BuiltinGame {
  /// 构造：静态常量列表使用，页面构造器不携带任何已有点击状态。
  const _BuiltinGame({
    required this.title,
    required this.description,
    required this.icon,
    required this.color,
    required this.builder,
  });

  final String title;
  final String description;
  final IconData icon;
  final Color color;
  final WidgetBuilder builder;
}

// 5 款纯离线内置小游戏，全部不联网、不读写外部文件，最高纪录存 leisure.db。
const List<_BuiltinGame> _builtinGames = <_BuiltinGame>[
  _BuiltinGame(
    title: '2048',
    description: '滑动数字方块，合成更大数字',
    icon: Icons.grid_4x4,
    color: Color(0xFFF59563),
    builder: _buildG2048,
  ),
  _BuiltinGame(
    title: '贪吃蛇',
    description: '经典小蛇吃豆，支持穿墙模式',
    icon: Icons.pest_control_rodent_outlined,
    color: Color(0xFF2B8656),
    builder: _buildSnake,
  ),
  _BuiltinGame(
    title: '扫雷',
    description: '经典推理排雷，三档难度可选',
    icon: Icons.flag_outlined,
    color: Color(0xFF3D66A0),
    builder: _buildMinesweeper,
  ),
  _BuiltinGame(
    title: '数字华容道',
    description: '复原顺序数字，3×3 与 4×4 切换',
    icon: Icons.format_list_numbered,
    color: Color(0xFF5D52B8),
    builder: _buildSlide,
  ),
  _BuiltinGame(
    title: '记忆翻牌',
    description: '翻出成对图标，锻炼瞬间记忆',
    icon: Icons.style_outlined,
    color: Color(0xFFA23E7C),
    builder: _buildMemoryMatch,
  ),
];

/// 构造 2048 页面（用顶层函数包装以便列表保持 const）。
Widget _buildG2048(BuildContext context) => const G2048Page();

/// 构造贪吃蛇页面。
Widget _buildSnake(BuildContext context) => const SnakePage();

/// 构造扫雷页面。
Widget _buildMinesweeper(BuildContext context) => const MinesweeperPage();

/// 构造数字华容道页面。
Widget _buildSlide(BuildContext context) => const SlidePuzzlePage();

/// 构造记忆翻牌页面。
Widget _buildMemoryMatch(BuildContext context) => const MemoryMatchPage();
// #endregion

/// 休闲工具主页面。
class LeisurePage extends StatefulWidget {
  /// 无参构造，内部自行管理两个分页和本地 HTML 游戏列表加载。
  const LeisurePage({super.key});

  /// 创建主页 State。
  @override
  State<LeisurePage> createState() => _LeisurePageState();
}

class _LeisurePageState extends State<LeisurePage>
    with SingleTickerProviderStateMixin {
  late final TabController _tabs = TabController(length: 2, vsync: this);
  final TextEditingController _search = TextEditingController();

  // HTML 游戏列表加载状态：首次加载转圈，后续刷新保留旧列表减少闪烁。
  bool _loading = true;
  bool _importing = false;
  String? _error;
  List<LeisureHtmlGame> _games = const <LeisureHtmlGame>[];
  // 各 HTML 游戏绑定的自定义联机端口（键为游戏 id，值为 0 表示跟随全局默认端口）。
  final Map<int, int> _lanPorts = <int, int>{};

  /// 初始化加载 HTML 游戏列表；不阻塞首帧渲染。
  @override
  void initState() {
    super.initState();
    unawaited(_refreshHtmlGames());
  }

  /// 释放标签控制器和搜索框控制器，防止内存泄漏。
  @override
  void dispose() {
    _tabs.dispose();
    _search.dispose();
    super.dispose();
  }

  /// 显示一条底部简短提示；页面卸载时忽略迟到消息。
  void _message(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  /// 从 LeisureHtmlStore 读取 HTML 游戏并按「最近活跃（玩过按最近玩，没玩过按导入时间）」排序。
  Future<void> _refreshHtmlGames({bool showSpinner = false}) async {
    if (showSpinner && mounted) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final List<LeisureHtmlGame> docs = await LeisureHtmlStore.list(
        query: _search.text,
      );
      final List<LeisureHtmlGame> sorted = List<LeisureHtmlGame>.of(docs);
      sorted.sort((LeisureHtmlGame a, LeisureHtmlGame b) {
        final DateTime ta = a.lastPlayedAt ?? a.importedAt;
        final DateTime tb = b.lastPlayedAt ?? b.importedAt;
        final int cmp = tb.compareTo(ta);
        return cmp != 0 ? cmp : b.id.compareTo(a.id);
      });
      // 一并读出每款游戏绑定的联机端口，用于在文件名后面直接展示自定义端口徽标。
      final Map<int, int> ports = <int, int>{};
      for (final LeisureHtmlGame g in sorted) {
        ports[g.id] = await LeisureStore.readHtmlLanPort(g.id);
      }
      if (!mounted) return;
      setState(() {
        _games = List<LeisureHtmlGame>.unmodifiable(sorted);
        _lanPorts
          ..clear()
          ..addAll(ports);
        _loading = false;
        _error = null;
      });
    } catch (error) {
      // 数据库读取异常给出可重试的错误提示，保留已有列表不强行清空。
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = 'HTML 游戏列表读取失败：$error';
      });
    }
  }

  /// 调起系统文件选择器导入一个 `.html/.htm` 文件；成功后切到 HTML 分页并提示。
  Future<void> _importHtml() async {
    // 文件选择或正在写入时禁止重复点击弹出多个系统面板。
    if (_importing) return;
    setState(() => _importing = true);
    try {
      // 复用上网现成的本地 HTML 选文件与流式体积上限检查（16 MiB）。
      final ({String name, Uint8List bytes})? picked = await pickBrowserLocalHtmlFile();
      // 用户取消选择时不做任何提示，保持原列表。
      if (picked == null) return;
      await LeisureHtmlStore.importHtml(
        fileName: picked.name,
        bytes: picked.bytes,
      );
      if (!mounted) return;
      // 导入成功后切到 HTML 游戏分页让用户立即看到新条目。
      if (_tabs.index != 1) _tabs.animateTo(1);
      await _refreshHtmlGames();
      _message('已导入「${leisureDisplayTitle(picked.name)}」，点击即可游玩');
    } on FormatException catch (error) {
      // 格式、编码或体积超限时展示明确业务原因。
      _message(error.message);
    } catch (error) {
      // 其它未预期异常以简短文字提示，不抛红屏。
      _message('导入失败：$error');
    } finally {
      // 无论成功取消或失败都释放导入锁。
      if (mounted) setState(() => _importing = false);
    }
  }

  /// 打开一款 HTML 游戏：先记录游玩时间，再压入复用上网组件、固定回环端口加载的游玩页。
  Future<void> _openHtmlGame(LeisureHtmlGame game) async {
    LeisureHtmlGame latest = game;
    try {
      // 更新 play_count 与 last_played_at；写库失败也不阻断游玩。
      latest = await LeisureHtmlStore.markPlayed(game);
    } catch (_) {
      // 游玩统计失败忽略，继续打开游戏。
    }
    if (!mounted) return;
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        settings: RouteSettings(name: '/tool/leisure/html/${game.id}'),
        builder: (_) => LeisureHtmlPlayerPage(game: latest),
      ),
    );
    // 从游戏页返回后更新「最近玩过」排序和时间文案。
    unawaited(_refreshHtmlGames());
  }

  /// 设置这款 HTML 游戏固定使用的局域网建房端口：存 leisure_prefs（不改库表），重启/重进都记住。
  Future<void> _editLanPort(LeisureHtmlGame game) async {
    final int current = _lanPorts[game.id] ?? 0;
    final String? input = await showDialog<String>(
      context: context,
      builder: (_) => _LanPortDialog(
        gameTitle: game.title,
        initialPort: current,
      ),
    );
    if (input == null) return;
    final String trimmed = input.trim();
    final int port = trimmed.isEmpty ? 0 : (int.tryParse(trimmed) ?? -1);
    try {
      await LeisureStore.writeHtmlLanPort(game.id, port);
      await _refreshHtmlGames();
      _message(
        port == 0
            ? '已恢复默认联机端口'
            : '已为「${game.title}」固定联机端口 $port',
      );
    } on FormatException catch (error) {
      _message(error.message);
    } catch (error) {
      _message('端口保存失败：$error');
    }
  }

  // 列表「更多操作」提供游玩、重命名、设置联机端口、删除；多标签浏览可在游玩页菜单里新建或切换。

  /// 弹出重命名对话框；确认后只更新展示标题，不动文件与游戏存档。
  Future<void> _renameHtmlGame(LeisureHtmlGame game) async {
    final String? input = await showDialog<String>(
      context: context,
      builder: (_) => _RenameGameDialog(initialName: game.title),
    );
    // 用户取消对话框返回 null，不做任何修改。
    if (input == null) return;
    try {
      await LeisureHtmlStore.rename(game, input);
      await _refreshHtmlGames();
    } on FormatException catch (error) {
      _message(error.message);
    } catch (error) {
      _message('重命名失败：$error');
    }
  }

  /// 删除确认：明确告知会移除应用私有 HTML 副本与列表记录（不动原文件、不清除该游戏浏览器存档）。
  Future<void> _deleteHtmlGame(LeisureHtmlGame game) async {
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: Text('删除「${game.title}」？'),
        content: const Text('将删除应用内保存的 HTML 游戏副本和列表条目，不会删除你手机里的原始 HTML 文件。'),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    try {
      await LeisureHtmlStore.delete(game);
      await _refreshHtmlGames();
      _message('已删除 HTML 游戏副本');
    } catch (error) {
      _message('删除未完成：$error');
    }
  }

  /// 构建主页：标题栏带导入按钮与切换工具按钮，下方两个分页标签。
  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('休闲'),
      actions: <Widget>[
        IconButton(
          tooltip: '导入 HTML 小游戏',
          onPressed: _importing ? null : _importHtml,
          icon: _importing
              ? const SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.file_upload_outlined),
        ),
        IconButton(
          tooltip: '切换工具',
          onPressed: () => showToolSwitcher(context, 'leisure'),
          icon: const Icon(Icons.swap_horiz),
        ),
      ],
      bottom: TabBar(
        controller: _tabs,
        tabs: const <Widget>[
          Tab(text: '内置游戏'),
          Tab(text: 'HTML 游戏'),
        ],
      ),
    ),
    body: TabBarView(
      controller: _tabs,
      children: <Widget>[_buildBuiltinGrid(context), _buildHtmlTab(context)],
    ),
  );

  /// 内置小游戏分页：自适应卡片网格，点击压入对应游戏页。
  Widget _buildBuiltinGrid(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return GridView.builder(
      padding: const EdgeInsets.all(16),
      gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
        maxCrossAxisExtent: 260,
        crossAxisSpacing: 12,
        mainAxisSpacing: 12,
        childAspectRatio: 1.18,
      ),
      itemCount: _builtinGames.length,
      itemBuilder: (BuildContext context, int index) {
        final _BuiltinGame game = _builtinGames[index];
        return Material(
          color: theme.colorScheme.surfaceContainerLow,
          borderRadius: BorderRadius.circular(18),
          child: InkWell(
            borderRadius: BorderRadius.circular(18),
            onTap: () => Navigator.of(context).push<void>(
              MaterialPageRoute<void>(
                settings: RouteSettings(name: '/tool/leisure/builtin/$index'),
                builder: game.builder,
              ),
            ),
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: <Widget>[
                  Container(
                    width: 46,
                    height: 46,
                    decoration: BoxDecoration(
                      color: game.color.withValues(alpha: 0.16),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Icon(game.icon, color: game.color, size: 26),
                  ),
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(game.title, style: theme.textTheme.titleMedium),
                      const SizedBox(height: 4),
                      Text(
                        game.description,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  /// HTML 游戏分页：导入说明与搜索栏固定顶部，下方为已导入游戏列表（支持下拉刷新）。
  Widget _buildHtmlTab(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final DateTime now = DateTime.now();
    return Column(
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
          child: Column(
            children: <Widget>[
              Card(
                elevation: 0,
                color: theme.colorScheme.secondaryContainer.withValues(alpha: 0.45),
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Row(
                    children: <Widget>[
                      Expanded(
                        child: Text(
                          '支持导入单个 .html/.htm 小游戏（16 MiB 以内）。每款游戏拥有独立固定本地端口，localStorage 存档自动保存；游玩页右上角菜单可选「全屏模式」（不转横屏）或「整页横屏全屏」。',
                          style: theme.textTheme.bodySmall,
                        ),
                      ),
                      const SizedBox(width: 8),
                      FilledButton.tonalIcon(
                        onPressed: _importing ? null : _importHtml,
                        icon: const Icon(Icons.add, size: 18),
                        label: const Text('导入'),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: _search,
                decoration: InputDecoration(
                  isDense: true,
                  hintText: '搜索已导入的游戏名…',
                  prefixIcon: const Icon(Icons.search, size: 20),
                  border: const OutlineInputBorder(),
                  suffixIcon: _search.text.isEmpty
                      ? null
                      : IconButton(
                          tooltip: '清空搜索',
                          onPressed: () {
                            _search.clear();
                            setState(() {});
                            unawaited(_refreshHtmlGames());
                          },
                          icon: const Icon(Icons.close, size: 18),
                        ),
                ),
                onChanged: (String _) {
                  // 每次输入实时过滤列表并刷新清空按钮显隐。
                  setState(() {});
                  unawaited(_refreshHtmlGames());
                },
              ),
            ],
          ),
        ),
        if (_error != null)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    _error!,
                    style: TextStyle(color: theme.colorScheme.error),
                  ),
                ),
                TextButton(
                  onPressed: () => unawaited(_refreshHtmlGames(showSpinner: true)),
                  child: const Text('重试'),
                ),
              ],
            ),
          ),
        Expanded(
          child: _loading
              ? const Center(child: CircularProgressIndicator())
              : RefreshIndicator(
                  onRefresh: _refreshHtmlGames,
                  child: _games.isEmpty
                      ? ListView(
                          physics: const AlwaysScrollableScrollPhysics(),
                          children: const <Widget>[
                            SizedBox(height: 100),
                            Icon(
                              Icons.sports_esports_outlined,
                              size: 64,
                              color: Colors.grey,
                            ),
                            SizedBox(height: 12),
                            Center(child: Text('还没有导入 HTML 小游戏')),
                            SizedBox(height: 8),
                            Center(child: Text('点击上方「导入」或右上角上传按钮选择 .html 文件')),
                          ],
                        )
                      : ListView.builder(
                          physics: const AlwaysScrollableScrollPhysics(),
                          padding: const EdgeInsets.fromLTRB(12, 4, 12, 24),
                          itemCount: _games.length,
                          itemBuilder: (BuildContext context, int index) {
                            final LeisureHtmlGame game = _games[index];
                            return Card(
                              elevation: 0,
                              margin: const EdgeInsets.symmetric(vertical: 5),
                              color: theme.colorScheme.surfaceContainerLow,
                              child: ListTile(
                                leading: const CircleAvatar(
                                  child: Icon(Icons.sports_esports_outlined),
                                ),
                                // 自定义联机端口以 :端口号 徽标固定显示在游戏名后面，一眼可见。
                                title: Row(
                                  children: <Widget>[
                                    Flexible(
                                      child: Text(
                                        game.title,
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                    ),
                                    if ((_lanPorts[game.id] ?? 0) != 0)
                                      Padding(
                                        padding: const EdgeInsets.only(left: 6),
                                        child: Container(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 6,
                                            vertical: 2,
                                          ),
                                          decoration: BoxDecoration(
                                            color: theme.colorScheme.primary
                                                .withValues(alpha: 0.12),
                                            borderRadius: BorderRadius.circular(
                                              6,
                                            ),
                                          ),
                                          child: Text(
                                            ':${_lanPorts[game.id]}',
                                            style: TextStyle(
                                              fontSize: 12,
                                              fontWeight: FontWeight.w600,
                                              color: theme.colorScheme.primary,
                                            ),
                                          ),
                                        ),
                                      ),
                                  ],
                                ),
                                subtitle: Text(
                                  '${formatLeisureBytes(game.byteSize)} · ${leisurePlayTimeLabel(game.lastPlayedAt, now)}\n'
                                  '联机端口：${(_lanPorts[game.id] ?? 0) != 0 ? '${_lanPorts[game.id]}（自定义固定）' : '默认 ${LanRoomProtocol.defaultPort}（未单独绑定）'}',
                                ),
                                isThreeLine: true,
                                onTap: () => unawaited(_openHtmlGame(game)),
                                trailing: PopupMenuButton<String>(
                                  tooltip: '更多操作',
                                  onSelected: (String action) {
                                    // 按菜单键分发到开始、重命名、端口设置或删除分支。
                                    if (action == 'play') {
                                      unawaited(_openHtmlGame(game));
                                    } else if (action == 'rename') {
                                      unawaited(_renameHtmlGame(game));
                                    } else if (action == 'port') {
                                      unawaited(_editLanPort(game));
                                    } else if (action == 'delete') {
                                      unawaited(_deleteHtmlGame(game));
                                    }
                                  },
                                  itemBuilder: (BuildContext _) => const <PopupMenuEntry<String>>[
                                    PopupMenuItem<String>(
                                      value: 'play',
                                      child: Text('开始游玩'),
                                    ),
                                    PopupMenuItem<String>(
                                      value: 'rename',
                                      child: Text('重命名'),
                                    ),
                                    PopupMenuItem<String>(
                                      value: 'port',
                                      child: Text('设置联机端口'),
                                    ),
                                    PopupMenuItem<String>(
                                      value: 'delete',
                                      child: Text('删除副本'),
                                    ),
                                  ],
                                ),
                              ),
                            );
                          },
                        ),
                ),
        ),
      ],
    );
  }
}

/// 独立的重命名对话框：控制器生命周期归自己的 State.dispose 管，避免退场动画期红屏。
class _RenameGameDialog extends StatefulWidget {
  /// 构造：传入当前游戏名作为初始文本。
  const _RenameGameDialog({required this.initialName});

  final String initialName;

  /// 创建对话框 State。
  @override
  State<_RenameGameDialog> createState() => _RenameGameDialogState();
}

class _RenameGameDialogState extends State<_RenameGameDialog> {
  late final TextEditingController _controller = TextEditingController(
    text: widget.initialName,
  );

  /// 销毁输入框控制器；在对话框路由完全卸载后由 State.dispose 安全释放。
  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  /// 构建带文本框和确定/取消按钮的对话框。
  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('重命名游戏'),
    content: TextField(
      controller: _controller,
      autofocus: true,
      decoration: const InputDecoration(labelText: '游戏名称'),
      onSubmitted: (String value) => Navigator.of(context).pop(value.trim()),
    ),
    actions: <Widget>[
      TextButton(
        onPressed: () => Navigator.of(context).pop(),
        child: const Text('取消'),
      ),
      FilledButton(
        onPressed: () => Navigator.of(context).pop(_controller.text.trim()),
        child: const Text('确定'),
      ),
    ],
  );
}

/// 每款游戏固定联机端口设置对话框：留空或填 0 恢复默认，控制器由自身 State 安全释放。
class _LanPortDialog extends StatefulWidget {
  const _LanPortDialog({required this.gameTitle, required this.initialPort});

  final String gameTitle;
  final int initialPort;

  @override
  State<_LanPortDialog> createState() => _LanPortDialogState();
}

class _LanPortDialogState extends State<_LanPortDialog> {
  late final TextEditingController _controller = TextEditingController(
    text: widget.initialPort == 0 ? '' : widget.initialPort.toString(),
  );

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text('联机端口 · ${widget.gameTitle}'),
    content: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        TextField(
          controller: _controller,
          autofocus: true,
          keyboardType: TextInputType.number,
          decoration: InputDecoration(
            labelText: '固定联机端口（1024～65535）',
            hintText: '留空恢复默认 ${LanRoomProtocol.defaultPort}',
            helperText: '留空或填 0 恢复默认；设置后建房固定用此端口',
          ),
          onSubmitted: (String v) => Navigator.of(context).pop(v.trim()),
        ),
        const SizedBox(height: 8),
        const Text(
          '只绑定在这款游戏上，不改文件名、不影响本地存档；好友加入填建房后房主面板显示的地址端口即可。',
          style: TextStyle(fontSize: 12),
        ),
      ],
    ),
    actions: <Widget>[
      TextButton(
        onPressed: () => Navigator.of(context).pop(),
        child: const Text('取消'),
      ),
      FilledButton(
        onPressed: () => Navigator.of(context).pop(_controller.text.trim()),
        child: const Text('保存'),
      ),
    ],
  );
}
