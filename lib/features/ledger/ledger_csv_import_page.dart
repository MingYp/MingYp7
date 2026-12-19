// 职责：本应用记账CSV的系统选取、逐条预览、显式选择及批量提交。
// 对外入口：LedgerCsvImportPage；取消、预览和切换解析选项都不写账本。
import 'dart:convert';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import 'ledger_domain.dart';
import 'ledger_csv_import_domain.dart';
import 'ledger_platform_bill_domain.dart';
import 'ledger_repository.dart';

/// 导入仅解析本应用现有格式，分类与账户取主页面的一致档案快照。
class LedgerCsvImportPage extends StatefulWidget {
  /// 明确传入档案，不在解析层自动建立缺少的分类或账户。
  const LedgerCsvImportPage({super.key, required this.catalog});
  final LedgerSnapshot catalog;

  /// 文件与选区只属于本路由，返回后不残留半批导入任务。
  @override
  State<LedgerCsvImportPage> createState() => _LedgerCsvImportPageState();
}

class _LedgerCsvImportPageState extends State<LedgerCsvImportPage> {
  List<LedgerCsvRow> _rows = <LedgerCsvRow>[];
  Set<int> _duplicates = <int>{};
  final Set<int> _selected = <int>{};
  String? _source, _error, _notice;
  bool _busy = false, _restorePrefix = true, _committed = false;
  // 当前导入模式：本应用CSV 或 微信/支付宝账单CSV；切换会重置候选与勾选。
  bool _platformMode = false;
  PlatformBillKind _detectedKind = PlatformBillKind.unknown;

  /// 按真实读取字节限制文件体积，不把Android content URI误当文件路径。
  Future<void> _pick() async {
    // 导入提交后冻结页面，不能重复处理同一份已提交选区。
    if (_busy || _committed) return;
    // 从系统选择器开始互斥，连续点击不能混入两个文件的结果。
    setState(() {
      _busy = true;
      _error = null;
    });
    // 文件选取和解码统一容错，失败时不保留可提交的旧候选。
    try {
      final file = await FilePicker.pickFile(
        type: FileType.custom,
        allowedExtensions: const <String>['csv'],
        dialogTitle: '选择本应用导出的记账CSV',
      );
      // 系统选择取消只返回当前页，不按空文件导入。
      if (file == null) return;
      final bytes = BytesBuilder(copy: false);
      // 流式计数，超过8MiB整份拒绝，不截断导入。
      await for (final chunk in file.readAsByteStream()) {
        // 边读边限制体积，避免超大CSV占满内存后才报错。
        if (bytes.length + chunk.length > 8 * 1024 * 1024)
          throw const FormatException('CSV超过8MiB，请按月拆分后导入');
        bytes.add(chunk);
      }
      _source = utf8.decode(bytes.takeBytes());
      // 平台模式：先检测账单来源，未识别时不进入解析，给出明确提示。
      if (_platformMode) {
        _detectedKind = detectPlatformBill(_source!);
        if (_detectedKind == PlatformBillKind.unknown) { // 未识别来源时不进入解析
          throw const FormatException('未识别为微信/支付宝账单CSV；请先选择本应用CSV模式或确认文件为UTF-8账单');
        }
      }
      await _parse();
    } // 读取或解析失败清候选选区，旧文件不能伪装成新文件预览。
    catch (error) {
      // 新文件读取失败时清掉旧候选，防止误把旧文件当新文件提交。
      if (mounted)
        // 错误状态和空选区一起发布，防止异常后误点旧行。
        setState(() {
          _rows = <LedgerCsvRow>[];
          _selected.clear();
          _error = '未导入：$error；请确认文件为UTF-8本应用CSV。';
        });
    } finally {
      // 取消系统选择器也恢复按钮，账本仍完全不变。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 每次解析选项变化都重新建立选区，所有疑似重复默认跳过。
  Future<void> _parse() async {
    // 尚未选文件时不重解析，不制造空预览。
    if (_source == null) return;
    // 平台账单按检测类型解析，只预填日期/金额/方向，分类账户保持未分配由用户后续补。
    final List<LedgerCsvRow> rows = _platformMode
        ? decodePlatformBillCsv(_source!, _detectedKind, widget.catalog)
        : decodeLedgerCsv(
            _source!,
            widget.catalog,
            restoreFormulaPrefix: _restorePrefix,
          );
    final duplicates = await LedgerRepository.csvDuplicates(rows);
    // 异步重复查询回来后先检查页面，避免释放后的状态更新。
    if (!mounted) return;
    // 候选、重复集合与默认勾选同时发布，不出现旧勾选对应新行的瞬间。
    setState(() {
      _rows = rows;
      _duplicates = duplicates;
      _error = null;
      _notice = null;
      _selected
        ..clear()
        ..addAll(
          rows
              .where((r) => r.error == null && !duplicates.contains(r.line))
              .map((r) => r.line),
        );
    });
  }

  /// 切换导入模式：清空候选与勾选，避免把另一种格式的解析结果当作新模式提交。
  Future<void> _toggleMode(bool value) async {
    // 忙碌或已提交时不切换模式。
    if (_busy || _committed) return;
    setState(() { // 切换模式时清空候选与勾选
      _platformMode = value;
      _detectedKind = PlatformBillKind.unknown;
      _source = null;
      _rows = <LedgerCsvRow>[];
      _selected.clear();
      _duplicates.clear();
      _error = null;
      _notice = null;
    });
  }

  /// 防护单引号存在原文本歧义，提供明确选项并让用户检查最终预览。
  Future<void> _togglePrefix(bool value) async {
    // 忙碌或已提交时拒绝重新解释前缀，确保预览与提交一致。
    if (_busy || _committed) return;
    // 先锁住解释选项再重算候选，期间不接受勾选。
    setState(() {
      _busy = true;
      _restorePrefix = value;
    });
    // 规则切换也走完整解析，不能只改文字展示而不重查重复。
    try {
      await _parse();
    } // 重新解析失败清空旧候选，防止按旧解释规则入库。
    catch (error) {
      // 解析失败禁用整份候选，不沿用另一种解释下的勾选。
      if (mounted)
        // 错误与选区重置一起发布，用户必须修正后重新预览。
        setState(() {
          _rows = <LedgerCsvRow>[];
          _selected.clear();
          _error = '$error';
        });
    } finally {
      // 规则解释结束释放锁，失败后仍可选择其他文件。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 最终确认只冻结勾选行，事务完成后不允许在同一路由重复导入。
  Future<void> _commit() async {
    // 空选区和重复点击都不提交，确保每批由明确行身份构成。
    if (_busy || _committed || _selected.isEmpty) return;
    // 从最终确认开始持锁，确认内容与实际提交行数保持一致。
    setState(() => _busy = true);
    // 确认和单事务导入共同兜底，任何失败都不能提示部分完成。
    try {
      final selected = _rows
          .where((r) => _selected.contains(r.line))
          .toList(growable: false);
      final repeated = selected
          .where((r) => _duplicates.contains(r.line))
          .length;
      final yes = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text('导入${selected.length}条明细？'),
          content: Text('这是新增流水，不覆盖现有记录。已勾选$repeated条疑似重复；它们也会新增。未勾选行和错误行均跳过。'),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('返回检查'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('确认导入'),
            ),
          ],
        ),
      );
      // 取消确认保留选择，账本不产生任何写入。
      if (yes != true || !mounted) return;
      final result = await LedgerRepository.importCsvRows(
        selected,
        allowDuplicates: _duplicates.intersection(_selected),
      );
      // 提交已完成后若页面销毁，不再展示过期结果。
      if (!mounted) return;
      // 已提交后冻结本页，错误刷新或返回不能被误解为还可以重放导入。
      setState(() {
        _committed = true;
        _notice =
            '已导入${result.imported}条，提交前新发现重复而跳过${result.skipped}条。返回后刷新账本。';
      });
    } // 事务失败保留预览供修正，明确这批未写入。
    catch (error) {
      // 仓库事务失败会整批回滚，输入与选区保留供修正后重试。
      if (mounted) setState(() => _error = '未提交，整批账目未改动：$error');
    } finally {
      // 结束提交锁，成功仍由已提交标记禁止重复导入。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 用懒列表逐条展示最终日期、金额、分类、账户及备注，不隐藏错误行。
  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_busy,
    child: Scaffold(
      appBar: AppBar(title: const Text('导入记账CSV')),
      body: Column(
        children: <Widget>[
          // 处理期间显示进度，文件选择与复选框均保持冻结。
          if (_busy) const LinearProgressIndicator(),
          Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Text(
                  _platformMode
                      ? '微信/支付宝账单：选择平台导出的UTF-8 CSV（最多8MiB），只预填日期、金额、收支与备注；分类/账户保持未分配，导入后请自行补充。不支持GBK编码，请先在源软件另存为UTF-8。'
                      : '仅支持本应用导出的UTF-8八列CSV（最多8MiB）。退款行供核对，关联恢复请用完整备份；缺失或停用的分类/账户请先处理，再重新选择文件。',
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('导入微信/支付宝账单CSV'),
                  subtitle: const Text('关闭时为应用自己的八列CSV；切换会清空当前预览'),
                  value: _platformMode,
                  onChanged: _toggleMode,
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('还原导出时的公式防护单引号'),
                  subtitle: const Text('原备注若本来以单引号加公式符号开头，请关闭并检查预览。切换会重置勾选。'),
                  value: _restorePrefix,
                  onChanged: _busy || _committed || _platformMode ? null : _togglePrefix,
                ),
                OutlinedButton.icon(
                  onPressed: _busy || _committed ? null : _pick,
                  icon: const Icon(Icons.file_open_outlined),
                  label: Text(_platformMode ? '选择微信/支付宝账单CSV' : '选择本应用CSV'),
                ),
                Text(
                  '共${_rows.length}条，错误${_rows.where((r) => r.error != null).length}条，疑似重复${_duplicates.length}条，已选${_selected.length}条',
                ),
                // 错误保持可见直到重新解析成功，避免失败被当作可提交。
                if (_error != null)
                  Text(
                    _error!,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                // 成功条数独立展示，不能用空列表冒充导入成功。
                if (_notice != null) Text(_notice!),
              ],
            ),
          ),
          Expanded(
            child: ListView.builder(
              itemCount: _rows.length,
              itemBuilder: (context, index) {
                final row = _rows[index];
                // 无效行仅供阅读；疑似重复始终有标记，即使用户明确重新勾选也不隐藏。
                return CheckboxListTile(
                  value: _selected.contains(row.line),
                  onChanged: _busy || _committed || row.error != null
                      ? null
                      : (value) {
                          // 只更新本行选中身份，预览内容不因勾选发生变化。
                          setState(() {
                            // 用户主动勾选才入选，取消勾选立即从本批移除。
                            if (value == true) {
                              _selected.add(row.line);
                            } else { // 公式前缀选项只在应用CSV模式可用
                              // 取消勾选只移出本批提交集合，不修改预览行或已有账目。
                              _selected.remove(row.line);
                            }
                          });
                        },
                  title: Text(
                    '第${row.line}行 ${_duplicates.contains(row.line) ? '【疑似重复】' : ''} ${row.fields.take(3).join(' / ')}',
                  ),
                  subtitle: Text(row.error ?? row.fields.skip(3).join(' | ')),
                );
              },
            ),
          ),
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: FilledButton(
                onPressed: _busy || _committed || _selected.isEmpty
                    ? null
                    : _commit,
                child: const Text('确认勾选的明细'),
              ),
            ),
          ),
        ],
      ),
    ),
  );
}
