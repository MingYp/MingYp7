// ─────────────────────────────────────────────────────────────
// 文件：lib/features/table/table_colors.dart
// 职责：把 domain 里的有限配色映射成界面颜色，深色与浅色各一套。
// 对外入口：tableColorOf、tableColorLabelOf。
// 取舍：颜色只在这里定义，domain 保持不依赖 Flutter；单元格「无底色」由页面判空处理，
//       不由本函数返回透明色去猜，避免在深色主题下把文字也涂没。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import 'table_domain.dart';

// #region 配色映射
/// 一种配色在指定明暗下的底色与文字色；六种色相饱和度都压低，和工具箱其它入口同一套观感。
({Color background, Color foreground}) tableColorOf(
  TableColor color,
  Brightness brightness,
) {
  final bool dark = brightness == Brightness.dark;
  return switch (color) {
    // 无底色：调用方应在绘制前判空，这里的透明只是兜底。
    TableColor.none => (background: Colors.transparent, foreground: Colors.transparent),
    TableColor.amber => dark
        ? (background: const Color(0xFF3A2E1A), foreground: const Color(0xFFE8BE7A))
        : (background: const Color(0xFFFBF0DC), foreground: const Color(0xFFA9721F)),
    TableColor.indigo => dark
        ? (background: const Color(0xFF2B2740), foreground: const Color(0xFFB9B0F0))
        : (background: const Color(0xFFECE8F8), foreground: const Color(0xFF5D52B8)),
    TableColor.green => dark
        ? (background: const Color(0xFF1B3226), foreground: const Color(0xFF84D0A6))
        : (background: const Color(0xFFE0F1E6), foreground: const Color(0xFF2B8656)),
    TableColor.rose => dark
        ? (background: const Color(0xFF3A1E24), foreground: const Color(0xFFF0A3AE))
        : (background: const Color(0xFFFBE7EA), foreground: const Color(0xFFB03A4D)),
    TableColor.cyan => dark
        ? (background: const Color(0xFF173335), foreground: const Color(0xFF7FD3D6))
        : (background: const Color(0xFFDDF1F2), foreground: const Color(0xFF1F8489)),
    TableColor.violet => dark
        ? (background: const Color(0xFF2E1F36), foreground: const Color(0xFFCDA9E0))
        : (background: const Color(0xFFF0E6F7), foreground: const Color(0xFF7B4A9E)),
  };
}

/// 选择配色时的小圆点：选中填实色，未选中只留描边。
Widget tableColorDot(
  BuildContext context, {
  required TableColor color,
  required bool selected,
}) {
  final ColorScheme colors = Theme.of(context).colorScheme;
  final ({Color background, Color foreground}) tint = tableColorOf(
    color,
    colors.brightness,
  );
  return Container(
    width: 26,
    height: 26,
    decoration: BoxDecoration(
      shape: BoxShape.circle,
      color: color == TableColor.none ? colors.surfaceContainerLowest : tint.background,
      border: Border.all(
        color: selected ? colors.primary : colors.outlineVariant,
        width: selected ? 2.5 : 1,
      ),
    ),
    // 选中的那一格用内部小色块点出实际使用的颜色，避免只看描边。
    child: selected
        ? Icon(
            Icons.check,
            size: 15,
            color: color == TableColor.none
                ? colors.onSurfaceVariant
                : tint.foreground,
          )
        : null,
  );
}
// #endregion
