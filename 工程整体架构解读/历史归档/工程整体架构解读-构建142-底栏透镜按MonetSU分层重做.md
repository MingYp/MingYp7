# 构建 142：底栏透镜按 MonetSU 分层重做（实现明细归档）

> 2026-12-28。版本 `0.6.2+142`。用户反馈构建 141 拖动仍「绝对不对」，要求再看源码；本次严格按本地 MonetSU 源码 `glass/LiquidBottomTabs.kt` 的分层与参数重做透镜。仍不含 AI 逻辑。

## 1. MonetSU 源码的分层结论（LiquidBottomTabs.kt）

- 透镜盒是 **56dp 高的胶囊**（`selectionPosition`：height 56、宽度 = 单 Tab 宽），通过 `layerBlock = scaleSelection` 放大到 78/56 并做拖动拉伸。
- 浮起时透镜 `drawBackdrop` 的采样源 `refractedTabs = combined(backdrop, dockSurfaceBackdrop, dockRimBackdrop, tabsBackdrop)`：
  - `dockSurfaceBackdrop`：底座表面（已模糊 + regularGlass 材质，**不含图标**）；
  - `tabsBackdrop`：**强调色图标层**（`reflection = true` 的 Row，全部图标用选中强调色、alpha 0 录制，单项缩放 1.2）；
  - 透镜效果只有 `lens(10dp * progress, 14dp * progress, chromaticAberration = true)`，没有额外白底；表面只叠 `onDrawSurface = 黑色 3% * progress`，另有 `InnerShadow(radius 8dp * progress, alpha = progress)`、`highlight`、`shadow(alpha = progress)` 与 rim。
- 正常图标层在透镜之下；透镜采样的是独立录制的底座表面 + 强调色层，因此透镜内只有一份强调色图标，不会出现黑色正常图标与副本叠加。

## 2. 上一版（141）为什么不对

- 用 `ImageFiltered(ImageFilter.shader)` 给整条导航栏大小的图标副本单独套着色器：该滤镜纹理范围与 `ImageFiltered` 裁剪后的实际纹理不一定等于整条导航栏尺寸，几何容易错位；同时透镜又铺了一层乳白渐变底，把折射画面洗成「一片模糊」。
- 透镜背景采样的是「底座 + 页面」，而不是 MonetSU 那种「底座表面 + 强调色图标层」的组合。

## 3. 本次重做

- **层序**：底座玻璃 → 静止高亮（浮起淡出）→ 正常图标（透镜胶囊处挖空 `_LensCutoutClipper`）→ **强调色图标层**（`_LensCapsuleClipper` 只保留透镜胶囊范围、`scale: 1` 不放大、颜色全部为强调色、画在透镜之前）→ 透镜。
- **透镜只保留一张滤镜**：`BackdropFilter(ImageFilter.shader)` 直接采样下方已画好的「底座磨砂玻璃 + 强调色图标层」，中心原样、靠边折射扭曲并 7 段色散；不再绘制图标副本，也不再铺乳白底（只叠黑色 3% * press，对应 MonetSU `onDrawSurface`）。
- **着色器简化并自洽**：uniform 只剩 `u_size`（引擎填）、`u_press`、`u_dispersion`（Dart 填 `setFloat(2..3)`）、`u_texture`（引擎填）；几何全部由 `u_size` 推导（胶囊铺满滤镜区域）：折射带 = 短边 × `10/56` × press、折射强度 = 短边 × `14/56` × press，不再依赖 dpr / 逻辑像素换算；SDF 梯度与 7 段色散公式保持 Kyant `RoundedRectRefractionWithDispersionShaderString`。
- 高光/内阴影微调：内阴影 alpha 0.22 × press、半径 8 × press（对应 InnerShadow radius 8dp）；指针反光减弱到 0.22 × press。
- 拖动速度平滑（Ticker 时间常数 0.12s）、弹簧参数、选中浅灰高亮保持不变。

## 4. 涉及文件

- `shaders/lens.frag`：简化为 `u_press` / `u_dispersion` 两个自定义 uniform，几何按 `u_size` 推导。
- `lib/theme/liquid_glass.dart`：新增 `_LensCapsuleClipper`；强调色图标层移到透镜之前；`_SelectionLens` 去掉图标副本与乳白底；删除 `_buildGlyphCopy` 与图标副本滤镜；内阴影/反光参数微调。
- `pubspec.yaml`：版本 `0.6.2+142`。

## 5. 编译验证与未决项

- 统计（`scripts/check-project-stats.ps1`）：Dart 383 文件 / 139104 行，Kotlin 41 文件 / 12104 行；`modules=9`、`featureDirs=10`；运行依赖 22、开发依赖 2。
- 编译验证：`flutter analyze` 零 error 零 warning（440 条 info 均为既有 `flutter/material.dart` 弃用类提示）；`flutter build apk --debug` 成功且着色器无编译警告；Debug APK 已覆盖安装到模拟器 `emulator-5554`（versionCode 142 / 0.6.2）。
- 未做功能验收（归用户）：拖动浮起时是否呈现图二的灰色透明玻璃 + 蓝色图标（中心清晰不变形、靠边扭曲带彩边）、不再糊成一片、胶囊大小平滑。
- 未决：MonetSU 图三的 HDR 玻璃高光/亮度设置是否移植；AI 对话功能尚未开始。
