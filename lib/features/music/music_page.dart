// ─────────────────────────────────────────────────────────────
// 文件：lib/features/music/music_page.dart
// 职责：音乐工具主页面：本地音频导入与歌词/列表管理、本地歌曲导出 MP3（单曲另存/多选批量）、QQ 音乐在线搜索与登录播放、
//       展示正在播放卡片、切换播放模式与悬浮样式；所有播放状态来自 MusicController 单例。
// 对外入口：MusicPage。
// 取舍：页面只读控制器并转发操作，不直接调用通道或数据库；离开页面后播放与通知
//       由原生前台服务继续，回到页面时通过 attach 取回最新快照。
//       进度条拖动时用本地草稿值，不每帧发 seek，松手才提交一次位置。
// ─────────────────────────────────────────────────────────────

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../../theme/app_widgets.dart';
import '../../toolbox/menu_visibility_store.dart';
import '../../toolbox/menu_visibility_sheet.dart';
import '../browser/browser_page.dart';
import 'lrc_domain.dart';
import 'lyrics_timing_page.dart';
import 'music_controller.dart';
import 'music_domain.dart';
import 'qq_music_domain.dart';

// #region 菜单动作与模式图标
/// 标题栏溢出菜单的动作；只做低频操作，避免占满标题栏。
enum _MusicMenuAction {
  toggleOverlay,
  stop,

  /// 固定菜单显示设置入口，不参与隐藏。
  menuVisibility,
}

// 音乐主页弹出菜单可隐藏的项目；底部「菜单显示设置…」固定保留。
const List<MenuVisibilityOption> _musicMenuVisibilityOptions =
    <MenuVisibilityOption>[
      MenuVisibilityOption(key: 'toggleOverlay', label: '显示 / 关闭悬浮窗'),
      MenuVisibilityOption(key: 'stop', label: '停止播放'),
    ];

/// 列表项溢出菜单的动作。
enum _TrackMenuAction { play, importLyrics, editTiming, exportMp3, delete }

/// 播放模式对应的图标；顺序与枚举值一一对应，界面上与文字提示一起出现。
IconData _playModeIcon(MusicPlayMode mode) => switch (mode) {
  // 顺序播放用数字列表图标，表示按列表顺序播完即停。
  MusicPlayMode.sequence => Icons.format_list_numbered,
  // 列表循环用循环箭头，表示末尾回到开头。
  MusicPlayMode.repeatAll => Icons.repeat,
  // 单曲循环用带数字 1 的循环箭头，和列表循环区分开。
  MusicPlayMode.repeatOne => Icons.repeat_one,
  // 随机播放用交叉箭头，表示每次从其它歌曲中挑选。
  MusicPlayMode.shuffle => Icons.shuffle,
};

/// 悬浮样式对应的图标；设置片和悬浮按钮共用。
IconData _overlayStyleIcon(MusicOverlayStyle style) => switch (style) {
  // 迷你播放器用画中画图标，强调小窗形态。
  MusicOverlayStyle.mini => Icons.picture_in_picture_alt_outlined,
  // 桌面歌词用歌词图标，强调以歌词为主。
  MusicOverlayStyle.lyrics => Icons.lyrics_outlined,
  // 状态栏歌词位于状态栏下方，用置顶图标表达位置。
  MusicOverlayStyle.statusBar => Icons.vertical_align_top,
  // 极光胶囊用闪电图标突出鲜明活力。
  MusicOverlayStyle.pill => Icons.bolt,
  // 流光玻璃用星芒图标强调质感。
  MusicOverlayStyle.glass => Icons.auto_awesome,
  // 杂志大字用字号图标表达大字排版。
  MusicOverlayStyle.minimal => Icons.format_size,
  // 黑胶唱片用唱片图标对应黑胶外观。
  MusicOverlayStyle.vinyl => Icons.album,
};
// #endregion

// #region 音乐页
/// 音乐工具主页面；持有进度条拖动草稿和歌词解析缓存，其余状态都在控制器里。
class MusicPage extends StatefulWidget {
  /// 构造音乐页；通常不需要传参，控制器与控制器的连接由全局单例维护。
  const MusicPage({super.key});

  /// 创建页面状态；草稿值与歌词缓存活在下面那个 State 里。
  @override
  State<MusicPage> createState() => _MusicPageState();
}

/// 音乐页状态：只在拖动进度条时 setState，播放刷新由控制器通知驱动。
class _MusicPageState extends State<MusicPage> {
  /// 共享控制器；应用级单例，页面销毁不销毁它。
  final MusicController _controller = MusicController.instance;

  /// 进度条拖动中的草稿毫秒；松手提交 seek 后清回 null。
  double? _dragMs;

  /// 最近解析的歌词原文，避免每 250ms 重建都重新解析 LRC。
  String? _lrcSource;

  /// 与 [_lrcSource] 对应的解析结果；没有歌词时为 null。
  LrcDocument? _lrcDocument;

  /// 当前选中的顶部页签：0 本地媒体库，1 QQ 音乐在线播放。
  int _tabIndex = 0;

  /// 在线搜索输入框控制器；随页面销毁释放，重建时回填上次搜索关键词保持与结果一致。
  final TextEditingController _onlineSearchController = TextEditingController(
    text: MusicController.instance.lastOnlineQuery,
  );

  /// 页面挂载时确保控制器已读库并连接原生；重复调用由控制器忽略。
  @override
  void initState() {
    super.initState();
    unawaited(_controller.initialize());
    unawaited(_loadMenuVisibility());
  }

  /// 预读共享菜单隐藏配置；完成后刷新以便菜单使用最新值。
  Future<void> _loadMenuVisibility() async {
    await MenuVisibilityStore.instance.ensureLoaded();
    if (mounted) setState(() {});
  }

  /// 打开音乐菜单显示设置并保存；只改菜单显示，不改播放或悬浮状态。
  Future<void> _openMenuVisibility() async {
    await MenuVisibilityStore.instance.ensureLoaded();
    if (!mounted) return;
    final List<String>? hidden = await showMenuVisibilitySheet(
      context,
      title: '音乐菜单显示设置',
      options: _musicMenuVisibilityOptions,
      hiddenKeys: MenuVisibilityStore.instance.hiddenFor('music').toList(),
    );
    if (hidden == null || !mounted) return;
    try {
      await MenuVisibilityStore.instance.saveScope('music', hidden);
      if (!mounted) return;
      setState(() {});
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('菜单显示设置已保存')));
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('保存菜单显示设置失败：$error')));
      }
    }
  }

  /// 销毁时释放搜索输入框控制器，避免监听残留。
  @override
  void dispose() {
    _onlineSearchController.dispose();
    super.dispose();
  }

  /// 按当前歌曲缓存并解析歌词；歌曲没换时直接复用上次结果。
  LrcDocument? _lyricsFor(MusicTrack? track) {
    final String? source = track?.lrc;
    // 歌曲歌词没变时直接返回缓存，避免高频刷新反复解析。
    if (source == _lrcSource) return _lrcDocument;
    _lrcSource = source;
    _lrcDocument = LrcDocument.parse(source);
    return _lrcDocument;
  }

  /// 打开系统文件选择器并批量导入音频，结束后用 SnackBar 汇总结果。
  Future<void> _importMusic() async {
    final MusicImportResult result = await _controller.importFiles();
    // 页面已销毁或用户取消选择时不提示。
    if (!mounted || result.canceled) return;
    // 有失败时在提示里带上首条原因和失败数量；全部成功只报导入数量。
    final String message = result.failures.isEmpty
        ? '已导入 ${result.imported} 首歌曲'
        : '已导入 ${result.imported} 首，${result.failures.length} 首失败：${result.failures.first}';
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  // ---------------- 本地歌曲导出 MP3 交互状态 ----------------

  /// 是否处于多选导出模式；多选时点整行切换勾选而不是播放。
  bool _exportSelecting = false;

  /// 多选模式下已勾选的本地歌曲数据库 ID 集合。
  final Set<int> _exportSelectedIds = <int>{};

  /// 进入或退出多选导出模式；退出时清空已勾选集合避免残留旧选择。
  void _toggleExportSelectionMode() {
    setState(() {
      _exportSelecting = !_exportSelecting;
      if (!_exportSelecting) _exportSelectedIds.clear();
    });
  }

  /// 切换某首歌在导出多选中的勾选状态。
  void _toggleExportSelected(int trackId) {
    setState(() {
      if (!_exportSelectedIds.add(trackId)) _exportSelectedIds.remove(trackId);
    });
  }

  /// 全选或取消全选当前本地媒体库歌曲。
  void _toggleSelectAllForExport(MusicController controller) {
    final List<MusicTrack> tracks = controller.tracks;
    setState(() {
      // 已全选则清空；未全选则把当前所有本地歌曲 ID 放进勾选集合。
      if (_exportSelectedIds.length == tracks.length) {
        _exportSelectedIds.clear();
      } else {
        _exportSelectedIds
          ..clear()
          ..addAll(tracks.map((MusicTrack t) => t.id));
      }
    });
  }

  /// 单曲菜单「导出 MP3」：交给控制器转码或复制，结束后按结果给 SnackBar 或失败明细弹窗。
  Future<void> _exportSingleTrack(MusicTrack track) async {
    final MusicController controller = _controller;
    if (controller.exportBusy) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('已有导出任务正在进行，请稍后再试')));
      return;
    }
    final MusicExportResult result = await controller.exportSingleTrackToMp3(
      track,
    );
    if (!mounted) return;
    // 取消选择另存位置时轻提示；成功说明是直接复制还是转码完成。
    if (result.cancelled) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('已取消导出')));
      return;
    }
    if (result.savedCount > 0) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            result.convertedCount > 0
                ? '已转成真正的 MP3 并保存：${musicMp3ExportFileName(track)}'
                : '已导出 MP3 文件：${musicMp3ExportFileName(track)}',
          ),
        ),
      );
      return;
    }
    await _showExportResultDialog(
      title: '导出失败',
      lines: result.failures.isEmpty
          ? <String>['未能完成 MP3 导出']
          : result.failures,
    );
  }

  /// 多选导出：先弹说明确认目标格式，再让控制器打开系统选文件夹并批量写出。
  Future<void> _runBatchExport(MusicController controller) async {
    final List<MusicTrack> selected = <MusicTrack>[
      for (final MusicTrack track in controller.tracks)
        // 按当前本地列表顺序保留选中项，导出进度顺序与用户看到的一致。
        if (_exportSelectedIds.contains(track.id)) track,
    ];
    if (selected.isEmpty) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('请先勾选要导出的歌曲')));
      return;
    }
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: Text('导出 ${selected.length} 首为 MP3'),
        content: const Text(
          '下一步请选择手机里的一个保存文件夹（例如「下载」或「Music」目录）。\n\n'
          '· 原本就是 MP3 的歌直接无损复制；\n'
          '· 非 MP3 格式会转码为真正的 MP3（保留标题/歌手/封面标签），耗时稍长。\n'
          '导出过程中可以随时取消，已导完的文件会保留。',
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('选择保存文件夹'),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true) return;

    final MusicExportResult result = await controller.exportTracksToMp3Folder(
      selected,
    );
    if (!mounted) return;
    // 批量流程结束后退出多选模式，界面回到正常播放列表。
    setState(() {
      _exportSelecting = false;
      _exportSelectedIds.clear();
    });
    final String summary =
        '${result.cancelled ? '已取消导出，本次已保存' : '导出完成，共保存'} ${result.savedCount} 首 MP3'
        '（直接复制 ${result.directCount} 首，转码 ${result.convertedCount} 首）。';
    if (result.hasFailures) {
      await _showExportResultDialog(
        title: result.cancelled ? '导出已取消' : '部分歌曲未导出',
        lines: <String>[summary, '', '未导出的歌曲：', ...result.failures],
      );
    } else {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(summary)));
    }
  }

  /// 展示导出失败或部分失败明细的可滚动对话框。
  Future<void> _showExportResultDialog({
    required String title,
    required List<String> lines,
  }) {
    return showDialog<void>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: Text(title),
        content: SingleChildScrollView(child: Text(lines.join('\n'))),
        actions: <Widget>[
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('知道了'),
          ),
        ],
      ),
    );
  }

  /// 显示或关闭悬浮窗；未播放歌曲时先提示选歌，避免挂出一个空悬浮窗。
  Future<void> _toggleOverlay() async {
    // 已显示时直接关闭，关闭小窗不会停止音乐。
    if (_controller.overlayVisible) {
      await _controller.hideOverlay();
      return;
    }
    // 没有当前歌曲时退出，引导用户先在列表里点一首。
    if (_controller.currentPath == null) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('先在播放列表里点一首歌，再打开悬浮窗')));
      return;
    }
    // 授权缺失等错误由控制器写入 error，页面顶部错误条会显示指引。
    await _controller.showOverlay();
  }

  /// 删除歌曲前确认；删除的是私有副本，不会动用户原始文件。
  Future<void> _confirmDelete(MusicTrack track) async {
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: const Text('删除歌曲'),
        content: Text(
          '从媒体库移除「${track.displayTitle}」？\n'
          '应用私有目录里的音频副本会一起删除，你原来选的文件不受影响。',
        ),
        actions: <Widget>[
          // 取消时不改数据库与文件。
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          // 确认后交给控制器停止当前播放（如果需要）并删除记录。
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    // 用户取消或弹窗被系统关闭时不做删除。
    if (confirmed != true) return;
    await _controller.deleteTrack(track);
  }

  /// 让用户为指定歌曲选择一个歌词文件（.lrc/.txt/.qrc）；成功后就地刷新歌词显示。
  Future<void> _importLyrics(MusicTrack track) async {
    final bool saved = await _controller.importLyrics(track);
    // 页面已销毁或导入失败时不再弹提示；失败原因由控制器顶部错误条展示。
    if (!mounted || !saved) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text('已为「${track.displayTitle}」导入歌词')));
  }

  /// 打开歌词时间校准页；返回 true 时用 SnackBar 告诉用户校准已保存。
  Future<void> _openLyricsTiming(MusicTrack track) async {
    final bool? saved = await Navigator.of(context).push<bool>(
      MaterialPageRoute<bool>(
        settings: const RouteSettings(name: '/tool/music/lyrics-timing'),
        builder: (_) => LyricsTimingPage(track: track),
      ),
    );
    // 页面已销毁或用户没有保存时不再提示。
    if (!mounted || saved != true) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('歌词时间校准已保存')));
  }

  /// 处理标题栏菜单动作。
  void _onMenuAction(_MusicMenuAction action) {
    switch (action) {
      // 菜单里的悬浮按钮与卡片按钮走同一条流程。
      case _MusicMenuAction.toggleOverlay:
        unawaited(_toggleOverlay());
      // 停止会结束前台服务并移除媒体通知，列表仍保留。
      case _MusicMenuAction.stop:
        unawaited(_controller.stop());
      // 固定恢复入口始终可用。
      case _MusicMenuAction.menuVisibility:
        unawaited(_openMenuVisibility());
    }
  }

  /// 执行一次在线关键词搜索并收起键盘；输入空白时只收键盘不发请求。
  void _runOnlineSearch(String value) {
    FocusScope.of(context).unfocus();
    unawaited(_controller.searchOnline(value));
  }

  /// 跳内置「上网」工具登录 QQ 音乐：先弹简短说明，确认后压栈打开上网页；
  /// 用户按返回键回到本页时自动从共享 WebView Cookie 池同步登录态。
  Future<void> _openBrowserForQqLogin() async {
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: const Text('去「上网」页登录 QQ 音乐'),
        content: const Text(
          '1. 跳转后会在内置浏览器里打开 QQ 音乐网页。\n'
          '2. 若页面只显示「下载 APP」找不到登录：点右上角菜单 → 网页工具 → 开启「桌面版网站」，刷新后点页面顶部「登录」完成登录。\n'
          '3. 登录成功后按系统返回键回到音乐页，会自动同步登录态；也可以随时回来点「同步 Cookie」。',
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('打开上网页'),
          ),
        ],
      ),
    );
    // 取消或页面已关闭时不跳转。
    if (!mounted || confirmed != true) return;
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        settings: const RouteSettings(name: '/tool/browser'),
        builder: (_) => const BrowserPage(initialUrl: 'https://y.qq.com/'),
      ),
    );
    // 从压栈页面正常返回时自动尝试同步一次；同步不上也不报错条，只给可继续操作的轻提示。
    if (!mounted) return;
    await _syncCookieFromBrowser(showHintOnMiss: false);
  }

  /// 从共享的上网页 Cookie 池同步 QQ 登录态并弹 SnackBar 告知结果。
  Future<void> _syncCookieFromBrowser({bool showHintOnMiss = true}) async {
    final bool ok = await _controller.syncQqCookieFromBrowser();
    // 等待期间页面已销毁时不弹 SnackBar。
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          ok
              ? '已同步 QQ 登录态（${_controller.qqAccountLabel}）'
              : (showHintOnMiss
                    ? '暂未读到 QQ 登录 Cookie：请先在上网页登录 QQ 音乐后再点「同步 Cookie」。'
                    : '暂未自动读到 QQ 登录 Cookie；若刚在上网页登录过，可点账号卡上的「同步 Cookie」重试，或用「粘贴 Cookie」。'),
        ),
      ),
    );
  }

  /// 打开手动粘贴 Cookie 对话框作为登录兜底；保存成功或失败都给出明确反馈。
  Future<void> _openPasteCookieDialog() async {
    final TextEditingController textController = TextEditingController();
    // 弹窗关闭后再释放临时输入控制器，避免输入过程中被回收。
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: const Text('手动粘贴 QQ Cookie'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            const Text(
              '在电脑浏览器登录 y.qq.com 后，从开发者工具 Network 请求头里复制整行 Cookie 粘贴到下方（需含 qqmusic_key）：',
              style: TextStyle(fontSize: 12, height: 1.4),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: textController,
              maxLines: 5,
              minLines: 3,
              decoration: const InputDecoration(
                border: OutlineInputBorder(),
                hintText: 'Cookie: qqmusic_key=...; uin=...',
              ),
            ),
          ],
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    final String rawCookie = textController.text;
    textController.dispose();
    if (!mounted || confirmed != true) return;
    final bool ok = await _controller.applyQqCookie(rawCookie);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          ok
              ? 'QQ 音乐登录态已保存（${_controller.qqAccountLabel}）'
              : (_controller.error ?? 'Cookie 格式无效'),
        ),
      ),
    );
  }

  /// 下载在线歌曲和歌词到本地媒体库；已下载过或失败都弹 SnackBar 说明结果。
  Future<void> _downloadOnlineSong(QqSong song) async {
    // 本地列表已存在该下载副本时不重复生成第二份，直接提示用户去「本地」页听。
    if (_controller.isOnlineDownloaded(song)) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('「${song.title}」已在「本地」页，可直接离线播放')));
      return;
    }
    final bool ok = await _controller.downloadOnlineSong(song);
    // 下载过程中页面关闭时不弹提示（入库仍会在后台完成）。
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          ok
              ? '已下载「${song.title}」并连同歌词加入「本地」页'
              : (_controller.error ?? '下载失败，请稍后重试'),
        ),
      ),
    );
  }

  /// 退出 QQ 登录：只清音乐工具保存的快照，不清 WebView 网页会话。
  Future<void> _logoutQq() async {
    await _controller.logoutQq();
    // 页面已销毁时不弹提示。
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('已清除音乐工具的 QQ 登录快照（网页登录会话保留）')));
  }

  /// 页面主体：加载中显示进度圈，否则显示「本地 / QQ 音乐」分段切换与对应内容。
  Widget _buildBody(BuildContext context, MusicController controller) {
    // 首次读库还没完成时只显示进度圈，避免先闪一下空状态。
    if (controller.loading) {
      return const Center(child: CircularProgressIndicator());
    }
    return Column(
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 4),
          child: SegmentedButton<int>(
            segments: const <ButtonSegment<int>>[
              ButtonSegment<int>(
                value: 0,
                icon: Icon(Icons.library_music_outlined),
                label: Text('本地'),
              ),
              ButtonSegment<int>(
                value: 1,
                icon: Icon(Icons.cloud_outlined),
                label: Text('QQ 音乐'),
              ),
            ],
            selected: <int>{_tabIndex},
            // 切换页签只改本页显示，不中断后台原生播放。
            onSelectionChanged: (Set<int> values) {
              // 选择没有变化时不重复 setState。
              if (values.first != _tabIndex) {
                setState(() => _tabIndex = values.first);
              }
            },
          ),
        ),
        Expanded(
          child: _tabIndex == 0
              ? _buildLocalBody(context, controller)
              : _buildOnlineBody(context, controller),
        ),
      ],
    );
  }

  /// 本地媒体库主体：空库显示导入引导，有歌曲时显示播放卡片与本地列表。
  Widget _buildLocalBody(BuildContext context, MusicController controller) {
    // 当前歌曲对象缓存一次，播放卡片、歌词预览与校准入口共用同一首，避免重复查列表。
    final MusicTrack? currentTrack = controller.currentTrack;
    // 忙碌时顶部显示细进度条，下面的内容保持可见可滚动。
    final Widget content;
    // 空库时显示导入引导，已有歌曲时显示播放卡片与播放列表。
    if (controller.tracks.isEmpty) {
      content = _EmptyLibrary(onImport: _importMusic);
    } else {
      // 有歌曲时构建可滚动列表，当前歌曲卡片固定在列表顶部。
      content = ListView(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 32),
        children: <Widget>[
          _NowPlayingCard(
            controller: controller,
            dragMs: _dragMs,
            // 拖动时只更新本地草稿，松手前不向原生发 seek，避免频繁跳转。
            onDragChanged: (double value) => setState(() => _dragMs = value),
            onDragEnd: (double value) {
              // 先清掉草稿再发 seek，避免松手后位置闪回旧值。
              setState(() => _dragMs = null);
              unawaited(controller.seek(value.round()));
            },
            lyrics: _lyricsFor(currentTrack),
            onToggleOverlay: _toggleOverlay,
          ),
          // 当前歌曲有歌词时显示预览：纯文本静态展示全文，并可进入逐句时间校准。
          if (currentTrack?.lrc != null) ...<Widget>[
            const SizedBox(height: 8),
            _LyricsPanel(
              track: currentTrack!,
              onEditTiming: () => _openLyricsTiming(currentTrack),
            ),
          ],
          // 错误条只在有错误时出现，可以点右侧关闭。
          if (controller.error != null) ...<Widget>[
            const SizedBox(height: 8),
            _ErrorBanner(
              message: controller.error!,
              onDismiss: controller.clearError,
            ),
          ],
          const SizedBox(height: 12),
          _OverlayPanel(
            controller: controller,
            onToggleOverlay: _toggleOverlay,
          ),
          const SizedBox(height: 16),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: AppSectionTitle('播放列表（${controller.tracks.length}）'),
                ),
                // 列表标题旁保留导入与多选导出入口，长列表滚到底时也不用回顶部。
                TextButton.icon(
                  onPressed: controller.busy || controller.exportBusy
                      ? null
                      : _importMusic,
                  icon: const Icon(Icons.playlist_add, size: 20),
                  label: const Text('导入'),
                ),
                TextButton.icon(
                  onPressed: controller.busy || controller.exportBusy
                      ? null
                      : _toggleExportSelectionMode,
                  icon: Icon(
                    _exportSelecting
                        ? Icons.close
                        : Icons.file_download_outlined,
                    size: 20,
                  ),
                  label: Text(_exportSelecting ? '退出' : '导出 MP3'),
                ),
              ],
            ),
          ),
          // 多选导出工具条：勾选计数、全选、取消和一键导出所选按钮。
          if (_exportSelecting) ...<Widget>[
            Card(
              margin: const EdgeInsets.only(bottom: 8),
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Column(
                  children: <Widget>[
                    Row(
                      children: <Widget>[
                        Expanded(
                          child: Text(
                            '已选 ${_exportSelectedIds.length}/${controller.tracks.length} 首',
                            style: Theme.of(context).textTheme.titleSmall,
                          ),
                        ),
                        TextButton(
                          onPressed: () =>
                              _toggleSelectAllForExport(controller),
                          child: Text(
                            _exportSelectedIds.length ==
                                    controller.tracks.length
                                ? '取消全选'
                                : '全选',
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    SizedBox(
                      width: double.infinity,
                      child: FilledButton.icon(
                        onPressed:
                            (controller.exportBusy ||
                                _exportSelectedIds.isEmpty)
                            ? null
                            : () => unawaited(_runBatchExport(controller)),
                        icon: const Icon(Icons.download, size: 20),
                        label: Text('导出所选为 MP3（${_exportSelectedIds.length}）'),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
          // 导出或转码进行时展示进度卡与取消按钮（单曲导出和多选导出共用）。
          if (controller.exportBusy) ...<Widget>[
            Card(
              margin: const EdgeInsets.only(bottom: 8),
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      controller.exportProgressText.isEmpty
                          ? '正在导出 MP3…'
                          : controller.exportProgressText,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.bodyMedium,
                    ),
                    const SizedBox(height: 8),
                    const LinearProgressIndicator(),
                    Align(
                      alignment: Alignment.centerRight,
                      child: TextButton(
                        onPressed: controller.cancelExport,
                        child: const Text('取消导出'),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
          const SizedBox(height: 4),
          // 按下标逐首渲染；正常模式点击播放，多选模式点击切换勾选。
          for (int index = 0; index < controller.tracks.length; index++)
            _TrackTile(
              track: controller.tracks[index],
              controller: controller,
              onPlay: () => unawaited(controller.playIndex(index)),
              onImportLyrics: () => _importLyrics(controller.tracks[index]),
              onEditLyricsTiming: () =>
                  _openLyricsTiming(controller.tracks[index]),
              onExportMp3: () =>
                  unawaited(_exportSingleTrack(controller.tracks[index])),
              onDelete: () => _confirmDelete(controller.tracks[index]),
              exportSelectionMode: _exportSelecting,
              exportSelected: _exportSelectedIds.contains(
                controller.tracks[index].id,
              ),
              onToggleExportSelect: () =>
                  _toggleExportSelected(controller.tracks[index].id),
            ),
        ],
      );
    }
    return Column(
      children: <Widget>[
        // 导入/删除进行中显示细进度条，不遮挡页面内容。
        if (controller.busy) const LinearProgressIndicator(minHeight: 2),
        Expanded(child: content),
      ],
    );
  }

  /// 页面结构：标题栏导入按钮 + 溢出菜单 + 主体。
  @override
  Widget build(BuildContext context) {
    final MusicController controller = _controller;
    // 控制器任意状态变化都会重建页面，播放进度由控制器定时通知驱动。
    return AnimatedBuilder(
      animation: controller,
      builder: (BuildContext context, Widget? child) => Scaffold(
        appBar: AppBar(
          title: const Text('音乐'),
          actions: <Widget>[
            // 导入按钮是主操作，直接放在标题栏，忙碌时禁用防重复弹选择器。
            IconButton(
              tooltip: '导入本地音乐',
              onPressed: controller.busy ? null : _importMusic,
              icon: const Icon(Icons.playlist_add),
            ),
            PopupMenuButton<_MusicMenuAction>(
              tooltip: '更多播放操作',
              onSelected: _onMenuAction,
              itemBuilder: (_) => buildConfigurableMenuItems<_MusicMenuAction>(
                hiddenKeys: MenuVisibilityStore.instance.hiddenFor('music'),
                keyOf: (_MusicMenuAction action) => action.name,
                settingsValue: _MusicMenuAction.menuVisibility,
                entries: <PopupMenuEntry<_MusicMenuAction>>[
                  PopupMenuItem<_MusicMenuAction>(
                    value: _MusicMenuAction.toggleOverlay,
                    child: ListTile(
                      leading: Icon(
                        controller.overlayVisible
                            ? Icons.close
                            : Icons.picture_in_picture_alt_outlined,
                      ),
                      title: Text(
                        controller.overlayVisible ? '关闭悬浮窗' : '显示悬浮窗',
                      ),
                      contentPadding: EdgeInsets.zero,
                      dense: true,
                    ),
                  ),
                  PopupMenuItem<_MusicMenuAction>(
                    value: _MusicMenuAction.stop,
                    enabled: controller.currentPath != null,
                    child: const ListTile(
                      leading: Icon(Icons.stop_circle_outlined),
                      title: Text('停止播放'),
                      contentPadding: EdgeInsets.zero,
                      dense: true,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
        body: _buildBody(context, controller),
      ),
    );
  }

  /// QQ 音乐在线页主体：登录状态卡、正在播放卡片/歌词、搜索框与结果列表。
  Widget _buildOnlineBody(BuildContext context, MusicController controller) {
    // 正在播放卡片与歌词预览沿用控制器合并后的 currentTrack，本地歌和在线歌都能正常展示。
    final MusicTrack? currentTrack = controller.currentTrack;
    // 正在播放的是在线曲目时不显示「歌词时间校准」（校准结果只写本地库，在线歌词只活在内存）。
    final bool onlinePlaying =
        controller.isOnlineQueue ||
        (controller.currentPath?.startsWith('qq://') ?? false);
    return ListView(
      padding: const EdgeInsets.fromLTRB(12, 6, 12, 32),
      children: <Widget>[
        _buildOnlineAccountCard(controller),
        const SizedBox(height: 10),
        _NowPlayingCard(
          controller: controller,
          dragMs: _dragMs,
          onDragChanged: (double value) => setState(() => _dragMs = value),
          onDragEnd: (double value) {
            // 先清本地草稿再提交 seek，避免滑块松手瞬间回跳。
            setState(() => _dragMs = null);
            unawaited(controller.seek(value.round()));
          },
          lyrics: _lyricsFor(currentTrack),
          onToggleOverlay: _toggleOverlay,
        ),
        if (currentTrack?.lrc != null) ...<Widget>[
          const SizedBox(height: 8),
          _LyricsPanel(
            track: currentTrack!,
            onEditTiming: onlinePlaying
                ? null
                : () => _openLyricsTiming(currentTrack),
          ),
        ],
        if (controller.error != null) ...<Widget>[
          const SizedBox(height: 8),
          _ErrorBanner(
            message: controller.error!,
            onDismiss: controller.clearError,
          ),
        ],
        const SizedBox(height: 12),
        Row(
          children: <Widget>[
            Expanded(
              child: TextField(
                controller: _onlineSearchController,
                textInputAction: TextInputAction.search,
                onSubmitted: _runOnlineSearch,
                decoration: const InputDecoration(
                  border: OutlineInputBorder(),
                  isDense: true,
                  prefixIcon: Icon(Icons.search),
                  hintText: '搜索歌曲 / 歌手',
                ),
              ),
            ),
            const SizedBox(width: 8),
            FilledButton(
              onPressed: controller.onlineSearching
                  ? null
                  : () => _runOnlineSearch(_onlineSearchController.text),
              child: Text(controller.onlineSearching ? '搜索中' : '搜索'),
            ),
          ],
        ),
        const SizedBox(height: 12),
        // 首页搜索转圈或细进度条提示，翻页加载指示放在底部按钮上。
        if (controller.onlineSearching)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 8),
            child: LinearProgressIndicator(minHeight: 2),
          ),
        Text(
          controller.onlineResults.isNotEmpty
              ? '搜索结果（已加载 ${controller.onlineResults.length} / 共 ${controller.onlineResultTotal} 首）'
              : (controller.lastOnlineQuery.isNotEmpty &&
                        !controller.onlineSearching
                    ? '没有找到「${controller.lastOnlineQuery}」相关歌曲'
                    : '搜索你想听的歌'),
          style: Theme.of(context).textTheme.titleSmall,
        ),
        const SizedBox(height: 4),
        Text(
          '点歌曲开始在线试听（搜索结果作临时队列，不写进本地库）；点右侧下载图标会把歌曲和歌词一起下载并自动加入「本地」页。',
          style: Theme.of(context).textTheme.bodySmall
              ?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
        ),
        const SizedBox(height: 8),
        // 按结果顺序渲染列表项；点击行播放在线流，下载按钮单独把音频与歌词入库到本地。
        for (int index = 0; index < controller.onlineResults.length; index++)
          _OnlineResultTile(
            track: controller.onlineDisplayTrack(
              controller.onlineResults[index],
            ),
            song: controller.onlineResults[index],
            controller: controller,
            onPlay: () => unawaited(controller.playOnlineIndex(index)),
            onDownload: () =>
                unawaited(_downloadOnlineSong(controller.onlineResults[index])),
          ),
        // 还有更多页结果时显示加载更多入口；加载中禁用防重复翻页。
        if (controller.hasMoreOnline)
          Padding(
            padding: const EdgeInsets.only(top: 4, bottom: 8),
            child: Center(
              child: OutlinedButton(
                onPressed: controller.onlineLoadingMore
                    ? null
                    : () => unawaited(controller.loadMoreOnline()),
                child: Text(controller.onlineLoadingMore ? '加载中…' : '加载更多'),
              ),
            ),
          ),
      ],
    );
  }

  /// 在线页顶部的 QQ 登录状态卡片：主按钮跳上网工具登录，并常驻同步 Cookie、粘贴 Cookie 与退出入口。
  Widget _buildOnlineAccountCard(MusicController controller) {
    final bool loggedIn = controller.qqLoggedIn;
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        child: Column(
          children: <Widget>[
            Row(
              children: <Widget>[
                Icon(
                  loggedIn
                      ? Icons.account_circle
                      : Icons.account_circle_outlined,
                  size: 32,
                  color: loggedIn
                      ? Theme.of(context).colorScheme.primary
                      : Theme.of(context).colorScheme.outline,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        loggedIn ? 'QQ 音乐已登录' : 'QQ 音乐未登录',
                        style: Theme.of(context).textTheme.titleSmall,
                      ),
                      const SizedBox(height: 2),
                      Text(
                        loggedIn
                            ? '${controller.qqAccountLabel} · 按该账号权限自动降级音质'
                            : '在内置上网页登录后自动同步 Cookie，找不到入口就开「桌面版网站」',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                FilledButton.tonal(
                  onPressed: () => unawaited(_openBrowserForQqLogin()),
                  child: Text(loggedIn ? '换号' : '登录 QQ'),
                ),
              ],
            ),
            const SizedBox(height: 4),
            // 辅助操作放 Wrap 避免窄屏按钮横向溢出；退出只删音乐工具快照。
            Wrap(
              spacing: 2,
              runSpacing: 0,
              children: <Widget>[
                TextButton.icon(
                  onPressed: () => unawaited(_syncCookieFromBrowser()),
                  icon: const Icon(Icons.sync, size: 18),
                  label: const Text('同步 Cookie'),
                ),
                TextButton.icon(
                  onPressed: () => unawaited(_openPasteCookieDialog()),
                  icon: const Icon(Icons.content_paste, size: 18),
                  label: const Text('粘贴 Cookie'),
                ),
                if (loggedIn)
                  TextButton(
                    onPressed: () => unawaited(_logoutQq()),
                    child: const Text('退出登录'),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
// #endregion

// #region 正在播放卡片
/// 顶部正在播放卡片：封面、标题、歌手、当前歌词、进度条与播放控制。
class _NowPlayingCard extends StatelessWidget {
  /// 构造播放卡片；拖动草稿由页面状态持有并在此提交。
  const _NowPlayingCard({
    required this.controller,
    required this.dragMs,
    required this.onDragChanged,
    required this.onDragEnd,
    required this.lyrics,
    required this.onToggleOverlay,
  });

  /// 共享音乐控制器。
  final MusicController controller;

  /// 拖动中的草稿值；没有拖动时为 null。
  final double? dragMs;

  /// 拖动进度条时回调新的草稿值。
  final ValueChanged<double> onDragChanged;

  /// 松手时回调最终草稿值，用于提交 seek。
  final ValueChanged<double> onDragEnd;

  /// 预先解析好的歌词文档；没有歌词时为 null。
  final LrcDocument? lyrics;

  /// 打开或关闭悬浮窗。
  final Future<void> Function() onToggleOverlay;

  /// 播放卡片布局；没有当前歌曲时显示引导而不是空白控制条。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme colors = theme.colorScheme;
    final MusicTrack? track = controller.currentTrack;
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            if (track == null)
              // 还没选歌时显示引导文案和图标。
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Row(
                  children: <Widget>[
                    Icon(
                      Icons.queue_music,
                      size: 36,
                      color: colors.onSurfaceVariant,
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Text(
                            '还没有正在播放的歌曲',
                            style: theme.textTheme.titleMedium,
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '点下方任意一首开始播放，也可以先导入本地音频。',
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: colors.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              )
            else
              // 有当前歌曲时显示封面与文字信息。
              _buildTrackHeader(theme, track),
            // 有当前歌曲时才显示进度条与控制按钮，未选歌时只显示引导。
            if (track != null) ...<Widget>[
              const SizedBox(height: 12),
              _buildProgress(context, theme),
              const SizedBox(height: 4),
              _buildControls(theme),
            ],
          ],
        ),
      ),
    );
  }

  /// 歌曲信息行：封面 + 标题/歌手 + 当前歌词行（最多两行）。
  Widget _buildTrackHeader(ThemeData theme, MusicTrack track) {
    final ColorScheme colors = theme.colorScheme;
    final String? lyricLine = lyrics?.textAt(controller.positionMs);
    final bool highlighting = controller.playing;
    // 有时间轴时还没到第一句显示前奏；只有纯文本时如实提示未校准，而不是假装在前奏。
    final String lyricPreview =
        lyricLine ??
        (track.lrc == null
            ? '暂无歌词'
            : (lyrics != null ? '前奏…' : '纯文本歌词（未校准时间）'));
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        _MusicCover(
          coverPath: track.coverPath,
          size: 76,
          showPlaying: highlighting,
        ),
        const SizedBox(width: 14),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Expanded(
                    child: Text(
                      track.displayTitle,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  // 原生可播时长明显短于标称时长时标注「试听」，提示这只是会员片段而非完整曲。
                  if (controller.currentOnlineIsTrial)
                    Padding(
                      padding: const EdgeInsets.only(left: 6, top: 2),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: colors.tertiaryContainer,
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(
                          '试听',
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: colors.onTertiaryContainer,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 4),
              Text(
                track.subtitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: colors.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 6),
              // 有时间轴时显示当前句；纯文本显示状态提示，全文在下方歌词卡片里查看。
              Text(
                lyricPreview,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: lyricLine == null ? colors.outline : colors.primary,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  /// 进度条与两端时间；未知时长时禁用拖动并显示 0:00。
  Widget _buildProgress(BuildContext context, ThemeData theme) {
    final ColorScheme colors = theme.colorScheme;
    final int total = controller.durationMs;
    // 拖动中优先使用本地草稿值，让进度显示跟随手指而不等原生回调。
    final int position = (dragMs ?? controller.positionMs.toDouble())
        .round()
        .clamp(0, total > 0 ? total : (1 << 30))
        .toInt();
    final double maxValue = total > 0 ? total.toDouble() : 1.0;
    final double value = (dragMs ?? controller.positionMs.toDouble())
        .clamp(0, total > 0 ? total.toDouble() : 1.0)
        .toDouble();
    final bool canSeek = controller.prepared && total > 0;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        SliderTheme(
          data: SliderTheme.of(context).copyWith(
            trackHeight: 3,
            thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
            overlayShape: const RoundSliderOverlayShape(overlayRadius: 12),
          ),
          child: Slider(
            value: value,
            max: maxValue,
            // 准备完成前禁用拖动，但保持可见以显示缓冲进度为零。
            onChanged: canSeek ? onDragChanged : null,
            onChangeEnd: canSeek ? onDragEnd : null,
            activeColor: colors.primary,
            inactiveColor: colors.surfaceContainerHighest,
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: <Widget>[
              Text(
                formatMusicDuration(position),
                style: theme.textTheme.labelSmall?.copyWith(
                  color: colors.onSurfaceVariant,
                ),
              ),
              Text(
                formatMusicDuration(total),
                style: theme.textTheme.labelSmall?.copyWith(
                  color: colors.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  /// 播放控制行：模式、上一首、播放/暂停、下一首、悬浮窗。
  Widget _buildControls(ThemeData theme) {
    final ColorScheme colors = theme.colorScheme;
    final bool playing = controller.playing;
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: <Widget>[
        // 播放模式用弹出菜单直接选，不在按钮里循环点击猜当前模式。
        PopupMenuButton<MusicPlayMode>(
          tooltip: '播放模式：${controller.playMode.label}',
          icon: Icon(_playModeIcon(controller.playMode)),
          onSelected: (MusicPlayMode mode) =>
              unawaited(controller.setPlayMode(mode)),
          itemBuilder: (_) => <PopupMenuEntry<MusicPlayMode>>[
            // 列出全部模式，当前模式右侧打勾由下面判断控制。
            for (final MusicPlayMode mode in MusicPlayMode.values)
              PopupMenuItem<MusicPlayMode>(
                value: mode,
                child: Row(
                  children: <Widget>[
                    Icon(_playModeIcon(mode), size: 20),
                    const SizedBox(width: 10),
                    Expanded(child: Text(mode.label)),
                    // 当前模式右侧显示勾选，和首页布局菜单保持一致。
                    if (mode == controller.playMode)
                      Icon(Icons.check, size: 18, color: colors.primary),
                  ],
                ),
              ),
          ],
        ),
        IconButton(
          tooltip: '上一首',
          onPressed: controller.currentPath == null
              ? null
              : () => unawaited(controller.previous()),
          icon: const Icon(Icons.skip_previous),
        ),
        // 主播放按钮是实心圆，字号和点击面积都比两侧大。
        IconButton.filled(
          tooltip: playing ? '暂停' : '播放',
          iconSize: 32,
          onPressed: () => unawaited(controller.toggle()),
          icon: Icon(playing ? Icons.pause : Icons.play_arrow),
        ),
        IconButton(
          tooltip: '下一首',
          onPressed: controller.currentPath == null
              ? null
              : () => unawaited(controller.next()),
          icon: const Icon(Icons.skip_next),
        ),
        IconButton(
          tooltip: controller.overlayVisible ? '关闭悬浮窗' : '显示悬浮窗',
          onPressed: () => unawaited(onToggleOverlay()),
          icon: Icon(
            controller.overlayVisible
                ? Icons.picture_in_picture_alt
                : _overlayStyleIcon(controller.overlayStyle),
            color: controller.overlayVisible ? colors.primary : null,
          ),
        ),
      ],
    );
  }
}
// #endregion

// #region 歌词预览
/// 当前歌曲的歌词卡片：静态显示全文；[onEditTiming] 非空时提供校准时间入口（在线歌不显示）。
class _LyricsPanel extends StatelessWidget {
  /// 构造歌词卡片；[track] 提供歌词正文，[onEditTiming] 为 null 时隐藏校准按钮。
  const _LyricsPanel({required this.track, required this.onEditTiming});

  /// 当前歌曲数据，歌词来自其 `lrc` 字段。
  final MusicTrack track;

  /// 点击「校准时间 / 调整时间」时执行；为 null 表示当前曲目不支持写库校准。
  final VoidCallback? onEditTiming;

  /// 歌词卡片布局：状态说明、校准按钮和可滚动的歌词全文。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme colors = theme.colorScheme;
    final LrcDocument? timed = LrcDocument.parse(track.lrc);
    // 有时间轴时按文档行展示；没有时间轴时按纯文本行展示，二者都能在这里读到全文。
    final List<String> lines = timed == null
        ? plainLyricLines(track.lrc)
        : timed.lines.map((LrcLine line) => line.text).toList(growable: false);
    final String preview = lines.isEmpty ? '没有可显示的歌词行' : lines.join('\n');
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 12, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                const Expanded(child: AppSectionTitle('歌词')),
                // 本地歌曲才允许进入校准页写库；在线歌歌词为接口拉取结果只展示。
                if (onEditTiming != null)
                  TextButton.icon(
                    onPressed: onEditTiming,
                    icon: const Icon(Icons.tune, size: 18),
                    label: Text(timed == null ? '校准时间' : '调整时间'),
                  ),
              ],
            ),
            Text(
              timed == null
                  ? (onEditTiming != null
                        ? '纯文本歌词（未校准时间）：不随播放高亮；可点「校准时间」逐句对齐。'
                        : '纯文本歌词：接口未提供时间轴，不随播放高亮。')
                  : '已校准时间轴 · ${timed.lines.length} 句',
              style: theme.textTheme.bodySmall?.copyWith(
                color: timed == null
                    ? colors.tertiary
                    : colors.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 8),
            // 用限高滚动区展示全文，长歌词不会把播放控制挤出屏幕。
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 170),
              child: SingleChildScrollView(
                child: SizedBox(
                  width: double.infinity,
                  child: Text(
                    preview,
                    style: theme.textTheme.bodyMedium?.copyWith(height: 1.5),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
// #endregion

// #region 悬浮窗设置卡片
/// 悬浮窗设置卡片：切换多种样式、歌词行数、显示/关闭按钮与当前状态说明。
class _OverlayPanel extends StatelessWidget {
  /// 构造悬浮设置卡片；控制器提供当前样式与显隐状态。
  const _OverlayPanel({
    required this.controller,
    required this.onToggleOverlay,
  });

  /// 共享音乐控制器。
  final MusicController controller;

  /// 显示或关闭悬浮窗；未选歌时的提示由页面统一处理。
  final Future<void> Function() onToggleOverlay;

  /// 卡片布局：标题、说明、样式选择片、显隐按钮和状态提示。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme colors = theme.colorScheme;
    final MusicOverlayStyle selected = controller.overlayStyle;
    final bool visible = controller.overlayVisible;
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                Expanded(child: AppSectionTitle('桌面悬浮窗')),
                // 已显示时用主色小圆点标出，一眼能确认状态。
                if (visible)
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Icon(Icons.circle, size: 8, color: colors.primary),
                      const SizedBox(width: 5),
                      Text(
                        '已显示',
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: colors.primary,
                        ),
                      ),
                    ],
                  ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              '共 7 种样式，显示后可随时切换。桌面歌词为透明底文字、点击文字展开控制台；状态栏歌词固定位置不可手拖，由下方滑块全屏调位置。其余样式按住把手或卡片空白处拖动。',
              style: theme.textTheme.bodySmall?.copyWith(
                color: colors.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 10),
            // 两种悬浮样式用 ChoiceChip 直接呈现，切换后会立即保存并通知原生。
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: <Widget>[
                // 遍历全部悬浮样式生成可选项，图标与文案取自同一个枚举。
                for (final MusicOverlayStyle style in MusicOverlayStyle.values)
                  ChoiceChip(
                    avatar: Icon(_overlayStyleIcon(style), size: 18),
                    label: Text(style.label),
                    selected: selected == style,
                    // 已选中的样式不重复提交；切换后若悬浮窗在显示会立即生效。
                    onSelected: (_) {
                      // 只有点击了不同样式才保存并通知原生，避免重复请求。
                      if (style != selected) {
                        unawaited(controller.setOverlayStyle(style));
                      }
                    },
                  ),
              ],
            ),
            const SizedBox(height: 10),
            Text(
              selected.description,
              style: theme.textTheme.bodySmall?.copyWith(
                color: colors.onSurfaceVariant,
              ),
            ),
            // 支持单/双行切换的样式显示行数设置；其它样式不显示这个开关。
            if (selected.supportsLineToggle) ...<Widget>[
              const SizedBox(height: 10),
              Row(
                children: <Widget>[
                  Text('歌词显示行数', style: theme.textTheme.labelMedium),
                  const SizedBox(width: 10),
                  ChoiceChip(
                    label: const Text('单行'),
                    selected: controller.lyricsLines == 1,
                    // 已选单行时不重复提交；切成单行后原生悬浮窗窗口会立即变矮。
                    onSelected: (_) {
                      if (controller.lyricsLines != 1) {
                        unawaited(controller.setLyricsLines(1));
                      }
                    },
                  ),
                  const SizedBox(width: 8),
                  ChoiceChip(
                    label: const Text('双行'),
                    selected: controller.lyricsLines == 2,
                    // 双行显示当前句与下一句；已是双行时不重复提交。
                    onSelected: (_) {
                      if (controller.lyricsLines != 2) {
                        unawaited(controller.setLyricsLines(2));
                      }
                    },
                  ),
                ],
              ),
            ],
            // 状态栏歌词专属参数面板（对齐 QQ 音乐状态栏歌词设置项）。
            if (selected == MusicOverlayStyle.statusBar) ...<Widget>[
              const SizedBox(height: 12),
              _StatusBarConfigEditor(controller: controller),
            ],
            // 桌面歌词专属参数（主界面设置与悬浮窗控制台双向同步）。
            if (selected == MusicOverlayStyle.lyrics) ...<Widget>[
              const SizedBox(height: 12),
              _DesktopLyricConfigEditor(controller: controller),
            ],
            const SizedBox(height: 12),
            Align(
              alignment: Alignment.centerLeft,
              child: FilledButton.tonalIcon(
                onPressed: () => unawaited(onToggleOverlay()),
                icon: Icon(visible ? Icons.close : Icons.open_in_new, size: 18),
                label: Text(visible ? '关闭悬浮窗' : '显示悬浮窗'),
              ),
            ),
            const SizedBox(height: 8),
            Text(
              '首次使用需要允许「显示在其他应用上层」；歌词随播放自动获取。单行/双行作用于桌面歌词、流光玻璃和杂志大字。状态栏歌词固定位置、手指拖不动，「上下」滑块可在整个屏幕（含状态栏处到屏幕底部）自由调位置；桌面歌词点一下歌词文字即可展开控制台。关闭悬浮窗不会停止音乐。',
              style: theme.textTheme.bodySmall?.copyWith(
                color: colors.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 歌词颜色字符串转 Color（6 位 RRGGBB）。
Color _lyricHexColor(String hex) {
  final int? v = int.tryParse(hex, radix: 16);
  return Color(v == null ? 0xFFFFFFFF : (0xFF000000 | v));
}

/// QQ 绿强调色（滑块、开关激活色与色板选中框）。
const Color _overlayQqGreen = Color(0xFF31C27C);

/// 状态栏歌词参数编辑器：完全对应 QQ 音乐「状态栏歌词设置」截图项，改动实时同步悬浮窗并落库。
class _StatusBarConfigEditor extends StatelessWidget {
  /// 构造状态栏参数编辑器；[controller] 提供当前配置与更新方法。
  const _StatusBarConfigEditor({required this.controller});

  /// 音乐控制器。
  final MusicController controller;

  /// 构建滑块行（左标签 + QQ 绿滑块 + 右侧数值），紧凑适配手机宽度。
  Widget _sliderRow({
    required String label,
    required double value,
    required double min,
    required double max,
    required String trailing,
    required ValueChanged<double> onChanged,
    int? divisions,
  }) {
    return Row(
      children: <Widget>[
        SizedBox(width: 40, child: Text(label)),
        Expanded(
          child: SliderTheme(
            data: const SliderThemeData(
              activeTrackColor: _overlayQqGreen,
              inactiveTrackColor: Color(0xFFE3F6EC),
              thumbColor: Colors.white,
              overlayColor: Color(0x2231C27C),
              trackHeight: 4,
            ),
            child: Slider(
              value: value.clamp(min, max),
              min: min,
              max: max,
              divisions: divisions,
              onChanged: onChanged,
            ),
          ),
        ),
        SizedBox(
          width: 40,
          child: Text(
            trailing,
            textAlign: TextAlign.right,
            style: const TextStyle(fontSize: 11, color: Colors.grey),
          ),
        ),
      ],
    );
  }

  /// 构建颜色色板行；选中色块用绿色描边+勾选图标标识。
  Widget _colorRow(String selectedHex, ValueChanged<String> onPick) {
    return Row(
      children: <Widget>[
        const SizedBox(width: 40, child: Text('颜色')),
        Expanded(
          child: Wrap(
            spacing: 10,
            runSpacing: 8,
            children: <Widget>[
              for (final String hex in lyricColorHexes)
                InkWell(
                  onTap: () => onPick(hex),
                  borderRadius: BorderRadius.circular(6),
                  child: Container(
                    width: 28,
                    height: 28,
                    decoration: BoxDecoration(
                      color: _lyricHexColor(hex),
                      borderRadius: BorderRadius.circular(6),
                      border: Border.all(
                        color: selectedHex.toUpperCase() == hex
                            ? _overlayQqGreen
                            : Colors.black26,
                        width: selectedHex.toUpperCase() == hex ? 2.5 : 1,
                      ),
                    ),
                    child: selectedHex.toUpperCase() == hex
                        ? Icon(
                            Icons.check,
                            size: 16,
                            color:
                                hex.toUpperCase() == 'FFFFFF' ||
                                    hex.toUpperCase() == '31C27C'
                                ? const Color(0xFF14532D)
                                : Colors.white,
                          )
                        : null,
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }

  /// 构建整块参数卡片。
  @override
  Widget build(BuildContext context) {
    final StatusBarLyricConfig cfg = controller.statusBarConfig;
    final bool isOn =
        controller.overlayStyle == MusicOverlayStyle.statusBar &&
        controller.overlayVisible;
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surfaceContainerHighest
            .withValues(alpha: 0.45),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              const Expanded(
                child: Text(
                  '状态栏歌词参数',
                  style: TextStyle(fontWeight: FontWeight.w700, fontSize: 14),
                ),
              ),
              TextButton(
                onPressed: () => unawaited(controller.resetStatusBarConfig()),
                child: const Text(
                  '重置所有参数',
                  style: TextStyle(color: _overlayQqGreen),
                ),
              ),
            ],
          ),
          // 开启状态栏歌词：开启时切到状态栏样式并显示悬浮窗；关闭时收起悬浮窗（不影响播放）。
          SwitchListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: const Text('开启状态栏歌词'),
            activeThumbColor: Colors.white,
            activeTrackColor: _overlayQqGreen,
            value: isOn,
            onChanged: (bool on) async {
              if (on) {
                await controller.setOverlayStyle(MusicOverlayStyle.statusBar);
                if (!controller.overlayVisible) await controller.showOverlay();
              } else if (controller.overlayVisible) {
                await controller.hideOverlay();
              }
            },
          ),
          SwitchListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: const Text('点击播放暂停'),
            subtitle: const Text('开启后点击歌词文字可播放或暂停（位置固定不可拖）'),
            activeThumbColor: Colors.white,
            activeTrackColor: _overlayQqGreen,
            value: cfg.tapToPause,
            onChanged: (bool v) => unawaited(
              controller.updateStatusBarConfig(cfg.copyWith(tapToPause: v)),
            ),
          ),
          SwitchListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: const Text('暂停时显示歌词/歌名'),
            activeThumbColor: Colors.white,
            activeTrackColor: _overlayQqGreen,
            value: cfg.showWhenPaused,
            onChanged: (bool v) => unawaited(
              controller.updateStatusBarConfig(cfg.copyWith(showWhenPaused: v)),
            ),
          ),
          const SizedBox(height: 6),
          Row(
            children: <Widget>[
              const SizedBox(width: 52, child: Text('显示内容')),
              Expanded(
                child: Align(
                  alignment: Alignment.centerRight,
                  child: SegmentedButton<String>(
                    showSelectedIcon: false,
                    segments: const <ButtonSegment<String>>[
                      ButtonSegment<String>(value: 'title', label: Text('歌名')),
                      ButtonSegment<String>(value: 'lyric', label: Text('歌词')),
                    ],
                    selected: <String>{cfg.contentMode},
                    onSelectionChanged: (Set<String> s) => unawaited(
                      controller.updateStatusBarConfig(
                        cfg.copyWith(contentMode: s.first),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            children: <Widget>[
              const SizedBox(width: 52, child: Text('对齐方式')),
              Expanded(
                child: Align(
                  alignment: Alignment.centerRight,
                  child: SegmentedButton<String>(
                    showSelectedIcon: false,
                    segments: const <ButtonSegment<String>>[
                      ButtonSegment<String>(value: 'left', label: Text('居左')),
                      ButtonSegment<String>(value: 'center', label: Text('居中')),
                      ButtonSegment<String>(value: 'right', label: Text('居右')),
                    ],
                    selected: <String>{cfg.align},
                    onSelectionChanged: (Set<String> s) => unawaited(
                      controller.updateStatusBarConfig(
                        cfg.copyWith(align: s.first),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          _sliderRow(
            label: '左右',
            value: cfg.hOffset,
            min: 0,
            max: 1,
            divisions: 100,
            trailing: '${(cfg.hOffset * 100).round()}%',
            onChanged: (double v) => unawaited(
              controller.updateStatusBarConfig(cfg.copyWith(hOffset: v)),
            ),
          ),
          _sliderRow(
            label: '上下',
            value: cfg.vOffset,
            min: 0,
            max: 1,
            divisions: 100,
            trailing: '${(cfg.vOffset * 100).round()}%',
            onChanged: (double v) => unawaited(
              controller.updateStatusBarConfig(cfg.copyWith(vOffset: v)),
            ),
          ),
          _sliderRow(
            label: '宽度',
            value: cfg.widthRatio,
            min: 0.25,
            max: 1,
            divisions: 75,
            trailing: '${(cfg.widthRatio * 100).round()}%',
            onChanged: (double v) => unawaited(
              controller.updateStatusBarConfig(cfg.copyWith(widthRatio: v)),
            ),
          ),
          _sliderRow(
            label: '透明度',
            value: cfg.opacity,
            min: 0,
            max: 1,
            divisions: 100,
            trailing: '${(cfg.opacity * 100).round()}%',
            onChanged: (double v) => unawaited(
              controller.updateStatusBarConfig(cfg.copyWith(opacity: v)),
            ),
          ),
          Padding(
            padding: const EdgeInsets.only(left: 40, bottom: 2),
            child: Text(
              '透明度为 0 时无底色纯文字；上下为 0 在屏幕最顶端（状态栏处），100% 在屏幕最底部',
              style: TextStyle(fontSize: 10.5, color: Colors.grey.shade600),
            ),
          ),
          _sliderRow(
            label: '字号',
            value: cfg.fontSize,
            min: 11,
            max: 26,
            divisions: 30,
            trailing: cfg.fontSize.round().toString(),
            onChanged: (double v) => unawaited(
              controller.updateStatusBarConfig(cfg.copyWith(fontSize: v)),
            ),
          ),
          const SizedBox(height: 4),
          _colorRow(
            cfg.colorHex,
            (String hex) => unawaited(
              controller.updateStatusBarConfig(cfg.copyWith(colorHex: hex)),
            ),
          ),
        ],
      ),
    );
  }
}

/// 桌面歌词主界面参数卡：锁定位置、字号与颜色；也可在桌面歌词上点文字展开控制台调节。
class _DesktopLyricConfigEditor extends StatelessWidget {
  /// 构造桌面歌词参数卡。
  const _DesktopLyricConfigEditor({required this.controller});

  /// 音乐控制器。
  final MusicController controller;

  /// 构建字号滑块与颜色色板。
  @override
  Widget build(BuildContext context) {
    final DesktopLyricConfig cfg = controller.desktopConfig;
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surfaceContainerHighest
            .withValues(alpha: 0.45),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            '桌面歌词参数（点悬浮窗上的歌词文字也可展开控制台）',
            style: TextStyle(fontSize: 12, color: Colors.grey.shade700),
          ),
          SwitchListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: const Text('固定位置（锁定后拖不动）'),
            subtitle: const Text('未固定时按住歌词文字滑动即可拖动位置'),
            activeThumbColor: Colors.white,
            activeTrackColor: _overlayQqGreen,
            value: cfg.locked,
            onChanged: (bool v) => unawaited(
              controller.updateDesktopConfig(cfg.copyWith(locked: v)),
            ),
          ),
          Row(
            children: <Widget>[
              const SizedBox(width: 40, child: Text('字号')),
              Expanded(
                child: Slider(
                  value: cfg.fontSize,
                  min: 14,
                  max: 40,
                  divisions: 26,
                  activeColor: _overlayQqGreen,
                  label: '${cfg.fontSize.round()}',
                  onChanged: (double v) => unawaited(
                    controller.updateDesktopConfig(cfg.copyWith(fontSize: v)),
                  ),
                ),
              ),
              SizedBox(
                width: 32,
                child: Text(
                  '${cfg.fontSize.round()}',
                  textAlign: TextAlign.right,
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Wrap(
            spacing: 12,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              const Text('颜色', style: TextStyle(fontSize: 13)),
              for (final String hex in lyricColorHexes)
                InkWell(
                  onTap: () => unawaited(
                    controller.updateDesktopConfig(cfg.copyWith(colorHex: hex)),
                  ),
                  borderRadius: BorderRadius.circular(14),
                  child: Container(
                    width: 24,
                    height: 24,
                    decoration: BoxDecoration(
                      color: _lyricHexColor(hex),
                      shape: BoxShape.circle,
                      border: Border.all(
                        color: cfg.colorHex.toUpperCase() == hex
                            ? _overlayQqGreen
                            : Colors.black26,
                        width: cfg.colorHex.toUpperCase() == hex ? 2.5 : 1,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }
}
// #endregion

// #region 播放列表项
/// 单首歌曲所在行：封面、标题、歌手/专辑/时长、溢出菜单（播放、歌词导入与校准、删除）。
class _TrackTile extends StatelessWidget {
  /// 构造列表项；下标用于播放，菜单可导出 MP3、导入/校准歌词或删除，也支持多选模式。
  const _TrackTile({
    required this.track,
    required this.controller,
    required this.onPlay,
    required this.onImportLyrics,
    required this.onEditLyricsTiming,
    required this.onExportMp3,
    required this.onDelete,
    required this.exportSelectionMode,
    required this.exportSelected,
    required this.onToggleExportSelect,
  });

  /// 歌曲数据。
  final MusicTrack track;

  /// 共享控制器，用于读取当前播放歌曲与忙碌状态。
  final MusicController controller;

  /// 点整行或菜单「播放」时执行。
  final VoidCallback onPlay;

  /// 菜单「导入歌词 / 更换歌词」时执行，文件选择与保存由控制器负责。
  final VoidCallback onImportLyrics;

  /// 菜单「校准歌词时间」时执行，打开逐句时间校准页。
  final VoidCallback onEditLyricsTiming;

  /// 菜单「导出 MP3」时执行。
  final VoidCallback onExportMp3;

  /// 菜单「删除」时执行，确认流程由页面负责。
  final VoidCallback onDelete;

  /// 是否处于导出多选模式；为 true 时点行切换勾选而非播放。
  final bool exportSelectionMode;

  /// 当前歌曲是否已被勾选。
  final bool exportSelected;

  /// 切换当前歌曲勾选状态的回调。
  final VoidCallback onToggleExportSelect;

  /// 列表项布局；当前歌曲高亮，正在播放时封面叠加跳动图标；多选模式前置勾选框。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme colors = theme.colorScheme;
    final bool selected = controller.currentPath == track.path;
    // 时长未知时只显示歌手与专辑，避免把 0:00 当作真实时长。
    final String duration = track.durationMs > 0
        ? ' · ${formatMusicDuration(track.durationMs)}'
        : '';
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      color: exportSelectionMode && exportSelected
          ? colors.secondaryContainer.withValues(alpha: 0.45)
          : null,
      child: ListTile(
        contentPadding: const EdgeInsets.fromLTRB(12, 6, 4, 6),
        // 多选模式下点行只切勾选；普通模式忙碌时禁用播放。
        onTap: exportSelectionMode
            ? onToggleExportSelect
            : (controller.busy ? null : onPlay),
        leading: exportSelectionMode
            ? Checkbox(
                value: exportSelected,
                onChanged: (_) => onToggleExportSelect(),
              )
            : _MusicCover(
                coverPath: track.coverPath,
                size: 48,
                showPlaying: selected && controller.playing,
                highlighted: selected,
              ),
        title: Text(
          track.displayTitle,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: theme.textTheme.bodyLarge?.copyWith(
            fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
            color: selected ? colors.primary : colors.onSurface,
          ),
        ),
        subtitle: Text(
          '${track.subtitle}$duration',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: theme.textTheme.bodySmall?.copyWith(
            color: colors.onSurfaceVariant,
          ),
        ),
        // 多选模式隐藏右侧菜单避免误触导出/删除；普通模式展示完整歌曲操作。
        trailing: exportSelectionMode
            ? Icon(
                exportSelected
                    ? Icons.check_circle
                    : Icons.radio_button_unchecked,
                color: exportSelected ? colors.primary : colors.outline,
              )
            : PopupMenuButton<_TrackMenuAction>(
                tooltip: '歌曲操作',
                onSelected: (_TrackMenuAction action) {
                  switch (action) {
                    // 菜单播放与点整行效果相同。
                    case _TrackMenuAction.play:
                      onPlay();
                    // 导入歌词让用户显式选择 .lrc，成功后页面会刷新当前歌词。
                    case _TrackMenuAction.importLyrics:
                      onImportLyrics();
                    // 校准时间进入独立编辑页，可逐句填写或取当前播放进度。
                    case _TrackMenuAction.editTiming:
                      onEditLyricsTiming();
                    // 导出 MP3 交给页面处理另存位置与转码反馈。
                    case _TrackMenuAction.exportMp3:
                      onExportMp3();
                    // 删除会先弹确认框。
                    case _TrackMenuAction.delete:
                      onDelete();
                  }
                },
                itemBuilder: (_) => <PopupMenuEntry<_TrackMenuAction>>[
                  const PopupMenuItem<_TrackMenuAction>(
                    value: _TrackMenuAction.play,
                    child: ListTile(
                      leading: Icon(Icons.play_arrow),
                      title: Text('播放'),
                      contentPadding: EdgeInsets.zero,
                      dense: true,
                    ),
                  ),
                  PopupMenuItem<_TrackMenuAction>(
                    value: _TrackMenuAction.importLyrics,
                    child: ListTile(
                      leading: const Icon(Icons.lyrics_outlined),
                      // 已有歌词时改叫「更换歌词」，用户能一眼看出会覆盖旧歌词。
                      title: Text(track.lrc == null ? '导入歌词' : '更换歌词'),
                      contentPadding: EdgeInsets.zero,
                      dense: true,
                    ),
                  ),
                  // 已有歌词时才显示校准入口；纯文本歌词可在这里逐句对齐时间。
                  if (track.lrc != null)
                    const PopupMenuItem<_TrackMenuAction>(
                      value: _TrackMenuAction.editTiming,
                      child: ListTile(
                        leading: Icon(Icons.tune),
                        title: Text('校准歌词时间'),
                        contentPadding: EdgeInsets.zero,
                        dense: true,
                      ),
                    ),
                  const PopupMenuItem<_TrackMenuAction>(
                    value: _TrackMenuAction.exportMp3,
                    child: ListTile(
                      leading: Icon(Icons.file_download_outlined),
                      title: Text('导出 MP3'),
                      contentPadding: EdgeInsets.zero,
                      dense: true,
                    ),
                  ),
                  const PopupMenuItem<_TrackMenuAction>(
                    value: _TrackMenuAction.delete,
                    child: ListTile(
                      leading: Icon(Icons.delete_outline),
                      title: Text('删除'),
                      contentPadding: EdgeInsets.zero,
                      dense: true,
                    ),
                  ),
                ],
              ),
      ),
    );
  }
}
// #endregion

// #region 在线搜索结果列表项
/// QQ 在线搜索结果单首行：封面、标题、歌手/专辑/时长/会员标记与取链加载态。
class _OnlineResultTile extends StatelessWidget {
  /// 构造在线结果行；点击整行触发 [onPlay]，点下载图标触发 [onDownload]。
  const _OnlineResultTile({
    required this.track,
    required this.song,
    required this.controller,
    required this.onPlay,
    required this.onDownload,
  });

  /// 由控制器合并好封面与歌词缓存后的展示对象。
  final MusicTrack track;

  /// QQ 原始搜索元数据（用于会员曲参考标签）。
  final QqSong song;

  /// 共享音乐控制器，用于判断选中高亮与当前是否正在取链/下载。
  final MusicController controller;

  /// 点击播放回调。
  final VoidCallback onPlay;

  /// 点击下载到本地库回调。
  final VoidCallback onDownload;

  /// 行布局；尾部放下载状态按钮与在线播放图标按钮。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme colors = theme.colorScheme;
    final bool selected = controller.currentPath == track.path;
    final bool resolving = controller.isOnlineResolving(track.path);
    final bool downloading = controller.isOnlineDownloading(song);
    final bool downloaded = controller.isOnlineDownloaded(song);
    final String duration = track.durationMs > 0
        ? ' · ${formatMusicDuration(track.durationMs)}'
        : '';
    final String vipTag = song.payPlay ? ' · 会员曲' : '';
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: ListTile(
        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
        onTap: onPlay,
        leading: _MusicCover(
          coverPath: track.coverPath,
          size: 48,
          showPlaying: selected && controller.playing,
          highlighted: selected,
        ),
        title: Text(
          track.displayTitle,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: theme.textTheme.bodyLarge?.copyWith(
            fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
            color: selected ? colors.primary : colors.onSurface,
          ),
        ),
        subtitle: Text(
          '${track.subtitle}$duration$vipTag',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: theme.textTheme.bodySmall?.copyWith(
            color: colors.onSurfaceVariant,
          ),
        ),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            // 下载按钮三态：下载中转圈、已下载打勾（提示去本地页）、未下载箭头图标。
            if (downloading)
              const Padding(
                padding: EdgeInsets.symmetric(horizontal: 12),
                child: SizedBox(
                  width: 22,
                  height: 22,
                  child: CircularProgressIndicator(strokeWidth: 2.2),
                ),
              )
            else if (downloaded)
              IconButton(
                onPressed: onDownload,
                tooltip: '已下载到本地',
                icon: Icon(Icons.download_done, color: colors.primary),
              )
            else
              IconButton(
                onPressed: onDownload,
                tooltip: '下载歌曲和歌词到本地',
                icon: const Icon(Icons.download_outlined),
              ),
            // 在线试听图标或取链中进度圈；与下载按钮独立，不互相覆盖。
            if (resolving && !selected)
              const Padding(
                padding: EdgeInsets.all(12),
                child: SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              )
            else
              IconButton(
                onPressed: onPlay,
                tooltip: selected ? '正在播放' : '在线试听',
                icon: Icon(
                  selected ? Icons.graphic_eq : Icons.play_circle_outline,
                  color: selected ? colors.primary : colors.outline,
                ),
              ),
          ],
        ),
      ),
    );
  }
}
// #endregion

// #region 共用展示件
/// 专辑封面块：有内嵌封面时显示缓存图片，否则显示主题色渐变与音符占位。
class _MusicCover extends StatelessWidget {
  /// 构造封面；[size] 同时决定圆角与图标大小。
  const _MusicCover({
    required this.coverPath,
    required this.size,
    this.showPlaying = false,
    this.highlighted = false,
  });

  /// 原生导出的封面缓存路径；没有封面时为 null。
  final String? coverPath;

  /// 封面边长逻辑像素。
  final double size;

  /// 是否在封面上叠加「正在播放」图标。
  final bool showPlaying;

  /// 是否为当前歌曲；只影响边框颜色。
  final bool highlighted;

  /// 封面布局：占位与真实图片共用同一裁剪区域，避免加载失败时破坏行高。
  @override
  Widget build(BuildContext context) {
    final ColorScheme colors = Theme.of(context).colorScheme;
    // 没有封面时用主题色渐变与音符占位，保持列表行高和圆角一致。
    final Widget fallback = Container(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: <Color>[colors.primaryContainer, colors.secondaryContainer],
        ),
      ),
      alignment: Alignment.center,
      child: Icon(
        Icons.music_note,
        size: size * 0.5,
        color: colors.onPrimaryContainer,
      ),
    );
    final String? path = coverPath;
    // 只有路径非空时才尝试读图；读图失败由 errorBuilder 落回占位块。
    final Widget image = path == null
        ? fallback
        : Image.file(
            File(path),
            width: size,
            height: size,
            fit: BoxFit.cover,
            errorBuilder: (
              BuildContext context,
              Object error,
              StackTrace? stack,
            ) => fallback,
          );
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(size * 0.22),
        border: highlighted
            ? Border.all(color: colors.primary, width: 1.5)
            : null,
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(size * 0.22 - 1.5),
        child: Stack(
          fit: StackFit.expand,
          children: <Widget>[
            image,
            // 正在播放时叠一层半透明遮罩和跳动图标，当前歌曲一眼可见。
            if (showPlaying)
              Container(
                color: Colors.black45,
                alignment: Alignment.center,
                child: Icon(
                  Icons.graphic_eq,
                  color: Colors.white,
                  size: size * 0.45,
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// 空媒体库引导：说明导入范围与歌词规则，并提供主要导入按钮。
class _EmptyLibrary extends StatelessWidget {
  /// 构造空状态；点击按钮打开文件选择器。
  const _EmptyLibrary({required this.onImport});

  /// 导入入口。
  final Future<void> Function() onImport;

  /// 空状态布局：图标、标题、说明和导入按钮居中排列。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme colors = theme.colorScheme;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(
              Icons.library_music_outlined,
              size: 56,
              color: colors.onSurfaceVariant,
            ),
            const SizedBox(height: 16),
            Text('还没有本地音乐', style: theme.textTheme.titleMedium),
            const SizedBox(height: 8),
            Text(
              '从手机里选择音频文件导入，应用会保存一份私有副本。\n'
              '支持 mp3、flac、m4a、aac、wav、ogg、opus。\n'
              '导入后在歌曲菜单里点「导入歌词」选择 .lrc / .txt / .qrc 歌词，纯文本可再手动校准时间。',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(
                color: colors.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 20),
            FilledButton.icon(
              onPressed: () => unawaited(onImport()),
              icon: const Icon(Icons.playlist_add),
              label: const Text('导入本地音乐'),
            ),
          ],
        ),
      ),
    );
  }
}

/// 错误提示条：浅红底、错误图标、文字和关闭按钮。
class _ErrorBanner extends StatelessWidget {
  /// 构造错误条；[onDismiss] 由控制器清空错误。
  const _ErrorBanner({required this.message, required this.onDismiss});

  /// 可读错误内容。
  final String message;

  /// 关闭按钮回调。
  final VoidCallback onDismiss;

  /// 错误条布局。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme colors = theme.colorScheme;
    return Container(
      decoration: BoxDecoration(
        color: colors.errorContainer,
        borderRadius: BorderRadius.circular(12),
      ),
      padding: const EdgeInsets.fromLTRB(12, 8, 4, 8),
      child: Row(
        children: <Widget>[
          Icon(Icons.error_outline, size: 20, color: colors.onErrorContainer),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              message,
              style: theme.textTheme.bodySmall?.copyWith(
                color: colors.onErrorContainer,
              ),
            ),
          ),
          IconButton(
            tooltip: '关闭提示',
            onPressed: onDismiss,
            icon: Icon(Icons.close, size: 18, color: colors.onErrorContainer),
          ),
        ],
      ),
    );
  }
}
// #endregion
