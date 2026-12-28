#include <flutter/runtime_effect.glsl>

// 液态玻璃底部导航「浮起胶囊」的透镜折射着色器（供 ImageFilter.shader 使用）。
// 引擎会把第一个 vec2 uniform 填成滤镜区域尺寸，把第一个 sampler 填成输入纹理。
// 其余 uniform 由 Dart 侧按声明顺序写入：
//   u_press    按压进度 0..1
//   u_shift    色散最大偏移（像素）
//   u_halfSize 胶囊半宽/半高（像素，胶囊坐标系）
//   u_center   胶囊中心在纹理里的位置（像素，左上角原点）
// 通过 u_center / u_halfSize，同一份着色器既能处理「胶囊大小的背景纹理」，
// 也能处理「整条导航栏大小的图标副本纹理」，让图标副本也能在透镜区域发生折射与色散。
uniform vec2 u_size;
uniform float u_press;
uniform float u_shift;
uniform vec2 u_halfSize;
uniform vec2 u_center;
uniform sampler2D u_texture;

out vec4 fragColor;

void main() {
  vec2 size = u_size;
  vec2 coord = FlutterFragCoord().xy;
  // Impeller 的 OpenGL(ES) 后端 y 轴方向相反，采样前先翻转坐标避免上下颠倒。
#ifdef IMPELLER_TARGET_OPENGLES
  coord.y = size.y - coord.y;
#endif
  vec2 halfSize = u_halfSize;
  // 以胶囊中心为原点的坐标，用来求到胶囊中轴线段的距离。
  vec2 p = coord - u_center;
  float radius = min(halfSize.x, halfSize.y);
  vec2 line = halfSize - vec2(radius);
  vec2 delta = p - clamp(p, -line, line);
  float len = length(delta);
  // 折射只发生在靠近边缘的一圈（高度为短边的 18%），中心区域原样采样。
  float bandHeight = min(halfSize.x, halfSize.y) * 0.18;
  float inside = radius - len;
  // 默认直接采样原图；只在边缘折射带内改写为带色散的折射采样结果。
  // 注意：着色器内只用单个出口赋值，避免 Windows 上多 return + 采样器组合的编译问题。
  vec4 color = texture(u_texture, coord / size);
  if (inside < bandHeight && len >= 0.001) {
    // 越靠近边缘弯曲越强：d = amount * (1 - sqrt(1 - t^2))，与 MonetSU 的 CapsuleLens 同式。
    float t = clamp(1.0 - inside / bandHeight, 0.0, 1.0);
    float amount = min(halfSize.x, halfSize.y) * mix(0.26, 0.39, u_press);
    float d = amount * (1.0 - sqrt(1.0 - t * t));
    vec2 normal = delta / len;
    // 色散偏移：在圆角对角线方向给红蓝通道相反的微小采样偏移，模拟玻璃边缘彩边。
    float diagonal = (p.x * p.y) / max(1.0, halfSize.x * halfSize.y);
    vec2 split = normal * clamp(d * diagonal * 0.20, -u_shift, u_shift);
    vec2 baseUv = (coord - d * normal) / size;
    vec2 redUv = (coord - d * normal - split) / size;
    vec2 blueUv = (coord - d * normal + split) / size;
    vec4 center = texture(u_texture, baseUv);
    vec4 red = texture(u_texture, redUv);
    vec4 blue = texture(u_texture, blueUv);
    float alpha = max(center.a, max(red.a, blue.a));
    vec3 rgb = mix(center.rgb, vec3(red.r, center.g, blue.b), 0.72);
    color = vec4(rgb, alpha);
  }
  fragColor = color;
}
