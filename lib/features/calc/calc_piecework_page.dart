// ─────────────────────────────────────────────────────────────
// 文件：lib/features/calc/calc_piecework_page.dart
// 职责：计件工资工具页：按产品或工序录入数量与单价，统计当天与当月合计。
// 对外入口：CalcPieceworkPage。
// 取舍：数量按千分之一、单价按分保存到 calc.db，合计用整数分四舍五入；
//       列表只展示所选日期所在月份的记录，跨月数据仍保留在库里供切月查看。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import 'calc_extras_repository.dart';
import 'calc_fields.dart';
import 'calc_input_domain.dart';
import 'calc_money.dart';
import 'calc_piecework_domain.dart';
import 'calc_tool_scaffold.dart';

// #region 页面
/// 计件工资工具页。
class CalcPieceworkPage extends StatefulWidget {
  /// 构造：页面无外部参数，所选日期、录入表单与记录列表由本页状态持有。
  const CalcPieceworkPage({super.key});

  /// 创建计件工资状态，默认统计今天，再异步读取本机记录。
  @override
  State<CalcPieceworkPage> createState() => _CalcPieceworkPageState();
}

/// 计件工资页的状态：所选日期、新增表单、全部记录与加载/保存标记。
class _CalcPieceworkPageState extends State<CalcPieceworkPage> {
  DateTime _selectedDate = _today();
  final TextEditingController _item = TextEditingController();
  final TextEditingController _quantity = TextEditingController(text: '1');
  final TextEditingController _unitPrice = TextEditingController();
  List<PieceworkEntry> _entries = <PieceworkEntry>[];
  bool _loading = true;
  bool _busy = false;

  /// 取本地日期的年月日零点；只在初始化默认日期时读取系统时钟。
  static DateTime _today() {
    final DateTime now = DateTime.now();
    return DateTime(now.year, now.month, now.day);
  }

  /// 释放三个录入控制器；它们由本 State 创建，离开页面时必须自己释放。
  @override
  void dispose() {
    _item.dispose();
    _quantity.dispose();
    _unitPrice.dispose();
    super.dispose();
  }

  /// 页面创建后读取本机全部计件记录；失败时结束加载并提示。
  @override
  void initState() {
    super.initState();
    _loadEntries();
  }

  /// 从数据库重新读取全部计件记录并刷新界面。
  Future<void> _loadEntries() async {
    // 读库异常时仍让页面可用，只提示读取失败，不抛出未捕获异常。
    try {
      final List<PieceworkEntry> entries =
          await CalcExtrasRepository.listPieceworkEntries();
      // 读取期间页面可能已关闭，此时不再更新 State。
      if (!mounted) return;
      // 读取成功后写入记录并结束加载提示。
      setState(() {
        _entries = entries;
        _loading = false;
      });
    } catch (_) {
      // 数据库暂不可用时不阻止用户看页面，提示后可稍后重新进入重试。
      if (!mounted) return;
      // 结束加载提示，避免进度条一直转；用户可稍后重新进入重试。
      setState(() => _loading = false);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('计件记录读取失败，请稍后重试')),
      );
    }
  }

  /// 打开日期选择器，确认后切换统计与录入的日期。
  Future<void> _selectDate() async {
    final DateTime? picked = await showDatePicker(
      context: context,
      initialDate: _selectedDate,
      firstDate: DateTime(2000),
      lastDate: DateTime(2100),
    );
    // 用户取消选择时保留原日期，不把取消当成选了今天。
    if (picked == null) return;
    // 只保留年月日，避免时分秒影响日期键与月份前缀匹配。
    setState(() => _selectedDate = DateTime(picked.year, picked.month, picked.day));
  }

  /// 把数量（千分之一单位整数）写成可读文本，去掉无意义的小数尾零。
  String _quantityText(int quantityMilli) {
    final int whole = quantityMilli ~/ 1000;
    final int fraction = quantityMilli % 1000;
    // 整数量直接显示整数，避免「5.000」这种尾零干扰阅读。
    if (fraction == 0) return whole.toString();
    String tail = fraction.toString().padLeft(3, '0');
    // 去掉小数部分末尾的零，同时保留有意义的小数位。
    while (tail.endsWith('0')) {
      tail = tail.substring(0, tail.length - 1);
    }
    return '$whole.$tail';
  }

  /// 校验表单并新增一条计件记录；成功后清空名称与数量，保留单价便于连续录入。
  Future<void> _addEntry() async {
    final String item = _item.text.trim();
    final CalcNumberInput quantity = parseCalcNumber(
      _quantity.text,
      min: 0.001,
      max: 1000000,
    );
    final CalcNumberInput unitPrice = parseCalcNumber(
      _unitPrice.text,
      min: 0,
      max: 100000000,
    );
    // 名称、数量、单价任一缺失或非法时指出原因，不写入不完整的记录。
    if (item.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('请填写产品或工序名称')),
      );
      return;
    }
    // 数量或单价无效时提示具体原因，不写入残缺记录。
    if (quantity.error != null || unitPrice.error != null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('请修正数量和单价：${quantity.error ?? unitPrice.error}')),
      );
      return;
    }
    final PieceworkEntry entry = PieceworkEntry(
      date: pieceworkDateKey(_selectedDate),
      item: item,
      quantityMilli: (quantity.value! * 1000).round(),
      unitPriceFen: (unitPrice.value! * 100).round(),
    );
    // 标记正在保存，禁用添加与删除按钮防止重复写入。
    setState(() => _busy = true);
    // 新增失败时保留表单内容，恢复按钮并提示重试。
    try {
      await CalcExtrasRepository.addPieceworkEntry(entry);
      final List<PieceworkEntry> entries =
          await CalcExtrasRepository.listPieceworkEntries();
      // 保存期间页面可能已关闭，此时不再更新 State 或使用 context。
      if (!mounted) return;
      // 保存成功：刷新列表、恢复按钮，并清空名称与数量便于连续录入。
      setState(() {
        _entries = entries;
        _busy = false;
        _item.text = '';
        _quantity.text = '1';
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已记录「$item」：¥ ${formatFen(entry.totalFen)}')),
      );
    } catch (_) {
      // 写入失败时保留全部输入，恢复按钮并提示用户稍后重试。
      if (!mounted) return;
      // 恢复添加与删除按钮可用状态，用户可修正后重试。
      setState(() => _busy = false);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('计件记录保存失败，请稍后重试')),
      );
    }
  }

  /// 删除一条计件记录；必须先经过确认对话框，避免误删。
  Future<void> _deleteEntry(PieceworkEntry entry) async {
    final int? id = entry.id;
    // 没有主键的记录不在数据库里，无需也不能删除。
    if (id == null) return;
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: const Text('删除这条计件记录？'),
        content: Text('${entry.date} · ${entry.item} · ¥ ${formatFen(entry.totalFen)}'),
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
    // 用户取消或点返回时不做任何修改。
    if (confirmed != true) return;
    // 确认后先禁用操作按钮，避免重复点击导致多次删除。
    setState(() => _busy = true);
    // 删除失败时保持原列表，恢复按钮并提示用户重试。
    try {
      await CalcExtrasRepository.deletePieceworkEntry(id);
      final List<PieceworkEntry> entries =
          await CalcExtrasRepository.listPieceworkEntries();
      // 删除期间页面可能已关闭，此时不再更新 State。
      if (!mounted) return;
      // 删除成功后用最新列表刷新，并恢复按钮可用状态。
      setState(() {
        _entries = entries;
        _busy = false;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('已删除该计件记录')),
      );
    } catch (_) {
      // 删除失败时保持列表不变，恢复按钮并提示用户稍后重试。
      if (!mounted) return;
      // 恢复添加与删除按钮可用状态，用户可稍后重试。
      setState(() => _busy = false);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('删除失败，请稍后重试')),
      );
    }
  }

  /// 页面布局：日期与合计、新增表单、所选月份记录列表。
  @override
  Widget build(BuildContext context) {
    final String dayKey = pieceworkDateKey(_selectedDate);
    final int dayTotalFen = pieceworkDayTotalFen(_entries, dayKey);
    final int monthTotalFen = pieceworkMonthTotalFen(
      _entries,
      year: _selectedDate.year,
      month: _selectedDate.month,
    );
    final String monthPrefix =
        '${_selectedDate.year.toString().padLeft(4, '0')}-${_selectedDate.month.toString().padLeft(2, '0')}-';
    final List<PieceworkEntry> monthEntries = <PieceworkEntry>[
      // 只取所选日期所在月份的记录用于列表展示。
      for (final PieceworkEntry entry in _entries)
        // 日期前缀匹配即属于本月，保留这条记录。
        if (entry.date.startsWith(monthPrefix)) entry,
    ];
    final CalcNumberInput quantity = parseCalcNumber(
      _quantity.text,
      min: 0.001,
      max: 1000000,
    );
    final CalcNumberInput unitPrice = parseCalcNumber(
      _unitPrice.text,
      min: 0,
      max: 100000000,
    );
    return CalcToolScaffold(
      title: '计件工资',
      children: <Widget>[
        // 读取本机记录期间显示细进度条，不阻塞页面框架展示。
        if (_loading) const LinearProgressIndicator(),
        CalcSectionCard(
          title: '日期与合计',
          children: <Widget>[
            OutlinedButton.icon(
              onPressed: _selectDate,
              icon: const Icon(Icons.calendar_today_outlined, size: 18),
              label: Text('记录日期：$dayKey（点击切换）'),
              style: OutlinedButton.styleFrom(alignment: Alignment.centerLeft),
            ),
            const Divider(height: 28),
            CalcInfoRow(
              label: '当天合计（$dayKey）',
              value: '¥ ${formatFen(dayTotalFen)}',
              emphasize: true,
            ),
            CalcInfoRow(
              label: '本月合计（${_selectedDate.year}年${_selectedDate.month}月）',
              value: '¥ ${formatFen(monthTotalFen)}',
              emphasize: true,
            ),
          ],
        ),
        CalcSectionCard(
          title: '添加计件记录',
          children: <Widget>[
            TextField(
              controller: _item,
              onChanged: (_) => setState(() {}), // 输入变化后立即刷新结果
              decoration: const InputDecoration(
                labelText: '产品或工序',
                hintText: '例如：上衣锁边 / 包装',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            CalcNumberField(
              controller: _quantity,
              label: '数量',
              errorText: quantity.error,
              helper: '支持最多三位小数',
              onChanged: (_) => setState(() {}), // 输入变化后立即刷新结果
            ),
            const SizedBox(height: 12),
            CalcNumberField(
              controller: _unitPrice,
              label: '单价',
              suffix: '元',
              errorText: unitPrice.error,
              helper: '每件或每道工序的单价',
              onChanged: (_) => setState(() {}), // 输入变化后立即刷新结果
            ),
            const SizedBox(height: 12),
            FilledButton.icon(
              // 保存中禁用按钮，防止同一批记录被重复提交。
              onPressed: _busy ? null : _addEntry,
              icon: const Icon(Icons.add),
              label: const Text('添加到所选日期'),
            ),
          ],
        ),
        CalcSectionCard(
          title: '${_selectedDate.year}年${_selectedDate.month}月记录',
          children: <Widget>[
            // 空月份给出明确提示，不显示空白卡片让人误以为加载失败。
            if (monthEntries.isEmpty)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 8),
                child: Text('这个月还没有计件记录。'),
              )
            else
              // 逐条展示月份内的记录：名称、日期与算式、合计，以及删除按钮。
              for (final PieceworkEntry entry in monthEntries)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(entry.item),
                  subtitle: Text(
                    '${entry.date} · ${_quantityText(entry.quantityMilli)} × ¥ ${formatFen(entry.unitPriceFen)} = ¥ ${formatFen(entry.totalFen)}',
                  ),
                  trailing: IconButton(
                    tooltip: '删除这条记录',
                    // 保存/删除进行中禁用按钮，避免并发修改同一份列表。
                    onPressed: _busy ? null : () => _deleteEntry(entry),
                    icon: const Icon(Icons.delete_outline),
                  ),
                ),
          ],
        ),
        const CalcHint(
          '合计口径：每条记录 = 数量 × 单价，四舍五入到分；当天合计只算所选日期，'
          '本月合计按所选日期所在月份统计。记录保存在本机 calc.db，'
          '随完整备份一起备份；数量最多三位小数，单价最多两位小数。',
        ),
      ],
    );
  }
}
// #endregion
