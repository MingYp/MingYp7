// ─────────────────────────────────────────────────────────────
// 文件：lib/features/calc/calc_mortgage_view.dart
// 职责：房贷分页——商贷/公积金组合、两种还款方式、提前还款重算与逐月明细。
// 对外入口：CalcMortgageView。
// 取舍：输入即算，不需要「计算」按钮；所有口径固定在 calc_mortgage_domain.dart，
//       页面只负责把分转成元展示。组合贷下的提前还款按商贷利率重算，
//       因为公贷额度与利率另有一套管法，这里不假装能精确还原。
//       无效输入不参与公式；逐月明细最多 1200 期，防止异常年限让同步计算占满界面。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import 'calc_fields.dart';
import 'calc_input_domain.dart';
import 'calc_money.dart';
import 'calc_mortgage_domain.dart';

// #region 页面
/// 房贷分页；全部数据只在内存中，不落库。
class CalcMortgageView extends StatefulWidget {
  const CalcMortgageView({super.key});

  /// 创建房贷计算视图状态；全部输入控制器与计算结果都活在下面那个 State 里。
  @override
  State<CalcMortgageView> createState() => _CalcMortgageViewState();
}

/// 房贷计算视图的状态：持有金额、利率、年限等输入，并实时算出还款计划。
///
/// 计算本身交给纯函数（`buildMortgagePlan` / `applyPrepayment`），
/// 这里只负责组织输入、触发重算与展示结果，方便单独测试算法。
class _CalcMortgageViewState extends State<CalcMortgageView> {
  // 默认给一组常见值，打开就能看到结果，不必先想填什么。
  final TextEditingController _amount = TextEditingController(text: '1000000');
  final TextEditingController _rate = TextEditingController(text: '3.1');
  final TextEditingController _years = TextEditingController(text: '30');
  final TextEditingController _fundAmount = TextEditingController(
    text: '400000',
  );
  final TextEditingController _fundRate = TextEditingController(text: '2.6');
  final TextEditingController _prepayMonth = TextEditingController();
  final TextEditingController _prepayAmount = TextEditingController();

  MortgageMethod _method = MortgageMethod.equalInstallment;
  PrepaymentMode _prepayMode = PrepaymentMode.shortenTerm;
  bool _combined = false;
  bool _prepay = false;

  /// 释放本视图创建的所有输入控制器。
  ///
  /// 它们都在 State 里手动创建，必须逐个释放，否则切出房贷页后会泄漏控制器。
  @override
  void dispose() {
    for (final TextEditingController controller in <TextEditingController>[
      _amount,
      _rate,
      _years,
      _fundAmount,
      _fundRate,
      _prepayMonth,
      _prepayAmount,
    ]) {
      controller.dispose();
    }
    super.dispose();
  }

  /// 按字段约束原文，整数期数不再四舍五入，金额限制在分值可精确表示的范围内。
  CalcNumberInput _input(TextEditingController controller) {
    // 年限对应本地逐月明细的数量，最多 1200 期以避免异常输入阻塞主线程。
    if (controller == _years) {
      return parseCalcNumber(controller.text, min: 1 / 12, max: 100);
    }
    // 利率允许合法的零利率，但不能用空串或非法文本冒充免息。
    if (controller == _rate || controller == _fundRate) {
      return parseCalcNumber(controller.text, min: 0);
    }
    // 提前还款只能发生在还款期间；年限没填好时先做整数格式校验。
    if (controller == _prepayMonth) {
      final CalcNumberInput years = parseCalcNumber(
        _years.text,
        min: 1 / 12,
        max: 100,
      );
      return parseCalcNumber(
        controller.text,
        min: 1,
        whole: true,
        max: years.value == null ? null : (years.value! * 12).round() - 1.0,
      );
    }
    return parseCalcNumber(controller.text, min: 0.01, max: 90071992547409);
  }

  /// 只在所有当前启用字段校验成功后读取数值，不再提供零作为失败默认值。
  double _value(TextEditingController controller) => _input(controller).value!;

  // 组装基础计划（未提前还款）。
  MortgagePlan _buildBasePlan() {
    final int months = (_value(_years) * 12).round();
    final MortgageLoan loan = MortgageLoan(
      principalFen: yuanToFen(_value(_amount)),
      annualRatePercent: _value(_rate),
      months: months,
    );
    MortgagePlan plan = buildMortgagePlan(loan, _method);
    // 组合贷：商贷与公积金各自算，再按期数相加；两者共用同一贷款年限。
    if (_combined) {
      final MortgageLoan fund = MortgageLoan(
        principalFen: yuanToFen(_value(_fundAmount)),
        annualRatePercent: _value(_fundRate),
        months: months,
      );
      plan = combinePlans(plan, buildMortgagePlan(fund, _method));
    }
    return plan;
  }

  /// 房贷视图布局：输入区（金额、利率、年限、方式）+ 结果摘要 + 还款计划表。
  ///
  /// 每次构建都从当前输入算出基准计划；开了提前还款时再套用一次改动。
  /// 提前还款在计划为空时跳过，避免对一份没有还款行的结果做二次计算。
  @override
  Widget build(BuildContext context) {
    final List<TextEditingController> activeInputs = <TextEditingController>[
      _amount, _rate, _years,
      // 未打开的扩展字段不影响当前计算，保留用户上次输入供以后重新展开。
      if (_combined) ...<TextEditingController>[_fundAmount, _fundRate],
      // 只有启用提前还款才要求填写两个参数，不把空白当成零继续展示原计划。
      if (_prepay) ...<TextEditingController>[_prepayMonth, _prepayAmount],
    ];
    String? inputError;
    // 输入框显示具体字段错误，结果区只提示当前第一项未满足的条件。
    for (final TextEditingController controller in activeInputs) {
      inputError ??= _input(controller).error;
    }
    MortgagePlan basePlan = MortgagePlan.empty;
    MortgagePlan plan = MortgagePlan.empty;
    // 只有完整且合法的输入才执行公式，异常极值也留在本页供用户修正。
    if (inputError == null) {
      // 计算边界接住极端浮点输入，界面保留原文供修改而不是显示破损计划。
      try {
        basePlan = _buildBasePlan();
        plan = _prepay && !basePlan.isEmpty
            ? applyPrepayment(
                base: basePlan,
                method: _method,
                annualRatePercent: _value(_rate),
                afterMonth: _value(_prepayMonth).round(),
                prepayFen: yuanToFen(_value(_prepayAmount)),
                mode: _prepayMode,
              )
            : basePlan;
      } catch (_) {
        // 浮点公式可能因极端利率溢出，不显示半成品计划或使整个页面报错。
        inputError = '计算超出支持范围，请调整金额、利率或年限。';
        basePlan = MortgagePlan.empty;
        plan = MortgagePlan.empty;
      }
    }

    return ListView(
      padding: const EdgeInsets.all(16),
      children: <Widget>[
        // ── 贷款条件 ──
        // 贷款条件卡片：还款方式、金额、利率、年限，以及两个可折叠的扩展项。
        Card(
          margin: EdgeInsets.zero,
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                // 还款方式：等额本息 / 等额本金。
                SegmentedButton<MortgageMethod>(
                  segments: <ButtonSegment<MortgageMethod>>[
                    for (final MortgageMethod method in MortgageMethod.values)
                      ButtonSegment<MortgageMethod>(
                        value: method,
                        label: Text(method.label),
                      ),
                  ],
                  selected: <MortgageMethod>{_method},
                  onSelectionChanged: (Set<MortgageMethod> selection) =>
                      setState(() => _method = selection.first),
                ),
                const SizedBox(height: 12),
                // 贷款总额。
                CalcNumberField(
                  controller: _amount,
                  errorText: _input(_amount).error,
                  label: '贷款金额',
                  suffix: '元',
                  onChanged: (_) => setState(() {}), // 输入变化后立即刷新结果
                ),
                const SizedBox(height: 12),
                // 年利率与年限并排：两个都要填，放一行省高度。
                Row(
                  children: <Widget>[
                    Expanded(
                      child: CalcNumberField(
                        controller: _rate,
                        errorText: _input(_rate).error,
                        label: '年利率',
                        suffix: '%',
                        onChanged: (_) => setState(() {}), // 输入变化后立即刷新结果
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: CalcNumberField(
                        controller: _years,
                        errorText: _input(_years).error,
                        label: '贷款年限',
                        suffix: '年',
                        onChanged: (_) => setState(() {}), // 输入变化后立即刷新结果
                      ),
                    ),
                  ],
                ),
                // 组合贷开关：打开后才显示公积金的两项输入。
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('组合贷（公积金）'),
                  subtitle: const Text('商贷与公积金分开计息，按月相加'),
                  value: _combined,
                  onChanged: (bool value) => setState(() => _combined = value),
                ),
                if (_combined) ...<Widget>[
                  // 公积金金额与利率：只有开了组合贷才有意义。
                  const SizedBox(height: 4),
                  Row(
                    children: <Widget>[
                      Expanded(
                        child: CalcNumberField(
                          controller: _fundAmount,
                          errorText: _input(_fundAmount).error,
                          label: '公积金金额',
                          suffix: '元',
                          onChanged: (_) => setState(() {}), // 输入变化后立即刷新结果
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: CalcNumberField(
                          controller: _fundRate,
                          errorText: _input(_fundRate).error,
                          label: '公积金利率',
                          suffix: '%',
                          onChanged: (_) => setState(() {}), // 输入变化后立即刷新结果
                        ),
                      ),
                    ],
                  ),
                ],
                const SizedBox(height: 8),
                // 提前还款开关：打开后才显示已还期数、还款额与方式。
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('提前还款测算'),
                  subtitle: const Text('按已还期数和一次性还款额重算余下计划'),
                  value: _prepay,
                  onChanged: (bool value) => setState(() => _prepay = value),
                ),
                if (_prepay) ...<Widget>[
                  // 提前还款参数：已还期数 + 一次性还款额 + 还款后方式。
                  const SizedBox(height: 4),
                  Row(
                    children: <Widget>[
                      Expanded(
                        child: CalcNumberField(
                          controller: _prepayMonth,
                          errorText: _input(_prepayMonth).error,
                          label: '已还期数',
                          suffix: '期',
                          helper: '例如 12 表示还满一年后提前还',
                          onChanged: (_) => setState(() {}), // 输入变化后立即刷新结果
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: CalcNumberField(
                          controller: _prepayAmount,
                          errorText: _input(_prepayAmount).error,
                          label: '提前还款额',
                          suffix: '元',
                          onChanged: (_) => setState(() {}), // 输入变化后立即刷新结果
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  // 提前还款方式：缩期（月供不变）或减月供（年限不变）。
                  SegmentedButton<PrepaymentMode>(
                    segments: <ButtonSegment<PrepaymentMode>>[
                      for (final PrepaymentMode mode in PrepaymentMode.values)
                        ButtonSegment<PrepaymentMode>(
                          value: mode,
                          label: Text(mode.label),
                        ),
                    ],
                    selected: <PrepaymentMode>{_prepayMode},
                    onSelectionChanged: (Set<PrepaymentMode> selection) =>
                        setState(() => _prepayMode = selection.first),
                  ),
                ],
              ],
            ),
          ),
        ),
        const SizedBox(height: 12),
        // ── 计算结果 ──
        Card(
          margin: EdgeInsets.zero,
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: plan.isEmpty
                ? Text(inputError ?? '填好贷款金额、利率和年限后这里会显示月供与总利息。')
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: <Widget>[
                      CalcInfoRow(
                        label: _method == MortgageMethod.equalInstallment
                            ? '每月月供'
                            : '首月月供',
                        value: '¥ ${formatFen(plan.firstPaymentFen)}',
                        emphasize: true,
                      ),
                      // 等额本金月供逐月递减，把末月也列出来才完整。
                      if (_method == MortgageMethod.equalPrincipal)
                        CalcInfoRow(
                          label: '末月月供',
                          value: '¥ ${formatFen(plan.lastPaymentFen)}',
                        ),
                      CalcInfoRow(
                        label: '总利息',
                        value: '¥ ${formatFen(plan.totalInterestFen)}',
                      ),
                      CalcInfoRow(
                        label: '还款总额',
                        value: '¥ ${formatFen(plan.totalPaymentFen)}',
                      ),
                      CalcInfoRow(
                        label: '还款期数',
                        value:
                            '${plan.months} 期'
                            '（约 ${(plan.months / 12).toStringAsFixed(1)} 年）',
                      ),
                      if (_prepay) ...<Widget>[
                        const Divider(height: 24),
                        CalcInfoRow(
                          label: '提前还款后剩余期数',
                          value: '${plan.months} 期',
                        ),
                        CalcInfoRow(
                          label: '节省利息',
                          value:
                              '¥ ${formatFen(basePlan.totalInterestFen - plan.totalInterestFen)}',
                        ),
                      ],
                      const CalcHint('结果按输入利率整段不变计算，不考虑 LPR 重定价、手续费与提前还款违约金。'),
                    ],
                  ),
          ),
        ),
        if (!plan.isEmpty) ...<Widget>[
          const SizedBox(height: 12),
          // ── 逐月明细 ──
          Card(
            margin: EdgeInsets.zero,
            clipBehavior: Clip.antiAlias,
            child: ExpansionTile(
              title: const Text('逐月明细'),
              subtitle: Text('共 ${plan.months} 期，点开查看本金与利息拆分'),
              childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
              children: <Widget>[
                // 表头与数据行用同一组 flex，列宽自然对齐。
                _scheduleHeader(context),
                for (final MortgageMonth row in plan.rows)
                  _scheduleRow(context, row),
              ],
            ),
          ),
        ],
      ],
    );
  }

  /// 还款计划表的表头行（期数、月供、本金、利息、剩余本金）。
  Widget _scheduleHeader(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final TextStyle style = theme.textTheme.bodySmall!.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
      fontWeight: FontWeight.w600,
    );
    return Padding(
      padding: const EdgeInsets.only(top: 4, bottom: 6),
      child: Row(
        children: <Widget>[
          Expanded(flex: 2, child: Text('期数', style: style)),
          Expanded(
            flex: 3,
            child: Text('月供', style: style, textAlign: TextAlign.right),
          ),
          Expanded(
            flex: 3,
            child: Text('本金', style: style, textAlign: TextAlign.right),
          ),
          Expanded(
            flex: 3,
            child: Text('利息', style: style, textAlign: TextAlign.right),
          ),
          Expanded(
            flex: 3,
            child: Text('剩余', style: style, textAlign: TextAlign.right),
          ),
        ],
      ),
    );
  }

  /// 还款计划表的单行数据。
  ///
  /// 用固定列宽与表头对齐，保证长列表滚动时各列仍然对得上。
  Widget _scheduleRow(BuildContext context, MortgageMonth row) {
    final TextStyle? style = Theme.of(context).textTheme.bodySmall;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        children: <Widget>[
          // 期数：左对齐，权重 2。
          Expanded(flex: 2, child: Text('${row.index}', style: style)),
          // 月供：右对齐（数字列右缘对齐便于比较）。
          Expanded(
            flex: 3,
            child: Text(
              formatFen(row.paymentFen),
              style: style,
              textAlign: TextAlign.right,
            ),
          ),
          // 本金。
          Expanded(
            flex: 3,
            child: Text(
              formatFen(row.principalFen),
              style: style,
              textAlign: TextAlign.right,
            ),
          ),
          // 利息。
          Expanded(
            flex: 3,
            child: Text(
              formatFen(row.interestFen),
              style: style,
              textAlign: TextAlign.right,
            ),
          ),
          // 剩余本金：最后一列为空或 0 时也照常显示，保持列宽一致。
          Expanded(
            flex: 3,
            child: Text(
              formatFen(row.remainingFen),
              style: style,
              textAlign: TextAlign.right,
            ),
          ),
        ],
      ),
    );
  }
}
// #endregion
