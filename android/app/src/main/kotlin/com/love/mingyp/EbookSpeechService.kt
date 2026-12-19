/*
 * 职责：用户可见的电子书 mediaPlayback 前台服务，托管 TTS 与专属通知，不持有阅读业务。
 * 对外入口：真实 resumed MainActivity 的合法启动、EbookSpeechHost 的原样快照和停止。
 * 取舍：先 startForeground 再等 Flutter/TTS；pause 保留通知但释放音频/唤醒资源，
 *       stop 结束服务；START_NOT_STICKY，不在进程死亡或任务清理后复活旧朗读。
 */
package com.love.mingyp

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.speech.tts.TextToSpeech
import android.util.Log
import androidx.core.app.NotificationCompat
import io.flutter.plugin.common.MethodChannel

/** 仅 Android 资源宿主；正文与当前章/偏移只在独立 Dart 引擎中决定。 */
class EbookSpeechService : Service() {
    companion object {
        const val ACTION_START = "com.love.mingyp.ebookSpeech.START"
        const val EXTRA_REQUEST_ID = "ebookSpeechRequestId"
        private const val TAG = "MingYpEbookSpeechService"
    }

    // ---------------- 先显示 FGS，再异步装载后台引擎 ----------------

    private val handler = Handler(Looper.getMainLooper())
    private lateinit var notifications: NotificationManager
    private var tts: EbookSpeechTts? = null
    private var foreground = false
    private var destroyed = false
    private var lastDisplay: Triple<String, Boolean, Boolean>? = null

    /** 只表示容器正在销毁，不能让并行 start 跨过 reply 后销毁的边界。 */
    internal var isStopping = false
        private set

    private val permissionCheck = object : Runnable {
        override fun run() {
            if (isStopping || destroyed) return
            if (!EbookSpeechHost.canNotify(this@EbookSpeechService)) {
                EbookSpeechHost.onServiceFailure(
                    this@EbookSpeechService,
                    EbookSpeechFailure("NOTIFICATIONS_DISABLED", "通知权限或朗读通知通道已关闭，后台朗读已结束，请回到前台授权后重新开始。"),
                )
            } else {
                handler.postDelayed(this, 5_000L)
            }
        }
    }

    override fun onCreate() {
        super.onCreate()
        notifications = getSystemService(NOTIFICATION_SERVICE) as NotificationManager
        EbookSpeechHost.onServiceCreated(this)
        try {
            createChannel()
            // 这一步不能等待 loader、数据库、TTS 或 Dart ready，满足 5 秒 FGS 显示期限。
            enterForeground(createNotification(null))
            handler.postDelayed(permissionCheck, 5_000L)
        } catch (error: RuntimeException) {
            EbookSpeechHost.onServiceFailure(
                this,
                EbookSpeechFailure("FOREGROUND_START_FAILED", "系统拒绝显示朗读前台服务，请在应用前台重试。", error.message),
            )
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (destroyed || isStopping || intent?.action != ACTION_START) {
            if (!isStopping) stopFromHost()
            return START_NOT_STICKY
        }
        EbookSpeechHost.onServiceStart(this, intent.getLongExtra(EXTRA_REQUEST_ID, -1L))
        // 无 sticky/recovery receiver，不重放旧书或承诺杀进程/重启/强停后的自动恢复。
        return START_NOT_STICKY
    }

    private fun createChannel() {
        if (Build.VERSION.SDK_INT < 26) return
        val channel = NotificationChannel(
            EbookSpeechHost.NOTIFICATION_CHANNEL,
            "书籍离线朗读",
            NotificationManager.IMPORTANCE_LOW,
        ).apply {
            description = "用户主动启动的后台系统语音朗读及暂停、继续、停止控制"
            setSound(null, null)
            enableVibration(false)
            lockscreenVisibility = Notification.VISIBILITY_PRIVATE
        }
        notifications.createNotificationChannel(channel)
    }

    private fun enterForeground(notification: Notification) {
        if (Build.VERSION.SDK_INT >= 29) {
            startForeground(EbookSpeechHost.NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK)
        } else {
            startForeground(EbookSpeechHost.NOTIFICATION_ID, notification)
        }
        foreground = true
    }

    // ---------------- 平台能力：不注册 Activity 权限桥，也不初始化主应用 ----------------

    /** 系统 TTS 异步准备，所有调用者都获得成功/中文错误，不永久等待。 */
    internal fun initializeTts(result: MethodChannel.Result) {
        if (isStopping || destroyed) {
            result.error("SERVICE_STOPPING", "朗读服务正在结束。", null)
            return
        }
        val system = tts ?: EbookSpeechTts(applicationContext, EbookSpeechHost::onTtsEvent).also { tts = it }
        system.initialize { error ->
            if (error != null) error.reply(result)
            else result.success(mapOf("maxInputLength" to TextToSpeech.getMaxSpeechInputLength()))
        }
    }

    /** 只暴露本服务已初始化的系统声音，不重新开后台服务。 */
    internal fun voices(): List<Map<String, String>> = currentTts().voices()

    /** 显式 setVoice 检查归 TTS 平台类，章节与声音选择结果仍交给 Dart 快照。 */
    internal fun configure(arguments: Map<*, *>): String {
        val rate = (arguments["rate"] as? Number)?.toDouble()
            ?: throw EbookSpeechFailure("INVALID_RATE", "朗读语速缺失。")
        return currentTts().configure(rate, arguments["voiceId"] as? String)
    }

    /** 完整文本与 token 直接转发，不读书籍文件或 SQLite。 */
    internal fun speak(arguments: Map<*, *>) = currentTts().speak(arguments)

    /** 暂停/失焦即释放当前声音、焦点和唤醒锁，FGS 通知不随之移除。 */
    internal fun stopTts() {
        tts?.stop()
    }

    private fun currentTts(): EbookSpeechTts =
        tts?.takeUnless { isStopping || destroyed }
            ?: throw EbookSpeechFailure("TTS_NOT_READY", "系统朗读服务尚未准备好或已经结束。")

    // ---------------- 通知镜像：只显示状态/书名，不显示正文或开放锁屏窗口 ----------------

    /** 只重画状态/书名变化，range 高频位置仍可转发 UI，不高频刷新同样的通知。 */
    internal fun renderSnapshot(snapshot: Map<*, *>) {
        if (!foreground || isStopping || destroyed) return
        val title = snapshot["bookTitle"] as? String ?: ""
        val playing = snapshot["playing"] == true
        val paused = snapshot["paused"] == true
        val display = Triple(title, playing, paused)
        if (display == lastDisplay) return
        lastDisplay = display
        try {
            notifications.notify(EbookSpeechHost.NOTIFICATION_ID, createNotification(snapshot))
        } catch (error: RuntimeException) {
            EbookSpeechHost.onServiceFailure(this, EbookSpeechFailure("NOTIFICATION_UPDATE_FAILED", "朗读控制通知更新失败，已停止后台朗读。", error.message))
        }
    }

    private fun createNotification(snapshot: Map<*, *>?): Notification {
        val bookId = (snapshot?.get("bookId") as? Number)?.toInt()
        val bookTitle = snapshot?.get("bookTitle") as? String ?: ""
        val playing = snapshot?.get("playing") == true
        val paused = snapshot?.get("paused") == true
        val status = when {
            playing -> "正在朗读 · 离线系统语音"
            paused -> "已暂停 · 手动继续"
            snapshot != null && snapshot["ready"] == false -> "朗读已停止"
            else -> "正在准备离线朗读"
        }
        val openIntent = Intent(this, MainActivity::class.java)
            .setData(Uri.parse("mingyp-ebook-speech://open/${bookId ?: 0}"))
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP)
        if (bookId != null && bookId > 0) openIntent.putExtra(EbookSpeechHost.EXTRA_OPEN_BOOK, bookId)
        val open = PendingIntent.getActivity(
            this, EbookSpeechHost.NOTIFICATION_ID, openIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        // publicVersion 没有正文/书名，PRIVATE 原通知也仅状态和书名；从不使用 fullScreenIntent。
        // 通知小图标用固定的单色小图标，不跟随桌面图标的切换，状态栏里的样子保持稳定。
        val public = NotificationCompat.Builder(this, EbookSpeechHost.NOTIFICATION_CHANNEL)
            .setSmallIcon(R.drawable.ic_stat_mingyp)
            .setContentTitle("听书")
            .setContentText(status)
            .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
            .build()
        val builder = NotificationCompat.Builder(this, EbookSpeechHost.NOTIFICATION_CHANNEL)
            .setSmallIcon(R.drawable.ic_stat_mingyp)
            .setContentTitle(if (bookTitle.isNotEmpty() && bookId != null) bookTitle else "听书")
            .setContentText(status)
            .setContentIntent(open)
            .setPublicVersion(public)
            .setVisibility(NotificationCompat.VISIBILITY_PRIVATE)
            .setCategory(NotificationCompat.CATEGORY_TRANSPORT)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setOnlyAlertOnce(true)
            .setSilent(true)
            .setOngoing(true)
            .setAutoCancel(false)
            .setForegroundServiceBehavior(NotificationCompat.FOREGROUND_SERVICE_IMMEDIATE)
        if (playing) {
            builder.addAction(android.R.drawable.ic_media_pause, "暂停", controlPending("pause"))
        } else if (paused) {
            builder.addAction(android.R.drawable.ic_media_play, "继续", controlPending("resume"))
        }
        builder.addAction(android.R.drawable.ic_menu_close_clear_cancel, "停止", controlPending("stop"))
        return builder.build()
    }

    private fun controlPending(operation: String): PendingIntent = PendingIntent.getBroadcast(
        this, 0,
        Intent(this, EbookSpeechControlReceiver::class.java)
            .setAction(EbookSpeechControlReceiver.ACTION_CONTROL)
            .setData(Uri.parse("mingyp-ebook-speech://control/$operation"))
            .putExtra(EbookSpeechControlReceiver.EXTRA_OPERATION, operation),
        PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
    )

    // ---------------- 结束资源：Dart 先回复/关闭连接，native 才销毁自己的宿主 ----------------

    /** 只结束本服务；Host 在 Dart 应答后调用，不抢先断开 stop 的 reply。 */
    internal fun stopFromHost() {
        if (isStopping) return
        isStopping = true
        handler.removeCallbacks(permissionCheck)
        try {
            tts?.shutdown()
        } catch (error: RuntimeException) {
            Log.e(TAG, "关闭朗读 TTS 异常", error)
        }
        tts = null
        try {
            removeForegroundNotification()
        } finally {
            stopSelf()
        }
    }

    private fun removeForegroundNotification() {
        if (!foreground) return
        if (Build.VERSION.SDK_INT >= 24) stopForeground(STOP_FOREGROUND_REMOVE)
        else @Suppress("DEPRECATION") stopForeground(true)
        foreground = false
    }

    override fun onDestroy() {
        destroyed = true
        handler.removeCallbacks(permissionCheck)
        tts?.shutdown()
        tts = null
        try {
            removeForegroundNotification()
        } catch (error: RuntimeException) {
            Log.e(TAG, "销毁朗读服务时移除通知失败", error)
        }
        EbookSpeechHost.onServiceDestroyed(this)
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null
}
