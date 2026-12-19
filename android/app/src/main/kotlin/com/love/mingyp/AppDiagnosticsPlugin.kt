// 职责：只读汇总系统通知资格和宿主存活状态，保存不含业务内容的最近错误代码。
// 对外入口：AppDiagnosticsPlugin的snapshot/record；查询不创建后台引擎、不请求授权。
package com.love.mingyp

import android.app.NotificationManager
import android.content.Context
import android.os.Build
import androidx.core.app.NotificationManagerCompat
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.json.JSONArray
import org.json.JSONObject

/** 错误只保留固定组件、固定代码、时间；从不接收异常正文、路径、书名或账目。 */
internal object AppDiagnosticLog {
    /** 失败日志不能影响原始操作；最多20项，并在读取时再次限定字段。 */
    @Synchronized fun record(context: Context?, component: String, code: String) {
        // 只接受代码集合里的调用，禁止未来误把动态异常文字写入可复制摘要。
        if (context == null || component !in setOf("timer", "speech", "alarm", "checkin", "boot")) return
        val safeCode = if (code in setOf("COMMAND_FAILED", "BACKGROUND_WARNING", "SCHEDULE_FAILED", "RESTORE_FAILED", "VOICE_QUERY_FAILED")) code else "COMMAND_FAILED"
        // 日志为辅助能力，存储故障不得改变原业务操作的成功或失败结果。
        try {
            val prefs = context.getSharedPreferences("app_diagnostics", Context.MODE_PRIVATE)
            val current = JSONArray(prefs.getString("errors", "[]"))
            val next = JSONArray().put(JSONObject().put("time", System.currentTimeMillis()).put("component", component).put("code", safeCode))
            // 仅复制最近19项，连同本条组成固定长度记录。
            for (index in 0 until minOf(current.length(), 19)) next.put(current.getJSONObject(index))
            prefs.edit().putString("errors", next.toString()).apply()
        } catch (_: Exception) {
            // 记录失败不再递归报错，避免遮蔽原业务错误。
        }
    }

    /** 返回前逐字段重建，旧格式或损坏日志不会流出任意文本。 */
    @Synchronized fun recent(context: Context): List<Map<String, Any>> = try {
        val rows = JSONArray(context.getSharedPreferences("app_diagnostics", Context.MODE_PRIVATE).getString("errors", "[]"))
        // 读取同样限制数量，不能信任历史持久化内容总是符合当前格式。
        (0 until minOf(rows.length(), 20)).mapNotNull { index ->
            val item = rows.optJSONObject(index)
            // 只放行格式正常的固定代码，不把持久化中的未知字符串直接显示。
            if (item == null || item.optString("component") !in setOf("timer", "speech", "alarm", "checkin", "boot") || item.optString("code") !in setOf("COMMAND_FAILED", "BACKGROUND_WARNING", "SCHEDULE_FAILED", "RESTORE_FAILED", "VOICE_QUERY_FAILED")) null
            // 有效记录只重建三个安全字段，不透传未知键。
            else mapOf("time" to item.optLong("time"), "component" to item.optString("component"), "code" to item.optString("code"))
        }
    } catch (_: Exception) {
        // 无法读取时返回空记录，诊断页会说明记录范围不覆盖系统进程历史。
        emptyList()
    }
}

/** 主引擎平台边界：只读能力与宿主状态，不订阅、恢复或启动任何会话。 */
class AppDiagnosticsPlugin : FlutterPlugin, MethodChannel.MethodCallHandler {
    private var channel: MethodChannel? = null
    private var context: Context? = null

    /** 生命周期只安装通道，不预热TTS或打开任何业务数据库。 */
    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        channel = MethodChannel(binding.binaryMessenger, "com.love.mingyp/diagnostics").also { it.setMethodCallHandler(this) }
    }

    /** 仅解除本引擎连接，已有计时/朗读服务不受诊断页退出影响。 */
    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null)
        channel = null
        context = null
    }

    /** 固定方法分派不返回底层异常详情，防止摘要泄露路径或业务字段。 */
    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val app = context
        // 已拆除引擎不保留过期Context供异步读取。
        if (app == null) { result.error("DETACHED", "诊断连接已结束", null); return }
        // 分派异常只返回固定平台错误，不让系统异常文本泄露到可复制摘要。
        try {
            when (call.method) {
                // 查询只取真假/计数与固定代码，不传送宿主原始快照。
                "snapshot" -> result.success(snapshot(app))
                // 业务只上报白名单代码，真正的错误原因仍留在对应模块界面。
                "record" -> {
                    AppDiagnosticLog.record(app, call.argument<String>("component") ?: "", call.argument<String>("code") ?: "")
                    result.success(null)
                }
                // 未定义的方法不推测为查询，保持平台契约明确。
                else -> result.notImplemented()
            }
        } catch (_: Exception) {
            // 平台读取失败只报告固定错误，不串入底层异常message。
            result.error("DIAGNOSTIC_READ_FAILED", "系统诊断暂时不可读取", null)
        }
    }

    /** 通道未创建与被禁用分开报告，未创建时不能谎报已允许送达。 */
    private fun channelState(context: Context, id: String): String {
        // 旧Android没有通知通道，应用总开关仍单独显示。
        if (Build.VERSION.SDK_INT < 26) return "系统不使用通知通道"
        val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val channel = manager.getNotificationChannel(id) ?: return "尚未创建"
        return if (channel.importance == NotificationManager.IMPORTANCE_NONE) "已关闭" else "已开启"
    }

    /** 系统资格取真实API；厂商省电与强停送达能力不作推断。 */
    private fun snapshot(context: Context): Map<String, Any?> = mapOf(
        "androidSdk" to Build.VERSION.SDK_INT,
        "notifications" to NotificationManagerCompat.from(context).areNotificationsEnabled(),
        "exactAlarms" to AlarmHost.canExact(context),
        "fullScreen" to AlarmHost.canFullScreen(context),
        "overlayPermission" to TimerHost.canOverlay(context),
        "alarmChannel" to channelState(context, AlarmHost.NOTIFICATION_CHANNEL),
        "checkinChannel" to channelState(context, "checkin_reminders"),
        "timerChannel" to channelState(context, "timer_floating_service"),
        "countdownChannel" to channelState(context, "timer_alarms"),
        "speechChannel" to channelState(context, EbookSpeechHost.NOTIFICATION_CHANNEL),
        "alarmRinging" to AlarmHost.rings().size,
        "alarmWarning" to (AlarmHost.status(context)["warning"] != null),
        "speechNotifications" to EbookSpeechHost.canNotify(context),
        "timer" to TimerHost.diagnostics(),
        "speech" to EbookSpeechHost.diagnostics(),
        "errors" to AppDiagnosticLog.recent(context),
    )
}
