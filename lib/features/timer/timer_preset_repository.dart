// ─────────────────────────────────────────────────────────────
// 文件：lib/features/timer/timer_preset_repository.dart
// 职责：主应用引擎独立读写倒计时预设定义，不触碰已启动倒计时或闹钟。
// 对外入口：TimerPresetRepository.list/add/update/remove、TimerPresetWriteException。
// 取舍：直接使用本模块 timer.db 的独立预设表，不创建后台计时引擎；事务内
//       复核 trim 后同名，数据库 UNIQUE 兜底并发写入，不使用 replace 覆盖旧项。
//       id 自增且只按 id 展示，重命名/改时长保留原创建顺序。
// ─────────────────────────────────────────────────────────────

import 'package:sqflite/sqflite.dart';

import 'timer_database.dart';
import 'timer_preset_domain.dart';

// #region 主引擎预设存储
/// 只持久化预设；启动仍由原客户端 title/durationMs 通道传入运行快照。
class TimerPresetRepository {
  TimerPresetRepository._();

  /// 按创建顺序读取；空表是有效用户状态，不在读取时重建种子。
  static Future<List<TimerPreset>> list() async {
    final Database db = await TimerDatabase.instance();
    final List<Map<String, Object?>> rows = await db.query(
      'timer_presets',
      orderBy: 'id ASC',
    );
    return List<TimerPreset>.unmodifiable(rows.map(TimerPreset.fromMap));
  }

  /// 新增时复核名称，事务和唯一约束共同防止两个入口同时创建同名。
  static Future<TimerPreset> add(TimerPresetInput input) async {
    final TimerPresetInput checked = TimerPresetInput.fromValues(
      name: input.name,
      duration: input.duration,
    );
    final Database db = await TimerDatabase.instance();
    try {
      return await db.transaction((Transaction txn) async {
        await _checkName(txn, checked.name);
        final int id = await txn.insert('timer_presets', _valuesFor(checked));
        return TimerPreset(
          id: id,
          name: checked.name,
          duration: checked.duration,
        );
      });
    } on DatabaseException catch (error) {
      // 不使用 ConflictAlgorithm.replace，失败保留原项并让表单保留输入。
      if (error.isUniqueConstraintError()) {
        throw const TimerPresetWriteException('已存在同名预设，请修改名称');
      }
      rethrow;
    }
  }

  /// 修改只按稳定 id 定位；时长和名称均不回写 running，运行快照不受影响。
  static Future<TimerPreset> update(int id, TimerPresetInput input) async {
    final TimerPresetInput checked = TimerPresetInput.fromValues(
      name: input.name,
      duration: input.duration,
    );
    final Database db = await TimerDatabase.instance();
    try {
      return await db.transaction((Transaction txn) async {
        await _checkName(txn, checked.name, exceptId: id);
        final int count = await txn.update(
          'timer_presets',
          _valuesFor(checked),
          where: 'id = ?',
          whereArgs: <Object?>[id],
  );
  if (count != 1) {
    // 影响行数不为 1 说明预设已被别处删除/改动，拒绝写入避免凭空复活。
    throw const TimerPresetWriteException('该预设已不存在，请取消编辑后刷新');
        }
        return TimerPreset(
          id: id,
          name: checked.name,
          duration: checked.duration,
        );
      });
  } on DatabaseException catch (error) {
    if (error.isUniqueConstraintError()) {
      // 数据库唯一约束是最后防线：同名预设转换成面向用户的提示，不泄露 SQL 细节。
      throw const TimerPresetWriteException('已存在同名预设，请修改名称');
      }
      rethrow;
    }
  }

  /// 只删除预设定义；目标已消失明确报错，不改变活动倒计时或其通知身份。
  static Future<void> remove(int id) async {
    final Database db = await TimerDatabase.instance();
    await db.transaction((Transaction txn) async {
      final int count = await txn.delete(
        'timer_presets',
        where: 'id = ?',
        whereArgs: <Object?>[id],
  );
  if (count != 1) {
    // 删除/更新影响行数异常说明列表已过期，不把失败报成成功。
    throw const TimerPresetWriteException('该预设已不存在，请刷新列表');
      }
    });
  }

  // 新写入以精确秒数为准；正分钟列仅满足保留的 v4 CHECK，不能用它截断新时长。
  static Map<String, Object?> _valuesFor(TimerPresetInput input) {
    final int wholeMinutes =
        input.duration.totalSeconds ~/ Duration.secondsPerMinute;
    return <String, Object?>{
      'name': input.name,
      'minutes': wholeMinutes == 0 ? 1 : wholeMinutes,
      'duration_seconds': input.duration.totalSeconds,
    };
  }

  // 名称比较与 UNIQUE 的 BINARY 规则一致，只排除正在编辑的稳定 id。
  static Future<void> _checkName(
    Transaction txn,
    String name, {
    int? exceptId,
  }) async {
    final List<Object?> arguments = <Object?>[name];
    if (exceptId != null) arguments.add(exceptId);
    final List<Map<String, Object?>> sameName = await txn.query(
      'timer_presets',
      columns: <String>['id'],
      where: exceptId == null ? 'name = ?' : 'name = ? AND id != ?',
      whereArgs: arguments,
      limit: 1,
  );
  if (sameName.isNotEmpty) {
    // 写事务内再查一次重名，避免两个页面同时新增同名预设。
    throw const TimerPresetWriteException('已存在同名预设，请修改名称');
    }
  }
}

/// 可直接提示的存储冲突；其他数据库失败仍保留原异常供界面明确说明。
class TimerPresetWriteException implements Exception {
  /// 区分重名或目标消失，避免用户误以为保存已成功。
  const TimerPresetWriteException(this.message);

  /// 中文失败原因，由管理页显示且不清空输入。
  final String message;

  @override
  String toString() => message;
}
// #endregion
