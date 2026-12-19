// 职责：计时逐日柱形展示与手动用途分类弹窗；入口TimerDailyChart、showTimerCategoryDialog。
// 取舍：图表只展示仓库已落盘片段，数值标签同时供读屏，不从当前运行状态推测遗漏区间。
import 'package:flutter/material.dart';

import 'timer_history_domain.dart';
import 'timer_history_repository.dart';

/// 自然周/月每一天均显示，空日为零，不跳过后改变横轴时间含义。
class TimerDailyChart extends StatelessWidget {
  /// 日期和已汇总值来自同一报表请求，不由组件自行读取数据库。
  const TimerDailyChart({
    super.key,
    required this.from,
    required this.to,
    required this.days,
  });
  final DateTime from, to;
  final List<Map<String, Object?>> days;

  /// 固定日历步进避开夏令时，柱高仅是同一范围内相对值。
  @override
  Widget build(BuildContext context) {
    final values = {
      // 日图仅使用同一报表批次的自然日总量，零日由视图补显示不落盘。
      for (final row in days) row['day'] as String: row['duration_ms'] as int,
    };
    final count = DateTime.utc(
      to.year,
      to.month,
      to.day,
    ).difference(DateTime.utc(from.year, from.month, from.day)).inDays;
    final max = values.values.fold<int>(0, (a, b) => a > b ? a : b);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text('每日实际时长（可横向滑动）'),
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              // 每柱同宽并保留日期和数值，图形不代替精确可读文本。
              for (var index = 0; index < count; index++)
                Builder(
                  builder: (context) {
                    final day = DateTime.utc(
                      from.year,
                      from.month,
                      from.day + index,
                    );
                    final key = day.toIso8601String().substring(0, 10),
                        ms =
                            values[day.toIso8601String().substring(0, 10)] ?? 0;
                    return Semantics(
                      label: '$key，${compactTimerDuration(ms)}',
                      child: SizedBox(
                        width: 72,
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              compactTimerDuration(ms),
                              textAlign: TextAlign.center,
                            ),
                            SizedBox(
                              height: 115,
                              child: Align(
                                alignment: Alignment.bottomCenter,
                                child: Container(
                                  width: 22,
                                  height: max == 0
                                      ? 1
                                      : (ms / max * 105).clamp(1, 105),
                                  color: Theme.of(context).colorScheme.primary,
                                ),
                              ),
                            ),
                            Text('${day.month}/${day.day}'),
                          ],
                        ),
                      ),
                    );
                  },
                ),
            ],
          ),
        ),
      ],
    );
  }
}

/// 弹窗只更改历史元数据，分类名称不决定计时完成或是否计入统计。
Future<bool?> showTimerCategoryDialog(
  BuildContext context,
  int id,
  String category,
  List<String> choices,
) => showDialog<bool>(
  context: context,
  barrierDismissible: false,
  builder: (_) => _CategoryDialog(id: id, category: category, choices: choices),
);

class _CategoryDialog extends StatefulWidget {
  /// 真实历史身份在打开时冻结，避免同标题会话误归类。
  const _CategoryDialog({
    required this.id,
    required this.category,
    required this.choices,
  });
  final int id;
  final String category;
  final List<String> choices;

  /// 控制器归路由，写入失败可在原弹窗修正。
  @override
  State<_CategoryDialog> createState() => _CategoryDialogState();
}

class _CategoryDialogState extends State<_CategoryDialog> {
  late final _input = TextEditingController(text: widget.category);
  bool _busy = false;
  String? _error;

  /// 分类写成功才关闭，取消不改变原记录。
  Future<void> _save() async {
    // 分类提交互斥，不因连点覆盖另一份输入。
    if (_busy) return;
    // 提交开始清错并冻结分类文字，成功前不允许退出造成结果不明。
    setState(() {
      _busy = true;
      _error = null;
    });
    // 仓库写入失败仍留在原弹窗，用户可以修改分类名后再试。
    try {
      await TimerHistoryRepository.categorize(widget.id, _input.text);
      // 真实写入完成才关闭对话框并通知父页刷新。
      if (mounted) Navigator.pop(context, true);
    } catch (error) {
      // 保留用户输入与中文原因，失败不伪装为未分类。
      if (mounted) setState(() => _error = '$error');
    } finally {
      // 异常可重试，不永久冻结弹窗。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 关闭动画结束后释放输入对象。
  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  /// 已有名称可点击回填，也可新建用途文字；留空明确回到未分类。
  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_busy,
    child: AlertDialog(
      title: const Text('用途分类'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: _input,
              enabled: !_busy,
              maxLength: 100,
              decoration: const InputDecoration(labelText: '分类（留空为未分类）'),
            ),
            Wrap(
              children: [
                // 复用已有名称仅回填输入，必须按保存才真正写入。
                for (final choice in widget.choices)
                  ActionChip(
                    label: Text(choice),
                    onPressed: _busy ? null : () => _input.text = choice,
                  ),
              ],
            ),
            // 只在发生分类失败时显示原因，不用空占位干扰输入。
            if (_error != null) Text(_error!),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: _busy ? null : _save,
          child: const Text('保存分类'),
        ),
      ],
    ),
  );
}
