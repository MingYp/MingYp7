// 职责：日历就地新建记忆的类型选择与共享表单入口；入口showCreateMemory。
// 取舍：日期事件预填所选日，项目/目标仅创建定义，不把“新建”误当作打卡或数值记录。
import 'package:flutter/material.dart';

import 'checkin_editor.dart';
import 'checkin_goals_page.dart';
import 'checkin_notifications.dart';
import 'checkin_repository.dart';
import 'day_memories_page.dart';

/// 保存后仍留在原日历，只有用户主动选择类型才打开对应表单。
Future<void> showCreateMemory(
  BuildContext context,
  DateTime selectedDate,
) async {
  final type = await showModalBottomSheet<String>(
    context: context,
    builder: (sheet) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ListTile(
            leading: const Icon(Icons.event_outlined),
            title: const Text('倒数日 / 纪念日'),
            onTap: () => Navigator.pop(sheet, 'day'),
          ),
          ListTile(
            leading: const Icon(Icons.check_circle_outline),
            title: const Text('打卡项目'),
            onTap: () => Navigator.pop(sheet, 'sign'),
          ),
          ListTile(
            leading: const Icon(Icons.add_chart),
            title: const Text('数值目标'),
            onTap: () => Navigator.pop(sheet, 'value'),
          ),
        ],
      ),
    ),
  );
  // 取消类型选择不建立任何记录，路由已销毁也不继续打开表单。
  if (type == null || !context.mounted) return;
  // 日期事件使用既有管理表单，在日历就地提交并带入所选日期。
  if (type == 'day') {
    await showDayMemoryEditor(context, initialDate: selectedDate);
    return;
  }
  // 数值目标只建定义，避免看日历过去日期时自动制造补记。
  if (type == 'value') {
    final saved = await showNewNumericGoal(context);
    // 明确区分目标新建与实际数值记录，不声称当天已经达标。
    if (context.mounted && saved == true)
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('数值目标已新建，尚未添加数值记录')));
    return;
  }
  final catalog = await CheckinRepository.loadSnapshot();
  // 档案读取期间可能离页，不能把迟到表单弹到别的界面。
  if (!context.mounted) return;
  final result = await showCheckinEditor(
    context,
    categories: catalog.categories,
    onSave: (input) async {
      await CheckinRepository.addItem(
        input.name,
        url: input.url,
        appPackage: input.appPackage,
        appName: input.appName,
        schedule: input.schedule,
        reminderMinutes: input.reminderMinutes,
        categoryId: input.categoryId,
      );
    },
  );
  // 取消创建不重排提醒，也不写入所选日的签到。
  if (result == null) return;
  // 真实新增与通知同步分开反馈，不让通知失败诱导重复创建项目。
  if (context.mounted)
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('打卡项目已新建，尚未打卡')));
  // 提醒同步独立于已提交的项目，失败不能把新建记录重复写入。
  try {
    await CheckinNotifications.restoreFromStorage();
  } // 插件或系统资格失败只反馈提醒问题，项目继续保留。
  catch (_) {
    // 数据已经保存，提醒失败需明确区分，不回滚或重复新建。
    if (context.mounted)
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('项目已保存，但提醒同步失败，请到记忆刷新提醒状态')));
  }
}
