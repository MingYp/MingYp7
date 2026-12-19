// ─────────────────────────────────────────────────────────────
// 文件：lib/features/calc/calc_timestamp_page.dart
// 职责：时间戳转换工具页：时间戳转本地/UTC 日期时间，日期时间转秒/毫秒时间戳。
// 对外入口：CalcTimestampPage。
// 取舍：日期与时间用系统选择器，不手输格式；时间戳输入保留原文校验，
//       秒与毫秒由分段按钮明确选择，不根据位数猜测（位数相近时容易猜错）。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import 'calc_fields.dart';
import 'calc_timestamp_domain.dart';
import 'calc_tool_scaffold.dart';

// #region 页面
/// 时间戳转换工具页。
class CalcTimestampPage extends StatefulWidget {
  /// 构造：页面无外部参数，时间戳输入与日期时间由本页状态持有。
  const CalcTimestampPage({super.key});

  /// 创建时间戳转换状态，默认填入当前秒级时间戳与当前日期时间。
  @override
  State<CalcTimestampPage> createState() => _CalcTimestampPageState();
}

/// 时间戳转换页的状态：时间戳原文、秒/毫秒选择、日期与时间。
class _CalcTimestampPageState extends State<CalcTimestampPage> {
  final TextEditingController _timestamp = TextEditingController(
    text: timestampText(DateTime.now(), milliseconds: false),
  );
  bool _milliseconds = false;
  DateTime _date = _today();
  TimeOfDay _time = TimeOfDay.now();

  /// 取本地日期的年月日零点；只在初始化默认日期时读取系统时钟。
  static DateTime _today() {
    final DateTime now = DateTime.now();
    return DateTime(now.year, now.month, now.day);
  }

  /// 释放时间戳输入控制器；它由本 State 创建，离开页面时必须自己释放。
  @override
  void dispose() {
    _timestamp.dispose();
    super.dispose();
  }

  /// 把「填入当前时间」写入输入框，并按当前秒/毫秒选择生成对应位数。
  void _fillNow() {
    final DateTime now = DateTime.now();
    final String text = timestampText(now, milliseconds: _milliseconds);
    // 把当前时间戳写入输入框并刷新，便于直接观察转换结果。
    setState(() {
      _timestamp.text = text;
      _timestamp.selection = TextSelection.collapsed(offset: text.length);
    });
  }

  /// 打开日期选择器，确认后更新反向转换所用的日期。
  Future<void> _pickDate() async {
    final DateTime? picked = await showDatePicker(
      context: context,
      initialDate: _date,
      firstDate: DateTime(1900),
      lastDate: DateTime(2200),
    );
    // 用户取消选择时保留原日期，不把取消当成选了今天。
    if (picked == null) return;
    // 只保留年月日，时分秒继续使用已选时间。
    setState(() => _date = DateTime(picked.year, picked.month, picked.day));
  }

  /// 打开时间选择器，确认后更新反向转换所用的时分（秒按 0 处理）。
  Future<void> _pickTime() async {
    final TimeOfDay? picked = await showTimePicker(
      context: context,
      initialTime: _time,
    );
    // 用户取消选择时保留原时间。
    if (picked == null) return;
    // 确认新时间后刷新反向转换的时间戳结果。
    setState(() => _time = picked);
  }

  /// 页面布局：时间戳 → 日期时间卡片 + 日期时间 → 时间戳卡片。
  @override
  Widget build(BuildContext context) {
    final TimestampConversion parsed = parseTimestamp(
      _timestamp.text,
      milliseconds: _milliseconds,
    );
    // 反向转换把所选日期与时分组合成本地时刻，秒固定为 0 并明确提示。
    final DateTime selected = DateTime(
      _date.year,
      _date.month,
      _date.day,
      _time.hour,
      _time.minute,
    );
    final String secondsText = timestampText(selected, milliseconds: false);
    final String millisecondsText = timestampText(selected, milliseconds: true);
    return CalcToolScaffold(
      title: '时间戳转换',
      children: <Widget>[
        CalcSectionCard(
          title: '时间戳 → 日期时间',
          children: <Widget>[
            SegmentedButton<bool>(
              segments: const <ButtonSegment<bool>>[
                ButtonSegment<bool>(value: false, label: Text('秒')),
                ButtonSegment<bool>(value: true, label: Text('毫秒')),
              ],
              selected: <bool>{_milliseconds},
              onSelectionChanged: (Set<bool> selected) {
                // 单选分段按钮只会给出一个值，取第一个即可。
                if (selected.isNotEmpty) {
                  // 切换秒/毫秒后立即按新单位重新解析并刷新结果。
                  setState(() => _milliseconds = selected.first);
                }
              },
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _timestamp,
              keyboardType: const TextInputType.numberWithOptions(signed: true),
              onChanged: (_) => setState(() {}), // 输入变化后立即刷新结果
              decoration: InputDecoration(
                labelText: 'Unix 时间戳（${_milliseconds ? '毫秒' : '秒'}）',
                helperText: '自 1970-01-01 00:00:00 UTC 起经过的${_milliseconds ? '毫秒' : '秒'}数',
                errorText: parsed.error,
                errorMaxLines: 2,
                border: const OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                onPressed: _fillNow,
                icon: const Icon(Icons.access_time),
                label: const Text('填入当前时间戳'),
              ),
            ),
            const Divider(height: 28),
            // 时间戳无效时不显示旧日期，避免把上一次结果当成这次转换。
            if (parsed.dateTime == null)
              const Text('填写有效整数时间戳后显示日期时间。')
            else ...<Widget>[
              CalcInfoRow(
                label: '本地时间（UTC+8 等本机时区）',
                value: formatTimestampDateTime(parsed.dateTime!, utc: false),
                emphasize: true,
              ),
              CalcInfoRow(
                label: 'UTC 时间',
                value: formatTimestampDateTime(parsed.dateTime!, utc: true),
              ),
            ],
          ],
        ),
        CalcSectionCard(
          title: '日期时间 → 时间戳',
          children: <Widget>[
            Row(
              children: <Widget>[
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: _pickDate,
                    icon: const Icon(Icons.calendar_today_outlined, size: 18),
                    label: Text(
                      '${_date.year}-${_date.month.toString().padLeft(2, '0')}-${_date.day.toString().padLeft(2, '0')}',
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: _pickTime,
                    icon: const Icon(Icons.schedule, size: 18),
                    label: Text(
                      '${_time.hour.toString().padLeft(2, '0')}:${_time.minute.toString().padLeft(2, '0')}',
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            const CalcHint('按本机时区解释所选日期时间，秒固定为 00；需要秒级精度请用「填入当前时间戳」。'),
            const Divider(height: 28),
            CalcInfoRow(label: '秒级时间戳', value: secondsText, emphasize: true),
            CalcInfoRow(label: '毫秒级时间戳', value: millisecondsText),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              children: <Widget>[
                CalcCopyButton(text: secondsText, label: '复制秒级时间戳'),
                CalcCopyButton(text: millisecondsText, label: '复制毫秒级时间戳'),
              ],
            ),
          ],
        ),
        const CalcHint(
          '同一时刻在本地时间与 UTC 下显示不同，但时间戳相同。'
          '时间戳范围约为 ±8.64e15 毫秒；输入不做时区猜测，统一按本机时区显示本地时间。',
        ),
      ],
    );
  }
}
// #endregion
