// ─────────────────────────────────────────────────────────────
// 文件：lib/app.dart
// 职责：工具箱中文组件文案、明暗主题切换/壳设置、最近入口及计时/闹钟/朗读/音乐导航，
//       并在读出设置后让桌面图标入口与设置一致。
// 取舍：朗读通知只在系统允许的正常解锁后打开阅读器，不开启锁屏展示或后台声音。
//       配色与组件外观统一由 theme/app_theme.dart 定义，这里只按外观设置选用明暗哪一套。
//       桌面图标的同步放在首帧之后，不占用冷启动时间；失败只记日志，不打断使用工具。
// 对外入口：MingYpApp；各功能仍自行管理页面、状态与存储。
// 取舍：保留旧 /timer 身份以兼容悬浮返回，新增 /alarm-ring 响铃页；同名
//       当前路由不重复堆叠，提前连通道不自动创建旧计时引擎或申请权限。
// ─────────────────────────────────────────────────────────────

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';

import 'features/ebook/ebook_reader_page.dart';
import 'features/ebook/ebook_speech_client.dart';
import 'features/music/music_controller.dart';
import 'features/music/music_page.dart';
import 'features/timer/alarm_controller.dart';
import 'features/timer/alarm_platform.dart';
import 'features/timer/alarm_ringing_page.dart';
import 'features/timer/timer_client.dart';
import 'features/timer/timer_page.dart';
import 'pages/home_page.dart';
import 'features/notes/notes_repository.dart';
import 'features/notes/notes_images_domain.dart';
import 'features/notes/notes_editor_domain.dart';
import 'features/notes/notes_page.dart';
import 'platform/home_widget_service.dart';
import 'platform/share_receive_service.dart';
import 'theme/app_theme.dart';
import 'toolbox/toolbox_controller.dart';
import 'toolbox/toolbox_domain.dart';
import 'toolbox/toolbox_launcher_client.dart';

// #region 工具箱根组件
/// 主应用壳，保存 Navigator 身份以处理小窗从其他应用返回。
class MingYpApp extends StatefulWidget {
  /// 根页面持有唯一导航器，避免通知和悬浮返回创建另一套应用状态。
  const MingYpApp({super.key});

  /// 创建根应用状态；Navigator 身份、主题与导航回调都活在下面那个 State 里。
  @override
  State<MingYpApp> createState() => _MingYpAppState();
}

/// 根应用的状态：持有唯一 Navigator、主题选择，并接住各模块的通知导航。
///
/// 这里只做「壳」该做的事：主题、本地化、路由与通知转导航。
/// 各功能的业务数据与控制器不放在这里——它们由各自模块管理，
/// 根组件只在启动时把三条平台通道接上，失败也只记日志。
class _MingYpAppState extends State<MingYpApp> {
  final GlobalKey<NavigatorState> _navigator = GlobalKey<NavigatorState>();
  final _TimerRouteObserver _routes = _TimerRouteObserver();
  // 根组件独占壳设置，主题重建不更换 Navigator 或各模块已挂载状态。
  final ToolboxController _settings = ToolboxController();
  // 只有外观变化才重建壳；进入工具记录最近使用时不重复计算两套 Material 色阶。
  ToolboxAppearance _appearance = ToolboxAppearance.system;
  // 明暗两套都来自统一的简约主题；这里持有引用是为了切外观时直接换，不重算任何色阶。
  late final ThemeData _lightTheme = AppTheme.light;
  late final ThemeData _darkTheme = AppTheme.dark;
  // 通知连点共享一次离开响铃窗口的握手，不在 await 期间叠加两个阅读器。
  bool _openingBook = false;

  /// 首帧前挂上设置监听与通知导航回调，并连接三条平台通道。
  ///
  /// 三个 attach 都独立 catch：任何一条失败都不阻断其它功能，
  /// 用户进入对应页面时会看到明确错误并可重试。
  @override
  void initState() {
    super.initState();
    _settings.addListener(_onAppearanceChanged);
    unawaited(_initializeSettings());
    _routes.onToolOpened = (String id) {
      // Navigator 首次挂载也会通知；延后一帧发布设置，避免在建树中 setState。
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_settings.recordUse(id));
      });
    };
    TimerClient.instance.onOpenTimer = _openTimer;
    AlarmController.instance.onOpenAlarm = _openAlarm;
    EbookSpeechClient.instance.onOpenBook = _openBook;
    MusicController.instance.onOpenMusic = _openMusic;
    // 应用启动后异步接上音乐宿主并读媒体库；失败只会在音乐页显示，不阻断启动。
    unawaited(MusicController.instance.initialize());
    unawaited(
      AlarmController.instance.attach().catchError((Object error) {
        // 先收通知与锁屏响铃名单，不能等首帧后的数据库恢复才交付打开请求。
        debugPrint('系统闹钟通道连接失败：$error');
      }),
    );
    unawaited(
      EbookSpeechClient.instance.attach().catchError((Object error) {
        // 朗读只订阅已有快照，平台失败不阻断其它工具，也不偷偷创建服务。
        debugPrint('系统朗读通道连接失败：$error');
      }),
    );
    unawaited(
      TimerClient.instance.attach().catchError((Object error) {
        // 平台接入失败不阻断其他功能；用户进入计时页时可看到明确错误并重试。
        debugPrint('系统计时通道连接失败：$error');
      }),
    );
    // 系统分享接收：挂上暖启动监听并领取冷启动缓存的分享文本。
    unawaited(_attachShareReceiver());
    // 桌面小组件：挂上点击监听并领取冷启动缓存的动作。
    unawaited(_attachHomeWidget());
  }

  /// 挂上系统分享监听并处理冷启动缓存内容；失败只记日志，不阻断应用启动。
  Future<void> _attachShareReceiver() async {
    try { // 通道不可用或领取失败时只记日志，不阻断启动
      ShareReceiveService.attach(_saveSharedContent);
      final SharedReceiveContent? pending = await ShareReceiveService.consumePending();
      // 冷启动时原生可能已缓存一次分享内容，立即保存为笔记。
      if (pending != null && mounted) await _saveSharedContent(pending);
    } catch (error) {
      // 非 Android 或通道失败不影响其他功能。
      debugPrint('系统分享接收通道连接失败：$error');
    }
  }

  /// 挂上桌面小组件监听并领取冷启动动作；失败只记日志，不阻断启动。
  Future<void> _attachHomeWidget() async {
    try { // 通道不可用或领取失败时只记日志，不阻断启动
      HomeWidgetService.attach(_handleHomeWidgetAction);
      final HomeWidgetAction? pending = await HomeWidgetService.consumePending();
      // 冷启动时原生可能已缓存一次小组件动作，立即执行。
      if (pending != null && mounted) _handleHomeWidgetAction(pending);
    } catch (error) {
      // 非 Android 或通道失败不影响其他功能。
      debugPrint('桌面小组件通道连接失败：$error');
    }
  }

  /// 处理小组件动作：按动作打开对应页面；新笔记直接进编辑器。
  void _handleHomeWidgetAction(HomeWidgetAction action) {
    if (!mounted || _navigator.currentState == null) return;
    switch (action) {
      // 打开签到中心。
      case HomeWidgetAction.checkin:
        _navigator.currentState!.pushNamed<void>('/tool/checkin');
      // 打开计时器。
      case HomeWidgetAction.timer:
        _navigator.currentState!.pushNamed<void>('/timer');
      // 新建笔记：直接进入空白编辑器，用户写完再保存。
      case HomeWidgetAction.newNote:
        _navigator.currentState!.push<void>(
          MaterialPageRoute<void>(
            settings: const RouteSettings(name: '/tool/notes'),
            builder: (_) => const NotesPage(openNewOnReady: true),
          ),
        );
    }
  }

  /// 把系统分享的文字或图片保存为一篇新笔记；失败只记日志，不抛到 UI。
  Future<void> _saveSharedContent(SharedReceiveContent content) async {
    try {
      // 文字分享：直接以文字为正文新建笔记。
      if (content.kind == 'text') {
        final String clean = content.text?.trim() ?? '';
        // 空分享内容不创建笔记。
        if (clean.isEmpty) return;
        await NotesRepository.create(clean);
      } else if (content.kind == 'image') {
        final String path = content.path ?? '';
        final File file = File(path);
        // 图片临时文件不存在时放弃本次分享。
        if (path.isEmpty || !await file.exists()) return;
        final List<int> bytes = await file.readAsBytes();
        // 空图片不创建笔记。
        if (bytes.isEmpty) return;
        final extension = path.toLowerCase().endsWith('.png')
            ? 'png'
            : path.toLowerCase().endsWith('.webp')
                ? 'webp'
                : path.toLowerCase().endsWith('.gif')
                    ? 'gif'
                    : 'jpg';
        final NotesImageSession session = await NotesRepository.beginImageSession();
        try { // 提交失败回滚并清理本次暂存副本
          final NoteImage image = await NotesRepository.stageImage(
            session,
            Uint8List.fromList(bytes),
            '分享图片.$extension',
          );
          final NotesEditorChange change = insertNotesImage(
            '',
            selectionStart: 0,
            selectionEnd: 0,
            image: image,
          );
          // 图片会话随新笔记一起提交，失败时回滚暂存副本。
          await NotesRepository.create(change.text, imageSession: session);
        } catch (error) { // 清理本次图片会话后继续向外抛出，由外层日志记录
          await NotesRepository.discardImageSession(session);
          rethrow;
        }
      } else {
        // 未知分享类型直接忽略，不创建空笔记。
        return;
      }
      if (!mounted) return; // 保存期间页面可能已销毁，此时不再提示
      final BuildContext? context = _navigator.currentContext;
      // 当前有可见页面时给出提示，告诉用户分享内容已保存。
      if (context != null) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          const SnackBar(content: Text('已把分享的内容保存为新笔记，可在「笔记」中查看')),
        );
      }
    } catch (error) {
      // 保存失败只记录日志，不抛到 UI 导致启动崩溃。
      debugPrint('保存系统分享文本失败：$error');
    }
  }

  // 首页和设置页各自订阅顺序及最近记录；应用壳只处理真正的明暗主题变化。
  void _onAppearanceChanged() {
    final ToolboxAppearance next = _settings.preferences.appearance;
    if (mounted && _appearance != next) setState(() => _appearance = next);
  }

  // 读出设置后让桌面入口与之一致：收尾「设置已保存但桌面还没改完」的情况，
  // 也负责在自定义快捷方式被删后把内置图标放回来。等首帧画完再做，不拖慢冷启动。
  Future<void> _initializeSettings() async {
    final bool loaded = await _settings.initialize();
    if (!loaded) return;
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted) return;
    try {
      await ToolboxLauncherClient.instance.sync(_settings.preferences.launcher);
    } catch (error) {
      // 同步失败不影响使用工具；下次回到前台、开机或更新时原生层还会再核对一次。
      debugPrint('同步桌面图标失败：$error');
    }
  }

  /// 计时通知的导航回调：跳到计时页。
  ///
  /// 已经在计时页时不再堆叠一层，避免连点通知压出多个页面。
  void _openTimer() {
    if (!mounted || _navigator.currentState == null) return;
    if (_routes.currentName != '/timer') {
      _navigator.currentState!.pushNamed<void>('/timer');
    }
  }

  // 通知只请求导航，是否有正在响铃名单由闹钟模块决定，不在根组件算周期。
  void _openAlarm() {
    if (!mounted || _navigator.currentState == null) return;
    final String target = AlarmController.instance.ringing.isEmpty
        ? '/timer'
        : '/alarm-ring';
    if (_routes.currentName != target) {
      _navigator.currentState!.pushNamed<void>(target);
    }
  }

  /// 音乐悬浮窗或媒体通知点击的导航回调：直接打开音乐页。
  ///
  /// 已经在音乐页时不再压栈，避免连续点悬浮窗叠出多个音乐页。
  void _openMusic() {
    // 根组件未挂载或导航器未就绪时忽略，由下一次点击再触发。
    if (!mounted || _navigator.currentState == null) return;
    // 已经在音乐页说明用户就在目标页，无需重复打开。
    if (_routes.currentName == '/tool/music') return;
    _navigator.currentState!.push<void>(
      MaterialPageRoute<void>(
        settings: const RouteSettings(name: '/tool/music'),
        builder: (_) => const MusicPage(),
      ),
    );
  }

  // 语音通知只导航到同一 bookId 路由；已有本书阅读器时不再叠加第二页。
  void _openBook(int bookId) => unawaited(_openBookAfterUnlock(bookId));

  /// 从朗读通知打开阅读器；若当前停在响铃页，先完成「离开响铃」握手。
  ///
  /// 这一步不能省：锁屏保护层还在时直接跳阅读器，会把阅读正文
  /// 暴露在锁屏上。所以先确认可以离开响铃，再撤掉窗口保护，最后才导航。
  /// `_openingBook` 防止通知连点叠出两个阅读器。
  Future<void> _openBookAfterUnlock(int bookId) async {
    // 未挂载、导航器未就绪、非法书 ID、或已有一次打开在途：都放弃。
    if (!mounted ||
        _navigator.currentState == null ||
        bookId <= 0 ||
        _openingBook) {
      return;
    }
    final String target = '/ebook-reader/$bookId';
    // 已经在这本书的阅读页上，不再重复压入。
    if (_routes.currentName == target) return;
    _openingBook = true;
    try {
      if (_routes.currentName == '/alarm-ring') {
        // native 已经检查 Keyguard，仍再次走旧响铃离页握手；先撤资格再露正文，避免继承锁屏窗口。
        // 任一步失败都直接放弃导航，绝不绕过锁屏保护。
        if (!await AlarmPlatform.canLeaveRinging()) return;
        await AlarmPlatform.ringingViewHidden();
      }
      if (mounted &&
          _navigator.currentState != null &&
          _routes.currentName != target) {
        unawaited(_navigator.currentState!.pushNamed<void>(target));
      }
    } catch (error) {
      // 窗口保护撤销失败宁可不导航，不能为了打开书籍绕过现有黑盖与 Keyguard。
      debugPrint('通知打开阅读器失败：$error');
    } finally {
      // 无论成败都要放开「打开中」标记。
      _openingBook = false;
    }
  }

  /// 销毁时摘掉全部回调与监听，避免对已销毁的根组件回调。
  ///
  /// 三个 onOpenXxx 是挂在模块单例上的，不清空的话它们会一直指向
  /// 这次已销毁的根状态，下一次启动可能触发到旧对象。
  @override
  void dispose() {
    EbookSpeechClient.instance.onOpenBook = null;
    AlarmController.instance.onOpenAlarm = null;
    TimerClient.instance.onOpenTimer = null;
    MusicController.instance.onOpenMusic = null;
    _routes.onToolOpened = null;
    _settings.removeListener(_onAppearanceChanged);
    _settings.dispose();
    super.dispose();
  }

  // 页面外观全部由 theme/app_theme.dart 决定；阅读纸面和后台小窗不继承这里的明暗选择。

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'MingYp 工具箱',
    // 工具箱界面本身为中文，默认编辑菜单与日期弹窗也固定中文；不修改 Android 系统语言。
    locale: const Locale('zh', 'CN'),
    supportedLocales: const <Locale>[Locale('zh', 'CN')],
    localizationsDelegates: GlobalMaterialLocalizations.delegates,
    navigatorKey: _navigator,
    navigatorObservers: <NavigatorObserver>[_routes],
    theme: _lightTheme,
    darkTheme: _darkTheme,
    themeMode: switch (_appearance) {
      ToolboxAppearance.system => ThemeMode.system,
      ToolboxAppearance.light => ThemeMode.light,
      ToolboxAppearance.dark => ThemeMode.dark,
    },
    routes: <String, WidgetBuilder>{'/timer': (_) => const TimerPage()},
    onGenerateRoute: (RouteSettings settings) {
    final String? name = settings.name;
    if (name != null && name.startsWith('/ebook-reader/')) {
      // 阅读器的命名路由带书 ID；普通 Material 路由据此从书架重载最新保存的锚点。
      final int? bookId = int.tryParse(
          name.substring('/ebook-reader/'.length),
        );
        if (bookId == null || bookId <= 0) return null;
        // 普通 Material 路由无锁屏资格，ReaderPage 按 id 重载最新的已保存原文锚点。
        return MaterialPageRoute<void>(
          settings: settings,
          builder: (_) => ReaderPage(bookId: bookId),
        );
      }
      if (settings.name != '/alarm-ring') return null;
      // 锁屏提示直接显示完整响铃内容，避免切页动画把后面的笔记或记账页透出。
      return PageRouteBuilder<void>(
        settings: settings,
        transitionDuration: Duration.zero,
        reverseTransitionDuration: Duration.zero,
        pageBuilder: (_, _, _) => const AlarmRingingPage(),
      );
    },
    home: HomePage(settings: _settings),
  );
}

// 仅记录导航栈和工具身份，不读取功能页面状态或将业务存储耦合到根组件。
class _TimerRouteObserver extends NavigatorObserver {
  // 壳层由回调决定如何持久化，导航观察器本身不持有数据库。
  void Function(String id)? onToolOpened;
  final List<Route<dynamic>> _stack = <Route<dynamic>>[];
  String? get currentName => _stack.isEmpty ? null : _stack.last.settings.name;

  /// 页面压栈时记录到栈尾；若它对应某个工具入口，就通知壳层记一次使用。
  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _stack.add(route);
    final String? tool = toolboxToolForRoute(route.settings.name);
    if (tool != null) onToolOpened?.call(tool);
  }

  /// 页面弹出时从记录栈里移除，保证 currentName 始终是最上层路由。
  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _stack.remove(route);
  }

  /// 页面被直接移除（如回到根）时同样从栈里清掉。
  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _stack.remove(route);
  }

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    final int index = oldRoute == null ? -1 : _stack.indexOf(oldRoute);
    if (index >= 0) {
      if (newRoute == null) {
        _stack.removeAt(index);
      } else {
        _stack[index] = newRoute;
      }
    }
  }
}
// #endregion
