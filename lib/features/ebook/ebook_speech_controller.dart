// ─────────────────────────────────────────────────────────────
// 职责：独立后台朗读业务、定时/章末停声、原文回听、token 与 CAS 进度。
// 对外入口：EbookSpeechController.initialize/command/handleTtsEvent/shutdown。
// 取舍：原生只发声/转发；不把章数、拆段或位置交给 Kotlin，不承诺进程死亡续播。
//       失焦立即打断，gain 永不自动恢复；保存失败是 warning，不宣称位置已经保存。
// ─────────────────────────────────────────────────────────────

import 'dart:async';

import 'package:flutter/foundation.dart' show debugPrint;

import 'ebook_database.dart';
import 'ebook_domain.dart';
import 'ebook_features.dart';
import 'ebook_repository.dart';
import 'ebook_speech_domain.dart';
import 'ebook_speech_platform.dart';

// #region 单一后台业务与串行边界
/// 不挂载工具箱 UI 的业务控制器，所有书籍/状态/位置决策只在本 Dart isolate。
class EbookSpeechController {
  /// 平台包装只依赖系统能力，纯分段规则可以独立被用户测试。
  EbookSpeechController({EbookSpeechPlatform? platform})
    : _platform = platform ?? EbookSpeechPlatform();

  final EbookSpeechPlatform _platform;
  final String _tokenPrefix = DateTime.now().microsecondsSinceEpoch.toString();
  final Stopwatch _publishClock = Stopwatch()..start();
  Future<void> _tail = Future<void>.value();
  Future<void> _publishTail = Future<void>.value();
  EbookSpeechState _state = const EbookSpeechState();
  List<EbookChapter> _chapters = <EbookChapter>[];
  EbookSpeechChunk? _chunk;
  String? _activeToken;
  // done 到下一段的保存间隙也会失焦；保留最后 token 仅用于这一间隙的 focusLost。
  String? _lastToken;
  int _tokenCounter = 0;
  int _revision = 0;
  // 中继快照序号只防消息乱序，不是数据库 lease；位置代号仍完全使用 Repo 返回值。
  int _snapshotVersion = 0;
  int _maxInputLength = 2000;
  bool _ownsLease = false;
  bool _closed = false;
  bool _saveQueued = false;
  Timer? _saveTimer;
  Timer? _publishTimer;
  // 截止时间使用绝对时刻，Android 休眠期间也计入暂停后的自然经过时间。
  // 只属于本次进程会话，不持久化，也不为定时另外持有唤醒锁。
  int? _sleepDeadlineMillis;
  Timer? _sleepTimer;

  /// 后台唯一快照；主 UI 不应构建另一个 controller。
  EbookSpeechState get state => _state;

  /// 服务先显示 FGS，再等待系统 TTS；失败由入口答复原始用户并清理服务。
  Future<void> initialize() async {
    _maxInputLength = await _platform.initialize();
    if (_closed) throw StateError('朗读服务已经结束');
    _set(<String, Object?>{'ready': true});
    await _publish();
  }

  Future<T> _enqueue<T>(Future<T> Function() action) {
    final Future<T> result = _tail.then((_) => action());
    _tail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  /// 在现有状态上叠加若干字段，生成新状态并递增快照版本。
  ///
  /// 先 toMessage 再合并、再 fromMap 回来，是为了让状态对象始终是不可变的：
  /// 外部读到的旧状态不会被后续修改影响。版本号自增，
  /// 主界面据此丢弃乱序到达的旧消息。
  void _set(Map<String, Object?> changes) {
    _state = EbookSpeechState.fromMap(<Object?, Object?>{
      ..._state.toMessage(),
      ...changes,
    });
    _snapshotVersion++;
  }

  // 内部转发元信息不改变 ebook_features 值协议，主 UI 只按序号拒绝旧消息。
  Map<String, Object?> _snapshotMessage() => <String, Object?>{
    ..._state.toMessage(),
    'speechEngine': _tokenPrefix,
    'speechSnapshotVersion': _snapshotVersion,
  };

  // 不等待解析/保存队列才停声：先作废 token，再请求系统停止，拒绝同段迟到 done。
  Future<void> _interrupt() {
    _activeToken = null;
    _lastToken = null;
    _chunk = null;
    _saveTimer?.cancel();
    _saveTimer = null;
    _set(<String, Object?>{'playing': false, 'paused': _state.hasSession});
    unawaited(_publish());
    return _platform.stopTts().catchError((Object error) {
      _set(<String, Object?>{'warning': '系统停止语音时发生异常：$error'});
    });
  }

  // 撤销本次会话的全部自动停声条件，不持久化或迁移到另一本书。
  void _clearSleep() {
    _sleepTimer?.cancel();
    _sleepTimer = null;
    _sleepDeadlineMillis = null;
    _set(<String, Object?>{
      'sleepRemainingSeconds': null,
      'stopAfterChapter': null,
    });
  }

  // 只在绝对截止已到且确有定时时返回真；暂停与休眠经过时间也计入截止。
  bool _sleepDue() {
    final int? deadline = _sleepDeadlineMillis;
    // 无定时或尚未到点时保持现有语音，不因检查本身提前停声。
    if (deadline == null || DateTime.now().millisecondsSinceEpoch < deadline) {
      return false;
    }
    return true;
  }

  // 定时到点或章末时同步开始暂停：先作废条件与说话 token，再停声并保存。
  // 返回的代次供排队保存复核；调用方位于音频业务队列时不能再次排队等待自身。
  (int, Future<void>) _beginSleepPause(String reason) {
    final int revision = ++_revision;
    _clearSleep();
    _set(<String, Object?>{'warning': reason, 'error': null});
    final Future<void> stopped = _interrupt();
    return (revision, stopped);
  }

  // 等待平台确已停声后保存仍未过期的暂停位置，不能用慢磁盘拖延系统停声。
  Future<void> _finishSleepPause(int revision, Future<void> stopped) async {
    await stopped;
    // 用户新命令已接管时由它负责保存，旧的到点处理不能回写覆盖新状态。
    if (revision != _revision || _closed) return;
    await _persist();
    await _publish();
  }

  // 系统计时回调不在业务队列内，可以立即停声后再排队保存并限频发布。
  bool _expireSleepFromTimer() {
    // 截止未到只让周期拍继续，不代用户取消当前发声。
    if (!_sleepDue()) return false;
    final (int revision, Future<void> stopped) = _beginSleepPause(
      '听书定时已到，已停止发声并保留位置；请手动继续',
    );
    unawaited(
      _enqueue(() async {
        await _finishSleepPause(revision, stopped);
      }),
    );
    return true;
  }

  // 已在队列中的播放流程直接等待保存，避免 _enqueue 等待当前动作形成自锁。
  Future<bool> _expireSleepQueued() async {
    // 未到截止时恢复/跨段照常执行，不改变当前播放代次。
    if (!_sleepDue()) return false;
    final (int revision, Future<void> stopped) = _beginSleepPause(
      '听书定时已到，已停止发声并保留位置；请手动继续',
    );
    // 当前命令结束后队列自然释放，期间的保存不能被下一次发声抢先。
    await _finishSleepPause(revision, stopped);
    return true;
  }

  // 所有恢复/跨段前也复核截止时间，系统延迟 Timer 回调不能让到点后重新发声。
  Future<bool> _expireSleepIfDueQueued() async {
    // 队列内已完成到点时返回真，让调用方停止本轮继续而不是调用自己。
    final bool expired = await _expireSleepQueued();
    if (expired) {
      return true;
    }
    // 尚未到期则调用方可以安全继续，不额外发布快照。
    return false;
  }

  // 后台唯一倒计时拍；UI 只展示快照，离开阅读器不影响定时。
  void _tickSleep() {
    // 会话关闭后不保留孤立定时器，也不复活服务。
    if (_closed || !_state.hasSession) {
      _clearSleep();
      return;
    }
    // 到点立即中断，包含暂停期间经过的自然时间。
    if (_expireSleepFromTimer()) return;
    final int? deadline = _sleepDeadlineMillis;
    // 章末停止没有秒数，不把未知剩余时长伪装成倒计时。
    if (deadline == null) return;
    final int seconds =
        ((deadline - DateTime.now().millisecondsSinceEpoch) / 1000)
            .ceil()
            .clamp(0, 3600);
    // 只在整数秒改变时发布，避免进度回调同时造成额外通知流量。
    if (seconds != _state.sleepRemainingSeconds) {
      _set(<String, Object?>{'sleepRemainingSeconds': seconds});
      unawaited(_publish());
    }
  }

  // 停止条件是控制元数据，不打断当前发声；与播放推进共用队列但不换播放代次。
  Future<Map<String, Object?>> _sleepCommand(Map<Object?, Object?> arguments) =>
      _enqueue(() async {
        // UI 携带书籍和租约代号，确认期间换书/接管后不能误设另一会话。
        if (_closed ||
            !_state.hasSession ||
            arguments['bookId'] != _state.bookId ||
            arguments['epoch'] != _state.epoch) {
          throw StateError('听书会话已变化，请重新打开控制面板');
        }
        // 周期计时回调可能被系统延迟；取消或重设前也必须先落实已到期的暂停。
        if (_sleepDue()) {
          await _expireSleepIfDueQueued();
          return _snapshotMessage();
        }
        final String mode = arguments['mode'] as String? ?? '';
        // 明确取消全部条件，不要求暂停或重新开始朗读。
        if (mode == 'cancel') {
          _clearSleep();
          _set(<String, Object?>{'error': null});
        } else if (mode == 'minutes') {
          // 新选择覆盖原分钟档，从设定成功这一时刻重新开始倒计时。
          final int minutes = _requiredInt(arguments, 'minutes');
          // 只接受面板提供的三个时长，未知请求不能悄悄变成另一档。
          if (minutes != 15 && minutes != 30 && minutes != 60) {
            throw ArgumentError('听书定时只支持 15、30 或 60 分钟');
          }
          _sleepTimer?.cancel();
          _sleepDeadlineMillis =
              DateTime.now().millisecondsSinceEpoch +
              Duration(minutes: minutes).inMilliseconds;
          _set(<String, Object?>{
            'sleepRemainingSeconds': minutes * 60,
            'error': null,
          });
          _sleepTimer = Timer.periodic(
            const Duration(seconds: 1),
            (_) => _tickSleep(),
          );
        } else if (mode == 'chapter') {
          // 固定开启时的章；关闭只撤销章末条件，已设分钟定时仍保留。
          _set(<String, Object?>{
            'stopAfterChapter': arguments['enabled'] == true
                ? _state.chapterIndex
                : null,
            'error': null,
          });
        } else {
          // 未知条件明确失败，不取消用户已经设好的计时。
          throw ArgumentError('未知听书停止条件');
        }
        await _publish();
        return _snapshotMessage();
      });

  /// 原样接受 UI/通知命令，native 不改变任何章/偏移或恢复策略。
  Future<Map<String, Object?>> command(Map<Object?, Object?> arguments) {
    final String operation = arguments['op'] as String? ?? '';
    // 引擎结束后仅停止允许幂等返回，任何新播放都必须在前台重新启动。
    if (_closed) {
      // 迟到停止不再触碰已关闭连接，避免正常清理被报成错误。
      if (operation == 'stop') return Future.value(_snapshotMessage());
      return Future.error(StateError('朗读服务已经结束，请在前台重新开始'));
    }
    // 配置停止条件不应暂停现有声音，也不使加载/正在完成的段落换代。
    if (operation == 'sleep') return _sleepCommand(arguments);
    // 回听命令只能操作它发起时的会话，迟到请求不能中断后来开始的另一书籍。
    if (operation == 'previousParagraph' &&
        (arguments['bookId'] != _state.bookId ||
            arguments['epoch'] != _state.epoch)) {
      return Future.error(StateError('听书会话已变化，请重新打开控制面板'));
    }
    // 到点与继续同时到达时本次只落实停止，不在同一请求中马上恢复发声。
    if (operation == 'resume' && _expireSleepFromTimer()) {
      return Future.value(_snapshotMessage());
    }
    // 重复继续不打断当前 utterance，保持已经正常播放的连续性。
    if (operation == 'resume' && _state.playing) {
      return Future.value(_snapshotMessage());
    }
    final int revision = ++_revision;
    final Future<void> stopped = _interrupt();
    return _enqueue(() async {
      await stopped;
      // 连点/新 seek 可以取消仍在加载的旧操作；不能让旧 Future 在最后重新发声。
      if (revision != _revision && operation != 'stop') {
        return _snapshotMessage();
      }
      // 各播放操作失败统一暂停，不能在异常处理中隐式恢复发声。
      try {
        // 统一命令入口：先检查服务是否已结束，再按命令分派，错误在此收口转成状态。
        if (_closed && operation != 'stop') {
          // 服务关闭后只允许 stop 幂等返回快照；其它命令必须回前台重新开启朗读。
          throw StateError('朗读服务已经结束，请在前台重新开始');
        }
        switch (operation) {
          // 开始会话负责结束旧书并取得新位置所有权。
          case 'start':
            await _start(arguments, revision);
          // 暂停保留自动停止条件，倒计时继续经过。
          case 'pause':
            _set(<String, Object?>{'error': null});
            await _persist();
          // 只有用户明确继续才恢复，失焦恢复不会走这里。
          case 'resume':
            await _resume(revision);
          // 回听是显式播放请求，与暂停不同；复用恢复的租约复核，避免覆盖阅读器新位置。
          case 'previousParagraph':
            await _resume(revision, previousParagraph: true);
          // 手动定位仍保持暂停，不把 seek 变成播放请求。
          case 'seek':
            await _seek(arguments, revision);
          // 停止结束会话，同时取消定时与章末停止。
          case 'stop':
            // 旧播放错误不能把已执行的停止再次报成失败；本次保存/释放失败仍用 warning 保留。
            _set(<String, Object?>{'error': null});
            await _endSession(closeConnection: true);
          default:
            // 未知操作没有容错默认动作，避免把拼写错误当成播放。
            throw ArgumentError('未知朗读命令：$operation');
        }
      } catch (error) {
        // 异常也保持暂停，保守停在最后 range 起点，不能在 catch 中偷偷续播。
        await _interrupt();
        // 只为当前命令发布错误；旧请求不得覆盖新用户操作。
        if (revision == _revision || operation == 'stop') {
          _set(<String, Object?>{'error': '朗读操作失败：$error'});
          await _persist();
          // 无会话时不保留空后台连接，有会话则允许用户手动重试。
          if (!_state.hasSession) await _closeConnection();
        }
      }
      await _publish();
      return _snapshotMessage();
    });
  }
  // #endregion

  // #region 加载、位置所有权与用户手动控制
  Future<void> _start(Map<Object?, Object?> arguments, int revision) async {
    final int bookId = _requiredInt(arguments, 'bookId');
    final int chapter = _requiredInt(arguments, 'chapterIndex');
    final int offset = _requiredInt(arguments, 'offset');
    final double rate = (arguments['rate'] as num?)?.toDouble() ?? 1.0;
    final String? requestedVoice = arguments['voiceId'] as String?;
    // 入参校验前置：位置不能为负、语速限定 0.5~2.0，
    // 越界直接抛错而不夹紧——用户设了个 5 倍速，不该悄悄变成 2 倍速。
    if (bookId <= 0 ||
        chapter < 0 ||
        offset < 0 ||
        !rate.isFinite ||
        rate < 0.5 ||
        rate > 2.0) {
      throw ArgumentError('朗读书籍、位置或语速无效（语速允许0.5至2.0）');
    }
    // 明确切书由 UI 确认；后台必须先保存/释放旧书，绝不同时持有两本书的 lease。
    String? previousSaveWarning;
    // 已有会话时先结束旧会话：先保存进度、释放旧书的位置租约，再开新书。
    // 如果旧会话收尾时出过保存/所有权警告，要保留下来一并告诉用户。
    if (_state.hasSession) {
      await _endSession(closeConnection: false);
      final String? warning = _state.warning;
      if (warning != null &&
          (warning.contains('保存失败') || warning.contains('所有权失败'))) {
        previousSaveWarning = '上一朗读会话：$warning';
      }
    }
    // 期间若有新命令取代了本次启动，直接放弃（下面每一段 await 后都这样复核）。
    if (revision != _revision) return;
    final BookMeta? meta = await EbookRepository.getById(bookId)
        .timeout(const Duration(seconds: 20));
    if (meta == null) throw StateError('书籍不存在，可能已经被删除');
    final content = await EbookRepository.loadContent(
      meta,
      includeRich: false,
    ).timeout(const Duration(seconds: 20));
    if (content.chapters.isEmpty) throw StateError('这本书没有可朗读正文');
    // 这里也复核一次：读库、解析都可能耗时，期间用户可能已经换了书。
    if (revision != _revision) return;
    final String voiceId = await _platform.configure(
      rate: rate,
      voiceId: requestedVoice,
    );
    if (revision != _revision) return;
    // 取得「位置所有权」：持有租约期间别的入口（阅读器）不能改位置，
    // 避免朗读和手动翻页互相覆盖。
    final int epoch = await EbookRepository.acquirePositionLease(
      bookId,
      owner: 'speech',
    );
    // 取到租约后才发现已被取代：立刻释放刚拿到的租约，不留孤儿持有者。
    if (revision != _revision) {
      await EbookRepository.releasePositionLease(bookId, positionEpoch: epoch);
      return;
    }
    _chapters = content.chapters;
    _ownsLease = true;
    // 位置归一化：章节越界或偏移超长都夹回合法范围再开读。
    final EbookLocation location = normalizeSpeechLocation(
      _chapters,
      EbookLocation(chapterIndex: chapter, offset: offset),
    );
    // 一次写入整份会话状态：书籍、位置、租约代号、语速与音色。
    // playing 先设 false、paused 为 true，真正开口由下面的 _speakNext 负责。
    _set(<String, Object?>{
      'bookId': bookId,
      'bookTitle': meta.title,
      'chapterIndex': location.chapterIndex,
      'offset': location.offset,
      'epoch': epoch,
      'rate': rate,
      'voiceId': voiceId,
      'playing': false,
      'paused': true,
      'ready': true,
      'warning': previousSaveWarning,
      'error': null,
    });
    // 初始位置也通过 CAS：reader 可能在加载期间获得新 lease，旧 writer 绝不能覆盖。
    await _persist();
    if (revision != _revision || !_ownsLease) return;
    await _speakNext(revision);
  }

  /// 从暂停处继续朗读。
  ///
  /// `revision` 是本次命令的代次；中途若被新的命令取代就放弃，
  /// 避免旧命令在最后把语音又重新播起来。
  Future<void> _resume(int revision, {bool previousParagraph = false}) async {
    // Timer 因系统调度延迟时，用户继续也必须先落实已到期的停止条件。
    if (await _expireSleepIfDueQueued()) return;
    final int? bookId = _state.bookId;
    // 空会话无法恢复，不以默认书籍或旧缓存偷偷创建新会话。
    if (bookId == null || _chapters.isEmpty) throw StateError('没有可继续的朗读会话');
    final BookMeta? meta = await EbookRepository.getById(bookId);
    // 书已删除时立即报错，避免继续持有已失效的正文缓存发声。
    if (meta == null) throw StateError('这本书已经被删除，不能继续朗读');
    // 查询期间新操作已到达时，不回填旧元数据或恢复声音。
    if (revision != _revision) return;
    // 当前书仍存在才清除旧播放错误，随后所有权失败仍保留明确警告。
    _set(<String, Object?>{
      'warning': null,
      'error': null,
      'bookTitle': meta.title,
    });
    // 阅读器接管过位置时先取最新锚点与新租约，再决定从哪里回听/继续。
    if (meta.positionEpoch != _state.epoch ||
        meta.positionOwner != 'speech' ||
        !_ownsLease) {
      // 手动阅读接管后仅从最新原文锚点继续，不用旧语音快照重新盖回数据库。
      final EbookLocation location = normalizeSpeechLocation(
        _chapters,
        EbookLocation(
          chapterIndex: meta.anchorChapter ?? _state.chapterIndex,
          offset: meta.anchorOffset ?? _state.offset,
        ),
      );
      final int epoch = await EbookRepository.acquirePositionLease(
        bookId,
        owner: 'speech',
      );
      if (revision != _revision) {
        // 取租约期间被新命令取代：立刻归还刚拿到的 epoch，避免留下孤儿持有者。
        await EbookRepository.releasePositionLease(
          bookId,
          positionEpoch: epoch,
        );
        return;
      }
      _ownsLease = true;
      _set(<String, Object?>{
        'epoch': epoch,
        'chapterIndex': location.chapterIndex,
        'offset': location.offset,
      });
      // 接管后的锚点可能跨章，旧章末条件不再约束新的手动阅读位置。
      if (_state.stopAfterChapter != null &&
          _state.stopAfterChapter != location.chapterIndex) {
        _set(<String, Object?>{'stopAfterChapter': null});
      }
      await _persist();
    }
    // 取得租约后仍可能被后来的暂停/阅读器取代，发声前必须再确认。
    if (revision != _revision || !_ownsLease) return;
    // 显式上一段按 canonical 原文寻找，不以约两千字的系统片段充当段落。
    if (previousParagraph) {
      final EbookLocation previous = previousSpeechParagraph(
        _chapters,
        EbookLocation(chapterIndex: _state.chapterIndex, offset: _state.offset),
      );
      _set(<String, Object?>{
        'chapterIndex': previous.chapterIndex,
        'offset': previous.offset,
      });
      // 跨章回听时原“本章”条件作废，防止立即停住或意外听到原目标章末。
      if (_state.stopAfterChapter != null &&
          _state.stopAfterChapter != previous.chapterIndex) {
        _set(<String, Object?>{'stopAfterChapter': null});
      }
      await _persist();
      // 位置保存期间可能被暂停/停止/阅读器接管，不能强行发声。
      if (revision != _revision || !_ownsLease) return;
    }
    final String voiceId = await _platform.configure(
      rate: _state.rate,
      voiceId: _state.voiceId,
    );
    // 配置系统声音也跨异步边界，新指令已到达时不再发声。
    if (revision != _revision) return;
    _set(<String, Object?>{'voiceId': voiceId});
    await _speakNext(revision);
  }

  /// 跳到指定位置开始朗读。
  ///
  /// 三道校验：只能对当前这本书做定位、章节与偏移不能为负、
  /// 以及目标位置要按该章内容归一化（越界会夹回合法范围）。
  /// 代次不符说明期间已有新命令，这次定位直接放弃。
  Future<void> _seek(Map<Object?, Object?> arguments, int revision) async {
    final int bookId = _requiredInt(arguments, 'bookId');
    final int chapter = _requiredInt(arguments, 'chapterIndex');
    final int offset = _requiredInt(arguments, 'offset');
    // 定位不能借已有服务未经确认换书，保持 UI 确认边界。
    if (!_state.isForBook(bookId)) throw StateError('定位只能作用于当前朗读书籍');
    // 负位置没有意义，明确报错而不是夹成 0 悄悄改掉用户请求。
    if (chapter < 0 || offset < 0) throw ArgumentError('原文位置不能为负数');
    // 归一化到该章合法范围内的字符位置。
    final EbookLocation location = normalizeSpeechLocation(
      _chapters,
      EbookLocation(chapterIndex: chapter, offset: offset),
    );
    // 期间有新命令就放弃本次定位。
    if (revision != _revision) return;
    // 手动跨章后旧章末条件不再适用，分钟定时仍按原截止时间继续。
    if (_state.stopAfterChapter != null &&
        _state.stopAfterChapter != location.chapterIndex) {
      _set(<String, Object?>{'stopAfterChapter': null});
    }
    // 完整发布新的暂停位置，旧错误不能继续遮盖本次定位结果。
    _set(<String, Object?>{
      'chapterIndex': location.chapterIndex,
      'offset': location.offset,
      'playing': false,
      'paused': true,
      'error': null,
    });
    // 若 reader 已接管，CAS 明确拒绝；seek 不偷抢 reader 的 epoch，也不自动发声。
    await _persist();
  }

  // 先保存/释放当前租约，再丢弃正文；切书可复用连接，结束服务则关闭本引擎连接。
  Future<void> _endSession({required bool closeConnection}) async {
    // 显式结束、切书或自然读完都清除自动停止条件，不把它带入下一个会话。
    _clearSleep();
    _saveTimer?.cancel();
    _saveTimer = null;
    final int? bookId = _state.bookId;
    final int epoch = _state.epoch;
    await _persist();
    // 只释放确实存在的书籍租约，空会话停止保持幂等。
    if (bookId != null) {
      // 释放失败仍结束发声并保留警告，不能让清理异常阻止用户停止。
      try {
        await EbookRepository.releasePositionLease(
          bookId,
          positionEpoch: epoch,
        );
      } catch (error) {
        _set(<String, Object?>{'warning': '释放朗读位置所有权失败：$error'});
      }
    }
    _ownsLease = false;
    _chapters = <EbookChapter>[];
    _activeToken = null;
    _lastToken = null;
    _chunk = null;
    // 保留最终章/偏移以便报告；bookId=null 明确通知主 UI 会话已结束，正文不再持有。
    _set(<String, Object?>{
      'bookId': null,
      'playing': false,
      'paused': false,
      'ready': !closeConnection,
    });
    // 显式结束或自然读完关闭连接，切书的内部收尾留给后续新书复用。
    if (closeConnection) await _closeConnection();
  }
  // #endregion

  // #region 单 utterance、迟到回调与手动恢复
  /// 从当前位置取出下一段可朗读文本并交给系统 TTS。
  ///
  /// 这段代码是朗读推进的核心：
  /// - 已取消/已关闭/无租约时直接返回；
  /// - 没有下一段说明读完了，停声并结束会话；
  /// - 每段发一个唯一 token，后续所有回调都拿 token 对照，拒绝迟到事件；
  /// - 播放开始后起一个 5 秒的保存拍，边读边落进度。
  Future<void> _speakNext(int revision) async {
    // 三个前置条件：仍是当前代次、会话没关、还持有位置租约。
    if (revision != _revision || _closed || !_ownsLease) return;
    // 每个片段前重新核对截止时间，防止排队期间已到点还跨段发声。
    if (await _expireSleepIfDueQueued()) return;
    final EbookSpeechChunk? chunk = nextSpeechChunk(
      _chapters,
      EbookLocation(chapterIndex: _state.chapterIndex, offset: _state.offset),
      maxInputLength: _maxInputLength,
    );
    // 下一可发声片段跨出指定章时停在本章末尾，不让 nextSpeechChunk 越章启动。
    if (_state.stopAfterChapter != null &&
        (chunk == null || chunk.chapterIndex != _state.stopAfterChapter)) {
      final (int revision, Future<void> stopped) = _beginSleepPause(
        '本章已读完，已停止发声并保留位置；请手动继续',
      );
      await _finishSleepPause(revision, stopped);
      return;
    }
    if (chunk == null) {
      // 读到头了：停声并结束会话（这会保存进度并释放租约）。
      await _platform.stopTts();
      await _endSession(closeConnection: true);
      return;
    }
    _chunk = chunk;
    // 唯一 token = 会话标识 + 自增序号；迟到的旧段回调靠它被拒。
    final String token = 'ebook-$_tokenPrefix-${++_tokenCounter}';
    _activeToken = token;
    _lastToken = token;
    _set(<String, Object?>{
      // 位置推进到这一段的起点，同时置为播放中。
      'chapterIndex': chunk.chapterIndex,
      'offset': chunk.startOffset,
      'playing': true,
      'paused': false,
    });
    // 发出 TTS 请求；这里的 await 只是请求被接受，不代表已播完。
    await _platform.speak(
      token: token,
      text: chunk.text,
      rate: _state.rate,
      voiceId: _state.voiceId!,
    );
    // 请求期间被新命令取代或 token 已过期：不要起保存拍，避免旧段继续写进度。
    if (revision != _revision || _activeToken != token) return;
    _saveTimer?.cancel();
    // 5 秒保存拍：只做「进度落盘 + 状态同步」，
    // 已有一次保存排队时跳过（_saveQueued），避免堆积。
    _saveTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      if (!_state.playing || _saveQueued || _closed) return;
      _saveQueued = true;
      unawaited(
        _enqueue(() async {
          try {
            // 排队期间可能已经暂停或关闭：执行前再确认一次才落盘。
            if (_state.playing && !_closed) {
              await _persist();
              await _publish();
            }
          } finally {
            _saveQueued = false;
          }
        }),
      );
    });
  }

  /// 所有回调都以显式 token 对照；range 保存的是正在读的起点，不猜测段尾。
  Future<Map<String, Object?>?> handleTtsEvent(Map<Object?, Object?> event) {
    final String? token = event['token'] as String?;
    final String kind = event['kind'] as String? ?? '';
    // 特例：焦点丢失时 _activeToken 已被清空（见 _interrupt），
    // 但 token 仍是最后一次发出去的那个，这种事件仍然要接受。
    final bool focusInGap =
        kind == 'focusLost' && _activeToken == null && token == _lastToken;
    // 过滤：已关闭、缺 token、token 不匹配、或当前并未在播放，都忽略。
    if (_closed ||
        token == null ||
        (token != _activeToken && !focusInGap) ||
        !_state.playing) {
      return Future.value(null);
    }
    // kind == range：系统汇报朗读进度，只把「正在读的起点」记下来，不猜段尾。
    if (kind == 'range') {
      final EbookSpeechChunk? chunk = _chunk;
      final Object? rawStart = event['start'];
      // 没有当前段或参数类型不对：忽略这条进度。
      if (chunk == null || rawStart is! num) return Future.value(null);
      final int local = safeSpeechOffset(chunk.text, rawStart.toInt());
      final int offset = chunk.startOffset + local;
      // 进度只允许在「当前起点 → 本段末尾」之间前进，不倒退不越界。
      if (offset >= _state.offset && offset <= chunk.endOffset) {
        _set(<String, Object?>{'offset': offset});
        _publishRange();
      }
      return Future.value(null);
    }
    // kind == focusLost / error：朗读被系统打断或播放失败，统一按「暂停」处理。
    if (kind == 'focusLost' || kind == 'error') {
      // 推进代次并中断，让所有在途的旧命令失效。
      ++_revision;
      final Future<void> stopped = _interrupt();
      return _enqueue(() async {
        await stopped;
        _set(<String, Object?>{
          // 两种原因给不同的提示文案：被打断 vs 播放出错（带错误码）。
          'warning': kind == 'focusLost'
              ? '闹钟或其它音频打断了朗读，已暂停，请手动继续'
              : _state.warning,
          'error': kind == 'error'
              ? '系统语音播放失败（错误码：${event['code'] ?? '未知'}），已暂停'
              : null,
        });
        // 把当前暂停位置持久化并同步给界面。
        await _persist();
        await _publish();
        return _snapshotMessage();
      });
    }
    // 未知事件类型：忽略，不当成结束也不算错误。
    if (kind != 'done') return Future.value(null);
    // kind == done：一段念完，排入队列推进到下一段（下面二次核对防旧段推进）。
    final int revision = _revision;
    return _enqueue(() async {
      // done 可能先入队但在 stop/seek 后执行，二次比较防止旧段把新位置推进。
      if (token != _activeToken || revision != _revision || !_state.playing) {
        return null;
      }
      final EbookSpeechChunk? chunk = _chunk;
      if (chunk == null) return null;
      _activeToken = null;
      _chunk = null;
      _set(<String, Object?>{
        'chapterIndex': chunk.chapterIndex,
        'offset': chunk.endOffset,
      });
      await _persist();
      if (revision != _revision || !_ownsLease) {
        // 位置已被阅读器接管或命令换代：只同步已有状态，不再推进朗读。
        await _publish();
        return _snapshotMessage();
      }
      try {
        await _speakNext(revision);
      } catch (error) {
        await _interrupt();
        _set(<String, Object?>{'error': '继续下一段失败：$error'});
        await _persist();
      }
      await _publish();
      // 自然结束的空会话由 native 在本回调答复后销毁，不能断开自己的 reply。
      return _snapshotMessage();
    });
  }
  // #endregion

  // #region CAS 持久化、限频快照与连接清理
  Future<void> _persist() async {
    final int? bookId = _state.bookId;
    if (bookId == null || !_ownsLease) return;
    final int chapter = _state.chapterIndex;
    final int offset = _state.offset;
    final int epoch = _state.epoch;
    try {
      final bool saved = await EbookRepository.saveSpeechPosition(
        bookId,
        chapterIndex: chapter,
        offset: offset,
        positionEpoch: epoch,
      );
      if (!saved) {
        // CAS 失败说明新 writer 已接管，不许 release 或重试去覆盖对方的新位置。
        _ownsLease = false;
        await _interrupt();
        _set(<String, Object?>{'warning': '阅读器已接管位置，朗读已暂停；未覆盖新的阅读位置，请手动继续'});
        // 之前的「保存失败」警告已被新一次成功保存取代，清掉避免误导。
      } else if (_state.warning?.startsWith('当前位置保存失败') == true) {
        _set(<String, Object?>{'warning': null});
      }
    } catch (error) {
      _set(<String, Object?>{'warning': '当前位置保存失败：$error；下次续读可能回到上次成功保存的位置'});
    }
  }

  /// 朗读进度更新时触发一次状态同步，带 200ms 的限频。
  ///
  /// 每秒可能产生多次 range 更新；全部转发会把主界面和原生通道冲垮。
  /// 这里用「离上次发布不足 200ms 就延后到点再发」的方式节流，
  /// 而不是直接丢弃，保证最后的状态一定会发出去。
  void _publishRange() {
    // 距离上次发布已经超过 200ms：立刻发。
    if (_publishClock.elapsedMilliseconds >= 200) {
      unawaited(_publish());
    } else {
      // 不足 200ms：排一个定时器，到点补发（已排就不重复排）。
      _publishTimer ??= Timer(
        Duration(milliseconds: 200 - _publishClock.elapsedMilliseconds),
        () {
          _publishTimer = null;
          unawaited(_publish());
        },
      );
    }
  }

  /// 把当前状态发布给原生与主界面。
  ///
  /// 三个细节：
  /// - 排队时就重置限频时钟：即使原生还没应答，后面的 range 也不会再触发新发布；
  /// - 发送时读取**最新**状态而不是排队时的快照：避免旧的 playing 状态倒灌；
  /// - 队列用 _publishTail 串行，保证发布顺序与状态顺序一致。
  Future<void> _publish() {
    // 在排队时就占用限频窗口，native 尚未应答时也不让 range 继续堆积高频通知。
    _publishClock.reset();
    _publishTimer?.cancel();
    _publishTimer = null;
    final Future<void> result = _publishTail.then((_) async {
      try {
        // 发送时读取最新快照，排队的旧 range 不会在 pause/seek 后倒灌旧 playing。
        await _platform.publish(
          _state,
          engineToken: _tokenPrefix,
          snapshotVersion: _snapshotVersion,
        );
        _publishClock.reset();
      } catch (error) {
        _set(<String, Object?>{'warning': '朗读状态同步失败：$error'});
        debugPrint('后台朗读状态同步失败：$error');
      }
    });
    _publishTail = result;
    return result;
  }

  /// 关闭与主界面的连接：标记已关闭、停所有计时器、并把进度刷出去。
  ///
  /// 关闭后仍允许一条 stop 命令（见 command 的处理），
  /// 让退出过程中的停止请求不会被当成错误。
  Future<void> _closeConnection() async {
    // 释放后台引擎前取消定时拍，任何迟到定时都不能再次发布活跃会话。
    _clearSleep();
    _closed = true;
    _set(<String, Object?>{'ready': false});
    _saveTimer?.cancel();
    _saveTimer = null;
    _publishTimer?.cancel();
    _publishTimer = null;
    try {
      await EbookRepository.flushProgress().timeout(const Duration(seconds: 5));
    } catch (error) {
      _set(<String, Object?>{'warning': '朗读进度队列收尾未确认：$error；最终位置保存未确认'});
    }
    try {
      // 队列超时仍必须尝试关闭；每引擎 singleInstance:false，只关闭 speech isolate 的句柄。
      await EbookDatabase.closeSpeechConnection().timeout(
        const Duration(seconds: 5),
      );
    } catch (error) {
      final String prefix = _state.warning == null ? '' : '${_state.warning}\n';
      _set(<String, Object?>{'warning': '$prefix朗读数据库连接清理失败：$error'});
    }
  }

  /// 系统销毁/启动失败时也尽力保存并关闭独立连接，不复活 FGS 或再次发声。
  Future<Map<String, Object?>> shutdown() {
    ++_revision;
    final Future<void> stopped = _interrupt();
    return _enqueue(() async {
      await stopped;
      if (!_closed) await _endSession(closeConnection: true);
      await _publish();
      return _snapshotMessage();
    });
  }

  /// 从命令参数里取必填整数；缺失或类型不对都抛错。
  ///
  /// 不设默认值：位置类参数给默认值会静默定位到错误的地方，
  /// 宁可让这次命令失败，也不能替用户猜。
  int _requiredInt(Map<Object?, Object?> arguments, String key) {
    final Object? value = arguments[key];
    if (value is! num || !value.isFinite || value != value.toInt()) {
      throw ArgumentError('朗读参数 $key 必须是整数');
    }
    return value.toInt();
  }
}
// #endregion
