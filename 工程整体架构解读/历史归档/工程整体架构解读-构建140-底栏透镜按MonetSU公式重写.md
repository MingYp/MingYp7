# 构建 140：底栏透镜按 MonetSU / Kyant 公式重写（实现明细归档）

> 2026-12-28。版本 `0.6.0+140`。针对用户反馈「上下反了、图标不要放大、液态玻璃中间与边缘显象不同、边缘要扭曲图标」，直接对照本地 MonetSU 源码（`C:\Users\pming\Downloads\MonetSU-main`）与 Kyant AndroidLiquidGlass 的 `Lens.kt` / `Shaders.kt` 重写透镜实现。仍不含 AI 逻辑。

## 1. 根因与修正

- **上下颠倒**：模拟器日志确认 Flutter 使用 `Impeller rendering backend (OpenGLES)`；上一版着色器按文档在 `IMPELLER_TARGET_OPENGLES` 下翻转了 y 轴，实测该环境下滤镜输入纹理与 `FlutterFragCoord` 方向一致，翻转反而把透镜内画面上下颠倒。现移除 y 轴翻转，直接 `coord = FlutterFragCoord().xy`、`uv = coord / u_size`。
- **图标被放大**：上一版把透镜整体放进 `Transform.scale(56→78)` 又把图标副本额外乘 1.2 与 `1+0.18*press`，图标被放大近两倍。现透镜**不用 Transform 缩放**，直接按放大后的尺寸（`tabWidth*scaleX × 56*scaleY`）布局；图标副本在导航栏坐标系里 1:1 平移对齐到透镜中心、`scale: 1`，中心区域与正常图标完全重合、不变形不放大。
- **折射公式对齐 Kyant `Lens.kt` + `RoundedRectRefractionWithDispersionShaderString`**：
  - `shaders/lens.frag` 重写：圆角矩形 SDF + SDF 梯度（`gradSdRoundedRect`，`gradRadius = min(radius*1.5, min(halfW, halfH))`）；
  - 折射带 `refractionHeight = 10dp * press * scaleY`、折射强度 `refractionAmount = 14dp * press * scaleY`（同 MonetSU `lens(10.dp * progress, 14.dp * progress, chromaticAberration = true)`，Kyant 内部取负值让采样向胶囊内部收拢，形成凸透镜弯折）；中心区域（离边缘超过折射带）原样采样；
  - 色散用 7 段光谱采样（红橙黄绿青蓝紫，`dispersionIntensity = (p.x*p.y)/(halfW*halfH)`），四角彩边最明显；
  - uniform 顺序：`u_size`（引擎填，vec2）、`u_height`、`u_amount`、`u_dispersion`、`u_halfSize`、`u_center`（Dart 写入 `setFloat(2..8)`）、`u_texture`（引擎填）；单出口无 early return，构建无着色器警告。
- **透镜背景不再额外模糊**：底座本身已是磨砂玻璃，MonetSU 的透镜层只做折射 + 色散（采样已模糊的底座表面）；现背景滤镜直接用 `ImageFilter.shader`，无着色器时退回纯模糊。
- 图标副本改为强调色重画整条导航栏图标（尺寸与正常图标一致），经同一透镜着色器折射后叠在玻璃底上；正常图标层不再做淡出，蓝副本在透镜内覆盖黑图标，边缘由折射产生弯折与彩边。
- 选中态浅灰高亮、浮起 56→78、拖动拉伸、弹簧参数保持构建 139 的实现。

## 2. 涉及文件

- `shaders/lens.frag`：按 Kyant 公式重写（SDF 折射 + 7 段色散 + 无 y 翻转）。
- `lib/theme/liquid_glass.dart`：`GlassPillNavBar` 透镜改为按放大后尺寸直接布局（无 Transform.scale）；滤镜参数改为 height/amount/dispersion/halfSize/center；`_buildGlyphCopy` 1:1 平移对齐、不缩放；`_SelectionLens` 增加 `radius` 参数；正常图标层移除淡出包裹。
- `pubspec.yaml`：版本 `0.6.0+140`。

## 3. 编译验证与未决项

- 统计（`scripts/check-project-stats.ps1`）：Dart 383 文件 / 139073 行，Kotlin 41 文件 / 12104 行；`modules=9`、`featureDirs=10`；运行依赖 22、开发依赖 2。
- 编译验证：`flutter analyze` 零 error 零 warning（440 条 info 均为既有 `flutter/material.dart` 弃用类提示）；`flutter build apk --debug` 成功且 `shaders/lens.frag` 无编译警告；Debug APK 已覆盖安装到模拟器 `emulator-5554`（versionCode 140 / 0.6.0）。
- 未做功能验收（归用户）：透镜方向是否正立、图标是否保持原尺寸、中心不变形、边缘扭曲与彩边观感、拖动拉伸与弹簧手感、深色模式、着色器降级路径。
- 未决：MonetSU 图三的 HDR 玻璃高光/亮度设置是否移植，仍待用户决定；AI 对话功能尚未开始。
