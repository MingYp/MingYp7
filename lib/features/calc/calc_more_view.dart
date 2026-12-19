// ─────────────────────────────────────────────────────────────
// 文件：lib/features/calc/calc_more_view.dart
// 职责：计算分页的「更多」工具目录：按用途列出扩展计算工具并进入各自页面。
// 对外入口：CalcMoreView。
// 取舍：工具目录只做导航，不持有业务状态；每个工具页自己管理输入与持久化，
//       这样目录列表不会被某个工具的大表单拖慢，也便于后续继续添加工具。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import 'calc_base_page.dart';
import 'calc_bits_page.dart';
import 'calc_bmi_page.dart';
import 'calc_char_page.dart';
import 'calc_color_page.dart';
import 'calc_date_page.dart';
import 'calc_exchange_page.dart';
import 'calc_gpa_page.dart';
import 'calc_interest_page.dart';
import 'calc_json_page.dart';
import 'calc_kinship_page.dart';
import 'calc_piecework_page.dart';
import 'calc_pricing_page.dart';
import 'calc_regex_page.dart';
import 'calc_rmb_page.dart';
import 'calc_text_codec_page.dart';
import 'calc_timestamp_page.dart';
import 'calc_wage_page.dart';

// #region 目录数据
/// 一个扩展工具入口：标题、说明、图标与页面构建函数。
class _ToolEntry {
  /// 构造：目录只保存构建函数，点开时才创建对应页面。
  const _ToolEntry({
    required this.title,
    required this.subtitle,
    required this.icon,
    required this.builder,
  });

  /// 列表主标题，例如「工资计算」。
  final String title;

  /// 一句话说明工具能做什么，帮助用户快速选择。
  final String subtitle;

  /// 列表左侧图标。
  final IconData icon;

  /// 点开时创建工具页面的函数。
  final Widget Function() builder;
}

/// 一组同用途的工具入口：分组标题 + 入口列表。
class _ToolSection {
  /// 构造：分组标题与入口列表都必填。
  const _ToolSection({required this.title, required this.entries});

  /// 分组标题，例如「金融与工资」。
  final String title;

  /// 分组内的工具入口，按展示顺序排列。
  final List<_ToolEntry> entries;
}

// 全部分组与入口集中声明；新增工具时只需在这里追加一项并新建对应页面。
const List<_ToolSection> _toolSections = <_ToolSection>[
  _ToolSection(
    title: '金融与工资',
    entries: <_ToolEntry>[
      _ToolEntry(
        title: '人民币大写',
        subtitle: '输入元金额，实时转为财务大写',
        icon: Icons.currency_yuan,
        builder: CalcRmbPage.new,
      ),
      _ToolEntry(
        title: '工资计算',
        subtitle: '月薪/时薪/日薪、加班、夜班补贴、全勤与扣款，可保存多份工作',
        icon: Icons.payments_outlined,
        builder: CalcWagePage.new,
      ),
      _ToolEntry(
        title: '计件工资',
        subtitle: '按产品或工序记数量与单价，统计当天与当月合计',
        icon: Icons.inventory_2_outlined,
        builder: CalcPieceworkPage.new,
      ),
      _ToolEntry(
        title: '复利与存款利息',
        subtitle: '单利、复利与实际年化对照',
        icon: Icons.savings_outlined,
        builder: CalcInterestPage.new,
      ),
      _ToolEntry(
        title: '汇率换算',
        subtitle: '自填汇率、离线换算，汇率可保存到本机',
        icon: Icons.currency_exchange,
        builder: CalcExchangePage.new,
      ),
      _ToolEntry(
        title: '毛利与折扣',
        subtitle: '毛利率、倒推售价、打折与满减',
        icon: Icons.percent,
        builder: CalcPricingPage.new,
      ),
    ],
  ),
  _ToolSection(
    title: '日期与时间',
    entries: <_ToolEntry>[
      _ToolEntry(
        title: '日期计算',
        subtitle: '两个日期相差几天，多少天后是哪天',
        icon: Icons.date_range_outlined,
        builder: CalcDatePage.new,
      ),
      _ToolEntry(
        title: '时间戳转换',
        subtitle: '秒/毫秒时间戳与本地时间、UTC 互转',
        icon: Icons.access_time,
        builder: CalcTimestampPage.new,
      ),
    ],
  ),
  _ToolSection(
    title: '生活与学业',
    entries: <_ToolEntry>[
      _ToolEntry(
        title: 'BMI 计算',
        subtitle: '身高体重算身体质量指数与健康体重范围',
        icon: Icons.monitor_heart_outlined,
        builder: CalcBmiPage.new,
      ),
      _ToolEntry(
        title: '亲戚称呼',
        subtitle: '按关系链查常见中文亲属称呼',
        icon: Icons.family_restroom_outlined,
        builder: CalcKinshipPage.new,
      ),
      _ToolEntry(
        title: '绩点计算',
        subtitle: '录入成绩与学分，算加权绩点和平均分',
        icon: Icons.school_outlined,
        builder: CalcGpaPage.new,
      ),
    ],
  ),
  _ToolSection(
    title: '编程工具',
    entries: <_ToolEntry>[
      _ToolEntry(
        title: '进制转换',
        subtitle: '二、八、十、十六进制整数互转',
        icon: Icons.code,
        builder: CalcBasePage.new,
      ),
      _ToolEntry(
        title: '字符编码查询',
        subtitle: '字符与 ASCII、Unicode 码点、UTF-8 字节互查',
        icon: Icons.text_fields_outlined,
        builder: CalcCharPage.new,
      ),
      _ToolEntry(
        title: '颜色转换',
        subtitle: 'RGB、HEX、HSL 互转与色块预览',
        icon: Icons.palette_outlined,
        builder: CalcColorPage.new,
      ),
      _ToolEntry(
        title: 'JSON 格式化',
        subtitle: '粘贴 JSON 自动排版、压缩并指出错误行列',
        icon: Icons.data_object,
        builder: CalcJsonPage.new,
      ),
      _ToolEntry(
        title: '文本编码转换',
        subtitle: 'Base64、URL 编码、HTML 实体编解码',
        icon: Icons.swap_calls_outlined,
        builder: CalcTextCodecPage.new,
      ),
      _ToolEntry(
        title: '位运算',
        subtitle: '64 位与、或、异或、取反、左移与右移',
        icon: Icons.memory,
        builder: CalcBitsPage.new,
      ),
      _ToolEntry(
        title: '正则测试',
        subtitle: '输入表达式与文本，查看匹配与捕获分组',
        icon: Icons.find_in_page_outlined,
        builder: CalcRegexPage.new,
      ),
    ],
  ),
];
// #endregion

// #region 目录页面
/// 计算「更多」分页：按分组展示所有扩展工具入口。
class CalcMoreView extends StatelessWidget {
  /// 构造：目录不持有业务状态，所有数据来自顶部常量清单。
  const CalcMoreView({super.key});

  /// 构建目录列表：顶部提示单位换算入口，其下按分组显示卡片。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return ListView(
      padding: const EdgeInsets.all(16),
      children: <Widget>[
        Text(
          '单位换算已扩充速度、能量、功率、压强、油耗、角度、力、频率与数据速率，请切到「换算」分页使用。',
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 12),
        // 逐组渲染：分组标题在上，卡片内每个入口一行。
        for (final _ToolSection section in _toolSections) ...<Widget>[
          Padding(
            padding: const EdgeInsets.only(left: 4, bottom: 6),
            child: Text(section.title, style: theme.textTheme.titleMedium),
          ),
          Card(
            margin: const EdgeInsets.only(bottom: 16),
            child: Column(
              children: <Widget>[
                // 每个入口用 ListTile，点击后压入对应工具页面，返回即回到本目录。
                for (final _ToolEntry entry in section.entries)
                  ListTile(
                    leading: Icon(entry.icon),
                    title: Text(entry.title),
                    subtitle: Text(entry.subtitle),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => Navigator.of(context).push<void>(
                      MaterialPageRoute<void>(builder: (_) => entry.builder()),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ],
    );
  }
}
// #endregion
