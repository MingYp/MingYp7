// 职责：浏览器多标签工作区、任意标签切换和持久最近关闭；对外入口BrowserPage保持旧API。
// 取舍：IndexedStack保留独立WebView/返回栈/滚动状态，隐藏页仅暂停，不伪造系统浏览器标签；
//       普通上网首页（initialUrl 为空）打开时自动恢复上次未关闭标签，不预建 Bing 新页、不弹恢复确认框；
//       外部指定 initialUrl 的入口仍只打开指定网址；标签管理页里的手动恢复仍保留确认框并采用追加。
import 'dart:async';

import 'package:flutter/material.dart';

import 'browser_page.dart' show BrowserTabPage, BrowserTabState;
import 'browser_closed_tabs.dart';
import 'browser_closed_tabs_page.dart';
import 'browser_local_html_uri.dart';
import 'browser_session_store.dart';

/// 外部工具仍只传initialUrl，默认首页和无效网址行为由原单标签实现保留。
class BrowserPage extends StatefulWidget {
  /// 不传网址时沿用用户已确认的Bing首页，不擅自替换调用方目标。
  const BrowserPage({super.key, this.initialUrl});
  final String? initialUrl;

  /// 集合、操作锁和关闭记录归工作区管理，不放进任一网页控制器。
  @override
  State<BrowserPage> createState() => _BrowserTabsState();
}

/// 标识和GlobalKey在整个标签生命周期固定，重排或切换不会重建WebView。
class _BrowserTab {
  /// initialUrl只用于首次挂载，后续标题和地址从原控制器同步。
  _BrowserTab(this.id, this.initialUrl)
    : key = GlobalKey<BrowserTabState>(),
      url = initialUrl ?? '';
  final int id;
  final String? initialUrl;
  final GlobalKey<BrowserTabState> key;
  String url, title = '';
}

class _BrowserTabsState extends State<BrowserPage> with WidgetsBindingObserver {
  final List<_BrowserTab> _tabs = [];
  final ValueNotifier<List<_BrowserTab>> _view = ValueNotifier(const []);
  int _nextId = 0, _selected = 0;
  bool _changing = false, _managerOpen = false;
  static const int _maxTabs = 12;
  List<({String url, String title})> _previous = [];
  bool _sessionReady = false;
  Timer? _sessionDebounce;
  Future<void> _sessionQueue = Future<void>.value();
  String? _sessionError;

  /// 正常从工具箱进入（未传 initialUrl）时不预建 Bing 默认标签，等会话快照恢复后直接显示未关闭标签。
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // 外部明确传入网址（如音乐登录跳 y.qq.com）时立即创建该目标页；普通上网首页留空交给会话恢复。
    if (widget.initialUrl != null) {
      _tabs.add(_BrowserTab(++_nextId, widget.initialUrl));
      _publish();
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      // 先读取上次快照再决定恢复未关闭标签还是展示空会话默认首页。
      if (mounted) unawaited(_loadSession(offerRestore: true));
    });
  }

  /// 普通入口自动恢复未关闭标签；读取失败保留旧快照不覆盖，并补一个默认页供用户继续使用。
  Future<void> _loadSession({bool offerRestore = false}) async {
    // 读取和管理页手动恢复分开；打开首页走静默自动恢复，不弹确认框。
    try {
      final previous = await BrowserSessionStore.begin();
      // 工作区已关闭时不再持有或更新旧导航集合。
      if (!mounted) return;
      _previous = previous;
      _sessionReady = true;
      _sessionError = null;
      // 只有未指定外部目标网址的上网首页才自动恢复；显式打开特定网页的入口保留指定目标。
      if (offerRestore && widget.initialUrl == null && _tabs.isEmpty) {
        setState(() {
          // 有上次未关闭标签时整批恢复；第一次使用从未保存过标签组时才建默认首页。
          if (_previous.isNotEmpty) {
            for (final tab in _previous.take(_maxTabs)) {
              _tabs.add(_BrowserTab(++_nextId, tab.url));
            }
          } else {
            _tabs.add(_BrowserTab(++_nextId, null));
          }
          _selected = 0;
        });
        _publish();
      }
    } catch (_) {
      // 未读取清楚旧快照时不开启自动覆盖（_sessionReady 保持 false，_saveSession 会直接跳过）。
      _sessionError = '上次标签组读取失败，可到标签管理重试';
      // 极端异常下若没有可显示的标签，补建一个入口默认页，避免一直卡在加载画面。
      if (mounted && _tabs.isEmpty) {
        setState(() {
          _tabs.add(_BrowserTab(++_nextId, widget.initialUrl));
          _selected = 0;
        });
        _publish();
      }
      _message(_sessionError!);
    }
  }

  /// 标签管理页手动恢复：弹出确认框后把上次标签组追加到当前工作区，保留用户正在浏览的标签。
  Future<bool> _restorePrevious() async {
    // 首次读取失败可主动重试，不把失败当成没有上次标签组。
    if (!_sessionReady) {
      await _loadSession();
      // 重试失败仍保留旧快照，成功才继续本次明确的恢复操作。
      if (!_sessionReady) return false;
    }
    // 没有可恢复集合时明确提示，不创建一组默认首页。
    if (_changing || !mounted) return false;
    // 当前工作区不自动丢弃原标签，恢复采用追加并受12个视图上限保护。
    if (_previous.isEmpty) {
      _message('暂无可恢复的上次标签组');
      return false;
    }
    // 手动恢复一律追加到现有标签尾部，不替换用户当前打开的网页。
    final count = _previous.length + _tabs.length;
    // 不静默截掉上次最后几页，用户可先关闭其他标签再恢复整组。
    if (count > _maxTabs) {
      _message('恢复后超过12个标签，请先关闭当前多余标签再重试');
      return false;
    }
    final yes = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('恢复上次${_previous.length}个标签？'),
        content: SingleChildScrollView(
          child: Text(
            '${_previous.map((tab) => '${tab.title}\n${browserLocalHtmlDisplayLabel(tab.url)}').join('\n\n')}\n\n重新加载网址，不恢复表单、滚动和返回栈。',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('暂不恢复'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('恢复标签组'),
          ),
        ],
      ),
    );
    // 取消不改当前网页和旧恢复集合。
    if (yes != true || !mounted || _changing) return false;
    // 确认期间其它操作可能改变集合，追加前重新核对 12 个标签资源上限。
    if (_previous.length + _tabs.length > _maxTabs) {
      _message('当前网页已变化，恢复后超过12个标签，请先关闭多余标签');
      return false;
    }
    // 恢复准备覆盖异步暂停和创建，避免并发标签操作改变目标。
    setState(() => _changing = true);
    // 原生暂停失败保留错误反馈，不能把准备阶段当作恢复完成。
    try {
      await _tabs[_selected].key.currentState?.pauseForTabChange();
      // 异步暂停后工作区可能已结束，不再创建新的原生视图。
      if (!mounted) return false;
      // 暂停成功后整批发布追加标签与选中位置，避免显示半组恢复结果。
      setState(() {
        final first = _tabs.length;
        // 每条保存网址新建独立视图并追加到尾部，不移除已有标签。
        for (final tab in _previous) {
          _tabs.add(_BrowserTab(++_nextId, tab.url));
        }
        _selected = first;
      });
      _publish();
      _saveSession();
      return true;
    } catch (_) {
      // 恢复准备失败保留已有集合，不能冒充已经全部重载。
      _message('标签组未能恢复，请重试');
      return false;
    } finally {
      // 成功或失败均解锁，网页原有暂停规则由激活页重新同步。
      if (mounted) setState(() => _changing = false);
    }
  }

  /// 固定本次网址集合再串行写入，失败不反过来影响网页导航。
  void _saveSession() {
    // 旧快照没有成功读出时不覆盖，错误可从管理入口重试。
    if (!_sessionReady) return;
    _sessionDebounce?.cancel();
    final snapshot = [
      // 固定当前控制器的最新元数据，排队期间不再读取可变标签集合。
      for (final tab in _tabs)
        (
          url: tab.key.currentState?.tabUrl ?? tab.url,
          title: tab.key.currentState?.tabTitle ?? tab.title,
        ),
    ];
    _sessionQueue = _sessionQueue
        .then((_) async {
          await BrowserSessionStore.save(snapshot);
          _sessionError = null;
        })
        .catchError((Object _) {
          // 本次恢复元数据保存失败不改变原网页，用户下次重开仍可读取上次成功快照。
          _sessionError = '标签组未能保存，请在标签管理查看或重试';
          _message(_sessionError!);
        });
  }

  /// 退后台暂停每个原生标签，恢复前台仍只有当前标签取得可见资格。
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 退后台立即排入最新快照，不等防抖计时器，降低系统回收前遗漏网址的机会。
    if (state != AppLifecycleState.resumed) _saveSession();
    // 每个标签根据自己的active和路由重新判定，不让离屏页在前台恢复后发声。
    for (final tab in _tabs) {
      unawaited(tab.key.currentState?.resumeTab() ?? Future<void>.value());
    }
  }

  /// 标签选择器只监听元数据，不让每次页面标题变化重建整组WebView。
  void _publish() {
    _view.value = List.unmodifiable(_tabs);
    _sessionDebounce?.cancel();
    _sessionDebounce = Timer(const Duration(milliseconds: 600), _saveSession);
  }

  /// 标签操作错误属于工作区，不允许后台网页向其他模块弹提示。
  void _message(String text) {
    // 页面已离开则不再使用旧context，关闭列表仍保留在数据库。
    if (mounted)
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  /// 新标签创建前暂停当前页，保留旧页现场，不复制Cookie或历史栈为新业务数据。
  Future<bool> _newTab({String? url}) async {
    // 原生WebView资源有预算，达到上限明确拒绝，不自动丢弃其他网页表单。
    if (_changing || !mounted) return false;
    // 达到原生视图预算时明确拒绝，不能擅自丢弃用户另一个标签的表单。
    if (_tabs.length >= _maxTabs) {
      _message('同时最多打开$_maxTabs个标签，请先关闭不需要的标签');
      return false;
    }
    // 从暂停当前页开始锁住集合，连点不会创建多个重复标签。
    setState(() => _changing = true);
    try {
      await _tabs[_selected].key.currentState?.pauseForTabChange();
      // 切换准备期间工作区已离开时不再分配新的原生视图。
      if (!mounted) return false;
      // 只有当前页已暂停且宿主仍在才加入新身份，原控制器继续保留。
      setState(() {
        _tabs.add(_BrowserTab(++_nextId, url));
        _selected = _tabs.length - 1;
      });
      _publish();
      return true;
    } catch (error) {
      // 新标签准备失败保留当前集合，不能误报已经新增。
      _message('新标签未创建：$error');
      return false;
    } finally {
      // 成功或失败均解锁，当前标签可继续浏览或重新新建。
      if (mounted) setState(() => _changing = false);
    }
  }

  /// 任意已存在标签可直接切换，控制器身份和前进后退栈不因列表位置变化而重建。
  Future<bool> _switch(int id) async {
    final index = _tabs.indexWhere((tab) => tab.id == id);
    // 旧选择器可能持有已关闭身份，不能退回随便一个标签。
    if (_changing || index < 0 || !mounted) return false;
    // 已是当前页无需暂停和重载，选择器可直接返回网页。
    if (index == _selected) return true;
    // 标签切换等待媒体暂停期间冻结集合，目标下标不能被并发关闭改变。
    setState(() => _changing = true);
    try {
      await _tabs[_selected].key.currentState?.pauseForTabChange();
      // 只发布当前还存在的目标，关闭过程与切换共用同一操作锁。
      if (!mounted) return false;
      // 只改变激活下标，GlobalKey确保原WebView和历史栈不重建。
      setState(() => _selected = index);
      _publish();
      return true;
    } catch (error) {
      // 暂停失败保持原激活页，不能显示标签已切换的假状态。
      _message('标签未切换：$error');
      return false;
    } finally {
      // 所有结果均释放切换锁，原标签的输入不受影响。
      if (mounted) setState(() => _changing = false);
    }
  }

  /// 关闭前冻结实际网址，先保存最近关闭再卸载，失败保留原标签供用户重试。
  Future<bool> _close(int id) async {
    final index = _tabs.indexWhere((tab) => tab.id == id);
    // 同时只能处理一次集合变化，不能关闭已经被其他动作移除的身份。
    if (_changing || index < 0 || !mounted) return false;
    // 关闭覆盖持久化与原生清理，其他按钮不得提前改变标签集合。
    setState(() => _changing = true);
    final tab = _tabs[index];
    final state = tab.key.currentState;
    // URL快照、关闭记录和原生卸载均有错误反馈，失败尽量保留原标签。
    try {
      final url = state?.tabUrl ?? tab.url,
          title = state?.tabTitle ?? tab.title;
      await state?.pauseForTabChange();
      await BrowserClosedTabs.addAll([(url: url, title: title)]);
      await state?.releaseForClose();
      // 只有最近关闭记录保存完成才真正删除UI标签，不丢失可恢复网址。
      if (!mounted) return false;
      // UI移除只在关闭记录保存完成后发生，且尽量保持原选中身份。
      setState(() {
        final selectedId = _tabs[_selected].id;
        _tabs.removeAt(index);
        // 最后一个标签关闭后给出新的默认页，不留下空白工作区。
        if (_tabs.isEmpty) _tabs.add(_BrowserTab(++_nextId, null));
        final retained = _tabs.indexWhere((item) => item.id == selectedId);
        _selected = retained >= 0
            ? retained
            : (index - 1).clamp(0, _tabs.length - 1);
      });
      _publish();
      return true;
    } catch (error) {
      // 未完成关闭仍保留标签并恢复原可见性，网址记录不会冒充网页现场。
      _message('标签未关闭：$error');
      await state?.resumeTab();
      return false;
    } finally {
      // 关闭失败同样释放工作区锁，避免一次异常困住全部标签。
      if (mounted) setState(() => _changing = false);
    }
  }

  /// 当前标签退无可退时关闭它；只剩一个标签时退出工作区返回原工具。
  Future<void> _tabBack() async {
    // 其他集合操作期间不插入第二次返回，避免关闭错误的当前身份。
    if (_changing || !mounted) return;
    // 多标签返回关闭当前页，最后一页才返回原工具，不丢弃其他存活标签。
    if (_tabs.length > 1) {
      await _close(_tabs[_selected].id);
    } else {
      // 没有其他标签可保留时执行整工作区关闭流程。
      await _exit();
    }
  }

  /// 退出工作区将现有HTTP标签记录为最近关闭，再停止各页，返回调用方工具。
  Future<void> _exit() async {
    // 关闭流程互斥，不能在全屏恢复或保存元数据期间重复退出。
    if (_changing || !mounted) return;
    // 退出锁覆盖所有标签停止及关闭元数据写入，防止系统返回重入。
    setState(() => _changing = true);
    // 先存可恢复URL再卸载视图，持久化失败时原工作区仍可重试。
    try {
      final entries = [
        // 每个标签取控制器最新值，避免上一帧标题快照遗漏重定向。
        for (final tab in _tabs)
          (
            url: tab.key.currentState?.tabUrl ?? tab.url,
            title: tab.key.currentState?.tabTitle ?? tab.title,
          ),
      ];
      await BrowserClosedTabs.addAll(entries);
      _saveSession();
      await _sessionQueue;
      // 关闭所有原生标签前先停止各自网络/媒体，不把离屏声音遗留给原工具。
      for (final tab in _tabs) {
        await tab.key.currentState?.releaseForClose();
      }
      // 只有仍在当前工作区时返回，原业务模块不承担浏览器恢复状态。
      if (mounted) Navigator.of(context).pop();
    } catch (error) {
      // 退出未完成留在当前工作区，不误报已经返回原工具。
      _message('浏览器未关闭：$error');
      await _tabs[_selected].key.currentState?.resumeTab();
    } finally {
      // 已返回的路由不再更新，仍留在工作区时恢复按钮资格。
      if (mounted) setState(() => _changing = false);
    }
  }

  /// 用户明确选择才重新加载关闭页网址，新标签未创建时原关闭记录不移除。
  Future<bool> _recent() async {
    // 系统标签操作尚未返回时不叠加恢复路由。
    if (_changing || !mounted) return false;
    try {
      await _tabs[_selected].key.currentState?.pauseForTabChange();
      // 父路由可能已离开，不能继续打开依赖旧context的管理页。
      if (!mounted) return false;
      final item = await Navigator.of(context).push<BrowserClosedTab>(
        MaterialPageRoute(builder: (_) => const BrowserClosedTabsPage()),
      );
      // 取消不删除关闭项，也不创建默认空标签。
      if (!mounted || item == null) return false;
      final created = await _newTab(url: item.url);
      // 真正加入工作区后才删除持久关闭记录，不能反过来先丢掉恢复依据。
      if (!created) return false;
      // 创建新身份与移除旧关闭项分开反馈，后者失败也不能谎称新标签没建。
      try {
        await BrowserClosedTabs.remove(item.id);
      } catch (error) {
        // 已创建页保持打开，关闭元数据删除失败允许用户之后清理。
        _message('新标签已创建，但关闭列表尚未移除该条目：$error');
      }
      return true;
    } catch (error) {
      // 恢复准备失败不改变当前网页，也不删除原关闭记录。
      _message('最近关闭页未打开：$error');
      return false;
    } finally {
      // 返回工作区只恢复当前标签，其他页仍保持离屏暂停。
      if (mounted) await _tabs[_selected].key.currentState?.resumeTab();
    }
  }

  /// 选择器以元数据列表展示全部存活标签，关闭可连续操作而非只回到上一页。
  Future<void> _showTabs() async {
    // 选择器防重入，独立于网页加载锁，正在加载的标签仍可被关闭。
    if (_managerOpen || _changing || !mounted) return;
    _managerOpen = true;
    // 保留并展示最近保存错误，用户可继续浏览并通过恢复入口重试读取旧组。
    if (_sessionError != null) _message(_sessionError!);
    try {
      await _tabs[_selected].key.currentState?.pauseForTabChange();
      // 暂停完成后页面仍在才打开选择器。
      if (!mounted) return;
      await Navigator.of(context).push<void>(
        MaterialPageRoute(
          builder: (_) => _TabsManager(
            tabs: _view,
            activeId: () => _tabs[_selected].id,
            onSwitch: _switch,
            onClose: _close,
            onNew: () => _newTab(),
            onRecent: _recent,
            onRestoreGroup: _restorePrevious,
          ),
        ),
      );
    } catch (error) {
      // 选择器未打开仍保留当前标签的浏览现场。
      _message('标签列表未打开：$error');
    } finally {
      _managerOpen = false;
      // 关闭管理路由后重新获得前台资格的只有当前激活标签。
      if (mounted) await _tabs[_selected].key.currentState?.resumeTab();
    }
  }

  /// 元数据监听结束后释放；WebView由各标签State按原平台生命周期清理。
  @override
  void dispose() {
    // 退出前补写最新成功取得的元数据；不依赖路由销毁后再访问WebView状态。
    _sessionDebounce?.cancel();
    _saveSession();
    WidgetsBinding.instance.removeObserver(this);
    _view.dispose();
    super.dispose();
  }

  /// 同一路由只让激活标签拦截返回，隐藏标签仍持有原控制器和独立导航状态。
  @override
  Widget build(BuildContext context) {
    // 读取会话快照期间 _tabs 为空：只显示短暂进度圈，不先创建并闪出一个 Bing 新标签，也避免下标越界。
    if (_tabs.isEmpty) {
      return const Scaffold(
        body: Center(child: CircularProgressIndicator()),
      );
    }
    return IndexedStack(
      index: _selected,
      children: [
        // 使用固定GlobalKey而非列表下标，关闭前面标签不影响后面WebView身份。
        for (final tab in _tabs)
          BrowserTabPage(
            key: tab.key,
            initialUrl: tab.initialUrl,
            active: tab.id == _tabs[_selected].id,
            tabCount: _tabs.length,
            workspaceBusy: _changing,
            onNewTab: () => unawaited(_newTab()),
            onShowTabs: () => unawaited(_showTabs()),
            onClosedTabs: () => unawaited(_recent()),
            onCloseWorkspace: _exit,
            onTabBack: _tabBack,
            onInfoChanged: (url, title) {
              // 捕获标签对象而非可变下标，关闭前面的页后迟到事件也不会串号或越界。
              if (!mounted || !_tabs.contains(tab)) return;
              tab.url = url;
              tab.title = title;
              _publish();
            },
          ),
      ],
    );
  }
}

/// 标签选择器不持有WebView，不通过重新加载网址来假装保留原标签。
class _TabsManager extends StatefulWidget {
  /// 集合和元数据来自工作区，所有修改回到其唯一操作锁。
  const _TabsManager({
    required this.tabs,
    required this.activeId,
    required this.onSwitch,
    required this.onClose,
    required this.onNew,
    required this.onRecent,
    required this.onRestoreGroup,
  });
  final ValueNotifier<List<_BrowserTab>> tabs;
  final int Function() activeId;
  final Future<bool> Function(int) onSwitch, onClose;
  final Future<bool> Function() onNew, onRecent;
  final Future<bool> Function() onRestoreGroup;

  /// 按钮等待真实操作结束，集合变化不能重复打开或关闭同一身份。
  @override
  State<_TabsManager> createState() => _TabsManagerState();
}

class _TabsManagerState extends State<_TabsManager> {
  bool _busy = false;

  /// 关闭留在列表便于连续清理；切换和新建成功才回到网页。
  Future<void> _run(
    Future<bool> Function() action, {
    required bool returnToPage,
  }) async {
    // 同一选择器同时只允许一个异步动作，防止目标身份在等待期间漂移。
    if (_busy) return;
    // 菜单等待工作区确认前冻结所有行，不能重复关闭或切换同一身份。
    setState(() => _busy = true);
    try {
      final done = await action();
      // 只有成功动作才离开列表，失败仍可重试或选择别页。
      if (mounted && done && returnToPage) Navigator.pop(context);
    } finally {
      // 操作失败留在选择器时解锁，成功已关闭时不访问旧页面。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 每个标签单独列标题和网址，当前项带选中标记，关闭与切换是不同按钮。
  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_busy,
    child: Scaffold(
      appBar: AppBar(
        title: const Text('标签页'),
        actions: [
          IconButton(
            tooltip: '恢复上次标签组',
            onPressed: _busy
                ? null
                : () => _run(widget.onRestoreGroup, returnToPage: true),
            icon: const Icon(Icons.tab_unselected),
          ),
          IconButton(
            tooltip: '最近关闭页',
            onPressed: _busy
                ? null
                : () => _run(widget.onRecent, returnToPage: true),
            icon: const Icon(Icons.restore),
          ),
          IconButton(
            tooltip: '新建标签',
            onPressed: _busy
                ? null
                : () => _run(widget.onNew, returnToPage: true),
            icon: const Icon(Icons.add),
          ),
        ],
      ),
      body: ValueListenableBuilder<List<_BrowserTab>>(
        valueListenable: widget.tabs,
        builder: (context, tabs, _) => ListView.separated(
          itemCount: tabs.length,
          separatorBuilder: (_, _) => const Divider(height: 1),
          itemBuilder: (context, index) {
            final tab = tabs[index];
            return ListTile(
              selected: tab.id == widget.activeId(),
              leading: Icon(
                tab.id == widget.activeId() ? Icons.tab : Icons.tab_outlined,
              ),
              title: Text(
                tab.title.isEmpty
                    ? (tab.url.isEmpty
                          ? '新标签'
                          : browserLocalHtmlDisplayLabel(tab.url))
                    : tab.title,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              subtitle: Text(
                browserLocalHtmlDisplayLabel(tab.url),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              onTap: _busy
                  ? null
                  : () =>
                        _run(() => widget.onSwitch(tab.id), returnToPage: true),
              trailing: IconButton(
                tooltip: '关闭此标签',
                onPressed: _busy
                    ? null
                    : () => _run(
                        () => widget.onClose(tab.id),
                        returnToPage: false,
                      ),
                icon: const Icon(Icons.close),
              ),
            );
          },
        ),
      ),
    ),
  );
}
