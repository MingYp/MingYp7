// ─────────────────────────────────────────────────────────────
// 文件：lib/features/calc/calc_kinship_page.dart
// 职责：亲戚称呼计算页：用按钮逐级拼出关系链，实时显示该怎么称呼。
// 对外入口：CalcKinshipPage。
// 取舍：只用按钮添加关系而不是自由输入，避免「爸爸的姐姐」被写成各种同义说法后查不到；
//       关系链可撤销、可清空，也提供常见示例一键填入。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import 'calc_kinship_domain.dart';
import 'calc_fields.dart';
import 'calc_tool_scaffold.dart';

// #region 页面
/// 亲戚称呼计算页。
class CalcKinshipPage extends StatefulWidget {
  /// 构造：页面无外部参数，关系链由本页状态持有。
  const CalcKinshipPage({super.key});

  /// 创建亲戚称呼状态，初始关系链为空。
  @override
  State<CalcKinshipPage> createState() => _CalcKinshipPageState();
}

/// 亲戚称呼页的状态：从「我」出发的关系步骤列表。
class _CalcKinshipPageState extends State<CalcKinshipPage> {
  final List<Kin> _chain = <Kin>[];

  /// 在关系链末尾追加一步，例如先点爸爸再点姐姐即「爸爸的姐姐」。
  void _append(Kin kin) {
    // 追加一步后立即刷新关系链与查询结果。
    setState(() => _chain.add(kin));
  }

  /// 撤销最后一步；关系链已空时不做任何事，避免越界删除。
  void _undo() {
    // 空链没有可撤销的步骤，直接返回保持界面不变。
    if (_chain.isEmpty) return;
    // 移除最后一步后重新查询称呼，关系链可能变短或变空。
    setState(() => _chain.removeLast());
  }

  /// 清空整条关系链；已经为空时不必刷新。
  void _clear() {
    // 空链清空没有效果，跳过刷新减少无意义重建。
    if (_chain.isEmpty) return;
    // 清空全部步骤并恢复「请选择亲属关系」的提示。
    setState(() => _chain.clear());
  }

  /// 用常见示例替换当前关系链，方便快速查看典型称呼。
  void _usePreset(KinshipPreset preset) {
    // 先清空旧步骤再追加示例步骤，确保不会与上一次的关系链拼接。
    setState(() {
      _chain
        ..clear()
        ..addAll(preset.chain);
    });
  }

  /// 页面布局：关系链与结果 + 添加关系按钮 + 常见示例。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final KinshipResult result = lookupKinship(_chain);
    return CalcToolScaffold(
      title: '亲戚称呼',
      children: <Widget>[
        CalcSectionCard(
          title: '当前关系',
          children: <Widget>[
            Text(
              _chain.isEmpty ? '我' : '我 → ${_chain.map((Kin kin) => kin.label).join(' → ')}',
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            const Divider(height: 24),
            // 未找到称呼时显示「暂未收录」，找到时大字显示称呼。
            SelectableText(
              result.title ?? (_chain.isEmpty ? '请选择亲属关系' : '暂未收录这个称呼'),
              style: theme.textTheme.headlineSmall?.copyWith(
                fontWeight: FontWeight.w700,
                color: result.title == null
                    ? theme.colorScheme.onSurfaceVariant
                    : theme.colorScheme.primary,
              ),
            ),
            // 有附加说明（未收录原因或歧义提示）时才展示，避免空行占位。
            if (result.note.isNotEmpty) ...<Widget>[
              const SizedBox(height: 8),
              Text(
                result.note,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ],
        ),
        CalcSectionCard(
          title: '添加一步关系',
          children: <Widget>[
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: <Widget>[
                // 十种基本关系各一个按钮，点一下追加到关系链末尾。
                for (final Kin kin in Kin.values)
                  OutlinedButton(
                    onPressed: () => _append(kin),
                    child: Text(kin.label),
                  ),
              ],
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              children: <Widget>[
                TextButton.icon(
                  // 空链时撤销按钮不可用，提示用户还没有可撤销的步骤。
                  onPressed: _chain.isEmpty ? null : _undo,
                  icon: const Icon(Icons.undo),
                  label: const Text('撤销上一步'),
                ),
                TextButton.icon(
                  // 空链时清空按钮不可用，避免无意义点击。
                  onPressed: _chain.isEmpty ? null : _clear,
                  icon: const Icon(Icons.clear_all),
                  label: const Text('清空'),
                ),
              ],
            ),
          ],
        ),
        CalcSectionCard(
          title: '常见关系示例',
          children: <Widget>[
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: <Widget>[
                // 每个示例一键替换关系链，省去逐级点击的麻烦。
                for (final KinshipPreset preset in kinshipPresets)
                  ActionChip(
                    label: Text(preset.label),
                    onPressed: () => _usePreset(preset),
                  ),
              ],
            ),
          ],
        ),
        const CalcHint(
          '按「我 → 爸爸 → 姐姐」的顺序逐级点击，即查询「爸爸的姐姐」。'
          '称呼存在地区差异（如姑妈/姑姑、外公/姥爷），括号内为常见别称；'
          '同一关系可能对应多人（如「爸爸的儿子」也可能是你自己），结果仅供参考。',
        ),
      ],
    );
  }
}
// #endregion
