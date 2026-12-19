// ─────────────────────────────────────────────────────────────
// 职责：单一可见阅读器的单调停留测量、当地日边界、适度落盘与失败重试。
// 对外入口：EbookReadingTracker.setVisible/flush/dispose；可见口径由阅读页提供。
// 取舍：主 UI 同时只允许一个阅读器计时，不读取后台朗读引擎；15 秒一段，
//       已测片段同步交模块队列，正常离页仍能重试；系统杀进程可能丢未落盘片段，
//       不凭墙上时间补后台或进程死亡时长。
// ─────────────────────────────────────────────────────────────

import 'dart:async';
import 'dart:math';

import 'ebook_reading_domain.dart';
import 'ebook_reading_repository.dart';

// #region 唯一前台计时与串行落盘
/// 每个阅读页持有一只跟踪器；静态所有者只仲裁叠页，不共享可变读书位置。
class EbookReadingTracker {
  /// 书籍身份和书名来自已成功加载的书，不为加载失败页面虚造记录。
  EbookReadingTracker({
    required this.bookId,
    required this.title,
    required this.onWarning,
  });

  /// 旧自增身份仅用于派生独立历史 key，不参加位置 lease。
  final int bookId;

  /// 书名快照供删书后的迟到有效片段辨认历史。
  final String title;

  /// 保存失败独立提示，不让统计故障阻塞正常阅读或位置写入。
  final void Function(String) onWarning;

  static EbookReadingTracker? _owner;
  static int _sessionCounter = 0;
  final Stopwatch _clock = Stopwatch();
  final String _session =
      '${DateTime.now().microsecondsSinceEpoch}-'
      '${Random.secure().nextInt(1 << 32)}-${++_sessionCounter}';
  Timer? _timer;
  DateTime? _wallStart;
  int _generation = 0;
  int _revision = 0;
  int _interval = 0;
  int _measuredMilliseconds = 0;
  bool _visible = false;
  bool _closed = false;
  bool _warned = false;
  bool _initializationWarned = false;

  /// 路由遮挡、离页、后台和正文不可见立即冻结；用户不操作仍继续计时。
  void setVisible(bool value) {
    if (_closed || value == _visible) return;
    _visible = value;
    final int revision = ++_revision;
    if (!value) {
      _settle();
      _timer?.cancel();
      _timer = null;
      if (identical(_owner, this)) _owner = null;
      unawaited(flush());
      return;
    }
    // 即使同一本书叠了两层路由，也先冻结前一所有者再启动新计时。
    _owner?.setVisible(false);
    _owner = this;
    unawaited(_start(revision));
  }

  /// 真正开始一段阅读计时：先排空旧账，再取当前 generation，然后起钟与 15 秒落盘拍。
  ///
  /// 多个前置条件都要满足才启动：未被关闭、仍可见、代次仍是最新、并且自己仍是当前所有者。
  /// 任一不满足说明用户已经离开或别的入口接管了计时，这次启动作废。
  /// 启动失败时给出**一次**警告并安排 15 秒后重试，但不影响阅读与进度。
  Future<void> _start(int revision) async {
    try {
      await flush();
      final int generation = await EbookReadingRepository.generation();
      if (_closed ||
          !_visible ||
          revision != _revision ||
          !identical(_owner, this)) {
        return;
      }
      _generation = generation;
      _initializationWarned = false;
      _wallStart = DateTime.now().toLocal();
      _measuredMilliseconds = 0;
      _clock
        ..reset()
        ..start();
      _timer = Timer.periodic(const Duration(seconds: 15), (_) {
        _settle();
        unawaited(flush());
      });
    } catch (error) {
      if (!_closed &&
          _visible &&
          revision == _revision &&
  identical(_owner, this)) {
    if (!_initializationWarned) {
      // 初始化失败只警告一次：阅读与进度不受影响，反复弹提示只会打断用户。
      _initializationWarned = true;
          onWarning('正文停留统计暂未开始：$error；稍后重试，阅读与进度不受影响');
        }
        // 打开失败期间不补计；仍可见时适度重试，遮挡/后台会取消本次重试。
        _timer = Timer(const Duration(seconds: 15), () {
          _timer = null;
          if (!_closed &&
              _visible &&
              revision == _revision &&
              identical(_owner, this)) {
            unawaited(_start(revision));
          }
        });
      }
    }
  }

  /// 结算一段计时：把「上次已落盘」到现在的增量切出来，按当地午夜切成若干段提交。
  ///
  /// 两个细节：
  /// - 周期落盘**不重置** Stopwatch，避免每拍截断毫秒或丢处理耗时；
  /// - 跨午夜用 DateTime 的日历构造逐日推进，不能假设每天固定 24 小时（夏令时）。
  /// 提交是同步交给模块队列的，即使页面随即销毁，这段时长也会被保留下来。
  void _settle() {
    final DateTime? start = _wallStart;
    if (start == null || !_clock.isRunning) return;
    final int total = _clock.elapsedMilliseconds;
    final int elapsed = total - _measuredMilliseconds;
    final DateTime sampledWall = DateTime.now().toLocal();
    _measuredMilliseconds = total;
    // 周期落盘不重置 Stopwatch，避免每拍截断毫秒或丢处理耗时；仅离开门禁才停表。
    if (!_visible || _closed || !identical(_owner, this)) _clock.stop();
    _wallStart = null;
    if (elapsed > 0) {
      final List<EbookReadingDayBoundary> boundaries =
          <EbookReadingDayBoundary>[
            EbookReadingDayBoundary(day: _day(start), offsetMs: 0),
          ];
      DateTime midnight = DateTime(start.year, start.month, start.day + 1);
      // 当地午夜由 DateTime 的日历构造处理夏令时，不能固定假设每天 24 小时。
      while (midnight.difference(start).inMilliseconds < elapsed) {
        final int offset = midnight.difference(start).inMilliseconds;
        if (offset > 0) {
          boundaries.add(
            EbookReadingDayBoundary(day: _day(midnight), offsetMs: offset),
          );
        }
        midnight = DateTime(midnight.year, midnight.month, midnight.day + 1);
      }
      // 同步交接至模块队列，哪怕接下来页面立即销毁，失败片段仍能被下一入口重试。
      EbookReadingRepository.retain(
        splitReadingInterval(
          intervalKey: '$_session:${++_interval}',
          bookId: bookId,
          title: title,
          generation: _generation,
          milliseconds: elapsed,
          boundaries: boundaries,
        ),
      );
    }
    if (_visible && !_closed && identical(_owner, this)) {
      // 每次结算后重新采样日期归属，校时最多影响当前短片段日期，不增加时长。
      _wallStart = sampledWall;
    }
  }

  /// 把日期格式化成「yyyy-MM-dd」的本地日键，用于按天归属时长。
  String _day(DateTime value) =>
      '${value.year.toString().padLeft(4, '0')}-'
      '${value.month.toString().padLeft(2, '0')}-'
      '${value.day.toString().padLeft(2, '0')}';

  /// 收尾并串行提交；失败保留原 key 等下次重试，绝不重复累计或冒充落盘成功。
  Future<bool> flush({bool settle = false}) {
    if (settle) _settle();
    return _flushRetained();
  }

  /// 把队列里尚未落盘的片段提交到数据库。
  ///
  /// 失败只在第一次警告：同一段内容反复失败会反复重试，
  /// 每次都弹提示会不断打断阅读。警告里要说清「杀进程可能丢失」，
  /// 因为片段只留在本次进程的模块队列里。
  Future<bool> _flushRetained() async {
    try {
      await EbookReadingRepository.flushPending();
      _warned = false;
      return true;
    } catch (error) {
      if (!_warned) {
        _warned = true;
        onWarning(
          '正文停留统计保存失败：$error；未落盘片段已留在本次进程的模块队列，'
          '后续阅读或统计刷新会重试；杀进程仍可能丢失，阅读进度不受影响',
        );
      }
      return false;
    }
  }

  /// 页面释放只停止测量并触发提交；失败片段仍归模块，关闭后不再启动计时或补时间。
  void dispose() {
    if (_closed) return;
    setVisible(false);
    _closed = true;
    unawaited(flush());
  }
}
// #endregion
