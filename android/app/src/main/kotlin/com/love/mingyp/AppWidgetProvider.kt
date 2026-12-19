/*
 * 职责：桌面小组件提供者：打卡状态、计时倒计时与快捷新笔记三个入口。
 * 对外入口：com.love.mingyp/app_widget_provider（系统 AppWidget 回调）。
 * 取舍：小组件只读应用写入的快照并通过 PendingIntent 跳回应用，不在组件里做业务写入；
 *       倒计时靠系统更新周期（最短 30 分钟）刷新，不申请后台常驻；
 *       打卡与新笔记按钮都只是打开应用对应页面，由应用本体完成写入。
 */
package com.love.mingyp

import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.Context
import android.content.Intent
import android.widget.RemoteViews

/** 桌面小组件提供者：负责渲染三块内容并处理点击跳转。 */
class AppWidgetProvider : AppWidgetProvider() {
    companion object {
        /** 小组件更新周期（毫秒）；系统最短支持 30 分钟，这里取 30 分钟。 */
        private const val UPDATE_PERIOD = 30 * 60 * 1000L
        /** 小组件 SharedPreferences 名称：Dart 侧与本类共用。 */
        const val PREFS_NAME = "mingyp_home_widget"
        /** 打卡区主文案键。 */
        const val KEY_CHECKIN = "checkin_text"
        /** 打卡区副文案键。 */
        const val KEY_CHECKIN_SUB = "checkin_sub"
        /** 倒计时主文案键。 */
        const val KEY_TIMER = "timer_text"
        /** 倒计时副文案键。 */
        const val KEY_TIMER_SUB = "timer_sub"
        /** 新笔记区文案键。 */
        const val KEY_NOTE = "note_text"
        /** Intent extra 键：点小组件要打开的页面。 */
        const val EXTRA_ACTION = "mingyp_widget_action"
        /** 动作取值：跳到签到页。 */
        const val ACTION_CHECKIN = "checkin"
        /** 动作取值：跳到计时页。 */
        const val ACTION_TIMER = "timer"
        /** 动作取值：新建笔记。 */
        const val ACTION_NEW_NOTE = "new_note"
    }

    /**
     * 每隔一个周期刷新一次：重新读快照并重绘三个区域。
     */
    override fun onUpdate(
        context: Context,
        appWidgetManager: AppWidgetManager,
        appWidgetIds: IntArray,
    ) {
        // 逐个实例刷新：同一提供方可挂多个小组件，状态各自独立。
        for (id in appWidgetIds) {
            render(context, appWidgetManager, id, readSnapshot(context))
        }
    }

    /**
     * 渲染单个小组件实例：打卡状态、倒计时与新笔记按钮。
     */
    private fun render(
        context: Context,
        manager: AppWidgetManager,
        widgetId: Int,
        snapshot: WidgetSnapshot,
    ) {
        val views = RemoteViews(context.packageName, R.layout.widget_mingyp_home)
        // 打卡区：显示今日状态与连续天数，点击进入签到中心。
        views.setTextViewText(R.id.widget_checkin_text, snapshot.checkinText)
        views.setTextViewText(R.id.widget_checkin_sub, snapshot.checkinSub)
        views.setOnClickPendingIntent(
            R.id.widget_checkin_button,
            openIntent(context, ACTION_CHECKIN, 1001),
        )
        // 倒计时区：显示剩余时间或「未在计时」，点击进入计时器。
        views.setTextViewText(R.id.widget_timer_text, snapshot.timerText)
        views.setTextViewText(R.id.widget_timer_sub, snapshot.timerSub)
        views.setOnClickPendingIntent(
            R.id.widget_timer_button,
            openIntent(context, ACTION_TIMER, 1002),
        )
        // 新笔记区：点击直接新建一篇笔记。
        views.setTextViewText(R.id.widget_note_text, snapshot.noteText)
        views.setOnClickPendingIntent(
            R.id.widget_note_button,
            openIntent(context, ACTION_NEW_NOTE, 1003),
        )
        // 整块区域也可点击，默认回到应用主页。
        val rootIntent = PendingIntent.getActivity(
            context,
            1000,
            Intent(context, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP
            },
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        views.setOnClickPendingIntent(R.id.widget_root, rootIntent)
        manager.updateAppWidget(widgetId, views)
    }

    /**
     * 构造跳回应用的 PendingIntent：按钮点击一律打开对应页面。
     */
    private fun openIntent(context: Context, action: String, requestCode: Int): PendingIntent {
        val intent = Intent(context, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP
            putExtra(EXTRA_ACTION, action)
        }
        // 请求码按动作区分，避免不同按钮复用同一个待发意图。
        return PendingIntent.getActivity(
            context,
            requestCode,
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
    }

    /**
     * 读取当前快照：优先读 Dart 侧写入的文案，缺失时回落到默认提示。
     *
     * 这里只读不计算业务规则：打卡连续天数、倒计时剩余都由应用本体算好后写入。
     */
    private fun readSnapshot(context: Context): WidgetSnapshot {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        return WidgetSnapshot(
            checkinText = prefs.getString(KEY_CHECKIN, null) ?: "今日打卡",
            checkinSub = prefs.getString(KEY_CHECKIN_SUB, null) ?: "点击进入签到中心",
            timerText = prefs.getString(KEY_TIMER, null) ?: "计时倒计时",
            timerSub = prefs.getString(KEY_TIMER_SUB, null) ?: "点击进入计时器",
            noteText = prefs.getString(KEY_NOTE, null) ?: "快捷新笔记",
        )
    }

    /**
     * 小组件显示用的状态快照。
     */
    data class WidgetSnapshot(
        val checkinText: String,
        val checkinSub: String,
        val timerText: String,
        val timerSub: String,
        val noteText: String,
    )

    /**
     * 刷新周期常量：供 Dart 侧与布局说明引用，不参与逻辑。
     */
    fun updatePeriodMillis(): Long = UPDATE_PERIOD
}
