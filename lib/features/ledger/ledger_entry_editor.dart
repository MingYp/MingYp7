// ─────────────────────────────────────────────────────────────
// 文件：lib/features/ledger/ledger_entry_editor.dart
// 职责：记账、收支模板与转账的全屏表单，负责输入、日期选择及保存反馈。
// 对外入口：showLedgerEntryEditor()、showLedgerTemplateEditor()、showLedgerTransferEditor()。
// 取舍：表单独立成路由，避免键盘挤压旧弹窗；先校验再写库，失败时
//       留在表单保留输入。模板使用无主键草稿，只预填不提交；停用关联要求
//       显式重选，存为模板不提交当前流水。金额始终用整数分，转账走独立仓库。
//       离页按真实输入快照判断修改；输入改回原值可直接离开，提交中保持交互锁。
// ─────────────────────────────────────────────────────────────

import 'dart:convert';
import 'dart:async';

import 'package:flutter/material.dart';

import '../../theme/app_edit_guard.dart';
import 'ledger_domain.dart';
import 'ledger_repository.dart';
import 'ledger_attachment_field.dart';

// #region 对外入口
/// 打开新增或编辑收支表单；保存成功返回所属日期，取消返回 null。
/// 返回日期让调用方提供“查看”入口，不擅自清掉用户正在使用的筛选。
/// draft 仅预填新增且日期为当天；若同时传 entry，以既有流水为准，原 API 保持兼容。
Future<String?> showLedgerEntryEditor({
  required BuildContext context,
  required LedgerSnapshot snapshot,
  EntryRecord? entry,
  int initialType = 0,
  LedgerEntryDraft? draft,
  int? bookId,
  String? dateKey,
}) => Navigator.of(context).push<String>(
  MaterialPageRoute<String>(
    fullscreenDialog: true,
    builder: (_) => _EntryEditorPage(
      snapshot: snapshot,
      entry: entry,
      initialType: initialType,
      // 既有流水编辑不接收草稿覆盖；无主键草稿只预填新增表单。
      draft: entry == null ? draft : null,
      // 新建时默认落在调用方指定的账本；编辑时以原流水的账本为准。
      defaultBookId: bookId,
      // 截图识别带入的日期；为空时表单仍用当天。
      initialDateKey: dateKey,
    ),
  ),
);

/// 打开独立模板编辑模式；成功返回 true，取消为 null，不会生成或修改流水。
Future<bool?> showLedgerTemplateEditor({
  required BuildContext context,
  required LedgerSnapshot snapshot,
  LedgerTemplate? template,
}) => Navigator.of(context).push<bool>(
  MaterialPageRoute<bool>(
    fullscreenDialog: true,
    builder: (_) => _EntryEditorPage(
      snapshot: snapshot,
      entry: null,
      initialType: template?.type ?? 0,
      draft: template?.toDraft(),
      template: template,
      editingTemplate: true,
    ),
  ),
);

/// 打开账户间转账表单；保存成功返回日期，不把转账伪装成收入或支出。
Future<String?> showLedgerTransferEditor({
  required BuildContext context,
  required LedgerSnapshot snapshot,
  TransferRecord? transfer,
}) => Navigator.of(context).push<String>(
  MaterialPageRoute<String>(
    fullscreenDialog: true,
    builder: (_) => _TransferEditorPage(snapshot: snapshot, transfer: transfer),
  ),
);
// #endregion

// #region 收支编辑
// 控制器随路由生命周期释放，避免弹窗关闭后仍持有旧输入或提前释放。
class _EntryEditorPage extends StatefulWidget {
  /// 构造：快照、既有流水与初始类型必填；草稿、模板与默认账本按场景传入。
  const _EntryEditorPage({
    required this.snapshot,
    required this.entry,
    required this.initialType,
    this.draft,
    this.template,
    this.editingTemplate = false,
    this.defaultBookId,
    this.initialDateKey,
  });

  final LedgerSnapshot snapshot;
  final EntryRecord? entry;
  final int initialType;
  // 草稿与模板身份分开，新增流水永远不接收模板 ID。
  final LedgerEntryDraft? draft;
  final LedgerTemplate? template;
  final bool editingTemplate;

  /// 新建流水时的默认账本；为空表示使用默认账本。
  final int? defaultBookId;

  /// 新建流水时的预填日期 yyyy-MM-dd；为空表示使用当天。
  final String? initialDateKey;

  /// 创建流水编辑页状态；表单输入、选中分类账户与保存状态都活在下面那个 State 里。
  @override
  State<_EntryEditorPage> createState() => _EntryEditorPageState();
}

/// 流水编辑页的状态：新增或编辑一条收支记录。
///
/// 三种数据来源要分清（都不覆盖、只取其一）：
/// - `entry`：编辑已有记录，一切以原记录为准；
/// - `draft`：从模板或其它入口带的草稿，只预填不绑定身份；
/// - 都没有：新增，使用当前日期与默认类型。
/// 代码里所有 `??` 链都是这个优先级顺序。
class _EntryEditorPageState extends State<_EntryEditorPage> {
  // 金额、备注与日期由页面持有，保存失败不会重建或丢失输入。
  final GlobalKey<FormState> _formKey = GlobalKey<FormState>();
  late final TextEditingController _amount;
  late final TextEditingController _note;
  // 原价（可选）：仅支出且未编辑模板时显示，用于对比优惠金额。
  late final TextEditingController _originalPrice;
  // 标签（可选）：逗号或空格分隔，保存时拆成标签列表，最多 8 个。
  late final TextEditingController _tags;
  // 是否不计入收支与预算统计；账户余额仍按真实资金变动计入。
  bool _excludeStats = false;
  late final TextEditingController _date;
  late int _type;
  int? _categoryId;
  int? _accountId;
  // 失效账户与用户明确选择未分配不同；前者必须再作一次显式选择。
  bool _accountNeedsSelection = false;
  // 当前流水所属账本；新建时取调用方指定值，编辑时沿用原流水。
  late int _bookId;
  late LedgerSnapshot _snapshot;
  bool _saving = false;
  bool _selectionLoadFailed = false;
  String? _error;
  late final String _initialEdit;
  late final LedgerAttachmentController _images;

  /// 附件元数据和选择状态变化时刷新保存资格，不改用户已填写的金额或日期。
  void _attachmentsChanged() {
    // 选择器可能晚返回，只有宿主仍在才更新表单。
    if (mounted) setState(() {});
  }

  /// 比较全部可提交字段，不把校验错误、候选快照或输入焦点算作内容修改。
  String _editKey() => jsonEncode(<Object?>[
    _amount.text,
    _note.text,
    _originalPrice.text,
    _tags.text,
    _excludeStats,
    _date.text,
    _type,
    _categoryId,
    _accountId,
    _accountNeedsSelection,
    _bookId,
  ]);

  /// 首帧前按「原记录 → 草稿 → 默认值」的优先级填充全部输入。
  ///
  /// 日期这里有个刻意的规则：**模板不存日期**。
  /// 从模板新建时只用当天日期，用户改了才随记录保存。
  @override
  void initState() {
    super.initState();
    final EntryRecord? entry = widget.entry;
    final LedgerEntryDraft? draft = widget.draft;
    _snapshot = widget.snapshot;
    _type = entry?.type ?? draft?.type ?? (widget.initialType == 1 ? 1 : 0);
    final int? amountCents = entry?.amountCents ?? draft?.amountCents;
    _amount = TextEditingController(
      text: amountCents == null ? '' : centsToDisplay(amountCents),
    );
    _note = TextEditingController(text: entry?.note ?? draft?.note ?? '');
    _originalPrice = TextEditingController(
      text: entry?.originalCents == null ? '' : centsToDisplay(entry!.originalCents!),
    );
    _tags = TextEditingController(text: entry?.tags.join('，') ?? '');
    _excludeStats = entry?.excludeStats ?? false;
    // 模板不存日期；每次使用只在表单初始化当天，由用户修改后手动保存。
    // 截图识别带入的日期优先于当天，但仍由用户确认后保存。
    _date = TextEditingController(
      text: entry?.date ?? widget.initialDateKey ?? ledgerDateKey(DateTime.now()),
    );
    // 账本：编辑沿用原流水归属；新建用调用方指定的账本；都没有则默认账本。
    _bookId = entry?.bookId ?? widget.defaultBookId ?? 1;
    _categoryId = entry?.categoryId ?? draft?.categoryId;
    _accountId = entry?.accountId ?? draft?.accountId;
    // 草稿要考虑原分类/账户已失效的情况；新增则保证选到一个合法分类。
    if (draft != null) {
      // 模板关联检查后再建立基线，初始化提示本身不算用户修改。
      _checkDraftSelections();
    } else { // 非草稿场景：确保默认分类合法
      // 默认分类也是初始状态，刚打开就退出无需确认。
      _ensureCategory();
    }
    _initialEdit = _editKey();
    _images = LedgerAttachmentController(entryId: widget.entry?.id);
    _images.addListener(_attachmentsChanged);
    unawaited(_images.load());
  }

  /// 释放三个输入控制器；它们由本 State 创建，必须自己释放。
  /// 释放三个输入控制器；它们由本 State 创建，必须自己释放。
  @override
  void dispose() {
    _images.removeListener(_attachmentsChanged);
    _images.dispose();
    _amount.dispose();
    _note.dispose();
    _originalPrice.dispose();
    _tags.dispose();
    _date.dispose();
    super.dispose();
  }

  // 历史原分类即使停用也允许保持；新选择只提供当前启用分类。
  List<LedgerCategory> get _availableCategories => _snapshot.categories
      .where(
        (LedgerCategory category) =>
            category.type == _type &&
            (!category.isArchived ||
                (widget.entry?.type == _type &&
                    widget.entry?.categoryId == category.id)),
      )
      .toList();

  // 未分配是合法状态；历史原账户停用后仍可在编辑时保持关联。
  List<LedgerAccount> get _availableAccounts => _snapshot.accounts
      .where(
        (LedgerAccount account) =>
            !account.isArchived || account.id == widget.entry?.accountId,
      )
      .toList();

  // 切换收支类型时重新选择合法分类，避免工资被存成支出等跨类型关联。
  void _ensureCategory() {
    final List<LedgerCategory> categories = _availableCategories;
    if (!categories.any((LedgerCategory item) => item.id == _categoryId)) {
      // 模板相关表单不自动套用替代分类；普通新增保留原首分类便捷选择。
      _categoryId =
          widget.draft != null || widget.editingTemplate || categories.isEmpty
          ? null
          : categories.first.id;
    }
  }

  // 模板关联不享受历史原 ID 的停用豁免，不自动回退到首分类或未分配账户。
  void _checkDraftSelections() {
    final List<String> reasons = <String>[];
    if (!_availableCategories.any(
      (LedgerCategory item) => item.id == _categoryId,
    )) {
      _categoryId = null;
      reasons.add('模板分类已停用、失效或不属于此收支类型，请重新选择分类。');
    }
    if (_accountId != null &&
        !_availableAccounts.any(
          (LedgerAccount item) => item.id == _accountId,
        )) {
      _accountId = null;
      _accountNeedsSelection = true;
      reasons.add('模板账户已停用或失效，请重新选择账户或明确选择未分配账户。');
    }
    if (reasons.isNotEmpty) _error = reasons.join('\n');
  }

  // 写入失败后重读档案，只修正失效选择而不清空金额、备注或日期；读取失败先禁写。
  Future<void> _reloadSelections() async {
    try {
      final LedgerSnapshot latest = await LedgerRepository.loadSnapshot();
      if (!mounted) return;
      // 读取成功：替换快照并检查原选中的分类是否仍有效，失效就退回未分类由用户重选。
      setState(() {
        _snapshot = latest;
        _selectionLoadFailed = false;
        if (_categoryId != null &&
            !_availableCategories.any(
              (LedgerCategory item) => item.id == _categoryId,
            )) {
          _categoryId = null;
          _error = '${_error ?? ''}\n分类状态已变化，请重新选择分类。';
        }
        if (_accountId != null &&
            !_availableAccounts.any(
              (LedgerAccount item) => item.id == _accountId,
            )) {
          _accountId = null;
          _accountNeedsSelection = true;
          _error = '${_error ?? ''}\n账户状态已变化，请重新选择账户或明确选择未分配账户。';
        }
      });
    } catch (error) {
      if (!mounted) return;
      // 读取失败：标出「候选不可信」并阻止保存，避免基于过期分类/账户写入。
      setState(() {
        _selectionLoadFailed = true;
        _error = '${_error ?? ''}\n读取最新分类/账户失败：$error。请重试读取后再保存。';
      });
    }
  }

  // 重读与写入共享锁，避免旧状态与后续保存交叉；成功读取也不自动选择替代档案。
  Future<void> _retrySelections() async {
    if (_saving) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    await _reloadSelections();
    if (mounted) setState(() => _saving = false);
  }

  /// 选择记账日期并写回输入框。
  ///
  /// 用户取消（返回 null）就保持原日期不变，不擅自改成今天。
  Future<void> _pickDate() async {
    final DateTime? selected = await _chooseLedgerDate(context, _date.text);
    if (!mounted || selected == null) return;
    setState(() => _date.text = ledgerDateKey(selected));
  }

  // 关联校验共用于保存流水和存模板；null 分类或未确认账户都不能静默补默认值。
  /// 校验分类与账户关联是否可用。
  ///
  /// 三种情况都不允许「悄悄补默认值」：
  /// 选择项加载失败、没有可用分类、以及原账户已失效但用户还没重新选。
  /// 静默补默认会让记录挂到用户没预期的分类或账户上，比直接报错糟得多。
  bool _validateSelections() {
    if (_selectionLoadFailed) return false;
    if (_categoryId == null) {
      setState(() => _error = '请重新选择启用分类；没有可用分类时先到分类管理新增或启用。');
      return false;
    }
    if (_accountNeedsSelection) {
      // 原账户已失效：必须明确重选（含「未分配」），不能沿用旧关联写进账目。
      setState(() => _error = '原账户已停用或失效，请重新选择账户或明确选择未分配账户。');
      return false;
    }
    return true;
  }

  // 存为模板只提交模板，不验证记账日期、不提交正在新增或编辑的流水；空金额允许。
  Future<void> _saveAsTemplate() async {
    // 系统截图选择尚未结束时不启动其他写入，模板仍不接收流水附件。
    if (_saving || _images.busy || !_validateSelections()) return;
    final String amountText = _amount.text.trim();
    final int? cents = amountText.isEmpty
        ? null
        : parseAmountToCents(amountText);
    // 只有模板允许金额留空，任何非空错误都保留用户输入而不猜测修正。
    if (amountText.isNotEmpty && (cents == null || cents <= 0)) {
      // 校验失败不写库，明确解释合法金额口径。
      setState(() => _error = '模板金额可留空；填写时必须是有效正数，最多两位小数且不超出存储范围。');
      return;
    }
    // 提交前锁住按钮并清掉旧错误，防止连点产生重复保存。
    setState(() {
      _saving = true;
      _error = null;
    });
    // 模板独立提交不带截图，也不提交当前收支草稿。
    try {
      await LedgerRepository.saveTemplate(
        type: _type,
        categoryId: _categoryId!,
        accountId: _accountId,
        note: _note.text.trim(),
        amountCents: cents,
      );
      // 模板保存成功也需明确说明当前流水未提交，避免误认已经记账。
      if (mounted) {
        // 只提示「模板已存」：当前账目还没提交，避免用户误以为流水也保存了。
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('已存为模板，当前流水未提交；仍需点击“保存账目”才会保存流水。')),
        );
      }
    } catch (error) {
      // 模板写失败保留金额、备注和截图草稿，不清空表单。
      // 仍在当前页面才发布模板错误，不能向已销毁路由写状态。
      if (mounted) setState(() => _error = '模板保存失败：$error');
      await _reloadSelections();
    } finally {
      // 所有模板写入结果均解锁，附件和当前流水仍由显式保存负责。
      if (mounted) setState(() => _saving = false);
    }
  }

  // 保存锁覆盖整次写入；错误留在当前页，不能先关窗再告知金额无效。
  Future<void> _save() async {
    // 原截图未读成功不能提交空集合；模板没有附件，不受其读取资格影响。
    if (!widget.editingTemplate && !_images.ready) return;
    // 表单或关联未通过校验时不进入事务，保留当前所有输入和附件草稿。
    if (_saving ||
        !_validateSelections() ||
        !(_formKey.currentState?.validate() ?? false)) {
      return;
    }
    // 金额允许留空（只有模板可以），其余情况必须是大于零的有效金额；
    // 校验失败直接返回，不进入写入流程也不弹错误框。
    final int? cents = _amount.text.trim().isEmpty
        ? null
        : parseAmountToCents(_amount.text);
    // 普通流水必须有正金额，不借附件保存绕过原金额规则。
    if (!widget.editingTemplate && (cents == null || cents <= 0)) return;
    int? originalCents;
    // 只有支出、非模板且用户填了原价时才解析并校验原价。
    if (!widget.editingTemplate && _type == 0 && _originalPrice.text.trim().isNotEmpty) {
      final int? parsedOriginal = parseAmountToCents(_originalPrice.text);
      // 原价无效或低于实付金额时保留表单并提示，不保存为负优惠。
      if (parsedOriginal == null || parsedOriginal < cents!) {
        setState(() => _error = '原价需为不小于实付金额的有效金额（最多两位小数）。'); // 原价非法时保留表单并显示原因
        return;
      }
      originalCents = parsedOriginal;
    }
    // 标签按逗号、顿号、分号或空白拆分并去空去重；数量与长度非法时不进入事务。
    final List<String> tags = <String>[];
    // 逐段清理标签输入。
    for (final String raw in _tags.text.split(RegExp(r'[,，、;；\s]+'))) {
      final String tag = raw.trim();
      // 空片段忽略；重复标签只保留一次。
      if (tag.isEmpty || tags.contains(tag)) continue;
      tags.add(tag);
    }
    // 与仓库校验一致：单个标签不超过 20 字、最多 8 个，超出时保留表单并提示。
    if (tags.length > 8 || tags.any((String tag) => tag.length > 20)) {
      setState(() => _error = '标签最多 8 个，单个标签不能超过 20 个字符。'); // 标签越界时提示并中止保存
      return;
    }
    // 账目保存前同样加锁；模板允许金额留空，所以校验条件按模式分别处理。
    setState(() {
      _saving = true;
      _error = null;
    });
    bool saved = false;
    try { // 主记录或附件写入失败时保留表单并提示
      final EntryRecord? entry = widget.entry;
      // 三条分支按「编辑的是模板 / 新建账目 / 编辑账目」分别走不同仓库方法。
      // 模板没有日期语义，所以模板表单不传 dateKey。
      if (widget.editingTemplate) {
        await LedgerRepository.saveTemplate(
          id: widget.template?.id,
          type: _type,
          categoryId: _categoryId!,
          accountId: _accountId,
          note: _note.text.trim(),
          amountCents: cents,
        );
      } else if (entry == null) { // 新建账目：金额与附件在同一事务提交
        // 新流水和全部新附件共用一个事务，失败整体回滚。
        await LedgerRepository.addEntry(
          type: _type,
          amountCents: cents!,
          categoryId: _categoryId!,
          accountId: _accountId,
          note: _note.text.trim(),
          dateKey: _date.text,
          attachments: _images.changes,
          originalCents: originalCents,
          tags: tags,
          excludeStats: _excludeStats,
          bookId: _bookId,
        );
      } else { // 编辑已有账目：按原身份更新并复核附件
        // 编辑只定位既有流水，附件由其原身份集合再次复核。
        await LedgerRepository.updateEntry(
          id: entry.id,
          type: _type,
          amountCents: cents!,
          categoryId: _categoryId!,
          accountId: _accountId,
          note: _note.text.trim(),
          dateKey: _date.text,
          attachments: _images.changes,
          originalCents: originalCents,
          tags: tags,
          excludeStats: _excludeStats,
          bookId: _bookId,
        );
      }
      saved = true;
    } catch (error) {
      // 主记录或附件失败都保留表单，不能关闭后再报告部分成功。
      // 失败留在当前页并提示；同时重读分类/账户，避免用户接着用已失效的关联。
      if (mounted) setState(() => _error = '保存失败：$error');
      await _reloadSelections();
    } finally {
      // 成功、事务失败都解除保存态，失败仍留在当前表单供修正。
      if (mounted) setState(() => _saving = false);
    }
    // 只有真正保存成功且页面还在，才关闭并回传结果：
    // 账目回传日期键（供上一页提示「保存到某日」），模板回传 true。
    if (saved && mounted) {
      // 模板与流水返回类型保持旧协议，截图不改变调用方的日期筛选。
      if (widget.editingTemplate) {
        Navigator.of(context).pop(true);
      } else { // 非模板保存：回传实际保存日期供上一页提示
        // 流水回传实际保存日期，上一页可继续提供查看入口。
        Navigator.of(context).pop(_date.text);
      }
    }
  }

  /// 编辑页布局：金额、分类、账户、日期、备注 + 存模板 + 保存。
  ///
  /// 保存成功后回传日期字符串，让上一页能提示「已保存到某日」并给出跳转；
  /// 编辑模板时只回传 true，因为模板本身没有日期语义。
  @override
  Widget build(BuildContext context) {
    final List<LedgerCategory> categories = _availableCategories;
    final List<LedgerAccount> accounts = _availableAccounts;
    return AppEditGuard(
      hasChanges: () => _editKey() != _initialEdit || _images.dirty,
      busy: _saving || _images.busy,
      changes: <Listenable>[_amount, _note, _originalPrice, _tags, _date, _images],
      message: widget.editingTemplate
          ? '模板修改尚未保存，放弃后原模板保持不变。'
          : '账目修改尚未保存。存为模板不会提交当前账目，放弃后本次账目修改不会保存。',
      child: Scaffold(
        appBar: AppBar(
          title: Text(
            widget.editingTemplate
                ? (widget.template == null ? '新增收支模板' : '编辑收支模板')
                : (widget.entry == null ? '记一笔' : '编辑账目'),
          ),
          actions: <Widget>[
            TextButton(
              // 保存期间禁用按钮并显示小转圈，避免连点重复提交。
              onPressed:
                  _saving ||
                      _selectionLoadFailed ||
                      (!widget.editingTemplate && !_images.ready)
                  ? null
                  : _save,
              child: _saving
                  ? const SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Text('保存'),
            ),
          ],
        ),
        body: SafeArea(
          child: Form(
            key: _formKey,
            autovalidateMode: AutovalidateMode.onUserInteraction,
            child: ListView(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
              children: <Widget>[
                // 错误置于表单开头，模板失效提示不会被备注、底部按钮或键盘遮住。
                if (_error != null) ...<Widget>[
                  _EditorError(message: _error!),
                  const SizedBox(height: 16),
                ],
                // 收支类型切换：切完要重新校验分类是否还匹配，
                // 因为支出分类不能用于收入记录。
                SegmentedButton<int>(
                  segments: const <ButtonSegment<int>>[
                    ButtonSegment<int>(
                      value: 0,
                      label: Text('支出'),
                      icon: Icon(Icons.arrow_upward),
                    ),
                    ButtonSegment<int>(
                      value: 1,
                      label: Text('收入'),
                      icon: Icon(Icons.arrow_downward),
                    ),
                  ],
                  selected: <int>{_type},
                  onSelectionChanged: _saving
                      ? null
                      // 收支类型变化同步校验分类，不修改已选择的截图。
                      : (Set<int> selection) => setState(() {
                          _type = selection.first;
                          _ensureCategory();
                          _error = null;
                        }),
                ),
                const SizedBox(height: 24),
                // 金额输入：模板可留空，账目必须为正；校验规则按模式切换。
                TextFormField(
                  controller: _amount,
                  enabled: !_saving,
                  autofocus: widget.entry == null,
                  keyboardType: const TextInputType.numberWithOptions(
                    decimal: true,
                  ),
                  textInputAction: TextInputAction.next,
                  style: Theme.of(context).textTheme.headlineMedium,
                  decoration: InputDecoration(
                    labelText: widget.editingTemplate ? '模板金额（可选）' : '金额',
                    prefixText: '¥ ',
                    hintText: '0.00',
                    border: OutlineInputBorder(),
                  ),
                  validator: widget.editingTemplate
                      ? _validateOptionalTemplateAmount
                      : _validatePositiveAmount,
                ),
                const SizedBox(height: 20),
                // 原价（可选）：仅支出填写，用于展示满减/券后优惠；留空表示未记录原价。
                if (!widget.editingTemplate && _type == 0) ...<Widget>[
                  TextFormField(
                    controller: _originalPrice,
                    enabled: !_saving,
                    keyboardType: const TextInputType.numberWithOptions(decimal: true),
                    textInputAction: TextInputAction.next,
                    decoration: const InputDecoration(
                      labelText: '原价（可选，用于对比优惠）',
                      prefixText: '¥ ',
                      hintText: '不填则不记录优惠',
                      border: OutlineInputBorder(),
                    ),
                    validator: _validateOptionalOriginalPrice,
                  ),
                  const SizedBox(height: 20),
                ],
                // 日期只在记账时出现：模板没有日期语义。
                if (!widget.editingTemplate)
                  _DateInput(
                    controller: _date,
                    enabled: !_saving,
                    onTap: _pickDate,
                  ),
                const SizedBox(height: 20),
                Text('分类', style: Theme.of(context).textTheme.titleSmall),
                // 未选分类时给出提示，不让用户疑惑为什么保存不了。
                if (_categoryId == null) const Text('请明确选择启用分类；模板失效关联不会自动替换。'),
                const SizedBox(height: 8),
                // 没有任何启用分类时，引导去分类管理新增或恢复。
                if (categories.isEmpty)
                  const Text('没有启用的分类，请返回分类管理新增或启用。')
                else
                  // 分类用 ChoiceChip 平铺：支出分类通常不多，摊开比下拉更快。
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    children: <Widget>[
                      // 只列本类型合法分类，历史原停用关联仍按原规则可保持。
                      for (final LedgerCategory category in categories)
                        ChoiceChip(
                          label: Text(
                            '${category.name}${category.isArchived ? '（已停用）' : ''}',
                          ),
                          selected: category.id == _categoryId,
                          onSelected: _saving
                              ? null
                              // 用户明确换分类只改关联草稿，不提前提交账目。
                              : (_) =>
                                    // 只更新用户明确选择的分类草稿，不提交截图或金额。
                                    setState(() => _categoryId = category.id),
                        ),
                    ],
                  ),
                const SizedBox(height: 20),
                // 账户下拉：0 是「未分配」的界面哨兵，不写库。
                // 原账户失效时强制重新选择，不用默认值冒充原关联。
                DropdownButtonFormField<int>(
                  // 0 是 UI 的未分配选项，不写入数据库；自增账户 ID 从 1 开始。
                  key: ValueKey<String>('$_accountId-$_accountNeedsSelection'),
                  initialValue: _accountNeedsSelection
                      ? null
                      : (_accountId ?? 0),
                  hint: const Text('原账户失效，请重新选择'),
                  isExpanded: true,
                  decoration: const InputDecoration(
                    labelText: '账户（可选）',
                    border: OutlineInputBorder(),
                    helperText: '只有分配账户的流水才计入该账户余额',
                  ),
                  items: <DropdownMenuItem<int>>[
                    const DropdownMenuItem<int>(value: 0, child: Text('未分配账户')),
                    // 账户元数据用于选择，不读取或重写账目截图。
                    for (final LedgerAccount account in accounts)
                      DropdownMenuItem<int>(
                        value: account.id,
                        child: Text(
                          '${account.name}${account.isArchived ? '（已停用）' : ''}',
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                  ],
                  onChanged: _saving
                      ? null
                      // 账户选择整组更新并清失效标记，截图集合保持原样。
                      : (int? value) => setState(() {
                          // 0 只是界面上的「未分配」，存库时一律还原为 null。
                          _accountId = value == 0 ? null : value;
                          // 用户已明确重选，解除「原账户失效」的拦截。
                          if (value != null) _accountNeedsSelection = false;
                        }),
                  validator: (_) =>
                      _accountNeedsSelection ? '原账户失效，请明确重新选择账户或未分配' : null,
                ),
                const SizedBox(height: 20),
                // 备注：可多行，方便写用途；之后可在列表里搜索。
                TextFormField(
                  controller: _note,
                  enabled: !_saving,
                  minLines: 2,
                  maxLines: 5,
                  decoration: const InputDecoration(
                    labelText: '备注（可选）',
                    hintText: '写下用途，之后可以搜索',
                    border: OutlineInputBorder(),
                  ),
                ),
                // 标签只在真实流水中编辑，模板不保存标签；搜索时可输入标签筛选。
                if (!widget.editingTemplate) ...<Widget>[
                  const SizedBox(height: 16),
                  TextFormField(
                    controller: _tags,
                    enabled: !_saving,
                    maxLength: 120,
                    decoration: const InputDecoration(
                      labelText: '标签（可选，逗号或空格分隔）',
                      hintText: '例如：报销，出差；最多 8 个',
                      helperText: '在流水搜索框输入标签文字即可筛出对应流水',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  // 账本选择：仅真实流水显示，模板没有账本语义。
                  if (!widget.editingTemplate)
                    DropdownButtonFormField<int>(
                      initialValue: _bookId,
                      decoration: const InputDecoration(
                        labelText: '所属账本',
                        helperText: '同一张表里的不同分组，例如生活、工作、旅行',
                        border: OutlineInputBorder(),
                      ),
                      // 只列出未停用的账本；停用账本的历史流水仍可编辑保持原归属。
                      items: <DropdownMenuItem<int>>[
                        for (final LedgerBook book in _snapshot.books) // 逐个账本生成下拉项
                          if (!book.isArchived || book.id == _bookId) // 停用账本仅在保持原归属时显示
                            DropdownMenuItem<int>(
                              value: book.id,
                              child: Text(book.name),
                            ),
                      ],
                      onChanged: _saving
                          ? null
                          : (int? value) {
                              // 只改本次草稿，保存后才真正迁移到该账本。
                              if (value != null) setState(() => _bookId = value);
                            },
                    ),
                  // 不计入统计开关：仅真实流水显示，模板没有统计语义。
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('不计入收支和预算统计'),
                    subtitle: const Text('例如借给朋友的钱、报销；流水仍保留，账户余额仍按真实资金计入'),
                    value: _excludeStats,
                    onChanged: _saving
                        ? null
                        : (bool value) => setState(() => _excludeStats = value), // 只改本次草稿，保存后生效
                  ),
                ],
                const SizedBox(height: 16),
                // 附件属于具体流水，不作为模板预填共享，放弃表单不提交图片修改。
                if (!widget.editingTemplate)
                  LedgerAttachmentField(controller: _images, enabled: !_saving),
                // 口径提示：模板不生成流水 / 记账日期决定统计归属月份。
                ExpansionTile(
                  tilePadding: EdgeInsets.zero,
                  title: const Text('保存与统计说明'),
                  children: <Widget>[
                    _EditorNotice(
                      text: widget.editingTemplate
                          ? '模板仅保存收支类型、分类、可选账户、备注和可空金额，不保存日期、不生成流水。使用时日期为当天，仍需手动保存账目。'
                          : '统计按记账日期归属月份。存为模板不会提交当前流水；只有保存账目才会影响收支和账户余额。',
                    ),
                  ],
                ),
                // 读取可选分类/账户失败时给出重试入口，而不是让表单卡住。
                if (_selectionLoadFailed)
                  TextButton.icon(
                    onPressed: _saving ? null : _retrySelections,
                    icon: const Icon(Icons.refresh),
                    label: const Text('重试读取分类和账户'),
                  ),
                const SizedBox(height: 24),
                // 主保存按钮：保存中显示「正在保存…」并禁用。
                FilledButton.icon(
                  onPressed:
                      _saving ||
                          _selectionLoadFailed ||
                          (!widget.editingTemplate && !_images.ready)
                      ? null
                      : _save,
                  icon: const Icon(Icons.check),
                  label: Text(
                    _saving
                        ? '正在保存…'
                        : (widget.editingTemplate ? '保存模板' : '保存账目'),
                  ),
                ),
                // 「存为模板」只对账目表单显示：模板表单自己就是模板，不需要再存一次。
                if (!widget.editingTemplate) ...<Widget>[
                  const SizedBox(height: 12),
                  ExpansionTile(
                    tilePadding: EdgeInsets.zero,
                    title: const Text('模板选项'),
                    subtitle: const Text('单独保存模板，不提交当前账目'),
                    children: <Widget>[
                      OutlinedButton.icon(
                        onPressed: _saving || _selectionLoadFailed
                            ? null
                            : _saveAsTemplate,
                        icon: const Icon(Icons.bookmark_add_outlined),
                        label: const Text('存为模板（不提交当前流水）'),
                      ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}
// #endregion

// #region 转账编辑
// 转账独立保存，编辑或删除时无需人为补一对收入/支出来抵消旧记录。
class _TransferEditorPage extends StatefulWidget {
  /// 构造：snapshot 提供可选账户，transfer 为空表示新增。
  const _TransferEditorPage({required this.snapshot, required this.transfer});

  /// 账户与余额快照，用于账户下拉与校验。
  final LedgerSnapshot snapshot;

  /// 要编辑的转账；null 表示新增。
  final TransferRecord? transfer;

  /// 创建转账编辑页状态；表单与账户选择都活在下面那个 State 里。
  @override
  State<_TransferEditorPage> createState() => _TransferEditorPageState();
}

/// 转账编辑页的状态：从哪个账户转到哪个账户。
///
/// 转账单独建表、单独保存，而不是伪装成「一收一支」两条记录：
/// 这样编辑或删除时不需要人为补一对记录去抵消，账目也不会被污染。
class _TransferEditorPageState extends State<_TransferEditorPage> {
  // 表单锚点与三个输入控制器。
  final GlobalKey<FormState> _formKey = GlobalKey<FormState>();
  late final TextEditingController _amount;
  late final TextEditingController _note;
  late final TextEditingController _date;
  // 转出与转入账户；两者必须不同。
  int? _fromId;
  int? _toId;
  // 保存中标志与错误提示。
  bool _saving = false;
  String? _error;
  late final String _initialEdit;
  late final LedgerAttachmentController _images;

  /// 附件异步读取影响保存资格，重新构建不能清掉转账账户或金额输入。
  void _attachmentsChanged() {
    // 宿主已卸载时不处理迟到的系统选择器结果。
    if (mounted) setState(() {});
  }

  /// 两侧账户、金额、日期和备注一起比较，避免只改下拉框时漏掉离页提醒。
  String _editKey() => jsonEncode(<Object?>[
    _amount.text,
    _note.text,
    _date.text,
    _fromId,
    _toId,
  ]);

  /// 首帧前按原转账记录预填；新增则默认日期为今天。
  @override
  void initState() {
    super.initState();
    final TransferRecord? transfer = widget.transfer;
    _amount = TextEditingController(
      text: transfer == null ? '' : centsToDisplay(transfer.amountCents),
    );
    _note = TextEditingController(text: transfer?.note ?? '');
    _date = TextEditingController(
      text: transfer?.date ?? ledgerDateKey(DateTime.now()),
    );
    _fromId = transfer?.fromAccountId;
    _toId = transfer?.toAccountId;
    // 新增时给转出/转入选两个不同的默认账户，省去用户两次选择。
    if (transfer == null) {
      final List<LedgerAccount> accounts = widget.snapshot.accounts
          .where((LedgerAccount account) => !account.isArchived)
          .toList();
      // 新建时的默认选项属于初始快照，用户尚未修改时可直接返回。
      if (accounts.isNotEmpty) _fromId = accounts.first.id;
      // 至少两个账户才能给转入默认值，避免同账户转账。
      if (accounts.length > 1) _toId = accounts[1].id;
    }
    _initialEdit = _editKey();
    _images = LedgerAttachmentController(transferId: widget.transfer?.id);
    _images.addListener(_attachmentsChanged);
    unawaited(_images.load());
  }

  /// 释放三个输入控制器；它们由本 State 创建，必须自己释放。
  @override
  void dispose() {
    _images.removeListener(_attachmentsChanged);
    _images.dispose();
    _amount.dispose();
    _note.dispose();
    _date.dispose();
    super.dispose();
  }

  // 已停用账户只能保持在历史原方向；不能借编辑把它作为新的转入/转出对象。
  /// 取可用账户列表；`source` 区分转出侧与转入侧。
  ///
  /// 已停用账户只在自己原本那一侧保留（保持历史关联），
  /// 不能借此把停用账户当作新的转入或转出目标。
  List<LedgerAccount> _accountsFor({required bool source}) => widget
      .snapshot
      .accounts
      .where(
        (LedgerAccount account) =>
            !account.isArchived ||
            account.id ==
                (source
                    ? widget.transfer?.fromAccountId
                    : widget.transfer?.toAccountId),
      )
      .toList();

  /// 选择转账日期并写回输入框；取消则保持原日期。
  Future<void> _pickDate() async {
    final DateTime? selected = await _chooseLedgerDate(context, _date.text);
    if (!mounted || selected == null) return;
    setState(() => _date.text = ledgerDateKey(selected));
  }

  /// 保存转账：校验 → 写库 → 成功回传日期。
  ///
  /// 金额必须为正，且转出/转入账户都必须已选。
  /// 失败时保留表单并显示原因，用户改完可以直接重试。
  Future<void> _save() async {
    // 表单校验不通过或正在保存时不继续。
    if (_saving ||
        !_images.ready ||
        !(_formKey.currentState?.validate() ?? false))
      return;
    final int? cents = parseAmountToCents(_amount.text);
    // 金额非法或账户缺失时不提交（表单通常已拦下，这是二次保险）。
    if (cents == null || cents <= 0 || _fromId == null || _toId == null) return;
    // 从转账事务开始锁住全部字段和附件操作，避免金额与截图来自不同草稿。
    setState(() {
      _saving = true;
      _error = null;
    });
    bool saved = false;
    // 转账主记录和图片块在同一事务提交，任一步失败都不改变账户余额构成。
    try {
      await LedgerRepository.saveTransfer(
        id: widget.transfer?.id,
        fromAccountId: _fromId!,
        toAccountId: _toId!,
        amountCents: cents,
        note: _note.text.trim(),
        dateKey: _date.text,
        attachments: _images.changes,
      );
      saved = true;
    } catch (error) {
      // 转账或附件失败保留全部输入，不提交半份修改。
      // 保存失败不关闭页面，让用户就地修改。
      if (mounted) setState(() => _error = '保存失败：$error');
    } finally {
      // 写入结束恢复表单按钮，只有成功才在后续关闭路由。
      if (mounted) setState(() => _saving = false);
    }
    // 真实事务成功才回传日期，失败留原页纠错。
    if (saved && mounted) Navigator.of(context).pop(_date.text);
  }

  /// 转账页布局：转出账户、转入账户、金额、日期、备注 + 保存。
  ///
  /// 未保存离页确认与提交期间返回锁共用保护层，避免把放弃误认为已提交。
  @override
  Widget build(BuildContext context) => AppEditGuard(
    hasChanges: () => _editKey() != _initialEdit || _images.dirty,
    busy: _saving || _images.busy,
    changes: <Listenable>[_amount, _note, _date, _images],
    message: '转账修改尚未保存。放弃后本次修改不会改变账户余额或已有转账。',
    child: Scaffold(
      appBar: AppBar(
        title: Text(widget.transfer == null ? '账户转账' : '编辑转账'),
        actions: <Widget>[
          // 顶栏保存与底部大按钮是同一个动作，两处都随保存状态禁用。
          TextButton(
            onPressed: _saving || !_images.ready ? null : _save,
            child: Text(_saving ? '保存中…' : '保存'),
          ),
        ],
      ),
      body: SafeArea(
        child: Form(
          key: _formKey,
          autovalidateMode: AutovalidateMode.onUserInteraction,
          child: ListView(
            padding: const EdgeInsets.fromLTRB(20, 12, 20, 32),
            children: <Widget>[
              // 口径提示放在最前：转账不计收支/预算，余额允许为负。
              const _EditorNotice(
                text: '转账只改变两边账户余额，不计收支、结余和预算。允许负余额；手续费请另记支出。',
              ),
              const SizedBox(height: 20),
              // 转出、转入两个账户：各自一个下拉，选项由 _accountsFor 决定。
              _accountField(source: true),
              const SizedBox(height: 16),
              _accountField(source: false),
              const SizedBox(height: 20),
              // 金额：必须为正数；校验失败由 validator 就地提示。
              TextFormField(
                controller: _amount,
                enabled: !_saving,
                autofocus: widget.transfer == null,
                keyboardType: const TextInputType.numberWithOptions(
                  decimal: true,
                ),
                textInputAction: TextInputAction.next,
                decoration: const InputDecoration(
                  labelText: '转账金额（元）',
                  prefixText: '¥ ',
                  hintText: '0.00',
                  border: OutlineInputBorder(),
                ),
                validator: _validatePositiveAmount,
              ),
              const SizedBox(height: 20),
              // 日期：决定这笔转账归到哪一天。
              _DateInput(
                controller: _date,
                enabled: !_saving,
                onTap: _pickDate,
              ),
              const SizedBox(height: 20),
              // 备注：可多行，可选。
              TextFormField(
                controller: _note,
                enabled: !_saving,
                minLines: 2,
                maxLines: 5,
                decoration: const InputDecoration(
                  labelText: '备注（可选）',
                  border: OutlineInputBorder(),
                ),
              ),
              // 转账截图与转账主记录同事务保存，取消不改变原截图或余额。
              LedgerAttachmentField(controller: _images, enabled: !_saving),
              // 保存失败时把原因显示在按钮上方，保留用户已填的全部内容。
              if (_error != null) ...<Widget>[
                const SizedBox(height: 16),
                _EditorError(message: _error!),
              ],
              const SizedBox(height: 24),
              // 主保存按钮：保存中禁用并改文案。
              FilledButton.icon(
                onPressed: _saving || !_images.ready ? null : _save,
                icon: const Icon(Icons.swap_horiz),
                label: Text(_saving ? '正在保存…' : '保存转账'),
              ),
            ],
          ),
        ),
      ),
    ),
  );

  // 两个方向各自验证，并明确禁止同账户自转，避免无意义记录。
  Widget _accountField({required bool source}) {
    final int? selected = source ? _fromId : _toId;
    return DropdownButtonFormField<int>(
      key: ValueKey<String>('${source ? 'from' : 'to'}-$selected'),
      initialValue: selected,
      isExpanded: true,
      decoration: InputDecoration(
        labelText: source ? '转出账户' : '转入账户',
        border: const OutlineInputBorder(),
      ),
      items: <DropdownMenuItem<int>>[
        for (final LedgerAccount account in _accountsFor(source: source))
          DropdownMenuItem<int>(
            value: account.id,
            child: Text(
              '${account.name}${account.isArchived ? '（已停用）' : ''}',
              overflow: TextOverflow.ellipsis,
            ),
          ),
      ],
      onChanged: _saving
          ? null
          : (int? value) => setState(() {
              if (source) {
                _fromId = value;
              } else {
                _toId = value;
              }
            }),
      validator: (int? value) {
        if (value == null) return '请选择账户；至少需要两个启用账户才能新增转账';
        if (_fromId == _toId) return '转出与转入账户不能相同';
        return null;
      },
    );
  }
}
// #endregion

// #region 共用表单组件
// 金额不做静默截断或浮点修正，非法输入应由用户改正而非猜测其意图。
String? _validatePositiveAmount(String? value) {
  final int? cents = parseAmountToCents(value ?? '');
  return cents == null || cents <= 0 ? '请输入大于 0 的金额，最多两位小数且不能超出存储范围' : null;
}

// 模板允许空金额，但任何非空输入仍按原精确正金额规则校验，不静默丢弃非法值。
String? _validateOptionalTemplateAmount(String? value) =>
    (value ?? '').trim().isEmpty ? null : _validatePositiveAmount(value);

// 原价可留空；非空时必须是大于 0 的有效金额，与实付的大小关系在保存时一并校验。
String? _validateOptionalOriginalPrice(String? value) =>
    (value ?? '').trim().isEmpty ? null : _validatePositiveAmount(value);

// 日期范围覆盖四位年份；异常旧键只影响选择器起点，不静默修改原记录。
Future<DateTime?> _chooseLedgerDate(BuildContext context, String key) {
  final DateTime? parsed = DateTime.tryParse(key);
  final DateTime initial =
      parsed != null &&
          parsed.year >= 1 &&
          parsed.year <= 9999 &&
          ledgerDateKey(parsed) == key
      ? parsed
      : DateTime.now();
  return showDatePicker(
    context: context,
    initialDate: initial,
    firstDate: DateTime(1),
    lastDate: DateTime(9999, 12, 31),
    helpText: '选择记账日期',
    cancelText: '取消',
    confirmText: '确定',
  );
}

// 日期只通过选择器变更，仍校验旧数据以免把异常日期静默规范化。
class _DateInput extends StatelessWidget {
  /// 构造：controller 持有日期文本，onTap 打开选择器。
  const _DateInput({
    required this.controller,
    required this.enabled,
    required this.onTap,
  });

  /// 日期文本控制器；值只由选择器写入，用户无法直接打字。
  final TextEditingController controller;

  /// 是否可用（保存进行中会置为 false）。
  final bool enabled;

  /// 点击时打开日期选择器。
  final VoidCallback onTap;

  /// 只读日期输入框：点击弹选择器，输入框本身不可编辑。
  ///
  /// 即使只读也保留 validator：旧数据里可能有异常日期，
  /// 校验能拦住它，而不是悄悄规范化成一个用户没选过的日期。
  @override
  Widget build(BuildContext context) => TextFormField(
    controller: controller,
    enabled: enabled,
    readOnly: true,
    onTap: onTap,
    decoration: const InputDecoration(
      labelText: '记账日期',
      suffixIcon: Icon(Icons.calendar_month),
      border: OutlineInputBorder(),
    ),
    validator: (String? value) {
      final DateTime? parsed = DateTime.tryParse(value ?? '');
      // 四项都要满足：可解析、年份在 1~9999、严格 yyyy-MM-dd 形状、且回写一致。
      return parsed == null ||
              parsed.year < 1 ||
              parsed.year > 9999 ||
              !RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(value ?? '') ||
              ledgerDateKey(parsed) != value
          ? '日期异常，请重新选择日期'
          : null;
    },
  );
}

// 把账户/转账口径就地说明，避免用户把账面结余误认为真实资产余额。
class _EditorNotice extends StatelessWidget {
  /// 构造：text 是要解释的口径说明。
  const _EditorNotice({required this.text});

  /// 说明文字，例如「账面结余不等于真实资产」。
  final String text;

  /// 说明块布局：浅色圆角底 + 小号文字，视觉上弱于表单主体。
  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.all(12),
    decoration: BoxDecoration(
      color: Theme.of(context).colorScheme.surfaceContainerHighest,
      borderRadius: BorderRadius.circular(12),
    ),
    child: Text(text, style: Theme.of(context).textTheme.bodySmall),
  );
}

// 错误放在表单内部而非只用短暂消息，便于用户核对并继续修改。
class _EditorError extends StatelessWidget {
  /// 构造：message 是已经转成中文的错误原因。
  const _EditorError({required this.message});

  /// 错误文本内容。
  final String message;

  /// 错误提示：只显示一行红色文字，不弹窗不打断输入。
  ///
  /// 放在表单内部而不是用 SnackBar：用户改输入时需要一直看到上次为什么失败。
  @override
  Widget build(BuildContext context) => Text(
    message,
    style: TextStyle(color: Theme.of(context).colorScheme.error),
  );
}
// #endregion
