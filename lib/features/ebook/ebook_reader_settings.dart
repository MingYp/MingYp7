// ─────────────────────────────────────────────────────────────
// 职责：编辑当前这本书的阅读样式草稿，字号、行距、边距、亮度遮罩、每日目标与主题一起提交。
// 对外入口：showEbookReaderSettings、EbookReaderSettingsResult；持久化与字符锚点保留由 Reader 统一负责。
// 取舍：每本书单独保存覆盖；取消不保存；恢复全局默认返回明确标记由阅读页删除覆盖。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import 'ebook_models.dart';

// #region 设置结果
/// 设置面板返回值：要么保存草稿，要么明确要求恢复全局默认。
class EbookReaderSettingsResult {
  /// 构造：resetToGlobal 为 true 时 settings 字段不再被使用，阅读页会重新读取全局默认。
  const EbookReaderSettingsResult({
    required this.settings,
    this.resetToGlobal = false,
  });

  /// 用户确认的本书设置草稿。
  final EbookReaderSettings settings;

  /// 是否恢复为全局默认（删除本书独立覆盖）。
  final bool resetToGlobal;
}
// #endregion

// #region 入口
/// 编辑当前这本书的阅读设置；只返回草稿或恢复标记，避免弹窗保存与阅读器重排相互越序。
Future<EbookReaderSettingsResult?> showEbookReaderSettings(
  BuildContext context,
  EbookReaderSettings settings,
) => showModalBottomSheet<EbookReaderSettingsResult>(
  context: context,
  isScrollControlled: true,
  useSafeArea: true,
  builder: (_) => _ReaderSettingsSheet(settings: settings),
);
// #endregion

// #region 设置草稿与控件
/// 阅读设置面板：持有本书设置草稿，用户确认后才交给阅读页保存。
class _ReaderSettingsSheet extends StatefulWidget {
  /// 构造：settings 为当前这本书已生效的设置快照。
  const _ReaderSettingsSheet({required this.settings});

  /// 当前生效设置（本书覆盖或全局默认）。
  final EbookReaderSettings settings;

  /// 创建设置面板状态；临时草稿都活在下面那个 State 里。
  @override
  State<_ReaderSettingsSheet> createState() => _ReaderSettingsSheetState();
}

/// 阅读设置面板的状态：持有一份设置草稿，用户确认后才交给阅读页。
///
/// 用草稿而不是直接改全局设置：面板里来回调字号时，
/// 不该让背后的正文跟着反复重排。
class _ReaderSettingsSheetState extends State<_ReaderSettingsSheet> {
  late EbookReaderSettings _draft = widget.settings;

  /// 字体族中文标签，避免直接显示英文枚举名。
  String _fontLabel(EbookFontFamily family) => switch (family) {
    EbookFontFamily.system => '系统', // 系统字体标签
    EbookFontFamily.serif => '衬线', // 衬线字体标签
    EbookFontFamily.sans => '无衬线', // 无衬线字体标签
    EbookFontFamily.mono => '等宽', // 等宽字体标签
  };

  /// 翻页动画中文标签。
  String _animationLabel(EbookPageTurnAnimation animation) => switch (animation) {
    EbookPageTurnAnimation.slide => '滑动', // 滑动动画标签
    EbookPageTurnAnimation.fade => '淡入淡出', // 淡入淡出标签
    EbookPageTurnAnimation.none => '无动画', // 无动画标签
  };

  /// 点击翻页区域中文标签。
  String _zoneLabel(EbookTapZone zone) => switch (zone) {
    EbookTapZone.quarter => '左右1/4', // 四分区域标签
    EbookTapZone.thirds => '左右1/3', // 三分区域标签
    EbookTapZone.halves => '左右半屏', // 半屏区域标签
  };

  /// 构建一条边距滑杆：只改草稿，保存后统一重排正文。
  Widget _insetSlider(
    String label,
    double value,
    EbookReaderSettings Function(double) update,
  ) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: <Widget>[
      Text('$label：${value.toStringAsFixed(0)} px'),
      Slider(
        value: value.clamp(8, 48),
        min: 8,
        max: 48,
        divisions: 40,
        label: '${value.toStringAsFixed(0)} px',
        onChanged: (double next) => setState(() => _draft = update(next)), // 边距滑杆只改草稿
      ),
    ],
  );

  // 此处滚动只容纳设置控件；TXT分页与EPUB图文正文布局由Reader单独决定。
  @override
  Widget build(BuildContext context) => SingleChildScrollView(
    padding: EdgeInsets.fromLTRB(
      20,
      16,
      20,
      20 + MediaQuery.viewInsetsOf(context).bottom,
    ),
    child: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        // 标题与口径说明：这些设置只对当前这本书生效。
        Text('本书阅读设置', style: Theme.of(context).textTheme.titleLarge),
        const SizedBox(height: 8),
        const Text('只对当前这本书生效；没单独调过的书沿用全局默认。文字左右翻页，图片单独一页并可上下查看；调整后保留当前文字或图片位置'),
        const SizedBox(height: 16),
        // 字号：16~30，每次拖动都只改草稿，不动背后的正文。
        Text('字号：${_draft.fontSize.toStringAsFixed(0)}'),
        Slider(
          value: _draft.fontSize.clamp(16, 30),
          min: 16,
          max: 30,
          divisions: 14,
          label: _draft.fontSize.toStringAsFixed(0),
          onChanged: (double value) =>
              setState(() => _draft = _draft.copyWith(fontSize: value)), // 拖字号只改草稿，正文稍后统一重排
        ),
        // 行距：1.2~2.0，步进 0.1。
        Text('行距：${_draft.lineHeight.toStringAsFixed(1)}'),
        Slider(
          value: _draft.lineHeight.clamp(1.2, 2.0),
          min: 1.2,
          max: 2.0,
          divisions: 8,
          label: _draft.lineHeight.toStringAsFixed(1),
          onChanged: (double value) =>
              setState(() => _draft = _draft.copyWith(lineHeight: value)), // 拖行距只改草稿，保存后才生效
        ),
        // 边距：8~32，单位是逻辑像素；数值越大正文越窄。
        Text('边距：${_draft.margin.toStringAsFixed(0)}'),
        Slider(
          value: _draft.margin.clamp(8, 32),
          min: 8,
          max: 32,
          divisions: 24,
          label: _draft.margin.toStringAsFixed(0),
          onChanged: (double value) =>
              setState(() => _draft = _draft.copyWith(margin: value)), // 拖边距只改草稿，保存后才生效
        ),
        // 亮度遮罩：只压暗正文区域，不修改系统亮度；0 表示不使用遮罩。
        Text('阅读亮度遮罩：${(_draft.dim * 100).round()}%'),
        Slider(
          value: _draft.dim.clamp(0, 0.65),
          min: 0,
          max: 0.65,
          divisions: 13,
          label: '${(_draft.dim * 100).round()}%',
          onChanged: (double value) =>
              setState(() => _draft = _draft.copyWith(dim: value)), // 拖亮度遮罩只改草稿，保存后压暗正文
        ),
        const Text('拖动越大正文越暗；不改系统屏幕亮度，不遮挡选字与翻页。'),
        const SizedBox(height: 8),
        // 每日阅读目标：0 分钟表示不设目标；进度显示在阅读统计页。
        Text(
          _draft.dailyGoalMinutes <= 0
              ? '每日阅读目标：不设目标'
              : '每日阅读目标：${_draft.dailyGoalMinutes} 分钟/天',
        ),
        Slider(
          value: _draft.dailyGoalMinutes.clamp(0, 300).toDouble(),
          min: 0,
          max: 300,
          divisions: 20,
          label: _draft.dailyGoalMinutes <= 0
              ? '不设目标'
              : '${_draft.dailyGoalMinutes} 分钟',
          onChanged: (double value) => setState( // 目标以整分钟保存，步长 15 分钟
            () => _draft = _draft.copyWith(dailyGoalMinutes: value.round()),
          ),
        ),
        const Text('目标按本地自然日的前台正文停留时长统计，进度和是否达标在「阅读统计」页查看。'),
        const SizedBox(height: 8),
        // 主题：让用户从预设里挑，不提供任意取色。
        const Text('主题'),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: <Widget>[
            for (final EbookTheme theme in EbookTheme.values) // 列出全部主题预设供单本书选择
              ChoiceChip(
                label: Text(theme.label),
                selected: _draft.theme == theme,
                onSelected: (_) =>
                    setState(() => _draft = _draft.copyWith(theme: theme)), // 选中主题只改草稿
              ),
          ],
        ),
        const SizedBox(height: 16),
        // 排版进阶：字体、段距、首行缩进与四边独立边距（折叠避免首屏过长）。
        ExpansionTile(
          tilePadding: EdgeInsets.zero,
          title: const Text('更多排版（字体 / 段距 / 缩进 / 四边距）'),
          children: <Widget>[
            Wrap(
              spacing: 8,
              children: <Widget>[
                // 字体族：正文整体可切换，技术书等宽字体另见下方开关。
                for (final EbookFontFamily family in EbookFontFamily.values)
                  ChoiceChip(
                    label: Text(_fontLabel(family)),
                    selected: _draft.fontFamily == family,
                    onSelected: (_) => setState( // 字体选择只改草稿
                      () => _draft = _draft.copyWith(fontFamily: family),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            Text('段距：${_draft.paragraphSpacing.toStringAsFixed(0)} px'),
            Slider(
              value: _draft.paragraphSpacing.clamp(0, 24),
              min: 0,
              max: 24,
              divisions: 24,
              label: '${_draft.paragraphSpacing.toStringAsFixed(0)} px',
              onChanged: (double value) => setState( // 段距滑杆只改草稿
                () => _draft = _draft.copyWith(paragraphSpacing: value),
              ),
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('正文首行缩进两字符'),
              value: _draft.firstLineIndent,
              onChanged: (bool value) => setState( // 首行缩进只改草稿
                () => _draft = _draft.copyWith(firstLineIndent: value),
              ),
            ),
            // 四边独立边距：TXT 分页与 EPUB 图文都用同一组值。
            _insetSlider('上边距', _draft.insetTop, (double value) => _draft.copyWith(insetTop: value)),
            _insetSlider('下边距', _draft.insetBottom, (double value) => _draft.copyWith(insetBottom: value)),
            _insetSlider('左边距', _draft.insetLeft, (double value) => _draft.copyWith(insetLeft: value)),
            _insetSlider('右边距', _draft.insetRight, (double value) => _draft.copyWith(insetRight: value)),
          ],
        ),
        // 翻页与点击区域：动画类型 + 左右点击区宽度。
        ExpansionTile(
          tilePadding: EdgeInsets.zero,
          title: const Text('翻页动画 / 点击区域 / 滚动模式'),
          children: <Widget>[
            Wrap(
              spacing: 8,
              children: <Widget>[
                // 三种翻页动画各一个选择片，切换只改草稿。
                for (final EbookPageTurnAnimation animation in EbookPageTurnAnimation.values)
                  ChoiceChip(
                    label: Text(_animationLabel(animation)),
                    selected: _draft.pageTurnAnimation == animation,
                    onSelected: (_) => setState( // 动画选择只改草稿
                      () => _draft = _draft.copyWith(pageTurnAnimation: animation),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              children: <Widget>[
                // 三种点击翻页区域各一个选择片。
                for (final EbookTapZone zone in EbookTapZone.values)
                  ChoiceChip(
                    label: Text(_zoneLabel(zone)),
                    selected: _draft.tapZone == zone,
                    onSelected: (_) => setState( // 点击区域只改草稿
                      () => _draft = _draft.copyWith(tapZone: zone),
                    ),
                  ),
              ],
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('上下滚动阅读（替代左右翻页）'),
              subtitle: const Text('_pages 模式改为纵向滚动，适合连续长文'),
              value: _draft.scrollMode,
              onChanged: (bool value) => setState( // 滚动模式只改草稿
                () => _draft = _draft.copyWith(scrollMode: value),
              ),
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('阅读时保持屏幕常亮'),
              value: _draft.keepAwake,
              onChanged: (bool value) => setState( // 屏幕常亮只改草稿
                () => _draft = _draft.copyWith(keepAwake: value),
              ),
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('音量键翻页'),
              value: _draft.volumeKeyPaging,
              onChanged: (bool value) => setState( // 音量键翻页只改草稿
                () => _draft = _draft.copyWith(volumeKeyPaging: value),
              ),
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('技术书代码块用等宽字体'),
              subtitle: const Text('EPUB 中的 pre/code 段落用等宽字体，与正文区分'),
              value: _draft.codeMonospace,
              onChanged: (bool value) => setState( // 代码等宽只改草稿
                () => _draft = _draft.copyWith(codeMonospace: value),
              ),
            ),
          ],
        ),
        // 恢复全局默认：删除这本书的独立覆盖，下次打开沿用全局设置。
        OutlinedButton.icon(
          onPressed: () => Navigator.pop(
            context,
            EbookReaderSettingsResult(
              settings: _draft,
              resetToGlobal: true,
            ),
          ),
          icon: const Icon(Icons.restart_alt),
          label: const Text('恢复全局默认（删除本书独立设置）'),
        ),
        const SizedBox(height: 16),
        // 取消丢弃草稿，保存才把 _draft 交回给阅读页并写入本书覆盖。
        Wrap(
          spacing: 12,
          alignment: WrapAlignment.end,
          children: <Widget>[
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('取消'),
            ),
            FilledButton(
              // 把草稿作为返回值弹出：阅读页拿到它后再决定怎么应用。
              onPressed: () => Navigator.pop(
                context,
                EbookReaderSettingsResult(settings: _draft),
              ),
              child: const Text('保存并应用'),
            ),
          ],
        ),
      ],
    ),
  );
}
// #endregion
