# 构建 146：底栏拖动手感对齐 MonetSU（实现明细归档）

> 2026-12-28。版本 `0.6.6+146`。用户反馈「拖动的液态胶囊感觉有点怪」，逐条对照 MonetSU `DampedDragAnimation.kt` / `LiquidBottomTabs.kt` 修正拖动相关手感参数。仍不含 AI 逻辑。

## 1. 对照源码发现的差异

1. **拉伸速度没有归一化**：MonetSU `DampedDragAnimation.updateVelocity()` 为 `velocityTracker.calculateVelocity().x / (valueRange.endInclusive - valueRange.start)`，即「整条导航栏比例/秒」；之前直接用 tab/秒，拉伸幅度被放大 (项数-1) 倍（4 项时约 3 倍），拖动时胶囊一胀一缩。
2. **停手时拉伸目标被归零**：之前拖动 Ticker 在 80ms 无新事件时把目标速度归零，停手胶囊先缩回、再动又胀开；MonetSU 拖动中停手保持上一次目标速度，只在松手后由 `velocityAnimation` spring(0.5, 300) 衰减到 0。
3. **按压/回落弹簧**：MonetSU `pressProgressAnimationSpec = spring(1f, 1000f, 0.001f)` 按下与回落共用；之前按下/回落分别用了 (0.92, 1450) 与 (0.76, 460)，回落过弹。
4. **回落时机阈值**：MonetSU 在 `|value - target| < 全行程 × 2.5%` 时开始回落；之前是固定 0.025（绝对值，晚于 MonetSU）。
5. **缺少底栏橡皮筋位移**：MonetSU 拖动时累计 `panelDrag`（限制 ±dockWidth），`panelOffset = 4.dp * sign * EaseOut(|panelDrag/dockWidth|)`，整条底栏（底座、图标、选中胶囊、透镜）一起轻微横移，松手 `settlePanel()` 用 `spring(0.73, 360)` 弹回 0。

## 2. 修正（构建 146）

- `_onDragUpdate`：瞬时速度换算为「tab/秒 ÷ (项数-1)」并限幅 ±3.0；同时累计 `details.delta.dx` 到 `_panelDrag`（限制 ±`_dockWidth`）。
- `_onDragTick`：保留 0.12s 时间常数一阶低通，删除停手 80ms 归零逻辑；松手/取消仍由 `_decayVelocity()`（spring(0.5, 300)）衰减到 0。
- `_setPress`：按下与回落统一 `spring(1.0, 1000)`。
- `_onValueTick`：回落阈值改为 `0.025 × (项数-1)`。
- 新增 `_panelCtrl` 与 `_settlePanel()`（`spring(0.73, 360)`）；build 中 `panelOffset = 4.0 * sign * (1 - (1-|f|)^3)`，用 `Transform.translate` 包住整个底栏 Stack，指针高光坐标同步扣除 `panelOffset`。
- 透镜显象、1:1 图标、透镜着色器、选中浅灰高亮均保持不变。

## 3. 编译验证与未决项

- 统计（`scripts/check-project-stats.ps1`）：Dart 383 文件 / 139157 行，Kotlin 41 文件 / 12104 行；`modules=9`、`featureDirs=10`；运行依赖 22、开发依赖 2。
- 编译验证：`flutter analyze` 零 error 零 warning（440 条 info 均为既有 `flutter/material.dart` 弃用类提示）；`flutter build apk --debug` 成功且着色器无编译警告；Debug APK 已覆盖安装到模拟器 `emulator-5554`（versionCode 146 / 0.6.6）；模拟器 adb 拖动截图确认透镜显象仍正常。
- 未决：MonetSU 图三的 HDR 玻璃高光/亮度设置是否移植；AI 对话功能尚未开始。
