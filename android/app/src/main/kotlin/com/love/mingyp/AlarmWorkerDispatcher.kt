/*
 * 职责：将持久闹钟事件串行交给临时 headless FlutterEngine，处理完立即销毁。
 * 对外入口：receiver 的 goAsync 完成回调、主 Activity 恢复重试、响铃用户控制。
 * 取舍：单轮总预算 20 秒并持有有界 partial wake lock；不常驻、不启动前台服务，
 *       不复用计时引擎、不做 SQLite 迁移业务；失败保留原始消息与可见警告。
 */
package com.love.mingyp

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import android.util.Log
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel

/** 所有 worker 入口统一排队，一个事件一份临时引擎，避免不同 isolate 并行迁移数据库。 */
internal object AlarmWorkerDispatcher {
    private const val CHANNEL = "com.love.mingyp/alarm_worker"
    private const val BUDGET_MS = 20_000L
    private const val TAG = "MingYpAlarmWorker"
    private val handler = Handler(Looper.getMainLooper())
    private var round: Round? = null

    private class Round(val context: Context) {
        val deadline = SystemClock.elapsedRealtime() + BUDGET_MS
        val completions = mutableListOf<BoundedCompletion>()
        var wakeLock: PowerManager.WakeLock? = null
        var engine: FlutterEngine? = null
        var channel: MethodChannel? = null
        var current: AlarmQueuedEvent? = null
        var ready = false
        var synced = false
        var timeout: Runnable? = null
    }

    /** 每个 goAsync 独立最多等待 20 秒，排队时间也计入，不能靠新增事件无限续命广播。 */
    private class BoundedCompletion(val eventToken: String?, private val callback: (String?) -> Unit) {
        private var finished = false
        private val timeout = Runnable { finish("闹钟后台操作等待超过 20 秒，原始事件仍将重试。") }

        init {
            handler.postDelayed(timeout, BUDGET_MS)
        }

        fun finish(warning: String? = null) {
            if (finished) return
            finished = true
            handler.removeCallbacks(timeout)
            try {
                callback(warning)
            } catch (error: Exception) {
                Log.e(TAG, "结束闹钟广播回调失败", error)
            }
        }
    }

    // ---------------- 有界串行队列：只有外部新入口才重试失败轮次 ----------------

    fun retry(context: Context, completion: ((String?) -> Unit)? = null, eventToken: String? = null) {
        val app = context.applicationContext
        val bounded = completion?.let { BoundedCompletion(eventToken, it) }
        val running = round
        if (running != null) {
            bounded?.let { running.completions.add(it) }
            return
        }
        if (AlarmHost.store(app).firstPending() == null) {
            bounded?.finish()
            return
        }
        val next = Round(app)
        bounded?.let { next.completions.add(it) }
        round = next
        val timeout = Runnable {
            if (round === next) fail(next, "闹钟后台处理超过 20 秒，操作尚未确认；下次打开页面或系统恢复时重试。")
        }
        next.timeout = timeout
        handler.postDelayed(timeout, BUDGET_MS)
        try {
            val manager = app.getSystemService(Context.POWER_SERVICE) as PowerManager
            next.wakeLock = manager.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "mingyp:alarmWorker").apply {
                setReferenceCounted(false)
                acquire(BUDGET_MS + 1_000L)
            }
        } catch (error: RuntimeException) {
            // 无唤醒锁不能假装后台有运行保障，保留事件等待后续真实前台恢复。
            fail(next, "闹钟后台唤醒失败，事件仍待处理：${error.message}")
            return
        }
        // receiver 尽快返回；引擎初始化不能夹在 onReceive 内等待 Dart ready。
        handler.post { startNext(next) }
    }

    /** 恢复门只有此类 worker 的 sync 可解除，主引擎同时发来的普通快照不算当地重排。 */
    fun isRescheduleEvent(token: String?): Boolean = round?.current?.let {
        it.event["action"] == "reschedule" && it.token == token
    } == true

    /** 只有 worker 自己的成功完整 sync 计入确认，避免 runEvent 漏同步仍宣称稍后已安排。 */
    fun recordSync(success: Boolean) {
        round?.takeIf { it.current != null }?.synced = success
    }

    private fun startNext(owner: Round) {
        if (round !== owner) return
        if (SystemClock.elapsedRealtime() >= owner.deadline) {
            fail(owner, "闹钟事件队列未在 20 秒内完成，剩余事件已保留待重试。")
            return
        }
        val item = AlarmHost.store(owner.context).firstPending()
        if (item == null) {
            finish(owner)
            return
        }
        owner.current = item
        owner.ready = false
        owner.synced = false
        try {
            val loader = FlutterInjector.instance().flutterLoader()
            loader.startInitialization(owner.context)
            loader.ensureInitializationComplete(owner.context, null)
            val engine = FlutterEngine(owner.context)
            owner.engine = engine
            // 自动插件注册保留 SQLite 等依赖；本地系统桥必须另外手工注册，不依赖主 Activity。
            if (!engine.plugins.has(AlarmPlatformPlugin::class.java)) {
                engine.plugins.add(AlarmPlatformPlugin(worker = true))
            }
            val channel = MethodChannel(engine.dartExecutor.binaryMessenger, CHANNEL)
            owner.channel = channel
            // 顺序不可颠倒：Dart 安装 runEvent handler 后 ready，native ready handler 先于入口运行。
            channel.setMethodCallHandler { call, result ->
                if (round !== owner || owner.engine !== engine) {
                    result.error("ALARM_WORKER_DETACHED", "闹钟临时引擎已经回收。", null)
                } else if (call.method != "ready") {
                    result.notImplemented()
                } else {
                    result.success(null)
                    if (!owner.ready) {
                        owner.ready = true
                        dispatch(owner, engine, channel, item)
                    }
                }
            }
            engine.dartExecutor.executeDartEntrypoint(
                DartExecutor.DartEntrypoint(loader.findAppBundlePath(), "alarmWorkerMain"),
            )
        } catch (error: Throwable) {
            fail(owner, "闹钟临时引擎启动失败，事件仍待处理：${error.message}")
        }
    }

    // ---------------- 应答与回收：未确认事件不删除，也绝不因重试再次播放旧 ring ----------------

    private fun dispatch(owner: Round, engine: FlutterEngine, channel: MethodChannel, item: AlarmQueuedEvent) {
        try {
            channel.invokeMethod("runEvent", item.event, object : MethodChannel.Result {
                override fun success(result: Any?) {
                    handler.post {
                        if (round !== owner || owner.engine !== engine || owner.current !== item) return@post
                        try {
                            val state = AlarmHost.store(owner.context)
                            if (!owner.synced) {
                                if (continueWithNewRecovery(owner, item)) return@post
                                fail(owner, "Dart 尚未成功同步闹钟系统安排，声音已停止但稍后/恢复操作未确认，请检查权限后重试。")
                                return@post
                            }
                            if (item.event["action"] == "reschedule" && state.recoveryBlocked) {
                                if (continueWithNewRecovery(owner, item)) return@post
                                fail(owner, "Dart 恢复尚未成功同步系统安排，旧闹钟保持暂停；请检查权限后重试。")
                                return@post
                            }
                            state.acknowledge(item.token)
                            AlarmHost.warn(owner.context, "worker", null)
                            // 清理后台错误后再通知主引擎只读刷新，避免页面保留已经解决的旧警告。
                            AlarmHost.ringingChanged()
                            owner.completions.filter { it.eventToken == item.token }.forEach { it.finish() }
                            owner.completions.removeAll { it.eventToken == item.token }
                            destroyEngine(owner)
                            handler.post { startNext(owner) }
                        } catch (error: Exception) {
                            fail(owner, "闹钟事件确认落盘失败，原始事件将幂等重试：${error.message}")
                        }
                    }
                }

                override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
                    handler.post {
                        if (round === owner && owner.engine === engine) {
                            if (continueWithNewRecovery(owner, item)) return@post
                            fail(owner, "闹钟后台操作未完成（$errorCode）：${errorMessage ?: "Dart 未提供错误原因"}")
                        }
                    }
                }

                override fun notImplemented() {
                    handler.post {
                        if (round === owner && owner.engine === engine) fail(owner, "闹钟 Dart 入口未安装 runEvent，事件仍待处理。")
                    }
                }
            })
        } catch (error: RuntimeException) {
            fail(owner, "转发闹钟事件失败，事件仍待处理：${error.message}")
        }
    }

    /** 当前处理途中又校时，先保留该消息并转交最新恢复，禁止旧恢复 sync 打开新一轮恢复门。 */
    private fun continueWithNewRecovery(owner: Round, item: AlarmQueuedEvent): Boolean {
        val state = AlarmHost.store(owner.context)
        val next = state.firstPending() ?: return false
        if (!state.recoveryBlocked || next.event["action"] != "reschedule" || next.token == item.token) return false
        destroyEngine(owner)
        handler.post { startNext(owner) }
        return true
    }

    private fun fail(owner: Round, warning: String) {
        if (round !== owner) return
        AlarmHost.warn(owner.context, "worker", warning)
        finish(owner, warning)
    }

    private fun destroyEngine(owner: Round) {
        val engine = owner.engine
        owner.engine = null
        owner.channel?.setMethodCallHandler(null)
        owner.channel = null
        owner.current = null
        owner.ready = false
        try {
            engine?.destroy()
        } catch (error: Throwable) {
            Log.e(TAG, "销毁闹钟临时引擎失败", error)
            AlarmHost.warn(owner.context, "workerCleanup", "闹钟临时引擎回收异常：${error.message}")
        }
    }

    private fun finish(owner: Round, warning: String? = null) {
        if (round !== owner) return
        owner.timeout?.let { handler.removeCallbacks(it) }
        destroyEngine(owner)
        round = null
        try {
            owner.wakeLock?.takeIf { it.isHeld }?.release()
        } catch (error: RuntimeException) {
            Log.e(TAG, "释放闹钟 worker 唤醒锁失败", error)
        }
        owner.wakeLock = null
        owner.completions.forEach { it.finish(warning) }
        owner.completions.clear()
    }
}
