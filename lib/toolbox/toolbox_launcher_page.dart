// ─────────────────────────────────────────────────────────────
// 职责：桌面图标与名称的设置页。预览桌面入口、在内置图标之间切换、填写自定义名称、导入图片，
//       并把自定义入口的系统限制讲清楚。
// 对外入口：ToolboxLauncherPage，由工具箱设置页打开；设置值经根应用持有的 ToolboxController 保存。
// 取舍：设置值归控制器、桌面改动归平台层，页面只负责按正确顺序把两者串起来。
//       内置图标：先保存再切换，立即生效，没有确认框。
//       自定义：先保存，再请系统弹确认框；用户取消或桌面不支持时，桌面上仍只有原来的内置图标。
//       桌面上任何时刻只留一个入口：自定义快捷方式确认添加到桌面之后才隐藏内置图标；
//       快捷方式被用户删掉后，下次打开应用、开机或更新时自动恢复内置图标。
//       顶部预览以系统实况为准而不是以设置为准，所以用户在确认框里点了什么，回到本页都能看到真实结果。
// ─────────────────────────────────────────────────────────────

import 'dart:async';
import 'dart:math' as math;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../theme/app_theme.dart';
import '../theme/app_widgets.dart';
import 'toolbox_controller.dart';
import 'toolbox_domain.dart';
import 'toolbox_launcher_client.dart';

// #region 图标预览
// 桌面会把图标裁成圆角方形。这里用同样的比例裁切，预览和桌面上的样子一致。
const double _maskRadius = 0.28;

/// 一张桌面图标的预览。浅色图标加一圈细边，否则在浅色页面背景上看不出轮廓。
class _IconFrame extends StatelessWidget {
  /// 构造：size 是预览边长，child 是要显示的图标内容。
  const _IconFrame({required this.size, required this.child});

  /// 预览边长；圆角与边框都按它等比缩放。
  final double size;

  /// 图标内容（内置资源或用户导入的图片）。
  final Widget child;

  /// 预览外框：圆角裁切 + 一圈细边。
  ///
  /// 边框不是装饰：浅色图标放在浅色页面背景上会看不出轮廓，
  /// 加一圈 outlineVariant 才能分辨图标边界。
  @override
  Widget build(BuildContext context) {
    final BorderRadius radius = BorderRadius.circular(size * _maskRadius);
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        borderRadius: radius,
        border: Border.all(color: Theme.of(context).colorScheme.outlineVariant),
      ),
      child: ClipRRect(borderRadius: radius, child: child),
    );
  }
}

/// 内置图标的预览：直接用随应用打包的那张图，它就是桌面可见区域的原始画面。
class _BuiltinIconImage extends StatelessWidget {
  /// 构造：icon 是要预览的内置图标，size 是显示边长。
  const _BuiltinIconImage({required this.icon, required this.size});

  /// 内置图标枚举，决定用哪个打包资源。
  final ToolboxLauncherIcon icon;

  /// 预览边长。
  final double size;

  /// 直接显示随应用打包的图标资源。
  ///
  /// 打包资源就是桌面可见区域的原始画面，所以预览不需要额外裁切或缩放，
  /// `cover` 即可做到所见即所得。
  @override
  Widget build(BuildContext context) => _IconFrame(
    size: size,
    child: Image.asset(
      icon.asset,
      fit: BoxFit.cover,
      excludeFromSemantics: true,
      filterQuality: FilterQuality.medium,
    ),
  );
}

/// 导入图片的预览。按摆放方式模拟桌面的裁切，所见即所得。
class _CustomIconImage extends StatelessWidget {
  /// 构造：image 是用户导入的图，fit 是摆放方式，background 是底色。
  const _CustomIconImage({
    required this.image,
    required this.fit,
    required this.background,
    required this.size,
  });

  /// 用户导入的图片数据源。
  final ImageProvider image;

  /// 摆放方式：完整显示还是铺满。
  final ToolboxIconFit fit;

  /// 底色（ARGB 整数），铺不满时露出的背景色。
  final int background;

  /// 预览边长。
  final double size;

  /// 按真实桌面裁切规则模拟预览：所见即所得。
  ///
  /// 关键在于按安卓自适应图标的实际安全区换算缩放比例，
  /// 否则预览看着完整、装到桌面上却被圆形遮罩裁掉一角。
  @override
  Widget build(BuildContext context) {
    // 桌面可见区是图标画布正中约 72/108，安全区是直径 66/108 的圆。
    // 「完整显示」把图缩到这个圆的内接正方形（占可见区的 66/72/√2），连圆形桌面也裁不到内容。
    final double inset = size * (1 - 66 / 72 * math.sqrt1_2) / 2;
    return _IconFrame(
      size: size,
      child: ColoredBox(
        color: Color(background),
        child: fit == ToolboxIconFit.contain
            ? Padding(
                padding: EdgeInsets.all(inset),
                child: Image(
                  image: image,
                  fit: BoxFit.cover,
                  filterQuality: FilterQuality.medium,
                ),
              )
            // 「裁切铺满」时图片铺满整个画布，桌面只露出中央部分，所以预览同样放大后再裁。
            : Transform.scale(
                scale: 108 / 72,
                child: Image(
                  image: image,
                  fit: BoxFit.cover,
                  filterQuality: FilterQuality.medium,
                ),
              ),
      ),
    );
  }
}
// #endregion

// #region 设置页
/// 桌面图标与名称的设置页；不自己保存任何东西，改动都经过传入的控制器。
class ToolboxLauncherPage extends StatefulWidget {
  /// 构造：controller 由根应用持有，本页只读它并把改动交回去。
  const ToolboxLauncherPage({super.key, required this.controller});

  /// 由根应用管理生命周期，本页关闭时不会释放它。
  final ToolboxController controller;

  /// 创建设置页状态；编辑中的名称、图标与图片都活在下面那个 State 里。
  @override
  State<ToolboxLauncherPage> createState() => _ToolboxLauncherPageState();
}

/// 桌面图标与名称设置页的状态：编辑草稿 + 桌面实况 + 操作反馈。
///
/// 本页**不自己保存任何东西**：所有改动都通过传入的 controller 落到设置里，
/// 这样首页与设置页共享同一份状态，不会出现两处显示不一致。
class _ToolboxLauncherPageState extends State<ToolboxLauncherPage>
    with WidgetsBindingObserver {
  // ---------------- 编辑中的内容 ----------------

  final TextEditingController _name = TextEditingController();

  /// 已导入图片的预览源；为 null 表示没有换图，自定义时沿用选中的内置图标。
  ImageProvider? _image;

  /// 选中的内置图标：内置模式下就是桌面图标，自定义且没换图时是快捷方式的图标。
  ToolboxLauncherIcon _icon = ToolboxLauncherIcon.dots;
  ToolboxIconFit _fit = ToolboxIconFit.cover;
  int _background = 0xFFF6F7F9;

  // ---------------- 桌面实况与操作反馈 ----------------

  LauncherStatus? _status;
  bool _busy = false;
  String? _notice;
  bool _noticeIsError = false;

  // 「完整显示」时可选的底色；名称仅供无障碍朗读。
  static const List<(String, int)> _backgrounds = <(String, int)>[
    ('浅灰', 0xFFF6F7F9),
    ('白色', 0xFFFFFFFF),
    ('淡雾蓝', 0xFFE2EAF4),
    ('雾蓝', 0xFF4F6F96),
    ('墨黑', 0xFF1B1F24),
    ('米色', 0xFFF3EDE3),
  ];

  /// 首帧前用已保存的设置预填编辑草稿，并加载桌面实况与图片预览。
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final ToolboxLauncher saved = widget.controller.preferences.launcher;
    _name.text = saved.name;
    _icon = saved.icon;
    _fit = saved.fit;
    _background = saved.background;
    unawaited(_load());
  }

  /// 销毁时摘观察者并释放名称控制器。
  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _name.dispose();
    super.dispose();
  }

  // 从系统确认框回到本页时桌面可能已经变了，重新读一次实况，顶部预览才会跟着更新。
  /// 应用回到前台：重新读一次桌面实况。
  ///
  /// 用户可能刚从「固定到桌面」的系统确认框回来，桌面已经变了，
  /// 不重读就会显示过期的状态。
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(_refreshStatus());
  }

  void _show(String message, {bool error = false}) {
  if (!mounted) return;
  // 页面还在才显示操作结果；错误与正常提示用不同底色区分。
  setState(() {
    _notice = message;
      _noticeIsError = error;
    });
  }

  // ---------------- 读取状态 ----------------

  /// 加载本页数据：先读桌面实况，再按需要读已导入图片的预览。
  ///
  /// 只有当前设置里确实有自定义图片时才请求预览字节，
  /// 避免每次进设置页都白白读一次图片。
  Future<void> _load() async {
    await _refreshStatus();
    if (!mounted || !widget.controller.preferences.launcher.hasImage) return;
    try {
      final Uint8List? bytes = await ToolboxLauncherClient.instance.imagePreview();
      if (mounted && bytes != null) setState(() => _image = MemoryImage(bytes));
    } catch (error) {
      _show(launcherErrorText(error), error: true);
    }
  }

  /// 从原生读取桌面图标实况（当前是哪套图标、快捷方式是否存在）。
  ///
  /// 失败不抛出，只显示这条错误：设置页其余功能仍可继续用。
  Future<void> _refreshStatus() async {
    try {
      final LauncherStatus status = await ToolboxLauncherClient.instance.status();
      if (mounted) setState(() => _status = status);
    } catch (error) {
      _show(launcherErrorText(error), error: true);
    }
  }

  // ---------------- 操作 ----------------

  /// 按钮期间禁止重复点击；结束时统一恢复。
  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _notice = null;
    });
    try {
      await action();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  // 设置保存成功才去动桌面。反过来做的话，保存失败时桌面已经换了，下次打开又会被改回去。
  Future<bool> _save(ToolboxLauncher launcher) async {
    final bool saved = await widget.controller.setLauncher(launcher);
    if (!saved) {
      _show(widget.controller.error ?? '桌面图标设置未保存，请重试', error: true);
    }
    return saved;
  }

  // 选内置图标等于回到「真实应用图标 + 默认名称」：自定义名称和导入的图片一并作废。
  Future<void> _applyBuiltin(ToolboxLauncherIcon icon) => _run(() async {
    final bool hadCustom = _status?.pinned == true;
    if (!await _save(ToolboxLauncher(icon: icon))) return;
    try {
      final ToolboxLauncherClient client = ToolboxLauncherClient.instance;
      await client.clearImage();
      await client.applyBuiltin(icon);
  if (!mounted) return;
  // 选了内置图标：清空自定义图片与名称，避免残留上一套自定义配置。
  setState(() {
        _icon = icon;
        _image = null;
        _name.clear();
      });
      // 桌面上已有的快捷方式应用删不掉，只能提醒用户自己清理，否则会出现两个图标。
      _show(
        hadCustom
            ? '已切回内置图标「${icon.label}」。桌面上原来的自定义图标需要你长按删除。'
            : '已切换为「${icon.label}」，桌面上立即生效。',
      );
    } catch (error) {
      _show(launcherErrorText(error), error: true);
    }
    await _refreshStatus();
  });

  /// 让用户从系统选择器挑一张图片作为图标。
  ///
  /// 先导入并拿到预览字节再更新界面：
  /// 导入失败时预览保持原样，不会出现「界面显示新图、实际没存上」的假象。
  Future<void> _pickImage() => _run(() async {
    final String? path;
    try {
      final PlatformFile? picked = await FilePicker.pickFile(
        type: FileType.image,
        dialogTitle: '选择桌面图标图片',
      );
      path = picked?.path;
    } on PlatformException {
      _show('选择图片失败，请重试', error: true);
      return;
    }
    // 用户在系统选择器里取消时没有路径，什么都不用做。
    if (path == null) return;
    try {
      final Uint8List bytes = await ToolboxLauncherClient.instance.importImage(
        path,
      );
      if (mounted) setState(() => _image = MemoryImage(bytes));
    } catch (error) {
      _show(launcherErrorText(error), error: true);
    }
  });

  /// 清除已导入的图片，回到使用内置图标的自定义快捷方式。
  Future<void> _removeImage() => _run(() async {
    try {
      await ToolboxLauncherClient.instance.clearImage();
      if (mounted) setState(() => _image = null);
    } catch (error) {
      _show(launcherErrorText(error), error: true);
    }
  });

  /// 把名称与图片作为自定义快捷方式放到桌面，原有的内置图标不动。已固定过时是原地更新。
  Future<void> _applyCustom() => _run(() async {
    final String name = _name.text.trim();
    final ImageProvider? image = _image;
    if (name.isEmpty && image == null) {
      _show('填写名称或选择图片后，才会生成自定义图标。', error: true);
      return;
    }
    if (_status?.pinSupported == false) {
      _show('当前桌面不支持自定义图标，已继续使用内置图标。', error: true);
      return;
    }
    final ToolboxLauncher draft = ToolboxLauncher(
      icon: _icon,
      name: name,
      hasImage: image != null,
      fit: _fit,
      background: _background,
    );
    if (!await _save(draft)) return;
    try {
      final LauncherPinResult result = await ToolboxLauncherClient.instance
          .requestCustom(
            name: name,
            fallbackIcon: _icon,
            fit: _fit,
            background: _background,
          );
      _show(
        result == LauncherPinResult.updated
            ? '已更新桌面上的图标和名称。'
            : '请在系统弹出的确认框里点「添加」。添加后桌面上只保留这个新图标；'
                  '如果原来的图标还留着，它已经失效，长按删除即可。',
      );
    } catch (error) {
      _show(launcherErrorText(error), error: true);
    }
    await _refreshStatus();
  });

  // ---------------- 界面 ----------------

  /// 桌面图标设置页布局：当前入口预览 + 状态提示 + 内置图标 + 自定义名称与图片。
  ///
  /// 用 AnimatedBuilder 监听控制器：切换图标或应用自定义时自动重建；
  /// 状态提示（如「需要 Android 8 以上」）单独一块，出错时用错误色。
  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: widget.controller,
    builder: (BuildContext context, Widget? child) {
      final ToolboxLauncher saved = widget.controller.preferences.launcher;
      return Scaffold(
        appBar: AppBar(title: const Text('桌面图标与名称')),
        body: SafeArea(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 720),
              child: ListView(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
                children: <Widget>[
                  // 顶部预览卡片：桌面上此刻真正生效的那一个入口。
                  _currentCard(saved),
                  // 状态/错误提示卡片：只在有内容时显示。
                  if (_notice != null) ...<Widget>[
                    const SizedBox(height: 12),
                    _noticeCard(),
                  ],
                  const SizedBox(height: 24),
                  // 内置图标区：选一个立即切换（不需要确认）。
                  const AppSectionTitle('内置图标'),
                  const AppCaption('点一下立即切换，不需要确认。选内置图标会同时清除自定义名称和已导入的图片。'),
                  const SizedBox(height: 8),
                  _builtinTiles(saved.icon),
                  const SizedBox(height: 24),
                  // 自定义名称与图片区：应用后系统会弹一次确认。
                  const AppSectionTitle('自定义名称与图片'),
                  const AppCaption('改了名称或换了图片后，桌面上的入口会换成这个快捷方式。需要 Android 8 以上，应用时系统会弹一次确认。'),
                  const SizedBox(height: 8),
                  _customCard(saved),
                  // 保存或同步中的底部进度条。
                  if (widget.controller.busy)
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

  // 顶部预览：桌面上此刻真正有的那一个入口。自定义快捷方式加到桌面后内置图标会被隐藏，所以只画快捷方式；
  // 还没加到桌面时（内置模式，或用户在确认框里点了取消）显示的仍是内置图标。
  Widget _currentCard(ToolboxLauncher saved) {
    final LauncherStatus? status = _status;
    final String defaultName = status?.defaultName ?? 'MingYp';
    final bool customLive = saved.isCustom && (status?.pinned ?? false);
    final Widget icon;
    final String name;
    final String caption;
    if (customLive) {
      final ImageProvider? image = _image;
      icon = saved.hasImage && image != null
          ? _CustomIconImage(
              image: image,
              fit: saved.fit,
              background: saved.background,
              size: 88,
            )
          : _BuiltinIconImage(icon: saved.icon, size: 88);
      // 名称以系统里实际固定的那个为准；极端情况下读不到才退回已保存的设置。
      name = status?.activeName?.trim().isNotEmpty == true
          ? status!.activeName!
          : (saved.displayName.isEmpty ? defaultName : saved.displayName);
      caption = '自定义快捷方式';
    } else {
      icon = _BuiltinIconImage(icon: saved.icon, size: 88);
      name = defaultName;
      caption = '内置图标 · ${saved.icon.label}';
    }
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 20),
        child: _entry(icon, name, caption),
      ),
    );
  }

  // 一个桌面入口的预览：图标、名称、一行说明。
  Widget _entry(Widget icon, String name, String caption) {
    final ThemeData theme = Theme.of(context);
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        icon,
        const SizedBox(height: 10),
        Text(
          name,
          textAlign: TextAlign.center,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: theme.textTheme.titleLarge?.copyWith(
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 2),
        Text(
          caption,
          textAlign: TextAlign.center,
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
      ],
    );
  }

  // 一次操作后的结果说明；出错时用错误色标出，成功提示保持中性。
  Widget _noticeCard() {
    final ColorScheme colors = Theme.of(context).colorScheme;
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Icon(
              _noticeIsError
                  ? Icons.error_outline
                  : Icons.check_circle_outline,
              size: 20,
              color: _noticeIsError ? colors.error : colors.primary,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                _notice!,
                style: Theme.of(context).textTheme.bodyMedium,
              ),
            ),
          ],
        ),
      ),
    );
  }

  // 八套内置图标排成四列。每行按内容取固有高度，大字模式下名称换行也不会溢出。
  Widget _builtinTiles(ToolboxLauncherIcon selected) {
    const double gap = 8;
    final List<Widget> rows = <Widget>[];
    for (int start = 0; start < ToolboxLauncherIcon.values.length; start += 4) {
      final int end = (start + 4).clamp(0, ToolboxLauncherIcon.values.length);
      if (start > 0) rows.add(const SizedBox(height: gap));
      rows.add(
        IntrinsicHeight(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              for (int index = start; index < end; index++) ...<Widget>[
                if (index > start) const SizedBox(width: gap),
                Expanded(
                  child: _BuiltinTile(
                    icon: ToolboxLauncherIcon.values[index],
                    selected: ToolboxLauncherIcon.values[index] == selected,
                    enabled: !_busy,
                    onTap: () =>
                        _applyBuiltin(ToolboxLauncherIcon.values[index]),
                  ),
                ),
              ],
            ],
          ),
        ),
      );
    }
    return Column(children: rows);
  }

  /// 自定义图标卡片：实时预览 + 名称输入 + 图片与摆放方式设置。
  ///
  /// 预览名优先用用户输入，其次用系统的默认名——
  /// 这样输入框清空时预览不会变成空白，而是回落到应用名。
  Widget _customCard(ToolboxLauncher saved) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme colors = theme.colorScheme;
    final ImageProvider? image = _image;
    final String defaultName = _status?.defaultName ?? 'MingYp';
    final String previewName = _name.text.trim().isNotEmpty
        ? _name.text.trim()
        : defaultName;
    final Widget preview = image == null
        // 没选图：用当前内置图标做预览。
        ? _BuiltinIconImage(icon: _icon, size: 64)
        // 选了图：按当前摆放方式与底色渲染自定义图标预览。
        : _CustomIconImage(
            image: image,
            fit: _fit,
            background: _background,
            size: 64,
          );
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            // 上半部：左侧「图标 + 截断后的名称」预览，右侧名称输入框。
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Column(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    preview,
                    const SizedBox(height: 6),
                    // 名称超过桌面能显示的长度时在这里截断，和桌面的处理一致。
                    SizedBox(
                      width: 88,
                      child: Text(
                        // 只取前 10 个码点，与系统对快捷方式名的上限一致。
                        String.fromCharCodes(previewName.runes.take(10)),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.center,
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(width: 16),
                Expanded(
                  // 系统对快捷方式名称的上限是 10 个字符，这里直接拦住，不等到提交才报错。
                  child: TextField(
                    controller: _name,
                    enabled: !_busy,
                    maxLength: 10,
                    // 每次输入都刷新预览（不触发任何保存）。
                    onChanged: (String _) => setState(() {}),
                    decoration: InputDecoration(
                      labelText: '桌面名称',
                      hintText: '留空则为 $defaultName',
                      suffixIcon: _name.text.isEmpty
                          ? null
                          : IconButton(
                              // 清空名称后预览自动回落到系统默认名。
                              tooltip: '清空名称',
                              onPressed: _busy
                                  ? null
                                  : () => setState(_name.clear),
                              icon: const Icon(Icons.clear, size: 18),
                            ),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 14),
            // 图片区：左侧缩略预览，右侧「选择图片 / 换一张」与说明。
            Row(
              children: <Widget>[
                _IconFrame(
                  size: 56,
                  child: image == null
                      // 还没选图时用一个占位底色，让用户知道这里会出现所选的图片。
                      ? ColoredBox(
                          color: colors.surfaceContainerHigh,
                          child: Icon(
                            Icons.add_photo_alternate_outlined,
                            color: colors.onSurfaceVariant,
                          ),
                        )
                      : Image(
                          image: image,
                          fit: BoxFit.cover,
                          filterQuality: FilterQuality.medium,
                        ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      // 选图/换图 与 移除 两个按钮。
                      Wrap(
                        spacing: 8,
                        runSpacing: 4,
                        children: <Widget>[
                          // 选图：忙碌时禁用（避免与其它修改交错）。
                          OutlinedButton.icon(
                            onPressed: _busy ? null : _pickImage,
                            icon: const Icon(Icons.image_outlined, size: 18),
                            label: Text(image == null ? '选择图片' : '换一张'),
                          ),
                          // 移除：只有选了图才出现。
                          if (image != null)
                            TextButton(
                              onPressed: _busy ? null : _removeImage,
                              child: const Text('移除'),
                            ),
                        ],
                      ),
                      // 说明随有无图片切换：没图沿用内置图标；有图提醒会被裁成正方形。
                      AppCaption(
                        image == null
                            ? '不选图片时，自定义图标沿用「${_icon.label}」。'
                            : '图片会从正中裁成正方形，建议选 512×512 以上的图。',
                      ),
                    ],
                  ),
                ),
              ],
            ),
            // 选了图片之后才可调摆放方式（铺满 / 完整显示）并看对应说明。
            if (image != null) ...<Widget>[
              const SizedBox(height: 14),
              SegmentedButton<ToolboxIconFit>(
                segments: const <ButtonSegment<ToolboxIconFit>>[
                  ButtonSegment(
                    value: ToolboxIconFit.cover,
                    icon: Icon(Icons.crop),
                    label: Text('裁切铺满'),
                  ),
                  ButtonSegment(
                    value: ToolboxIconFit.contain,
                    icon: Icon(Icons.fit_screen),
                    label: Text('完整显示'),
                  ),
                ],
                selected: <ToolboxIconFit>{_fit},
                onSelectionChanged: _busy
                    ? null
                    : (Set<ToolboxIconFit> value) =>
                          setState(() => _fit = value.first),
              ),
              AppCaption(
                // 两种摆放的后果写清楚：铺满会裁掉一圈，完整显示会小一圈。
                _fit == ToolboxIconFit.cover
                    ? '图片铺满图标，桌面只露出中间约三分之二。'
                    : '整张图片都会露出，比铺满时小一圈，四周填充底色。',
                padding: const EdgeInsets.only(top: 6),
              ),
            ],
            // 只有「完整显示」时才需要选底色：铺满时图片会盖住整个底板。
            if (image != null && _fit == ToolboxIconFit.contain) ...<Widget>[
              const SizedBox(height: 12),
              Wrap(
                spacing: 10,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: <Widget>[
                  Text('底色', style: theme.textTheme.bodyMedium),
                  // 一组预设底色小样，点一下即可选。
                  for (final (String label, int color) in _backgrounds)
                    _Swatch(
                      name: label,
                      color: Color(color),
                      selected: _background == color,
                      onTap: _busy
                          ? null
                          : () => setState(() => _background = color),
                    ),
                ],
              ),
            ],
            const SizedBox(height: 16),
            // 应用/更新按钮：把当前名称与图片真正写到桌面入口。
            FilledButton.icon(
              onPressed: _busy ? null : _applyCustom,
              icon: const Icon(Icons.check, size: 18),
              label: Text(saved.isCustom ? '更新桌面图标' : '应用到桌面'),
            ),
            // 系统限制说明：新图标摆放位置、旧图标可能残留、删掉后如何恢复等。
            const AppCaption(
              '新图标由桌面自动摆放，可能与原来的图标不在同一屏，长按可以拖回去。'
              '系统不允许应用删除自己原来的图标，个别桌面会把它留成一个失效的图标，长按删掉即可。'
              '把新图标从桌面删掉后，下次打开应用、开机或更新时会自动恢复内置图标。'
              '桌面会在新图标右下角加一个小的应用角标，这是系统规定、无法关闭。',
              padding: EdgeInsets.only(top: 10),
            ),
          ],
        ),
      ),
    );
  }
}
// #endregion

// #region 小部件
/// 一套内置图标的选择格：预览图加名称，选中时描一圈强调色。
class _BuiltinTile extends StatelessWidget {
  const _BuiltinTile({
    required this.icon,
    required this.selected,
    required this.enabled,
    required this.onTap,
  });
  final ToolboxLauncherIcon icon;
  final bool selected;
  final bool enabled;
  final VoidCallback onTap;

  /// 内置图标选项：缩略图 + 名称 + 选中态描边。
  ///
  /// 选中环与图标之间留 3 的间隙，避免描边紧贴图案显得拥挤。
  @override
  Widget build(BuildContext context) {
    final TextTheme text = Theme.of(context).textTheme;
    final ColorScheme colors = Theme.of(context).colorScheme;
    final Color color = selected ? colors.primary : colors.onSurfaceVariant;
    // 选中环和图标之间留 3 的间隙，描边不会贴着图案。
    final BorderRadius radius = BorderRadius.circular(56 * _maskRadius + 5);
    return InkWell(
      onTap: enabled ? onTap : null,
      borderRadius: BorderRadius.circular(AppTheme.radiusControl),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Container(
            padding: const EdgeInsets.all(3),
            decoration: BoxDecoration(
              borderRadius: radius,
              border: Border.all(
                color: selected ? colors.primary : Colors.transparent,
                width: 2,
              ),
            ),
            child: _BuiltinIconImage(icon: icon, size: 56),
          ),
          const SizedBox(height: 6),
          Text(
            icon.label,
            textAlign: TextAlign.center,
            style: text.labelSmall?.copyWith(
              color: color,
              fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
            ),
          ),
        ],
      ),
    );
  }
}

/// 「完整显示」的底色圆点；选中的那个外面再套一圈强调色。
class _Swatch extends StatelessWidget {
  const _Swatch({
    required this.name,
    required this.color,
    required this.selected,
    required this.onTap,
  });
  final String name;
  final Color color;
  final bool selected;
  final VoidCallback? onTap;

  /// 底色选项：圆形色块 + 选中勾。
  ///
  /// 用勾号而不只靠描边表示选中：
  /// 深色底（如墨黑）上描边几乎看不出来，勾号在深浅底上都清晰。
  @override
  Widget build(BuildContext context) {
    final ColorScheme colors = Theme.of(context).colorScheme;
    return Semantics(
      button: true,
      selected: selected,
      label: name,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(20),
        child: Container(
          width: 32,
          height: 32,
          padding: const EdgeInsets.all(2),
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            border: Border.all(
              color: selected ? colors.primary : Colors.transparent,
              width: 2,
            ),
          ),
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: color,
              shape: BoxShape.circle,
              border: Border.all(color: colors.outlineVariant),
            ),
          ),
        ),
      ),
    );
  }
}
// #endregion
