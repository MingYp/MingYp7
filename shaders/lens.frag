#include <flutter/runtime_effect.glsl>

// 液态玻璃底栏「浮起胶囊」透镜折射着色器。
// 公式对齐 MonetSU 使用的 Kyant AndroidLiquidGlass：
//   RoundedRectRefractionWithDispersionShaderString + Lens.kt（refractionAmount 取负值）。
// 引擎填入：u_size（滤镜纹理尺寸，vec2）、u_texture（输入纹理）。
// Dart 写入：u_height（折射带高度 px）、u_amount（折射强度 px）、u_dispersion（色散开关 0/1）、
//           u_halfSize（胶囊半宽/半高 px）、u_center（胶囊中心在纹理里的位置 px）。
// 效果：中心区域原样采样；只有靠近胶囊边缘的一圈向胶囊内部折射（凸透镜式弯折），
//       并沿对角线方向做 7 段光谱色散，边缘四角出现青紫彩边。
uniform vec2 u_size;
uniform float u_height;
uniform float u_amount;
uniform float u_dispersion;
uniform vec2 u_halfSize;
uniform vec2 u_center;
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
  vec2 halfSize = u_halfSize;
  vec2 p = coord - u_center;
  float radius = min(halfSize.x, halfSize.y);
  float sd = sdRoundedRect(p, halfSize, radius);
  // 默认原样采样：中心区域（离边缘超过折射带）与无折射时都走这里。
  vec4 color = texture(u_texture, coord / size);
  if (u_height > 0.0 && -sd < u_height) {
    // 越靠近边缘弯曲越强：t 在边界为 1、在折射带内缘为 0。
    float t = clamp(1.0 + sd / u_height, 0.0, 1.0);
    float circleMap = 1.0 - sqrt(1.0 - t * t);
    // 负号让采样点朝胶囊内部收拢，形成凸透镜式弯折（Kyant 传入的 refractionAmount 为负）。
    float d = circleMap * (-u_amount);
    float gradRadius = min(radius * 1.5, min(halfSize.x, halfSize.y));
    vec2 grad = normalize(gradSdRoundedRect(p, halfSize, gradRadius));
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
