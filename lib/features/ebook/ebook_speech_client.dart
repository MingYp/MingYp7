// ─────────────────────────────────────────────────────────────
// 职责：主 UI 与独立朗读引擎间的只读快照、显式命令和通知阅读器入口。
// 对外入口：EbookSpeechClient.instance；页面不在本引擎推进正文或保存语音进度。
// 取舍：attach/voices 不创建前台服务；权限只在用户调用 ensurePermission 时请求。
//       命令等待真实应答，失焦或返回前台都不自动继续，禁止 UI 插值猜测语音位置。
// ─────────────────────────────────────────────────────────────

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';

import 'ebook_features.dart';

export 'ebook_features.dart' show EbookSpeechState, EbookSpeechVoice;

// #region 主引擎客户端
/// 只订阅后台状态的唯一客户端，生命周期不依附某一本书的页面。
class EbookSpeechClient extends ChangeNotifier with WidgetsBindingObserver {
  EbookSpeechClient._();

  /// 各阅读器共用一个客户端，不创建第二份朗读业务。
  static final EbookSpeechClient instance = EbookSpeechClient._();
  static const MethodChannel _channel = MethodChannel(
    'com.love.mingyp/ebook_speech_ui',
  );
  static const Duration _timeout = Duration(seconds: 45);

  EbookSpeechState _state = const EbookSpeechState();
  Future<void>? _attaching;
  bool _observing = false;
  int? _pendingOpenBook;
  // command reply 与 publish 可以交错，按后台显式序号拒绝倒灌旧快照。
  String? _snapshotEngine;
  int _snapshotVersion = -1;
  // 仅跟踪本 UI 最新提交的 start Future，不把它冒充后台 hasSession/playing 状态。
  int? _pendingStartBookId;
  int _pendingStartRevision = 0;

  /// 最新仍在等待应答的开始书籍，手动阅读只取消自己的加载，不误暂停另一本书。
  int? get pendingStartBookId => _pendingStartBookId;

  /// 后台原样快照；只在此书 playing 时跟随，不能抢占别的阅读器位置。
  EbookSpeechState get state => _state;

  /// 根导航接收通知点击，原生从不绕过 Keyguard 或直接展示正文。
  void Function(int)? onOpenBook;

  /// 仅连接当前主引擎、读取缓存，不启动服务或恢复旧朗读。
  Future<void> attach() =>
      _attaching ??= _attach().catchError((Object error, StackTrace stack) {
        _attaching = null;
        Error.throwWithStackTrace(error, stack);
      });

  /// 建立与朗读服务的通道并挂上状态回调。
  ///
  /// 只建立通道，不主动启动服务：是否朗读由用户在界面上决定，
  /// 订阅一个已经存在的服务不会替用户偷偷把朗读开起来。
  Future<void> _attach() async {
    _channel.setMethodCallHandler((MethodCall call) async {
      switch (call.method) {
        case 'stateChanged':
          final Object? value = call.arguments;
          if (value is Map) _accept(value.cast<Object?, Object?>());
        case 'backendEnded':
          // 宿主不再存在即不能保持 playing；保留最后已知偏移/警告，不承诺最终保存成功。
          _accept(<Object?, Object?>{
            ..._state.toMessage(),
            'bookId': null,
            'playing': false,
            'paused': false,
            'ready': false,
            'warning': call.arguments as String? ?? '后台朗读服务已经结束',
          });
        case 'openBook':
          final Object? value = call.arguments;
          if (value is num && value.toInt() > 0) {
            _pendingOpenBook = value.toInt();
            deliverPendingNavigation();
          }
      }
    });
    if (!_observing) {
      WidgetsBinding.instance.addObserver(this);
      _observing = true;
    }
    final Map<Object?, Object?>? result = await _channel
        .invokeMapMethod<Object?, Object?>('attach')
        .timeout(_timeout);
    final Object? snapshot = result?['state'];
    if (snapshot is Map) {
      _accept(snapshot.cast<Object?, Object?>());
    } else {
      // 通道没有任何后台镜像表示服务未启动/进程已死亡；只连接，绝不以旧 UI 状态续播。
      _accept(<Object?, Object?>{
        ..._state.toMessage(),
        'bookId': null,
        'playing': false,
        'paused': false,
        'ready': false,
      });
    }
    final Object? bookId = result?['openBook'];
    if (bookId is num && bookId.toInt() > 0) {
      _pendingOpenBook = bookId.toInt();
    }
    deliverPendingNavigation();
  }

  /// 等根 Navigator 首帧后消费一次，冷启动通知不丢事件也不重复叠页。
  void deliverPendingNavigation() {
    if (_pendingOpenBook == null || onOpenBook == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final int? bookId = _pendingOpenBook;
      final void Function(int)? callback = onOpenBook;
      if (bookId == null || callback == null) return;
      _pendingOpenBook = null;
      callback(bookId);
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  /// 接收一条朗读状态快照。
  ///
  /// 带引擎标识与快照版本号时，只接受「同一引擎且版本更新」的快照，
  /// 用来丢弃乱序到达的旧状态，避免界面来回跳。
  void _accept(Map<Object?, Object?> value) {
    final Object? engine = value['speechEngine'];
    final Object? version = value['speechSnapshotVersion'];
    if (engine is String && version is num) {
      final int serial = version.toInt();
      if (engine == _snapshotEngine && serial < _snapshotVersion) return;
      _snapshotEngine = engine;
      _snapshotVersion = serial;
    }
    _state = EbookSpeechState.fromMap(value);
    notifyListeners();
  }

  // 保留最近后台位置，只附本次通信失败；不将失败操作误报成已经播放或保存。
  void _acceptFailure(Object error) {
    _accept(<Object?, Object?>{
      ..._state.toMessage(),
      'error': error is PlatformException
          ? error.message ?? '系统朗读通道失败'
          : '朗读操作失败：$error',
    });
  }

  /// 查询严格已安装离线的系统声音；允许短暂 TTS 初始化但不启动媒体服务。
  Future<List<EbookSpeechVoice>> voices() async {
    await attach();
    try {
      final List<Object?>? values = await _channel
          .invokeListMethod<Object?>('voices')
          .timeout(_timeout);
      return List<EbookSpeechVoice>.unmodifiable(
        (values ?? <Object?>[]).map((Object? row) {
          if (row is! Map) throw StateError('系统声音返回格式不正确');
          return EbookSpeechVoice.fromMap(row.cast<Object?, Object?>());
        }),
      );
    } catch (error) {
      _acceptFailure(error);
      rethrow;
    }
  }

  /// 用户显式申请通知权限；不会因为 start 或 attach 擅自弹出权限对话框。
  Future<bool> ensurePermission() async {
    await attach();
    if (await _channel.invokeMethod<bool>('canNotify') ?? false) return true;
    // 先由 native 校验真实 resumed Activity，后台 isolate/失去窗口都不能请求权限。
    await _channel.invokeMethod<void>('requireResumed');
    final AndroidFlutterLocalNotificationsPlugin? android =
        FlutterLocalNotificationsPlugin()
            .resolvePlatformSpecificImplementation<
              AndroidFlutterLocalNotificationsPlugin
            >();
    await android?.requestNotificationsPermission();
    // 系统总开关或专属通道仍可能关闭；请求被允许不等于真实授权成功。
    return await _channel.invokeMethod<bool>('canNotify') ?? false;
  }

  /// 从用户提供的 canonical 位置开始；切书确认由 UI 完成，后台先保存释放旧书。
  /// 在第一个 await 前同步标记 pending，reader 在 hasSession 尚未出现时也能取消自己的加载。
  Future<void> start({
    required int bookId,
    required int chapterIndex,
    required int offset,
    double rate = 1.0,
    String? voiceId,
  }) async {
    final int revision = ++_pendingStartRevision;
    _pendingStartBookId = bookId;
    notifyListeners();
    try {
      await _command(<String, Object?>{
        'op': 'start',
        'bookId': bookId,
        'chapterIndex': chapterIndex,
        'offset': offset,
        'rate': rate,
        'voiceId': voiceId,
      });
    } finally {
      // 更早 start 的迟到完成不能清掉更新的书籍标记，成功/失败/取消都只结束自己。
      if (revision == _pendingStartRevision) {
        _pendingStartBookId = null;
        notifyListeners();
      }
    }
  }

  /// 立刻停止当前 utterance；通知与当前位置保留，释放音频焦点和唤醒锁。
  Future<void> pause() => _command(<String, Object?>{'op': 'pause'});

  /// 仅用户手动继续；如 UI 已获得新 lease，从数据库的新锚点继续而非覆盖它。
  Future<void> resume() => _command(<String, Object?>{'op': 'resume'});

  /// 保存最终位置、释放本代 lease，答复后关闭后台引擎和媒体服务。
  Future<void> stop() => _command(<String, Object?>{'op': 'stop'});

  /// 显式回听上一原文非空段落，后台核对当前书籍和位置所有权后再发声。
  Future<void> previousParagraph({required int bookId, required int epoch}) =>
      _command(<String, Object?>{
        'op': 'previousParagraph',
        'bookId': bookId,
        'epoch': epoch,
      });

  /// 修改当前会话停止条件，不打断现有发声；书籍/代号防止迟到请求改到另一本书。
  Future<void> setSleep({
    required String mode,
    required int bookId,
    required int epoch,
    int? minutes,
    bool? enabled,
  }) => _command(<String, Object?>{
    'op': 'sleep',
    'mode': mode,
    'minutes': minutes,
    'enabled': enabled,
    'bookId': bookId,
    'epoch': epoch,
  });

  /// 只定位并暂停，绝不自动发声；不同书不能借 seek 未经确认替换当前会话。
  Future<void> seek({
    required int bookId,
    required int chapterIndex,
    required int offset,
  }) => _command(<String, Object?>{
    'op': 'seek',
    'bookId': bookId,
    'chapterIndex': chapterIndex,
    'offset': offset,
  });

  /// 发一条命令给朗读服务，并接住它返回的状态快照。
  ///
  /// 每次发命令前都先确认通道已建立；原生侧的错误通过异常带回来，
  /// 由调用方决定怎么显示，不在这里吞掉。
  Future<void> _command(Map<String, Object?> arguments) async {
    await attach();
    String? responseError;
    // 发命令并等待原生应答；超时/异常在这里收口成状态快照，不让界面卡住。
    try {
      final Map<Object?, Object?>? snapshot = await _channel
          .invokeMapMethod<Object?, Object?>('command', arguments)
          .timeout(_timeout);
      if (snapshot == null) throw StateError('后台朗读未返回状态，请重试');
      _accept(snapshot);
      responseError = snapshot['error'] as String?;
    } catch (error) {
      _acceptFailure(error);
      rethrow;
    }
    // 后台业务错误保持原快照文本，不再以通信异常包裹成另一种失败状态。
    if (responseError != null && responseError.isNotEmpty) {
      throw StateError(responseError);
    }
  }

  @override
  /// 回到前台时重新连接并取一次状态镜像。
  ///
  /// 只 attach 一次：如果后台朗读已经在跑就继续，不会重复启动；
  /// 失败也只是记下来，不打断用户当前正在做的事。
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      // attach 只获取原生镜像，进程死亡不会因旧 UI 状态偷偷创建服务或恢复播放。
      unawaited(_attach().catchError((Object error) => _acceptFailure(error)));
    }
  }
}
// #endregion
