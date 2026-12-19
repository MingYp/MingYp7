// ─────────────────────────────────────────────────────────────
// 文件：lib/features/calc/calc_color_domain.dart
// 职责：RGB、HEX、HSL 三种颜色表示的纯转换函数。
// 对外入口：RgbColor、HslColor、parseHexColor、rgbFromValues、rgbToHsl、hslToRgb、formatHsl。
// 取舍：RGB 用 0～255 整数，HSL 中色相 0～360、饱和度与亮度 0～100 百分数；
//       HSL 转 RGB 四舍五入回整数，可能产生 ±1 的往返误差，这是 8 位色深的正常范围。
// ─────────────────────────────────────────────────────────────

import 'dart:math' as math;

// #region 颜色模型
/// RGB 颜色：红、绿、蓝三个分量各为 0～255 的整数。
class RgbColor {
  /// 构造：调用方需保证三个分量都在 0～255，解析入口已做校验。
  const RgbColor(this.red, this.green, this.blue);

  /// 红色分量。
  final int red;

  /// 绿色分量。
  final int green;

  /// 蓝色分量。
  final int blue;

  /// 24 位颜色整数 0xRRGGBB，可直接交给 Flutter 的 Color 使用。
  int get value => (red << 16) | (green << 8) | blue;

  /// 大写十六进制文本，例如「#3F51B5」。
  String get hex => '#${value.toRadixString(16).toUpperCase().padLeft(6, '0')}';

  /// 标准 RGB 函数写法，例如「rgb(63, 81, 181)」。
  String get rgbText => 'rgb($red, $green, $blue)';
}

/// HSL 颜色：色相 0～360 度，饱和度与亮度为 0～100 的百分数。
class HslColor {
  /// 构造：数值来自 [rgbToHsl] 或用户输入校验后，不做额外取整。
  const HslColor(this.hue, this.saturation, this.lightness);

  /// 色相（度）。
  final double hue;

  /// 饱和度（百分数）。
  final double saturation;

  /// 亮度（百分数）。
  final double lightness;

  /// 标准 HSL 函数写法，例如「hsl(231, 48%, 48%)」。
  String get text =>
      'hsl(${hue.round()}, ${saturation.round()}%, ${lightness.round()}%)';
}
// #endregion

// #region 解析与转换
/// 解析 HEX 颜色：支持 #RGB、#RRGGBB、RGB、RRGGBB，忽略大小写与首尾空白。
RgbColor? parseHexColor(String input) {
  String normalized = input.trim();
  // 井号可有可无，先统一去掉再判断长度与字符。
  if (normalized.startsWith('#')) normalized = normalized.substring(1);
  // 只接受 3 位缩写或 6 位完整写法，其他长度（如带透明度的 8 位）不猜含义。
  if (!RegExp(r'^[0-9a-fA-F]{3}$|^[0-9a-fA-F]{6}$').hasMatch(normalized)) {
    return null;
  }
  // 3 位缩写每位重复一次展开成 6 位，例如 #F0A → #FF00AA。
  if (normalized.length == 3) {
    normalized = normalized.split('').map((String digit) => '$digit$digit').join();
  }
  final int value = int.parse(normalized, radix: 16);
  return RgbColor((value >> 16) & 0xFF, (value >> 8) & 0xFF, value & 0xFF);
}

/// 校验三个 RGB 分量是否都在 0～255，合法时返回颜色对象，否则返回 null。
RgbColor? rgbFromValues(int red, int green, int blue) {
  // 任一分量越界都不能被悄悄截断，必须让用户看到错误并自行修正。
  if (red < 0 || red > 255 || green < 0 || green > 255 || blue < 0 || blue > 255) {
    return null;
  }
  return RgbColor(red, green, blue);
}

/// RGB → HSL：先求最大最小分量差，再按标准公式求色相、饱和度与亮度。
HslColor rgbToHsl(RgbColor color) {
  final double red = color.red / 255;
  final double green = color.green / 255;
  final double blue = color.blue / 255;
  final double max = math.max(red, math.max(green, blue));
  final double min = math.min(red, math.min(green, blue));
  final double delta = max - min;
  double hue;
  // 三个分量相等时为灰色，色相没有定义，按惯例取 0 度。
  if (delta == 0) {
    hue = 0;
  // 红色是最大分量时，色相由绿蓝差决定，并对 6 取模保证落在 0～360。
  } else if (max == red) {
    hue = 60 * (((green - blue) / delta) % 6);
  // 绿色是最大分量时走第二段公式，蓝红差决定偏移。
  } else if (max == green) {
    hue = 60 * ((blue - red) / delta + 2);
  // 其余情况蓝色最大，用红绿差加 4 个 60 度段得到色相。
  } else {
    hue = 60 * ((red - green) / delta + 4);
  }
  // Dart 的 % 对正除数返回非负结果，但这里再补一次以防浮点误差得到负角度。
  if (hue < 0) hue += 360;
  final double lightness = (max + min) / 2;
  double saturation;
  // 灰色没有饱和度；其他情况按 HSL 标准公式计算，分母不会为零。
  if (delta == 0) {
    saturation = 0;
  // 非灰色时按标准公式求饱和度；delta 非零保证分母有意义。
  } else {
    saturation = delta / (1 - (2 * lightness - 1).abs());
  }
  return HslColor(hue, saturation * 100, lightness * 100);
}

/// HSL → RGB：按色相所在 60 度区间分六段求中间值，四舍五入到 0～255。
RgbColor hslToRgb(HslColor color) {
  // 色相归一化到 0～360，允许用户输入 360 或 -30 这类等价角度。
  final double hue = ((color.hue % 360) + 360) % 360;
  final double saturation = color.saturation.clamp(0, 100) / 100;
  final double lightness = color.lightness.clamp(0, 100) / 100;
  final double chroma = (1 - (2 * lightness - 1).abs()) * saturation;
  final double second = chroma * (1 - ((hue / 60) % 2 - 1).abs());
  final double offset = lightness - chroma / 2;
  double red = 0;
  double green = 0;
  double blue = 0;
  // 六个 60 度区间分别决定哪个分量取最大、哪个取中间值。
  if (hue < 60) {
    red = chroma;
    green = second;
  // 60～120 度区间：绿色最大，红色取中间值。
  } else if (hue < 120) {
    red = second;
    green = chroma;
  // 120～180 度区间：绿色最大，蓝色取中间值。
  } else if (hue < 180) {
    green = chroma;
    blue = second;
  // 180～240 度区间：蓝色最大，绿色取中间值。
  } else if (hue < 240) {
    green = second;
    blue = chroma;
  // 240～300 度区间：蓝色最大，红色取中间值。
  } else if (hue < 300) {
    red = second;
    blue = chroma;
  // 300～360 度区间：红色最大，蓝色取中间值。
  } else {
    red = chroma;
    blue = second;
  }
  return RgbColor(
    ((red + offset) * 255).round().clamp(0, 255).toInt(),
    ((green + offset) * 255).round().clamp(0, 255).toInt(),
    ((blue + offset) * 255).round().clamp(0, 255).toInt(),
  );
}
// #endregion
