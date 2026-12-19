/*
 * 职责：闹钟专用 Android 系统能力通道，主引擎和临时 worker 手工注册同一适配器。
 * 对外入口：com.love.mingyp/alarm_platform 的 attach/status/sync/设置页/响铃控制及响铃帧/返回窗口握手。
 * 取舍：worker 仅可同步系统计划与读取状态，没有 Activity 时绝不订阅导航或打开权限页；
 *       通知授权由 Dart 的既有通知插件负责，原生不实现普通业务。
 */
package com.love.mingyp

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.media.RingtoneManager
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import android.provider.Settings
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/** 默认用于主引擎；临时 worker 显式传 true，防止未来 Activity 误绑定时窃取主订阅。 */
class AlarmPlatformPlugin(private val worker: Boolean = false) : FlutterPlugin, ActivityAware, MethodChannel.MethodCallHandler {
    // ---------------- 引擎与窗口生命周期 ----------------

    private var context: Context? = null
    private var activity: Activity? = null
    private var channel: MethodChannel? = null
    private val handler = Handler(Looper.getMainLooper())

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        AlarmHost.store(binding.applicationContext)
        channel = MethodChannel(binding.binaryMessenger, AlarmHost.CHANNEL).also { it.setMethodCallHandler(this) }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        AlarmHost.markRingingViewHidden(this)
        AlarmHost.detach(this)
        channel?.setMethodCallHandler(null)
        channel = null
        context = null
        activity = null
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activity = binding.activity
    }

    override fun onDetachedFromActivityForConfigChanges() {
        // 配置重建仅移除窗口能力，保留同一引擎已 attach 的通道订阅；Dart 缓存的 attach Future 不会再次握手。
        // 旧窗口的完整帧资格必须失效，新窗口先黑盖等待 UI 恢复后的完整帧，导航缓存不额外取走。
        (activity as? MainActivity)?.let { AlarmHost.ringingWindowDetached(it) }
        activity = null
    }

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) {
        activity = binding.activity
    }

    override fun onDetachedFromActivity() {
        // 永久拆除先撤销旧窗口锁屏资格，再移除订阅；不会停止仍在响的媒体服务。
        AlarmHost.markRingingViewHidden(this)
        (activity as? MainActivity)?.let { AlarmHost.ringingWindowDetached(it) }
        AlarmHost.detach(this)
        activity = null
    }

    // ---------------- 严格固定协议：不额外引入业务方法 ----------------

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val app = context
        if (app == null) {
            result.error("ALARM_DETACHED", "闹钟系统连接已销毁。", null)
            return
        }
        try {
            when (call.method) {
                "attach" -> {
                    val bridge = channel ?: error("闹钟通道不可用")
                    if (worker || activity !is MainActivity) {
                        result.success(mapOf("openAlarm" to false, "ringing" to AlarmHost.rings()))
                    } else {
                        result.success(AlarmHost.attach(this, bridge))
                        // 先完成握手再重试持久消息，避免 Dart 未安装主监听就收到响铃变化。
                        handler.post { if (context != null) AlarmWorkerDispatcher.retry(app) }
                    }
                }
                "status" -> result.success(AlarmHost.status(app))
                "sync" -> result.success(AlarmHost.sync(app, call.arguments as? Map<*, *> ?: error("sync 参数必须是 Map"), fromWorker = worker))
                "ringing" -> result.success(AlarmHost.rings())
                "controlRinging" -> {
                    val action = call.argument<String>("action") ?: error("响铃 action 缺失")
                    AlarmHost.control(app, action) { warning ->
                        // 声音立即停止；Future 等此事件的 Dart 处理与 sync，失败不误报稍后已经安排。
                        if (warning == null) result.success(null)
                        else result.error("ALARM_CONTROL_UNCONFIRMED", "响铃已停止，但操作尚未确认：$warning", null)
                    }
                }
                "ringingViewReady", "ringingViewHidden", "canLeaveRinging" -> {
                    val window = activity as? MainActivity
                    if (worker || window == null || window.isDestroyed || window.isFinishing) {
                        result.error("ALARM_WINDOW_UNAVAILABLE", "此引擎没有可用的主闹钟窗口。", null)
                    } else {
                        // 窗口握手不注册订阅、不解锁；worker 无 Activity 不能以这些方法影响主页面的保护层。
                        when (call.method) {
                            "ringingViewReady" -> {
                                AlarmHost.markRingingViewReady(this)
                                result.success(null)
                            }
                            "ringingViewHidden" -> {
                                AlarmHost.markRingingViewHidden(this)
                                result.success(null)
                            }
                            "canLeaveRinging" -> result.success(AlarmHost.canLeaveRinging(app))
                        }
                    }
                }
                // 列出系统闹铃铃声，供用户在闹钟编辑里挑选；只读系统设置，不做任何修改。
                "listRingtones" -> result.success(listRingtones())
                "openExactSettings" -> openSettings(fullScreen = false, result = result)
                "openFullScreenSettings" -> openSettings(fullScreen = true, result = result)
                else -> result.notImplemented()
            }
        } catch (error: Exception) {
            result.error("ALARM_PLATFORM_FAILED", "闹钟系统操作失败：${error.message}", null)
        }
    }

    /** 只接受当前 resumed 主窗口上的用户请求，不以后台引擎或打开设置动作伪造授权。 */
    /**
     * 列出系统闹铃铃声：每项包含标题与 content URI；系统没有可用铃声时返回空列表。
     * 只读取 RingtoneManager 的公开数据，不申请权限也不修改系统设置。
     */
    private fun listRingtones(): List<Map<String, String>> {
        val ctx = context ?: return emptyList()
        val result = mutableListOf<Map<String, String>>()
        try {
            // 系统默认闹铃单独列出，便于用户一键恢复默认。
            val defaultUri = RingtoneManager.getActualDefaultRingtoneUri(ctx, RingtoneManager.TYPE_ALARM)
                ?: RingtoneManager.getDefaultUri(RingtoneManager.TYPE_ALARM)
            if (defaultUri != null) {
                result.add(mapOf("title" to "系统默认闹铃", "uri" to defaultUri.toString()))
            }
            // 遍历媒体库里被标记为闹铃/通知/铃声的音频，逐个取标题与 URI。
            val projection = arrayOf(
                MediaStore.Audio.Media._ID,
                MediaStore.Audio.Media.TITLE,
                MediaStore.Audio.Media.DISPLAY_NAME,
            )
            val selection = "(${MediaStore.Audio.Media.IS_ALARM} <> 0) OR " +
                "(${MediaStore.Audio.Media.IS_NOTIFICATION} <> 0) OR " +
                "(${MediaStore.Audio.Media.IS_RINGTONE} <> 0)"
            ctx.contentResolver.query(
                MediaStore.Audio.Media.EXTERNAL_CONTENT_URI,
                projection,
                selection,
                null,
                MediaStore.Audio.Media.TITLE + " ASC",
            )?.use { cursor ->
                val idIndex = cursor.getColumnIndexOrThrow(MediaStore.Audio.Media._ID)
                val titleIndex = cursor.getColumnIndexOrThrow(MediaStore.Audio.Media.TITLE)
                val nameIndex = cursor.getColumnIndexOrThrow(MediaStore.Audio.Media.DISPLAY_NAME)
                while (cursor.moveToNext()) {
                    val id = cursor.getLong(idIndex)
                    val title = cursor.getString(titleIndex)
                    val name = cursor.getString(nameIndex)
                    val uri = android.net.Uri.withAppendedPath(
                        MediaStore.Audio.Media.EXTERNAL_CONTENT_URI,
                        id.toString(),
                    )
                    result.add(
                        mapOf(
                            "title" to (title?.takeIf { it.isNotBlank() } ?: name ?: uri.toString()),
                            "uri" to uri.toString(),
                        ),
                    )
                }
            }
        } catch (error: Exception) {
            // 读取失败返回空列表，界面据此提示用户改用系统默认。
            return emptyList()
        }
        return result
    }

    private fun openSettings(fullScreen: Boolean, result: MethodChannel.Result) {
        val host = AlarmHost.foregroundActivity()
        if (worker || host == null || activity !== host) {
            result.error("ALARM_ACTIVITY_NOT_RESUMED", "请回到应用前台后再打开闹钟权限设置。", null)
            return
        }
        // 旧版本没有对应的特殊权限页；无须打开其它不相关系统页面。
        if ((fullScreen && Build.VERSION.SDK_INT < 34) || (!fullScreen && Build.VERSION.SDK_INT < 31)) {
            result.success(null)
            return
        }
        val action = if (fullScreen) Settings.ACTION_MANAGE_APP_USE_FULL_SCREEN_INTENT
        else Settings.ACTION_REQUEST_SCHEDULE_EXACT_ALARM
        host.startActivity(Intent(action, Uri.parse("package:${host.packageName}")))
        result.success(null)
    }
}
