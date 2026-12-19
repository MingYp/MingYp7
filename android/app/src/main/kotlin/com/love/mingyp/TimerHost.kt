package com.love.mingyp

import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.util.Log
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.lang.ref.WeakReference
import java.util.ArrayDeque

/**
 * 职责：进程内共享的计时宿主，只管理引擎、通道和 Android 窗口状态，不解释任何计时业务字段。
 * 对外入口：MainActivity 的 timer_ui、独立引擎的 timer_backend，以及 TimerOverlayService 生命周期。
 * 取舍：后台引擎在第一次 command 创建；隐藏浮窗或主 UI 销毁都不销毁它，进程死亡不承诺恢复。
 */
internal object TimerHost {
    // ---------------- 固定协议与进程内宿主状态 ----------------

    const val UI_CHANNEL = "com.love.mingyp/timer_ui"
    const val BACKEND_CHANNEL = "com.love.mingyp/timer_backend"
    const val EXTRA_OPEN_TIMER = "openTimer"
    private const val ENGINE_CACHE_ID = "com.love.mingyp.timer_backend_engine"
    private const val TAG = "MingYpTimerHost"
    private const val READY_TIMEOUT_MS = 20_000L
    private const val COMMAND_TIMEOUT_MS = 30_000L
    private const val OVERLAY_TIMEOUT_MS = 10_000L

    // 所有通道和 Service 回调都在主线程汇合，避免两套 Activity 生命周期抢走共享引擎。
    private val handler = Handler(Looper.getMainLooper())
    private var applicationContext: Context? = null
    private var ui: UiConnection? = null
    private var resumedActivity: WeakReference<MainActivity>? = null
    private var pendingOpenTimer = false
    private var lastSnapshot: Map<*, *>? = null
    private var backendEngine: FlutterEngine? = null
    private var backendChannel: MethodChannel? = null
    private var backendReady = false
    private var readyTimeout: Runnable? = null
    private val pendingCommands = ArrayDeque<PendingCommand>()

    // 这里只保留容器是否可见及异步启动请求，不保存剩余时间、圈数或秒表累计值。
    private var overlayService: TimerOverlayService? = null
    private var overlayVisible = false
    private var nextOverlayRequest = 0L
    private var pendingShow: OverlayRequest? = null
    private val pendingHide = mutableListOf<BoundedResult>()

    /** 诊断只返回宿主真假和排队数，不泄露计时名称、时间值或完整后台快照。 */
    fun diagnostics(): Map<String, Any?> = mapOf(
        "engine" to (backendEngine != null), "ready" to backendReady,
        "overlay" to overlayVisible, "pending" to pendingCommands.size,
        "stopwatchRunning" to ((lastSnapshot?.get("stopwatch") as? Map<*, *>)?.get("running") == true),
    )

    private class UiConnection(val owner: MainActivity, val channel: MethodChannel) {
        var attached = false
    }

    private class PendingCommand(val arguments: Map<*, *>, val result: BoundedResult)
    private class OverlayRequest(val id: Long, val results: MutableList<BoundedResult>)

    // ---------------- 主 UI 连接：attach 不触发后台初始化 ----------------

    /** 只登记主 UI 的消息入口，业务引擎必须等第一次 command 才创建以免冷启动重复初始化。 */
    fun registerUi(activity: MainActivity, channel: MethodChannel) {
        applicationContext = activity.applicationContext
        ui?.channel?.setMethodCallHandler(null)
        val connection = UiConnection(activity, channel)
        ui = connection
        channel.setMethodCallHandler { call, result -> handleUiCall(connection, call, result) }
    }

    /** 只注销指定 Activity 自己的通道，旧页面销毁不能覆盖新页面的连接或共享后台引擎。 */
    fun unregisterUi(activity: MainActivity, channel: MethodChannel) {
        channel.setMethodCallHandler(null)
        if (ui?.owner === activity && ui?.channel === channel) ui = null
    }

    /** 跟踪真正 resumed 的主界面，后台引擎不能凭悬浮权限自行绕过新版本前台服务启动限制。 */
    fun setResumedActivity(activity: MainActivity, resumed: Boolean) {
        if (resumed) {
            resumedActivity = WeakReference(activity)
        } else if (resumedActivity?.get() === activity) {
            resumedActivity = null
        }
    }

    /** 先缓存入口标记，确保从通知/浮窗回应用时 Dart 尚未 attach 也不会丢失导航意图。 */
    fun cacheOpenTimerRequest() {
        pendingOpenTimer = true
    }

    /** 已 attach 才发送无参 openTimer；未 attach 的请求由 attach 响应一次性取走。 */
    fun deliverOpenTimerIfAttached() {
        val connection = ui ?: return
        if (!connection.attached || !pendingOpenTimer) return
        pendingOpenTimer = false
        connection.channel.invokeMethod("openTimer", null)
    }

    private fun handleUiCall(connection: UiConnection, call: MethodCall, result: MethodChannel.Result) {
        if (ui !== connection) {
            result.error("UI_DETACHED", "主界面连接已经失效，请重新连接计时宿主。", null)
            return
        }
        when (call.method) {
            "attach" -> {
                connection.attached = true
                val openTimer = pendingOpenTimer
                pendingOpenTimer = false
                result.success(mapOf("openTimer" to openTimer))
                // 先完成 attach，再补送原样缓存的快照；不为了拿状态偷偷启动后台引擎。
                handler.post {
                    if (ui === connection && connection.attached) {
                        lastSnapshot?.let { connection.channel.invokeMethod("stateChanged", it) }
                    }
                }
            }
            "canOverlay" -> result.success(canOverlay(connection.owner))
            "requestOverlayPermission" -> requestOverlayPermission(result)
            "command" -> {
                val arguments = call.arguments as? Map<*, *>
                if (arguments == null) {
                    result.error("INVALID_ARGUMENTS", "command 参数必须是 Map。", null)
                    return
                }
                val bounded = BoundedResult(
                    result,
                    COMMAND_TIMEOUT_MS,
                    "BACKEND_COMMAND_TIMEOUT",
                    "后台计时未及时应答；操作可能已执行，请重新读取状态。",
                    requireSnapshot = true,
                )
                // 仅排队/中继同一个 Map，op、计时 ID、时间和业务状态全部交给 Dart 解释。
                pendingCommands.addLast(PendingCommand(arguments, bounded))
                if (backendReady) flushCommands() else ensureBackend(connection.owner.applicationContext)
            }
            else -> result.notImplemented()
        }
    }

    private fun requestOverlayPermission(result: MethodChannel.Result) {
        val activity = currentResumedActivity()
        if (activity == null) {
            result.error("ACTIVITY_NOT_RESUMED", "请回到应用前台后再打开悬浮窗权限设置。", null)
            return
        }
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) {
            result.error("OVERLAY_PERMISSION_UNSUPPORTED", "此系统没有单独的悬浮窗授权页面。", null)
            return
        }
        try {
            // 只打开系统设置，不把打开页面误报成授权成功；返回后由 Dart 再调用 canOverlay。
            activity.startActivity(
                Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION, Uri.parse("package:${activity.packageName}")),
            )
            result.success(null)
        } catch (error: ActivityNotFoundException) {
            result.error("OVERLAY_SETTINGS_UNAVAILABLE", "系统没有可用的悬浮窗权限设置页面。", error.message)
        } catch (error: SecurityException) {
            result.error("OVERLAY_SETTINGS_DENIED", "系统拒绝打开悬浮窗权限设置。", error.message)
        } catch (error: RuntimeException) {
            result.error("OVERLAY_SETTINGS_FAILED", "打开悬浮窗权限设置失败。", error.message)
        }
    }

    /** 兼容旧系统的安装期权限，同时在新系统只读取真实授权，不代替用户授予。 */
    fun canOverlay(context: Context): Boolean =
        Build.VERSION.SDK_INT < Build.VERSION_CODES.M || Settings.canDrawOverlays(context)

    private fun currentResumedActivity(): MainActivity? =
        resumedActivity?.get()?.takeUnless { it.isFinishing || it.isDestroyed }

    // ---------------- 独立后台引擎：ready 前排队，失败和超时有明确答复 ----------------

    private fun ensureBackend(context: Context) {
        if (backendEngine != null) return
        applicationContext = context.applicationContext
        try {
            val loader = FlutterInjector.instance().flutterLoader()
            loader.startInitialization(context.applicationContext)
            loader.ensureInitializationComplete(context.applicationContext, null)
            val engine = FlutterEngine(context.applicationContext)
            backendEngine = engine
            FlutterEngineCache.getInstance().put(ENGINE_CACHE_ID, engine)
            val channel = MethodChannel(engine.dartExecutor.binaryMessenger, BACKEND_CHANNEL)
            backendChannel = channel
            // 必须先装唯一 handler 再运行 Dart；ready 前后均不覆盖它，避免丢失握手或 publish。
            channel.setMethodCallHandler { call, result -> handleBackendCall(engine, call, result) }
            val timeout = Runnable {
                if (backendEngine === engine && !backendReady) {
                    failBackendStartup(TimerHostError("BACKEND_READY_TIMEOUT", "后台计时引擎启动超时，未收到 ready。"))
                }
            }
            readyTimeout = timeout
            handler.postDelayed(timeout, READY_TIMEOUT_MS)
            engine.dartExecutor.executeDartEntrypoint(
                DartExecutor.DartEntrypoint(loader.findAppBundlePath(), "timerServiceMain"),
            )
        } catch (error: Throwable) {
            // 构造/JNI/入口失败也要结束队列；只销毁从未 ready 的失败引擎，不影响已运行的计时。
            failBackendStartup(TimerHostError("BACKEND_START_FAILED", "后台计时引擎启动失败。", error.message))
        }
    }

    private fun handleBackendCall(engine: FlutterEngine, call: MethodCall, result: MethodChannel.Result) {
        if (backendEngine !== engine) {
            result.error("BACKEND_DETACHED", "后台引擎连接已经失效。", null)
            return
        }
        when (call.method) {
            "ready" -> {
                backendReady = true
                readyTimeout?.let { handler.removeCallbacks(it) }
                readyTimeout = null
                result.success(null)
                // Dart 必须先安装接收 command 的 handler 再 ready；先同步容器状态，再按顺序发命令。
                notifyOverlayChanged(overlayVisible)
                flushCommands()
            }
            "publish" -> {
                val snapshot = call.arguments as? Map<*, *>
                if (snapshot == null) {
                    result.error("INVALID_SNAPSHOT", "publish 参数必须是 Dart 生成的 snapshot Map。", null)
                } else {
                    lastSnapshot = snapshot
                    ui?.takeIf { it.attached }?.channel?.invokeMethod("stateChanged", snapshot)
                    result.success(null)
                }
            }
            "showOverlay" -> showOverlay(result)
            "hideOverlay" -> hideOverlay(result)
            "openApp" -> openApp(result)
            else -> result.notImplemented()
        }
    }

    private fun flushCommands() {
        val channel = backendChannel ?: return
        if (!backendReady) return
        while (pendingCommands.isNotEmpty()) {
            val command = pendingCommands.removeFirst()
            if (command.result.completed) continue
            try {
                channel.invokeMethod("command", command.arguments, command.result)
            } catch (error: RuntimeException) {
                command.result.error("BACKEND_SEND_FAILED", "向后台计时引擎发送命令失败。", error.message)
            }
        }
    }

    private fun failBackendStartup(error: TimerHostError) {
        readyTimeout?.let { handler.removeCallbacks(it) }
        readyTimeout = null
        val failedEngine = backendEngine
        backendReady = false
        backendEngine = null
        backendChannel?.setMethodCallHandler(null)
        backendChannel = null
        if (FlutterEngineCache.getInstance().get(ENGINE_CACHE_ID) === failedEngine) {
            FlutterEngineCache.getInstance().remove(ENGINE_CACHE_ID)
        }
        try {
            failedEngine?.destroy()
        } catch (cleanupError: Throwable) {
            Log.e(TAG, "回收未启动成功的计时引擎失败", cleanupError)
        }
        while (pendingCommands.isNotEmpty()) error.reply(pendingCommands.removeFirst().result)
    }

    /** Service 只能取已经 ready 的共享引擎，显示/重显窗口绝不重新创建 Dart 控制器。 */
    fun readyEngine(): FlutterEngine? = backendEngine?.takeIf { backendReady }

    // ---------------- 悬浮服务启动/隐藏：只在真实生命周期完成后应答 ----------------

    private fun showOverlay(result: MethodChannel.Result) {
        val context = applicationContext
        if (context == null || readyEngine() == null) {
            TimerHostError("BACKEND_NOT_READY", "后台计时引擎尚未准备好。", overlayDetails()).reply(result)
            return
        }
        if (!canOverlay(context)) {
            TimerHostError("OVERLAY_PERMISSION_DENIED", "未获得系统悬浮窗权限，请先在应用中授权。", overlayDetails()).reply(result)
            return
        }
        val activity = currentResumedActivity()
        if (activity == null) {
            // Android 15+ 不能把“持有悬浮权限”当作后台新启 FGS 的通行证，必须由可见主界面点击。
            TimerHostError("APP_NOT_FOREGROUND", "请回到应用前台点击显示计时浮窗。", overlayDetails()).reply(result)
            return
        }
        if (overlayService?.isStopping == true || pendingHide.isNotEmpty()) {
            TimerHostError("OVERLAY_BUSY", "悬浮窗正在关闭，请稍后再显示。", overlayDetails()).reply(result)
            return
        }
        val requestId = pendingShow?.id ?: ++nextOverlayRequest
        val bounded = BoundedResult(
            result,
            OVERLAY_TIMEOUT_MS,
            "OVERLAY_SHOW_TIMEOUT",
            "悬浮窗启动或挂载超时，已取消显示请求。",
            onTimeout = { cancelTimedOutShow(requestId) },
        )
        pendingShow?.let {
            it.results.add(bounded)
            return
        }
        pendingShow = OverlayRequest(requestId, mutableListOf(bounded))
        val service = overlayService
        if (service != null) {
            // 已有 Service 只挂载/更新自己的单个窗口，不重建引擎，也不再启动另一个前台服务。
            startWindowForRequest(service, requestId)
            return
        }
        try {
            val intent = Intent(activity, TimerOverlayService::class.java)
                .setAction(TimerOverlayService.ACTION_SHOW)
                .putExtra(TimerOverlayService.EXTRA_REQUEST_ID, requestId)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) activity.startForegroundService(intent)
            else activity.startService(intent)
        } catch (error: SecurityException) {
            finishShow(requestId, TimerHostError("OVERLAY_SERVICE_DENIED", "系统拒绝启动计时悬浮服务。", error.message))
        } catch (error: RuntimeException) {
            finishShow(requestId, TimerHostError("OVERLAY_SERVICE_START_FAILED", "计时悬浮服务启动失败，请在前台重试。", error.message))
        }
    }

    /** Service 创建后登记实例；正常隐藏直到 onDestroy 才解除，防止关闭期间出现第二个窗口。 */
    fun onOverlayServiceCreated(service: TimerOverlayService) {
        overlayService = service
    }

    /** 校验异步启动标识，已超时或被 hide 取消的迟到 Intent 只能清理，不能重新显示窗口。 */
    fun onOverlayServiceStart(service: TimerOverlayService, requestId: Long) {
        if (pendingShow?.id != requestId) {
            service.hideWindowAndStop { finishHides(it) }
            return
        }
        startWindowForRequest(service, requestId)
    }

    private fun startWindowForRequest(service: TimerOverlayService, requestId: Long) {
        service.showWindow(requestId) { error -> finishShow(requestId, error) }
    }

    /** 挂载监听用请求标识判断是否仍被用户需要，避免“启动后立刻关闭”的竞态误报可见。 */
    fun isOverlayRequestActive(requestId: Long): Boolean = pendingShow?.id == requestId

    private fun finishShow(requestId: Long, error: TimerHostError?) {
        val request = pendingShow?.takeIf { it.id == requestId } ?: return
        pendingShow = null
        request.results.forEach { if (error == null) it.success(null) else error.reply(it) }
    }

    private fun cancelTimedOutShow(requestId: Long) {
        if (pendingShow?.id != requestId) return
        finishShow(requestId, TimerHostError("OVERLAY_SHOW_TIMEOUT", "悬浮窗未及时挂载，已取消显示请求。", overlayDetails()))
        overlayService?.hideWindowAndStop { finishHides(it) } ?: stopUnattachedService()
    }

    private fun cancelShow() {
        pendingShow?.id?.let {
            finishShow(it, TimerHostError("OVERLAY_SHOW_CANCELLED", "显示请求已被隐藏浮窗操作取消。", overlayDetails()))
        }
    }

    private fun hideOverlay(result: MethodChannel.Result) {
        val bounded = BoundedResult(
            result,
            OVERLAY_TIMEOUT_MS,
            "OVERLAY_HIDE_TIMEOUT",
            "悬浮服务未及时完成关闭；窗口状态以 overlayChanged 为准。",
            // 超时任务不能残留为“仍在关闭”，否则后续 show 会永久返回 BUSY。
            onTimeout = { pendingHide.removeAll { it.completed } },
        )
        pendingHide.add(bounded)
        val wasStarting = pendingShow != null
        cancelShow()
        val service = overlayService
        if (service != null) {
            service.hideWindowAndStop { finishHides(it) }
        } else if (wasStarting) {
            // startForegroundService 的回调可能尚未到达，取消启动并等待实际 onDestroy 或明确错误。
            try {
                val stopped = applicationContext?.stopService(Intent(applicationContext, TimerOverlayService::class.java)) == true
                notifyOverlayChanged(false)
                if (!stopped) finishHides(null)
            } catch (error: RuntimeException) {
                finishHides(TimerHostError("OVERLAY_STOP_FAILED", "停止尚未挂载的悬浮服务失败。", error.message))
            }
        } else {
            notifyOverlayChanged(false)
            finishHides(null)
        }
    }

    private fun stopUnattachedService() {
        try {
            applicationContext?.let { it.stopService(Intent(it, TimerOverlayService::class.java)) }
        } catch (error: RuntimeException) {
            Log.e(TAG, "取消迟到的悬浮服务启动失败", error)
        }
        notifyOverlayChanged(false)
    }

    private fun finishHides(error: TimerHostError?) {
        val results = pendingHide.toList()
        pendingHide.clear()
        results.forEach { if (error == null) it.success(null) else error.reply(it) }
    }

    /** 通知关闭动作只隐藏容器；容器状态通知 Dart 后由 Dart publish，不取消任何计时。 */
    fun hideFromNotification(service: TimerOverlayService) {
        cancelShow()
        service.hideWindowAndStop { error ->
            if (error != null) Log.e(TAG, "通知关闭计时浮窗失败：${error.message}")
            finishHides(error)
        }
    }

    /** 权限撤回、挂载异常等生命周期错误传回还在等待的调用者，不能把拒绝当作显示成功。 */
    fun onOverlayServiceFailure(service: TimerOverlayService, error: TimerHostError) {
        if (overlayService !== service) return
        pendingShow?.id?.let { finishShow(it, error) }
        finishHides(error)
    }

    /** Service 销毁只解除宿主引用并同步不可见；共享引擎与 Dart 计时控制器继续保留。 */
    fun onOverlayServiceDestroyed(service: TimerOverlayService, error: TimerHostError?) {
        if (overlayService !== service) return
        overlayService = null
        notifyOverlayChanged(false)
        pendingShow?.id?.let {
            finishShow(it, error ?: TimerHostError("OVERLAY_SERVICE_DESTROYED", "悬浮服务在窗口显示前已结束。", overlayDetails()))
        }
        finishHides(error)
    }

    /** 只同步实际容器可见性，Dart 自行处理后 publish；原生不改动 snapshot 中的业务字段。 */
    fun notifyOverlayChanged(visible: Boolean) {
        overlayVisible = visible
        if (backendReady) backendChannel?.invokeMethod("overlayChanged", visible)
    }

    private fun overlayDetails(): Map<String, Boolean> = mapOf("visible" to overlayVisible)

    // ---------------- 回应用：先缓存标记再启动，复用已有 MainActivity ----------------

    private fun openApp(result: MethodChannel.Result) {
        val context = applicationContext
        if (context == null) {
            result.error("APP_CONTEXT_UNAVAILABLE", "应用宿主尚未初始化，无法打开主界面。", null)
            return
        }
        val previousPending = pendingOpenTimer
        cacheOpenTimerRequest()
        try {
            context.startActivity(
                Intent(context, MainActivity::class.java)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP)
                    .putExtra(EXTRA_OPEN_TIMER, true),
            )
            result.success(null)
        } catch (error: RuntimeException) {
            pendingOpenTimer = previousPending
            result.error("OPEN_APP_FAILED", "打开应用计时页面失败。", error.message)
        }
    }

    // ---------------- 有界结果：启动/命令/窗口不能永久挂起 Flutter Future ----------------

    private class BoundedResult(
        private val delegate: MethodChannel.Result,
        timeoutMs: Long,
        timeoutCode: String,
        timeoutMessage: String,
        private val requireSnapshot: Boolean = false,
        private val onTimeout: () -> Unit = {},
    ) : MethodChannel.Result {
        var completed = false
            private set
        private val timeout = Runnable {
            error(timeoutCode, timeoutMessage, null)
            onTimeout()
        }

        init {
            handler.postDelayed(timeout, timeoutMs)
        }

        override fun success(result: Any?) {
            if (completed) return
            if (requireSnapshot && result !is Map<*, *>) {
                error("INVALID_SNAPSHOT", "后台 command 未返回 snapshot Map。", null)
                return
            }
            complete()
            delegate.success(result)
        }

        /** 失败只给诊断留下固定代码；原错误仍原样交回对应功能界面处理。 */
        override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
            // 迟到结果不得重复回复或重复记录同一次失败。
            if (completed) return
            complete()
            AppDiagnosticLog.record(applicationContext, "timer", "COMMAND_FAILED")
            delegate.error(errorCode, errorMessage, errorDetails)
        }

        override fun notImplemented() {
            if (completed) return
            complete()
            delegate.notImplemented()
        }

        private fun complete() {
            // 超时后的迟到回调只能被忽略，不能对同一个 Dart Future 再答复一次。
            completed = true
            handler.removeCallbacks(timeout)
        }
    }
}

/** 做什么：统一宿主错误回复；为什么：异步 Service/JNI 失败必须保留错误码和中文原因供 Dart 显示。 */
internal data class TimerHostError(val code: String, val message: String, val details: Any? = null) {
    fun reply(result: MethodChannel.Result) = result.error(code, message, details)
}
