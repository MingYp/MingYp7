// ─────────────────────────────────────────────────────────────
// 文件：lib/features/calc/calc_mortgage_domain.dart
// 职责：等额本息／等额本金、商贷与公积金的还款计划计算，以及提前还款后的重算；纯函数。
// 对外入口：MortgageMethod、PrepaymentMode、MortgageLoan、MortgageMonth、MortgagePlan、
//           buildMortgagePlan、combinePlans、applyPrepayment。
// 取舍：金额一律用整数分，逐月四舍五入，末期用剩余本金结清，避免累计误差；
//       提前还款只做两种常见口径（缩短期限／降低月供），不引入银行侧手续费与重定价规则。
// ─────────────────────────────────────────────────────────────

import 'dart:math' as math;

// #region 枚举与输入
/// 还款方式；两种的月供曲线不同，页面用同一个单选项切换。
enum MortgageMethod {
  /// 每月还款额固定，前期利息占比高。
  equalInstallment,

  /// 每月本金固定，月供逐月递减。
  equalPrincipal,
}

/// 还款方式的名称，页面与明细表共用。
extension MortgageMethodLabel on MortgageMethod {
  /// 中文名称。
  String get label => switch (this) {
    // 等额本息：每月还款额固定，利息与本金占比逐月变化。
    MortgageMethod.equalInstallment => '等额本息',
    // 等额本金：每月归还本金固定，因此月供逐月递减。
    MortgageMethod.equalPrincipal => '等额本金',
  };
}

/// 提前还款后怎么调整：缩短期限（月供不变）或降低月供（期限不变）。
enum PrepaymentMode {
  /// 月供基本不变，缩短总期数，省下的利息更多。
  shortenTerm,

  /// 期限不变，降低后续月供，月供压力更小。
  reducePayment,
}

/// 提前还款方式的名称。
extension PrepaymentModeLabel on PrepaymentMode {
  /// 中文名称。
  String get label => switch (this) {
    PrepaymentMode.shortenTerm => '缩短期限',
    PrepaymentMode.reducePayment => '降低月供',
  };
}

/// 一笔贷款：本金（分）、年利率（百分数，例如 3.1 表示 3.1%）、期数（月）。
class MortgageLoan {
  const MortgageLoan({
    required this.principalFen,
    required this.annualRatePercent,
    required this.months,
  });

  /// 贷款本金，单位分。
  final int principalFen;

  /// 年利率百分数；填 0 表示免息，计算时按零利率处理。
  final double annualRatePercent;

  /// 还款期数（月）。
  final int months;

  /// 本金或期数不合法时视为空贷款，页面据此显示「暂无结果」。
  bool get isEmpty => principalFen <= 0 || months <= 0;

  /// 月利率：年利率百分数先除 100，再除以 12。
  double get monthlyRate => annualRatePercent / 100 / 12;
}
// #endregion

// #region 结果结构
/// 一个月还款明细；金额单位均为分。
class MortgageMonth {
  const MortgageMonth({
    required this.index,
    required this.paymentFen,
    required this.principalFen,
    required this.interestFen,
    required this.remainingFen,
  });

  /// 期数，从 1 开始。
  final int index;

  /// 本期还款额。
  final int paymentFen;

  /// 本期归还本金。
  final int principalFen;

  /// 本期支付利息。
  final int interestFen;

  /// 本期还完后的剩余本金。
  final int remainingFen;
}

/// 一份完整还款计划。
class MortgagePlan {
  const MortgagePlan({
    required this.rows,
    required this.totalPaymentFen,
    required this.totalInterestFen,
  });

  /// 逐月明细，按时间顺序。
  final List<MortgageMonth> rows;

  /// 累计还款总额。
  final int totalPaymentFen;

  /// 累计利息总额。
  final int totalInterestFen;

  /// 空计划：输入还没填全时页面直接展示它，不必到处判空。
  static const MortgagePlan empty = MortgagePlan(
    rows: <MortgageMonth>[],
    totalPaymentFen: 0,
    totalInterestFen: 0,
  );

  /// 总期数。
  int get months => rows.length;

  /// 计划是否为空。
  bool get isEmpty => rows.isEmpty;

  /// 首月还款额；等额本金下这是最高月供。
  int get firstPaymentFen => rows.isEmpty ? 0 : rows.first.paymentFen;

  /// 末月还款额；等额本金下这是最低月供。
  int get lastPaymentFen => rows.isEmpty ? 0 : rows.last.paymentFen;
}
// #endregion

// #region 还款计划
/// 按还款方式生成逐月计划；金额逐月取整，末期结清剩余本金。
MortgagePlan buildMortgagePlan(MortgageLoan loan, MortgageMethod method) {
  if (loan.isEmpty) return MortgagePlan.empty;
  final double rate = loan.monthlyRate;
  final int count = loan.months;
  final List<MortgageMonth> rows = <MortgageMonth>[];
  int remaining = loan.principalFen;
  int totalPayment = 0;
  int totalInterest = 0;

  if (method == MortgageMethod.equalInstallment) {
    // 等额本息：先算固定月供，再逐月拆分本金与利息。
    final int payment = rate == 0
        ? (loan.principalFen / count).round()
        : (loan.principalFen *
                  rate *
                  math.pow(1 + rate, count) /
                  (math.pow(1 + rate, count) - 1))
              .round();
    for (int index = 1; index <= count; index++) {
      final int interest = (remaining * rate).round();
      int principalPart = payment - interest;
      int actualPayment = payment;
      // 末期或本金已经还满：用剩余本金收尾，避免留下几分钱尾差。
      if (index == count || principalPart >= remaining) {
        principalPart = remaining;
        actualPayment = principalPart + interest;
      }
      remaining -= principalPart;
      totalPayment += actualPayment;
      totalInterest += interest;
      rows.add(
        MortgageMonth(
          index: index,
          paymentFen: actualPayment,
          principalFen: principalPart,
          interestFen: interest,
          remainingFen: remaining,
        ),
      );
    }
  } else {
    // 等额本金：每月本金固定，利息按当期剩余本金计算。
    final int perMonth = (loan.principalFen / count).round();
    for (int index = 1; index <= count; index++) {
      final int interest = (remaining * rate).round();
      final int principalPart = index == count
          ? remaining
          : math.min(perMonth, remaining);
      remaining -= principalPart;
      final int actualPayment = principalPart + interest;
      totalPayment += actualPayment;
      totalInterest += interest;
      rows.add(
        MortgageMonth(
          index: index,
          paymentFen: actualPayment,
          principalFen: principalPart,
          interestFen: interest,
          remainingFen: remaining,
        ),
      );
    }
  }
  return MortgagePlan(
    rows: rows,
    totalPaymentFen: totalPayment,
    totalInterestFen: totalInterest,
  );
}

/// 合并两笔贷款（商贷 + 公积金）的逐月计划；期数不同时，短的那笔按已还清处理。
MortgagePlan combinePlans(MortgagePlan first, MortgagePlan second) {
  if (first.isEmpty) return second;
  if (second.isEmpty) return first;
  final int count = math.max(first.months, second.months);
  final List<MortgageMonth> rows = <MortgageMonth>[];
  int totalPayment = 0;
  int totalInterest = 0;
  for (int index = 0; index < count; index++) {
    final MortgageMonth? a = index < first.rows.length
        ? first.rows[index]
        : null;
    final MortgageMonth? b = index < second.rows.length
        ? second.rows[index]
        : null;
    final int payment = (a?.paymentFen ?? 0) + (b?.paymentFen ?? 0);
    final int principalPart = (a?.principalFen ?? 0) + (b?.principalFen ?? 0);
    final int interest = (a?.interestFen ?? 0) + (b?.interestFen ?? 0);
    final int remaining = (a?.remainingFen ?? 0) + (b?.remainingFen ?? 0);
    totalPayment += payment;
    totalInterest += interest;
    rows.add(
      MortgageMonth(
        index: index + 1,
        paymentFen: payment,
        principalFen: principalPart,
        interestFen: interest,
        remainingFen: remaining,
      ),
    );
  }
  return MortgagePlan(
    rows: rows,
    totalPaymentFen: totalPayment,
    totalInterestFen: totalInterest,
  );
}
// #endregion

// #region 提前还款
/// 已还 [afterMonth] 期后一次性还 [prepayFen]，按 [mode] 重算剩余计划。
/// 返回计划包含「已还部分 + 重算后的剩余部分」；本金已结清时只保留已还部分。
MortgagePlan applyPrepayment({
  required MortgagePlan base,
  required MortgageMethod method,
  required double annualRatePercent,
  required int afterMonth,
  required int prepayFen,
  required PrepaymentMode mode,
}) {
  if (base.isEmpty || prepayFen <= 0) return base;
  final int paid = afterMonth.clamp(0, base.months);
  // 第 0 期（还没开始还）或已经还完，都没有可重算的余下计划。
  if (paid == 0 || paid >= base.months) return base;

  final int remainingBefore = base.rows[paid - 1].remainingFen;
  final int newPrincipal = remainingBefore - prepayFen;
  final int restMonths = base.months - paid;
  final double rate = annualRatePercent / 100 / 12;

  // 一次性还清：后续没有月供，总额只统计已经还过的部分。
  if (newPrincipal <= 0) {
    final List<MortgageMonth> settled = base.rows.take(paid).toList();
    return MortgagePlan(
      rows: settled,
      totalPaymentFen: settled.fold<int>(
        0,
        (int sum, MortgageMonth row) => sum + row.paymentFen,
      ),
      totalInterestFen: settled.fold<int>(
        0,
        (int sum, MortgageMonth row) => sum + row.interestFen,
      ),
    );
  }

  // 缩短期限时先定下新的期数：等额本息保持原月供反推期数，等额本金保持原每月本金。
  int months = restMonths;
  if (mode == PrepaymentMode.shortenTerm) {
    if (method == MortgageMethod.equalInstallment) {
      months = _monthsForPayment(
        newPrincipal,
        rate,
        base.rows[paid - 1].paymentFen,
        restMonths,
      );
    } else {
      final int perMonth = base.rows.first.principalFen;
      if (perMonth > 0) {
        months = math.max(1, (newPrincipal / perMonth).ceil());
      }
    }
  }

  final MortgagePlan tail = buildMortgagePlan(
    MortgageLoan(
      principalFen: newPrincipal,
      annualRatePercent: annualRatePercent,
      months: months,
    ),
    method,
  );

  // 已还部分原样保留；剩余部分的「剩余本金」从提前还款后的余额继续递减。
  final List<MortgageMonth> rows = <MortgageMonth>[];
  int totalPayment = 0;
  int totalInterest = 0;
  for (final MortgageMonth row in base.rows.take(paid)) {
    rows.add(
      MortgageMonth(
        index: rows.length + 1,
        paymentFen: row.paymentFen,
        principalFen: row.principalFen,
        interestFen: row.interestFen,
        remainingFen: row.remainingFen,
      ),
    );
    totalPayment += row.paymentFen;
    totalInterest += row.interestFen;
  }
  int remaining = newPrincipal;
  for (final MortgageMonth row in tail.rows) {
    remaining -= row.principalFen;
    rows.add(
      MortgageMonth(
        index: rows.length + 1,
        paymentFen: row.paymentFen,
        principalFen: row.principalFen,
        interestFen: row.interestFen,
        remainingFen: remaining < 0 ? 0 : remaining,
      ),
    );
    totalPayment += row.paymentFen;
    totalInterest += row.interestFen;
  }
  return MortgagePlan(
    rows: rows,
    totalPaymentFen: totalPayment,
    totalInterestFen: totalInterest,
  );
}

// 保持月供不变时反推可还期数；月供覆盖不了当期利息则退回原期限，不给无意义结果。
int _monthsForPayment(
  int principalFen,
  double rate,
  int paymentFen,
  int fallback,
) {
  if (rate <= 0) return math.max(1, (principalFen / paymentFen).ceil());
  if (paymentFen <= principalFen * rate) return fallback;
  final double months =
      -math.log(1 - principalFen * rate / paymentFen) / math.log(1 + rate);
  return math.max(1, months.ceil());
}
// #endregion
