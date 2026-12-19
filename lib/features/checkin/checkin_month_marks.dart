// 职责：可见月份的异步记忆标记投影，入口CheckinMonthMarks；读取失败独立于闹钟展示。
import 'dart:async';

import 'package:flutter/material.dart';

import 'checkin_calendar_data.dart';
import 'checkin_calendar_domain.dart';

/// 时间模块只接收聚合后的只读标记，不自行读取或迁移记忆数据库。
class CheckinMonthMarks extends StatefulWidget {
  /// revision由日历共享表单返回时推进，避免成功写入后月历仍保留旧标记。
  const CheckinMonthMarks({
    super.key,
    required this.month,
    required this.active,
    required this.revision,
    required this.builder,
  });
  final DateTime month;
  final bool active;
  final int revision;
  final Widget Function(
    BuildContext,
    Map<DateTime, MemoryDayCounts>,
    bool,
    String?,
  )
  builder;

  /// 查询代次属于当前月历实例，不向全局缓存发布迟到结果。
  @override
  State<CheckinMonthMarks> createState() => _CheckinMonthMarksState();
}

class _CheckinMonthMarksState extends State<CheckinMonthMarks>
    with WidgetsBindingObserver {
  Map<DateTime, MemoryDayCounts> _marks = {};
  bool _loading = false;
  String? _error;
  int _generation = 0;

  /// 不可见预建页不读库，首个可见月份才开始投影。
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // 时间标签邻页预构建不增加额外业务IO。
    if (widget.active) unawaited(_load());
  }

  /// 切月、显式刷新和重新激活才读库，不随20秒时钟刷新重复查询。
  @override
  void didUpdateWidget(covariant CheckinMonthMarks oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 标记生命周期与可见月份一致，日号变化本身不必重读整月。
    if (oldWidget.month.year != widget.month.year ||
        oldWidget.month.month != widget.month.month ||
        oldWidget.revision != widget.revision ||
        widget.active && !oldWidget.active) {
      unawaited(_load());
    }
  }

  /// 返回前台复核事实，外部入口的更改不会长期留在旧标记。
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 只有正在展示的日历需要前台恢复读取。
    if (state == AppLifecycleState.resumed && widget.active) unawaited(_load());
  }

  /// 新查询立即清掉旧月标记，失败不会把无标记冒充真实空月。
  Future<void> _load() async {
    // 预构建的不可见标签不抢业务查询，也不改变后台服务。
    if (!mounted || !widget.active) return;
    final generation = ++_generation;
    // 正在读的新月份不能继续显示上月的打卡圆点。
    setState(() {
      _loading = true;
      _error = null;
      _marks = {};
    });
    try {
      final marks = await CheckinCalendarData.month(widget.month);
      // 快速翻月后只接受最新代次，不能把六月标记画在七月。
      if (mounted && generation == _generation) setState(() => _marks = marks);
    } catch (_) {
      // 月份投影失败不阻断外部闹钟或日期导航。
      // 错误范围限于记忆标记，外部闹钟与日期导航仍可用。
      if (mounted && generation == _generation)
        // 当前月份才发布错误，旧月份失败不覆盖新的标记。
        setState(() => _error = '记忆日期标记读取失败');
    } finally {
      // 旧请求不能提前结束新月份的加载提示。
      if (mounted && generation == _generation)
        // 仅最新请求能结束标记进度，保留快速翻月的代次保护。
        setState(() => _loading = false);
    }
  }

  /// 离页摘观察者并废弃读取，不保留跨页面连接或缓存。
  @override
  void dispose() {
    _generation++;
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  /// 状态交给原月历排版，失败提供真正重试而不影响选日。
  @override
  Widget build(BuildContext context) => Column(
    children: [
      widget.builder(context, _marks, _loading, _error),
      // 失败不是空月，独立重试可保留原所选日期。
      if (_error != null)
        TextButton.icon(
          onPressed: _loading ? null : _load,
          icon: const Icon(Icons.refresh),
          label: Text(_error!),
        ),
    ],
  );
}
