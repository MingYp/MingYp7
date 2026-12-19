// ─────────────────────────────────────────────────────────────
// 文件：lib/features/calc/calc_page.dart
// 职责：计算工具的对外唯一入口，用分页把计算器、房贷、税率、个税、换算与更多工具串在一起。
// 对外入口：CalcPage（首页只引用这一个入口，内部实现可继续拆分）。
// 取舍：六个分页各自持有自己的输入状态，切换分页不互相覆盖；
//       本模块不落库、不依赖其他工具的数据，所有计算都在纯 domain 里完成。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import '../../pages/tool_switcher.dart';
import 'calc_calculator_view.dart';
import 'calc_income_tax_view.dart';
import 'calc_more_view.dart';
import 'calc_mortgage_view.dart';
import 'calc_tax_view.dart';
import 'calc_unit_view.dart';
import 'calc_saved_page.dart';

// #region 页面
/// 计算工具主页面。
class CalcPage extends StatelessWidget {
  /// 构造：计算工具主页不带业务参数，六个分页各自管理自己的状态。
  const CalcPage({super.key});

  /// 计算工具主页布局：六个可横向滚动的分页（计算器/房贷/税率/个税/换算/更多）。
  ///
  /// 分页标签允许横向滚动：窄屏上六个标签放不下，
  /// 压缩字号会让标签变得难以辨认。
  @override
  Widget build(BuildContext context) {
    return DefaultTabController(
      length: 6,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('计算'),
          // 主动收藏的计算单独立回看，不依赖当前分页或最近100条历史仍存在。
          actions: [
            // 工具间直接切换：打开其他工具根页，返回时仍保留当前分页与输入。
            IconButton(
              tooltip: '切换工具',
              onPressed: () => showToolSwitcher(context, 'calc'),
              icon: const Icon(Icons.swap_horiz),
            ),
            IconButton(
              tooltip: '重要计算单',
              onPressed: () => Navigator.of(context).push<void>(
                MaterialPageRoute(builder: (_) => const CalcSavedPage()),
              ),
              icon: const Icon(Icons.bookmarks_outlined),
            ),
          ],
          bottom: const TabBar(
            // 六个分页在窄屏放不下，允许横向滚动，不压缩成看不清的小字。
            isScrollable: true,
            tabAlignment: TabAlignment.start,
            tabs: <Widget>[
              Tab(text: '计算器'),
              Tab(text: '房贷'),
              Tab(text: '税率'),
              Tab(text: '个税'),
              Tab(text: '换算'),
              Tab(text: '更多'),
            ],
          ),
        ),
        // TabBarView 只保留当前分页，但各分页的 State 仍按需保留在父级，
        // 切回来时输入不会丢；这是 DefaultTabController 的默认行为。
        body: const TabBarView(
          children: <Widget>[
            CalcCalculatorView(),
            CalcMortgageView(),
            CalcTaxView(),
            CalcIncomeTaxView(),
            CalcUnitView(),
            CalcMoreView(),
          ],
        ),
      ),
    );
  }
}
// #endregion
