// ─────────────────────────────────────────────────────────────
// 文件：lib/features/ledger/ledger_page.dart
// 职责：记账入口、快照刷新、月报 CSV 保存与页内短时反馈，串联流水、报表、账户、预算及管理。
// 对外入口：LedgerPage（主页六宫格仍只引用此入口）。
// 取舍：各视图共用一致的本地快照，筛选与统计用纯 domain；旧请求
//       通过序列号失效，读取失败明确标注旧数据。转账独立展示，不混入
//       收支或预算；不依赖其他功能模块，也不自动建立账户或继承预算。
//       提示使用本页独立 Messenger，新消息替换旧队列；带操作按钮也按原 4 秒超时，
//       离开本页一起销毁，不把已过期的保存日期带到首页或清除其他工具的消息。
// ─────────────────────────────────────────────────────────────

import 'dart:async';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../../pages/tool_switcher.dart';
import '../../toolbox/menu_visibility_store.dart';
import '../../toolbox/menu_visibility_sheet.dart';
import 'ledger_accounts_view.dart';
import 'ledger_calendar_page.dart';
import 'ledger_budget_view.dart';
import 'ledger_categories_page.dart';
import 'ledger_csv_export_domain.dart';
import 'ledger_refunds_page.dart';
import 'ledger_books_page.dart';
import 'ledger_screenshot_page.dart';
import 'ledger_csv_import_page.dart';
import 'ledger_domain.dart';
import 'ledger_insights_domain.dart';
import 'ledger_plans_page.dart';
import 'ledger_aa_page.dart';
import 'ledger_debts_page.dart';
import 'ledger_month_domain.dart';
import 'ledger_credit_cards_page.dart';
import 'ledger_jobs_page.dart';
import 'ledger_entry_editor.dart';
import 'ledger_reports_view.dart';
import 'ledger_repository.dart';
import 'ledger_recurring_page.dart';
import 'ledger_templates_page.dart';
import 'ledger_saved_filters.dart';
import 'ledger_saved_filter_domain.dart';

// 记账主页「更多记账工具」菜单可隐藏的项目；底部固定设置入口不在其中。
const List<MenuVisibilityOption> _ledgerMenuVisibilityOptions =
    <MenuVisibilityOption>[
      MenuVisibilityOption(key: 'plans', label: '存钱计划 / 分期还款'),
      MenuVisibilityOption(key: 'aa', label: 'AA 分摊'),
      MenuVisibilityOption(key: 'debts', label: '借入借出 / 报销登记'),
      MenuVisibilityOption(key: 'credit_cards', label: '信用卡'),
      MenuVisibilityOption(key: 'jobs', label: '求职进度'),
      MenuVisibilityOption(key: 'screenshot', label: '截图识别记账'),
      MenuVisibilityOption(key: 'month_start', label: '账期起始日'),
    ];

// #region 页面与快照
/// 记账模块唯一主入口；数据和导航均留在本模块，不改变工具箱的其他功能。
class LedgerPage extends StatefulWidget {
  /// 保留无业务参数的主页入口，账户与筛选状态全部由模块内部持有。
  const LedgerPage({
    super.key,
    this.openExpenseOnReady = false,
    this.initialMonth,
  });

  /// 首页快捷动作带入：快照就绪后直接打开支出表单。
  final bool openExpenseOnReady;

  /// 统一搜索带入：先定位到该流水所在月份（yyyy-MM），非法或为空则用当前月。
  final String? initialMonth;

  /// 创建记账页状态；快照、筛选条件与各操作锁都活在下面那个 State 里。
  @override
  State<LedgerPage> createState() => _LedgerPageState();
}

/// 记账主页的状态：持有快照、月度选择、流水筛选与三类防重入锁。
///
/// 三个贯穿全局的原则：
/// 1. **快照驱动**——流水、预算、报表都读同一份快照，避免各处数字对不上；
/// 2. **筛选与月预算分离**——搜索与日期筛选只影响流水列表，不改月预算已用金额；
/// 3. **过期即禁写**——刷新失败或快照过时时暂停写入口，先让用户拿到可靠数据。
class _LedgerPageState extends State<LedgerPage> {
  // 快捷动作只消费一次；返回或刷新都不再自动打开第二个表单。
  bool _shortcutConsumed = false;
  // 反馈归本页生命周期所有，不能借根 Messenger 的跨路由消息队列保留旧日期。
  final GlobalKey<ScaffoldMessengerState> _feedback =
      GlobalKey<ScaffoldMessengerState>();

  // 快照保留至下一次成功读取，失败时只展示带警示的上次数据。
  LedgerSnapshot? _snapshot;
  bool _loading = true;
  bool _refreshing = false;
  String? _loadError;
  int _loadSequence = 0;
  int _tab = 0;
  late String _month;

  // 流水条件与月度总览分开，搜索不改变真实月预算的已用金额。
  final TextEditingController _search = TextEditingController();
  String _query = '';
  int? _type;
  int? _categoryId;
  int? _accountId;
  bool _unassignedOnly = false;
  bool _allDates = false;
  DateTimeRange? _dateRange;

  // 路由和删除各自禁重入，避免连点产生重复编辑页或重复写入。
  bool _editorOpen = false;
  bool _deleting = false;
  // 文件保存单独防重入；快照冻结后，切月份或筛选不会改这次导出的范围。
  bool _exportingMonth = false;
  // 月起始日（1=自然月，2..31=按发工资那天算账期）；由偏好读取，默认自然月。
  int _monthStartDay = 1;
  // 月度总览折叠状态只在本次页面会话保留，默认展开保持原有首屏体验。
  bool _overviewCollapsed = false;
  // 当前账本：null 表示查看全部账本；新建流水默认写入当前选中的账本。
  int? _bookId;

  /// 首帧前确定当前月份并加载一次数据。
  @override
  void initState() {
    super.initState();
    // 搜索带入月份格式正确时定位到该月，否则维持原来的当前自然月。
    _month =
        widget.initialMonth != null &&
            RegExp(r'^\d{4}-\d{2}$').hasMatch(widget.initialMonth!)
        ? widget.initialMonth!
        : monthKey(DateTime.now());
    // 先读账期偏好再刷新，避免第一屏用自然月、随后又跳成自定义账期。
    unawaited(_loadMonthStartDay().then((_) => _reload()));
    unawaited(_loadMenuVisibility());
  }

  /// 预读共享菜单隐藏配置，完成后刷新页面以便菜单直接读到最新值。
  Future<void> _loadMenuVisibility() async {
    await MenuVisibilityStore.instance.ensureLoaded();
    if (mounted) setState(() {});
  }

  /// 打开记账菜单显示设置并保存；只改菜单显示，不改动账目或工具数据。
  Future<void> _openMenuVisibility() async {
    await MenuVisibilityStore.instance.ensureLoaded();
    if (!mounted) return;
    final List<String>? hidden = await showMenuVisibilitySheet(
      context,
      title: '记账菜单显示设置',
      options: _ledgerMenuVisibilityOptions,
      hiddenKeys: MenuVisibilityStore.instance.hiddenFor('ledger').toList(),
    );
    if (hidden == null || !mounted) return;
    try {
      await MenuVisibilityStore.instance.saveScope('ledger', hidden);
      if (!mounted) return;
      setState(() {});
      _showMessage('菜单显示设置已保存');
    } catch (error) {
      if (mounted) _showMessage('保存菜单显示设置失败：$error');
    }
  }

  /// 销毁时作废在途读取并释放搜索控制器。
  ///
  /// 代数先 +1 再释放：排队中的回调醒来会发现代次不符而退出，
  /// 不会碰到已释放的控制器。
  @override
  void dispose() {
    _loadSequence++;
    _search.dispose();
    super.dispose();
  }

  // 快照过时或刷新失败时暂停写入口，让用户先得到可靠的分类/账户状态。
  /// 当前是否允许写操作。
  ///
  /// 七个条件全都要满足。其中 `_loadError == null` 最关键：
  /// 读取失败时分类与账户状态都不可信，此时写入很容易把记录挂到错误的分类上。
  bool get _canWrite =>
      mounted &&
      _snapshot != null &&
      !_loading &&
      !_refreshing &&
      !_editorOpen &&
      !_deleting &&
      _loadError == null;

  // 切页先收起搜索键盘；消息操作可能比页面活得久，不能对已销毁状态 setState。
  /// 切换顶部页签（流水/报表/预算等）。
  ///
  /// 先收起键盘：切页后搜索框可能已不可见，键盘留着会挡住内容。
  void _selectTab(int index) {
    if (!mounted) return;
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() => _tab = index);
  }

  /// 重新读取整份记账快照。
  ///
  /// 用「读取序号」作废过期结果：连续刷新时，只有最新那次的结果会被采纳，
  /// 先发后到的旧结果会被丢弃，避免界面回退到旧数据。
  Future<void> _reload() async {
    // 页面已销毁就不再发起查询。
    if (!mounted) return;
    // 取新序号，并进入「刷新中」状态。
    final int sequence = ++_loadSequence;
    // 刷新与错误状态一起切换，旧快照暂只读不允许写入。
    setState(() {
      _refreshing = true;
      _loadError = null;
    });
    try {
      // 自选范围优先，否则普通入口只取当前月；报表和余额由仓库另附全历史聚合。
      // 账期窗口按自定义月起始日计算；自然月时与原来完全一致。
      final ({String start, String end}) cycle = ledgerCycleRange(
        _month,
        _monthStartDay,
      );
      final LedgerSnapshot snapshot = await LedgerRepository.loadWindow(
        from: _dateRange != null
            ? ledgerDateKey(_dateRange!.start)
            : (_allDates ? null : cycle.start),
        to: _dateRange != null
            ? ledgerDateKey(_dateRange!.end)
            : (_allDates ? null : cycle.end),
        // 指定账本时只读该账本的流水；null 表示全部账本一起看。
        bookId: _bookId,
      );
      // 等待期间页面销毁或又有新的刷新：这批数据作废。
      if (!mounted || sequence != _loadSequence) return;
      // 最新日期窗和就绪标记同批发布，明细与统计保持同一快照。
      setState(() {
        _snapshot = snapshot;
        _loading = false;
        _refreshing = false;
      });
      // 快捷动作要求直接进入记账表单；只在首次成功读取快照后打开一次。
      if (widget.openExpenseOnReady &&
          !_shortcutConsumed &&
          _loadError == null) {
        _shortcutConsumed = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          // 等首帧完成再打开，避免表单压在尚未渲染的记账列表上。
          if (mounted && _snapshot != null && _loadError == null) {
            unawaited(_openEntry());
          }
        });
      }
    } // 加载失败保留旧数据供查看，写入口由错误状态冻结。
    catch (error) {
      // 同样是过期结果就丢弃，不让旧失败覆盖新结果。
      if (!mounted || sequence != _loadSequence) return;
      // 失败只结束等待并报告原因，旧快照不能被当作本次新结果。
      setState(() {
        _loading = false;
        _refreshing = false;
        _loadError = '读取记账数据失败：$error';
      });
    }
  }

  /// 读取月起始日偏好；无设置或非法值按自然月处理。
  Future<void> _loadMonthStartDay() async {
    // 偏好读写失败不影响账本本身，保持自然月。
    try {
      final int? day = await LedgerRepository.readMonthStartDay();
      // 读取期间页面可能已关闭，此时不再更新 State。
      if (!mounted) return;
      setState(
        () => _monthStartDay = normalizeMonthStartDay(day),
      ); // 发布账期偏好并刷新界面
    } catch (_) {
      // 偏好损坏时保持自然月，不影响账本读取。
    }
  }

  /// 让用户选择账期起始日（1=自然月，2..31=发工资日），保存后刷新账期窗口。
  Future<void> _editMonthStartDay() async {
    // 有操作进行中不叠加弹窗。
    if (_refreshing || _editorOpen) return;
    final int? picked = await showDialog<int>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: const Text('账期起始日'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              const Text(
                '选「1」为自然月（每月 1 日到月末）；选发工资那天则按自定义账期统计，例如 25 日发工资，2/25~3/24 算一个月。',
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: <Widget>[
                  // 1~31 日各一个选择片，点选即保存。
                  for (int day = 1; day <= 31; day++)
                    ChoiceChip(
                      label: Text(day == 1 ? '自然月' : '$day 日'),
                      selected: _monthStartDay == day,
                      onSelected: (_) => Navigator.of(dialogContext).pop(day),
                    ),
                ],
              ),
            ],
          ),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('取消'),
          ),
        ],
      ),
    );
    // 用户取消时不修改偏好。
    if (picked == null || !mounted) return;
    try {
      // 偏好保存失败时提示原因，保持原账期
      await LedgerRepository.saveMonthStartDay(picked);
      if (!mounted) return; // 保存期间页面已关闭，不再刷新账期
      setState(() => _monthStartDay = normalizeMonthStartDay(picked));
      // 账期改变后重新读取窗口数据。
      await _reload();
      _showMessage('账期已改为 ${ledgerCycleLabel(_month, _monthStartDay)}');
    } catch (error) {
      // 保存失败时提示原因，保持原账期。
      _showMessage('保存账期起始日失败：$error');
    }
  }

  // 管理页需区分“写入已提交”和“随后刷新失败”；主加载保留横幅但向此回调反馈错误。
  /// 供管理页使用的刷新：把「刷新失败」变成异常抛出，让管理页能区分
  /// 「写入已提交」与「随后刷新失败」。
  ///
  /// 这里必须抛错而不是只提示：管理页需要据此判断要不要显示「已保存但列表未更新」。
  Future<void> _reloadForManagement() async {
    await _reload();
    if (!mounted) return;
    if (_loadError != null) throw StateError(_loadError!);
    if (_refreshing) throw StateError('数据正在重新读取，请稍后确认最新快照。');
  }

  // 月份共享给报表/预算，流水的“全部日期/范围”条件不会被后台刷新改掉。
  void _setMonth(String month) {
    // 月份是数据库明细窗口的一部分，切月必须重查，避免新标题配旧流水。
    setState(() => _month = month);
    unawaited(_reload());
  }

  /// 弹出月份选择器并切换月份。
  ///
  /// 月份同时作用于报表与预算；流水的「全部日期/范围」筛选不受影响，
  /// 因为那是一项独立的流水查询条件。
  Future<void> _pickMonth() async {
    final String? month = await showDialog<String>(
      context: context,
      builder: (_) => _MonthPickerDialog(initialMonth: _month),
    );
    // 用户取消（返回 null）就保持原月份。
    if (!mounted || month == null) return;
    _setMonth(month);
  }

  /// 判断月份能否向前/向后移动 delta 个月。
  ///
  /// 把「年 + 月」换算成从公元 0 年起的连续月数再判断边界，
  /// 这样避免手工处理跨年借位，也能统一限制在合法范围内。
  bool _canShiftMonth(int delta) {
    final int year = int.parse(_month.substring(0, 4));
    final int month = int.parse(_month.substring(5, 7));
    final int next = (year - 1) * 12 + month - 1 + delta;
    return next >= 0 && next < 9999 * 12;
  }
  // #endregion

  // #region 写入口与操作反馈
  /// 导入单独路由持有文件和选区，返回后重读整份月度与统计快照。
  Future<void> _importCsv() async {
    // 从打开预览起就锁住主界面写入，防止用户同时修改候选依赖的档案。
    if (!_canWrite) return;
    // 导入路由打开前占编辑锁，避免同时编辑账目或档案。
    setState(() => _editorOpen = true);
    // 导入子页异常不影响原账本，返回后统一重读日期窗。
    try {
      await Navigator.of(context).push<void>(
        MaterialPageRoute<void>(
          builder: (_) => LedgerCsvImportPage(catalog: _snapshot!),
        ),
      );
    } // 子页打开失败反馈在账本页，用户可重新进入。
    catch (error) {
      // 路由失败不是导入已提交，不自动重放任何候选。
      _showMessage('导入页面未完成：$error');
    } finally {
      // 无论预览取消还是提交完成，返回都重新同步实际账本。
      if (mounted) {
        // 释放子页锁后重载账本，让已提交导入可见。
        setState(() => _editorOpen = false);
        await _reload();
      }
    }
  }

  /// 打开新增或编辑收支表单；返回日期供调用方提供查看入口。
  Future<void> _openEntry([EntryRecord? entry]) async {
    if (!_canWrite) return; // 快照过期时禁止写入口
    final LedgerSnapshot snapshot = _snapshot!;
    setState(() => _editorOpen = true); // 打开表单期间锁住快捷写入
    String? date;
    try {
      // 打开表单失败不影响账本
      date = await showLedgerEntryEditor(
        context: context,
        snapshot: snapshot,
        entry: entry,
        initialType: _type == 1 ? 1 : 0,
        // 新建时默认落在当前选中的账本；查看全部账本时用默认账本。
        bookId: _bookId ?? 1,
      );
    } catch (error) {
      // 表单异常只提示原因
      if (mounted) _showMessage('无法打开记账表单：$error'); // 异常时提示无法打开表单
    } finally {
      if (mounted) setState(() => _editorOpen = false); // 离开表单后释放写入锁
    }
    if (!mounted) return; // 页面已关闭时不再刷新账本
    if (date == null) {
      // 流水取消不会写流水，但表单中可能显式存过模板；同步后续管理入口的数据。
      await _reload();
      return;
    }
    await _afterSave(date);
  }

  /// 打开转账表单；transfer 为空表示新增。
  ///
  /// 新增前先检查「至少有两个启用账户」：转账是账户之间的资金移动，
  /// 只有一个账户时表单没法填，与其让用户到表单里才发现，不如当场说清并给出跳转入口。
  Future<void> _openTransfer([TransferRecord? transfer]) async {
    // 快照不可信时不允许打开写表单。
    if (!_canWrite) return;
    final LedgerSnapshot snapshot = _snapshot!;
    // 新增要求至少两个未归档账户；编辑已有转账不受此限制。
    if (transfer == null &&
        snapshot.accounts.where((LedgerAccount a) => !a.isArchived).length <
            2) {
      _showFeedback(
        '请先建立至少两个启用账户，才能新增转账。',
        // 直接给一个「去建账户」的入口，跳到底部导航的账户页。
        action: SnackBarAction(label: '去建账户', onPressed: () => _selectTab(2)),
      );
      return;
    }
    setState(() => _editorOpen = true);
    String? date;
    try {
      date = await showLedgerTransferEditor(
        context: context,
        snapshot: snapshot,
        transfer: transfer,
      );
    } catch (error) {
      if (mounted) _showMessage('无法打开转账表单：$error');
    } finally {
      if (mounted) setState(() => _editorOpen = false);
    }
    if (!mounted || date == null) return;
    await _afterSave(date);
  }

  // 保存后保留原筛选，由用户点击“查看”才跳到对应月份，避免擅自改变工作范围。
  /// 保存成功后的收尾：重新加载，并给出带「查看」的提示。
  ///
  /// 刻意**不自动跳月**：用户可能正在看某个特定月份/筛选，
  /// 保存一条记录就把他带走会很突兀。想看新记录点提示里的「查看」即可。
  Future<void> _afterSave(String date) async {
    await _reload();
    if (!mounted) return;
    _showFeedback(
      _loadError == null ? '已保存到 $date' : '已保存，但列表刷新失败，请重试。',
      action: _loadError == null
          ? SnackBarAction(label: '查看', onPressed: () => _revealDate(date))
          : null,
    );
  }

  /// 跳到某条记录所在的月份，并清空所有筛选条件。
  ///
  /// 清空筛选是必要的：如果保留着「只在 A 分类里」这种条件，
  /// 跳过去却看不到刚保存的记录，用户会以为保存失败。
  void _revealDate(String date) {
    // 提示已限制在本页，但用户点击与异步离页仍可能交错，导航前再次确认页面存活。
    if (!mounted) return;
    FocusManager.instance.primaryFocus?.unfocus();
    _search.clear();
    // 定位指定日期时清旧筛选，避免新账目仍被隐藏。
    setState(() {
      // 切换到该记录所在月份，并回到流水页签。
      _month = monthKeyOfDate(date);
      // 全部筛选条件清零，保证一定能看到目标记录。
      _query = '';
      _type = null;
      _categoryId = null;
      _accountId = null;
      _unassignedOnly = false;
      _allDates = false;
      _dateRange = null;
      _tab = 0;
    });
    // 保存后跳转可能跨月，重新读取该月的真实明细。
    unawaited(_reload());
  }

  /// 打开分类管理页；返回后重新加载。
  ///
  /// 打开期间用 `_editorOpen` 锁住主页面所有写入口：
  /// 否则用户在管理页里改了分类，回到主页面又用一个基于旧快照的操作写数据。
  Future<void> _manageCategories() async {
    // 没有可靠可写快照时不打开分类管理，避免依据旧引用计数删除。
    if (!_canWrite) return;
    // 读取完整管理快照期间占锁，不能并行打开其他编辑器。
    setState(() => _editorOpen = true);
    try {
      // 管理页的引用数量需要全历史逐笔身份，仅进入低频管理时读取。
      final full = await LedgerRepository.loadSnapshot();
      // 全量快照就绪且页面仍在才导航，避免读取结束弹出过期页面。
      if (mounted)
        await showLedgerCategoryManager(context: context, snapshot: full);
    } // 分类快照读取失败不进入管理页，保护原档案。
    catch (error) {
      // 只在当前页面展示打开失败，路由销毁后不访问上下文。
      if (mounted) _showMessage('分类管理打开失败：$error');
    } finally {
      // 分类管理结束释放锁，失败也允许再次尝试。
      if (mounted) setState(() => _editorOpen = false);
    }
    // 管理可能更改分类名称和引用，回到主页重新加载统计。
    if (mounted) await _reload();
  }

  // 管理和使用模板统一留在模块内，返回后刷新；打开期间锁住主页面的所有写入口。
  /// 打开模板管理页；返回后重新加载。
  ///
  /// 与分类管理同样的加锁方式，理由也相同：避免基于旧快照并发写入。
  Future<void> _manageTemplates() async {
    if (!_canWrite) return;
    setState(() => _editorOpen = true);
    try {
      await showLedgerTemplateManager(context: context, snapshot: _snapshot!);
    } catch (error) {
      if (mounted) _showMessage('模板管理打开失败：$error');
    } finally {
      if (mounted) setState(() => _editorOpen = false);
    }
    if (mounted) await _reload();
  }

  // 固定收支的确认会写入流水，因此返回后必须刷新整份快照。
  /// 打开固定收支待确认页；有账目提交时刷新流水与报表。
  Future<void> _manageRecurring() async {
    if (!_canWrite) return;
    setState(() => _editorOpen = true);
    try {
      await showLedgerRecurringPage(context, month: _month);
    } catch (error) {
      if (mounted) _showMessage('固定收支打开失败：$error');
    } finally {
      if (mounted) setState(() => _editorOpen = false);
    }
    // 返回后统一刷新：该页可能确认入账，规则变化也可能影响下次生成。
    if (mounted) await _reload();
  }

  // 删除先说明统计与余额影响，再执行单条删除；不提供会误改日期/ID的伪撤销。
  /// 删除一条账目或转账（需确认）。
  ///
  /// 确认文案要说清影响范围：普通账目会影响收支统计与账户余额，
  /// 转账则撤销两边账户的余额变动。这里不提供「撤销」，
  /// 因为真正的撤销需要反向写一条冲正记录，做不好反而会让账更乱。
  Future<void> _deleteItem(_TimelineItem item) async {
    // 快照不可信时不允许删除。
    if (!_canWrite) return;
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: Text(item.transfer == null ? '删除这条账目？' : '删除这条转账？'),
        content: Text(
          // 把日期、说明、金额都摆出来，让用户确认删的是哪一条。
          '${item.date}\n${item.description} ¥${centsToDisplay(item.amountCents)}\n\n'
          '${item.transfer == null ? '删除后会调整收支统计及关联账户余额。' : '删除后会撤销这笔转账对两边账户余额的影响。'}此操作不可撤销。',
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    // 弹窗期间可能发生了刷新或别的操作，关闭后再复核一次是否仍允许写入。
    if (!mounted || confirmed != true || !_canWrite) return;
    // 确认删除后独占写入和刷新，重复点击不会提交相同流水身份。
    setState(() => _deleting = true);
    try {
      // 账目与转账是两张表，按实际类型分派删除。
      if (item.entry?.isRefund == true) {
        // 退款主键在投影中取负号，删除只撤销该退款，不误删同号原消费。
        await LedgerRepository.deleteRefund(-item.entry!.id);
      } else if (item.entry != null) {
        // 原消费若有关联退款由仓库明确拒绝，用户先进入退款管理处理。
        await LedgerRepository.deleteEntry(item.entry!.id);
      } else {
        // 剩余类型必为独立转账，只撤销两端余额影响，不误删同号收支。
        await LedgerRepository.deleteTransfer(item.transfer!.id);
      }
      await _reload();
      if (mounted) {
        // 删除已成功但刷新失败时，措辞必须区分开，避免用户以为没删掉而重复操作。
        _showMessage(_loadError == null ? '已删除' : '已删除，但刷新失败，请重试。');
      }
    } catch (error) {
      // 删除失败保留当前列表，错误不当作已经移除了目标。
      // 仅当前页面反馈失败，离页后的旧请求不再弹提示覆盖其他工具。
      if (mounted) _showMessage('删除失败：$error');
    } finally {
      // 无论如何都要解锁删除入口。
      if (mounted) setState(() => _deleting = false);
    }
  }

  /// 点击时间线某一条时，按类型打开对应的编辑表单。
  void _editItem(_TimelineItem item) {
    // 退款投影不可送入正金额收支编辑器，按稳定原支出身份打开退款明细。
    if (item.entry?.isRefund == true) {
      unawaited(_openRefunds(item.entry!.refundOfId!));
    } else if (item.entry != null) {
      // 真实收支继续沿用原编辑表单，创建时间与截图所有权不变。
      unawaited(_openEntry(item.entry));
    } else {
      // 转账仍走独立两端账户表单，不参与退款口径。
      unawaited(_openTransfer(item.transfer));
    }
  }

  /// 独立退款管理返回后重读日期窗和全历史汇总，预算、报表与余额同时刷新。
  Future<void> _openRefunds(int entryId) async {
    // 与原收支、转账编辑共用锁，避免多个表单基于相同旧消费并发写入。
    if (!_canWrite) return;
    // 退款管理与其他编辑互斥，不能同时打开两个依赖旧金额上限的表单。
    setState(() => _editorOpen = true);
    // 等待退款页面完整返回后统一刷新，路由关闭本身不代表有新增退款。
    try {
      await Navigator.of(context).push<void>(
        MaterialPageRoute(builder: (_) => LedgerRefundsPage(entryId: entryId)),
      );
    } finally {
      // 取消或成功都刷新实际数据，不以路由关闭推断是否存在新退款。
      if (mounted) {
        // 释放编辑锁后重读净支出与余额，让原消费和退款在同一快照下展示。
        setState(() => _editorOpen = false);
        await _reload();
      }
    }
  }

  // 所有入口反馈统一替换本页旧队列，保存日期和删除结果不会排在过期提示后面。
  /// 本页专用的提示：先清掉旧提示再显示新的。
  ///
  /// 用本页自己的 ScaffoldMessenger 而不是全局的，
  /// 是为了让「已保存到某日」这类提示不会跨路由留到别的页面。
  void _showFeedback(String message, {SnackBarAction? action}) {
    final ScaffoldMessengerState? messenger = _feedback.currentState;
    if (!mounted || messenger == null) return;
    messenger
      ..clearSnackBars()
      ..showSnackBar(
        SnackBar(
          content: Text(message),
          action: action,
          // SDK 对带 action 的提示默认持久化；显式保留原 4 秒反馈时长，不要求用户点击才消失。
          persist: false,
          duration: const Duration(seconds: 4),
        ),
      );
  }

  // 点击时冻结报表月份与完整快照；只交给系统保存器，不重读筛选列表或写入账本。
  Future<void> _exportMonth() async {
    // 导出和编辑互斥，同月连点不能叠加系统保存器。
    if (!_canWrite || _exportingMonth) return;
    final String month = _month;
    // 导出开始即占锁，选定月份内容在这次流程中冻结。
    setState(() => _exportingMonth = true);
    bool saving = false;
    try {
      // 导出范围独立于流水日期条件，明确读取报表所选整月。
      final first = DateTime(
        int.parse(month.substring(0, 4)),
        int.parse(month.substring(5, 7)),
      );
      final snapshot = await LedgerRepository.loadWindow(
        from: '$month-01',
        to: ledgerDateKey(DateTime(first.year, first.month + 1, 0)),
      );
      final export = encodeLedgerMonthCsv(snapshot, month: month);
      saving = true;
      final Uri? saved = await FilePicker.saveFile(
        fileName: 'MingYp-ledger-$month.csv',
        bytes: export.bytes,
        mimeType: 'text/csv',
        dialogTitle: '保存 $month 记账明细 CSV',
      );
      _showMessage(
        saved == null
            ? '已取消导出，账目保持不变'
            : '已保存 $month 记账明细 CSV'
                  '${export.rowCount == 0 ? '（无明细，仅表头）' : '（${export.rowCount} 条）'}',
      );
    } // 区分生成阶段和保存阶段失败，避免提示用户反复写同一份文件。
    catch (_) {
      // 保存器报错时只说明文件可能不完整，不把导出失败混同于账目保存失败。
      _showMessage(
        saving
            ? 'CSV 保存失败，请检查所选位置是否留下不完整文件；账目未修改。'
            : '未能生成所选月的 CSV，尚未打开保存器；账目未修改。',
      );
    } finally {
      // 保存器退出后释放锁，取消不改任何账目。
      if (mounted) setState(() => _exportingMonth = false);
    }
  }

  /// 常用条件显式应用后按日期窗重查，不将失效分类/账户替换成“全部”。
  Future<void> _savedFilters() async {
    // 快照未就绪或正在导出时不打开常用条件管理，避免条件冻结时机不明。
    if (!_canWrite || _exportingMonth) return;
    final snapshot = _snapshot!, filter = _filter;
    // 管理页打开期间冻结父页编辑，返回前不以旧筛选并发入账。
    setState(() => _editorOpen = true);
    // 常用条件的选择和应用同一错误边界处理，异常保留原账目。
    try {
      final selected = await Navigator.of(context).push<LedgerSavedFilter>(
        MaterialPageRoute(
          builder: (_) => LedgerSavedFiltersPage(
            current: LedgerSavedFilter(
              id: 0,
              name: '',
              scope: _dateRange != null
                  ? 'range'
                  : _allDates
                  ? 'all'
                  : 'month',
              filter: filter,
            ),
            description:
                '$_dateLabel · ${_categoryLabel(snapshot)} · ${_accountLabel(snapshot)} · ${_query.isEmpty ? '无关键词' : _query} · ${_type == null ? '全部类型' : ['支出', '收入', '转账'][_type!]}',
            categoryNames: {
              // 分类名只作用户核对提示，筛选身份仍是原分类主键。
              for (final category in snapshot.categories)
                category.id: category.name,
            },
            accountNames: {
              // 账户名按原档案投影显示，停用或重名不会改变查询身份。
              for (final account in snapshot.accounts) account.id: account.name,
            },
          ),
        ),
      );
      // 取消或离页不改原查询，原快照仍保持可读。
      if (selected == null || !mounted) return;
      final value = selected.filter;
      // 失效档案不能退化成全部分类或账户，拒绝应用避免扩大结果范围。
      if ((value.categoryId != null &&
              !snapshot.categories.any((c) => c.id == value.categoryId)) ||
          (value.accountId != null &&
              !snapshot.accounts.any((a) => a.id == value.accountId)))
        throw StateError('该筛选的分类或账户已不存在，请删除旧筛选并重新收藏');
      // 全部字段同批切换，避免半组条件暂时误读成更大查询范围。
      setState(() {
        _query = value.query;
        _search.text = _query;
        _type = value.type;
        _categoryId = value.categoryId;
        _accountId = value.accountId;
        _unassignedOnly = value.unassignedOnly;
        _allDates = selected.scope == 'all';
        _dateRange = selected.scope == 'range'
            ? DateTimeRange(
                start: DateTime.parse(value.fromDate!),
                end: DateTime.parse(value.toDate!),
              )
            : null;
      });
      await _reload();
    } // 应用失败说明原因，不把未应用条件显示为已经生效。
    catch (error) {
      _showMessage('常用筛选未应用：$error');
    } finally // 取消或导航失败也释放管理锁，不影响原账本读取资格。
    {
      // 仅当前页面仍在时解除管理锁，离页后不重绘旧账本。
      if (mounted) // 结束常用条件路由互斥，使刷新和原编辑入口恢复正常。
        setState(() => _editorOpen = false);
    }
  }

  /// 当前结果从已成功读取的日期窗及冻结条件导出，确认列明范围和精确行数。
  Future<void> _exportFiltered() async {
    // 导出只能从可靠完整日期窗开始，已有导出不能重复打开保存器。
    if (!_canWrite || _exportingMonth) return;
    final filter = _filter, snapshot = _snapshot!;
    final description =
        '${filter.fromDate ?? '最早'}～${filter.toDate ?? '最近'} · ${_type == null ? '全部类型' : ['支出', '收入', '转账'][_type!]} · ${_categoryLabel(snapshot)} · ${_accountLabel(snapshot)} · 关键词：${_query.isEmpty ? '无' : _query}';
    // 从冻结条件生成文件期间持有单一导出锁，范围不随界面切换变化。
    setState(() => _exportingMonth = true);
    bool saving = false;
    // 生成、范围确认和系统另存统一收尾，区分生成失败与可能半文件。
    try {
      final export = encodeLedgerFilteredCsv(snapshot, filter);
      final yes = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('导出当前筛选结果？'),
          content: Text(
            '$description\n共${export.rowCount}行。只含匹配明细，退款独立标明并带原单身份；不含截图、预算或余额。',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('选择位置导出'),
            ),
          ],
        ),
      );
      // 未明确确认或宿主已退出就不调用系统保存器。
      if (yes != true || !mounted) return;
      saving = true;
      final saved = await FilePicker.saveFile(
        fileName:
            'MingYp-ledger-filtered-${filter.fromDate ?? 'all'}-${filter.toDate ?? 'all'}.csv',
        bytes: export.bytes,
        mimeType: 'text/csv',
        dialogTitle: '保存当前筛选的${export.rowCount}行CSV',
      );
      _showMessage(
        saved == null ? '已取消筛选结果导出' : '已导出冻结筛选的${export.rowCount}行明细，原账目未改',
      );
    } // 保存异常只反馈文件结果，绝不误报账目保存或删除失败。
    catch (_) {
      _showMessage(saving ? '文件保存未完成，目标可能留下不完整文件；账目未改' : '筛选CSV生成未完成，账目未改');
    } finally // 导出取消、失败或成功都结束本次保存流程，不改原流水。
    {
      // 路由仍挂载才恢复导出按钮，离页后没有后台界面更新。
      if (mounted) // 释放本次系统保存互斥，让用户可以明确选择再次导出。
        setState(() => _exportingMonth = false);
    }
  }

  // 普通错误与操作结果复用相同反馈入口，不再创建根消息队列中的残留提示。
  void _showMessage(String message) => _showFeedback(message);
  // #endregion

  // #region 主界面与导航
  @override
  Widget build(BuildContext context) => ScaffoldMessenger(
    key: _feedback,
    // 本页 Scaffold 及内部账户/预算视图注册到独立 Messenger，离页销毁不操作根消息状态。
    child: _buildScaffold(),
  );

  // 只拆分页面承载，不改变原有表单、筛选或 Navigator 行为。
  Widget _buildScaffold() => Scaffold(
    appBar: AppBar(
      title: const Text('记账'),
      actions: <Widget>[
        // 工具间直接切换：打开其他工具根页，返回时仍保留当前账本与月份。
        IconButton(
          tooltip: '切换工具',
          onPressed: () => showToolSwitcher(context, 'ledger'),
          icon: const Icon(Icons.swap_horiz),
        ),
        // 日历视图：按天查看所选月份支出，只读打开不修改账本。
        IconButton(
          tooltip: '按天日历视图',
          onPressed: () => Navigator.of(context).push<void>(
            MaterialPageRoute<void>(
              builder: (_) => LedgerCalendarPage(initialMonth: _month),
            ),
          ),
          icon: const Icon(Icons.calendar_month_outlined),
        ),
        // 导入必须经过逐条预览，顶栏动作只打开路由，不直接写账本。
        IconButton(
          tooltip: '导入本应用CSV',
          onPressed: _canWrite ? _importCsv : null,
          icon: const Icon(Icons.file_upload_outlined),
        ),
        // 顶栏四个入口：固定收支、模板管理、分类管理、刷新。
        // 前三个要求可写，刷新则要求当前没有正在进行的刷新/删除/编辑。
        IconButton(
          tooltip: '固定收支待确认',
          onPressed: _canWrite ? _manageRecurring : null,
          icon: const Icon(Icons.event_repeat_outlined),
        ),
        IconButton(
          tooltip: '常用模板管理与使用',
          onPressed: _canWrite ? _manageTemplates : null,
          icon: const Icon(Icons.bookmarks_outlined),
        ),
        IconButton(
          tooltip: '分类管理',
          onPressed: _canWrite ? _manageCategories : null,
          icon: const Icon(Icons.category_outlined),
        ),
        // 更多工具菜单：存钱计划、分期还款与 AA 分摊，均为独立工具不写账本。
        PopupMenuButton<String>(
          tooltip: '更多记账工具',
          icon: const Icon(Icons.widgets_outlined),
          onSelected: (String action) {
            // 菜单只负责打开对应工具页面，不直接修改任何账目。
            if (action == 'plans') {
              Navigator.of(context).push<void>(
                MaterialPageRoute<void>(
                  builder: (_) => const LedgerPlansPage(),
                ),
              );
            } else if (action == 'aa') {
              // 选择 AA 分摊时打开独立计算页
              Navigator.of(context).push<void>(
                MaterialPageRoute<void>(builder: (_) => const LedgerAaPage()),
              );
            } else if (action == 'debts') {
              // 借入借出/报销登记独立页，不写流水账户预算
              Navigator.of(context).push<void>(
                MaterialPageRoute<void>(
                  builder: (_) => const LedgerDebtsPage(),
                ),
              );
            } else if (action == 'credit_cards') {
              // 信用卡登记独立页，不写流水不自动扣款
              Navigator.of(context).push<void>(
                MaterialPageRoute<void>(
                  builder: (_) => const LedgerCreditCardsPage(),
                ),
              );
            } else if (action == 'jobs') {
              // 求职进度独立页，阶段与复盘由用户维护
              Navigator.of(context).push<void>(
                MaterialPageRoute<void>(builder: (_) => const LedgerJobsPage()),
              );
            } else if (action == 'screenshot') {
              // 截图识别：本地 OCR 后预填收支表单
              unawaited(_screenshotEntry());
            } else if (action == 'month_start') {
              // 账期起始日偏好，只影响流水窗口统计
              unawaited(_editMonthStartDay());
            } else if (action == 'menuVisibility') {
              // 固定恢复入口：打开菜单显示设置弹窗。
              unawaited(_openMenuVisibility());
            }
          },
          itemBuilder: (_) => buildConfigurableMenuItems<String>(
            hiddenKeys: MenuVisibilityStore.instance.hiddenFor('ledger'),
            keyOf: (String value) => value,
            settingsValue: 'menuVisibility',
            entries: const <PopupMenuEntry<String>>[
              PopupMenuItem<String>(
                value: 'plans',
                child: ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.savings_outlined),
                  title: Text('存钱计划 / 分期还款'),
                ),
              ),
              PopupMenuItem<String>(
                value: 'aa',
                child: ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.groups_outlined),
                  title: Text('AA 分摊'),
                ),
              ),
              PopupMenuItem<String>(
                value: 'debts',
                child: ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.handshake_outlined),
                  title: Text('借入借出 / 报销登记'),
                ),
              ),
              PopupMenuItem<String>(
                value: 'credit_cards',
                child: ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.credit_card_outlined),
                  title: Text('信用卡'),
                ),
              ),
              PopupMenuItem<String>(
                value: 'jobs',
                child: ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.work_outline),
                  title: Text('求职进度'),
                ),
              ),
              PopupMenuItem<String>(
                value: 'screenshot',
                child: ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.photo_camera_back_outlined),
                  title: Text('截图识别记账（选支付截图自动填金额时间）'),
                ),
              ),
              PopupMenuItem<String>(
                value: 'month_start',
                child: ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.event_outlined),
                  title: Text('账期起始日（按发工资日算月）'),
                ),
              ),
            ],
          ),
        ),
        IconButton(
          tooltip: '刷新数据',
          onPressed: _refreshing || _deleting || _editorOpen ? null : _reload,
          icon: const Icon(Icons.refresh),
        ),
      ],
    ),
    body: SafeArea(top: false, bottom: false, child: _buildBody()),
    // 「记一笔」悬浮按钮只在流水/报表两页出现：
    // 账户页与预算页的核心动作是它们自己的，不该被记一笔入口抢走。
    floatingActionButton: _tab <= 1
        ? FloatingActionButton.extended(
            heroTag: 'ledger-new-entry',
            onPressed: _canWrite ? () => _openEntry() : null,
            icon: const Icon(Icons.add),
            label: const Text('记一笔'),
          )
        : null,
    bottomNavigationBar: NavigationBar(
      selectedIndex: _tab,
      onDestinationSelected: _selectTab,
      // 四个页签：流水 / 报表 / 账户 / 预算，顺序对应 _tab 的 0..3。
      destinations: const <NavigationDestination>[
        NavigationDestination(icon: Icon(Icons.receipt_long), label: '流水'),
        NavigationDestination(icon: Icon(Icons.bar_chart), label: '报表'),
        NavigationDestination(
          icon: Icon(Icons.account_balance_wallet),
          label: '账户',
        ),
        NavigationDestination(icon: Icon(Icons.savings_outlined), label: '预算'),
      ],
    ),
  );

  /// 正文分三种状态：首次加载中 / 从未成功读取（错误页 + 重试）/ 正常内容。
  ///
  /// 关键区别：已经有旧快照但刷新失败时**不显示错误页**，
  /// 而是保留列表并在上方挂一条警示横幅——用户还能查看数据，只是暂时不能写。
  Widget _buildBody() {
    // 首次加载：还没有任何快照，显示整页转圈。
    if (_loading) {
      return const Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            CircularProgressIndicator(),
            SizedBox(height: 12),
            Text('正在读取账本…'),
          ],
        ),
      );
    }
    final LedgerSnapshot? snapshot = _snapshot;
    // 从未成功读取过：只能显示错误页，操作入口一个都不给。
    if (snapshot == null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              const Icon(Icons.error_outline, size: 40),
              const SizedBox(height: 16),
              Text(_loadError ?? '未能读取账本', textAlign: TextAlign.center),
              const SizedBox(height: 16),
              FilledButton.icon(
                onPressed: _refreshing ? null : _reload,
                icon: const Icon(Icons.refresh),
                label: const Text('重试'),
              ),
            ],
          ),
        ),
      );
    }
    return Column(
      children: <Widget>[
        // 刷新或删除进行中时给一条细进度条。
        if (_refreshing || _deleting) const LinearProgressIndicator(),
        // 有旧快照但本次刷新失败：保留内容 + 明确告知「这是上次的数据」。
        if (_loadError != null)
          MaterialBanner(
            content: Text('刷新失败，当前为上次读取的数据。\n$_loadError'),
            leading: const Icon(Icons.warning_amber),
            actions: <Widget>[
              TextButton(onPressed: _reload, child: const Text('重试')),
            ],
          ),
        Expanded(
          // 保留各页滚动与月/年选择状态，不因切换导航重建表单或报表偏好。
          // 用 IndexedStack 而不是按需构建：四个页签的滚动位置与表单草稿都要留住。
          child: IndexedStack(
            index: _tab,
            children: <Widget>[
              _buildLedger(snapshot),
              LedgerReportsView(
                snapshot: snapshot,
                month: _month,
                onMonthChanged: _setMonth,
                // 只有可写且没有正在导出的月份时才允许导出。
                onExportMonth: _canWrite && !_exportingMonth
                    ? _exportMonth
                    : null,
                exportingMonth: _exportingMonth,
              ),
              LedgerAccountsView(
                snapshot: snapshot,
                // 账户页的所有写操作同样受主页面可写性约束。
                enabled: _canWrite,
                onChanged: _reloadForManagement,
                onTransfer: () => _openTransfer(),
              ),
              LedgerBudgetView(
                snapshot: snapshot,
                enabled: _canWrite,
                month: _month,
                onMonthChanged: _setMonth,
                onChanged: _reloadForManagement,
              ),
            ],
          ),
        ),
      ],
    );
  }
  // #endregion

  // #region 流水范围与筛选
  /// 由当前界面条件组装出流水查询条件。
  ///
  /// 日期范围的优先级是**显式范围 > 全部日期 > 当前月份**：
  /// 用户手动选了范围就按范围查；勾了「全部日期」就不限时间；
  /// 什么都没选时只看当前月份。
  LedgerFilter get _filter {
    String? from;
    String? to;
    if (_dateRange != null) {
      // 用户显式选了范围：直接用它，两端都包含。
      from = ledgerDateKey(_dateRange!.start);
      to = ledgerDateKey(_dateRange!.end);
    } else if (!_allDates) {
      // 未勾选全部日期时按当前月窗口
      // 默认范围 = 当前月：从 1 号到下个月第 0 天（即本月最后一天）。
      from = '$_month-01';
      final int year = int.parse(_month.substring(0, 4));
      final int month = int.parse(_month.substring(5, 7));
      to = ledgerDateKey(DateTime(year, month + 1, 0));
    }
    return LedgerFilter(
      query: _query,
      type: _type,
      categoryId: _categoryId,
      accountId: _accountId,
      unassignedOnly: _unassignedOnly,
      fromDate: from,
      toDate: to,
      // 账本筛选与其它条件独立：切换账本不影响搜索与类型条件。
      bookId: _bookId,
    );
  }

  /// 账本筛选片的显示文案：全部账本时显示「全部账本」，否则显示当前账本名。
  String _bookLabel(LedgerSnapshot snapshot) {
    final int? id = _bookId;
    // 未选账本时显示合并视图的名称。
    if (id == null) return '全部账本';
    for (final LedgerBook book in snapshot.books) {
      // 逐个账本查找显示名
      if (book.id == id) return book.name; // 命中即返回该账本名称
    }
    // 快照里找不到该账本（已删除）时回到合并视图文案。
    return '全部账本';
  }

  /// 当前是否有任何生效的筛选条件，用于决定要不要显示「重置」入口。
  bool get _hasFilters =>
      _query.trim().isNotEmpty ||
      _type != null ||
      _categoryId != null ||
      _accountId != null ||
      _unassignedOnly ||
      _allDates ||
      _dateRange != null;

  /// 切换当前账本：null 表示全部账本；切换后按新账本重查流水与统计。
  Future<void> _chooseBook(List<LedgerBook> books) async {
    // 刷新中不接受切换，避免旧结果覆盖新账本的数据。
    if (_refreshing) return;
    final int? picked = await showModalBottomSheet<int?>(
      context: context,
      useSafeArea: true,
      showDragHandle: true,
      builder: (BuildContext sheetContext) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: <Widget>[
            const ListTile(title: Text('选择账本')),
            // 「全部账本」选项固定在最前，方便随时回到合并视图。
            ListTile(
              leading: const Icon(Icons.all_inbox_outlined),
              title: const Text('全部账本'),
              trailing: _bookId == null ? const Icon(Icons.check) : null,
              onTap: () => Navigator.of(sheetContext).pop(-1),
            ),
            for (final LedgerBook book in books) // 逐个账本生成选择项
              ListTile(
                leading: const Icon(Icons.book_outlined),
                title: Text(book.name),
                // 停用账本仍可见，避免用户以为历史数据丢了。
                subtitle: book.isArchived ? const Text('已停用') : null,
                trailing: _bookId == book.id ? const Icon(Icons.check) : null,
                onTap: () => Navigator.of(sheetContext).pop(book.id),
              ),
          ],
        ),
      ),
    );
    // 取消选择时不改变当前账本。
    if (picked == null) return;
    final int? next = picked == -1 ? null : picked;
    // 账本没变时不重新查询，避免无意义的刷新。
    if (next == _bookId) return;
    setState(() => _bookId = next); // 切换账本后重新查询
    await _reload();
  }

  /// 截图识别记账：选支付截图 → 本地识别 → 预填收支表单交给用户确认。
  ///
  /// 识别全程在设备上完成，截图不上传；识别失败只提示原因，不写任何账目。
  Future<void> _screenshotEntry() async {
    // 刷新中不接受截图识别，避免用旧快照预填表单。
    if (_refreshing || _snapshot == null) return;
    // 打开期间锁住其它写入入口，避免识别途中被别的操作改掉快照。
    setState(() => _editorOpen = true);
    try {
      // 识别与表单提交失败只提示原因，账本内容保持不变
      final String? date = await showLedgerScreenshotEntry(
        context,
        snapshot: _snapshot!,
      );
      // 保存成功后刷新流水列表；取消时不刷新。
      if (date != null && mounted) await _reload();
    } catch (error) {
      // 识别或表单失败只提示原因，账本内容保持不变。
      if (mounted) _showMessage('截图识别记账失败：$error');
    } finally {
      // 无论成败都释放写入锁。
      if (mounted) setState(() => _editorOpen = false);
    }
  }

  /// 打开账本管理页：新建、重命名与删除都在独立页面完成。
  Future<void> _manageBooks() async {
    if (_refreshing) return;
    // 管理页返回后重新读取账本与流水，保证界面显示最新状态。
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(builder: (_) => const LedgerBooksPage()),
    );
    if (mounted) await _reload(); // 管理页返回后刷新数据
  }

  /// 清空全部流水筛选条件，回到「当前月份、无条件」的默认视图。
  void _resetFilters() {
    _search.clear();
    // 重置筛选同时恢复按月窗口，不能只清界面标签却仍读全历史。
    setState(() {
      _query = '';
      _type = null;
      _categoryId = null;
      _accountId = null;
      _unassignedOnly = false;
      _allDates = false;
      _dateRange = null;
    });
    // 从全部日期返回当前月时收窄数据库窗口。
    unawaited(_reload());
  }

  /// 选择流水类型筛选（支出/收入/转账/全部）。
  ///
  /// 切换类型时会顺带清理不再适用的其它条件：
  /// 转账没有分类、也没有「未分配账户」的概念，
  /// 保留这些条件只会得到一个无法解释的空列表。
  void _chooseType(int? type) => setState(() {
    _type = type;
    if (type == 2) {
      // 转账没有分类或未分配账户状态，撤掉不适用条件而非给无解释空列表。
      _categoryId = null;
      _unassignedOnly = false;
    } else if (type != null && _categoryId != null) {
      // 已选分类与目标类型不匹配（例如选了「餐饮」却切到收入），一并清掉。
      for (final LedgerCategory category in _snapshot!.categories) {
        if (category.id == _categoryId && category.type != type) {
          _categoryId = null;
        }
      }
    }
  });

  /// 当前日期条件的可读描述，显示在筛选条目上。
  String get _dateLabel {
    final DateTimeRange? range = _dateRange;
    if (range != null) {
      return '${ledgerDateKey(range.start)} ～ ${ledgerDateKey(range.end)}';
    }
    return _allDates ? '全部日期' : '当前月份';
  }

  /// 选择日期范围：全部日期 / 当前月份 / 自定义区间。
  ///
  /// 自定义区间会清掉「全部日期」标记，两者互斥——
  /// 同时成立会让查询条件互相矛盾。
  Future<void> _chooseDateScope(_DateScope scope) async {
    // 自定义范围先明确选择日期，取消保持旧窗口。
    if (scope == _DateScope.range) {
      final DateTimeRange? range = await showDateRangePicker(
        context: context,
        firstDate: DateTime(1),
        lastDate: DateTime(9999, 12, 31),
        initialDateRange: _dateRange,
        helpText: '选择流水日期范围',
        cancelText: '取消',
        confirmText: '确定',
        saveText: '使用此范围',
      );
      // 用户取消就保持原日期条件。
      if (!mounted || range == null) return;
      // 日期范围和全日期状态一起切换，避免两个条件互相冲突。
      setState(() {
        _dateRange = range;
        _allDates = false;
      });
    } else {
      // 选「全部」或「当前月份」：清掉自定义区间，避免两者同时生效。
      setState(() {
        _dateRange = null;
        _allDates = scope == _DateScope.all;
      });
    }
    // 查询范围改变后重新读取，而非在残缺的旧月快照上筛选。
    await _reload();
  }

  /// 选择分类筛选。
  ///
  /// 转账类型下直接不响应（转账没有分类）。
  /// 列表按当前类型过滤；已停用的分类仍然列出，因为历史记录里可能还引用它们。
  Future<void> _chooseCategory(LedgerSnapshot snapshot) async {
    // 转账不参与分类筛选。
    if (_type == 2) return;
    final int? choice = await _pickFilter(
      title: '筛选分类',
      selected: _categoryId ?? 0,
      options: <_FilterOption>[
        // 0 是「全部分类」的哨兵值，不对应任何真实分类 ID。
        const _FilterOption(value: 0, label: '全部分类'),
        for (final LedgerCategory category in snapshot.categories)
          if (_type == null || category.type == _type)
            _FilterOption(
              value: category.id,
              label: category.name,
              detail:
                  '${category.type == 0 ? '支出' : '收入'}${category.isArchived ? ' · 已停用（历史仍可筛选）' : ''}',
            ),
      ],
    );
    // 用户取消选择就保持原条件。
    if (!mounted || choice == null) return;
    setState(() => _categoryId = choice == 0 ? null : choice);
  }

  /// 选择账户筛选；`-1` 表示「未分配账户」。
  ///
  /// 「未分配账户」是个特殊语义：这笔钱参与收支统计，但不属于任何账户，
  /// 所以也就不会影响任何账户余额。转账类型下这个选项没有意义，直接不提供。
  Future<void> _chooseAccount(LedgerSnapshot snapshot) async {
    final int? choice = await _pickFilter(
      title: '筛选账户',
      selected: _unassignedOnly ? -1 : (_accountId ?? 0),
      options: <_FilterOption>[
        const _FilterOption(value: 0, label: '全部账户'),
        // 转账不涉及「未分配账户」，只在非转账时提供。
        if (_type != 2)
          const _FilterOption(
            value: -1,
            label: '未分配账户',
            detail: '参与收支统计，不参与任何账户余额',
          ),
        for (final LedgerAccount account in snapshot.accounts)
          _FilterOption(
            value: account.id,
            label: account.name,
            detail: account.isArchived ? '已停用（历史仍可筛选）' : null,
          ),
      ],
    );
    if (!mounted || choice == null) return;
    setState(() {
      // -1 只用于「未分配」，其它值要么是具体账户，要么是「全部」。
      _unassignedOnly = choice == -1;
      _accountId = choice <= 0 ? null : choice;
    });
  }

  // 长列表用独立可滚动选择面板，不把全部自定义分类塞进一条横向控件。
  /// 通用的「从列表里挑一项」底部面板，用于分类与账户筛选。
  ///
  /// 用高度 65% 的可滚动面板：自定义分类与账户可能很多，
  /// 塞进横向控件会挤成一排点不准的小块，也放不下描述文字。
  Future<int?> _pickFilter({
    required String title,
    required int selected,
    required List<_FilterOption> options,
  }) => showModalBottomSheet<int>(
    context: context,
    useSafeArea: true,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (BuildContext sheetContext) => SizedBox(
      height: MediaQuery.sizeOf(sheetContext).height * 0.65,
      child: Column(
        children: <Widget>[
          // 面板标题：说明这次在选什么（如「选择分类」）。
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
            child: Text(
              title,
              style: Theme.of(sheetContext).textTheme.titleLarge,
            ),
          ),
          Expanded(
            // 全部选项放进可滚动列表：自定义分类与账户可能很多，不硬塞进一屏。
            child: ListView.builder(
              itemCount: options.length,
              itemBuilder: (_, int index) {
                final _FilterOption option = options[index];
                return ListTile(
                  // 选中项用实心勾 + 高亮；其余用空心圆，一眼能看出当前值。
                  selected: selected == option.value,
                  leading: Icon(
                    selected == option.value
                        ? Icons.check_circle
                        : Icons.circle_outlined,
                  ),
                  title: Text(option.label),
                  // 有补充说明就显示为副标题（如「已停用」「无此账户」）。
                  subtitle: option.detail == null ? null : Text(option.detail!),
                  // 点选即返回值并关闭面板；取消（返回）则是 null，由调用方保留原值。
                  onTap: () => Navigator.of(sheetContext).pop(option.value),
                );
              },
            ),
          ),
        ],
      ),
    ),
  );

  /// 分类筛选条目的显示文案：找到具体分类就用它的名字，否则显示「全部分类」。
  String _categoryLabel(LedgerSnapshot snapshot) {
    for (final LedgerCategory category in snapshot.categories) {
      if (category.id == _categoryId) return category.name;
    }
    return '全部分类';
  }

  /// 账户筛选条目的显示文案；「未分配账户」优先于具体账户判断。
  String _accountLabel(LedgerSnapshot snapshot) {
    if (_unassignedOnly) return '未分配账户';
    for (final LedgerAccount account in snapshot.accounts) {
      if (account.id == _accountId) return account.name;
    }
    return '全部账户';
  }
  // #endregion

  // #region 流水列表构建
  /// 将当前日期窗与筛选装配为统一时间线，退款沿用原支出关系并参与净支出汇总。
  Widget _buildLedger(LedgerSnapshot snapshot) {
    final LedgerFilter filter = _filter;
    final List<EntryRecord> entries = filterLedgerEntries(
      snapshot.entries,
      filter,
    );
    final List<TransferRecord> transfers = filterLedgerTransfers(
      snapshot.transfers,
      filter,
    );
    final LedgerSummary summary = summarizeEntries(entries);
    final LedgerSummary monthSummary = summarizeEntries(
      snapshot.reportEntries.where(
        (EntryRecord entry) => entry.date.startsWith('$_month-'),
      ),
    );
    final List<_TimelineItem> items =
        <_TimelineItem>[
          // 收支明细转为统一时间线条目，保留原记录身份。
          for (final EntryRecord entry in entries) _TimelineItem.entry(entry),
          // 转账使用独立条目类型，展示不会误成收支。
          for (final TransferRecord transfer in transfers)
            _TimelineItem.transfer(transfer),
        ]..sort((_TimelineItem a, _TimelineItem b) {
          final int dateOrder = b.date.compareTo(a.date);
          // 日期优先排序，不用创建时间改写补记归属。
          if (dateOrder != 0) return dateOrder;
          final int timeOrder = b.createdAt.compareTo(a.createdAt);
          // 同日再按创建时刻排序，仍相同才用身份稳定排序。
          if (timeOrder != 0) return timeOrder;
          final int idOrder = b.id.compareTo(a.id);
          return idOrder != 0 ? idOrder : a.kind.compareTo(b.kind);
        });
    final Map<String, List<_TimelineItem>> groups =
        <String, List<_TimelineItem>>{};
    // 按归属日期分组生成标题，不能按当前月份重写旧账日期。
    for (final _TimelineItem item in items) {
      (groups[item.date] ??= <_TimelineItem>[]).add(item);
    }
    // 只构建轻量行描述；SliverList 按可见范围创建 Widget，长流水不一次渲染全量。
    final List<_TimelineRow> rows = <_TimelineRow>[
      // 每组先放日期标题再放明细，保证屏幕展示可追溯到当天。
      for (final MapEntry<String, List<_TimelineItem>> group
          in groups.entries) ...<_TimelineRow>[
        _TimelineRow.header(group.key, group.value),
        // 组内沿用已排序条目，不重新按类型打散。
        for (final _TimelineItem item in group.value) _TimelineRow.item(item),
      ],
    ];
    return RefreshIndicator(
      onRefresh: _reload,
      child: CustomScrollView(
        key: const PageStorageKey<String>('ledger-timeline'),
        physics: const AlwaysScrollableScrollPhysics(),
        slivers: <Widget>[
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
            sliver: SliverToBoxAdapter(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  // 月度总览可折叠：折叠后首屏直接露出流水搜索与明细，状态只在本次会话保留。
                  if (_overviewCollapsed)
                    Card(
                      margin: EdgeInsets.zero,
                      child: ListTile(
                        dense: true,
                        leading: const Icon(Icons.expand_more),
                        title: Text('$_month 月度总览（已收起）'),
                        subtitle: Text(
                          '收入 ¥${centsToDisplay(monthSummary.incomeCents)} · 支出 ¥${centsToDisplay(monthSummary.expenseCents)}',
                        ),
                        trailing: TextButton(
                          // 点击展开后恢复完整月度总览卡片。
                          onPressed: () =>
                              setState(() => _overviewCollapsed = false),
                          child: const Text('展开'),
                        ),
                      ),
                    )
                  else ...<Widget>[
                    _LedgerOverview(
                      month: _month,
                      summary: monthSummary,
                      budget: snapshot.monthBudgets[_month],
                      onPrev: _canShiftMonth(-1)
                          ? () => _setMonth(shiftMonthKey(_month, -1))
                          : null,
                      onNext: _canShiftMonth(1)
                          ? () => _setMonth(shiftMonthKey(_month, 1))
                          : null,
                      onPickMonth: _pickMonth,
                      onBudget: () => _selectTab(3),
                    ),
                    Align(
                      alignment: Alignment.centerRight,
                      child: TextButton.icon(
                        // 点击收起只折叠总览显示，不修改任何账目或筛选条件。
                        onPressed: () =>
                            setState(() => _overviewCollapsed = true),
                        icon: const Icon(Icons.expand_less, size: 18),
                        label: const Text('收起月度总览'),
                      ),
                    ),
                  ],
                  const SizedBox(height: 12),
                  // 模板的文字入口放在下方「筛选结果」同一行：这里不再放通栏按钮，
                  // 两行筛选片才能完整露在「记一笔」悬浮按钮上方，不被它压住。
                  // 搜索框：输入即改 _query，列表随筛选实时更新；
                  // 有内容时右侧出现清空按钮。
                  TextField(
                    controller: _search,
                    onChanged:
                        (String value) => // 文本只过滤当前已加载日期窗，不触发隐式全历史导出。
                            setState(() => _query = value),
                    decoration: InputDecoration(
                      hintText: '搜索备注、分类、账户或标签',
                      prefixIcon: const Icon(Icons.search),
                      suffixIcon: _query.isEmpty
                          ? null
                          : IconButton(
                              tooltip: '清空搜索',
                              onPressed: () {
                                _search.clear();
                                // 清关键词立即展示当前日期窗全部明细，其他筛选仍保留。
                                setState(() => _query = '');
                              },
                              icon: const Icon(Icons.clear),
                            ),
                    ),
                  ),
                  const SizedBox(height: 12),
                  // 收支类型筛选片：全部 / 支出 / 收入 / 转账，单选。
                  Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    children: <Widget>[
                      // 四种类型选项共享同一筛选入口，避免转账和收支条件失配。
                      for (final MapEntry<int, String> type
                          in const <int, String>{
                            -1: '全部',
                            0: '支出',
                            1: '收入',
                            2: '转账',
                          }.entries)
                        ChoiceChip(
                          label: Text(type.value),
                          // 未选时按 -1 处理：null 与「全部」都显示为同一个选中态。
                          selected: (_type ?? -1) == type.key,
                          onSelected: (_) =>
                              _chooseType(type.key == -1 ? null : type.key),
                        ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  // 第二行筛选片：日期范围、分类、账户，以及「重置」。
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: <Widget>[
                      // 日期范围：当前月份 / 全部日期 / 自定义范围。
                      PopupMenuButton<_DateScope>(
                        tooltip: '日期范围',
                        onSelected: _chooseDateScope,
                        itemBuilder: (_) => const <PopupMenuEntry<_DateScope>>[
                          PopupMenuItem<_DateScope>(
                            value: _DateScope.month,
                            child: Text('当前月份'),
                          ),
                          PopupMenuItem<_DateScope>(
                            value: _DateScope.all,
                            child: Text('全部日期'),
                          ),
                          PopupMenuItem<_DateScope>(
                            value: _DateScope.range,
                            child: Text('自定义日期范围'),
                          ),
                        ],
                        child: Chip(
                          avatar: const Icon(Icons.date_range, size: 18),
                          label: Text(_dateLabel),
                        ),
                      ),
                      ActionChip(
                        avatar: const Icon(Icons.category_outlined, size: 18),
                        label: Text(_categoryLabel(snapshot)),
                        // 转账不属于任何收支分类，因此转账筛选下禁用分类入口。
                        onPressed: _type == 2
                            ? null
                            : () => _chooseCategory(snapshot),
                      ),
                      ActionChip(
                        avatar: const Icon(
                          Icons.account_balance_wallet_outlined,
                          size: 18,
                        ),
                        // 账户筛选不受类型限制：转账也按账户筛。
                        label: Text(_accountLabel(snapshot)),
                        onPressed: () => _chooseAccount(snapshot),
                      ),
                      // 账本选择：切换后只显示该账本的流水与统计。
                      ActionChip(
                        avatar: const Icon(Icons.book_outlined, size: 18),
                        label: Text(_bookLabel(snapshot)),
                        onPressed: () => _chooseBook(snapshot.books),
                      ),
                      // 账本管理入口：新建、重命名与删除账本。
                      ActionChip(
                        avatar: const Icon(
                          Icons.settings_input_component,
                          size: 18,
                        ),
                        label: const Text('管理账本'),
                        onPressed: _manageBooks,
                      ),
                      // 只有确实加了筛选条件才显示「重置」，避免一个无意义的按钮。
                      if (_hasFilters)
                        TextButton.icon(
                          onPressed: _resetFilters,
                          icon: const Icon(Icons.filter_alt_off, size: 18),
                          label: const Text('重置'),
                        ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 8,
                    children: [
                      TextButton.icon(
                        onPressed: _canWrite && !_exportingMonth
                            ? _savedFilters
                            : null,
                        icon: const Icon(Icons.filter_alt_outlined),
                        label: const Text('常用筛选'),
                      ),
                      TextButton.icon(
                        onPressed: _canWrite && !_exportingMonth
                            ? _exportFiltered
                            : null,
                        icon: const Icon(Icons.file_download_outlined),
                        label: const Text('导出当前结果'),
                      ),
                    ],
                  ),
                  _FilterSummary(
                    summary: summary,
                    transfers: transfers.length,
                    templates: snapshot.templates.length,
                    onTemplates: _canWrite ? _manageTemplates : null,
                  ),
                  const SizedBox(height: 8),
                  // 空结果区别筛选为空与月份无账目，方便用户选择重置或新建。
                  if (items.isEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 32),
                      child: Column(
                        children: <Widget>[
                          // 空态用紧凑横排，给说明留出可视高度，避免被底部悬浮按钮挡住。
                          Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: <Widget>[
                              const Icon(Icons.receipt_long_outlined, size: 24),
                              const SizedBox(width: 8),
                              Flexible(
                                child: Text(
                                  _hasFilters ? '当前条件下没有流水' : '这个月还没有账目',
                                  textAlign: TextAlign.center,
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 8),
                          // 有筛选条件时给「重置筛选」按钮，否则引导用户记第一笔。
                          // 两种空态文案不同：空月与筛选无结果是两回事。
                          if (_hasFilters)
                            TextButton(
                              onPressed: _resetFilters,
                              child: const Text('重置筛选'),
                            )
                          else
                            Text(
                              '点击“记一笔”开始，也可以选择日期补记旧账。',
                              textAlign: TextAlign.center,
                              style: Theme.of(context).textTheme.bodySmall,
                            ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
          ),
          SliverPadding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            // 行列表：每行要么是一条流水（可能带分组头），要么是日期分组标题。
            sliver: SliverList.builder(
              itemCount: rows.length,
              itemBuilder: (BuildContext context, int index) {
                final _TimelineRow row = rows[index];
                // 有 item 就是普通流水行，否则是某一天的分组标题。
                if (row.item != null) {
                  return _TimelineTile(
                    item: row.item!,
                    enabled: _canWrite,
                    onEdit: () => _editItem(row.item!),
                    onDelete: () => _deleteItem(row.item!),
                    onRefund: () => _openRefunds(
                      row.item!.entry!.refundOfId ?? row.item!.entry!.id,
                    ),
                  );
                }
                return _DayHeader(date: row.date!, items: row.group!);
              },
            ),
          ),
          // 底部留白：避免最后一行被「记一笔」悬浮按钮盖住。
          const SliverToBoxAdapter(child: SizedBox(height: 100)),
        ],
      ),
    );
  }
  // #endregion
}

// #region 总览与筛选小计
// 总览始终是所选自然月全部收支；筛选小计另列，避免预算随搜索缩水。
class _LedgerOverview extends StatelessWidget {
  const _LedgerOverview({
    required this.month,
    required this.summary,
    required this.budget,
    required this.onPrev,
    required this.onNext,
    required this.onPickMonth,
    required this.onBudget,
  });

  final String month;
  final LedgerSummary summary;
  final int? budget;
  final VoidCallback? onPrev;
  final VoidCallback? onNext;
  final VoidCallback onPickMonth;
  final VoidCallback onBudget;

  /// 顶部概览卡片：月份切换 + 收支与预算摘要。
  ///
  /// 预算状态由 `computeBudget` 统一计算，这里只负责展示：
  /// 超支文案的负号要先去符号再显示，避免「最小负数取反」这种边界绕回。
  @override
  Widget build(BuildContext context) {
    final BudgetState? state = budget == null
        ? null
        : computeBudget(limitCents: budget!, usedCents: summary.expenseCents);
    // 只有查看本月且已设总预算时才计算「每天还能花多少」。
    final DailyAllowance? allowance = budget == null
        ? null
        : computeDailyAllowance(
            budgetCents: budget!,
            usedCents: summary.expenseCents,
            month: month,
            today: DateTime.now(),
          );
    // 先格式化原差额再去负号，避免旧预算的最小负整数在取反时绕回。
    final String overrunText = state == null
        ? ''
        : centsToDisplay(state.remainingCents).replaceFirst('-', '');
    return Card(
      // 不带外边距：卡片与下方搜索框、筛选片同宽，左右边缘对齐。
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            // 月份切换行：左右箭头 + 中间可点的月份（点开日期选择器）。
            Row(
              children: <Widget>[
                IconButton(
                  tooltip: '上个月',
                  onPressed: onPrev,
                  icon: const Icon(Icons.chevron_left),
                ),
                Expanded(
                  child: TextButton(
                    onPressed: onPickMonth,
                    child: Text(
                      month,
                      style: Theme.of(context).textTheme.titleLarge,
                    ),
                  ),
                ),
                IconButton(
                  tooltip: '下个月',
                  onPressed: onNext,
                  icon: const Icon(Icons.chevron_right),
                ),
              ],
            ),
            Text(
              // 明确写「不受流水筛选影响」：这张卡是整月总览，不随搜索缩水。
              '月度总览 · 不受流水筛选影响',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 12),
            // 结余：本月收入减支出，用主色、大字并自适应缩放。
            Text('结余', style: Theme.of(context).textTheme.bodySmall),
            FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              child: Text(
                '¥ ${centsToDisplay(summary.balanceCents)}',
                style: Theme.of(context).textTheme.headlineMedium?.copyWith(
                  color: Theme.of(context).colorScheme.primary,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            const SizedBox(height: 16),
            // 收入（绿）与支出（红）两栏并排。
            Row(
              children: <Widget>[
                Expanded(
                  child: _OverviewAmount(
                    label: '收入',
                    cents: summary.incomeCents,
                    color: Colors.green.shade700,
                  ),
                ),
                const SizedBox(width: 16),
                Expanded(
                  child: _OverviewAmount(
                    label: '支出',
                    cents: summary.expenseCents,
                    color: Colors.red.shade700,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 14),
            // 预算条：整块可点，跳到预算页设置或查看详情。
            InkWell(
              borderRadius: BorderRadius.circular(8),
              onTap: onBudget,
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 6),
                // 未设预算时显示引导文案；设了才显示额度、剩余/超支与进度条。
                child: state == null
                    ? const Row(
                        children: <Widget>[
                          Icon(Icons.savings_outlined, size: 18),
                          SizedBox(width: 8),
                          Expanded(child: Text('未设本月总预算，点击设置')),
                          Icon(Icons.chevron_right, size: 18),
                        ],
                      )
                    : Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Wrap(
                            spacing: 8,
                            runSpacing: 4,
                            children: <Widget>[
                              Text('月总预算 ¥${centsToDisplay(state.limitCents)}'),
                              // 超支时显示「超支 ¥X」并用错误色；否则显示「剩余 ¥X」。
                              Text(
                                state.isOver
                                    ? '超支 ¥$overrunText'
                                    : '剩余 ¥${centsToDisplay(state.remainingCents)}',
                                style: TextStyle(
                                  color: state.isOver
                                      ? Theme.of(context).colorScheme.error
                                      : null,
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 8),
                          // 进度条：已用占额度的比例，超支时同样用错误色。
                          LinearProgressIndicator(
                            value: state.ratio,
                            color: state.isOver
                                ? Theme.of(context).colorScheme.error
                                : null,
                          ),
                        ],
                      ),
              ),
            ),
            // 本月每日可用额度：剩余预算除以含今天在内的剩余天数，超支时明确说明。
            if (allowance != null) ...<Widget>[
              const SizedBox(height: 8),
              Text(
                allowance.isOver
                    ? '本月预算已用完或超支，建议暂停非必要支出'
                    : '本月每天还能花 ¥${centsToDisplay(allowance.perDayCents)}（剩余 ¥${centsToDisplay(allowance.remainingCents)} ÷ 剩 ${allowance.daysRemaining} 天）',
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: allowance.isOver
                      ? Theme.of(context).colorScheme.error
                      : Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

// 金额块用完整元文本并在必要时缩放，不使用 K/M 缩写损失金额精度。
class _OverviewAmount extends StatelessWidget {
  const _OverviewAmount({
    required this.label,
    required this.cents,
    required this.color,
  });

  final String label;

  /// 金额，单位是分；显示时由 centsToDisplay 转成可读金额。
  final int cents;

  /// 金额文字颜色，用来区分收入/支出/结余。
  final Color color;

  /// 单项金额展示：小标题 + 大号金额，金额过长时等比缩小而不是换行。
  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: <Widget>[
      Text(label, style: Theme.of(context).textTheme.bodySmall),
      const SizedBox(height: 4),
      // FittedBox 保证大金额在窄屏上也放得下，不会撑破卡片或折行。
      FittedBox(
        fit: BoxFit.scaleDown,
        alignment: Alignment.centerLeft,
        child: Text(
          '¥${centsToDisplay(cents)}',
          style: Theme.of(context).textTheme.titleLarge?.copyWith(color: color),
        ),
      ),
    ],
  );
}

// 当前筛选的小计明确排除转账，金额与下方可见收支列表一致。
// 标题行右侧带「常用模板」文字入口：标题栏里只有图标，主页面上仍要有一眼能认出的文字入口。
class _FilterSummary extends StatelessWidget {
  const _FilterSummary({
    required this.summary,
    required this.transfers,
    required this.templates,
    required this.onTemplates,
  });

  final LedgerSummary summary;
  final int transfers;

  /// 常用模板的数量，显示在入口文字里。
  final int templates;

  /// 不可写时为 null，入口禁用。
  final VoidCallback? onTemplates;

  /// 当前筛选结果的小计行：笔数 + 收支合计 + 模板入口。
  ///
  /// 小计刻意**排除转账**：转账是账户之间的资金移动，不是收支，
  /// 把它算进小计会让「筛选结果」与下方可见的收支列表对不上。
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Row(
          children: <Widget>[
            Expanded(
              child: Text(
                '筛选结果 · ${summary.count} 笔收支 · $transfers 笔转账',
                style: Theme.of(context).textTheme.titleSmall,
              ),
            ),
            const SizedBox(width: 8),
            // 压到与单行标题差不多高，小计区不会被按钮撑高。
            TextButton.icon(
              onPressed: onTemplates,
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 8),
              ),
              icon: const Icon(Icons.bookmarks_outlined, size: 18),
              label: Text('常用模板（$templates）'),
            ),
          ],
        ),
        const SizedBox(height: 6),
        Wrap(
          spacing: 12,
          runSpacing: 4,
          children: <Widget>[
            Text(
              '收入 ¥${centsToDisplay(summary.incomeCents)}',
              style: TextStyle(color: Colors.green.shade700),
            ),
            Text(
              '支出 ¥${centsToDisplay(summary.expenseCents)}',
              style: TextStyle(color: Colors.red.shade700),
            ),
            Text('结余 ¥${centsToDisplay(summary.balanceCents)}'),
          ],
        ),
      ],
    ),
  );
}
// #endregion

// #region 按日流水组件
// 收支与转账只在时间线合并，数据本身仍独立，不能用转账补收支总额。
class _TimelineItem {
  const _TimelineItem.entry(EntryRecord value) : entry = value, transfer = null;
  const _TimelineItem.transfer(TransferRecord value)
    : transfer = value,
      entry = null;

  final EntryRecord? entry;
  final TransferRecord? transfer;

  String get date => entry?.date ?? transfer!.date;
  int get id => entry?.id ?? transfer!.id;
  int get createdAt => entry?.createdAt ?? transfer!.createdAt;
  int get amountCents => entry?.amountCents ?? transfer!.amountCents;
  int get kind => entry == null ? 2 : entry!.type;
  String get description =>
      entry?.category ??
      '${transfer!.fromAccountName} → ${transfer!.toAccountName}';
}

// 日期组头与条目行用轻量描述分开，让 SliverList 维持惰性渲染。
class _TimelineRow {
  const _TimelineRow.header(this.date, this.group) : item = null;
  const _TimelineRow.item(this.item) : date = null, group = null;

  final String? date;
  final List<_TimelineItem>? group;
  final _TimelineItem? item;
}

/// 流水列表的日期分组标题：日期 + 当天收入/支出合计 + 转账笔数。
///
/// 汇总是现场从这一组的记录里算的，只统计账目、不把转账算进收支，
/// 保证标题数字与下面列出的内容一致。
class _DayHeader extends StatelessWidget {
  /// 构造：date 是这一天的日期键，items 是当天全部流水（含转账）。
  const _DayHeader({required this.date, required this.items});

  /// 日期键（yyyy-MM-dd），作为分组标题。
  final String date;

  /// 当天的全部记录，用于现场汇总收支并统计转账笔数。
  final List<_TimelineItem> items;

  /// 日期分组标题：日期 + 当天收入/支出合计 + 转账笔数。
  ///
  /// 汇总是现场算的（只统计 entry，转账不计入收支），
  /// 这样即使上层筛选只加载了部分记录，标题也与下面真正列出的内容一致。
  @override
  Widget build(BuildContext context) {
    final LedgerSummary summary = summarizeEntries(
      items
          .where((_TimelineItem item) => item.entry != null)
          .map((_TimelineItem item) => item.entry!),
    );
    final int transfers = items
        .where((_TimelineItem item) => item.transfer != null)
        .length;
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 18, 8, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(date, style: Theme.of(context).textTheme.titleSmall),
          const SizedBox(height: 4),
          Wrap(
            spacing: 10,
            runSpacing: 4,
            children: <Widget>[
              Text('收 ¥${centsToDisplay(summary.incomeCents)}'),
              Text('支 ¥${centsToDisplay(summary.expenseCents)}'),
              if (transfers > 0) Text('$transfers 笔转账（不计收支）'),
            ],
          ),
        ],
      ),
    );
  }
}

/// 流水行的菜单动作：编辑、删除。
///
/// 用枚举而不是字符串，避免改文案时误当业务命令。
enum _ItemAction { edit, delete, refund }

// 自定义行布局给长分类、账户、金额各自可收缩空间，不依赖固定 trailing 宽度。
class _TimelineTile extends StatelessWidget {
  /// 构造：item 是这条流水，enabled 控制操作入口是否可用。
  const _TimelineTile({
    required this.item,
    required this.enabled,
    required this.onEdit,
    required this.onDelete,
    required this.onRefund,
  });

  /// 这一行对应的流水（账目或转账），二者只会有一个非空。
  final _TimelineItem item;

  /// 快照是否可信；为 false 时编辑/删除入口全部禁用。
  final bool enabled;

  /// 点击整行或菜单「编辑」时回调。
  final VoidCallback onEdit;

  /// 菜单「删除」时回调（调用方负责弹确认）。
  final VoidCallback onDelete;
  final VoidCallback onRefund;

  /// 单条流水行：图标 + 分类/转账 + 说明 + 金额，点击编辑、长按删除。
  ///
  /// 颜色语义：转账用主色（资金移动，不是收支），收入绿、支出红。
  /// 长按删除是保留旧习惯，但真正的删除确认在父页面做——
  /// 这一层只负责触发意图，不承担确认与写入。
  @override
  Widget build(BuildContext context) {
    final EntryRecord? entry = item.entry;
    final TransferRecord? transfer = item.transfer;
    // 三种类型三种颜色：转账用主题主色，收入绿，支出红。
    final Color color = transfer != null || entry?.isRefund == true
        ? Theme.of(context).colorScheme.primary
        : entry!.isIncome
        ? Colors.green.shade700
        : Colors.red.shade700;
    final String note = entry?.note ?? transfer!.note;
    return Card(
      margin: const EdgeInsets.symmetric(vertical: 3),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        // 快照不可信时禁用点击与长按，避免基于过期数据打开编辑或删除。
        onTap: enabled ? onEdit : null,
        // 保留旧版长按删除习惯，父页面仍会说明影响并确认后才真正删除。
        onLongPress: enabled ? onDelete : null,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 0, 10),
          child: Row(
            children: <Widget>[
              // 圆形图标同时承担「是哪种类型」的视觉识别。
              CircleAvatar(
                radius: 18,
                backgroundColor: color.withValues(alpha: 0.12),
                foregroundColor: color,
                child: Icon(
                  transfer != null
                      ? Icons.swap_horiz
                      : entry!.isIncome
                      // 收入用左下箭头（钱进来），支出用右上箭头（钱出去）。
                      ? Icons.south_west
                      : Icons.north_east,
                  size: 20,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                flex: 3,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    // 第一行：收支分类名；转账没有分类，写「账户转账」。
                    Text(
                      transfer == null
                          ? '${entry!.isRefund ? '退款 · ' : ''}${entry.category}'
                          : '账户转账',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.titleSmall,
                    ),
                    const SizedBox(height: 3),
                    // 第二行：账目显示账户（未分配则明说），转账显示「从哪到哪」。
                    Text(
                      transfer == null
                          ? (entry!.accountName ?? '未分配账户')
                          : item.description,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                    // 第三行：备注；没有备注就不占这一行。
                    if (note.isNotEmpty) ...<Widget>[
                      const SizedBox(height: 3),
                      Text(
                        note,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ],
                    // 记录过原价且高于实付时显示原价与优惠金额，便于核对满减/券后价；不改统计口径。
                    if (entry != null &&
                        entry.originalCents != null &&
                        entry.discountCents != null) ...<Widget>[
                      const SizedBox(height: 3),
                      Text(
                        '原价 ¥${centsToDisplay(entry.originalCents!)} · 优惠 ¥${centsToDisplay(entry.discountCents!)}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: Theme.of(context).colorScheme.primary,
                        ),
                      ),
                    ],
                    // 流水标签以 #标签 形式展示，便于在列表中识别与搜索筛出。
                    if (entry != null && entry.tags.isNotEmpty) ...<Widget>[
                      const SizedBox(height: 3),
                      Text(
                        '#${entry.tags.join(' #')}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: Theme.of(context).colorScheme.tertiary,
                        ),
                      ),
                    ],
                    // 不计入统计的流水给出明显标记，避免在报表中找不到时误以为丢了数据。
                    if (entry != null && entry.excludeStats) ...<Widget>[
                      const SizedBox(height: 3),
                      Text(
                        '不计入收支/预算统计（账户余额仍计入）',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: Theme.of(context).colorScheme.error,
                        ),
                      ),
                    ],
                    // 截图只展示数量，原图在流水编辑页按需读取，不影响余额和预算。
                    if ((entry?.attachmentCount ??
                            transfer?.attachmentCount ??
                            0) >
                        0)
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(Icons.attach_file, size: 14),
                          Text(
                            '${entry?.attachmentCount ?? transfer!.attachmentCount}张截图',
                            style: Theme.of(context).textTheme.bodySmall,
                          ),
                        ],
                      ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                flex: 2,
                // 金额：账目前面带 +/− 符号，转账不加（它本身不是收支）。
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerRight,
                  child: Text(
                    '${transfer != null
                        ? ''
                        : entry!.isIncome || entry.isRefund
                        ? '+'
                        : '-'}¥${centsToDisplay(item.amountCents.abs())}',
                    style: Theme.of(context).textTheme.titleMedium
                        ?.copyWith(color: color),
                  ),
                ),
              ),
              // 行尾菜单：编辑 / 删除（点击整行也能编辑）。
              PopupMenuButton<_ItemAction>(
                tooltip: '编辑或删除',
                enabled: enabled,
                onSelected: (_ItemAction action) {
                  // 退款管理与编辑/删除分开分派，只有明确删除才走原确认入口。
                  switch (action) {
                    // 普通编辑与退款详情在父页按真实类型路由。
                    case _ItemAction.edit:
                      onEdit();
                    // 删除动作仍由父页确认金额影响后提交。
                    case _ItemAction.delete:
                      onDelete();
                    // 原支出与退款投影都可打开同一原消费的退款管理。
                    case _ItemAction.refund:
                      onRefund();
                  }
                },
                itemBuilder: (_) => <PopupMenuEntry<_ItemAction>>[
                  const PopupMenuItem<_ItemAction>(
                    value: _ItemAction.edit,
                    child: Text('编辑'),
                  ),
                  const PopupMenuItem<_ItemAction>(
                    value: _ItemAction.delete,
                    child: Text('删除'),
                  ),
                  // 仅真实支出或它的退款开放关联退款，不给收入或转账生成退款。
                  if (entry?.type == 0)
                    const PopupMenuItem(
                      value: _ItemAction.refund,
                      child: Text('关联退款 / 查看已退'),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
// #endregion

// #region 月份选择与筛选值
// 日期范围与分类/账户选择都只改变显示条件，不写库、不迁移数据。
enum _DateScope { month, all, range }

/// 筛选面板里的一项：取值、显示文案与可选的补充说明。
///
/// value 的语义由调用方约定（如 0 表示「全部」、-1 表示「未分配账户」），
/// 所以它只是个整数载体，本类不解释它的含义。
class _FilterOption {
  /// 构造：value 是筛选值（0 常作「全部」哨兵），label 是展示文案。
  const _FilterOption({required this.value, required this.label, this.detail});

  /// 该选项对应的筛选值；具体含义由调用方约定（如 -1 表示未分配）。
  final int value;

  /// 列表里显示的主文案。
  final String label;

  /// 可选的补充说明（如「已停用（历史仍可筛选）」）。
  final String? detail;
}

// 月选择单独用有生命周期的表单，避免 StatefulBuilder 控制器无法可靠释放。
class _MonthPickerDialog extends StatefulWidget {
  /// 构造：initialMonth 是打开时的年月（yyyy-MM），用于预填。
  const _MonthPickerDialog({required this.initialMonth});

  /// 初始年月字符串，只在首次构建时读取。
  final String initialMonth;

  /// 创建月份选择状态；年份输入与月份选择都活在下面那个 State 里。
  @override
  State<_MonthPickerDialog> createState() => _MonthPickerDialogState();
}

/// 月份选择弹窗的状态：年份可手输、月份从十二宫格里选。
///
/// 为什么单独写一个有状态的弹窗，而不用 StatefulBuilder：
/// 年份是一个文本控制器，需要有明确的生命周期来释放，
/// 塞进 StatefulBuilder 的闭包里很容易忘记 dispose 造成泄漏。
class _MonthPickerDialogState extends State<_MonthPickerDialog> {
  // 表单校验锚点，用于在确认前校验年份输入。
  final GlobalKey<FormState> _form = GlobalKey<FormState>();
  // 年份输入控制器与当前选中的月份（1~12）。
  late final TextEditingController _year;
  late int _selectedMonth;

  /// 首帧前按初始年月预填年份与月份。
  @override
  void initState() {
    super.initState();
    _year = TextEditingController(text: widget.initialMonth.substring(0, 4));
    _selectedMonth = int.parse(widget.initialMonth.substring(5, 7));
  }

  /// 释放年份控制器；它由本 State 创建，必须自己释放。
  @override
  void dispose() {
    _year.dispose();
    super.dispose();
  }

  /// 校验并返回选中的年月。
  ///
  /// 返回格式固定为 `yyyy-MM`（月份补两位），与仓库侧的月份键保持一致。
  void _select() {
    // 年份非法（非数字、越界）就不返回，让用户改完再确认。
    if (!(_form.currentState?.validate() ?? false)) return;
    final int year = int.parse(_year.text.trim());
    // 补零保证 2026-1 与 2026-01 不会变成两个不同的键。
    Navigator.of(context).pop(
      '${year.toString().padLeft(4, '0')}-${_selectedMonth.toString().padLeft(2, '0')}',
    );
  }

  /// 弹窗布局：年份输入 + 十二个月份按钮 + 取消/确定。
  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('选择月份'),
    content: SingleChildScrollView(
      child: Form(
        key: _form,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            // 年份输入：只接受 1~9999，越界由 validator 就地提示。
            TextFormField(
              controller: _year,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(labelText: '年份（1～9999）'),
              validator: (String? value) {
                final int? year = int.tryParse((value ?? '').trim());
                return year == null || year < 1 || year > 9999
                    ? '请输入 1～9999 的年份'
                    : null;
              },
            ),
            const SizedBox(height: 16),
            // 月份选择：12 个 ChoiceChip 平铺，比下拉少一次点击。
            Wrap(
              spacing: 8,
              runSpacing: 4,
              children: <Widget>[
                for (int month = 1; month <= 12; month++)
                  ChoiceChip(
                    label: Text('$month 月'),
                    // 选中态跟随 _selectedMonth，点一下即更新。
                    selected: _selectedMonth == month,
                    onSelected: (_) => setState(() => _selectedMonth = month),
                  ),
              ],
            ),
          ],
        ),
      ),
    ),
    actions: <Widget>[
      // 取消：直接关闭，不改父页面的月份。
      TextButton(
        onPressed: () => Navigator.of(context).pop(),
        child: const Text('取消'),
      ),
      // 快捷键：直接跳回当前月份，不改变已填的年份输入。
      TextButton(
        onPressed: () => Navigator.of(context).pop(monthKey(DateTime.now())),
        child: const Text('本月'),
      ),
      // 确定：校验后回传 yyyy-MM 格式的月份键。
      FilledButton(onPressed: _select, child: const Text('确定')),
    ],
  );
}
// #endregion
