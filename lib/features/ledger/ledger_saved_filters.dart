// 职责：记账常用筛选持久化、命名收藏与明确应用/删除；入口LedgerSavedFiltersPage。
// 取舍：仅写独立查询定义，应用后原流水页重新查询，预算与账户余额不被筛选改写。
import 'dart:convert';

import 'package:flutter/material.dart';

import 'ledger_database.dart';
import 'ledger_saved_filter_domain.dart';

/// 所有保存操作仅针对独立表，不修改流水/预算/账户档案。
abstract final class LedgerSavedFilters {
  /// 完整读取常用条件，坏JSON明确报错供用户处理，不自动扩大查询。
  static Future<List<LedgerSavedFilter>> list() async {
    final db = await LedgerDatabase.instance();
    final rows = await db.query(
      'ledger_saved_filters',
      orderBy: 'created_at DESC, id DESC',
    );
    return rows
        .map(
          (row) => LedgerSavedFilter.fromJson(
            row['id'] as int,
            row['name'] as String,
            jsonDecode(row['filter_json'] as String) as Map<String, dynamic>,
          ),
        )
        .toList();
  }

  /// 保存当前条件的新副本，同名允许但各有稳定身份，不覆盖已有常用条件。
  static Future<void> add(String name, LedgerSavedFilter filter) async {
    // 空名或超长名称就地拒绝，不能产生列表中无法辨认的筛选。
    if (name.trim().isEmpty || name.trim().length > 100)
      throw const FormatException('名称需为1～100字符');
    final encoded = jsonEncode(filter.toJson());
    // 超大查询文字整份拒绝，不截断后保存另一套含义的条件。
    if (utf8.encode(encoded).length > 64 * 1024)
      throw const FormatException('查询文字过长，请缩短后保存');
    final db = await LedgerDatabase.instance();
    await db.insert('ledger_saved_filters', {
      'name': name.trim(),
      'filter_json': encoded,
      'created_at': DateTime.now().millisecondsSinceEpoch,
    });
  }

  /// 删除只移除一份查询定义，不删除匹配的任何流水。
  static Future<void> delete(int id) async {
    final db = await LedgerDatabase.instance();
    final count = await db.delete(
      'ledger_saved_filters',
      where: 'id = ?',
      whereArgs: [id],
    );
    // 只删除精确一条定义才算完成，不重建已不存在的筛选。
    if (count != 1) throw StateError('筛选已不存在，请刷新');
  }
}

/// 当前条件作为冻结副本传入，保存器期间不会随父页筛选改变。
class LedgerSavedFiltersPage extends StatefulWidget {
  /// description来自父页真实条件名称，显示失效身份时禁止默认为全部。
  const LedgerSavedFiltersPage({
    super.key,
    required this.current,
    required this.description,
    required this.categoryNames,
    required this.accountNames,
  });
  final LedgerSavedFilter current;
  final String description;
  final Map<int, String> categoryNames, accountNames;

  /// 页面状态管理读写与命名，关闭不会自动应用任一筛选。
  @override
  State<LedgerSavedFiltersPage> createState() => _LedgerSavedFiltersPageState();
}

class _LedgerSavedFiltersPageState extends State<LedgerSavedFiltersPage> {
  final _name = TextEditingController();
  List<LedgerSavedFilter> _items = const [];
  bool _busy = false;
  String? _error;

  /// 进入后读取当前库，未来使用始终查询真实条件而非壳层缓存。
  @override
  void initState() {
    super.initState();
    _load();
  }

  /// 读取失败保留原列表并禁用应用，避免展示内容已过期而继续查询。
  Future<void> _load() async {
    // 查询开始锁住应用入口并清错，旧条件暂时只读。
    setState(() {
      _busy = true;
      _error = null;
    });
    // 读取异常和空收藏分别处理，不吞掉坏JSON或数据库失败。
    try {
      final items = await LedgerSavedFilters.list();
      // 列表异步返回时仍挂载才替换，离页不持有新查询结果。
      if (mounted) // 完整条件批次一次发布，避免显示新旧混合的查询定义。
        setState(() => _items = items);
    } // 解析或数据库异常保留原列表并展示原因，应用入口保持禁用。
    catch (error) {
      // 只向当前页面报告读取错误，旧路由不弹出残留提示。
      if (mounted) // 持续错误态确保用户先刷新成功，再应用已有条件。
        setState(() => _error = '读取未完成：$error');
    } finally // 无论读取结果如何都允许重试，不能因异常永久冻结管理页。
    {
      // 读取完成复核挂载状态，已离开管理页无需解除旧界面状态。
      if (mounted) // 释放读取互斥，让用户可修正数据或再次刷新。
        setState(() => _busy = false);
    }
  }

  /// 保存当前冻结条件，成功后清空名称以避免重复连点收藏。
  Future<void> _save() async {
    // 已有提交时忽略重复收藏，避免连点保存同一条件多份。
    if (_busy) return;
    // 冻结名称与当前条件的提交期间禁用其他动作，并清掉旧错误。
    setState(() {
      _busy = true;
      _error = null;
    });
    // 先保存新定义再刷新列表，名称清空避免成功后无意重复收藏。
    try {
      await LedgerSavedFilters.add(_name.text, widget.current);
      _name.clear();
      await _load();
    } // 保存异常保留用户名称，允许在同一表单修正后重试。
    catch (error) {
      // 页面仍在才显示保存失败，退出管理不影响原账本。
      if (mounted) // 错误不清空当前条件或名称，不把未提交误当成功收藏。
        setState(() => _error = '保存未完成：$error');
    } finally // 保存结果与刷新结果都要收尾，不能留下永久忙碌标记。
    {
      // 本页仍挂载才恢复提交按钮，避免异步访问已销毁State。
      if (mounted) // 解除收藏互斥，失败后用户可重试或取消。
        setState(() => _busy = false);
    }
  }

  /// 明确确认仅删除查询定义，取消不会改变原账目或当前筛选。
  Future<void> _delete(LedgerSavedFilter item) async {
    // 删除与保存/应用互斥，确认期间不更换待删除的定义。
    if (_busy) return;
    // 冻结定义列表直到确认与提交结束，目标始终按原主键。
    setState(() => _busy = true);
    // 删除确认与独立表提交共用错误边界，失败保留原定义。
    try {
      final yes = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('删除常用筛选？'),
          content: Text('仅移除“${item.name}”查询定义，不删除任何流水。'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('保留'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('删除筛选'),
            ),
          ],
        ),
      );
      // 只有明确确认才删除筛选定义，不删除任何匹配流水。
      if (yes == true) {
        await LedgerSavedFilters.delete(item.id);
        // 删除成功且本页仍在才重读，不能在离页后继续刷新管理界面。
        if (mounted) await _load();
      }
    } // 删除异常明确展示，不把原定义留在列表解释成删除成功。
    catch (error) {
      // 原路由仍挂载才承接删除错误，避免越过页面生命周期。
      if (mounted) // 保留原定义与错误文字，用户可刷新核对实际提交状态。
        setState(() => _error = '删除未完成：$error');
    } finally // 删除取消和失败也恢复操作，账目始终未被本流程修改。
    {
      // 结束删除时复核页面存活，避免对旧State调用setState。
      if (mounted) // 释放定义删除互斥，后续可继续管理其他常用条件。
        setState(() => _busy = false);
    }
  }

  /// 命名控制器仅属于本页，退出后不保留未提交的名称。
  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  /// 当前条件与已保存条件分开显示，用户点击某条才应用。
  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_busy,
    child: Scaffold(
      appBar: AppBar(title: const Text('常用筛选')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text('收藏当前条件：${widget.description}'),
          const Text('当前月份条件随使用时页面所选月份变化；固定日期范围保持原日期。'),
          TextField(
            controller: _name,
            enabled: !_busy,
            maxLength: 100,
            decoration: const InputDecoration(labelText: '常用筛选名称'),
          ),
          FilledButton(
            onPressed: _busy ? null : _save,
            child: const Text('收藏当前筛选'),
          ),
          // 读写中展示进度，不把按钮暂时禁用误解成无响应。
          if (_busy) const LinearProgressIndicator(),
          // 存在错误持续显示，不能把未完成读取当空列表。
          if (_error != null) Text(_error!),
          TextButton(onPressed: _busy ? null : _load, child: const Text('刷新')),
          // 每条按稳定定义身份展示与应用，排序只影响位置不影响范围。
          for (final item in _items)
            Card(
              child: ListTile(
                title: Text(item.name),
                subtitle: Text(
                  '${item.scope == 'month'
                      ? '随页面所选月份'
                      : item.scope == 'all'
                      ? '全部日期'
                      : '${item.filter.fromDate}～${item.filter.toDate}'} · ${item.filter.type == null ? '全部类型' : ['支出', '收入', '转账'][item.filter.type!]} · 关键词：${item.filter.query}\n分类：${item.filter.categoryId == null ? '全部' : widget.categoryNames[item.filter.categoryId] ?? '原分类已不存在'} · 账户：${item.filter.accountId == null ? (item.filter.unassignedOnly ? '未分配' : '全部') : widget.accountNames[item.filter.accountId] ?? '原账户已不存在'}',
                ),
                onTap: _busy || _error != null
                    ? null
                    : () => Navigator.pop(context, item),
                trailing: IconButton(
                  onPressed: _busy ? null : () => _delete(item),
                  tooltip: '只删除筛选定义',
                  icon: const Icon(Icons.delete_outline),
                ),
              ),
            ),
        ],
      ),
    ),
  );
}
