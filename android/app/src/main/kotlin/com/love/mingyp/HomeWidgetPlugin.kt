/*
 * 职责：桌面小组件的原生通道：接收 Dart 写入的显示快照并刷新小组件，缓存小组件点击动作交给 Dart。
 * 对外入口：com.love.mingyp/home_widget 的 update/consumeAction 两个方法。
 * 取舍：只写 SharedPreferences 快照并通知 AppWidgetManager 刷新，不在原生侧计算业务状态；
 *       点击动作只缓存一个待处理值，由 Dart 决定打开哪个页面，避免原生直接操作页面栈。
 */
package com.love.mingyp

import android.appwidget.AppWidgetManager
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry

/** 桌面小组件通道插件：主引擎注册，负责快照写入与点击动作回传。 */
class HomeWidgetPlugin(
    private val context: Context,
) : MethodChannel.MethodCallHandler, PluginRegistry.NewIntentListener {
    companion object {
        /** 通道名：Dart 侧与之对应。 */
        const val CHANNEL = "com.love.mingyp/home_widget"
    }

    private var channel: MethodChannel? = null
    /** 冷启动时缓存的小组件动作，等 Dart 主动领取。 */
    private var pendingAction: String? = null

    /** 注册通道；引擎销毁时注销。 */
    fun attach(messenger: io.flutter.plugin.common.BinaryMessenger) {
        channel = MethodChannel(messenger, CHANNEL).also { it.setMethodCallHandler(this) }
    }

    /** 注销通道并清空待处理动作，避免下次启动误触发旧动作。 */
    fun detach() {
        channel?.setMethodCallHandler(null)
        channel = null
        pendingAction = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            // 写入显示快照并请求系统刷新全部小组件实例。
            "update" -> {
                val prefs = context.getSharedPreferences(
                    AppWidgetProvider.PREFS_NAME,
                    Context.MODE_PRIVATE,
                )
                prefs.edit()
                    .putString(AppWidgetProvider.KEY_CHECKIN, call.argument<String>("checkinText"))
                    .putString(AppWidgetProvider.KEY_CHECKIN_SUB, call.argument<String>("checkinSub"))
                    .putString(AppWidgetProvider.KEY_TIMER, call.argument<String>("timerText"))
                    .putString(AppWidgetProvider.KEY_TIMER_SUB, call.argument<String>("timerSub"))
                    .putString(AppWidgetProvider.KEY_NOTE, call.argument<String>("noteText"))
                    .apply()
                refreshWidgets()
                result.success(null)
            }
            // 领取冷启动时缓存的小组件动作。
            "consumeAction" -> {
                val action = pendingAction
                pendingAction = null
                result.success(action)
            }
            else -> result.notImplemented()
        }
    }

    /**
     * 收到新的启动 Intent：识别小组件动作并转交 Dart。
     */
    override fun onNewIntent(intent: Intent): Boolean {
        val action = intent.getStringExtra(AppWidgetProvider.EXTRA_ACTION) ?: return false
        // 只处理本应用约定的小组件动作。
        if (action != AppWidgetProvider.ACTION_CHECKIN &&
            action != AppWidgetProvider.ACTION_TIMER &&
            action != AppWidgetProvider.ACTION_NEW_NOTE
        ) {
            return false
        }
        pendingAction = action
        // 已连接 Dart 时立即回传，未连接时留给冷启动领取。
        channel?.invokeMethod("widgetAction", action)
        return true
    }

    /**
     * 请求系统刷新本应用的全部小组件实例。
     *
     * 这里只发一次标准的 APPWIDGET_UPDATE 广播，由 AppWidgetProvider 读取快照并整块重绘；
     * 不在这里自己拼 RemoteViews，否则会丢掉提供者按快照填好的文案。
     */
    private fun refreshWidgets() {
        val manager = AppWidgetManager.getInstance(context)
        val ids = manager.getAppWidgetIds(
            ComponentName(context, AppWidgetProvider::class.java),
        )
        // 没有实例时不做任何事，避免系统空转。
        if (ids.isEmpty()) return
        val intent = Intent(context, AppWidgetProvider::class.java).apply {
            action = AppWidgetManager.ACTION_APPWIDGET_UPDATE
            putExtra(AppWidgetManager.EXTRA_APPWIDGET_IDS, ids)
        }
        // 显式广播给本应用的提供者；系统会按 EXTRA_APPWIDGET_IDS 逐个刷新。
        context.sendBroadcast(intent)
    }
}
