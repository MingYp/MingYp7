// ─────────────────────────────────────────────────────────────
// 职责：音乐模块的进程内宿主：把主界面、悬浮窗与播放服务连接起来，
//       管理悬浮窗/通知权限、读取音频标签与封面、转发播放命令和状态快照。
// 入口：MainActivity 的 music_ui 通道、悬浮引擎的 music_overlay 通道、
//       MusicPlaybackService 与 MusicOverlayService 的生命周期回调。
// 取舍：不持有 MediaPlayer 或播放队列（都在 MusicPlaybackService），也不解释
//       播放业务；状态只保存最近一份快照，进程死亡后不恢复旧播放。
//       悬浮服务只在主界面已 resumed 且获得悬浮权限后由用户动作启动。
// ─────────────────────────────────────────────────────────────
package com.love.mingyp

import android.Manifest
import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.BitmapFactory
import android.media.MediaMetadataRetriever
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.util.Log
import androidx.core.app.ActivityCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.lang.ref.WeakReference
import java.security.MessageDigest
import java.util.ArrayDeque

/** 进程内音乐宿主；所有通道回调与 Service 生命周期都在主线程汇合。 */
internal object MusicHost {
    // ---------------- 固定协议与常量 ----------------

    const val UI_CHANNEL = "com.love.mingyp/music_ui"
    const val OVERLAY_CHANNEL = "com.love.mingyp/music_overlay"
    const val EXTRA_OPEN_MUSIC = "openMusic"
    private const val TAG = "MingYpMusicHost"
    private const val COMMAND_TIMEOUT_MS = 15_000L
    private const val NOTIFICATION_REQUEST_CODE = 7301

    // ---------------- 宿主状态：主线程独占 ----------------

    private val handler = Handler(Looper.getMainLooper())
    private var applicationContext: Context? = null
    // 当前主界面连接；配置重建时由新 Activity 覆盖，旧连接不会影响后台服务。
    private var ui: UiConnection? = null
    // 悬浮引擎连接；同一时间只允许一个悬浮窗服务。
    private var overlay: OverlayConnection? = null
    private var resumedActivity: WeakReference<MainActivity>? = null
    // 冷启动/暖启动点击悬浮窗或通知时缓存打开意图，等主界面 attach 后交付。
    private var pendingOpenMusic = false
    // 最近一份播放状态；原生只保存它用于新挂载界面首帧回放。
    private var lastState: Map<String, Any?>? = null
    private var service: MusicPlaybackService? = null
    private var startingService = false
    private var overlayService: MusicOverlayService? = null
    private var overlayStarting = false
    private var overlayVisible = false
    private var overlayStyle = "mini"
    // 歌词显示行数（1 或 2）；桌面歌词与透明歌词共用，状态栏歌词固定单行。
    private var overlayLines = 2
    // 状态栏歌词与桌面歌词参数快照（键 statusBar / desktop），在 ready 回复和 overlayConfig 事件中下发。
    private var overlayConfig: Map<String, Any?> = emptyMap()
    // 服务尚未创建时的播放命令排队，超时后明确报错。
    private val pendingCommands = ArrayDeque<PendingCommand>()

    /** 主界面连接：记录 Activity 与通道，detach 时只清自己。 */
    private class UiConnection(val owner: MainActivity, val channel: MethodChannel) {
        var attached = false
    }

    /** 悬浮引擎连接：service 用来调整窗口，channel 用来推送状态。 */
    private class OverlayConnection(
        val service: MusicOverlayService,
        val channel: MethodChannel,
    ) {
        var ready = false
    }

    /** 等待服务创建的命令；done 防止超时与真正结果重复回复。 */
    private class PendingCommand(
        val arguments: Map<*, *>,
        val result: MethodChannel.Result,
        val timeout: Runnable,
    ) {
        var done = false
    }

    // ---------------- 主界面连接与打开意图 ----------------

    /** 注册当前主 Activity 的音乐通道；只替换旧 UI owner，不影响正在播放的服务。 */
    fun registerUi(activity: MainActivity, channel: MethodChannel) {
        applicationContext = activity.applicationContext
        ui?.channel?.setMethodCallHandler(null)
        val connection = UiConnection(activity, channel)
        ui = connection
        // 通过宿主对象分发调用，旧连接在替换后会被 handleUiCall 拒绝。
        channel.setMethodCallHandler { call, result -> handleUiCall(connection, call, result) }
    }

    /** 主界面销毁时只撤销自己的通道，播放服务与悬浮窗继续运行。 */
    fun unregisterUi(activity: MainActivity, channel: MethodChannel) {
        channel.setMethodCallHandler(null)
        // 只清掉仍指向这次连接与 Activity 的引用，避免配置重建时误清后来注册的连接。
        if (ui?.owner === activity && ui?.channel === channel) ui = null
    }

    /** 记录真正 resumed 的 Activity，悬浮授权页与前台服务启动只允许从这里发起。 */
    fun setResumedActivity(activity: MainActivity, resumed: Boolean) {
        // 进入前台时记下当前 Activity；暂停时只清除同一个引用，避免误清新页面。
        if (resumed) {
            // 进入前台时记下当前 Activity，供权限页与前台上限校验使用。
            resumedActivity = WeakReference(activity)
        } else if (resumedActivity?.get() === activity) {
            // 暂停时只清除仍指向本 Activity 的引用，新页面已经接管时保留新值。
            resumedActivity = null
        }
    }

    /** Activity 真正销毁时移除引用，避免持有一个已销毁窗口。 */
    fun removeActivity(activity: MainActivity) {
        // 只有仍指向该 Activity 才清空，已切换到新实例时保留新引用。
        if (resumedActivity?.get() === activity) resumedActivity = null
    }

    /** 缓存「打开音乐页」请求；即使主界面还没 attach 也不会丢失。 */
    fun cacheOpenMusicRequest() {
        pendingOpenMusic = true
    }

    /** 已 attach 且仍待打开时发送一次 openMusic，清掉标记防止重复弹页。 */
    fun deliverOpenMusicIfAttached() {
        val connection = ui ?: return
        // 只有主界面已 attach 且确有挂起请求时才发送，避免重复打开页面。
        if (!connection.attached || !pendingOpenMusic) return
        pendingOpenMusic = false
        // 向主界面通道发送打开音乐页事件，失败时由 catch 恢复挂起标记。
        try {
            connection.channel.invokeMethod("openMusic", null)
        } catch (error: RuntimeException) {
            // 通道暂时不可用时保留意图，下次回到前台再交付。
            pendingOpenMusic = true
            Log.e(TAG, "打开音乐页事件发送失败", error)
        }
    }

    /** 处理主界面方法：连接、权限、元数据、播放命令与悬浮窗控制。 */
    private fun handleUiCall(
        connection: UiConnection,
        call: MethodCall,
        result: MethodChannel.Result,
    ) {
        // 旧连接被配置重建替换后不再接受任何请求，避免操作已销毁 Activity。
        if (ui !== connection) {
            result.error("UI_DETACHED", "主界面连接已失效，请重新进入音乐页。", null)
            return
        }
        when (call.method) {
            // attach：标记主界面就绪并返回当前悬浮状态；挂起的打开事件在下一轮回放。
            "attach" -> {
                connection.attached = true
                val open = pendingOpenMusic
                pendingOpenMusic = false
                // attach 立即返回悬浮状态与最近快照，不为了查状态启动播放服务。
                result.success(
                    mapOf(
                        "overlayVisible" to overlayVisible,
                        "state" to lastState,
                    ),
                )
                // 状态和打开事件放到下一轮主线程消息，避免同步回调里重入 Flutter 通道。
                handler.post {
                    // 连接可能已被新 Activity 替换，旧连接不再发送任何事件。
                    if (ui === connection && connection.attached) {
                        // 先回放最近状态，再按需补发挂起的打开音乐页事件。
                        lastState?.let { sendState(connection.channel, it) }
                        // 只有确实有挂起请求时才发送打开事件，避免重复导航。
                        if (open) sendOpenMusic(connection.channel)
                    }
                }
            }
            // 以下查询与权限入口都由宿主在真实窗口资格内校验。
            "canOverlay" -> result.success(canOverlay(connection.owner))
            "requestOverlayPermission" -> requestOverlayPermission(result)
            "notificationsAllowed" -> result.success(canNotify(connection.owner))
            "requestNotifications" -> requestNotifications(connection.owner, result)
            // inspect：按路径读取标签和封面，写封面缓存。
            "inspect" -> {
                val path = (call.arguments as? Map<*, *>)?.get("path") as? String
                inspectFile(path, result)
            }
            // command：统一的播放控制入口，先校验参数是 Map。
            "command" -> {
                val arguments = call.arguments as? Map<*, *>
                // 参数类型不符直接报错，避免把空命令当成功回复。
                if (arguments == null) {
                    result.error("INVALID_ARGUMENTS", "command 参数必须是 Map。", null)
                } else {
                    // 参数结构正确时交给命令入口继续校验操作名。
                    handleCommand(connection.owner, arguments, result)
                }
            }
            // showOverlay：从界面按钮发起，宿主再校验权限并启动服务。
            "showOverlay" -> {
                val arguments = call.arguments as? Map<*, *>
                val style = arguments?.get("style") as? String
                val lines = (arguments?.get("lines") as? Number)?.toInt() ?: 2
                showOverlay(connection.owner, style, lines, result)
            }
            // updateOverlayConfig：主界面更新状态栏/桌面歌词参数；存快照并推给已显示的悬浮窗。
            "updateOverlayConfig" -> {
                val args = call.arguments as? Map<*, *>
                val parsed = HashMap<String, Any?>()
                if (args != null) {
                    for ((k, v) in args) {
                        if (k is String) parsed[k] = v
                    }
                }
                overlayConfig = parsed
                val connection = overlay
                if (connection != null && connection.ready) {
                    try {
                        connection.channel.invokeMethod("overlayConfig", overlayConfig)
                    } catch (error: RuntimeException) {
                        Log.e(TAG, "推送悬浮配置到悬浮引擎失败", error)
                    }
                }
                result.success(null)
            }
            // hideOverlay：关闭小窗但不停止播放。
            "hideOverlay" -> hideOverlay(result)
            // openApp：把主应用带回前台并请求打开音乐页。
            "openApp" -> openApp(result)
            // 未知方法明确返回未实现，防止协议改名时静默失败。
            else -> result.notImplemented()
        }
    }

    // ---------------- 播放命令：服务未起时先排队 ----------------

    /** 转发播放命令；停止命令在服务未运行时直接回停止快照，不白起一个空服务。 */
    private fun handleCommand(
        activity: MainActivity,
        arguments: Map<*, *>,
        result: MethodChannel.Result,
    ) {
        val op = arguments["op"] as? String
        // 没有操作名无法判断意图，明确拒绝而不是拉起播放服务。
        if (op.isNullOrBlank()) {
            result.error("INVALID_OPERATION", "播放命令缺少 op。", null)
            return
        }
        // 服务尚未运行时停止只需清空界面状态，不需要拉起前台服务。
        if (op == "stop" && service == null) {
            broadcastState(stoppedSnapshot())
            result.success(lastState)
            return
        }
        val current = service
        // 服务已存在时同步执行并立即返回执行后的快照。
        if (current != null) {
            try {
                current.command(arguments)
                result.success(currentSnapshot())
            } catch (error: RuntimeException) {
                // 服务命令执行出错时把原因带给界面，不终止服务或其它排队命令。
                result.error("MUSIC_COMMAND_FAILED", "音乐播放操作失败：${error.message}", null)
            }
            return
        }
        // 服务正在创建或还没创建：排队并在创建成功后顺序执行。
        lateinit var pending: PendingCommand
        val timeout = Runnable {
            // 已完成的命令不再处理，避免超时与真正结果重复回复。
            if (pending.done) return@Runnable
            pending.done = true
            pendingCommands.remove(pending)
            pending.result.error("MUSIC_COMMAND_TIMEOUT", "音乐播放服务启动超时，请重试。", null)
        }
        pending = PendingCommand(arguments, result, timeout)
        pendingCommands.addLast(pending)
        handler.postDelayed(timeout, COMMAND_TIMEOUT_MS)
        ensureService(activity.applicationContext)
    }

    /** 启动音乐前台服务；重复调用由 startingService 挡住，失败时结束所有排队命令。 */
    private fun ensureService(context: Context) {
        // 已有服务或正在启动时不重复发起 startForegroundService。
        if (service != null || startingService) return
        startingService = true
        // 尝试拉起前台播放服务；系统拒绝时由 catch 立即让排队命令失败。
        try {
            ContextCompat.startForegroundService(
                context,
                Intent(context, MusicPlaybackService::class.java)
                    .setAction(MusicPlaybackService.ACTION_ENSURE),
            )
        } catch (error: RuntimeException) {
            // 系统拒绝启动前台服务时解除进行中标记，并让排队命令立即失败。
            startingService = false
            failPending("FOREGROUND_START_FAILED", "无法启动音乐播放服务：${error.message}")
        }
    }

    /** 服务创建完成：登记引用并顺序执行等待中的命令。 */
    fun onServiceCreated(created: MusicPlaybackService) {
        service = created
        startingService = false
        applicationContext = created.applicationContext
        flushPendingCommands()
    }

    /** 服务销毁：清理引用、结束未完成命令，并把界面重置为停止状态。 */
    fun onServiceDestroyed(destroyed: MusicPlaybackService) {
        // 只处理当前登记的服务实例，旧实例迟到的销毁回调不影响新服务。
        if (service !== destroyed) return
        service = null
        startingService = false
        failPending("SERVICE_STOPPED", "音乐播放服务已停止。")
        // 无论正常停止还是系统回收，界面都不能继续显示「正在播放」。
        val state = lastState
        if (state?.get("index") != -1 || state?.get("playing") == true ||
            state?.get("prepared") == true
        ) {
            broadcastState(stoppedSnapshot())
        }
    }

    /** 逐条把排队命令交给服务；服务异常时单条报错，后续命令继续执行。 */
    private fun flushPendingCommands() {
        // 按提交顺序逐条消费，队列在服务就绪后一次性排空。
        while (pendingCommands.isNotEmpty()) {
            val pending = pendingCommands.removeFirst()
            // 已经超时并答复过的命令直接跳过。
            if (pending.done) continue
            handler.removeCallbacks(pending.timeout)
            pending.done = true
            val current = service
            // 服务在排空期间意外消失时，剩余命令全部按未就绪报错。
            if (current == null) {
                pending.result.error("SERVICE_NOT_READY", "音乐播放服务尚未准备好。", null)
                continue
            }
            // 单条命令交给播放服务执行，成功时把执行后的快照回复给界面。
            try {
                current.command(pending.arguments)
                pending.result.success(currentSnapshot())
            } catch (error: RuntimeException) {
                // 单条命令失败只回复这一条，后续排队命令仍继续尝试。
                pending.result.error(
                    "MUSIC_COMMAND_FAILED",
                    "音乐播放操作失败：${error.message}",
                    null,
                )
            }
        }
    }

    /** 结束全部等待命令并给出同一原因，避免页面一直转圈。 */
    private fun failPending(code: String, message: String) {
        // 清空队列，同时取消每条的启动超时回调。
        while (pendingCommands.isNotEmpty()) {
            val pending = pendingCommands.removeFirst()
            handler.removeCallbacks(pending.timeout)
            // 已经超时或执行过的命令不再重复答复。
            if (pending.done) continue
            pending.done = true
            pending.result.error(code, message, null)
        }
    }

    /** 返回最近状态快照；没有时给一个停止快照，保证回复永远非空。 */
    private fun currentSnapshot(): Map<String, Any?> = lastState ?: stoppedSnapshot()

    /** 已停止快照：清空当前歌曲与队列计数，保留上次播放模式。 */
    private fun stoppedSnapshot(): Map<String, Any?> = mapOf(
        "playing" to false,
        "prepared" to false,
        "positionMs" to 0L,
        "durationMs" to 0L,
        "index" to -1,
        "mode" to (lastState?.get("mode") as? String ?: "repeatAll"),
        "queueLength" to 0,
        "track" to null,
    )

    // ---------------- 状态广播 ----------------

    /** 接收播放服务快照：缓存最近一份并推给主界面与已就绪的悬浮窗。 */
    fun onPlaybackState(snapshot: Map<String, Any?>) {
        // 高频进度快照不带 track；缓存时补回当前歌曲，新挂载的悬浮窗靠它恢复标题与歌词。
        lastState = withRetainedTrack(snapshot)
        // 两端已连接的界面仍收原始精简快照，避免每次进度刷新重复传整段歌词正文。
        // 两个界面各自独立，某一端未连接或未就绪时跳过，不等待对方。
        ui?.takeIf { it.attached }?.let { sendState(it.channel, snapshot) }
        overlay?.takeIf { it.ready }?.let { sendState(it.channel, snapshot) }
    }

    /** 给缺少 track 的进度快照补回上一份歌曲信息，供新挂载界面恢复标题与歌词。 */
    private fun withRetainedTrack(snapshot: Map<String, Any?>): Map<String, Any?> {
        // 快照自带 track（也包括停止时的显式 null）时直接采用权威值，不补旧数据。
        if (snapshot.containsKey("track")) return snapshot
        val previous = lastState ?: return snapshot
        // 只有队列下标一致才复用上一份歌曲；切换下标后不能把旧歌词贴给新歌。
        if (previous["index"] != snapshot["index"]) return snapshot
        val track = previous["track"] ?: return snapshot
        // 生成只用于缓存的副本，不改变待发送快照，避免高频重复传整段歌词。
        return snapshot + ("track" to track)
    }

    /** 处理解析快照时发出的可读错误。 */
    fun onPlaybackWarning(message: String) {
        // 已连接的界面才收到错误提示；悬浮窗未就绪时由主界面显示。
        ui?.takeIf { it.attached }?.channel?.invokeMethod("error", message)
        overlay?.takeIf { it.ready }?.channel?.invokeMethod("error", message)
    }

    /** 在线队列遇到未解析地址的曲目时请求 Dart 取链；主界面未连接时返回 false 供原生兜底。 */
    fun onOnlineTrackNeeded(
        index: Int,
        path: String,
        title: String,
        positionMs: Long,
        autoplay: Boolean,
    ): Boolean {
        val channel = ui?.takeIf { it.attached }?.channel ?: return false
        // 通道推送异常只记录日志并返回未送达，避免阻塞 MediaPlayer 主线程状态机。
        return try {
            channel.invokeMethod(
                "onlineTrackNeeded",
                mapOf(
                    "index" to index,
                    "path" to path,
                    "title" to title,
                    "positionMs" to positionMs,
                    "autoplay" to autoplay,
                ),
            )
            true
        } catch (error: RuntimeException) {
            Log.e(TAG, "发送在线取链请求失败", error)
            false
        }
    }

    /** 在线流播放失败时通知 Dart 重取地址或跳下一首；返回 false 表示主界面未接收。 */
    fun onOnlinePlayError(
        index: Int,
        path: String,
        title: String,
        positionMs: Long,
        what: Int,
        extra: Int,
    ): Boolean {
        val channel = ui?.takeIf { it.attached }?.channel ?: return false
        // 通知失败只记录日志并返回 false，由服务自身决定兜底停止策略。
        return try {
            channel.invokeMethod(
                "onlinePlayError",
                mapOf(
                    "index" to index,
                    "path" to path,
                    "title" to title,
                    "positionMs" to positionMs,
                    "what" to what,
                    "extra" to extra,
                ),
            )
            true
        } catch (error: RuntimeException) {
            Log.e(TAG, "发送在线播放错误失败", error)
            false
        }
    }

    /** 向一个通道发送状态；发送失败只记日志，不打断另一个窗口。 */
    private fun sendState(channel: MethodChannel, state: Map<String, Any?>) {
        // 向某个已连接界面推送状态，单个通道异常不能影响另一个界面。
        try {
            channel.invokeMethod("state", state)
        } catch (error: RuntimeException) {
            // 单个通道发送失败不能让另一端的播放状态刷新也中断。
            Log.e(TAG, "音乐状态发送失败", error)
        }
    }

    /** 发送打开音乐页事件；失败只记日志。 */
    private fun sendOpenMusic(channel: MethodChannel) {
        // 通过主界面通道请求 Dart 导航到音乐页，失败只记录日志。
        try {
            channel.invokeMethod("openMusic", null)
        } catch (error: RuntimeException) {
            // 导航事件失败只记录，不阻断当前状态显示。
            Log.e(TAG, "打开音乐页事件发送失败", error)
        }
    }

    /** 写入新状态并把所有可见界面刷新到同一快照。 */
    private fun broadcastState(snapshot: Map<String, Any?>) {
        lastState = snapshot
        ui?.takeIf { it.attached }?.let { sendState(it.channel, snapshot) }
        overlay?.takeIf { it.ready }?.let { sendState(it.channel, snapshot) }
    }

    // ---------------- 悬浮窗控制 ----------------

    /** 主界面显示悬浮窗：先校验权限与前台资格，再启动/更新悬浮服务。 */
    private fun showOverlay(
        activity: MainActivity,
        style: String?,
        lines: Int,
        result: MethodChannel.Result,
    ) {
        // 已销毁或正在收尾的页面不能启动前台服务。
        if (activity.isFinishing || activity.isDestroyed) {
            result.error("ACTIVITY_NOT_RESUMED", "请回到应用前台后再打开悬浮窗。", null)
            return
        }
        // 未授权时直接拒绝，由界面引导用户先到系统设置开启悬浮权限。
        if (!canOverlay(activity)) {
            result.error("OVERLAY_PERMISSION_DENIED", "请先允许显示在其他应用上层。", null)
            return
        }
        // 只接受八种已知悬浮样式标识，其它样式值统一按迷你播放器处理。
        val normalized = when (style) {
            "lyrics", "transparent", "statusBar", "pill", "glass", "minimal", "vinyl" -> style
            else -> "mini"
        }
        overlayStyle = normalized
        // 行数只接受 1 或 2；其它输入按双行处理，避免窗口尺寸计算出错。
        val normalizedLines = if (lines == 1) 1 else 2
        overlayLines = normalizedLines
        val existing = overlayService
        // 悬浮服务已存在时只更新样式与尺寸，不重新启动前台服务。
        if (existing != null) {
            // 已经显示时只切换样式；服务先改窗口尺寸，悬浮引擎就绪后由 Dart 重排界面。
            existing.setStyle(normalized, normalizedLines)
            val connection = overlay
            // 引擎尚未 ready 时 ready 回复会带回最新样式，此处不提前发事件以免丢失。
            if (connection?.service === existing && connection.ready) {
                try {
                    connection.channel.invokeMethod("style", normalized)
                    // 行数与样式一起推给已就绪悬浮引擎，让它重排歌词并重新请求窗口尺寸。
                    connection.channel.invokeMethod("lines", normalizedLines)
                } catch (error: RuntimeException) {
                    // 样式或行数事件发送失败时悬浮引擎会在下次 ready 或刷新时读取最新值。
                    Log.e(TAG, "发送悬浮样式/行数事件失败", error)
                }
            }
            result.success(null)
            return
        }
        // 服务还没创建完成时只更新样式，服务创建时会读取最新值并共用一次启动。
        if (overlayStarting) {
            result.success(null)
            return
        }
        overlayStarting = true
        // 启动悬浮服务；失败时清掉启动标记，允许用户修正权限后重试。
        try {
            ContextCompat.startForegroundService(
                activity,
                Intent(activity, MusicOverlayService::class.java)
                    .setAction(MusicOverlayService.ACTION_SHOW)
                    .putExtra(MusicOverlayService.EXTRA_STYLE, normalized),
            )
            result.success(null)
        } catch (error: RuntimeException) {
            // 系统拒绝启动时解除启动标记，让用户修正权限后可以再次点击。
            overlayStarting = false
            result.error("OVERLAY_START_FAILED", "启动音乐悬浮窗失败：${error.message}", null)
        }
    }

    /** 主界面或悬浮窗关闭悬浮：只停窗口与悬浮服务，不停止音乐。 */
    private fun hideOverlay(result: MethodChannel.Result) {
        val current = overlayService
        // 服务存在时由它移除窗口并结束自身；不存在时只需确保宿主可见标记为假。
        if (current != null) {
            current.hideWindowAndStop()
        } else {
            // 还没有存活服务时直接清掉可见标记，避免界面一直显示「已显示」。
            setOverlayVisible(false)
        }
        result.success(null)
    }

    /** 当前悬浮样式；悬浮服务创建时读取最新值，防止连续切换丢样式。 */
    fun overlayStyleNow(): String = overlayStyle

    /** 当前歌词显示行数；悬浮服务创建或切换样式时读取最新值。 */
    fun overlayLinesNow(): Int = overlayLines

    /** 悬浮服务开始显示：登记服务并标记悬浮窗已启动。 */
    fun onOverlayServiceCreated(created: MusicOverlayService) {
        overlayService = created
        overlayStarting = false
        applicationContext = created.applicationContext
    }

    /** 悬浮引擎通道创建完成：接管通道并等待 Dart 报告 ready。 */
    fun registerOverlay(
        owner: MusicOverlayService,
        channel: MethodChannel,
    ) {
        // 只接受当前活跃悬浮服务的通道，迟到的旧引擎直接忽略。
        if (overlayService !== owner) return
        overlay?.channel?.setMethodCallHandler(null)
        val connection = OverlayConnection(owner, channel)
        overlay = connection
        // 每个悬浮引擎只挂一个处理器，绑定服务和连接身份防止串话。
        channel.setMethodCallHandler { call, result ->
            handleOverlayCall(owner, connection, call, result)
        }
    }

    /** 原生窗口已挂到 WindowManager：标记可见并通知主界面。 */
    fun onOverlayWindowShown(owner: MusicOverlayService) {
        // 只同步当前悬浮服务，已替换或销毁的旧服务回调忽略。
        if (overlayService !== owner) return
        setOverlayVisible(true)
    }

    /** 原生窗口已移除：标记不可见并通知主界面。 */
    fun onOverlayWindowHidden(owner: MusicOverlayService) {
        // 只同步当前悬浮服务，关闭中多次回调由 setOverlayVisible 去重。
        if (overlayService !== owner) return
        setOverlayVisible(false)
    }

    /** 悬浮服务销毁：撤销通道、清理服务引用并通知主界面。 */
    fun onOverlayServiceDestroyed(owner: MusicOverlayService) {
        // 只有仍登记该服务的连接才需要撤销，避免误清后来启动的新服务。
        if (overlay?.service === owner) {
            overlay?.channel?.setMethodCallHandler(null)
            overlay = null
        }
        // 只有仍登记该服务时才清引用，旧服务迟到的销毁不能清掉新服务。
        if (overlayService === owner) overlayService = null
        overlayStarting = false
        setOverlayVisible(false)
    }

    /** 悬浮服务失败：通知主界面显示原因，随后由服务自身关闭窗口。 */
    fun onOverlayServiceFailure(owner: MusicOverlayService, message: String) {
        // 旧服务迟到的失败不再打扰用户，当前界面已经切换到新服务。
        if (overlayService !== owner) return
        onPlaybackWarning(message)
    }

    /** 处理悬浮引擎调用：ready、播放命令、窗口尺寸、关闭与打开应用；窗口拖动由原生容器直接处理。 */
    private fun handleOverlayCall(
        owner: MusicOverlayService,
        connection: OverlayConnection,
        call: MethodCall,
        result: MethodChannel.Result,
    ) {
        // 旧引擎销毁后残余调用直接拒绝，避免操作已结束的悬浮窗。
        if (overlay !== connection || overlayService !== owner) {
            result.error("OVERLAY_DETACHED", "悬浮窗连接已失效。", null)
            return
        }
        when (call.method) {
            // ready：Dart 界面和通道处理器都装好后才标记可推送状态。
            "ready" -> {
                connection.ready = true
                // ready 回复一并带回样式、歌词行数、最近状态、参数配置与屏幕度量，保证首帧布局一次到位。
                result.success(
                    mapOf(
                        "style" to overlayStyle,
                        "lines" to overlayLines,
                        "state" to lastState,
                        "config" to overlayConfig,
                        "metrics" to owner.overlayMetricsMap(),
                    ),
                )
            }
            // command：悬浮窗按钮直接控制同一个原生播放服务。
            "command" -> {
                val arguments = call.arguments as? Map<*, *>
                // 参数不是 Map 时拒绝，避免把错误结构传到播放服务。
                if (arguments == null) {
                    result.error("INVALID_ARGUMENTS", "command 参数必须是 Map。", null)
                    return
                }
                val current = service
                // 播放服务未启动时没有可控制对象，返回可读错误由悬浮窗显示。
                if (current == null) {
                    result.error("MUSIC_NOT_RUNNING", "音乐播放服务未在运行。", null)
                    return
                }
                // 转发悬浮窗按钮命令并返回快照，失败只把原因回传悬浮界面。
                try {
                    current.command(arguments)
                    result.success(currentSnapshot())
                } catch (error: RuntimeException) {
                    // 单次播放命令失败回传悬浮窗，不会结束悬浮服务。
                    result.error("MUSIC_COMMAND_FAILED", "音乐播放操作失败：${error.message}", null)
                }
            }
            // resize：悬浮 Dart 在首帧和样式切换后请求窗口逻辑像素尺寸。
            "resize" -> {
                val args = call.arguments as? Map<*, *>
                val width = (args?.get("width") as? Number)?.toFloat()
                val height = (args?.get("height") as? Number)?.toFloat()
                val x = (args?.get("x") as? Number)?.toFloat()
                val y = (args?.get("y") as? Number)?.toFloat()
                // 缺失或非正的宽高无法用于布局，直接报参数错误。
                if (width == null || height == null || width <= 0f || height <= 0f) {
                    result.error("INVALID_SIZE", "悬浮窗尺寸无效。", null)
                    return
                }
                // 让悬浮服务按逻辑尺寸（及可选左上角坐标）更新原生窗口；失败时由 catch 转成可读错误。
                try {
                    owner.resizeWindow(width, height, x, y)
                    result.success(null)
                } catch (error: RuntimeException) {
                    // 窗口已关闭或系统拒绝更新时把原因带给悬浮界面显示。
                    result.error("OVERLAY_RESIZE_FAILED", "调整悬浮窗失败：${error.message}", null)
                }
            }
            // setOverlayInteraction：悬浮 Dart 告知是否锁定拖动及顶部可拖动区域的最大高度（排除控制面板）。
            "setOverlayInteraction" -> {
                val args = call.arguments as? Map<*, *>
                val locked = args?.get("locked") as? Boolean ?: false
                val dragBottom = (args?.get("dragBottom") as? Number)?.toFloat()
                owner.setOverlayInteraction(locked, dragBottom)
                result.success(null)
            }
            // updateOverlayConfig：悬浮控制台里改了字号/颜色/锁定，更新快照并转发给主界面落库。
            "updateOverlayConfig" -> {
                val args = call.arguments as? Map<*, *>
                val parsed = HashMap<String, Any?>()
                if (args != null) {
                    for ((k, v) in args) {
                        if (k is String) parsed[k] = v
                    }
                }
                overlayConfig = parsed
                val mainUi = ui
                if (mainUi != null && mainUi.attached) {
                    try {
                        mainUi.channel.invokeMethod("overlayConfig", overlayConfig)
                    } catch (error: RuntimeException) {
                        Log.e(TAG, "回传悬浮配置给主界面失败", error)
                    }
                }
                result.success(null)
            }
            // hideOverlay：与主界面关闭共用同一条流程。
            "hideOverlay" -> hideOverlay(result)
            // openApp：悬浮窗封面/文字点击后回主应用音乐页。
            "openApp" -> openApp(result)
            // 未知方法明确返回未实现，便于定位协议不一致。
            else -> result.notImplemented()
        }
    }

    /** 只修改可见标记；值没变时不重复通知主界面。 */
    private fun setOverlayVisible(visible: Boolean) {
        // 重复的显示/隐藏回调不重复发送通道事件。
        if (overlayVisible == visible) return
        overlayVisible = visible
        // 仅向主界面发送可见状态变化，发送失败不影响原生悬浮服务本身。
        try {
            // 主界面尚未 attach 时无需发送，attach 会直接返回当前可见标记。
            ui?.takeIf { it.attached }?.channel?.invokeMethod("overlayChanged", visible)
        } catch (error: RuntimeException) {
            // 通知失败只记日志，悬浮服务本身的状态仍保持一致。
            Log.e(TAG, "悬浮状态发送失败", error)
        }
    }

    // ---------------- 权限 ----------------

    /** 悬浮权限：旧系统无需单独授权，新系统只读真实授权结果。 */
    fun canOverlay(context: Context): Boolean =
        Build.VERSION.SDK_INT < Build.VERSION_CODES.M || Settings.canDrawOverlays(context)

    /** 打开系统悬浮窗授权页；返回后由 Dart 重新查询授权，不把打开页面当授权成功。 */
    private fun requestOverlayPermission(result: MethodChannel.Result) {
        val activity = currentResumedActivity()
        // 只有真实处于前台的窗口才能拉起系统设置页。
        if (activity == null) {
            result.error("ACTIVITY_NOT_RESUMED", "请回到应用前台后再打开悬浮窗权限设置。", null)
            return
        }
        // Android 6 以前没有窗口悬浮授权概念，直接说明无需该设置页。
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) {
            result.error("OVERLAY_PERMISSION_UNSUPPORTED", "此系统没有单独的悬浮窗授权页面。", null)
            return
        }
        // 由真实 resumed 的 Activity 打开系统授权页，后面分别处理找不到页面与权限拒绝。
        try {
            activity.startActivity(
                Intent(
                    Settings.ACTION_MANAGE_OVERLAY_PERMISSION,
                    Uri.parse("package:${activity.packageName}"),
                ),
            )
            result.success(null)
        } catch (error: ActivityNotFoundException) {
            // 个别精简系统删掉了悬浮设置页，给用户明确说明而不是崩溃。
            result.error("OVERLAY_SETTINGS_UNAVAILABLE", "系统没有可用的悬浮窗权限设置页面。", error.message)
        } catch (error: SecurityException) {
            // 系统限制当前应用打开该设置页时返回权限错误。
            result.error("OVERLAY_SETTINGS_DENIED", "系统拒绝打开悬浮窗权限设置。", error.message)
        } catch (error: RuntimeException) {
            // 其它窗口启动异常统一报错，不影响页面其余功能与后台播放。
            result.error("OVERLAY_SETTINGS_FAILED", "打开悬浮窗权限设置失败。", error.message)
        }
    }

    /** 通知权限：Android 13 起检查运行时权限，同时确认应用通知总开关没有关闭。 */
    fun canNotify(context: Context): Boolean {
        val permitted = Build.VERSION.SDK_INT < 33 ||
            ContextCompat.checkSelfPermission(
                context,
                Manifest.permission.POST_NOTIFICATIONS,
            ) == PackageManager.PERMISSION_GRANTED
        return permitted && NotificationManagerCompat.from(context).areNotificationsEnabled()
    }

    /** 请求通知权限；Android 13 以下或已允许时直接返回当前结果。 */
    private fun requestNotifications(
        activity: MainActivity,
        result: MethodChannel.Result,
    ) {
        // Activity 正在结束或销毁时无法弹系统授权框，直接返回未允许。
        if (activity.isFinishing || activity.isDestroyed) {
            result.success(false)
            return
        }
        // Android 13 以下没有运行时通知权限，或已经允许时直接返回当前真实状态。
        if (Build.VERSION.SDK_INT < 33 || canNotify(activity)) {
            result.success(canNotify(activity))
            return
        }
        // 系统授权框是异步结果，这里只负责发起请求并先回复当前状态。
        try {
            ActivityCompat.requestPermissions(
                activity,
                arrayOf(Manifest.permission.POST_NOTIFICATIONS),
                NOTIFICATION_REQUEST_CODE,
            )
            // 授权框是异步结果；先返回当前状态，媒体通知能否出现由系统决定。
            result.success(false)
        } catch (error: RuntimeException) {
            // 系统拒绝弹授权框时把原因返回页面，播放本身不会被阻断。
            result.error("NOTIFICATION_REQUEST_FAILED", "请求通知权限失败：${error.message}", null)
        }
    }

    /** 取当前可用的 resumed Activity；已销毁或正在收尾的返回 null。 */
    private fun currentResumedActivity(): MainActivity? =
        resumedActivity?.get()?.takeUnless { it.isFinishing || it.isDestroyed }

    // ---------------- 元数据与封面读取 ----------------

    /** 在后台线程读取音频标签、时长和封面，完成后切回主线程回复。 */
    private fun inspectFile(path: String?, result: MethodChannel.Result) {
        // 空路径没有可读取的文件，直接返回参数错误。
        if (path.isNullOrBlank()) {
            result.error("INVALID_PATH", "缺少音频文件路径。", null)
            return
        }
        // 媒体检索器可能耗时，放到临时后台线程读取，避免卡住主界面。
        Thread {
            // 在后台线程读取标签与封面，异常只转换成错误字段，不让线程崩溃。
            val reply: Map<String, Any?> = try {
                inspect(path)
            } catch (error: Exception) {
                // 读取异常转换成可读错误字段，由 Dart 决定是否用文件名兜底。
                mapOf("error" to (error.message ?: "读取音频信息失败"))
            }
            // 统一回主线程交付结果，满足 MethodChannel 的线程约定。
            handler.post { result.success(reply) }
        }.start()
    }

    /** 用系统 MediaMetadataRetriever 读取标签；不支持的格式返回空标签而不是抛给 Dart。 */
    private fun inspect(path: String): Map<String, Any?> {
        val retriever = MediaMetadataRetriever()
        // 无论读取成功与否都要释放检索器，避免文件句柄泄漏。
        try {
            retriever.setDataSource(path)
            val title = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_TITLE)?.trim().orEmpty()
            val artist = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_ARTIST)?.trim().orEmpty()
            val album = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_ALBUM)?.trim().orEmpty()
            val duration = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)
                ?.toLongOrNull() ?: 0L
            val picture = retriever.embeddedPicture
            // 封面写入私有 files 目录，不依赖 cache 被清；失败只表示没有封面。
            val coverPath = if (picture != null && picture.isNotEmpty()) {
                runCatching { saveCover(path, picture) }.getOrNull()
            } else {
                // 没有内嵌封面或字节为空时保持无封面，不创建空缓存文件。
                null
            }
            return mapOf(
                "title" to title,
                "artist" to artist,
                "album" to album,
                "durationMs" to duration,
                "coverPath" to coverPath,
            )
        } finally {
            // 释放失败不影响已经读出的标签，用 runCatching 吞掉即可。
            runCatching { retriever.release() }
        }
    }

    /** 把内嵌封面写到私有目录；文件名由路径、大小和修改时间哈希得到，重复导入可复用。 */
    private fun saveCover(path: String, bytes: ByteArray): String? {
        val context = applicationContext ?: return null
        val directory = File(context.filesDir, "music_covers")
        // 目录尚不存在时尝试创建；创建失败表示无法缓存封面，不阻断导入。
        if (!directory.exists() && !directory.mkdirs()) return null
        val source = File(path)
        val seed = "$path:${source.length()}:${source.lastModified()}"
        val digest = MessageDigest.getInstance("SHA-256").digest(seed.toByteArray())
        val name = digest.joinToString("") { "%02x".format(it) } + ".img"
        val target = File(directory, name)
        // 同一源文件已缓存过非空封面时直接复用，不重复写盘。
        if (!target.exists() || target.length() == 0L) target.writeBytes(bytes)
        // 只保存能解码的图片，避免坏封面让后续每次列表都尝试读取。
        if (BitmapFactory.decodeFile(target.absolutePath) == null) {
            target.delete()
            return null
        }
        return target.absolutePath
    }

    // ---------------- 打开主应用 ----------------

    /** 把主应用带到前台并请求进入音乐页；从通知或悬浮窗调用。 */
    private fun openApp(result: MethodChannel.Result? = null) {
        val context: Context? = applicationContext ?: ui?.owner ?: overlayService
        // 还没有任何可用上下文时不能启动 Activity，返回可读错误。
        if (context == null) {
            result?.error("CONTEXT_MISSING", "应用上下文尚未准备好。", null)
            return
        }
        // 通过新任务或复用已有任务把主界面带回前台，并附带打开音乐页标记。
        try {
            val intent = Intent(context, MainActivity::class.java).apply {
                addFlags(
                    Intent.FLAG_ACTIVITY_NEW_TASK or
                        Intent.FLAG_ACTIVITY_CLEAR_TOP or
                        Intent.FLAG_ACTIVITY_SINGLE_TOP,
                )
                putExtra(EXTRA_OPEN_MUSIC, true)
            }
            context.startActivity(intent)
            result?.success(null)
        } catch (error: RuntimeException) {
            // 系统限制后台启动 Activity 时把错误回传悬浮界面，不中断播放。
            result?.error("OPEN_APP_FAILED", "打开应用失败：${error.message}", null)
        }
    }
}
