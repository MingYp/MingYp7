// ─────────────────────────────────────────────────────────────
// 文件：lib/features/timer/huangli_card.dart
// 职责：在日历页所选日期详情里展示黄历卡片（宜忌、冲煞、值神、建除、纳音、神煞、彭祖百忌、胎神等）。
// 对外入口：HuangliCard。
// 取舍：只读展示 huangli_domain 的纯计算结果，不新增存储、不设置提醒；
//       超出支持年份时返回空盒，不重复显示「超出范围」提示（农历行同样隐藏）。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import '../lunar/huangli_domain.dart';

// #region 黄历卡片
/// 选中日期的黄历信息卡片；只读展示，不修改日期或闹钟计划。
class HuangliCard extends StatelessWidget {
  /// 构造：传入要展示黄历的公历日期，内部按年月日归一化计算。
  const HuangliCard({super.key, required this.date});

  /// 要展示黄历的日期，时分秒不参与计算。
  final DateTime date;

  /// 构建卡片：标题与值神徽标、干支纳音、宜忌两行、其余逐项信息与底部说明。
  @override
  Widget build(BuildContext context) {
    // 先做纯计算；超出 1900–2100 或异常时返回 null，直接不占布局空间。
    final HuangliInfo? info = huangliOf(date);
    if (info == null) return const SizedBox.shrink();
    final ThemeData theme = Theme.of(context);
    final ColorScheme colors = theme.colorScheme;
    // 黄道日与黑道日用不同颜色区分吉凶，但徽标文字同时写明类别，不只依赖颜色传达。
    final bool isAuspicious = info.tianShenType == '黄道';
    final Color badgeColor =
        isAuspicious ? Colors.green.shade700 : Colors.deepOrange.shade700;
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(top: 6, bottom: 8),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: colors.surfaceContainerLow,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: colors.outlineVariant),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          // 标题行：左边是「黄历」标识，右边是值神与黄道/黑道徽标。
          Row(
            children: <Widget>[
              Icon(Icons.menu_book_outlined, size: 16, color: colors.primary),
              const SizedBox(width: 6),
              Text('黄历', style: theme.textTheme.titleSmall),
              const Spacer(),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: badgeColor,
                  borderRadius: BorderRadius.circular(4),
                ),
                child: Text(
                  '${info.tianShen} · ${info.tianShenType}日',
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          // 干支纳音一行：年柱（生肖）、月柱、日柱与日柱纳音，是传统黄历的日期身份。
          Text(
            '${info.yearGanZhi}年（${info.zodiac}） '
            '${info.monthGanZhi}月 ${info.dayGanZhi}日 · 纳音${info.naYin}',
            style: theme.textTheme.bodySmall?.copyWith(
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 6),
          // 宜与忌分行展示：宜用绿色徽标、忌用红色徽标，空列表由子部件显示占位横线。
          _YiJiRow(
            label: '宜',
            items: info.yi,
            color: Colors.green.shade700,
          ),
          const SizedBox(height: 4),
          _YiJiRow(
            label: '忌',
            items: info.ji,
            color: Colors.red.shade700,
          ),
          const SizedBox(height: 6),
          // 逐项明细：每行一个主题，信息较多仍保持紧凑，窄屏可随文本自动换行。
          _DetailLine(label: '冲煞', value: info.chongSha),
          _DetailLine(
            label: '建除星宿',
            value: '${info.zhiXing}日 · 星宿${info.xiu}（${info.xiuLuck}）',
          ),
          _DetailLine(
            label: '方位',
            value: '财神 ${info.caiShen} · 喜神 ${info.xiShen} · 福神 ${info.fuShen}',
          ),
          _DetailLine(
            label: '吉神宜趋',
            value: info.jiShen.isEmpty ? '无' : info.jiShen.join('、'),
          ),
          _DetailLine(
            label: '凶煞宜忌',
            value: info.xiongSha.isEmpty ? '无' : info.xiongSha.join('、'),
          ),
          _DetailLine(label: '彭祖百忌', value: info.pengZu),
          _DetailLine(label: '胎神占方', value: info.taiShen),
          const SizedBox(height: 4),
          // 免责说明：提醒用户这是传统民俗推算结果，不构成现实决策依据。
          Text(
            '按传统历法离线推算，仅供民俗参考。',
            style: theme.textTheme.bodySmall?.copyWith(
              color: colors.onSurfaceVariant,
              fontSize: 10.5,
            ),
          ),
        ],
      ),
    );
  }
}
// #endregion

// #region 卡片内部小部件
/// 「宜/忌」单行：左侧色块标签，右侧以空格连接全部事项，空列表显示「—」。
class _YiJiRow extends StatelessWidget {
  /// 构造：传入标签文字、事项列表与标签底色。
  const _YiJiRow({
    required this.label,
    required this.items,
    required this.color,
  });

  /// 标签文字：「宜」或「忌」。
  final String label;

  /// 当天的宜或忌事项列表。
  final List<String> items;

  /// 标签色块颜色，用于区分宜与忌。
  final Color color;

  /// 布局：固定宽度的色块标签 + 可换行的多事项文本。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Container(
          width: 24,
          padding: const EdgeInsets.symmetric(vertical: 2),
          decoration: BoxDecoration(
            color: color,
            borderRadius: BorderRadius.circular(4),
          ),
          child: Center(
            child: Text(
              label,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 12,
                fontWeight: FontWeight.w700,
                height: 1.1,
              ),
            ),
          ),
        ),
        const SizedBox(width: 6),
        Expanded(
          child: Text(
            // 列表为空时用横线占位，避免这一行塌陷或显示成空白标签。
            items.isEmpty ? '—' : items.join(' '),
            style: theme.textTheme.bodySmall?.copyWith(height: 1.35),
          ),
        ),
      ],
    );
  }
}

/// 「标签：内容」一行的通用明细，标签加粗、内容后续自动换行。
class _DetailLine extends StatelessWidget {
  /// 构造：传入加粗标签与对应内容。
  const _DetailLine({required this.label, required this.value});

  /// 明细的主题名，例如「冲煞」。
  final String label;

  /// 该主题的具体内容，由调用方保证非空字符串或「无」。
  final String value;

  /// 用 Text.rich 把标签和内容放在同一段落，换行时第二行仍从左侧对齐。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 2),
      child: Text.rich(
        TextSpan(
          children: <InlineSpan>[
            TextSpan(
              text: '$label：',
              style: const TextStyle(fontWeight: FontWeight.w600),
            ),
            TextSpan(text: value),
          ],
        ),
        style: theme.textTheme.bodySmall?.copyWith(height: 1.35),
      ),
    );
  }
}
// #endregion
