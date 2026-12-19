// ─────────────────────────────────────────────────────────────
// 文件：lib/features/calc/calc_date_page.dart
// 职责：日期计算工具页：两个日期相差几天，以及多少天后（前）是哪一天。
// 对外入口：CalcDatePage。
// 取舍：日期通过系统日期选择器选取，避免手输格式错误；天数输入保留原文校验，
//       不把空串或非法字符静默当成 0 天。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import 'calc_date_domain.dart';
import 'calc_fields.dart';
import 'calc_input_domain.dart';
import 'calc_tool_scaffold.dart';

// #region 页面
/// 日期计算工具页。
class CalcDatePage extends StatefulWidget {
  /// 构造：页面不带业务参数，日期与天数都由本页自己持有。
  const CalcDatePage({super.key});

  /// 创建日期计算状态，初始日期取打开页面当天。
  @override
  State<CalcDatePage> createState() => _CalcDatePageState();
}

/// 日期计算页的状态：区间两端日期、基准日期与偏移天数。
class _CalcDatePageState extends State<CalcDatePage> {
  // 初始值取打开页面的本地日期（只保留年月日），之后全部由用户选择或输入。
  DateTime _start = _today();
  DateTime _end = addDays(_today(), 30);
  DateTime _base = _today();
  final TextEditingController _offset = TextEditingController(text: '30');

  /// 取当前本地日期的年月日零点；只在初始化默认值时读取一次系统时钟。
  static DateTime _today() {
    final DateTime now = DateTime.now();
    return DateTime(now.year, now.month, now.day);
  }

  /// 释放天数输入控制器；它由本 State 创建，离开页面时必须自己释放。
  @override
  void dispose() {
    _offset.dispose();
    super.dispose();
  }

  /// 打开系统日期选择器；用户确认后通过回调把新日期交回页面。
  Future<void> _selectDate({
    required DateTime initial,
    required ValueChanged<DateTime> onSelected,
  }) async {
    final DateTime? picked = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: DateTime(1900),
      lastDate: DateTime(2200),
    );
    // 取消选择时保留原日期，不把「取消」当成选了今天。
    if (picked == null) return;
    // 用户确认后才更新对应日期并刷新结果，避免对话框尚未关闭就改动界面。
    setState(() => onSelected(picked));
  }

  /// 日期按钮：把标签、日期与星期放在同一行，点击后弹出日期选择器。
  Widget _dateButton({
    required String label,
    required DateTime date,
    required VoidCallback onTap,
  }) {
    return OutlinedButton.icon(
      onPressed: onTap,
      icon: const Icon(Icons.calendar_today_outlined, size: 18),
      label: Text('$label：${formatCalcDate(date)} ${weekdayLabel(date)}'),
      style: OutlinedButton.styleFrom(
        alignment: Alignment.centerLeft,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 14),
      ),
    );
  }

  /// 页面布局：日期区间相差卡片 + 指定天数前后日期卡片。
  @override
  Widget build(BuildContext context) {
    final int difference = daysBetweenDates(_start, _end);
    final int absoluteDays = difference.abs();
    final CalcNumberInput offsetInput = parseCalcNumber(
      _offset.text,
      whole: true,
      min: -3650000,
      max: 3650000,
    );
    // 只有天数输入有效时才计算目标日期，错误原文不会产生旧结果。
    final DateTime? target = offsetInput.error == null
        ? addDays(_base, offsetInput.value!.toInt())
        : null;
    return CalcToolScaffold(
      title: '日期计算',
      children: <Widget>[
        CalcSectionCard(
          title: '两个日期相差几天',
          children: <Widget>[
            _dateButton(
              label: '开始日期',
              date: _start,
              onTap: () => _selectDate(
                initial: _start,
                onSelected: (DateTime value) => _start = value,
              ),
            ),
            const SizedBox(height: 8),
            _dateButton(
              label: '结束日期',
              date: _end,
              onTap: () => _selectDate(
                initial: _end,
                onSelected: (DateTime value) => _end = value,
              ),
            ),
            const Divider(height: 28),
            CalcInfoRow(label: '相差天数', value: '$absoluteDays 天', emphasize: true),
            CalcInfoRow(
              label: '方向',
              value: difference == 0
                  ? '同一天'
                  : difference > 0
                  ? '结束日期更晚'
                  : '结束日期更早',
            ),
            CalcInfoRow(label: '折合', value: '${absoluteDays ~/ 7} 周 ${absoluteDays % 7} 天'),
            CalcInfoRow(label: '含首尾共', value: '${absoluteDays + 1} 天'),
          ],
        ),
        CalcSectionCard(
          title: '多少天后是哪天',
          children: <Widget>[
            _dateButton(
              label: '基准日期',
              date: _base,
              onTap: () => _selectDate(
                initial: _base,
                onSelected: (DateTime value) => _base = value,
              ),
            ),
            const SizedBox(height: 12),
            CalcNumberField(
              controller: _offset,
              label: '天数（负数表示之前）',
              suffix: '天',
              errorText: offsetInput.error,
              helper: '例如 30 表示 30 天后，-7 表示 7 天前',
              onChanged: (_) => setState(() {}), // 输入变化后立即刷新结果
            ),
            const Divider(height: 28),
            // 输入有效才给出结果日期，否则明确提示先修正天数。
            if (target == null)
              const Text('填写有效整数天数后显示日期。')
            else ...<Widget>[
              CalcInfoRow(
                label: '结果日期',
                value: '${formatCalcDate(target)} ${weekdayLabel(target)}',
                emphasize: true,
              ),
              CalcInfoRow(
                label: '推算口径',
                value: '${formatCalcDate(_base)} 起 ${offsetInput.value!.toInt() >= 0 ? '往后' : '往前'} ${offsetInput.value!.abs().toInt()} 天',
              ),
            ],
          ],
        ),
        const CalcHint('只按公历年月日计算自然日，不包含时、分、秒，也不考虑工作日与节假日。'),
      ],
    );
  }
}
// #endregion
