// ─────────────────────────────────────────────────────────────
// 职责：签到卡片、月历详情、历史筛选与分页、单次备注编辑及确认后提交的排序界面。
// 对外入口：CheckinItemCard、CheckinDetail、CheckinHistoryPage、CheckinSortPage。
// 取舍：组件只通过稳定项目 id 的页面回调操作数据；真实补签来自记录字段，
//       历史的计数与分页共用筛后快照，取消与备注只在提交成功后更新该快照。
// ─────────────────────────────────────────────────────────────

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import 'checkin_domain.dart';
import 'checkin_photo_service.dart';
import 'checkin_repository.dart';

// #region 项目卡片与自适应统计
/// 卡片菜单命令由页面处理，以便集中互斥、确认和错误提示。
enum CheckinItemAction {
  /// 修改项目设置而保留记录，周期变更由编辑器提醒重算。
  edit,

  /// 改变置顶分组，组内顺序仍由独立排序页维护。
  pin,

  /// 归档或恢复但保留记录，页面同时同步提醒。
  archive,

  /// 永久删除项目与记录，页面必须先确认。
  delete,
}

/// 单项卡片；窄屏通过 Wrap 排布统计与操作，避免强行塞满一行。
class CheckinItemCard extends StatelessWidget {
  /// 展示同一项目快照及统计，把所有操作交回页面统一管理。
  const CheckinItemCard({
    super.key,
    required this.entry,
    required this.stats,
    required this.expanded,
    required this.busy,
    required this.onSelect,
    required this.onToggleToday,
    required this.onAction,
    this.onOpenSite,
    this.onOpenApp,
    this.categoryName = '未分类',
    this.multiSelecting = false,
    this.batchSelected = false,
    this.onEnterMultiSelect,
  });

  /// 仓库快照保留项目与真实签到记录。
  final CheckinEntry entry;

  /// 页面以统一 today 计算的统计，避免同屏跨日口径不一致。
  final CheckinStats stats;

  /// 选中时详情由父页面紧邻插入，保持项目归属明确。
  final bool expanded;

  /// 任一写操作期间禁用按钮，防止连点造成签到抵消。
  final bool busy;

  /// 仅改变选中 id，不持久化。
  final VoidCallback onSelect;

  /// 活跃项目今日签到入口；已签仍由页面确认取消。
  final VoidCallback onToggleToday;

  /// 项目管理操作交给页面统一处理。
  final ValueChanged<CheckinItemAction> onAction;

  /// 网站只使用现有外部回调，不导入浏览器功能。
  final ValueChanged<String>? onOpenSite;

  /// 页面按稳定项目 id 打开目标 App，归档也可打开；打开不代表已签到。
  final VoidCallback? onOpenApp;

  /// 分类名称来自同事务列表快照，组件不自行查数据库；旧构造默认未分类。
  final String categoryName;

  /// 多选模式只改变选择，不暴露单项签到或永久删除，防止误触危险操作。
  final bool multiSelecting;

  /// 勾选事实按稳定 ID 保存，与列表下标或构建范围无关。
  final bool batchSelected;

  /// 长按进入多选由页面负责冻结版本，组件不拥有独立的隐含选区。
  final VoidCallback? onEnterMultiSelect;

  /// 卡片布局：勾选框/图标 + 名称与状态 + 每日打勾格 + 操作菜单。
  ///
  /// 状态文案按优先级判断：归档 > 今日已签 > 周次达标情况 > 应签与否。
  /// 顺序不能乱——归档状态最重要，已经归档的项目不该再显示「今日待签」。
  @override
  Widget build(BuildContext context) {
    final CheckinItem item = entry.item;
    // 五种状态按优先级从高到低判断，先命中先显示。
    final String status = item.isArchived
        ? '已归档 · 记录只读'
        : stats.todaySigned
        ? '今日已签'
        : stats.weeklyMode
        ? (stats.weekCompleted >= stats.weekTarget ? '本周已达标' : '本周待达标')
        : stats.todayDue
        ? '今日待签'
        : '今日非应签日';
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            // 顶行：多选态的复选框，或常态的展开箭头 → 名称 → 置顶图标 → 管理菜单。
            Row(
              children: <Widget>[
                // 多选模式用复选框；常态用展开/收起的箭头。
                if (multiSelecting)
                  Checkbox(
                    value: batchSelected,
                    onChanged: busy ? null : (_) => onSelect(),
                  )
                else
                  // 常态：点箭头展开月历；忙碌时禁用。
                  IconButton(
                    tooltip: expanded ? '收起月历' : '查看月历',
                    onPressed: busy ? null : onSelect,
                    icon: Icon(
                      expanded ? Icons.expand_less : Icons.expand_more,
                    ),
                  ),
                // 名称区：占满剩余宽度；点击=展开/选择，长按=进入多选。
                Expanded(
                  child: InkWell(
                    onTap: busy ? null : onSelect,
                    onLongPress: busy || multiSelecting
                        ? null
                        : onEnterMultiSelect,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      child: Text(
                        // 项目名：主标题样式。
                        item.name,
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                    ),
                  ),
                ),
                // 置顶标记：只读小图标，不占操作位。
                if (item.isPinned) const Icon(Icons.push_pin, size: 18),
                // 管理菜单：编辑/置顶/归档/删除；多选态与忙碌时禁用。
                PopupMenuButton<CheckinItemAction>(
                  tooltip: '管理项目',
                  enabled: !busy && !multiSelecting,
                  onSelected: onAction,
                  itemBuilder: (BuildContext context) =>
                      <PopupMenuEntry<CheckinItemAction>>[
                        // 四个动作：编辑配置、置顶切换、归档/恢复、永久删除。
                        const PopupMenuItem(
                          value: CheckinItemAction.edit,
                          child: Text('编辑名称、网址、App 与设置'),
                        ),
                        PopupMenuItem(
                          value: CheckinItemAction.pin,
                          child: Text(item.isPinned ? '取消置顶' : '置顶'),
                        ),
                        PopupMenuItem(
                          value: CheckinItemAction.archive,
                          child: Text(item.isArchived ? '恢复项目' : '归档并保留记录'),
                        ),
                        const PopupMenuItem(
                          value: CheckinItemAction.delete,
                          child: Text('永久删除'),
                        ),
                      ],
                ),
              ],
            ),
            // 周期与状态：如「每周 N 次 · 本周待达标」。
            Text('${item.schedule.label} · $status'),
            // 所属分类名（未分类显示对应文案）。
            Text(
              '分类：$categoryName',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 8),
            // 统计徽标行：连续 / 最长 / 累计；每周模式追加本周进度，提醒开启则追加时间。
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: <Widget>[
                // 日目标首屏保留连续进度，周目标首屏优先展示本周完成度。
                if (!stats.weeklyMode || expanded)
                  _StatBadge(
                    icon: Icons.local_fire_department,
                    label: '连续 ${stats.currentStreak} ${stats.streakUnit}',
                  ),
                // 历史最好成绩只在展开后显示，减少每张卡片重复占位。
                if (expanded)
                  _StatBadge(
                    icon: Icons.emoji_events_outlined,
                    label: '最长 ${stats.longestStreak} ${stats.streakUnit}',
                  ),
                // 累计次数是历史信息，和展开月历一起呈现。
                if (expanded)
                  _StatBadge(
                    icon: Icons.flag_outlined,
                    label: '累计 ${stats.total} 次',
                  ),
                if (stats.weeklyMode)
                  _StatBadge(
                    icon: Icons.date_range,
                    label: '本周 ${stats.weekCompleted}/${stats.weekTarget} 次',
                  ),
                if (item.reminderMinutes != null)
                  _StatBadge(
                    icon: Icons.notifications_outlined,
                    label:
                        '${item.isArchived ? '提醒暂停 ' : '提醒 '}${_timeLabel(item.reminderMinutes!)}',
                  ),
              ],
            ),
            // 有绑定目标 App 时显示其名称（优先保存的名称快照，否则包名）。
            if (item.hasApp && expanded) ...<Widget>[
              const SizedBox(height: 8),
              // 使用保存的名称快照，应用卸载也不会使卡片目标消失。
              Text(
                '目标 App：${item.appName?.trim().isNotEmpty == true ? item.appName! : item.appPackage!}',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
            // 有网址时显示（可长按复制/查看）。
            if (item.isSite && expanded) ...<Widget>[
              const SizedBox(height: 8),
              Text(
                item.url!,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
            const SizedBox(height: 8),
            // 动作条：打卡按钮 + 打开 App + 打开网站（后两者只在非多选且有绑定入口时出现）。
            Wrap(
              spacing: 8,
              runSpacing: 4,
              children: <Widget>[
                // 今日打卡/取消：已归档或多选态不显示。
                if (!multiSelecting && !item.isArchived)
                  FilledButton.tonalIcon(
                    onPressed: busy ? null : onToggleToday,
                    icon: Icon(
                      stats.todaySigned ? Icons.check_circle : Icons.add_task,
                      size: 18,
                    ),
                    label: Text(stats.todaySigned ? '今日已签（可取消）' : '今日打卡'),
                  ),
                // 打开 App：打开的只是入口，不会自动打卡。
                if (!multiSelecting && item.hasApp && onOpenApp != null)
                  TextButton.icon(
                    onPressed: busy ? null : onOpenApp,
                    icon: const Icon(Icons.apps, size: 18),
                    label: const Text('打开 App'),
                  ),
                // 打开网站：已归档仍可打开，但不计入打卡。
                if (!multiSelecting && item.isSite && onOpenSite != null)
                  TextButton.icon(
                    onPressed: busy ? null : () => onOpenSite!(item.url!),
                    icon: const Icon(Icons.open_in_new, size: 18),
                    label: Text(item.isArchived ? '打开网站' : '去网站打卡'),
                  ),
              ],
            ),
            // 绑定 App 时的口径说明：打开不会自动打卡（归档时还不能打卡）。
            if (item.hasApp && expanded)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  item.isArchived
                      ? '打开 App 不改变记录；归档项目仍不能打卡。'
                      : '打开 App 不会自动打卡，完成后请返回手动打卡。',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
          ],
        ),
      ),
    );
  }
}

// 提醒显示不依赖区域格式，24 小时形式可以明确对应存储的分钟数。
String _timeLabel(int minutes) =>
    '${(minutes ~/ 60).toString().padLeft(2, '0')}:${(minutes % 60).toString().padLeft(2, '0')}';

/// 统计小徽标：一个图标加一句短文字（如「连续 7 天」）。
///
/// 用在卡片与详情里做次要信息的补充，视觉上必须轻于主标题，
/// 所以用浅色圆角底配小一号文字，不抢注意力。
class _StatBadge extends StatelessWidget {
  /// 构造：icon 是左侧小图标，label 是要显示的统计文字。
  const _StatBadge({required this.icon, required this.label});

  /// 徽标左侧的图标，用于快速区分统计类型。
  final IconData icon;

  /// 徽标文字（如「连续 7 天」）。
  final String label;

  /// 小徽标布局：浅色圆角底 + 图标 + 文字，宽度随内容收缩。
  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
    decoration: BoxDecoration(
      color: Theme.of(context).colorScheme.surfaceContainerHighest,
      borderRadius: BorderRadius.circular(12),
    ),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Icon(icon, size: 14),
        const SizedBox(width: 4),
        Text(label, style: Theme.of(context).textTheme.labelMedium),
      ],
    ),
  );
}
// #endregion

// #region 选中项目的月历与月统计
/// 紧邻选中卡片的详情；所有日期判断使用日期键，避免 UTC 月历格与本地时区混比。
class CheckinDetail extends StatelessWidget {
  /// 以显式月份与当前日构建详情，避免组件自行获取时间导致口径分裂。
  const CheckinDetail({
    super.key,
    required this.entry,
    required this.today,
    required this.year,
    required this.month,
    required this.busy,
    required this.onShiftMonth,
    required this.onCurrentMonth,
    required this.onToggleDate,
    required this.onHistory,
    required this.onPickDate,
  });

  /// 完整记录用于补签标记，不以日期是否早于今天猜测。
  final CheckinEntry entry;

  /// 页面定时与恢复前台时刷新的当前日期。
  final DateTime today;

  /// 当前展示的公历年。
  final int year;

  /// 当前展示的公历月。
  final int month;

  /// 写入互斥期间禁止变更记录，但仍能阅读月历。
  final bool busy;

  /// 上下月切换，只修改页面日期状态。
  final ValueChanged<int> onShiftMonth;

  /// 返回当前月，避免在很久以前的补签月份迷失。
  final VoidCallback onCurrentMonth;

  /// 页面校验归档/未来日期并处理取消确认。
  final ValueChanged<String> onToggleDate;

  /// 历史单独使用有界 builder 页面，避免无界 Column。
  final VoidCallback onHistory;

  /// 日期选择器可快速定位到创建前的补签日期。
  final VoidCallback onPickDate;

  /// 选中项目的详情区：月历 + 当月统计 + 历史/补签入口。
  ///
  /// 记录先按日期建索引，月历每格只需查一次 Map，不必每次遍历记录列表——
  /// 一个月最多 31 格，逐个线性查找会明显拖慢滚动与点击响应。
  @override
  Widget build(BuildContext context) {
    final ColorScheme colors = Theme.of(context).colorScheme;
    final String todayKey = dateKey(today);
    final Map<String, CheckinRecord> records = <String, CheckinRecord>{
      for (final CheckinRecord record in entry.records) record.date: record,
    };
    final CheckinMonthStats stats = computeMonthStats(
      entry.dates,
      today: today,
      year: year,
      month: month,
      schedule: entry.item.schedule,
      createdAt: entry.item.createdAt,
    );
    // 真补签次数按记录字段和自然月统计，不能将过去普通签到误计成补签。
    final String monthPrefix =
        '${year.toString().padLeft(4, '0')}-${month.toString().padLeft(2, '0')}-';
    // 补签数只按记录里的 isMakeup 标记在「本月」内数，不能把过去的普通签到算进来。
    final int makeupCount = entry.records
        .where(
          (CheckinRecord record) =>
              record.isMakeup && record.date.startsWith(monthPrefix),
        )
        .length;
    final List<DateTime?> cells = calendarCells(year, month);
    // 整块月历：低容器色卡片，统计放在网格上方。
    return Card(
      margin: const EdgeInsets.only(bottom: 16),
      color: colors.surfaceContainerLow,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(
              // 标题：项目名 + 「月历与统计」，说明这是只读视角下的月视图。
              '${entry.item.name} · 月历与统计',
              style: Theme.of(context).textTheme.titleSmall,
            ),
            Row(
              children: <Widget>[
                // 上个月 / 下个月：到 0001-01 或 9999-12 边界时禁用。
                IconButton(
                  tooltip: '上个月',
                  onPressed: year <= 1 && month == 1
                      ? null
                      : () => onShiftMonth(-1),
                  icon: const Icon(Icons.chevron_left),
                ),
                Expanded(child: Center(child: Text('$year 年 $month 月'))),
                IconButton(
                  tooltip: '下个月',
                  onPressed: year >= 9999 && month == 12
                      ? null
                      : () => onShiftMonth(1),
                  icon: const Icon(Icons.chevron_right),
                ),
              ],
            ),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: <Widget>[
                // 本月统计：打卡次数、补签数、目标完成数、完成率。
                _StatBadge(
                  icon: Icons.check_circle_outline,
                  label: '自然月打卡 ${stats.signedCount} 次',
                ),
                _StatBadge(icon: Icons.history, label: '其中补签 $makeupCount 次'),
                _StatBadge(
                  icon: Icons.track_changes,
                  label: '目标完成 ${stats.completed}/${stats.target}',
                ),
                _StatBadge(
                  icon: Icons.pie_chart_outline,
                  label:
                      '完成率 ${(stats.completionRate * 100).toStringAsFixed(0)}%',
                ),
                // 一键跳回当前月份（上下月箭头在上面的标题行）。
                TextButton(
                  onPressed: onCurrentMonth,
                  child: const Text('返回本月'),
                ),
              ],
            ),
            // 口径说明：两种周期模式的目标计算规则不同，分别给出文案。
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Text(
                stats.weeklyMode
                    ? '周一落在本月的整周归本月（含跨月）；每周完成数按目标封顶，本周使用完整目标。'
                    : '目标从创建日与最早打卡日的较早者开始；每天／指定日的月目标只计算截至今天的应签日。',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
            // 星期表头：一到日七列，与下面的日期网格对齐。
            Row(
              children: <Widget>[
                for (final String label in const <String>[
                  '一',
                  '二',
                  '三',
                  '四',
                  '五',
                  '六',
                  '日',
                ])
                  Expanded(child: Center(child: Text(label))),
              ],
            ),
            const SizedBox(height: 4),
            // 日期网格：每格按签到状态着色，可点则打卡/取消（归档、未来日期不可点）。
            GridView.builder(
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 7,
              ),
              itemCount: cells.length,
              itemBuilder: (BuildContext context, int index) {
                final DateTime? day = cells[index];
                // 月初/月末的空位不渲染内容，只占位保持七列对齐。
                if (day == null) return const SizedBox.shrink();
                final String key = dateKey(day);
                final CheckinRecord? record = records[key];
                // 派生这格的状态：是否未来、是否补签、是否已签、是否今天、是否应签。
                final bool future = key.compareTo(todayKey) > 0;
                final bool makeup = record?.isMakeup == true;
                final bool signed = record != null;
                final bool isToday = key == todayKey;
                final bool due = entry.item.schedule.isDue(day);
                // 归档、忙碌或未来日期都不可点：禁止基于这些状态写记录。
                final bool enabled = !busy && !entry.item.isArchived && !future;
                // 底色：已签用主色实心（补签用浅容器色），未签用高容器色。
                final Color fill = signed
                    ? (makeup ? colors.primaryContainer : colors.primary)
                    : colors.surfaceContainerHighest;
                final Color textColor = signed
                    ? (makeup ? colors.onPrimaryContainer : colors.onPrimary)
                    : future
                    ? colors.outline
                    : colors.onSurface;
                // 文字色：已签用底色上的对比色，未来日期用弱化色，其余普通色。
                // 语义标签区分真实补签与普通签到，归档记录仍有完整可读信息。
                return Semantics(
                  button: enabled,
                  label:
                      '$key，${signed ? (makeup ? '补签' : '已签') : (future ? '未来日期' : (due ? '应签未签' : '非应签日'))}',
                  child: Tooltip(
                    message:
                        '$key · ${signed ? (makeup ? '补签记录' : '正常签到') : (due ? '应签日' : '非应签日')}',
                    child: InkWell(
                      onTap: enabled ? () => onToggleDate(key) : null,
                      borderRadius: BorderRadius.circular(8),
                      child: Container(
                        // 未来日期整体用最淡底色；今天与补签额外加主色描边。
                        margin: const EdgeInsets.all(2),
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color: future ? colors.surface : fill,
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                            color: isToday || makeup
                                ? colors.primary
                                : Colors.transparent,
                            width: isToday ? 2 : 1,
                          ),
                        ),
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: <Widget>[
                            // 日期数字：今天加粗突出。
                            Text(
                              '${day.day}',
                              style: TextStyle(
                                color: textColor,
                                fontWeight: isToday ? FontWeight.bold : null,
                              ),
                            ),
                            // 补签格额外标注「补」，与正常打卡在视觉上区分。
                            if (makeup)
                              Text(
                                '补',
                                style: TextStyle(
                                  fontSize: 10,
                                  color: textColor,
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
            const SizedBox(height: 8),
            // 图例：告诉用户实心/描边/加粗各代表什么状态。
            const Text(
              '实心：正常打卡 · 浅色描边及“补”：真实补签 · 今日加粗描边',
              style: TextStyle(fontSize: 12),
            ),
            // 归档项目只读：说明恢复后才能打卡、补签或取消。
            if (entry.item.isArchived)
              const Padding(
                padding: EdgeInsets.only(top: 8),
                child: Text('归档期间只能查看记录；恢复后才可打卡、补签或取消。'),
              ),
            // 底部入口：查看历史（带条数）与选择补签日期（归档时隐藏）。
            Wrap(
              spacing: 8,
              children: <Widget>[
                TextButton.icon(
                  onPressed: onHistory,
                  icon: const Icon(Icons.history),
                  label: Text('历史记录（${entry.records.length}）'),
                ),
                if (!entry.item.isArchived)
                  TextButton.icon(
                    onPressed: busy ? null : onPickDate,
                    icon: const Icon(Icons.event),
                    label: const Text('选择补签日期'),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
// #endregion

// #region 历史记录：单项目查询与筛后分页
/// 历史页以单项目的记录快照查找日期或备注；归档时传 null 禁止写入。
class CheckinHistoryPage extends StatefulWidget {
  /// 以记录快照启动历史页，取消与备注都由显式回调控制，归档不能绕过只读边界。
  const CheckinHistoryPage({
    super.key,
    required this.entry,
    this.onCancel,
    this.onSaveNote,
  });

  /// 初始项目与记录快照，按日期倒序浏览。
  final CheckinEntry entry;

  /// 返回 true 才代表取消成功；确认、写入和页面刷新由父页面统一处理。
  final Future<bool> Function(CheckinRecord record)? onCancel;

  /// 返回 true 表示备注已提交；事务失败留在编辑弹窗，取消不调用此回调。
  final Future<bool> Function(CheckinRecord record, String note)? onSaveNote;

  /// 创建历史页状态；记录副本、搜索词与分页上限都活在下面那个 State 里。
  @override
  State<CheckinHistoryPage> createState() => _CheckinHistoryPageState();
}

/// 单条项目的历史页：按日期倒序列出全部打卡记录，可搜索、只看补签、取消与改备注。
///
/// 分页只限制**构建行数**，不限制可搜索范围：
/// 记录全量保存在内存里供筛选，翻页只是让首屏更快。
class _CheckinHistoryPageState extends State<CheckinHistoryPage> {
  // 单项目完整副本供筛选使用，分页上限只限制构建行数，不阻止搜索较早记录。
  static const int _batchSize = 100;
  // 全量记录副本（按日期倒序）与搜索输入。
  late final List<CheckinRecord> _records;
  final TextEditingController _query = TextEditingController();
  // 当前要构建的记录条数上限，每次「加载更多」增加一批。
  int _limit = _batchSize;
  // 是否只看补签记录。
  bool _makeupOnly = false;
  // 是否有写操作在进行，用于禁用重复点击。
  bool _working = false;
  // 打卡记录照片：recordId → 照片索引（未加载或没有照片时不存在）。
  Map<int, CheckinPhoto> _photos = <int, CheckinPhoto>{};

  /// 首帧前按日期倒序整理记录副本。
  @override
  void initState() {
    super.initState();
    _records = List<CheckinRecord>.of(widget.entry.records)
      ..sort((CheckinRecord a, CheckinRecord b) => b.date.compareTo(a.date));
    unawaited(_loadPhotos());
  }

  /// 读取全部打卡照片索引；读取失败保持空映射，不影响历史列表与备注。
  Future<void> _loadPhotos() async {
    try {
      final Map<int, CheckinPhoto> photos = await CheckinPhotoService.loadAll();
      // 读取期间页面可能已关闭，此时不再更新 State。
      if (mounted) setState(() => _photos = photos);
    } catch (_) {
      // 照片加载失败只影响缩略图，不阻断打卡历史显示。
    }
  }

  /// 释放搜索控制器；它由本 State 创建，必须自己释放。
  @override
  void dispose() {
    _query.dispose();
    super.dispose();
  }

  // 确认提交后才按记录 ID 移除，保留筛选条件并从剩余完整历史重新计算。
  Future<void> _cancel(CheckinRecord record) async {
    if (_working || widget.onCancel == null) return;
    setState(() => _working = true);
    try {
      final bool success = await widget.onCancel!(record);
      if (mounted && success) {
        // 取消打卡成功且页面还在：从本地列表移除这条记录，失败则保留供重试。
        setState(
          () => _records.removeWhere(
            (CheckinRecord candidate) => candidate.id == record.id,
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  // 弹窗与提交共用本页锁，成功才更新展示副本，不通过取消再签到修改备注。
  Future<void> _editNote(CheckinRecord record) async {
    final save = widget.onSaveNote;
    if (_working || save == null) return;
    setState(() => _working = true);
    try {
      final String? note = await showDialog<String>(
        context: context,
        barrierDismissible: false,
        builder: (_) => _CheckinRecordNoteEditor(
          record: record,
          onSave: (note) => save(record, note),
        ),
      );
      if (!mounted || note == null) return;
      setState(() {
        final index = _records.indexWhere((entry) => entry.id == record.id);
        if (index >= 0) _records[index] = record.withNote(note);
      });
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  /// 轻提示；页面已销毁时不再使用失效的 context。
  void _message(String text) {
    // 页面已卸载时不访问 ScaffoldMessenger。
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  /// 只读预览已保存的打卡照片（点击缩略图触发）。
  Future<void> _viewPhoto(CheckinPhoto photo) => showDialog<void>(
    context: context,
    builder: (BuildContext dialogContext) => Dialog(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          // 原图按比例缩放，超出屏幕时可滚动查看；不修改任何照片文件。
          Flexible(
            child: SingleChildScrollView(
              child: Image.file(
                File(photo.filePath),
                fit: BoxFit.contain,
                // 解码失败时给出提示而不是错误图标撑破布局。
                errorBuilder: (_, _, _) => const Padding(
                  padding: EdgeInsets.all(24),
                  child: Text('照片文件无法读取'),
                ),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(8),
            child: TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: const Text('关闭'),
            ),
          ),
        ],
      ),
    ),
  );

  /// 添加或更换某条打卡的照片：成功才更新本页照片映射。
  Future<void> _pickPhoto(CheckinRecord record) async {
    // 正在写入或只读（归档）时不能编辑照片。
    if (_working || widget.onSaveNote == null) return;
    setState(() => _working = true);
    try {
      final CheckinPhoto? photo = await CheckinPhotoService.pickAndSave(record.id);
      // 用户取消选择时不改变已有照片。
      if (photo != null && mounted) {
        setState(() => _photos[record.id] = photo);
        _message('打卡照片已保存到应用私有目录');
      }
    } catch (error) {
      // 选择/保存失败时保留原照片索引并提示原因。
      _message('保存打卡照片失败：$error');
    } finally {
      // 无论成功失败都释放操作锁。
      if (mounted) setState(() => _working = false);
    }
  }

  /// 删除某条打卡的照片：先确认，再删索引与文件。
  Future<void> _removePhoto(CheckinRecord record) async {
    // 正在写入或只读时不能删除照片。
    if (_working || widget.onSaveNote == null) return;
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: const Text('删除这条打卡照片？'),
        content: const Text('照片副本与索引会一起删除，不可恢复；打卡记录与备注不受影响。'),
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
    // 用户取消时保留照片不变。
    if (confirmed != true || !mounted) return;
    setState(() => _working = true);
    try {
      await CheckinPhotoService.remove(record.id);
      if (mounted) {
        setState(() => _photos.remove(record.id));
        _message('已删除打卡照片');
      }
    } catch (error) {
      // 删除失败时提示原因，保留原照片索引。
      _message('删除打卡照片失败：$error');
    } finally {
      // 无论成功失败都释放操作锁。
      if (mounted) setState(() => _working = false);
    }
  }

  /// 照片操作入口：没有照片时直接选择；有照片时弹出预览与更换/删除选项。
  Future<void> _editPhoto(CheckinRecord record) async {
    final CheckinPhoto? photo = _photos[record.id];
    // 没有照片：可编辑时直接选择图片。
    if (photo == null) {
      await _pickPhoto(record);
      return;
    }
    final String? action = await showDialog<String>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: const Text('打卡照片'),
        content: SizedBox(
          width: 300,
          child: Image.file(
            File(photo.filePath),
            fit: BoxFit.contain,
            // 文件损坏时提示，不让对话框因异常崩溃。
            errorBuilder: (_, _, _) => const Text('照片文件无法读取'),
          ),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('关闭'),
          ),
          // 只有可编辑（非归档）时才提供更换与删除。
          if (widget.onSaveNote != null) ...<Widget>[
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop('remove'),
              child: const Text('删除'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop('replace'),
              child: const Text('更换照片'),
            ),
          ],
        ],
      ),
    );
    // 关闭对话框时不做任何修改。
    if (action == null || !mounted) return;
    // 选择更换时重新选图并替换旧文件；选择删除时走确认流程。
    if (action == 'replace') {
      await _pickPhoto(record);
    } else if (action == 'remove') {
      await _removePhoto(record);
    }
  }

  // 查询或补签开关变化时回到首批；不更改记录、日期或曾经保存的备注。
  Widget _buildHistoryFilters(int matchCount) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        // 搜索框：按日期（yyyy-MM-dd）或备注关键词匹配；改动即回到第一批结果。
        TextField(
          controller: _query,
          enabled: !_working,
          textInputAction: TextInputAction.search,
          onChanged: (_) => setState(() => _limit = _batchSize),
          decoration: InputDecoration(
            labelText: '查找打卡历史',
            hintText: '日期（年-月-日）或备注关键词',
            prefixIcon: const Icon(Icons.search),
            suffixIcon: _query.text.isEmpty
                ? null
                : IconButton(
                    tooltip: '清空查询',
                    onPressed: _working
                        ? null
                        : () => setState(() {
                            _query.clear();
                            _limit = _batchSize;
                          }),
                    icon: const Icon(Icons.clear),
                  ),
          ),
        ),
        const SizedBox(height: 8),
        // 筛选行：「只看补签」开关 + 当前匹配数 / 总数（让用户知道筛选影响面）。
        Wrap(
          spacing: 12,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: <Widget>[
            // 开关切换同样重置分页，保证看到的是最新条件下的第一批。
            FilterChip(
              label: const Text('只看补签'),
              selected: _makeupOnly,
              onSelected: _working
                  ? null
                  : (bool value) => setState(() {
                      _makeupOnly = value;
                      _limit = _batchSize;
                    }),
            ),
            // 匹配条数 / 全部条数：搜索早期记录也不受分页影响。
            Text('匹配 $matchCount / 全部 ${_records.length} 条'),
          ],
        ),
      ],
    ),
  );

  /// 历史页布局：搜索与筛选条 + 记录列表 + 加载更多。
  ///
  /// 筛选在**全量副本**上做，分页只控制构建条数：
  /// 这样用户搜索早期记录时不会因为「还没加载到那么早」而搜不到。
  @override
  Widget build(BuildContext context) {
    final String query = _query.text.trim();
    final List<CheckinRecord> matches = _records
        .where((CheckinRecord record) {
          return matchesCheckinHistory(
            date: record.date,
            note: record.note,
            isMakeup: record.isMakeup,
            query: query,
            makeupOnly: _makeupOnly,
          );
        })
        .toList(growable: false);
    final int count = matches.length < _limit ? matches.length : _limit;
    final bool more = count < matches.length;
    return Scaffold(
      appBar: AppBar(title: Text('${widget.entry.item.name} · 历史')),
      // 查询与结果用一个滚动视口，键盘弹出时输入框仍可滚动；先筛全量再分批构建。
      body: ListView.builder(
        keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
        itemCount: count + 2,
        itemBuilder: (BuildContext context, int index) {
          if (index == 0) return _buildHistoryFilters(matches.length);
          if (index == count + 1) {
            return Padding(
              padding: const EdgeInsets.all(16),
              child: more
                  ? OutlinedButton(
                      onPressed: _working
                          ? null
                          : () => setState(() => _limit += _batchSize),
                      child: const Text('再显示 $_batchSize 条'),
                    )
                  : Text(
                      matches.isEmpty
                          ? (_records.isEmpty ? '暂无打卡记录' : '没有符合条件的打卡记录')
                          : (widget.onCancel == null
                                ? '归档记录仅供查看'
                                : '点击一条记录，经确认后可取消打卡'),
                      textAlign: TextAlign.center,
                    ),
            );
          }
          final CheckinRecord record = matches[index - 1];
          final DateTime signedAt = record.signedAt.toLocal();
          return ListTile(
            enabled: !_working,
            leading: Icon(
              record.isMakeup ? Icons.history : Icons.check_circle_outline,
            ),
            title: Text('${record.date} · ${record.isMakeup ? '补签' : '正常签到'}'),
            subtitle: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  '记录于 ${dateKey(signedAt)} ${signedAt.hour.toString().padLeft(2, '0')}:${signedAt.minute.toString().padLeft(2, '0')}',
                ),
                // 纯文本直接显示，不解析 Markdown 或链接，归档备注同样可完整查看。
                if (record.note.isNotEmpty) ...<Widget>[
                  const SizedBox(height: 4),
                  Text(record.note),
                ],
                // 已保存的打卡照片缩略图；点击可只读预览大图。
                if (_photos[record.id] != null) ...<Widget>[
                  const SizedBox(height: 6),
                  GestureDetector(
                    onTap: () => unawaited(_viewPhoto(_photos[record.id]!)),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(6),
                      child: Image.file(
                        File(_photos[record.id]!.filePath),
                        height: 110,
                        fit: BoxFit.cover,
                        // 文件损坏时显示提示，不阻断历史列表。
                        errorBuilder: (_, _, _) => const SizedBox(
                          height: 40,
                          child: Center(child: Text('照片文件无法读取')),
                        ),
                      ),
                    ),
                  ),
                ],
              ],
            ),
            trailing: widget.onCancel == null && widget.onSaveNote == null
                ? null
                : Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      // 可编辑（非归档）时提供添加/更换/删除打卡照片入口。
                      if (widget.onSaveNote != null)
                        IconButton(
                          tooltip: _photos[record.id] == null
                              ? '添加打卡照片'
                              : '查看或更换打卡照片',
                          onPressed: _working ? null : () => _editPhoto(record),
                          icon: Icon(
                            _photos[record.id] == null
                                ? Icons.add_a_photo_outlined
                                : Icons.photo_library_outlined,
                            size: 20,
                          ),
                        ),
                      if (widget.onSaveNote != null)
                        IconButton(
                          tooltip: '编辑本次备注',
                          onPressed: _working ? null : () => _editNote(record),
                          icon: const Icon(Icons.edit_note),
                        ),
                      if (widget.onCancel != null)
                        IconButton(
                          tooltip: '取消本次打卡及备注',
                          onPressed: _working ? null : () => _cancel(record),
                          icon: const Icon(Icons.undo),
                        ),
                    ],
                  ),
            onTap: widget.onCancel == null || _working
                ? null
                : () => _cancel(record),
          );
        },
      ),
    );
  }
}
// #endregion

// #region 单次备注编辑：提交成功才退出，失败保留输入
// 私有表单只收集纯文本，事务回调由父页提供，不直接打开数据库或改变签到状态。
class _CheckinRecordNoteEditor extends StatefulWidget {
  /// 构造：record 是要编辑备注的那次打卡，onSave 由父页提供事务回调。
  const _CheckinRecordNoteEditor({required this.record, required this.onSave});

  /// 目标打卡记录，用于预填原备注与显示日期。
  final CheckinRecord record;

  /// 保存回调：返回 true 表示已提交成功，由父页负责真正的写库与刷新。
  final Future<bool> Function(String note) onSave;

  /// 创建备注编辑状态；文本输入与保存状态都活在下面那个 State 里。
  @override
  State<_CheckinRecordNoteEditor> createState() =>
      _CheckinRecordNoteEditorState();
}

/// 打卡备注编辑弹窗的状态：输入、保存中与错误提示。
///
/// 刻意**不截断**粘贴内容：超限或保存失败时保留用户全部输入，
/// 让他能自己删减后重试，而不是被系统悄悄截掉一段。
class _CheckinRecordNoteEditorState extends State<_CheckinRecordNoteEditor> {
  // 备注输入控制器与保存状态。
  late final TextEditingController _text;
  bool _saving = false;
  String? _error;

  /// 首帧前用原备注预填输入框。
  @override
  void initState() {
    super.initState();
    _text = TextEditingController(text: widget.record.note);
  }

  /// 释放输入控制器；它由本 State 创建，必须自己释放。
  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  // 不截断粘贴内容，超限或事务失败保留全部输入，用户可以修改后重试。
  /// 保存备注：长度校验 → 提交 → 成功关闭 / 失败留窗。
  ///
  /// 校验失败与提交失败都不关闭弹窗，也都不清空输入，
  /// 让用户能在原有内容上直接修改。
  Future<void> _save() async {
    // 正在保存时不重复提交。
    if (_saving) return;
    String note;
    try {
      // 长度校验交给 domain 层，错误信息直接显示。
      note = validateCheckinRecordNote(_text.text);
    } on ArgumentError catch (error) {
      setState(() => _error = error.message.toString());
      return;
    }
    // 提交前锁住界面并清掉旧错误，避免连点重复保存或沿用上次提示。
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final success = await widget.onSave(note);
      if (!mounted) return;
      if (success) {
        Navigator.of(context).pop(note);
      } else {
        setState(() => _error = '备注未保存，输入已保留；请查看提示后重试或返回刷新。');
      }
    } catch (error) {
      // 提交抛错也要保留输入并解锁，否则弹窗会卡在「保存中」。
      if (mounted) setState(() => _error = '保存备注失败：$error');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  /// 弹窗布局：标题 + 多行输入 + 字数统计 + 取消/保存。
  ///
  /// 保存进行中用 PopScope 拦住返回：避免写入途中关掉弹窗导致状态不明。
  @override
  Widget build(BuildContext context) {
    final count = _text.text.runes.length;
    return PopScope(
      canPop: !_saving,
      child: AlertDialog(
        title: Text('${widget.record.date} · 打卡备注'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              // 备注输入：按 Unicode 码点计数（与上限口径一致），输入即清掉旧错误。
              TextField(
                controller: _text,
                enabled: !_saving,
                autofocus: true,
                minLines: 3,
                maxLines: 8,
                onChanged: (_) => setState(() => _error = null),
                decoration: InputDecoration(
                  labelText: '本次备注（可留空）',
                  helperText: '纯文本；最多 $kCheckinRecordNoteLimit 字',
                  counterText: '$count / $kCheckinRecordNoteLimit 字',
                  errorText:
                      _error ??
                      (count > kCheckinRecordNoteLimit ? '备注超过字数上限' : null),
                  border: const OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 12),
              // 口径说明：只改备注，不动日期/时刻/补签标记；取消打卡会删备注。
              const Text('只修改备注，不改变打卡日期、记录时刻、补签标记或统计。取消本次打卡会一同删除备注。'),
              // 保存中：进度条提示，同时按钮会被禁用。
              if (_saving) ...<Widget>[
                const SizedBox(height: 12),
                const LinearProgressIndicator(),
              ],
            ],
          ),
        ),
        actions: <Widget>[
          // 取消：不写任何修改。
          TextButton(
            onPressed: _saving ? null : () => Navigator.of(context).pop(),
            child: const Text('取消'),
          ),
          // 保存：超字数或保存中时禁用。
          FilledButton(
            onPressed: _saving || count > kCheckinRecordNoteLimit
                ? null
                : _save,
            child: const Text('保存备注'),
          ),
        ],
      ),
    );
  }
}
// #endregion

// #region 独立排序：置顶与普通各自操作
/// 排序结果保留两组 id 列表，仓库按同归档、同置顶组保存，不跨组拖动。
class CheckinSortResult {
  /// 两组结果分别持久化，避免把置顶与普通跨组移动误当作排序。
  const CheckinSortResult({required this.pinnedIds, required this.normalIds});

  /// 置顶组的完整新顺序。
  final List<int> pinnedIds;

  /// 普通组的完整新顺序。
  final List<int> normalIds;
}

/// 独立排序页只维护本地副本；退出或取消不写库，保存才把结果交给页面。
class CheckinSortPage extends StatefulWidget {
  /// 接收完整同归档状态的项目，只操作本地副本，退出不写库。
  const CheckinSortPage({super.key, required this.items});

  /// 页面提供同一归档状态的全部项目，不受搜索或今日筛选截断。
  final List<CheckinItem> items;

  /// 创建排序页状态；两组本地副本都活在下面那个 State 里。
  @override
  State<CheckinSortPage> createState() => _CheckinSortPageState();
}

/// 排序页的状态：只维护两份本地副本，退出即丢弃。
///
/// 为什么用本地副本而不是直接改仓库快照：
/// 这样「取消返回」是真正的零副作用，不会出现「点进去看看顺序就变了」。
class _CheckinSortPageState extends State<CheckinSortPage> {
  // 两份本地分组不直接改仓库快照，用户取消能真正做到不落盘。
  late final List<CheckinItem> _pinned;
  late final List<CheckinItem> _normal;
  bool _showPinned = true;

  /// 首帧前把项目拆成「置顶」「普通」两组，并默认先显示非空的那组。
  @override
  void initState() {
    super.initState();
    _pinned = widget.items.where((CheckinItem item) => item.isPinned).toList();
    _normal = widget.items.where((CheckinItem item) => !item.isPinned).toList();
    _showPinned = _pinned.isNotEmpty;
  }

  /// 拖动排序：把条目从旧位置移到新位置。
  ///
  /// 新的 onReorderItem 已经按「移除后」的位置修正过下标，
  /// 所以这里直接用，不再手工减一（老 API 才需要减一）。
  void _reorder(int oldIndex, int newIndex) {
    final List<CheckinItem> group = _showPinned ? _pinned : _normal;
    setState(() {
      // 新 onReorderItem 已把目标下标按移除后位置修正，不再手工减一。
      group.insert(newIndex, group.removeAt(oldIndex));
    });
  }

  /// 排序页布局：置顶/普通切换 + 可拖动列表 + 保存。
  ///
  /// 保存按钮把两组的完整 ID 顺序交给上一页，由上一页负责落库；
  /// 本页不直接写数据库，保持「取消不落盘」的语义。
  @override
  Widget build(BuildContext context) {
    final List<CheckinItem> group = _showPinned ? _pinned : _normal;
    return Scaffold(
      appBar: AppBar(
        title: const Text('调整项目顺序'),
        actions: <Widget>[
          // 保存：回传两组各自的完整 ID 顺序，由上一页落库（本页不直接写库）。
          TextButton(
            onPressed: () => Navigator.pop(
              context,
              CheckinSortResult(
                pinnedIds: _pinned.map((CheckinItem item) => item.id).toList(),
                normalIds: _normal.map((CheckinItem item) => item.id).toList(),
              ),
            ),
            child: const Text('保存'),
          ),
        ],
      ),
      body: Column(
        children: <Widget>[
          // 置顶 / 普通切换：两组分开排序，互不混合。
          Padding(
            padding: const EdgeInsets.all(12),
            child: SegmentedButton<bool>(
              segments: const <ButtonSegment<bool>>[
                ButtonSegment(
                  value: true,
                  icon: Icon(Icons.push_pin),
                  label: Text('置顶项目'),
                ),
                ButtonSegment(
                  value: false,
                  icon: Icon(Icons.list),
                  label: Text('普通项目'),
                ),
              ],
              selected: <bool>{_showPinned},
              onSelectionChanged: (Set<bool> selected) =>
                  setState(() => _showPinned = selected.first),
            ),
          ),
          // 操作提示：拖右侧手柄排序，返回/取消不保存。
          const Padding(
            padding: EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: Text('拖动右侧手柄排序，两组各自排序；返回或取消不保存。'),
          ),
          Expanded(
            // 两状态：该组没有项目 / 可拖动列表（每行右侧一个拖动手柄）。
            child: group.isEmpty
                ? const Center(child: Text('此组没有项目'))
                : ReorderableListView.builder(
                    buildDefaultDragHandles: false,
                    itemCount: group.length,
                    // 拖动结束统一交给 _reorder，只改当前组。
                    onReorderItem: _reorder,
                    itemBuilder: (BuildContext context, int index) => ListTile(
                      // key 用项目 ID：重排后不会错配成别的项目。
                      key: ValueKey<int>(group[index].id),
                      title: Text(group[index].name),
                      // 只用右侧手柄启动拖动，点整行不会误触排序。
                      trailing: ReorderableDragStartListener(
                        index: index,
                        child: const Padding(
                          padding: EdgeInsets.all(12),
                          child: Icon(Icons.drag_handle),
                        ),
                      ),
                    ),
                  ),
          ),
          SafeArea(
            top: false,
            // 底部取消：不回传结果（pop 无参数），上一页据此保留原顺序。
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('取消，不保存'),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
// #endregion
