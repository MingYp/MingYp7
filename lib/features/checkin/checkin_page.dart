// ─────────────────────────────────────────────────────────────
// 职责：签到中心列表概览、搜索筛选、稳定 id 选中及签到/单次备注写操作协调。
// 对外入口：CheckinPage；网站跳转经 onOpenSite，目标 App 经模块内平台适配打开。
// 取舍：归档页复用同一页面但禁用签到；编辑/月历/历史/排序拆成模块内组件；
//       操作全程互斥，保存错误与提醒同步错误分开，避免数据已落库却误报失败。
//       恢复前台与跨午夜重载，日期取当前本地日，不长期缓存“今天”。
// ─────────────────────────────────────────────────────────────

import 'dart:async';

import 'package:flutter/material.dart';

import '../../theme/app_empty_state.dart';

import 'package:flutter/services.dart';

import '../../platform/home_widget_sync.dart';
import '../../theme/app_widgets.dart';
import '../../pages/tool_switcher.dart';
import '../../toolbox/menu_visibility_store.dart';
import '../../toolbox/menu_visibility_sheet.dart';
import 'checkin_apps.dart';
import 'checkin_goals_page.dart';
import 'checkin_categories.dart';
import 'checkin_domain.dart';
import 'checkin_editor.dart';
import 'checkin_notifications.dart';
import 'checkin_repository.dart';
import 'checkin_widgets.dart';
import 'cumulative_goal_page.dart';
import 'wishlist_page.dart';
import 'daily_mood_page.dart';
import 'day_memories_page.dart';
import 'checkin_heatmap_page.dart';
import 'flashcard_page.dart';

// 记忆主页「记忆管理」菜单可隐藏的项目；固定「菜单显示设置…」不在其中。
const List<MenuVisibilityOption> _checkinMenuVisibilityOptions =
    <MenuVisibilityOption>[
      MenuVisibilityOption(key: 'refresh', label: '刷新数据与提醒状态'),
      MenuVisibilityOption(key: 'goals', label: '数值目标'),
      MenuVisibilityOption(key: 'heatmap', label: '年度打卡热力图'),
      MenuVisibilityOption(key: 'mood', label: '每日心情'),
      MenuVisibilityOption(key: 'flashcards', label: '记忆卡片'),
      MenuVisibilityOption(key: 'cumulative', label: '累计目标'),
      MenuVisibilityOption(key: 'wishlist', label: '心愿单（积分兑换）'),
      MenuVisibilityOption(key: 'categories', label: '管理分类'),
      MenuVisibilityOption(key: 'sort', label: '分组拖动排序'),
      MenuVisibilityOption(key: 'archive', label: '归档项目'),
    ];

// #region 页面入口与当前日筛选
/// 今日状态筛选独立于搜索，周 N 次仍展示每项本周进度。
enum _TodayFilter { all, dueUnsigned, signed, notDue }

/// 签到中心及归档页；网站仅用既有回调，App 通过模块内适配显式打开。
class CheckinPage extends StatefulWidget {
  /// 活跃页与归档页共享管理逻辑，避免两份界面产生规则差异。
  const CheckinPage({
    super.key,
    this.onOpenSite,
    this.archivedOnly = false,
    this.initialItemId,
    this.initialDate,
  });

  /// 时间日历只传稳定身份和所选日，修改仍回到本页的原事务入口。
  final int? initialItemId;
  final DateTime? initialDate;

  /// 由主页注入的现有网站打开回调，模块不导入浏览器。
  final ValueChanged<String>? onOpenSite;

  /// 归档页保留编辑/查看/恢复能力，但不能签到、补签或取消。
  final bool archivedOnly;

  /// 创建记忆页状态；条目快照、筛选、多选与月度状态都活在下面那个 State 里。
  @override
  State<CheckinPage> createState() => _CheckinPageState();
}
// #endregion

/// 「记忆」页的状态：驱动卡片列表、月度概览、筛选、多选批量操作与跨夜刷新。
///
/// 三条贯穿全局的设计：
/// 1. **快照驱动**——所有展示都读同一份仓库快照，避免卡片与概览数字不一致；
/// 2. **稳定 ID**——选中与勾选都按数据库 ID 记录，不随排序下标漂移；
/// 3. **单一操作锁**——读写共用一把锁，生命周期刷新只排队，不覆盖进行中的操作。
class _CheckinPageState extends State<CheckinPage> with WidgetsBindingObserver {
  // #region 快照、选中与生命周期
  final TextEditingController _searchController = TextEditingController();
  // 仓库快照统一驱动卡片、概览和详情，选中 id 不随排序下标漂移。
  List<CheckinEntry> _entries = <CheckinEntry>[];
  int? _selectedId;
  // 多选保留勾选瞬间的稳定 ID/版本，不因惰性列表构建或筛选自动增加项目。
  final Map<int, int> _batchRevisions = <int, int>{};
  List<CheckinCategory> _categories = <CheckinCategory>[];
  bool _multiSelecting = false;
  // -1 为全部分类，0 为未分类；其他值是稳定分类 ID，数据库没有哨兵行。
  int _categoryFilter = -1;
  late DateTime _today;
  late int _year;
  late int _month;
  Timer? _midnightTimer;
  Animation<double>? _coverAnimation;
  bool _wasCovered = false;
  bool _notificationPermissionDenied = false;
  String _query = '';
  _TodayFilter _filter = _TodayFilter.all;
  // 读写共享互斥锁，生命周期刷新只排队，不覆盖仍在处理的操作。
  bool _loaded = false;
  bool _busy = false;
  bool _refreshQueued = false;
  bool _queuedSync = false;
  String? _loadError;

  /// 首帧前注册生命周期观察者、确定当前日、安排跨夜刷新并首次加载数据。
  ///
  /// 首次加载带 `syncNotifications: true`：进入页面时就校对一次提醒，
  /// 避免用户昨天设的提醒今天还在按旧计划响。
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _today = DateTime.now();
    _selectedId = widget.initialItemId;
    _year = (widget.initialDate ?? _today).year;
    _month = (widget.initialDate ?? _today).month;
    _scheduleMidnight();
    unawaited(_refresh(syncNotifications: true));
    unawaited(_loadMenuVisibility());
  }

  /// 预读共享菜单隐藏配置，完成后刷新以便菜单使用最新值。
  Future<void> _loadMenuVisibility() async {
    await MenuVisibilityStore.instance.ensureLoaded();
    if (mounted) setState(() {});
  }

  /// 打开记忆管理菜单显示设置并保存；只改菜单显示，不动打卡或提醒。
  Future<void> _openMenuVisibility() async {
    await MenuVisibilityStore.instance.ensureLoaded();
    if (!mounted) return;
    final List<String>? hidden = await showMenuVisibilitySheet(
      context,
      title: '记忆菜单显示设置',
      options: _checkinMenuVisibilityOptions,
      hiddenKeys: MenuVisibilityStore.instance.hiddenFor('checkin').toList(),
    );
    if (hidden == null || !mounted) return;
    try {
      await MenuVisibilityStore.instance.saveScope('checkin', hidden);
      if (!mounted) return;
      setState(() {});
      _message('菜单显示设置已保存');
    } catch (error) {
      if (mounted) _message('保存菜单显示设置失败：$error');
    }
  }

  /// 外层切换「归档视图」时清空多选，避免把普通页的勾选带到归档页。
  ///
  /// 不能只依赖路由切换：同一个入口也可能原地切换视图，那时不会重建页面。
  @override
  void didUpdateWidget(covariant CheckinPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 同入口被外层切换归档视图时同样清选，不依赖一定通过独立路由换页。
    if (oldWidget.archivedOnly != widget.archivedOnly) _clearBatch();
  }

  /// 依赖变化时监听本路由的「被覆盖」动画，用来识别「从浏览器回来」。
  ///
  /// 网站回调是 void 无法 await，所以用路由被推开/收回的动画状态判断：
  /// 推走时记下，收回时说明用户回来了，刷新一次数据。
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final Animation<double>? animation = ModalRoute.of(context)
        ?.secondaryAnimation;
    if (identical(animation, _coverAnimation)) return;
    _coverAnimation?.removeStatusListener(_onCoverStatus);
    _coverAnimation = animation;
    _coverAnimation?.addStatusListener(_onCoverStatus);
  }

  /// 路由覆盖动画的状态回调：被覆盖时记住，收回时刷新。
  ///
  /// `_wasCovered` 用来排除「页面刚建立就开始收回」这种没有真正离开过的情况。
  void _onCoverStatus(AnimationStatus status) {
    // 网站回调是 void 无法 await；观察本路由解除覆盖即可识别浏览器返回。
    // 被推走/已推走：标记「曾经被覆盖」，之后收回才算真的回来。
    if (status == AnimationStatus.forward ||
        status == AnimationStatus.completed) {
      _wasCovered = true;
      // 已经收回且之前确实被覆盖过：用户从浏览器/子页面回来了，刷新数据。
    } else if (status == AnimationStatus.dismissed && _wasCovered) {
      _wasCovered = false;
      if (mounted) unawaited(_refresh());
    }
  }

  /// 销毁时摘掉观察者、动画监听与跨夜计时器，并释放搜索控制器。
  ///
  /// 顺序上先断通知源再释放资源：否则回调可能在控制器释放后被触发。
  @override
  void dispose() {
    // 后台/跨夜/路由回调不再触达已卸载界面，控制器只在卸载时释放。
    WidgetsBinding.instance.removeObserver(this);
    _coverAnimation?.removeStatusListener(_onCoverStatus);
    _midnightTimer?.cancel();
    _searchController.dispose();
    super.dispose();
  }

  /// 应用回到前台时重新取当前日与仓库数据。
  ///
  /// 三种情况都会走到这里：从浏览器返回、用户刚授权通知、以及隔夜后回来。
  /// 统一重新读一次可以一并覆盖，不必分别判断。
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      // 浏览器返回、通知授权或后台恢复都重新取当前日与仓库，避免陈旧状态。
      _scheduleMidnight();
      unawaited(_refresh(syncNotifications: true));
    }
  }

  /// 安排一次「跨夜」定时刷新。
  ///
  /// 记忆页的「今天」随时间变化：过了零点，昨天的打卡不该再算今天。
  /// 这里算到下一个零点再加 1 秒，避免正好卡在边界上取到旧日期；
  /// 触发后重新安排下一次，形成每天一次的循环。
  void _scheduleMidnight() {
    _midnightTimer?.cancel();
    final DateTime now = DateTime.now();
    final DateTime midnight = DateTime(now.year, now.month, now.day + 1);
    _midnightTimer = Timer(
      midnight.difference(now) + const Duration(seconds: 1),
      () {
        // 页面已销毁就不再续期，避免留下永远运行的计时器。
        if (!mounted) return;
        // 先排下一次，再刷新；这样即使刷新抛错，跨夜机制也不会断掉。
        _scheduleMidnight();
        unawaited(_refresh());
      },
    );
  }

  /// 按数据库 ID 在快照里找条目；找不到返回 null。
  ///
  /// 用 ID 而不是列表下标：排序、筛选、批量操作都会改变顺序，
  /// 用下标会在这些操作后指向错误的条目。
  CheckinEntry? _findEntry(int id) {
    for (final CheckinEntry entry in _entries) {
      if (entry.item.id == id) return entry;
    }
    return null;
  }

  /// 页面内轻提示；页面已销毁时静默丢弃。
  void _message(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }
  // #endregion

  // #region 单一操作锁与分离的数据/通知错误
  Future<void> _loadData({bool syncNotifications = false}) async {
    final snapshot = await CheckinRepository.loadSnapshot();
    final List<CheckinEntry> entries = snapshot.entries;
    if (!mounted) return;
    // 加载成功：替换项目与分类快照，并丢弃指向已变更分类的筛选条件。
    setState(() {
      _entries = entries;
      _categories = snapshot.categories;
      if (_categoryFilter > 0 &&
          !_categories.any((category) => category.id == _categoryFilter)) {
        _categoryFilter = -1;
        _clearBatch();
      }
      _today = DateTime.now();
      _loaded = true;
      _loadError = null;
      // 选择按 id 保留，重排或筛选不会把月历错配到另一个项目。
      if (_selectedId != null && _findEntry(_selectedId!) == null) {
        _selectedId = null;
      }
    });
    if (syncNotifications) {
      try {
        // 全量包含归档，由通知模块统一过滤并合并相同时间的当日适用项目。
        await CheckinNotifications.sync(
          entries.map((CheckinEntry entry) => entry.item).toList(),
        );
      } catch (error) {
        _message('数据已保存，提醒安排失败：$error');
      }
      try {
        final bool configured = entries.any(
          (CheckinEntry entry) =>
              !entry.item.isArchived && entry.item.reminderMinutes != null,
        );
        final bool denied =
            configured && !await CheckinNotifications.notificationsAllowed();
        if (mounted) setState(() => _notificationPermissionDenied = denied);
      } catch (error) {
        _message('数据与提醒设置已保留，检查系统通知权限失败：$error');
      }
    }
  }

  Future<void> _refresh({bool syncNotifications = false}) async {
    if (!mounted) return;
    if (_busy) {
      // 权限弹窗恢复前台与写入可能交错，只排队重载，避免并发读覆盖新快照。
      _refreshQueued = true;
      _queuedSync = _queuedSync || syncNotifications;
      return;
    }
    // 实际首屏/手动/生命周期刷新才清选；排队不干扰仍在确认或提交的冻结选区。
    setState(() {
      _busy = true;
      _clearBatch();
    });
    try {
      await _loadData(syncNotifications: syncNotifications);
    } catch (error) {
      if (!mounted) return;
      // 加载失败：刷新「今天」并记下错误，已有列表保留供查看但不能写入。
      setState(() {
        _today = DateTime.now();
        _loadError = '加载打卡数据失败：$error';
      });
      if (_loaded) _message(_loadError!);
    } finally {
      _finishOperation();
    }
  }

  /// 结束一次操作：解锁，并执行排队中的刷新。
  ///
  /// 排队机制解决的是「操作进行中又收到刷新请求」的场景：
  /// 这时**不能并发刷新**（会覆盖正在使用的新快照），
  /// 只能记下来，等锁释放后再补一次。
  void _finishOperation() {
    // 页面已销毁就什么都不做，避免对已卸载状态 setState。
    if (!mounted) return;
    setState(() => _busy = false);
    // 有排队请求才补刷新，并把当时的「是否同步提醒」参数一起带过去。
    if (_refreshQueued) {
      final bool sync = _queuedSync;
      _refreshQueued = false;
      _queuedSync = false;
      unawaited(_refresh(syncNotifications: sync));
    }
  }

  /// 所有写操作的统一外壳：前置校验 → 上锁 → 执行 → 解锁。
  ///
  /// 两层校验缺一不可：
  /// - `requiresFreshData`：数据没成功加载就不许写，避免在错误快照上做修改；
  /// - `_busy`：已有操作在进行就拒绝，避免连点重复提交。
  /// 抛错统一转成可读提示，并把结果收敛为 bool 交给调用方。
  Future<bool> _perform(
    String failure,
    Future<bool> Function() operation, {
    bool requiresFreshData = true,
  }) async {
    if (!mounted) return false;
    // 数据未加载成功或有加载错误：拒绝写入，并明确告诉用户先刷新。
    if (requiresFreshData && (!_loaded || _loadError != null)) {
      _message('数据未成功加载，请先刷新；本次没有写入。');
      return false;
    }
    // 已有操作在进行：拒绝并发写，提示稍候而不是静默失败。
    if (_busy) {
      _message('正在处理上一项操作，请稍候。');
      return false;
    }
    // 从确认弹窗到写入和重载都锁住，连点不会重复弹窗或反向切换签到。
    setState(() => _busy = true);
    try {
      return await operation();
    } catch (error) {
      // 失败统一提示，但不重置加载状态——数据本身可能还是好的。
      _message('$failure：$error');
      return false;
    } finally {
      _finishOperation();
    }
  }

  /// 写入成功后的重新加载。
  ///
  /// 关键措辞：这里失败**不能**说成「保存失败」。数据其实已经写进库了，
  /// 只是列表没读回来；说错会让用户重复提交，产生重复数据。
  Future<void> _reloadAfterSave({bool syncNotifications = true}) async {
    try {
      await _loadData(syncNotifications: syncNotifications);
    } catch (error) {
      // 已提交数据不误报保存失败，但旧快照不能继续危险写，必须成功刷新后恢复。
      if (mounted) setState(() => _loadError = '数据已保存，刷新失败：$error');
      _message('数据已保存，刷新失败${syncNotifications ? '，提醒尚未同步' : ''}，请重试：$error');
    }
  }
  // #endregion

  // #region 编辑、归档、删除与排序
  /// 新增或编辑一条记忆项目；id 为空表示新增。
  ///
  /// 表单在弹窗内等待事务结果：保存失败时错误显示在表单里、输入不丢失，
  /// 用户改完可以接着提交，不用重新填一遍。
  Future<void> _edit([int? id]) async {
    await _perform('保存项目失败', () async {
      // 编辑时必须能找到原记录；找不到说明列表已过期，放弃这次编辑。
      final CheckinEntry? entry = id == null ? null : _findEntry(id);
      if (id != null && entry == null) return false;
      final CheckinEditorResult? result = await showCheckinEditor(
        context,
        item: entry?.item,
        categories: _categories,
        onSave: (result) async {
          // 保存在弹窗内等待事务成功；错误由表单显示，输入不因退场而丢失。
          if (id == null) {
            // 新增：插入后把选中切到新项目，用户能立刻看到刚建的那条。
            final item = await CheckinRepository.addItem(
              result.name,
              url: result.url,
              appPackage: result.appPackage,
              appName: result.appName,
              schedule: result.schedule,
              reminderMinutes: result.reminderMinutes,
              categoryId: result.categoryId,
            );
            if (mounted) setState(() => _selectedId = item.id);
          } else {
            // 编辑：带上原记录版本号做乐观锁，避免覆盖别处的并发修改。
            await CheckinRepository.updateItem(
              id,
              name: result.name,
              url: result.url,
              appPackage: result.appPackage,
              appName: result.appName,
              schedule: result.schedule,
              reminderMinutes: result.reminderMinutes,
              categoryId: result.categoryId,
              updateCategory: true,
              expectedRevision: entry!.item.revision,
            );
          }
        },
      );
      // 用户取消表单（result 为 null）不算失败，也不需要重载。
      if (!mounted || result == null) return false;
      await _reloadAfterSave();
      return true;
    });
  }

  /// 通用确认弹窗：返回 true 表示用户点了确认，false/null 表示取消。
  Future<bool> _confirm(String title, String text, String action) async =>
      await showDialog<bool>(
        context: context,
        builder: (BuildContext context) => AlertDialog(
          title: Text(title),
          content: Text(text),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(action),
            ),
          ],
        ),
      ) ==
      true;

  /// 处理卡片菜单里的一项操作：置顶、归档/恢复、永久删除。
  ///
  /// 编辑单独走 `_edit`（它有自己的表单流程）；其余三种都在同一把操作锁里执行。
  /// 归档与删除都先弹确认，且文案会说明「记录是否保留」——
  /// 这两个动作容易被混淆，必须让用户一眼分辨。
  Future<void> _action(int id, CheckinItemAction action) async {
    // 编辑不属于「写入 + 重载」这套流程，直接转交给表单。
    if (action == CheckinItemAction.edit) {
      await _edit(id);
      return;
    }
    await _perform('项目操作失败', () async {
      // 条目可能已被删除（列表过期），找不到就放弃。
      final CheckinEntry? entry = _findEntry(id);
      if (entry == null) return false;
      final CheckinItem item = entry.item;
      // 动作分派：edit 已在上方处理，这里只让 switch 穷尽所有枚举值。
      switch (action) {
        case CheckinItemAction.edit:
          // 上面已经处理过，这里只是让 switch 穷尽。
          return false;
        case CheckinItemAction.pin:
          // 置顶直接切换，不需要确认——它是无损且可再点一次撤销的。
          await CheckinRepository.setPinned(
            id,
            !item.isPinned,
            expectedRevision: item.revision,
          );
        case CheckinItemAction.archive:
          // 归档/恢复：文案要说清「记录与设置都保留」，与删除区分开。
          final bool confirmed = await _confirm(
            item.isArchived ? '恢复「${item.name}」？' : '归档「${item.name}」？',
            item.isArchived
                ? '打卡记录和设置会保留。恢复后可继续打卡，启用的提醒会重新安排（需系统通知权限）。'
                : '全部打卡记录与设置会保留；归档期间只能查看记录、编辑设置，不再安排提醒。',
            item.isArchived ? '恢复' : '归档',
          );
          if (!mounted || !confirmed) return false;
          await CheckinRepository.setArchived(
            id,
            !item.isArchived,
            expectedRevision: item.revision,
          );
          _message('已${item.isArchived ? '恢复' : '归档'}「${item.name}」，历史与设置保留');
        case CheckinItemAction.delete:
          // 永久删除：明确告知不可恢复，并提示「想保留历史请用归档」。
          final bool confirmed = await _confirm(
            '永久删除「${item.name}」？',
            '项目及其全部打卡记录都会删除，无法恢复。若想保留历史，请改用归档。',
            '永久删除',
          );
          if (!mounted || !confirmed) return false;
          await CheckinRepository.deleteItem(
            id,
            expectedRevision: item.revision,
          );
      }
      // 成功后才重载；失败会从 catch 抛出，不会走到这里。
      await _reloadAfterSave();
      return true;
    });
  }

  /// 打开排序页并保存新的顺序。
  ///
  /// 置顶组与普通组分别提交（接口不是跨组事务）。因此失败时
  /// **不假装回滚**，而是回头按库里的真实顺序重新加载，让界面与数据一致。
  Future<void> _sort() async {
    await _perform('保存排序失败', () async {
      // 只把当前视图对应的那一组（普通/归档）拿去排序。
      final List<CheckinItem> items = _entries
          .where(
            (CheckinEntry entry) =>
                entry.item.isArchived == widget.archivedOnly,
          )
          .map((CheckinEntry entry) => entry.item)
          .toList();
      final CheckinSortResult? result = await Navigator.of(context)
          .push<CheckinSortResult>(
            MaterialPageRoute<CheckinSortResult>(
              builder: (BuildContext context) => CheckinSortPage(items: items),
            ),
          );
      // 用户取消排序：不写任何东西。
      if (!mounted || result == null) return false;
      try {
        // 两组分别交给仓库；取消排序页绝不走到这两个持久化调用。
        if (result.pinnedIds.isNotEmpty) {
          await CheckinRepository.reorderItems(result.pinnedIds);
        }
        if (result.normalIds.isNotEmpty) {
          await CheckinRepository.reorderItems(result.normalIds);
        }
      } catch (error) {
        // 两组接口不是跨组事务，失败后以库中的真实顺序重新加载，不假装回滚。
        _message('排序未全部保存，请重试：$error');
        await _reloadAfterSave(syncNotifications: false);
        return false;
      }
      await _reloadAfterSave(syncNotifications: false);
      return true;
    });
  }

  /// 打开归档页；回来时刷新一次（归档里可能恢复或删除了项目）。
  Future<void> _openArchive() async {
    // 有操作在进行时不切页，避免两处同时写同一份数据。
    if (_busy) return;
    setState(_clearBatch);
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (BuildContext context) =>
            CheckinPage(onOpenSite: widget.onOpenSite, archivedOnly: true),
      ),
    );
    // 归档页可能改动了项目状态，回来后必须重载并同步提醒。
    if (mounted) await _refresh(syncNotifications: true);
  }

  /// 打开数值目标页；有写入时回来刷新一次概览，原打卡记录不受影响。
  Future<void> _openGoals() async {
    // 有操作在进行时不叠页，避免两处同时写同一份数据。
    if (_busy) return;
    setState(_clearBatch);
    await showCheckinGoalsPage(context);
    // 数值目标与原打卡不共用表，返回时统一刷新概览。
    if (mounted) {
      await _refresh(syncNotifications: false);
    }
  }

  /// 年度打卡仅只读统计，不改变首页的项目筛选和当前月份。
  Future<void> _openHeatmap() async {
    // 写入或多选尚未完成时不叠加统计路由，避免误认选区被保存。
    if (_busy || _multiSelecting) return;
    await Navigator.of(
      context,
    ).push<void>(MaterialPageRoute(builder: (_) => const CheckinHeatmapPage()));
  }

  /// 打开每日心情页；心情使用独立新表，返回后无需改动打卡快照。
  Future<void> _openMood() async {
    // 写入或多选尚未完成时不叠加新路由，避免误认选区被保存。
    if (_busy || _multiSelecting) return;
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(builder: (_) => const DailyMoodPage()),
    );
  }

  /// 打开记忆卡片页；自测安排与打卡记录完全独立，不产生任何签到。
  Future<void> _openFlashcards() async {
    // 写入或多选尚未完成时不叠加新路由，避免误认选区被保存。
    if (_busy || _multiSelecting) return;
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(builder: (_) => const FlashcardPage()),
    );
  }

  /// 打开累计目标页；累计记录与打卡数值目标独立存储，返回后不自动打卡。
  Future<void> _openCumulative() async {
    // 写入或多选尚未完成时不叠加新路由，避免误认选区被保存。
    if (_busy || _multiSelecting) return;
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(builder: (_) => const CumulativeGoalPage()),
    );
  }
  // #endregion

  // #region 签到、补签与可确认的历史取消
  /// 切换某一天的打勾状态：已打卡则取消（需确认），未打卡则打卡或补签。
  ///
  /// 三段校验都在写入前重做，不依赖界面上缓存的状态：
  /// 归档项目不可打卡、日期必须合法、不能给未来日期打卡。
  /// 取消比打卡危险（会删记录与备注），所以只有取消才弹确认。
  Future<bool> _toggle(int id, String key) async =>
      _perform('更改打卡失败', () async {
        // 条目可能已过期或删除。
        final CheckinEntry? entry = _findEntry(id);
        if (entry == null) return false;
        // 归档项目只读：明确提示而不是静默失败。
        if (entry.item.isArchived) {
          _message('归档项目只能查看记录，请先恢复。');
          return false;
        }
        // 日期键校验与当前日校验在写入前再次做，不依赖打开月历时缓存的日期。
        parseDateKey(key);
        final String todayKey = dateKey(DateTime.now());
        // 未来日期不允许打卡（补签只能补过去与今天）。
        if (key.compareTo(todayKey) > 0) {
          _message('不能打卡未来日期。');
          return false;
        }
        final bool signed = entry.dates.contains(key);
        // 取消打卡会删掉记录和备注，属于破坏性操作，必须确认。
        if (signed) {
          final bool confirmed = await _confirm(
            '取消 $key 的打卡？',
            '「${entry.item.name}」这一天的记录及其备注会一起删除，连续记录与月统计会重新计算。',
            '确认取消',
          );
          if (!mounted || !confirmed) return false;
        }
        await CheckinRepository.toggleSign(id, key);
        // 签到不重排提醒：用户已接受已签项目不会自动停止当天提醒。
        await _reloadAfterSave(syncNotifications: false);
        // 打卡状态变了，同步刷新桌面小组件上的今日打卡文案。
        unawaited(HomeWidgetSync.refresh());
        // 提示区分三种语义：取消、补签（过去日期）、今日打卡。
        _message(
          signed
              ? '已取消 $key 的打卡'
              : (key.compareTo(todayKey) < 0 ? '已补签 $key' : '今日打卡已记录'),
        );
        return true;
      });

  /// 打开日期选择器，把月历定位到用户选的那一天。
  ///
  /// 这里**只定位不写入**：选择器只负责跳转月份，真正打卡仍要用户点月历上的具体日期。
  /// 这样避免「选个日期就被自动打卡」这种多层弹窗绕过操作锁的情况。
  Future<void> _pickDate(int id) async {
    await _perform('选择补签日期失败', () async {
      final CheckinEntry? entry = _findEntry(id);
      // 归档或已删除的项目不能补签。
      if (entry == null || entry.item.isArchived) return false;
      final DateTime now = DateTime.now();
      final DateTime today = DateTime(now.year, now.month, now.day);
      // 初始月份取「当前显示的月份」与「今天」中较早的那个，
      // 避免用户正在翻看历史月份时被跳回本月。
      final DateTime selectedMonth = DateTime(_year, _month, 1);
      final DateTime initial = selectedMonth.isAfter(today)
          ? today
          : selectedMonth;
      final DateTime? date = await showDatePicker(
        context: context,
        initialDate: initial,
        firstDate: DateTime(1),
        lastDate: today,
        helpText: '选择打卡或补签日期（允许创建前）',
        cancelText: '取消',
        confirmText: '查看此日期',
      );
      // 用户取消：不改月份也不改选中项。
      if (!mounted || date == null) return false;
      // 选择器只定位月历，用户再点具体日期写入，避免多层弹窗绕过操作锁。
      setState(() {
        _year = date.year;
        _month = date.month;
        _selectedId = id;
      });
      _message('已定位 ${dateKey(date)}，点击月历日期即可打卡或补签。');
      return true;
    });
  }

  // 备注独立更新，绝不调用切换签到；刷新失败仍保留已提交结果并禁止继续写旧快照。
  /// 保存某一次打卡的备注。
  ///
  /// 刻意**不**走签到切换逻辑：改备注不该改变「这一天有没有打卡」。
  /// 用 expectedNote 做乐观锁，避免覆盖别处刚改过的备注。
  /// 失败时旧快照会因加载错误被禁用写入，防止继续基于过期数据操作。
  Future<bool> _saveRecordNote(int id, CheckinRecord record, String note) =>
      _perform('保存备注失败', () async {
        final CheckinEntry? entry = _findEntry(id);
        // 归档或已删除的项目不能改备注。
        if (entry == null || entry.item.isArchived) {
          _message('归档或已删除项目不能编辑打卡备注。');
          return false;
        }
        await CheckinRepository.updateRecordNote(
          itemId: id,
          recordId: record.id,
          note: note,
          // 带上原备注做乐观锁：不一致说明有人先改了，事务会拒绝。
          expectedNote: record.note,
        );
        await _reloadAfterSave(syncNotifications: false);
        _message('打卡备注已保存');
        return true;
      });

  /// 打开某条项目的历史详情页。
  ///
  /// 归档项目传入 null 回调，直接禁用「取消打卡」与「改备注」两个入口——
  /// 归档是只读视图，能力应该在这里就收掉，而不是等用户点了再拒绝。
  Future<void> _history(int id) async {
    // 有操作在进行时不切页。
    if (_busy) return;
    final CheckinEntry? entry = _findEntry(id);
    if (entry == null) return;
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (BuildContext context) => CheckinHistoryPage(
          entry: entry,
          onCancel: entry.item.isArchived
              ? null
              : (CheckinRecord record) => _toggle(id, record.date),
          onSaveNote: entry.item.isArchived
              ? null
              : (CheckinRecord record, String note) =>
                    _saveRecordNote(id, record, note),
        ),
      ),
    );
    // 历史页里可能取消了打卡或改了备注，回来刷新一次。
    if (mounted) await _refresh();
  }

  /// 切换月历显示月份，delta 为 -1/+1。
  ///
  /// 用 `DateTime(year, month + delta, 1)` 而不是手工加减月份：
  /// 这样跨年（12 月 +1）会自动进位，不需要额外判断。
  void _shiftMonth(int delta) {
    final DateTime date = DateTime(_year, _month + delta, 1);
    setState(() {
      _year = date.year;
      _month = date.month;
    });
  }

  /// 把月历跳回当前月份。
  void _currentMonth() {
    final DateTime now = DateTime.now();
    setState(() {
      _year = now.year;
      _month = now.month;
    });
  }

  /// 打开项目绑定的 App（如签到类应用）。
  ///
  /// 只负责「启动」这一件事，**绝不**代用户自动打卡：
  /// 是否算签到仍由用户自己回来点，避免把「打开了 App」当成「完成了任务」。
  Future<void> _openApp(int id) async {
    await _perform('打开 App 失败，请稍后重试', () async {
      // 始终按稳定 id 读取当前保存目标，归档不限制打开，但绝不记录自动签到。
      final CheckinItem? item = _findEntry(id)?.item;
      // 没绑 App 或找不到项目，什么都不做。
      if (item == null || !item.hasApp) return false;
      try {
        await CheckinApps.openApp(item.appPackage!);
        return true;
      } on PlatformException catch (error) {
        // 卸载或失去启动入口只反馈错误，保留项目选择供用户明确更换或清除。
        // 这里不清空已保存的包名：用户可能只是暂时卸载，重装后还能用。
        _message(error.message ?? '未安装或不可启动，请重新选择。');
        return false;
      }
    });
  }

  /// 打开项目绑定的网站。
  ///
  /// 回调由主页注入，本模块不导入浏览器——避免「记忆」模块反向依赖「上网」模块。
  void _openSite(String url) {
    // 有操作在进行时不跳转，避免未保存的编辑被带走。
    if (_busy) return;
    try {
      widget.onOpenSite?.call(url);
    } catch (error) {
      _message('打开网站失败：$error');
    }
  }
  // #endregion

  // #region 稳定多选与单层分类管理
  /// 清选只影响界面，搜索/分类/今日筛选/刷新/换归档视图均显式调用，不隐含写入。
  void _clearBatch() {
    _batchRevisions.clear();
    _multiSelecting = false;
  }

  /// 进入多选时可从长按选入单项，不把屏幕上其他项目自动选中。
  /// 进入多选模式；可顺带勾选触发它的那一项。
  ///
  /// 数据未成功加载或有错误时禁止进入：多选之后会批量写入，
  /// 基于过期快照批量操作风险最高。
  void _enterMultiSelect([CheckinItem? item]) {
    if (_busy || !_loaded || _loadError != null) return;
    setState(() {
      _multiSelecting = true;
      // 进入多选时清掉单选状态，两种选择模式不共存。
      _selectedId = null;
      // 长按某一项进入时只勾这一项，不连带勾选屏幕上其它项。
      if (item != null) _batchRevisions[item.id] = item.revision;
    });
  }

  /// 单次点击只切换这一稳定身份，惰性构建更多卡片不会扩大选区。
  /// 切换某一项的勾选状态。
  ///
  /// 只改动本次点击的那一个 ID：列表是惰性构建的，
  /// 如果按「可见项」批量处理，滚动一下就会把没看到的项也卷进来。
  void _toggleBatch(CheckinItem item) {
    if (_busy || _loadError != null) return;
    setState(() {
      // 已勾选就取消，未勾选就加上；同时记下版本号供批量事务做乐观锁。
      if (_batchRevisions.containsKey(item.id)) {
        _batchRevisions.remove(item.id);
      } else {
        _batchRevisions[item.id] = item.revision;
      }
    });
  }

  /// 分类名只从同事务快照关联；异常失联不默默改归属，展示提示即可。
  /// 由分类 ID 取分类名；取不到时显示「分类不可用」而不是猜一个名字。
  ///
  /// 分类数据与条目数据来自同一份快照，正常不会失联；
  /// 一旦失联说明数据有问题，明确提示用户刷新比悄悄归到「未分类」更安全。
  String _categoryName(int? id) {
    if (id == null) return '未分类';
    for (final category in _categories) {
      if (category.id == id) return category.name;
    }
    return '分类不可用（请刷新）';
  }

  /// 打开分类管理页；返回后重新加载。
  ///
  /// 分类变更不影响提醒配置，所以不触发通知重排——
  /// 避免因为改个分类名就去动系统提醒，那是多余且有风险的操作。
  Future<void> _manageCategories() async {
    await _perform('分类管理失败', () async {
      // 进分类页前清空多选，避免带着勾选离开。
      setState(_clearBatch);
      await Navigator.of(context).push<void>(
        MaterialPageRoute<void>(
          builder: (context) => CheckinCategoriesPage(categories: _categories),
        ),
      );
      if (!mounted) return false;
      // 分类变更不改变提醒配置，不触发授权或无意义的通知重排。
      await _reloadAfterSave(syncNotifications: false);
      return true;
    });
  }

  /// 批量把勾选项目移动到某个分类（或未分类）。
  ///
  /// 打开确认弹窗前**冻结选区快照**：弹窗里显示的数量与最终提交的集合
  /// 必须来自同一份数据，否则用户看到的「3 项」和实际移动的项可能不一致。
  Future<void> _batchMove() async {
    // 没有勾选就不做，避免弹出一个「移动 0 项」的空框。
    if (_batchRevisions.isEmpty) return;
    // 在打开确认弹窗前冻结完整选区，确认数量与数据库提交来自同一快照。
    final selection = CheckinSelectionSnapshot(_batchRevisions);
    await _perform('批量移动失败，选区已保留', () async {
      final target = await showCheckinCategoryTarget(
        context,
        categories: _categories,
        count: selection.count,
        onConfirm: (target) => CheckinRepository.moveItemsToCategory(
          selection,
          target.category?.id,
          expectedCategoryRevision: target.category?.revision,
        ),
      );
      if (!mounted || target == null) return false;
      // 成功后清空多选，并把「移动到哪个分类」明确写进提示。
      setState(_clearBatch);
      _message(
        '已将 ${selection.count} 项移至${target.category?.name ?? '未分类'}，记录与设置保留',
      );
      await _reloadAfterSave(syncNotifications: false);
      return true;
    });
  }

  /// 批量归档或恢复勾选的项目。
  ///
  /// 归档与恢复的方向由当前视图决定（归档页里就是恢复），
  /// 两者都只处理**已勾选**的项目，并保留全部历史、设置、分类与置顶。
  Future<void> _batchArchive() async {
    // 没有勾选就不弹确认框。
    if (_batchRevisions.isEmpty) return;
    // 同样先冻结选区，保证确认数量与提交集合一致。
    final selection = CheckinSelectionSnapshot(_batchRevisions);
    // 归档页里执行的就是「恢复」。
    final archived = !widget.archivedOnly;
    await _perform('批量${archived ? '归档' : '恢复'}失败，选区已保留', () async {
      final confirmed = await _confirm(
        '${archived ? '归档' : '恢复'}已选 ${selection.count} 项？',
        archived
            ? '仅处理已勾选项目。全部历史、设置、分类与置顶保留，归档后暂停提醒。'
            : '仅处理已勾选项目。全部历史、设置、分类与置顶保留，按原配置重建提醒；不会自动请求系统授权，提醒安排失败会单独提示。',
        archived ? '确认归档' : '确认恢复',
      );
      if (!mounted || !confirmed) return false;
      await CheckinRepository.setItemsArchived(selection, archived);
      setState(_clearBatch);
      // 明确先提示数据提交成功；通知重建失败不得被描述为数据库事务失败。
      // 顺序很重要：先把「数据已成」说清楚，再让重载去处理提醒同步的失败。
      _message('已${archived ? '归档' : '恢复'} ${selection.count} 项，历史与设置保留');
      await _reloadAfterSave();
      return true;
    });
  }

  /// 多选操作条：显示已选数量，并提供批量移动、批量归档/恢复与退出。
  ///
  /// 只在多选时出现。所有按钮都受 `_canWrite` 约束，
  /// 已选 0 项时批量按钮禁用，避免发出「处理 0 项」的无意义请求。
  Widget _batchToolbar() => Card(
    child: Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          // 顶部：显示当前勾选数量，强调只处理「逐个勾选」的项目。
          Text('已选 ${_batchRevisions.length} 项 · 仅处理逐个勾选的项目'),
          const SizedBox(height: 6),
          // 批量按钮排：移动分类 / 归档或恢复 / 退出多选。
          Wrap(
            spacing: 8,
            runSpacing: 4,
            children: <Widget>[
              // 移动分类：忙碌、读取失败或未选时禁用。
              FilledButton.tonalIcon(
                onPressed:
                    _busy || _loadError != null || _batchRevisions.isEmpty
                    ? null
                    : _batchMove,
                icon: const Icon(Icons.drive_file_move_outline),
                label: const Text('移动分类'),
              ),
              // 归档/恢复：按钮图标和文案随「是否在归档页」切换。
              FilledButton.tonalIcon(
                onPressed:
                    _busy || _loadError != null || _batchRevisions.isEmpty
                    ? null
                    : _batchArchive,
                icon: Icon(
                  widget.archivedOnly
                      ? Icons.unarchive_outlined
                      : Icons.archive_outlined,
                ),
                label: Text(widget.archivedOnly ? '批量恢复' : '批量归档'),
              ),
              // 退出多选：只清选区，不改任何数据。
              TextButton(
                onPressed: _busy ? null : () => setState(_clearBatch),
                child: const Text('退出多选'),
              ),
            ],
          ),
          // 口径说明：不提供批量打卡/永久删除；筛选或刷新会清选区。
          const Text(
            '不提供批量打卡或批量永久删除。更改搜索、分类、今日筛选或刷新会清空选区。',
            style: TextStyle(fontSize: 12),
          ),
        ],
      ),
    ),
  );
  // #endregion

  // #region 概览、筛选与惰性构建列表
  Map<int, CheckinStats> _statsFor(List<CheckinEntry> entries) =>
      <int, CheckinStats>{
        for (final CheckinEntry entry in entries)
          entry.item.id: computeStats(
            entry.dates,
            today: _today,
            schedule: entry.item.schedule,
            createdAt: entry.item.createdAt,
          ),
      };

  /// 判断一个项目「今天还欠一次打卡」。
  ///
  /// 两种统计模式分开判断：
  /// - 周次模式：本周完成次数还没到目标才算待签；
  /// - 日期模式：今天应该打卡且还没打才算待签。
  /// 已经签过的都不算待办，即使今天还有剩余额度。
  bool _pendingToday(CheckinStats stats) =>
      !stats.todaySigned &&
      (stats.weeklyMode
          ? stats.weekCompleted < stats.weekTarget
          : stats.todayDue);

  /// 判断一个项目是否通过当前的搜索词与「今日筛选」。
  ///
  /// 搜索只匹配名称与网址，匹配前统一转小写，让英文大小写不敏感。
  /// 筛选与搜索是**与**关系：两个条件都满足才显示。
  bool _matches(CheckinEntry entry, CheckinStats stats) {
    final String text = '${entry.item.name}\n${entry.item.url ?? ''}'
        .toLowerCase();
    if (!text.contains(_query.trim().toLowerCase())) return false;
    if (_categoryFilter == 0 && entry.item.categoryId != null) return false;
    if (_categoryFilter > 0 && entry.item.categoryId != _categoryFilter) {
      // 只保留选中分类的项目；0 表示「未分类」已在上一条处理。
      return false;
    }
    if (widget.archivedOnly) return true;
    return switch (_filter) {
      _TodayFilter.all => true,
      _TodayFilter.dueUnsigned => _pendingToday(stats),
      _TodayFilter.signed => stats.todaySigned,
      _TodayFilter.notDue =>
        stats.weeklyMode
            ? stats.weekCompleted >= stats.weekTarget
            : !stats.todayDue,
    };
  }

  // 筛选片上只显示当前选项的名称；完整选项在展开的菜单里。
  String get _categoryFilterLabel {
    if (_categoryFilter == -1) return '全部分类';
    if (_categoryFilter == 0) return '未分类';
    return _categories
            .where((CheckinCategory item) => item.id == _categoryFilter)
            .firstOrNull
            ?.name ??
        '全部分类';
  }

  String get _todayFilterLabel => switch (_filter) {
    _TodayFilter.all => '全部状态',
    _TodayFilter.dueUnsigned => '今日待签',
    _TodayFilter.signed => '今日已签',
    _TodayFilter.notDue => '非应签日／已达标',
  };

  // 概览里的一句「说明 + 数量 + 单位」：数量加粗放大，前后说明用次要文字，不改变原有措辞。
  Widget _stat(String before, String value, String after) {
    final ThemeData theme = Theme.of(context);
    final TextStyle? note = theme.textTheme.bodySmall?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
    );
    return Text.rich(
      TextSpan(
        children: <InlineSpan>[
          TextSpan(text: before, style: note),
          TextSpan(
            text: value,
            style: theme.textTheme.titleMedium?.copyWith(
              fontWeight: FontWeight.w600,
            ),
          ),
          TextSpan(text: after, style: note),
        ],
      ),
    );
  }

  /// 页面顶部概览：今日待办数、已签数、以及月度/周次进度摘要。
  ///
  /// 这里刻意把「日期目标」与「周次目标」分开统计：
  /// 周 N 达标后就不再算待签，但额外签到仍然计入实际已签次数。
  Widget _header(List<CheckinEntry> entries, Map<int, CheckinStats> stats) {
    // 日期目标与周次数目标分开，周 N 达标后不再待签，额外签到仍计实际已签。
    final int due = stats.values
        .where((CheckinStats value) => !value.weeklyMode && value.todayDue)
        .length;
    final int signed = stats.values
        .where((CheckinStats value) => value.todaySigned)
        .length;
    final int dueSigned = stats.values
        .where(
          (CheckinStats value) =>
              !value.weeklyMode && value.todayDue && value.todaySigned,
        )
        .length;
    final int weeklyPending = stats.values
        .where(
          (CheckinStats value) =>
              value.weeklyMode && value.weekCompleted < value.weekTarget,
        )
        .length;
    final int pendingToday = stats.values.where(_pendingToday).length;
    // 概览卡片：归档页只显示归档数量；正常页显示五项今日统计。
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          // 顶部卡片：标题随归档页/正常页切换。
          Card(
            margin: EdgeInsets.zero,
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    // 归档页标题说明「记录保留」；正常页标题是当天日期。
                    widget.archivedOnly
                        ? '已归档 ${entries.length} 项 · 记录保留'
                        : '${dateKey(_today)} · 今日概览',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  const SizedBox(height: 8),
                  // 归档页：说明能做什么、不能做什么（打卡/提醒）。
                  if (widget.archivedOnly)
                    const Text('可以查看月历、历史和编辑设置；恢复前不能打卡，也不会安排提醒。')
                  else ...<Widget>[
                    // 五个数字排在一段里：数量加粗放大、说明用次要文字，扫一眼就能看到今天的进度。
                    // 五项：应签、应签已签、周待达标、实际已签、待签。
                    Wrap(
                      spacing: 16,
                      runSpacing: 6,
                      children: <Widget>[
                        _stat('今日实际已签 ', '$signed', ' 项'),
                        _stat('今日待签 ', '$pendingToday', ' 项'),
                      ],
                    ),
                    const SizedBox(height: 6),
                    // 完整统计和口径折叠呈现，数字计算仍使用同一份未筛选快照。
                    ExpansionTile(
                      tilePadding: EdgeInsets.zero,
                      title: const Text('完整统计与说明'),
                      children: <Widget>[
                        Wrap(
                          spacing: 16,
                          runSpacing: 6,
                          children: <Widget>[
                            _stat('今日应签 ', '$due', ' 项（日／指定日）'),
                            _stat('应签中已签 ', '$dueSigned', ' 项'),
                            _stat('周目标待达标 ', '$weeklyPending', ' 项'),
                          ],
                        ),
                        const AppCaption(
                          '概览不受搜索和筛选影响。周 N 次本周达标后不算今日待签，仍可额外打卡；实际已签包含非应签日及周达标后的额外打卡。',
                          padding: EdgeInsets.symmetric(vertical: 8),
                        ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
          // 搜索框：按名称或网址查找；改动即清空多选项区。
          TextField(
            controller: _searchController,
            enabled: !_busy,
            decoration: InputDecoration(
              hintText: '搜索名称或网址',
              prefixIcon: const Icon(Icons.search),
              suffixIcon: _query.isEmpty
                  ? null
                  : IconButton(
                      tooltip: '清空搜索',
                      onPressed: _busy
                          ? null
                          : () {
                              // 清空同时清查询词并退出多选项区。
                              _searchController.clear();
                              setState(() {
                                _query = '';
                                _clearBatch();
                              });
                            },
                      icon: const Icon(Icons.clear),
                    ),
            ),
            onChanged: (String value) => setState(() {
              _query = value;
              _clearBatch();
            }),
          ),
          const SizedBox(height: 10),
          // 两个筛选条件和管理分类入口排在同一行，空间不够时自动换行；与笔记、阅读的筛选区同一个样式。
          Wrap(
            spacing: 8,
            runSpacing: 2,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              // 分类筛选：-1 全部、0 未分类、其余为分类 ID；改动清空选区。
              AppFilterChip<int>(
                tooltip: '分类筛选',
                icon: Icons.category_outlined,
                label: _categoryFilterLabel,
                value: _categoryFilter,
                active: _categoryFilter != -1,
                enabled: !_busy,
                choices: <(int, String)>[
                  (-1, '全部分类'),
                  (0, '未分类'),
                  for (final CheckinCategory category in _categories)
                    (category.id, category.name),
                ],
                onSelected: (int value) {
                  setState(() {
                    _categoryFilter = value;
                    _clearBatch();
                  });
                },
              ),
              // 今日状态筛选只在正常页出现（归档页没有「待签」概念）。
              if (!widget.archivedOnly)
                AppFilterChip<_TodayFilter>(
                  tooltip: '今日状态筛选',
                  icon: Icons.today_outlined,
                  label: _todayFilterLabel,
                  value: _filter,
                  active: _filter != _TodayFilter.all,
                  enabled: !_busy,
                  choices: const <(_TodayFilter, String)>[
                    (_TodayFilter.all, '全部状态'),
                    (_TodayFilter.dueUnsigned, '今日待签（含未达标周目标）'),
                    (_TodayFilter.signed, '今日已签'),
                    (_TodayFilter.notDue, '非应签日／本周已达标'),
                  ],
                  onSelected: (_TodayFilter value) {
                    setState(() {
                      _filter = value;
                      _clearBatch();
                    });
                  },
                ),
              // 生效条件可以整体清除，不把空结果误解成记录丢失。
              if (_query.isNotEmpty ||
                  _categoryFilter != -1 ||
                  _filter != _TodayFilter.all)
                TextButton.icon(
                  onPressed: _busy ? null : _resetFilters,
                  icon: const Icon(Icons.filter_alt_off_outlined, size: 18),
                  label: const Text('清除筛选'),
                ),
            ],
          ),
          // 多选模式：在列表上方插入批量操作条。
          if (_multiSelecting) ...<Widget>[
            const SizedBox(height: 10),
            _batchToolbar(),
          ],
          // 通知权限被拒：提醒仍在，但系统不会送达；提示去系统设置授权。
          if (!widget.archivedOnly && _notificationPermissionDenied)
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: Text(
                '提醒设置仍保留，但系统通知未授权。请到系统设置允许本应用通知；本页不会自动关闭已设提醒。',
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ),
          // 忙碌时的细进度条。
          if (_busy)
            const Padding(
              padding: EdgeInsets.only(top: 8),
              child: LinearProgressIndicator(),
            ),
          // 刷新失败但已有旧数据时给重试，不整页换成错误页。
          if (_loadError != null && _loaded)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: TextButton.icon(
                onPressed: _busy
                    ? null
                    : () => _refresh(syncNotifications: true),
                icon: const Icon(Icons.refresh),
                label: const Text('上次刷新失败，重试'),
              ),
            ),
        ],
      ),
    );
  }

  /// 清除搜索和今日状态、分类筛选，同时退出旧批量选区，不修改打卡记录。
  void _resetFilters() {
    // 不在写入过程中改变目标可见范围，防止选区与写入身份不一致。
    if (_busy) return;
    setState(() {
      _query = '';
      _searchController.clear();
      _categoryFilter = -1;
      _filter = _TodayFilter.all;
      _clearBatch();
    });
  }

  /// 页面布局：概览头 + 搜索与筛选 + 卡片列表（多选时插入操作条）。
  ///
  /// 列表只显示与当前视图匹配的项目：普通页显示未归档，归档页显示已归档。
  /// 这个过滤在构建时完成，而不是分开查询，保证两处逻辑完全一致。
  @override
  Widget build(BuildContext context) {
    final List<CheckinEntry> entries = _entries
        .where(
          (CheckinEntry entry) => entry.item.isArchived == widget.archivedOnly,
        )
        .toList();
    final Map<int, CheckinStats> stats = _statsFor(entries);
    final List<CheckinEntry> visible = entries
        .where((CheckinEntry entry) => _matches(entry, stats[entry.item.id]!))
        .toList();
    final writeBlocked = _busy || !_loaded || _loadError != null;
    // 多选或持久化过程中拦住系统返回：先退出多选，不让未确认选区跟着离场。
    return PopScope(
      canPop: !_multiSelecting && !_busy,
      onPopInvokedWithResult: (didPop, result) {
        // 返回先退出多选，不带着未确认选区离开；持久化过程中拒绝离场。
        if (!didPop && _multiSelecting && !_busy) setState(_clearBatch);
      },
      child: Scaffold(
        appBar: AppBar(
          // 标题：多选时显示已选数；否则按归档页/正常页区分。
          title: Text(
            _multiSelecting
                ? '已选 ${_batchRevisions.length} 项'
                // 入口改名「记忆」；归档页仍是归档项目，动作词「打卡」保持不变。
                : (widget.archivedOnly ? '归档项目' : '记忆'),
          ),
          actions: <Widget>[
            // 工具间直接切换：打开其他工具根页，返回时仍保留记忆列表状态。
            IconButton(
              tooltip: '切换工具',
              onPressed: _busy
                  ? null
                  : () => showToolSwitcher(context, 'checkin'),
              icon: const Icon(Icons.swap_horiz),
            ),
            // 纪念日定义只在记忆设定，时间侧通过此管理路由访问，不复制数据。
            IconButton(
              tooltip: '倒数日 / 纪念日',
              onPressed: _busy
                  ? null
                  : () async {
                      await Navigator.of(context).push<void>(
                        MaterialPageRoute(
                          builder: (_) => const DayMemoriesPage(),
                        ),
                      );
                      // 返回后更新本页已有快照，不触发自动打卡。
                      if (mounted) await _refresh();
                    },
              icon: const Icon(Icons.event_outlined),
            ),
            // 多选切换：进入时要求有可见项且可写；退出只清选区。
            IconButton(
              tooltip: _multiSelecting ? '退出多选' : '多选批量管理',
              onPressed: _busy
                  ? null
                  : _multiSelecting
                  // 多选退出只清本页选区，不改项目或历史记录。
                  ? () => setState(_clearBatch)
                  : writeBlocked || visible.isEmpty
                  ? null
                  : _enterMultiSelect,
              icon: Icon(_multiSelecting ? Icons.close : Icons.checklist),
            ),
            // 整理类动作集中在管理菜单，高频新建单独保留文字入口。
            PopupMenuButton<String>(
              tooltip: '记忆管理',
              enabled: !_busy,
              onSelected: (String action) {
                // 菜单仅分派原有动作，不更改提醒同步或归档的数据口径。
                switch (action) {
                  // 刷新读取数据并重排原有提醒，不新建项目。
                  case 'refresh':
                    _refresh(syncNotifications: true);
                  // 分类管理复用原页，保留项目的稳定关联身份。
                  case 'categories':
                    _manageCategories();
                  // 排序只调整展示权重，不改变打卡日期。
                  case 'sort':
                    _sort();
                  // 归档入口按原规则禁止新打卡，保留历史。
                  case 'archive':
                    _openArchive();
                  // 数值目标独立管理，原打卡的唯一日记录不受影响。
                  case 'goals':
                    unawaited(_openGoals());
                  // 年度密度读取原打卡事实，不新建统计记录或修改提醒。
                  case 'heatmap':
                    unawaited(_openHeatmap());
                  // 每日心情是独立新表，不修改原打卡或数值记录。
                  case 'mood':
                    unawaited(_openMood());
                  // 记忆卡片只安排自己的复习日期，不写入打卡记录。
                  case 'flashcards':
                    unawaited(_openFlashcards());
                  // 累计目标按自己的记录求和，不占用数值目标表。
                  case 'cumulative':
                    unawaited(_openCumulative());
                  // 心愿单独立新表，不改打卡记录；积分按打卡次数实时汇总。
                  case 'wishlist':
                    unawaited(
                      Navigator.of(context).push<void>(
                        MaterialPageRoute<void>(
                          builder: (_) => const CheckinWishlistPage(),
                        ),
                      ),
                    );
                  // 固定菜单显示设置入口。
                  case 'menuVisibility':
                    unawaited(_openMenuVisibility());
                }
              },
              itemBuilder: (_) => buildConfigurableMenuItems<String>(
                hiddenKeys: MenuVisibilityStore.instance.hiddenFor('checkin'),
                keyOf: (String value) => value,
                settingsValue: 'menuVisibility',
                entries: <PopupMenuEntry<String>>[
                  const PopupMenuItem(
                    value: 'refresh',
                    child: Text('刷新数据与提醒状态'),
                  ),
                  // 数值目标与原打卡分开管理，不共用「项目+日期」唯一约束。
                  const PopupMenuItem(value: 'goals', child: Text('数值目标')),
                  PopupMenuItem(
                    value: 'heatmap',
                    enabled: !_multiSelecting,
                    child: const ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: Icon(Icons.grid_view_outlined),
                      title: Text('年度打卡热力图'),
                    ),
                  ),
                  PopupMenuItem(
                    value: 'mood',
                    enabled: !_multiSelecting,
                    child: const ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: Icon(Icons.mood_outlined),
                      title: Text('每日心情'),
                    ),
                  ),
                  PopupMenuItem(
                    value: 'flashcards',
                    enabled: !_multiSelecting,
                    child: const ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: Icon(Icons.quiz_outlined),
                      title: Text('记忆卡片'),
                    ),
                  ),
                  PopupMenuItem(
                    value: 'cumulative',
                    enabled: !_multiSelecting,
                    child: const ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: Icon(Icons.stacked_line_chart),
                      title: Text('累计目标'),
                    ),
                  ),
                  PopupMenuItem(
                    value: 'wishlist',
                    enabled: !_multiSelecting,
                    child: const ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: Icon(Icons.card_giftcard_outlined),
                      title: Text('心愿单（积分兑换）'),
                    ),
                  ),
                  PopupMenuItem(
                    value: 'categories',
                    enabled: !writeBlocked,
                    child: const Text('管理分类'),
                  ),
                  PopupMenuItem(
                    value: 'sort',
                    enabled:
                        !writeBlocked && !_multiSelecting && entries.isNotEmpty,
                    child: const Text('分组拖动排序'),
                  ),
                  // 归档页不再提供同一归档路由，避免无限叠页。
                  if (!widget.archivedOnly)
                    const PopupMenuItem(value: 'archive', child: Text('归档项目')),
                ],
              ),
            ),
            // 「新建」已移到底部右下角悬浮按钮，顶栏只保留管理图标与「记忆管理」菜单。
          ],
        ),
        // 右下角固定悬浮「新建」按钮；归档页与多选态不显示，禁写时置灰。
        floatingActionButton: !widget.archivedOnly && !_multiSelecting
            ? FloatingActionButton.extended(
                heroTag: 'checkin-create-entry',
                onPressed: writeBlocked ? null : () => unawaited(_edit()),
                icon: const Icon(Icons.add),
                label: const Text('新建'),
              )
            : null,
        floatingActionButtonLocation: FloatingActionButtonLocation.endFloat,
        // 正文三态：首次加载中 / 首次加载失败（错误页+重试）/ 正常可刷新列表。
        body: !_loaded
            ? _loadError == null
                  ? const Center(child: CircularProgressIndicator())
                  : Center(
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            Text(_loadError!, textAlign: TextAlign.center),
                            const SizedBox(height: 12),
                            FilledButton.icon(
                              onPressed: _busy
                                  ? null
                                  : () => _refresh(syncNotifications: true),
                              icon: const Icon(Icons.refresh),
                              label: const Text('重试加载'),
                            ),
                          ],
                        ),
                      ),
                    )
            : RefreshIndicator(
                onRefresh: () => _refresh(syncNotifications: true),
                child: CustomScrollView(
                  physics: const AlwaysScrollableScrollPhysics(),
                  slivers: <Widget>[
                    // 头部概览卡片（搜索、筛选也在其中）。
                    SliverToBoxAdapter(child: _header(entries, stats)),
                    // 筛选后无结果：区分「完全没有项目」与「筛选没命中」。
                    if (visible.isEmpty)
                      SliverFillRemaining(
                        hasScrollBody: false,
                        child: AppEmptyState(
                          icon: entries.isEmpty
                              ? Icons.task_alt
                              : Icons.search_off,
                          title: entries.isEmpty
                              ? (widget.archivedOnly ? '没有归档项目' : '还没有打卡项目')
                              : '没有符合搜索和筛选的项目',
                          message: entries.isEmpty ? null : '清除搜索和筛选可查看全部项目。',
                          actionLabel: entries.isEmpty
                              ? (widget.archivedOnly ? null : '新建项目')
                              : '清除筛选',
                          onAction: entries.isEmpty
                              ? (writeBlocked || _multiSelecting ? null : _edit)
                              : (_busy ? null : _resetFilters),
                        ),
                      )
                    else
                      SliverPadding(
                        // 非归档页底部多留悬浮「新建」按钮高度，避免滚动到底时挡住最后一张卡片操作区。
                        padding: EdgeInsets.fromLTRB(
                          16,
                          0,
                          16,
                          widget.archivedOnly ? 24 : 96,
                        ),
                        // 项目列表：每项一张卡，选中的那项下面再展开月历详情。
                        sliver: SliverList.builder(
                          itemCount: visible.length,
                          itemBuilder: (BuildContext context, int index) {
                            final CheckinEntry entry = visible[index];
                            final int id = entry.item.id;
                            // 当前展开项由 _selectedId 决定；多选模式下不展开。
                            final bool selected = id == _selectedId;
                            return Column(
                              // key 用项目 ID：重排或筛选变化后不会错配卡片状态。
                              key: ValueKey<int>(id),
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: <Widget>[
                                // 项目卡片：承载打卡按钮、统计徽标与跳转入口。
                                CheckinItemCard(
                                  entry: entry,
                                  stats: stats[id]!,
                                  expanded: selected && !_multiSelecting,
                                  categoryName: _categoryName(
                                    entry.item.categoryId,
                                  ),
                                  multiSelecting: _multiSelecting,
                                  // 多选态下复选框按批次选区决定，否则点卡片切换展开。
                                  batchSelected: _batchRevisions.containsKey(
                                    id,
                                  ),
                                  onEnterMultiSelect: () =>
                                      _enterMultiSelect(entry.item),
                                  busy: writeBlocked,
                                  onSelect: _multiSelecting
                                      ? () => _toggleBatch(entry.item)
                                      // 展开仅改变当前详情身份，不随浏览写入签到。
                                      : () => setState(
                                          () => _selectedId = selected
                                              ? null
                                              : id,
                                        ),
                                  onToggleToday: () =>
                                      _toggle(id, dateKey(DateTime.now())),
                                  onAction: (CheckinItemAction action) =>
                                      _action(id, action),
                                  onOpenApp: () => _openApp(id),
                                  onOpenSite: widget.onOpenSite == null
                                      ? null
                                      : _openSite,
                                ),
                                // 展开详情：只有选中、非多选时才渲染月历与统计。
                                if (selected && !_multiSelecting)
                                  CheckinDetail(
                                    entry: entry,
                                    today: _today,
                                    year: _year,
                                    month: _month,
                                    busy: writeBlocked,
                                    onShiftMonth: _shiftMonth,
                                    onCurrentMonth: _currentMonth,
                                    onToggleDate: (String key) =>
                                        _toggle(id, key),
                                    onHistory: () => _history(id),
                                    onPickDate: () => _pickDate(id),
                                  ),
                              ],
                            );
                          },
                        ),
                      ),
                  ],
                ),
              ),
      ),
    );
  }
  // #endregion
}
