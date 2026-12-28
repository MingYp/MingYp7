#include <flutter/runtime_effect.glsl>

// 液态玻璃底栏「浮起胶囊」透镜着色器。
// 公式对齐 MonetSU 使用的 Kyant AndroidLiquidGlass：
//   RoundedRectRefractionWithDispersionShaderString + Lens.kt（refractionAmount 取负值）。
// 引擎填入：u_size（滤镜纹理尺寸，物理像素 vec2）、u_texture（输入画面）。
// Dart 写入：u_press（浮起进度 0..1）、u_dispersion（色散开关 0/1）。
// 使用前提：被滤镜的组件必须铺满整个透镜盒子（含一层几乎透明的整块底色），
// 这样引擎裁出的纹理尺寸正好等于透镜盒子，FlutterFragCoord 与 u_size 都按物理像素对齐。
// 几何全部按 u_size 推导（胶囊铺满整个滤镜区域）：
//   - 折射带高度 = 短边 * (10/56) * u_press（对应 MonetSU 在 56dp 胶囊里 lens(10.dp, 14.dp) 的比例）
//   - 折射强度   = 短边 * (14/56) * u_press，向胶囊内部收拢，中心区域完全不变
//   - 边缘按 7 段光谱做色散，四角彩边最明显
uniform vec2 u_size;
uniform float u_press;
uniform float u_dispersion;
uniform sampler2D u_texture;

out vec4 fragColor;

// 圆角矩形 SDF：返回点到边界的距离，形状内部为负。
float sdRoundedRect(vec2 p, vec2 halfSize, float radius) {
  vec2 corner = abs(p) - (halfSize - vec2(radius));
  float outside = length(max(corner, vec2(0.0))) - radius;
  float inside = min(max(corner.x, corner.y), 0.0);
  return outside + inside;
}

// 圆角矩形 SDF 的梯度方向（朝外），与 Kyant 的 gradSdRoundedRect 同式。
vec2 gradSdRoundedRect(vec2 p, vec2 halfSize, float radius) {
  vec2 corner = abs(p) - (halfSize - vec2(radius));
  if (corner.x >= 0.0 || corner.y >= 0.0) {
    return sign(p) * normalize(max(corner, vec2(0.0)));
  }
  float gradX = step(corner.y, corner.x);
  return sign(p) * vec2(gradX, 1.0 - gradX);
}

void main() {
  vec2 size = u_size;
  vec2 coord = FlutterFragCoord().xy;
  vec2 halfSize = size * 0.5;
  vec2 p = coord - halfSize;
  float radius = min(halfSize.x, halfSize.y);
  float sd = sdRoundedRect(p, halfSize, radius);
  float shortSide = min(size.x, size.y);
  // MonetSU 的透镜盒为 56dp 高、折射带 10dp、折射强度 14dp；这里按短边比例换算，
  // 无论纹理分辨率多少，比例都一致。
  float refractionHeight = shortSide * (10.0 / 56.0) * u_press;
  float refractionAmount = shortSide * (14.0 / 56.0) * u_press;
  // 默认原样采样：中心区域（离边缘超过折射带）完全不变。
  vec4 color = texture(u_texture, coord / size);
  if (refractionHeight > 0.0 && -sd < refractionHeight) {
    // 越靠近边缘弯曲越强：t 在边界为 1、在折射带内缘为 0。
    float t = clamp(1.0 + sd / refractionHeight, 0.0, 1.0);
    float circleMap = 1.0 - sqrt(1.0 - t * t);
    // 负号让采样点朝胶囊内部收拢，形成凸透镜式弯折（Kyant 传入的 refractionAmount 为负）。
    float d = circleMap * (-refractionAmount);
    vec2 grad = normalize(gradSdRoundedRect(p, halfSize, radius));
    vec2 refracted = coord + d * grad;
    if (u_dispersion > 0.5) {
      // 7 段光谱色散：对角线方向偏移最大，四角彩边最明显。
      float dispersionIntensity = (p.x * p.y) / max(1.0, halfSize.x * halfSize.y);
      vec2 dispersed = d * grad * dispersionIntensity;
      vec4 acc = vec4(0.0);
      vec4 s1 = texture(u_texture, (refracted + dispersed) / size);
      acc.r += s1.r / 3.5;
      acc.a += s1.a / 7.0;
      vec4 s2 = texture(u_texture, (refracted + dispersed * (2.0 / 3.0)) / size);
      acc.r += s2.r / 3.5;
      acc.g += s2.g / 7.0;
      acc.a += s2.a / 7.0;
      vec4 s3 = texture(u_texture, (refracted + dispersed * (1.0 / 3.0)) / size);
      acc.r += s3.r / 3.5;
      acc.g += s3.g / 3.5;
      acc.a += s3.a / 7.0;
      vec4 s4 = texture(u_texture, refracted / size);
      acc.g += s4.g / 3.5;
      acc.a += s4.a / 7.0;
      vec4 s5 = texture(u_texture, (refracted - dispersed * (1.0 / 3.0)) / size);
      acc.g += s5.g / 3.5;
      acc.b += s5.b / 3.0;
      acc.a += s5.a / 7.0;
      vec4 s6 = texture(u_texture, (refracted - dispersed * (2.0 / 3.0)) / size);
      acc.b += s6.b / 3.0;
      acc.a += s6.a / 7.0;
      vec4 s7 = texture(u_texture, (refracted - dispersed) / size);
      acc.r += s7.r / 7.0;
      acc.b += s7.b / 3.0;
      acc.a += s7.a / 7.0;
      color = acc;
    } else {
      color = texture(u_texture, refracted / size);
    }
  }
  fragColor = color;
}
