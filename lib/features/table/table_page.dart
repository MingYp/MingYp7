// ─────────────────────────────────────────────────────────────
// 文件：lib/features/table/table_page.dart
// 职责：表格工具的对外唯一入口——表格列表、新建（空白/课程表）、重命名、导入导出与删除。
// 对外入口：TablePage（首页只引用这一个入口）。
// 取舍：列表读取完整文档快照供打开与导出；操作锁覆盖弹窗、系统选择器和编辑路由，
//       防止多个旧快照并行编辑。编辑页负责内容，两页通过仓库读写，不互持 State。
// ─────────────────────────────────────────────────────────────

import 'dart:async';

import 'package:flutter/material.dart';

import '../../theme/app_empty_state.dart';
import '../../pages/tool_switcher.dart';
import 'table_dialogs.dart';
import 'table_domain.dart';
import 'table_editor_page.dart';
import 'table_export_service.dart';
import 'table_image_export.dart';
import 'table_repository.dart';
import 'table_schedule_page.dart';
import 'table_templates_domain.dart';

// #region 页面
/// 表格工具主页面。
class TablePage extends StatefulWidget {
  /// 首页统一使用此入口，列表与操作状态由页面自行管理。
  const TablePage({super.key, this.initialSheetId});
  final int? initialSheetId;

  /// 创建表格主页状态；列表快照与防重入标记都活在下面那个 State 里。
  @override
  State<TablePage> createState() => _TablePageState();
}

/// 表格工具主页的状态：列出已有表格，支持新建、导入与删除。
///
/// 列表保存完整文档快照；每次编辑返回后刷新，操作互斥避免复用过期正文。
class _TablePageState extends State<TablePage> {
  List<TableDoc> _sheets = const <TableDoc>[];
  bool _loading = true;
  // 读取失败的提示；有错误时仍可新建，但不显示可能过时的旧列表。
  String? _error;
  // 从确认开始到刷新结束共用同一锁，避免双路由、重复提交和系统选择器并发。
  bool _busy = false;
  // 只接受最后发起的读取，防止首屏旧请求覆盖导入后的新列表。
  int _readRevision = 0;
  bool _shortcutConsumed = false;

  /// 首帧后读取一次表格列表。
  @override
  void initState() {
    super.initState();
    unawaited(_reload());
  }

  // 重新读取完整快照；读取失败保留明确错误，过期请求不能覆盖较新的结果。
  Future<void> _reload() async {
    final int revision = ++_readRevision;
    // 读取及解析共用错误边界，坏数据不能伪装成空列表。
    try {
      final List<TableDoc> sheets = await TableRepository.list();
      // 页面离开或已有新请求时丢弃本次结果，保持当前列表的新鲜度。
      if (!mounted || revision != _readRevision) return;
      // 读取成功：替换表格列表并结束加载态。
      setState(() {
        _sheets = sheets;
        _loading = false;
        _error = null;
      });
      // 只消费一次快捷身份，返回编辑页后正常刷新列表不重复打开。
      if (!_shortcutConsumed && widget.initialSheetId != null) {
        _shortcutConsumed = true;
        final target = sheets
            .where((sheet) => sheet.id == widget.initialSheetId)
            .firstOrNull;
        // 原表删除不打开默认表或创建副本，保留明确失效提示。
        if (target == null) {
          _notify('快捷表格已删除，请重新设置快捷项');
        } else {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            // 仅当前列表仍可见才执行先前明确选择的打开请求。
            if (mounted &&
                !_busy &&
                (ModalRoute.of(context)?.isCurrent ?? false))
              unawaited(_open(target));
          });
        }
      }
    } catch (error) {
      // 旧请求的失败也不能把较新成功结果切回错误页。
      if (!mounted || revision != _readRevision) return;
      // 读取失败：显示错误与重试入口，不把失败显示成「没有表格」。
      setState(() {
        _loading = false;
        _error = '读取表格失败：$error';
      });
    }
  }

  // 所有入口同步上锁；把锁保持到弹窗、路由及刷新结束，旧回调也无法重复进入。
  Future<void> _runOperation(
    String failure,
    Future<void> Function() action,
  ) async {
    // 已卸载或已有操作时拒绝旧回调，不依赖下一帧按钮禁用才防重入。
    if (!mounted || _busy) return;
    // 先发布忙碌态，再启动异步操作，统一关闭列表、菜单和新建入口。
    setState(() => _busy = true);
    // 用户操作的异常留在本页反馈，不让未等待的菜单 Future 泄漏异常。
    try {
      await action();
    } catch (error) {
      // 页面仍存在才显示反馈，避免跨路由销毁后访问 context。
      if (mounted) _notify('$failure：$error');
    } finally {
      // 成功、取消与失败都解锁，让用户可以继续操作或重试。
      if (mounted) setState(() => _busy = false);
    }
  }

  // 打开已有表时锁住整条编辑路由，防止连点打开两个持有同一旧快照的编辑器。
  Future<void> _open(TableDoc doc) =>
      _runOperation('打开表格失败', () => _openEditor(doc));

  // 调用方持有操作锁；新建也复用本入口，返回后再刷新列表。
  Future<void> _openEditor(TableDoc doc) async {
    // 路由创建错误单独反馈，不能把已经成功的新建误报为未保存。
    try {
      await Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => doc.kind == TableKind.schedule
              ? TableSchedulePage(doc: doc)
              : TableEditorPage(doc: doc),
        ),
      );
    } catch (error) {
      // 路由失败仍刷新已提交的新建记录，让用户能从列表重新打开。
      if (mounted) _notify('打开编辑页失败：$error');
    }
    // 编辑返回后读取最新内容，锁释放前不允许旧列表再开启编辑器。
    if (mounted) await _reload();
  }

  // 类型选择流程已持锁；从命名到首次保存、进入编辑器都保持同一操作边界。
  Future<void> _create(TableKind kind, {TableTemplate? template}) async {
    final String initialName = template?.title ?? (kind == TableKind.free ? '新表格' : '课程表');
    final String? name = await askSheetName(
      context,
      initial: initialName,
      title: kind == TableKind.free ? '新表格名称' : '课程表名称',
    );
    // 取消命名不创建记录；页面已关闭也不继续提交。
    if (name == null || !mounted) return;
    final TableDoc draft;
    // 模板新建：按模板定义生成预填草稿；课程表模板仍用本周一作为默认开学日期。
    if (template != null) {
      draft = template.schedule
          ? TableDoc.blankSchedule(
              name,
              termStartMs: _mondayOf(DateTime.now()).millisecondsSinceEpoch,
            )
          : template.build(name);
    // 非模板新建：沿用原来空白自由表或空白课程表的创建逻辑。
    } else {
      draft = kind == TableKind.free
          ? TableDoc.blankFree(name)
          // 空白课程表仍以本周周一为默认开学日期，不改变已有日期选择规则。
          : TableDoc.blankSchedule(
              name,
              termStartMs: _mondayOf(DateTime.now()).millisecondsSinceEpoch,
            );
    }
    final TableDoc saved = await TableRepository.insert(draft);
    // 新建成功后沿用当前锁直接进入编辑页，不留下可重复打开的空窗。
    if (mounted) await _openEditor(saved);
  }

  // 重命名只改名称，内容与更新时间交给仓库处理。
  Future<void> _rename(TableDoc doc) => _runOperation('重命名失败', () async {
    final String? name = await askSheetName(context, initial: doc.name);
    // 取消不写库；相同名称也不制造一次无意义的修改时间更新。
    if (name == null || !mounted) return;
    // 名称没变时保持原时间和排序，避免一次打开弹窗就把表移到列表顶端。
    if (name == doc.name) return;
    await TableRepository.rename(doc.id, name);
    // 写入完成再刷新，读取失败由列表提供独立重试入口。
    if (mounted) await _reload();
  });

  /// 整表复制需要用户确认副本名称，成功后只刷新列表，不改变或打开原表。
  Future<void> _duplicate(TableDoc doc) => _runOperation('复制失败', () async {
    final name = await askSheetName(
      context,
      initial: '${doc.name} 副本',
      title: '复制整张表格',
    );
    // 取消或宿主离开不创建副本；仓库重新读取真正已保存的最新内容。
    if (name == null || !mounted) return;
    final copied = await TableRepository.duplicate(doc.id, name);
    // 落库成功与列表读取分开反馈，不把刷新失败误报成复制没有发生。
    if (!mounted) return;
    _notify('已复制为「${copied.name}」');
    await _reload();
  });

  // 导出 CSV：用户取消保存时不给提示，避免把「取消」显示成失败。
  Future<void> _export(TableDoc doc) => _runOperation('导出失败', () async {
    final Uri? saved = await TableExportService.saveCsv(doc);
    // 系统取消保存是正常结束，不给出成功或失败提示。
    if (!mounted || saved == null) return;
    _notify('已导出 CSV');
  });

  // 导出 XLSX：仅自由表格可导出为 Excel；用户取消保存时不提示成功。
  Future<void> _exportXlsx(TableDoc doc) => _runOperation('导出失败', () async {
    final Uri? saved = await TableExportService.saveXlsx(doc);
    // 系统取消保存是正常结束，不给出成功或失败提示。
    if (!mounted || saved == null) return;
    _notify('已导出 Excel（.xlsx）');
  });

  // 导入 XLSX：先展示首个工作表真实尺寸与局部预览，确认后才创建自由表格。
  Future<void> _importXlsx() => _runOperation('导入失败', () async {
    final ({String name, TableDoc doc})? picked =
        await TableExportService.pickXlsx();
    // 取消或离页不创建记录；选文件和解析期间始终保持操作互斥。
    if (picked == null || !mounted) return;
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: const Text('导入 XLSX 预览'),
        content: SizedBox(
          width: 520,
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Text('名称：${picked.name}'),
                Text('完整尺寸：${picked.doc.rowCount} 行 × ${picked.doc.colCount} 列'),
                const SizedBox(height: 8),
                const Text('仅预览首个工作表前 5 行、前 4 列；确认后完整导入全部行列为新表格。公式只取缓存文字结果，不执行公式；不含原排版；最多 60 行 × 12 列。'),
                const SizedBox(height: 8),
                // 限制预览范围和单格显示行数，完整矩阵仍保持原样等待确认。
                for (int row = 0; row < picked.doc.rowCount && row < 5; row++)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Text(
                      '${row + 1}：${picked.doc.cells[row].take(4).map((TableCellData cell) => cell.text).join(' ｜ ')}',
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
              ],
            ),
          ),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('确认导入'),
          ),
        ],
      ),
    );
    // 预览取消或期间页面销毁均不写库。
    if (confirmed != true || !mounted) return;
    final TableDoc saved = await TableRepository.insert(picked.doc);
    if (!mounted) return; // 插入成功后页面已关闭时不再刷新界面
    await _reload();
    // 数据提交与读取结果分开反馈，刷新失败仍保留真实的导入成功事实。
    if (mounted) _notify('已导入「${saved.name}」');
  });

  // 导入 CSV 先展示真实尺寸与局部预览，明确确认后才创建自由表格。
  Future<void> _import() => _runOperation('导入失败', () async {
    final ({String name, TableDoc doc})? picked =
        await TableExportService.pickCsv();
    // 取消或离页不创建记录；选文件和解析期间始终保持操作互斥。
    if (picked == null || !mounted) return;
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: const Text('导入 CSV 预览'),
        content: SizedBox(
          width: 520,
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Text('名称：${picked.name}'),
                Text(
                  '完整尺寸：${picked.doc.rowCount} 行 × ${picked.doc.colCount} 列',
                ),
                const SizedBox(height: 8),
                const Text('仅预览前 5 行、前 4 列；确认后完整导入全部行列为新表格。CSV 不含原排版。'),
                const SizedBox(height: 8),
                // 限制预览范围和单格显示行数，完整矩阵仍保持原样等待确认。
                for (int row = 0; row < picked.doc.rowCount && row < 5; row++)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Text(
                      '${row + 1}：${picked.doc.cells[row].take(4).map((TableCellData cell) => cell.text).join(' ｜ ')}',
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
              ],
            ),
          ),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('确认导入'),
          ),
        ],
      ),
    );
    // 预览取消或期间页面销毁均不写库，不能把只读解析误当成导入。
    if (confirmed != true || !mounted) return;
    final TableDoc saved = await TableRepository.insert(picked.doc);
    // 已提交后仅在本页刷新反馈，不能在销毁状态下更新界面。
    if (!mounted) return;
    await _reload();
    // 数据提交与读取结果分开反馈，刷新失败仍保留真实的导入成功事实。
    if (mounted) _notify('已导入「${saved.name}」');
  });

  // 删除：先确认再落库；成功后刷新列表。
  Future<void> _delete(TableDoc doc) => _runOperation('删除失败', () async {
    final bool confirmed = await confirmDeleteSheet(context, doc.name);
    // 锁覆盖确认期间；取消不删除，已离页也不继续执行延迟操作。
    if (!confirmed || !mounted) return;
    await TableRepository.delete(doc.id);
    // 删除提交完成再刷新，避免旧卡片在锁释放前再次响应操作。
    if (mounted) await _reload();
  });

  // 统一的本页提示；不依赖跨路由的全局 Messenger。
  void _notify(String message) {
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  /// 表格主页布局：顶栏导入 + 新建悬浮按钮 + 列表正文。
  ///
  /// 导入与新建在忙碌期间都禁用，避免连点建出两张空表。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(
        title: const Text('表格'),
        actions: <Widget>[
          // 工具间直接切换：打开其他工具根页，返回时仍保留表格列表状态。
          IconButton(
            tooltip: '切换工具',
            onPressed: _busy ? null : () => showToolSwitcher(context, 'table'),
            icon: const Icon(Icons.swap_horiz),
          ),
          IconButton(
            tooltip: '导入 CSV',
            onPressed: _busy ? null : _import,
            icon: const Icon(Icons.file_open_outlined),
          ),
          // 导入 XLSX：只取首个工作表为自由表格，不改已有表格。
          IconButton(
            tooltip: '导入 XLSX（Excel）',
            onPressed: _busy ? null : _importXlsx,
            icon: const Icon(Icons.grid_on_outlined),
          ),
        ],
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: _busy ? null : _showCreateSheet,
        icon: const Icon(Icons.add),
        label: const Text('新建'),
      ),
      body: SafeArea(child: _body(theme)),
    );
  }

  /// 正文分三种状态：加载中 / 读取失败（可重试）/ 有数据或空。
  ///
  /// 失败态提供重试而不是显示空列表：
  /// 「没有表格」和「读不到表格」对用户是完全不同的两件事。
  Widget _body(ThemeData theme) {
    // 首次加载：整页转圈。
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }
    final String? error = _error;
    // 读取失败：显示原因与「重试」，不显示一个空列表。
    if (error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Text(error, textAlign: TextAlign.center),
              const SizedBox(height: 12),
              FilledButton.tonal(
                onPressed: _busy
                    ? null
                    : () {
                        // 重试前切回加载态，用户点了能看到反馈。
                        setState(() => _loading = true);
                        unawaited(_reload());
                      },
                child: const Text('重试'),
              ),
            ],
          ),
        ),
      );
    }
    // 空架直接给新建动作，短屏可滚动，不依赖被键盘或系统栏遮挡的悬浮按钮。
    if (_sheets.isEmpty) {
      return ListView(
        padding: const EdgeInsets.only(bottom: 72),
        children: <Widget>[
          AppEmptyState(
            icon: Icons.table_chart_outlined,
            title: '还没有表格',
            message: '可以新建空白表格或课程表，也可以从顶部导入 CSV。',
            actionLabel: '新建表格',
            onAction: _busy ? null : _showCreateSheet,
          ),
        ],
      );
    }
    return ListView.separated(
      // 底部留出悬浮按钮的高度，最后一张卡片不会被挡住。
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 96),
      itemCount: _sheets.length,
      separatorBuilder: (_, _) => const SizedBox(height: 8),
      itemBuilder: (BuildContext context, int index) {
        final TableDoc doc = _sheets[index];
        return Card(
          margin: EdgeInsets.zero,
          clipBehavior: Clip.antiAlias,
          child: ListTile(
            // 点整行进入对应类型的编辑页（课程表 / 自由表格）。
            onTap: _busy ? null : () => _open(doc),
            // 图标区分两种表：课程表用周视图图标，自由表用网格图标。
            leading: Icon(
              doc.kind == TableKind.schedule
                  ? Icons.calendar_view_week_outlined
                  : Icons.grid_on_outlined,
            ),
            // 标题：表格名，单行省略。
            title: Text(doc.name, maxLines: 1, overflow: TextOverflow.ellipsis),
            // 副标题：类型 · 行列数 · 最后修改时间。
            subtitle: Text(
              '${doc.kind.label} · ${doc.rowCount}×${doc.colCount}'
              ' · ${_formatTime(doc.updatedAt)}',
            ),
            // 行尾菜单：重命名 / 导出 CSV / 删除。
            trailing: PopupMenuButton<String>(
              tooltip: '更多操作',
              // 文件选择器或编辑路由尚未返回时，不再打开另一个菜单流程。
              enabled: !_busy,
              onSelected: (String action) {
                // 三个动作按字符串分派；删除会先确认。
                switch (action) {
                  // 重命名只提交名称列，不回写旧文档快照。
                  case 'rename':
                    unawaited(_rename(doc));
                  // 整表及视图设置使用独立新身份，不共享后续编辑内容。
                  case 'duplicate':
                    unawaited(_duplicate(doc));
                  // 导出锁覆盖系统保存界面，避免与新建、导入争用文件选择器。
                  case 'export':
                    unawaited(_export(doc));
                  // 导出 XLSX：只对自由表格提供，课程表在菜单中不显示该项。
                  case 'xlsx':
                    unawaited(_exportXlsx(doc));
                  // 列表导出已保存快照；编辑页则可导出当前草稿和当前浏览周。
                  case 'image':
                    unawaited(
                      _runOperation(
                        '图片导出失败',
                        () => showTableImageExport(context, doc),
                      ),
                    );
                  // 删除确认也持锁，防止同一记录产生多个确认请求。
                  case 'delete':
                    unawaited(_delete(doc));
                }
              },
              itemBuilder: (_) => <PopupMenuEntry<String>>[
                // 重命名：只改名称，不动表内容。
                PopupMenuItem<String>(
                  value: 'rename',
                  child: ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(Icons.drive_file_rename_outline),
                    title: Text('重命名'),
                  ),
                ),
                // 副本同时保留自由表/课表内容、排版、日期和浏览设置。
                PopupMenuItem<String>(
                  value: 'duplicate',
                  child: ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(Icons.copy_all_outlined),
                    title: Text('复制整张表格'),
                  ),
                ),
                // 导出 CSV：把当前表导出为逗号分隔文本。
                PopupMenuItem<String>(
                  value: 'export',
                  child: ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(Icons.ios_share),
                    title: Text('导出 CSV'),
                  ),
                ),
                // Excel 导出仅适用于自由表格；课程表课程列表无法无损用单张工作表表达。
                if (doc.kind == TableKind.free)
                  PopupMenuItem<String>(
                    value: 'xlsx',
                    child: ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: Icon(Icons.table_view_outlined),
                      title: Text('导出 Excel（.xlsx）'),
                    ),
                  ),
                // 删除：不可恢复，由 _delete 先弹确认。
                PopupMenuItem<String>(
                  value: 'image',
                  child: ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(Icons.image_outlined),
                    title: Text('导出图片'),
                  ),
                ),
                PopupMenuItem<String>(
                  value: 'delete',
                  child: ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(Icons.delete_outline),
                    title: Text('删除'),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  // 新建类型选择：两种模板的差别写清楚，用户不用猜。
  Future<void> _showCreateSheet() => _runOperation('新建失败', () async {
    final (TableKind, TableTemplate?)? selection =
        await showModalBottomSheet<(TableKind, TableTemplate?)>(
      context: context,
      builder: (BuildContext sheetContext) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: <Widget>[
            ListTile(
              leading: const Icon(Icons.grid_on_outlined),
              title: const Text('空白表格'),
              subtitle: const Text('任意行列，单元格可填文字与底色'),
              onTap: () {
                // 只返回选择，不在关闭动画中另启未等待的新建任务。
                Navigator.of(sheetContext).pop((TableKind.free, null));
              },
            ),
            const Divider(height: 1),
            // 常用模板库：每个模板预填表头与下拉选项，新建后仍需用户手动保存。
            const ListTile(
              dense: true,
              title: Text('常用模板库'),
              subtitle: Text('预填表头、空行与下拉选项，可再修改；不会自动创建任何记录'),
            ),
            // 逐项列出内置模板，点一项即以该模板新建。
            for (final TableTemplate template in kTableTemplates)
              ListTile(
                leading: Icon(
                  template.schedule
                      ? Icons.calendar_view_week_outlined
                      : Icons.table_chart_outlined,
                ),
                title: Text(template.title),
                subtitle: Text(template.subtitle),
                onTap: () {
                  // 返回模板与对应类型，由 _create 统一走命名和保存流程。
                  Navigator.of(sheetContext).pop(
                    (
                      template.schedule ? TableKind.schedule : TableKind.free,
                      template,
                    ),
                  );
                },
              ),
          ],
        ),
      ),
    );
    // 取消选择不打开命名弹窗；有效选择继续复用当前操作锁。
    if (!mounted || selection == null) return;
    await _create(selection.$1, template: selection.$2);
  });

  // 时间只显示到分钟：列表只需要「最近有没有改」，不需要秒。
  String _formatTime(int milliseconds) {
    if (milliseconds <= 0) return '未保存';
    final DateTime time = DateTime.fromMillisecondsSinceEpoch(milliseconds);
    String two(int value) => value.toString().padLeft(2, '0');
    return '${two(time.month)}-${two(time.day)} ${two(time.hour)}:${two(time.minute)}';
  }

  // 取某天所在周的周一，作为新建课程表的默认开学日期。
  DateTime _mondayOf(DateTime date) {
    final DateTime day = DateTime(date.year, date.month, date.day);
    return day.subtract(Duration(days: day.weekday - 1));
  }
}
// #endregion
