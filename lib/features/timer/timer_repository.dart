// ─────────────────────────────────────────────────────────────
// 文件：lib/features/timer/timer_repository.dart
// 职责：计时模块私有倒计时与循环会话记录的读写，含冻结剩余时长的暂停状态。
// 对外入口：TimerRepository；RunningTimer 从纯领域层导出以保持原调用兼容。
// 取舍：通知调度和悬浮属于控制层，本层只持久化 ends_at / remaining_ms。
//       独立计时引擎串行执行操作；目标不存在时明确报错，不伪装操作成功。
// ─────────────────────────────────────────────────────────────

import 'dart:convert';

import 'package:sqflite/sqflite.dart';

import 'timer_database.dart';
import 'timer_domain.dart';
import 'timer_cycle_domain.dart';
import 'timer_history_repository.dart';

export 'timer_domain.dart' show RunningTimer;

// #region 倒计时记录
/// 倒计时存储入口，不管理秒表或系统悬浮权限。
class TimerRepository {
  /// 读取全部活动和暂停记录，按结束时刻维持原有顺序。
  static Future<List<RunningTimer>> listRunning() async {
    final Database db = await TimerDatabase.instance();
    final List<Map<String, Object?>> rows = await db.query(
      'running',
      orderBy: 'ends_at ASC',
    );
    return rows.map(RunningTimer.fromMap).toList();
  }

  /// 新建活动倒计时，由控制层安排独立通知。
  static Future<RunningTimer> addRunning(String title, DateTime endsAt) async {
    final Database db = await TimerDatabase.instance();
    // 活动记录与历史起点同时提交，不让创建失败留下无主计时历史。
    return db.transaction((txn) async {
      final int id = await txn.insert('running', <String, Object?>{
        'title': title,
        'ends_at': endsAt.millisecondsSinceEpoch,
        'remaining_ms': null,
      });
      await TimerHistoryRepository.start(
        txn,
        kind: 'countdown',
        sourceId: id,
        title: title,
        now: DateTime.now(),
      );
      return RunningTimer(id: id, title: title, endsAt: endsAt);
    });
  }

  /// 一次更新活动/暂停字段，暂停记录不会被旧结束时间误判为到期。
  static Future<void> update(RunningTimer timer) async {
    final Database db = await TimerDatabase.instance();
    // 原运行截止与本次状态在同一事务读取，统计区间不会与活动保存脱节。
    await db.transaction((txn) async {
      final old = await txn.query(
        'running',
        where: 'id = ?',
        whereArgs: [timer.id],
      );
      // 已删除活动明确拒绝，不让过期暂停操作重建历史。
      if (old.isEmpty) throw StateError('倒计时已不存在，请刷新');
      final int count = await txn.update(
        'running',
        <String, Object?>{
          'ends_at': timer.endsAt.millisecondsSinceEpoch,
          'remaining_ms': timer.pausedRemaining?.inMilliseconds,
        },
        where: 'id = ?',
        whereArgs: <Object?>[timer.id],
      );
      // 真实更新成功后才累计历史，任一失败整笔事务回滚。
      if (count != 1) throw StateError('倒计时已不存在，请刷新');
      await TimerHistoryRepository.transition(
        txn,
        kind: 'countdown',
        sourceId: timer.id,
        now: DateTime.now(),
        oldDeadline: RunningTimer.fromMap(old.single).endsAt,
        paused: timer.isPaused,
      );
    });
  }

  /// 到期或明确取消后删除记录；删除一项不触碰其他计时。
  static Future<void> removeRunning(int id, {bool completed = false}) async {
    final Database db = await TimerDatabase.instance();
    // 结束记录与活动删除同事务，失败后重试不会重复计时。
    await db.transaction((txn) async {
      final rows = await txn.query('running', where: 'id = ?', whereArgs: [id]);
      // 不存在视作已结束，不重新生成一条空历史。
      if (rows.isEmpty) return;
      final original = RunningTimer.fromMap(rows.single);
      await TimerHistoryRepository.transition(
        txn,
        kind: 'countdown',
        sourceId: id,
        now: DateTime.now(),
        oldDeadline: original.endsAt,
        paused: true,
        outcome: completed ? 'completed' : 'cancelled',
      );
      await txn.delete('running', where: 'id = ?', whereArgs: [id]);
    });
  }

  /// 读取全部循环会话，按当前阶段截止时刻排序，和倒计时列表顺序一致。
  static Future<List<RunningCycle>> listCycles() async {
    final Database db = await TimerDatabase.instance();
    final List<Map<String, Object?>> rows = await db.query(
      'timer_cycles',
      orderBy: 'ends_at ASC',
    );
    // 坏记录不让整个列表崩掉，但必须明确报错以便后台保留警告并继续其余会话。
    return rows.map(RunningCycle.fromDbRow).toList(growable: false);
  }

  /// 新建循环会话；返回带真实自增身份的对象供控制层安排通知。
  static Future<RunningCycle> addCycle(RunningCycle cycle) async {
    final Database db = await TimerDatabase.instance();
    // 循环历史起点与运行会话身份一次建立，模板保存本身不产生历史。
    return db.transaction((txn) async {
      final int id = await txn.insert('timer_cycles', <String, Object?>{
        'plan_json': jsonEncode(cycle.plan.toJson()),
        'current_round': cycle.currentRound,
        'current_stage': cycle.currentStageIndex,
        'ends_at': cycle.endsAt.millisecondsSinceEpoch,
        'remaining_ms': cycle.pausedRemaining?.inMilliseconds,
      });
      await TimerHistoryRepository.start(
        txn,
        kind: 'cycle',
        sourceId: id,
        title: cycle.plan.title,
        now: DateTime.now(),
      );
      // 调用方只提交合法计划，插入后用真实 id 重建不可变对象。
      return RunningCycle(
        id: id,
        plan: cycle.plan,
        currentRound: cycle.currentRound,
        currentStageIndex: cycle.currentStageIndex,
        endsAt: cycle.endsAt,
        pausedRemaining: cycle.pausedRemaining,
      );
    });
  }

  /// 阶段切换、暂停与恢复都用一次完整更新；目标不存在时明确报错。
  static Future<void> updateCycle(
    RunningCycle cycle, {
    bool skipped = false,
  }) async {
    final Database db = await TimerDatabase.instance();
    // 先冻结旧阶段截止，再一次提交阶段变化和真实运行片段。
    await db.transaction((txn) async {
      final old = await txn.query(
        'timer_cycles',
        where: 'id = ?',
        whereArgs: [cycle.id],
      );
      // 陈旧会话不能自动复活，阶段历史也不会从缺失记录猜测。
      if (old.isEmpty) throw StateError('循环计时已不存在，请刷新');
      final int count = await txn.update(
        'timer_cycles',
        <String, Object?>{
          'plan_json': jsonEncode(cycle.plan.toJson()),
          'current_round': cycle.currentRound,
          'current_stage': cycle.currentStageIndex,
          'ends_at': cycle.endsAt.millisecondsSinceEpoch,
          'remaining_ms': cycle.pausedRemaining?.inMilliseconds,
        },
        where: 'id = ?',
        whereArgs: <Object?>[cycle.id],
      );
      // 静默忽略更新会影响阶段推进的正确性，必须让控制层知道记录已消失。
      if (count != 1) throw StateError('循环计时已不存在，请刷新');
      await TimerHistoryRepository.transition(
        txn,
        kind: 'cycle',
        sourceId: cycle.id,
        now: DateTime.now(),
        oldDeadline: RunningCycle.fromDbRow(old.single).endsAt,
        paused: cycle.isPaused,
        skipped: skipped,
      );
    });
  }

  /// 完成或取消后删除会话；不影响其它循环或普通倒计时记录。
  static Future<void> removeCycle(
    int id, {
    bool completed = false,
    bool skipped = false,
  }) async {
    final Database db = await TimerDatabase.instance();
    // 活动会话删除与历史收尾原子提交，用户取消和自然完成保持可区分。
    await db.transaction((txn) async {
      final rows = await txn.query(
        'timer_cycles',
        where: 'id = ?',
        whereArgs: [id],
      );
      // 重复收尾不重复累计或重新生成历史。
      if (rows.isEmpty) return;
      await TimerHistoryRepository.transition(
        txn,
        kind: 'cycle',
        sourceId: id,
        now: DateTime.now(),
        oldDeadline: RunningCycle.fromDbRow(rows.single).endsAt,
        paused: true,
        skipped: skipped,
        outcome: completed ? 'completed' : 'cancelled',
      );
      await txn.delete('timer_cycles', where: 'id = ?', whereArgs: [id]);
    });
  }
}
// #endregion
