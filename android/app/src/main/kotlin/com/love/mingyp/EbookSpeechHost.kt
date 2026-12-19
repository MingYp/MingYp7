/*
 * 职责：离线朗读的独立 FlutterEngine、主 UI 连接、前台服务资格和原始消息中继。
 * 对外入口：MainActivity 的 ebook_speech_ui、独立引擎的 ebook_speech_backend、专属 service/receiver。
 * 取舍：仅镜像 Dart 快照，不拆正文、不算章节、不读写 SQLite；不复用 Timer/Alarm worker。
 *       attach/voices 不开 FGS；新 start 必须真实 resumed 且已通知授权，已有通知控制可锁屏执行。
 */
package com.love.mingyp

import android.Manifest
import android.app.KeyguardManager
import android.app.NotificationManager
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.lang.ref.WeakReference
import java.util.ArrayDeque

/** 进程内独立宿主，进程死亡不恢复旧引擎、旧会话或旧声音。 */
internal object EbookSpeechHost {
    const val UI_CHANNEL = "com.love.mingyp/ebook_speech_ui"
    const val BACKEND_CHANNEL = "com.love.mingyp/ebook_speech_backend"
    const val EXTRA_OPEN_BOOK = "ebookSpeechOpenBook"
    const val NOTIFICATION_ID = 42001
    const val NOTIFICATION_CHANNEL = "ebook_speech_playback"
    private const val TAG = "MingYpEbookSpeechHost"
    private const val READY_TIMEOUT_MS = 20_000L
    private const val COMMAND_TIMEOUT_MS = 40_000L
    private const val PLATFORM_TIMEOUT_MS = 12_000L
    private const val CLEANUP_TIMEOUT_MS = 35_000L
    private const val MAX_PENDING_COMMANDS = 32

    // ---------------- 单线程宿主状态：这里只存容器/协议，不存正文业务 ----------------

    private val handler = Handler(Looper.getMainLooper())
    private var applicationContext: Context? = null
    private var ui: UiConnection? = null
    private var resumedActivity = WeakReference<MainActivity>(null)
    private var pendingOpenBook: Int? = null
    private var lastSnapshot: Map<*, *>? = null
    private var service: EbookSpeechService? = null
    private var engine: FlutterEngine? = null
    private var backend: MethodChannel? = null
    private var backendReady = false
    private var engineLoading = false
    private var serviceRequested = false
    private var stopping = false
    // stop 已入队时先关闭新启动门，仍让旧引擎完成保存/reply 后再真正销毁。
    private var stopRequested = false
    private var requestCounter = 0L
    private var activeRequest = 0L
    private var readyTimeout: Runnable? = null
    private val pending = ArrayDeque<PendingCommand>()
    private val outstanding = mutableSetOf<BoundedResult>()

    /** 只报告是否存在服务和播放资格，不把书籍身份、正文、位置或异常文字传入摘要。 */
    fun diagnostics(): Map<String, Any?> = mapOf(
        "engine" to (engine != null), "ready" to backendReady,
        "service" to (service != null), "pending" to outstanding.size,
        "playing" to (lastSnapshot?.get("playing") == true),
        "paused" to (lastSnapshot?.get("paused") == true),
        "warning" to (lastSnapshot?.get("warning") != null),
        "error" to (lastSnapshot?.get("error") != null),
    )

    private class UiConnection(val owner: MainActivity, val channel: MethodChannel) {
        var attached = false
    }
    private class PendingCommand(val arguments: Map<*, *>, val result: BoundedResult)

    // ---------------- UI attach/voice 查询：永远不为了取状态开服务 ----------------

    /** 注册当前主 Activity 的连接，不向自动插件注册其它本地模块或接管旧 Timer/Alarm。 */
    fun registerUi(activity: MainActivity, channel: MethodChannel) {
        applicationContext = activity.applicationContext
        ui?.channel?.setMethodCallHandler(null)
        val connection = UiConnection(activity, channel)
        ui = connection
        channel.setMethodCallHandler { call, result -> handleUiCall(connection, call, result) }
    }

    /** 永久 detach 只解除自己的 UI owner，旧 Activity 不能拆掉新 owner 或后台引擎。 */
    fun unregisterUi(activity: MainActivity, channel: MethodChannel) {
        channel.setMethodCallHandler(null)
        if (ui?.owner === activity && ui?.channel === channel) ui = null
    }

    /** 生命周期记录真实 resumed 资格，不把后台引擎或任意通知当作前台新启资格。 */
    fun setResumedActivity(activity: MainActivity, resumed: Boolean) {
        if (resumed) resumedActivity = WeakReference(activity)
        else if (resumedActivity.get() === activity) resumedActivity.clear()
    }

    /** 只撤本 Activity 的生命周期引用；服务不随页面销毁停止。 */
    fun removeActivity(activity: MainActivity) {
        if (resumedActivity.get() === activity) resumedActivity.clear()
    }

    /** 缓存系统通知的书籍身份，不开放 showWhenLocked，也不请求 Keyguard 解锁。 */
    fun cacheOpenBookRequest(bookId: Int) {
        if (bookId > 0) pendingOpenBook = bookId
    }

    /** 已解锁且主 UI 已 attach/resumed 才导航，闹钟锁屏窗口存在时也不露出阅读正文。 */
    fun deliverOpenBookIfAttached() {
        val connection = ui ?: return
        val bookId = pendingOpenBook ?: return
        if (!connection.attached || currentResumedActivity() !== connection.owner || isLocked(connection.owner)) return
        pendingOpenBook = null
        try {
            connection.channel.invokeMethod("openBook", bookId)
        } catch (error: RuntimeException) {
            pendingOpenBook = bookId
            Log.e(TAG, "通知阅读器入口转发失败", error)
        }
    }

    private fun handleUiCall(connection: UiConnection, call: MethodCall, result: MethodChannel.Result) {
        if (ui !== connection) {
            result.error("UI_DETACHED", "主界面朗读连接已失效，请重新连接。", null)
            return
        }
        when (call.method) {
            "attach" -> {
                connection.attached = true
                val open = if (currentResumedActivity() === connection.owner && !isLocked(connection.owner)) pendingOpenBook else null
                if (open != null) pendingOpenBook = null
                result.success(mapOf("state" to lastSnapshot, "openBook" to open))
            }
            "canNotify" -> result.success(canNotify(connection.owner))
            "requireResumed" -> {
                if (currentResumedActivity() !== connection.owner || isLocked(connection.owner)) {
                    result.error("ACTIVITY_NOT_RESUMED", "请先解锁并回到应用前台，再申请通知权限或开始朗读。", null)
                } else result.success(null)
            }
            "voices" -> {
                val bounded = BoundedResult(result, PLATFORM_TIMEOUT_MS, "VOICE_QUERY_TIMEOUT", "系统离线声音查询超时，请检查系统语音设置。")
                try {
                    // 有服务时读同一 TTS；没有服务时短暂查询并 shutdown，绝不启动 FGS。
                    val current = service
                    if (current != null && backendReady && !stopping) bounded.success(current.voices())
                    else EbookSpeechTts.queryOfflineVoices(connection.owner.applicationContext, bounded)
                } catch (error: EbookSpeechFailure) {
                    error.reply(bounded)
                } catch (error: RuntimeException) {
                    bounded.error("VOICE_QUERY_FAILED", "读取系统离线声音失败。", error.message)
                }
            }
            "command" -> {
                val arguments = call.arguments as? Map<*, *>
                if (arguments == null) result.error("INVALID_COMMAND", "朗读 command 参数必须为 Map。", null)
                else dispatch(arguments, result, fromNotification = false, uiOwner = connection.owner)
            }
            else -> result.notImplemented()
        }
    }

    /** 读真实运行时授权、应用总开关及专属通知通道；声明权限或申请成功都不等于可通知。 */
    fun canNotify(context: Context): Boolean {
        val permitted = Build.VERSION.SDK_INT < 33 || ContextCompat.checkSelfPermission(
            context, Manifest.permission.POST_NOTIFICATIONS,
        ) == PackageManager.PERMISSION_GRANTED
        val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val channelAllowed = Build.VERSION.SDK_INT < 26 ||
            manager.getNotificationChannel(NOTIFICATION_CHANNEL)?.importance != NotificationManager.IMPORTANCE_NONE
        return permitted && NotificationManagerCompat.from(context).areNotificationsEnabled() && channelAllowed
    }

    private fun currentResumedActivity(): MainActivity? =
        resumedActivity.get()?.takeUnless { it.isFinishing || it.isDestroyed }

    private fun isLocked(context: Context): Boolean =
        (context.getSystemService(Context.KEYGUARD_SERVICE) as KeyguardManager).isKeyguardLocked

    // ---------------- 命令中继与合法服务启动：native 不解释位置字段 ----------------

    private fun dispatch(
        arguments: Map<*, *>,
        result: MethodChannel.Result,
        fromNotification: Boolean,
        uiOwner: MainActivity? = null,
    ) {
        if (stopping || stopRequested || service?.isStopping == true) {
            result.error("SERVICE_STOPPING", "朗读服务正在结束，请稍后在前台重新开始。", null)
            return
        }
        val operation = arguments["op"] as? String
        // 新增停止条件与原文回听仅转发已有后台引擎，章节/计时业务仍由 Dart 决定。
        if (operation !in setOf("start", "pause", "resume", "stop", "seek", "sleep", "previousParagraph")) {
            result.error("INVALID_OPERATION", "未知朗读操作。", null)
            return
        }
        if (fromNotification && operation !in setOf("pause", "resume", "stop")) {
            result.error("INVALID_NOTIFICATION_OPERATION", "通知不能新建朗读会话。", null)
            return
        }
        if (operation == "start") {
            val activity = currentResumedActivity()
            if (activity == null || (uiOwner != null && activity !== uiOwner) || isLocked(activity)) {
                result.error("ACTIVITY_NOT_RESUMED", "请先解锁并回到应用前台，再主动开始朗读。", null)
                return
            }
            if (!canNotify(activity)) {
                result.error("NOTIFICATION_PERMISSION_REQUIRED", "请先允许通知并开启听书通知通道，再开始后台朗读。", null)
                return
            }
        } else if (!serviceRequested && service == null && engine == null) {
            if (operation == "stop") result.success(emptyMap<String, Any?>())
            else result.error("NO_SPEECH_SESSION", "没有正在播放或暂停的朗读会话，请在前台先开始。", null)
            return
        }
        if (outstanding.size >= MAX_PENDING_COMMANDS) {
            result.error("COMMAND_QUEUE_FULL", "朗读操作过于频繁，请等待上一项完成。", null)
            return
        }
        val bounded = BoundedResult(
            result, COMMAND_TIMEOUT_MS, "SPEECH_COMMAND_TIMEOUT",
            "后台朗读未及时应答，已停止声音并结束服务；操作位置以数据库最后保存结果为准。",
            onTimeout = { requestShutdown("后台朗读操作超时，声音已停止，请回到前台重新开始。") },
            onComplete = { outstanding.remove(it) },
        )
        outstanding.add(bounded)
        if (operation == "stop") stopRequested = true
        pending.addLast(PendingCommand(arguments, bounded))
        if (backendReady) {
            flushCommands()
        } else if (!serviceRequested) {
            // 唯一能走到这里的新服务入口是校验后的 start；通知只能控制现有会话。
            startServiceFromForeground()
        }
    }

    private fun startServiceFromForeground() {
        val activity = currentResumedActivity()
        if (activity == null || isLocked(activity) || !canNotify(activity)) {
            failStartup(EbookSpeechFailure("ACTIVITY_NOT_RESUMED", "朗读启动前应用已离开前台或通知不可用，请在前台重试。"))
            return
        }
        serviceRequested = true
        val request = ++requestCounter
        activeRequest = request
        val timeout = Runnable {
            if (serviceRequested && activeRequest == request && !backendReady && !stopping) {
                failStartup(EbookSpeechFailure("BACKEND_READY_TIMEOUT", "离线朗读引擎启动超时，已取消服务，请在前台重试。"))
            }
        }
        readyTimeout = timeout
        handler.postDelayed(timeout, READY_TIMEOUT_MS)
        try {
            val intent = Intent(activity, EbookSpeechService::class.java)
                .setAction(EbookSpeechService.ACTION_START)
                .putExtra(EbookSpeechService.EXTRA_REQUEST_ID, request)
            if (Build.VERSION.SDK_INT >= 26) activity.startForegroundService(intent)
            else activity.startService(intent)
        } catch (error: RuntimeException) {
            failStartup(EbookSpeechFailure("SERVICE_START_FAILED", "系统拒绝启动后台朗读服务，请在应用前台重试。", error.message))
        }
    }

    /** 通知私有 receiver 仅把 pause/resume/stop 原始命令交给已有 Dart 引擎。 */
    fun controlFromNotification(context: Context, operation: String) {
        if (operation !in setOf("pause", "resume", "stop")) return
        if (!serviceRequested && service == null) {
            // 进程死亡后的旧 PendingIntent 不能复活旧书；只清残留本模块通知。
            (context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager).cancel(NOTIFICATION_ID)
            return
        }
        if (operation != "resume") {
            try {
                service?.stopTts()
            } catch (error: RuntimeException) {
                Log.e(TAG, "通知立即停止朗读异常", error)
            }
        }
        dispatch(mapOf("op" to operation), object : MethodChannel.Result {
            override fun success(result: Any?) = Unit
            override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
                Log.e(TAG, "通知朗读控制失败（$errorCode）：$errorMessage")
            }
            override fun notImplemented() {
                Log.e(TAG, "后台朗读没有安装通知命令入口")
            }
        }, fromNotification = true)
    }

    private fun flushCommands() {
        val channel = backend ?: return
        val ownerEngine = engine ?: return
        if (!backendReady || stopping) return
        while (pending.isNotEmpty()) {
            val command = pending.removeFirst()
            if (command.result.completed) continue
            try {
                channel.invokeMethod("command", command.arguments, object : MethodChannel.Result {
                    override fun success(result: Any?) {
                        if (engine !== ownerEngine || command.result.completed) return
                        if (result !is Map<*, *>) {
                            command.result.error("INVALID_SNAPSHOT", "后台朗读未返回有效状态。", null)
                            requestShutdown("后台朗读状态格式错误，服务已结束。")
                            return
                        }
                        val accepted = acceptSnapshot(result)
                        // 必须先把原始结果交回，再 post 销毁；Dart stop 已先关闭自己的 DB 连接。
                        command.result.success(result)
                        // start 被 pause/seek 取消后最后应答也可能空会话，此时必须结束无业务的 FGS。
                        if (command.arguments["op"] == "stop" ||
                            (accepted && result["bookId"] == null && outstanding.isEmpty())) {
                            handler.post { if (engine === ownerEngine) requestShutdown(null) }
                        }
                    }
                    override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
                        if (engine !== ownerEngine) return
                        command.result.error(errorCode, errorMessage, errorDetails)
                        if (command.arguments["op"] == "start" || command.arguments["op"] == "stop") {
                            handler.post { if (engine === ownerEngine) requestShutdown(errorMessage ?: "后台朗读未完成操作，声音已停止。") }
                        }
                    }
                    override fun notImplemented() {
                        if (engine !== ownerEngine) return
                        command.result.error("COMMAND_NOT_IMPLEMENTED", "后台朗读入口没有安装 command。", null)
                        requestShutdown("后台朗读入口不完整，服务已结束。")
                    }
                })
            } catch (error: RuntimeException) {
                command.result.error("COMMAND_SEND_FAILED", "向后台朗读发送命令失败。", error.message)
                requestShutdown("后台朗读通道失效，声音已停止。")
                return
            }
        }
    }

    // ---------------- 专属独立引擎：FGS 已显示，再异步加载 Flutter ----------------

    /** Service 创建只登记资源 owner，不能在 onCreate 里阻塞等待 Dart。 */
    fun onServiceCreated(owner: EbookSpeechService) {
        applicationContext = owner.applicationContext
        service = owner
    }

    /** 迟到的已取消启动只能结束，不能用旧 Intent 复活引擎。 */
    fun onServiceStart(owner: EbookSpeechService, request: Long) {
        if (service !== owner || stopping) {
            owner.stopFromHost()
            return
        }
        if (!serviceRequested) {
            // 已取消的迟到容器在 onDestroy 前仍保持 busy，不能接收第二个新 start。
            stopping = true
            owner.stopFromHost()
            return
        }
        if (activeRequest != request) {
            // 同一 Android Service 已有更新合法请求时忽略旧 Intent，不 stopSelf 伤到新请求。
            return
        }
        handler.post { ensureEngine(owner, request) }
    }

    private fun ensureEngine(owner: EbookSpeechService, request: Long) {
        if (engine != null || engineLoading || service !== owner || stopping || activeRequest != request) return
        engineLoading = true
        try {
            val app = owner.applicationContext
            val loader = FlutterInjector.instance().flutterLoader()
            loader.startInitialization(app)
            // 采用 loader 异步完成入口，ready timeout 可以运行，不能卡住主 Looper 的超时答复。
            loader.ensureInitializationCompleteAsync(app, null, handler) {
                if (service !== owner || stopping || !serviceRequested || activeRequest != request) return@ensureInitializationCompleteAsync
                try {
                    // 自动插件仅提供 SQLite/path 等已声明依赖；不手工注册 UI/Alarm/Timer 本地桥。
                    val created = FlutterEngine(app)
                    engine = created
                    engineLoading = false
                    val channel = MethodChannel(created.dartExecutor.binaryMessenger, BACKEND_CHANNEL)
                    backend = channel
                    channel.setMethodCallHandler { call, result -> handleBackendCall(created, call, result) }
                    created.dartExecutor.executeDartEntrypoint(
                        DartExecutor.DartEntrypoint(loader.findAppBundlePath(), "ebookSpeechServiceMain"),
                    )
                } catch (error: Throwable) {
                    failStartup(EbookSpeechFailure("ENGINE_START_FAILED", "独立朗读 Flutter 引擎启动失败。", error.message))
                }
            }
        } catch (error: Throwable) {
            failStartup(EbookSpeechFailure("LOADER_FAILED", "Flutter 朗读资源加载失败。", error.message))
        }
    }

    private fun handleBackendCall(ownerEngine: FlutterEngine, call: MethodCall, result: MethodChannel.Result) {
        if (engine !== ownerEngine) {
            result.error("BACKEND_DETACHED", "后台朗读引擎已经结束。", null)
            return
        }
        when (call.method) {
            "ready" -> {
                if (stopping) {
                    result.error("SERVICE_STOPPING", "朗读启动已被取消。", null)
                    return
                }
                backendReady = true
                readyTimeout?.let { handler.removeCallbacks(it) }
                readyTimeout = null
                result.success(null)
                flushCommands()
            }
            "startupFailed" -> {
                val message = (call.arguments as? Map<*, *>)?.get("message") as? String
                    ?: "离线朗读服务准备失败，请检查系统语音设置。"
                result.success(null)
                // Dart 已完成清理，先答自己的 startupFailed，再下一轮主线程销毁。
                handler.post { if (engine === ownerEngine) failStartup(EbookSpeechFailure("SPEECH_STARTUP_FAILED", message)) }
            }
            "publish" -> {
                val snapshot = call.arguments as? Map<*, *>
                if (snapshot == null) result.error("INVALID_SNAPSHOT", "朗读 publish 必须是 Dart 快照 Map。", null)
                else {
                    acceptSnapshot(snapshot)
                    result.success(null)
                }
            }
            "stopTts" -> platformResult(result) { service?.stopTts(); null }
            "initialize" -> {
                val current = service
                if (current == null || stopping) result.error("SERVICE_UNAVAILABLE", "朗读前台服务已结束。", null)
                else current.initializeTts(BoundedResult(result, PLATFORM_TIMEOUT_MS, "TTS_INIT_TIMEOUT", "系统离线语音准备超时。"))
            }
            "voices" -> platformResult(result) { requiredService().voices() }
            "configure" -> platformResult(result) { requiredService().configure(requiredMap(call)) }
            "speak" -> platformResult(result) { requiredService().speak(requiredMap(call)); null }
            else -> result.notImplemented()
        }
    }

    private fun requiredService(): EbookSpeechService =
        service?.takeUnless { stopping || it.isStopping }
            ?: throw EbookSpeechFailure("SERVICE_UNAVAILABLE", "朗读前台服务已经结束或正在停止。")

    private fun requiredMap(call: MethodCall): Map<*, *> = call.arguments as? Map<*, *>
        ?: throw EbookSpeechFailure("INVALID_ARGUMENTS", "朗读平台参数必须为 Map。")

    private fun platformResult(result: MethodChannel.Result, action: () -> Any?) {
        try {
            result.success(action())
        } catch (error: EbookSpeechFailure) {
            error.reply(result)
        } catch (error: RuntimeException) {
            result.error("SPEECH_PLATFORM_FAILED", "系统语音平台操作失败。", error.message)
        }
    }

    private fun acceptSnapshot(snapshot: Map<*, *>): Boolean {
        val previous = lastSnapshot
        val token = snapshot["speechEngine"] as? String
        val serial = (snapshot["speechSnapshotVersion"] as? Number)?.toLong()
        val previousSerial = (previous?.get("speechSnapshotVersion") as? Number)?.toLong()
        if (token != null && token == previous?.get("speechEngine") &&
            serial != null && previousSerial != null && serial < previousSerial) {
            // 只比较 Dart 提供的消息序号，拒绝乱序 reply；不解释 epoch 或计算业务位置。
            return false
        }
        lastSnapshot = snapshot
        try {
            ui?.takeIf { it.attached }?.channel?.invokeMethod("stateChanged", snapshot)
        } catch (error: RuntimeException) {
            Log.e(TAG, "朗读快照转发主界面失败", error)
        }
        service?.renderSnapshot(snapshot)
        return true
    }

    /** utteranceId/range/error 原样交 Dart，所有回调从 TTS 主线程汇合后走同一通道。 */
    fun onTtsEvent(event: Map<String, Any?>) {
        val ownerEngine = engine ?: return
        val channel = backend ?: return
        if (!backendReady || stopping) return
        try {
            if (event["kind"] == "range") {
                // range 只单向转发，Dart 自己限频发布；不为每个字符回调残留原生等待对象。
                channel.invokeMethod("ttsEvent", event)
                return
            }
            val callback = object : MethodChannel.Result {
                override fun success(result: Any?) {
                    if (engine !== ownerEngine || stopping) return
                    if (result is Map<*, *>) {
                        val accepted = acceptSnapshot(result)
                        if (accepted && result["bookId"] == null && outstanding.isEmpty()) {
                            handler.post { if (engine === ownerEngine) requestShutdown(null) }
                        }
                    }
                }
                override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
                    if (engine === ownerEngine) requestShutdown(errorMessage ?: "系统语音回调处理失败，声音已停止。")
                }
                override fun notImplemented() {
                    if (engine === ownerEngine) requestShutdown("后台朗读没有安装系统语音回调入口。")
                }
            }
            channel.invokeMethod(
                "ttsEvent", event,
                BoundedResult(callback, COMMAND_TIMEOUT_MS, "TTS_EVENT_TIMEOUT", "系统语音回调未及时处理，朗读已停止。"),
            )
        } catch (error: RuntimeException) {
            requestShutdown("转发系统语音回调失败，声音已停止：${error.message}")
        }
    }

    // ---------------- 启动失败/销毁：有界答复，数据库只由 Dart 关闭 ----------------

    private fun failStartup(error: EbookSpeechFailure) {
        failOutstanding(error)
        requestShutdown(error.message)
    }

    /** Service 生命周期错误必须返回原始调用者，不能永久保留准备中的 FGS。 */
    fun onServiceFailure(owner: EbookSpeechService, error: EbookSpeechFailure) {
        if (service !== owner) return
        failOutstanding(error)
        requestShutdown(error.message)
    }

    /** 系统销毁只清本模块 owner，Dart 尽力最终保存/关闭连接，不重新创建服务。 */
    fun onServiceDestroyed(owner: EbookSpeechService) {
        if (service !== owner) return
        service = null
        if (stopping && engine == null) {
            // 必须等旧 Android Service 真正销毁后才放行新 start，防止复用正在关闭的实例。
            stopping = false
        } else if (!stopping) {
            requestShutdown("系统结束了后台朗读；不会自动续播，请手动重新开始。")
        }
    }

    private fun failOutstanding(error: EbookSpeechFailure) {
        while (pending.isNotEmpty()) error.reply(pending.removeFirst().result)
        outstanding.toList().forEach { error.reply(it) }
        outstanding.clear()
    }

    private fun requestShutdown(reason: String?) {
        if (stopping) return
        stopping = true
        readyTimeout?.let { handler.removeCallbacks(it) }
        readyTimeout = null
        try {
            service?.stopTts()
        } catch (error: RuntimeException) {
            Log.e(TAG, "结束服务时停止系统语音失败", error)
        }
        failOutstanding(EbookSpeechFailure("SERVICE_ENDED", reason ?: "朗读会话已经结束。"))
        val ownerEngine = engine
        val channel = backend
        if (ownerEngine == null || channel == null) {
            finalizeShutdown(ownerEngine, reason, null)
            return
        }
        val cleanup = BoundedResult(object : MethodChannel.Result {
            override fun success(result: Any?) {
                handler.post { finalizeShutdown(ownerEngine, reason, result as? Map<*, *>) }
            }
            override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
                Log.e(TAG, "后台朗读清理未确认（$errorCode）：$errorMessage")
                handler.post { finalizeShutdown(ownerEngine, reason ?: "朗读已停止，最终位置保存或连接清理未确认，请检查阅读位置。", null) }
            }
            override fun notImplemented() {
                handler.post { finalizeShutdown(ownerEngine, reason ?: "朗读已停止，但后台清理入口不可用。", null) }
            }
        }, CLEANUP_TIMEOUT_MS, "SPEECH_CLEANUP_TIMEOUT", "后台朗读清理超时，最终位置保存未确认。")
        try {
            channel.invokeMethod("shutdown", null, cleanup)
        } catch (error: RuntimeException) {
            cleanup.error("SHUTDOWN_SEND_FAILED", "无法交付后台朗读清理请求。", error.message)
        }
    }

    private fun finalizeShutdown(ownerEngine: FlutterEngine?, reason: String?, snapshot: Map<*, *>?) {
        if (engine !== ownerEngine) return
        if (snapshot != null) acceptSnapshot(snapshot)
        backendReady = false
        engineLoading = false
        serviceRequested = false
        stopRequested = false
        activeRequest = 0L
        backend?.setMethodCallHandler(null)
        backend = null
        engine = null
        val currentService = service
        // 保留正在关闭的 service owner 到 onDestroy，stopping 门不会过早放行下一次 start。
        try {
            currentService?.stopFromHost()
            if (currentService == null) applicationContext?.let { app -> app.stopService(Intent(app, EbookSpeechService::class.java)) }
        } catch (error: RuntimeException) {
            Log.e(TAG, "结束朗读前台服务失败", error)
        }
        try {
            ownerEngine?.destroy()
        } catch (error: Throwable) {
            Log.e(TAG, "销毁独立朗读引擎失败", error)
        }
        if (reason != null || snapshot == null) {
            // 只报告宿主消失，不在 native 伪造正文/位置快照；客户端清空会话而非自动重启。
            lastSnapshot = null
            try {
                ui?.takeIf { it.attached }?.channel?.invokeMethod("backendEnded", reason ?: "朗读服务已经结束。")
            } catch (error: RuntimeException) {
                Log.e(TAG, "主界面已拆除，朗读结束事件未交付", error)
            }
        }
        if (currentService == null) stopping = false
    }

    // ---------------- 每个 Future 的有界结果：超时后的迟到回调不能重复答复 ----------------

    private class BoundedResult(
        private val delegate: MethodChannel.Result,
        timeoutMs: Long,
        private val timeoutCode: String,
        private val timeoutMessage: String,
        private val onTimeout: () -> Unit = {},
        private val onComplete: (BoundedResult) -> Unit = {},
    ) : MethodChannel.Result {
        var completed = false
            private set
        private val timeout = Runnable {
            if (!completed) {
                error(timeoutCode, timeoutMessage, null)
                onTimeout()
            }
        }
        init {
            handler.postDelayed(timeout, timeoutMs)
        }
        override fun success(result: Any?) {
            if (!complete()) return
            delegate.success(result)
        }
        /** 固定代码用于跨页面排查，不收集后台错误详情中可能出现的书籍内容。 */
        override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
            // 已结束请求不重复记日志，超时迟到回复也不能覆盖新结果。
            if (!complete()) return
            AppDiagnosticLog.record(applicationContext, "speech", "COMMAND_FAILED")
            delegate.error(errorCode, errorMessage, errorDetails)
        }
        override fun notImplemented() {
            if (!complete()) return
            delegate.notImplemented()
        }
        private fun complete(): Boolean {
            if (completed) return false
            completed = true
            handler.removeCallbacks(timeout)
            onComplete(this)
            return true
        }
    }
}
