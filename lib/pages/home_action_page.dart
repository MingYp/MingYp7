// 职责：首页动态快捷动作的按需解析与导航；入口HomeActionPage和loadHomeActionChoices。
// 取舍：只有用户打开选择器或点击快捷项才访问所属模块仓库，首页首帧不读取业务正文。
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';

import '../toolbox/home_shortcut_domain.dart';
import '../features/checkin/checkin_repository.dart';
import '../features/checkin/checkin_goals_page.dart';
import '../features/ebook/ebook_repository.dart';
import '../features/ebook/ebook_reader_page.dart';
import '../features/table/table_repository.dart';
import '../features/table/table_page.dart';
import '../features/timer/timer_database.dart';
import '../features/timer/timer_cycle_domain.dart';
import '../features/timer/timer_page.dart';

/// 组合层只列可选择身份与名称，不把跨模块SQL或正文规则放进壳层持久化。
Future<List<HomeShortcut>> loadHomeActionChoices() async {
  final goals = await CheckinRepository.listGoals();
  final tables = await TableRepository.list();
  final db = await TimerDatabase.instance();
  final cycles = await db.query(
    'timer_cycle_presets',
    orderBy: 'updated_at DESC,id DESC',
  );
  return [
    ...homeShortcuts,
    // 归档目标不开放新增记录快捷项，原已选失效目标仍由打开时明确拒绝。
    for (final goal in goals.where((goal) => !goal.isArchived))
      HomeShortcut(
        id: 'goal.record.${goal.id}',
        label: '记录：${goal.name} · #${goal.id}',
        iconCodePoint: 0xe145,
        toolId: 'checkin',
        description: '填写数值并确认后才记录',
      ),
    // 表格选择使用真实身份，即便重名也能区分。
    for (final table in tables)
      HomeShortcut(
        id: 'table.open.${table.id}',
        label: '打开：${table.name} · #${table.id}',
        iconCodePoint: 0xe8f9,
        toolId: 'table',
        description: '原地打开最新存档，草稿恢复和保存方式不变',
      ),
    // 计划是定义快照，选择与管理不创建运行会话。
    for (final cycle in cycles)
      HomeShortcut(
        id: 'cycle.use.${cycle['id']}',
        label:
            '复用：${CyclePlan.fromJson((jsonDecode(cycle['plan_json'] as String) as Map).cast<String, Object?>()).title} · #${cycle['id']}',
        iconCodePoint: 0xe425,
        toolId: 'timer',
        description: '先预填确认，点开始后才运行',
      ),
  ];
}

/// 点击后重新按身份解析目标，源对象删除时不悄悄跳到别的书、表或目标。
class HomeActionPage extends StatefulWidget {
  /// 只接收归一化动作身份，不接受外部页面对象或旧业务快照。
  const HomeActionPage({super.key, required this.actionId});
  final String actionId;

  /// 异步解析完成后将页面交回原工具，保留各工具原来的确认与提交边界。
  @override
  State<HomeActionPage> createState() => _HomeActionPageState();
}

class _HomeActionPageState extends State<HomeActionPage> {
  Widget? _page;
  String? _error;

  /// 首次挂载才读取目标，工具箱普通首页不为快捷项预热正文。
  @override
  void initState() {
    super.initState();
    unawaited(_resolve());
  }

  /// 每次点击取最新身份/定义，失效目标明确提示用户重新选择快捷项。
  Future<void> _resolve() async {
    // 快捷身份解析与模块读取统一捕获错误，失效目标不能跳到别的默认对象。
    try {
      final id = widget.actionId;
      Widget page;
      // 续读沿用仓库已有缺失副本过滤，不默认开第一本书伪装续读。
      if (id == 'ebook.resume') {
        final bookId = await EbookRepository.findLastReadBookId();
        // 没有有效阅读记录时让用户自行回到书架选择。
        if (bookId == null) throw StateError('暂无可继续阅读的书，请先到阅读工具打开一本书');
        page = ReaderPage(bookId: bookId);
      } else {
        final key = int.parse(id.split('.').last);
        // 数值目标和表格由所属原页面重新读取，并只消费一次定位请求。
        if (id.startsWith('goal.record.')) {
          page = CheckinGoalsPage(initialRecordGoalId: key);
        } else if (id.startsWith('table.open.')) {
          // 表格页保留列表作为返回落点，避免关闭草稿恢复后误退整个应用。
          page = TablePage(initialSheetId: key);
        } else {
          // 其余已归一化动态身份只可能是循环计划，先取最新定义再交原开始表单确认。
          final db = await TimerDatabase.instance();
          final rows = await db.query(
            'timer_cycle_presets',
            where: 'id = ?',
            whereArgs: [key],
          );
          // 计划已删除不以默认模板代替，保证快捷项仍指向用户原先选择。
          if (rows.isEmpty) throw StateError('所选循环计划已删除，请重新设置快捷项');
          final plan = CyclePlan.fromJson(
            (jsonDecode(rows.single['plan_json'] as String) as Map)
                .cast<String, Object?>(),
          );
          page = TimerPage(
            initialTab: TimeToolTab.countdown,
            initialCyclePlan: plan,
          );
        }
      }
      // 异步解析期间用户离页时不再挂载旧业务页面。
      if (mounted) setState(() => _page = page);
    } catch (error) {
      // 失效身份明确可操作，不自动改写用户存档的快捷选择。
      if (mounted) setState(() => _error = '快捷入口未打开：$error');
    }
  }

  /// 解析中展示进度，失败保留返回与重试，成功完全使用原工具界面。
  @override
  Widget build(BuildContext context) =>
      _page ??
      Scaffold(
        appBar: AppBar(title: const Text('快捷操作')),
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: _error == null
                ? const CircularProgressIndicator()
                : Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(_error!),
                      TextButton(
                        onPressed: () {
                          // 用户重试时先清除旧错误，让进度只对应新一轮目标解析。
                          setState(() => _error = null);
                          unawaited(_resolve());
                        },
                        child: const Text('重试读取'),
                      ),
                    ],
                  ),
          ),
        ),
      );
}
