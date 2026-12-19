// 职责：纪念日的增量持久化；入口DayMemoryRepository，设定只写checkin.db。
// 取舍：时间日历复用只读入口，编辑和删除按稳定身份定位，不与闹钟或签到混表。
import 'checkin_database.dart';
import 'checkin_domain.dart';
import 'day_memory_domain.dart';

/// 只管理明确创建的日期事件，不申请通知权限或建立提醒。
abstract final class DayMemoryRepository {
  /// 列表仅含小字段，按身份倒序保留用户创建顺序。
  static Future<List<DayMemory>> list() async {
    final db = await CheckinDatabase.instance();
    final rows = await db.query('day_memories', orderBy: 'id DESC');
    return rows.map(DayMemory.fromRow).toList(growable: false);
  }

  /// 创建或修改用户明确提交的定义，不因浏览日历改动日期。
  static Future<void> save({
    int? id,
    required String name,
    required String date,
    required bool annual,
    bool lunar = false,
  }) async {
    final clean = name.trim();
    // 空名称没有辨识意义，日期使用既有严格校验，避免自动纠正错误输入。
    if (clean.isEmpty || clean.length > 100)
      throw ArgumentError('名称需为1至100个字符');
    parseDateKey(date);
    final db = await CheckinDatabase.instance();
    final row = <String, Object?>{
      'name': clean,
      'date': date,
      'annual': annual ? 1 : 0,
      // 只有每年重复的事件才保留农历标记；一次性事件存 0 避免产生歧义。
      'lunar': annual && lunar ? 1 : 0,
    };
    // 新建和编辑分开执行，旧页面不能把已删除事件重新建立。
    if (id == null) {
      await db.insert('day_memories', row);
    // 已有主键走更新，保留原事件身份与创建顺序。
    } else {
      final changed = await db.update(
        'day_memories',
        row,
        where: 'id = ?',
        whereArgs: [id],
      );
      // 身份不存在就明确重读，不能把无效更新提示为保存成功。
      if (changed != 1) throw StateError('纪念日已不存在，请刷新');
    }
  }

  /// 只删所确认的事件，不删除同日打卡或数值记录。
  static Future<void> delete(int id) async {
    final db = await CheckinDatabase.instance();
    final changed = await db.delete(
      'day_memories',
      where: 'id = ?',
      whereArgs: [id],
    );
    // 重复删除不冒充本次成功，提示用户更新列表。
    if (changed != 1) throw StateError('纪念日已不存在，请刷新');
  }
}
