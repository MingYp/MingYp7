// ─────────────────────────────────────────────────────────────
// 文件：lib/toolbox/hdr_settings_page.dart
// 职责：HDR 玻璃高光设置页：总开关、底栏玻璃高光亮度、玻璃卡片高光亮度（含重置）。
// 对外入口：HdrSettingsPage，由「我的」卡片入口传入根应用持有的 ToolboxController。
// 取舍：拖动滑块时只改本地显示值，松手才提交保存，避免连续写库；重置立即提交默认值。
//       总开关关闭时亮度滑块禁用；亮度参数经壳层 LiquidGlassHdr 传给玻璃组件。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import '../theme/app_widgets.dart';
import 'toolbox_controller.dart';
import 'toolbox_domain.dart';

/// HDR 玻璃高光设置页。
class HdrSettingsPage extends StatefulWidget {
  /// 构造：注入根应用持有的设置控制器。
  const HdrSettingsPage({super.key, required this.controller});

  /// 壳层设置控制器，保存成功后由壳层立即应用到全部玻璃组件。
  final ToolboxController controller;

  /// 创建 HDR 设置页状态。
  @override
  State<HdrSettingsPage> createState() => _HdrSettingsPageState();
}

/// HDR 设置页状态：保存两个滑块的本地显示值，松手或重置时写回控制器。
class _HdrSettingsPageState extends State<HdrSettingsPage> {
  // 与领域默认值保持一致：底栏 30%、玻璃卡片 50%、拖动胶囊透明度 80%。
  static const double _defaultDock = 0.30;
  static const double _defaultCard = 0.50;
  static const double _defaultTransparency = 0.80;

  // 滑块本地显示值：拖动过程中即时跟手，松手才提交保存。
  late double _dock;
  late double _card;
  late double _transparency;

  /// 从当前偏好初始化三个滑块的显示值。
  @override
  void initState() {
    super.initState();
    _dock = widget.controller.preferences.hdrDockBrightness;
    _card = widget.controller.preferences.hdrCardBrightness;
    _transparency = widget.controller.preferences.dockLensTransparency;
  }

  /// 重置底栏亮度：本地值与控制器一起回到默认 30%。
  Future<void> _resetDock() async {
    setState(() => _dock = _defaultDock);
    await widget.controller.setHdrDockBrightness(_defaultDock);
  }

  /// 重置玻璃卡片亮度：本地值与控制器一起回到默认 50%。
  Future<void> _resetCard() async {
    setState(() => _card = _defaultCard);
    await widget.controller.setHdrCardBrightness(_defaultCard);
  }

  /// 重置拖动胶囊透明度：本地值与控制器一起回到默认 80%。
  Future<void> _resetTransparency() async {
    setState(() => _transparency = _defaultTransparency);
    await widget.controller.setDockLensTransparency(_defaultTransparency);
  }

  /// 构建总开关、两个亮度滑块与说明文字。
  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: widget.controller,
    builder: (BuildContext context, Widget? child) {
      final ToolboxController controller = widget.controller;
      final ToolboxPreferences preferences = controller.preferences;
      final bool ready = controller.loaded && !controller.busy;
      final bool hdrOn = preferences.hdrHighlightsEnabled;
      // 只有总开关开启且控制器可用时亮度滑块才可调。
      final bool sliderEnabled = ready && hdrOn;
      return Scaffold(
        appBar: AppBar(title: const Text('HDR 玻璃高光')),
        body: SafeArea(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 720),
              child: ListView(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
                children: <Widget>[
                  // 保存失败提示：原设置保持不变，提示用户重新操作。
                  if (controller.error != null) ...<Widget>[
                    Card(
                      margin: EdgeInsets.zero,
                      child: Padding(
                        padding: const EdgeInsets.all(16),
                        child: Text(controller.error!),
                      ),
                    ),
                    const SizedBox(height: 16),
                  ],
                  // ── 总开关 ──
                  Card(
                    margin: EdgeInsets.zero,
                    clipBehavior: Clip.antiAlias,
                    child: SwitchListTile(
                      title: const Text('HDR 玻璃高光'),
                      subtitle: const Text('增强玻璃边缘，以及拖动底栏时浮起透镜的折射高光'),
                      value: hdrOn,
                      onChanged: ready
                          ? (bool value) => controller.setHdrHighlightsEnabled(value)
                          : null,
                    ),
                  ),
                  const AppCaption('关闭后底栏与玻璃卡片回到基础高光亮度；下方亮度滑块仅在开启时生效。'),
                  const SizedBox(height: 16),
                  // ── 亮度滑块：底栏 + 玻璃卡片 ──
                  Card(
                    margin: EdgeInsets.zero,
                    clipBehavior: Clip.antiAlias,
                    child: Column(
                      children: <Widget>[
                        _HdrSliderTile(
                          title: '底栏玻璃高光亮度',
                          value: _dock,
                          enabled: sliderEnabled,
                          onChanged: (double value) => setState(() => _dock = value),
                          onChangeEnd: (double value) =>
                              controller.setHdrDockBrightness(value),
                          onReset: sliderEnabled ? _resetDock : null,
                        ),
                        const Divider(height: 1, indent: 16, endIndent: 16),
                        _HdrSliderTile(
                          title: '玻璃卡片高光亮度',
                          value: _card,
                          enabled: sliderEnabled,
                          onChanged: (double value) => setState(() => _card = value),
                          onChangeEnd: (double value) =>
                              controller.setHdrCardBrightness(value),
                          onReset: sliderEnabled ? _resetCard : null,
                        ),
                      ],
                    ),
                  ),
                  const AppCaption('底栏作用于底部导航底座与浮起透镜的边缘高光与色散；玻璃卡片作用于首页助手卡、二维码卡、对话卡与工具格等玻璃面板。'),
                  const SizedBox(height: 16),
                  // ── 底栏拖动胶囊：透明度独立于 HDR 总开关 ──
                  const AppSectionTitle('底栏拖动胶囊'),
                  const SizedBox(height: 8),
                  Card(
                    margin: EdgeInsets.zero,
                    clipBehavior: Clip.antiAlias,
                    child: _HdrSliderTile(
                      title: '拖动胶囊透明度',
                      value: _transparency,
                      enabled: ready,
                      onChanged: (double value) =>
                          setState(() => _transparency = value),
                      onChangeEnd: (double value) =>
                          controller.setDockLensTransparency(value),
                      onReset: ready ? _resetTransparency : null,
                    ),
                  ),
                  const AppCaption('拖动底栏浮起胶囊时的通透程度：100% 最透明（只留折射与边缘高光），0% 近乎不透明的乳白玻璃。'),
                  // 保存进行中：底部进度条提示正在写入。
                  if (controller.busy)
                    const Padding(
                      padding: EdgeInsets.only(top: 12),
                      child: LinearProgressIndicator(),
                    ),
                ],
              ),
            ),
          ),
        ),
      );
    },
  );
}

/// 单个 HDR 亮度滑块行：标题、百分比、重置按钮与滑块。
class _HdrSliderTile extends StatelessWidget {
  /// 构造：标题、当前值 0..1、是否可调与三个回调。
  const _HdrSliderTile({
    required this.title,
    required this.value,
    required this.enabled,
    required this.onChanged,
    required this.onChangeEnd,
    required this.onReset,
  });

  /// 滑块标题。
  final String title;

  /// 当前亮度 0..1。
  final double value;

  /// 是否可调（总开关关闭或控制器忙碌时禁用）。
  final bool enabled;

  /// 拖动过程中回调（只改本地显示值）。
  final ValueChanged<double> onChanged;

  /// 松手时回调（提交保存）。
  final ValueChanged<double> onChangeEnd;

  /// 重置按钮回调；为空时按钮禁用。
  final VoidCallback? onReset;

  /// 构建标题行与滑块。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 8, 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(child: Text(title, style: theme.textTheme.bodyLarge)),
              // 百分比显示当前亮度，四舍五入到整数。
              Text(
                '${(value * 100).round()}%',
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
              TextButton(
                onPressed: onReset,
                child: const Text('重置'),
              ),
            ],
          ),
          Slider(
            value: value.clamp(0.0, 1.0),
            // 分 20 档，每档 5%，拖动跟手且不会过于细碎。
            divisions: 20,
            label: '${(value * 100).round()}%',
            onChanged: enabled ? onChanged : null,
            onChangeEnd: enabled ? onChangeEnd : null,
          ),
        ],
      ),
    );
  }
}
