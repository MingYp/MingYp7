/*
 * 职责：用户可见的闹钟 mediaPlayback 前台服务，合并声音/振动并托管当前响铃 live map。
 * 对外入口：已校验的 exact alarm receiver；AlarmHost 的完整快照与全部停止/稍后控制。
 * 取舍：一份 MediaPlayer，不同项目各自最多响 5 分钟（elapsedRealtime）；最后一项结束
 *       立即释放声音、焦点、振动和唤醒锁。START_NOT_STICKY 不复活旧响铃，不持有 FlutterEngine。
 */
package com.love.mingyp

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Intent
import android.content.pm.ServiceInfo
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.media.MediaPlayer
import android.media.RingtoneManager
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.VibratorManager
import android.util.Log
import androidx.core.app.NotificationCompat

/** 本服务仅维护正在播放的系统资源与身份；启用、周期、稍后时间全部归 Dart。 */
class AlarmRingingService : Service() {
    companion object {
        const val ACTION_RING = "com.love.mingyp.alarm.RING"
        private const val MAX_RING_MS = 5L * 60L * 1_000L
        private const val TAG = "MingYpAlarmRinging"
    }

    /** 墙钟只供 Dart 展示，真正退出期限用单调时钟，避免用户校时延长或提前结束响铃。 */
    private data class LiveRing(val plan: AlarmPlan, val startedAt: Long, val elapsedDeadline: Long) {
        fun toMap(): Map<String, Any?> = mapOf(
            "id" to plan.id, "generation" to plan.generation, "title" to plan.title,
            "startedAt" to startedAt, "expiresAt" to startedAt + MAX_RING_MS,
        )
    }

    // ---------------- 实际响铃状态：同一项目不因重复投递重置 5 分钟 ----------------

    private val live = linkedMapOf<Int, LiveRing>()
    private val handler = Handler(Looper.getMainLooper())
    private val attributes = AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_ALARM)
        .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION).build()
    private lateinit var notifications: NotificationManager
    private lateinit var audio: AudioManager
    private var player: MediaPlayer? = null
    private var prepared = false
    private var hasFocus = false
    private var focusRequest: AudioFocusRequest? = null
    private var vibrator: Vibrator? = null
    private var vibrating = false
    private var wakeLock: PowerManager.WakeLock? = null
    private var foreground = false
    private var destroyed = false
    private var announced = false
    private val expire = Runnable { expireDueRings() }
    // 闹铃渐强：从低声开始每次加一点，约 8 秒到满音量，避免突然吓到用户。
    private var ringingVolume = 0f
    private val rampVolume = object : Runnable {
        override fun run() {
            // 播放器已释放、失焦或暂停时不再调整音量，也不继续排下一次。
            val current = player ?: return
            if (destroyed || !prepared || !hasFocus || !current.isPlaying) return
            ringingVolume = (ringingVolume + 0.09f).coerceAtMost(1f)
            try {
                current.setVolume(ringingVolume, ringingVolume)
            } catch (error: RuntimeException) {
                // 设置音量失败时停止渐强，不影响已开始的播放。
                return
            }
            // 还没到满音量时继续排队，满音量后停止。
            if (ringingVolume < 1f) handler.postDelayed(this, 800L)
        }
    }
    private val focusListener = AudioManager.OnAudioFocusChangeListener { change ->
        // 焦点回调统一到主线程；暂停仍保留 live 项与期限，不在失焦后重新延长播放。
        handler.post { handleFocus(change) }
    }

    override fun onCreate() {
        super.onCreate()
        notifications = getSystemService(NOTIFICATION_SERVICE) as NotificationManager
        audio = getSystemService(AUDIO_SERVICE) as AudioManager
        AlarmHost.registerService(this)
        try {
            createChannel()
            // 必须先立即进入 FGS，再做音频准备或 Flutter 事件；满足后台 exact exemption 与 5 秒窗口。
            enterForeground(createNotification(announce = false))
        } catch (error: RuntimeException) {
            AlarmHost.warn(this, "ringing", "闹钟前台服务启动失败：${error.message}")
            stopSelf()
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (destroyed || intent?.action != ACTION_RING) {
            if (live.isEmpty()) stopWhenEmpty()
            return START_NOT_STICKY
        }
        val id = intent.getIntExtra("id", -1)
        val generation = intent.getIntExtra("generation", -1)
        val kind = intent.getStringExtra("kind") ?: ""
        val expectedAt = intent.getLongExtra("expectedAt", -1L)
        val at = intent.getLongExtra("at", -1L)
        val elapsedAt = intent.getLongExtra("elapsedAt", -1L)
        val plan = AlarmHost.consumedPlan(this, id, generation, kind, expectedAt)
        val remaining = elapsedAt + MAX_RING_MS - SystemClock.elapsedRealtime()
        if (plan == null || at < 0L || elapsedAt < 0L || remaining <= 0L) {
            // 消费后配置改变或启动过期只能结束，不能因为迟到 Intent 重新响足五分钟。
            if (live.isEmpty()) stopWhenEmpty()
            return START_NOT_STICKY
        }
        try {
            if (!foreground) enterForeground(createNotification(announce = false))
            val existing = live[id]
            if (existing == null || existing.plan.generation != generation) {
                live[id] = LiveRing(plan, at, elapsedAt + MAX_RING_MS)
            }
            updateResources()
            AlarmHost.warn(this, "ringing", null)
        } catch (error: RuntimeException) {
            AlarmHost.warn(this, "ringing", "启动闹钟资源失败：${error.message}")
            live.remove(id)
            updateResourcesSafely()
        }
        // 系统杀死服务不要求重投旧 Intent；仍未来的闹钟由系统 AlarmManager 独立安排。
        return START_NOT_STICKY
    }

    /** 完整快照只用缺失或新代数清理旧 ring；单次触发后的空 nextAt 不代表用户停止。 */
    internal fun reconcile(plans: Map<Int, AlarmPlan>) {
        val changed = live.entries.removeAll { (id, ring) -> plans[id]?.generation != ring.plan.generation }
        if (changed) updateResourcesSafely()
    }

    internal fun ringMaps(): List<Map<String, Any?>> = live.values.map { it.toMap() }

    /** 抓取全部当前身份后立即释放资源；稍后十分钟的绝对目标由 Dart 对原始按下时刻计算。 */
    internal fun stopAllForControl(): List<Map<String, Int>> {
        val captured = live.values.map { mapOf("id" to it.plan.id, "generation" to it.plan.generation) }
        live.clear()
        updateResourcesSafely()
        return captured
    }

    private fun expireDueRings() {
        if (destroyed) return
        val now = SystemClock.elapsedRealtime()
        live.entries.removeAll { it.value.elapsedDeadline <= now }
        updateResourcesSafely()
    }

    private fun updateResourcesSafely() {
        try {
            updateResources()
        } catch (error: RuntimeException) {
            AlarmHost.warn(this, "ringing", "更新闹钟资源失败，已安全结束响铃：${error.message}")
            live.clear()
            stopWhenEmpty()
            AlarmHost.ringingChanged()
        }
    }

    private fun updateResources() {
        handler.removeCallbacks(expire)
        if (live.isEmpty()) {
            stopWhenEmpty()
        } else {
            val now = SystemClock.elapsedRealtime()
            val nearest = live.values.minOf { it.elapsedDeadline }
            handler.postDelayed(expire, (nearest - now).coerceAtLeast(0L))
            holdWakeLock(live.values.maxOf { it.elapsedDeadline } - now)
            val firstAnnouncement = !announced
            notifications.notify(AlarmHost.NOTIFICATION_ID, createNotification(announce = firstAnnouncement))
            announced = true
            startAudioIfNeeded()
            updateVibration()
        }
        AlarmHost.ringingChanged()
    }

    // ---------------- 一份闹铃音频：先 FGS、后焦点，异步准备避免堵塞主线程 ----------------

    @Suppress("DEPRECATION")
    private fun requestFocus(): Boolean {
        if (hasFocus) return true
        val result = if (Build.VERSION.SDK_INT >= 26) {
            val request = focusRequest ?: AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT)
                .setAudioAttributes(attributes).setAcceptsDelayedFocusGain(false)
                .setOnAudioFocusChangeListener(focusListener, handler).build().also { focusRequest = it }
            audio.requestAudioFocus(request)
        } else {
            audio.requestAudioFocus(focusListener, AudioManager.STREAM_ALARM, AudioManager.AUDIOFOCUS_GAIN_TRANSIENT)
        }
        hasFocus = result == AudioManager.AUDIOFOCUS_REQUEST_GRANTED
        return hasFocus
    }

    private fun startAudioIfNeeded() {
        if (player != null || live.isEmpty() || !foreground) return
        if (!requestFocus()) {
            AlarmHost.warn(this, "audio", "系统未授予闹钟音频焦点，声音暂不可用；通知与已开启的振动仍保留。")
            return
        }
        val created = MediaPlayer()
        player = created
        try {
            created.setAudioAttributes(attributes)
            created.isLooping = true
            // 优先播放该闹钟自定义的铃声 URI；为空时才用系统默认闹铃。
            val custom = live.values.firstOrNull()?.plan?.ringtoneUri?.trim().orEmpty()
            val uri = if (custom.isNotEmpty()) {
                Uri.parse(custom)
            } else {
                // 系统默认闹铃 URI 由系统解析，不把其它功能的提示音当成第二份闹铃。
                RingtoneManager.getActualDefaultRingtoneUri(this, RingtoneManager.TYPE_ALARM)
                    ?: RingtoneManager.getDefaultUri(RingtoneManager.TYPE_ALARM)
            }
            created.setDataSource(this, uri)
            created.setOnPreparedListener { ready ->
                if (player !== ready || destroyed || live.isEmpty()) return@setOnPreparedListener
                prepared = true
                if (hasFocus) {
                    try {
                        // 准备完成后从低声开始播放并启动渐强。
                        startRingingPlayback(ready)
                        AlarmHost.warn(this, "audio", null)
                    } catch (error: RuntimeException) {
                        AlarmHost.warn(this, "audio", "播放系统闹铃失败：${error.message}")
                        releaseAudio()
                    }
                }
            }
            created.setOnErrorListener { failed, what, extra ->
                if (player === failed) {
                    AlarmHost.warn(this, "audio", "系统默认闹铃无法播放（$what/$extra），请检查系统闹铃设置。")
                    releaseAudio()
                }
                true
            }
            created.prepareAsync()
        } catch (error: Exception) {
            AlarmHost.warn(this, "audio", "读取系统默认闹铃失败：${error.message}")
            releaseAudio()
        }
    }

    private fun handleFocus(change: Int) {
        if (destroyed || live.isEmpty()) return
        try {
            when (change) {
                AudioManager.AUDIOFOCUS_GAIN -> {
                    hasFocus = true
                    if (prepared) {
                        player?.let { ready ->
                            // 重新获得焦点后从低声恢复播放，避免突然满音量。
                            startRingingPlayback(ready)
                            AlarmHost.warn(this, "audio", null)
                        }
                    } else if (player == null) {
                        // 异步准备成功后再清警告，不能先抹掉读取默认闹铃失败的真实原因。
                        startAudioIfNeeded()
                    }
                }
                AudioManager.AUDIOFOCUS_LOSS, AudioManager.AUDIOFOCUS_LOSS_TRANSIENT,
                AudioManager.AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK -> {
                    // 闹铃不混播/降音量抢占其它音频；失焦暂停，有焦点恢复时继续但不延长期限。
                    hasFocus = false
                    if (prepared && player?.isPlaying == true) player?.pause()
                    AlarmHost.warn(this, "audio", "闹钟音频焦点被系统收回，当前声音已暂停。")
                }
            }
        } catch (error: RuntimeException) {
            AlarmHost.warn(this, "audio", "处理闹钟音频焦点失败：${error.message}")
            releaseAudio()
        }
    }

    /**
     * 从最小音量开始播放并排队渐强；只在已准备且仍有焦点时由调用方调用。
     * 渐强不修改系统闹钟音量，仅调整本次 MediaPlayer 的左右声道音量。
     */
    private fun startRingingPlayback(ready: MediaPlayer) {
        handler.removeCallbacks(rampVolume)
        ringingVolume = 0.08f
        try {
            ready.setVolume(ringingVolume, ringingVolume)
        } catch (error: RuntimeException) {
            // 设初始音量失败仍尝试播放，后续渐强会再试。
            AlarmHost.warn(this, "audio", "设置闹铃初始音量失败：${error.message}")
        }
        ready.start()
        handler.postDelayed(rampVolume, 800L)
    }

    @Suppress("DEPRECATION")
    private fun releaseAudio() {
        val old = player
        player = null
        prepared = false
        hasFocus = false
        // 释放播放器前停止渐强排队并复位音量，下一次响铃重新从小声开始。
        handler.removeCallbacks(rampVolume)
        ringingVolume = 0f
        try {
            old?.setOnPreparedListener(null)
            old?.setOnErrorListener(null)
            old?.release()
        } catch (error: RuntimeException) {
            Log.e(TAG, "释放闹钟播放器失败", error)
        }
        try {
            if (Build.VERSION.SDK_INT >= 26) focusRequest?.let { audio.abandonAudioFocusRequest(it) }
            else audio.abandonAudioFocus(focusListener)
        } catch (error: RuntimeException) {
            Log.e(TAG, "释放闹钟音频焦点失败", error)
        }
        focusRequest = null
    }

    // ---------------- 振动与有界唤醒：只有存在需要它们的 live 项才占用资源 ----------------

    @Suppress("DEPRECATION")
    private fun updateVibration() {
        val needed = live.values.any { it.plan.vibrate }
        if (!needed) {
            cancelVibration()
            return
        }
        if (vibrating) return
        try {
            val target = vibrator ?: (if (Build.VERSION.SDK_INT >= 31) {
                (getSystemService(VIBRATOR_MANAGER_SERVICE) as VibratorManager).defaultVibrator
            } else {
                getSystemService(VIBRATOR_SERVICE) as Vibrator
            }).also { vibrator = it }
            if (!target.hasVibrator()) {
                AlarmHost.warn(this, "vibration", "此设备没有可用振动器，闹钟仅使用声音与通知。")
                return
            }
            val pattern = longArrayOf(0L, 600L, 600L)
            if (Build.VERSION.SDK_INT >= 26) target.vibrate(VibrationEffect.createWaveform(pattern, 0), attributes)
            else target.vibrate(pattern, 0, attributes)
            vibrating = true
            AlarmHost.warn(this, "vibration", null)
        } catch (error: RuntimeException) {
            AlarmHost.warn(this, "vibration", "闹钟振动不可用：${error.message}")
        }
    }

    private fun cancelVibration() {
        vibrating = false
        try {
            vibrator?.cancel()
        } catch (error: RuntimeException) {
            Log.e(TAG, "停止闹钟振动失败", error)
        }
    }

    private fun holdWakeLock(remaining: Long) {
        val lock = wakeLock ?: (getSystemService(POWER_SERVICE) as PowerManager)
            .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "mingyp:alarmRinging").apply {
                setReferenceCounted(false)
            }.also { wakeLock = it }
        // 每次更新只覆盖到当前最晚项目的单调期限；超时保险不允许服务错误时无限占用 CPU。
        lock.acquire(remaining.coerceIn(1L, MAX_RING_MS) + 1_000L)
    }

    private fun releaseWakeLock() {
        try {
            wakeLock?.takeIf { it.isHeld }?.release()
        } catch (error: RuntimeException) {
            Log.e(TAG, "释放响铃唤醒锁失败", error)
        }
        wakeLock = null
    }

    // ---------------- 静音通知通道与锁屏入口：声音唯一来源是 MediaPlayer ----------------

    private fun createChannel() {
        if (Build.VERSION.SDK_INT < 26) return
        val channel = NotificationChannel(AlarmHost.NOTIFICATION_CHANNEL, "闹钟响铃", NotificationManager.IMPORTANCE_HIGH).apply {
            description = "显示正在响铃的闹钟及全部停止/稍后操作；声音由系统默认闹铃播放器负责。"
            setSound(null, null)
            enableVibration(false)
            lockscreenVisibility = Notification.VISIBILITY_PUBLIC
        }
        notifications.createNotificationChannel(channel)
    }

    private fun createNotification(announce: Boolean): Notification {
        val open = PendingIntent.getActivity(
            this, AlarmHost.NOTIFICATION_ID,
            Intent(this, MainActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP)
                .putExtra(AlarmHost.EXTRA_OPEN_ALARM, true),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val text = live.values.joinToString("\n") { it.plan.title.ifBlank { "闹钟" } }.ifEmpty { "正在启动闹钟…" }
        val builder = NotificationCompat.Builder(this, AlarmHost.NOTIFICATION_CHANNEL)
            .setSmallIcon(android.R.drawable.ic_lock_idle_alarm)
            .setContentTitle(if (live.size > 1) "${live.size} 个闹钟正在响铃" else "闹钟响铃")
            .setContentText(text).setStyle(NotificationCompat.BigTextStyle().bigText(text))
            .setContentIntent(open).setCategory(NotificationCompat.CATEGORY_ALARM)
            .setPriority(NotificationCompat.PRIORITY_MAX).setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
            .setOngoing(true).setAutoCancel(false).setOnlyAlertOnce(!announce)
            .setSound(null).setVibrate(null)
            .addAction(android.R.drawable.ic_media_pause, "停止全部", controlPending(AlarmControlReceiver.ACTION_STOP))
            .addAction(android.R.drawable.ic_popup_sync, "全部稍后 10 分钟", controlPending(AlarmControlReceiver.ACTION_SNOOZE))
        // API 34+ 不把 USE_FULL_SCREEN_INTENT 声明当成已授权；未获准仍保留声音/振动/普通通知。
        if (announce && live.isNotEmpty() && AlarmHost.canFullScreen(this)) builder.setFullScreenIntent(open, true)
        return builder.build()
    }

    private fun controlPending(action: String): PendingIntent = PendingIntent.getBroadcast(
        this, AlarmHost.NOTIFICATION_ID, Intent(this, AlarmControlReceiver::class.java).setAction(action),
        PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
    )

    private fun enterForeground(notification: Notification) {
        if (Build.VERSION.SDK_INT >= 29) {
            startForeground(AlarmHost.NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK)
        } else {
            startForeground(AlarmHost.NOTIFICATION_ID, notification)
        }
        foreground = true
    }

    private fun stopWhenEmpty() {
        handler.removeCallbacks(expire)
        releaseAudio()
        cancelVibration()
        releaseWakeLock()
        announced = false
        try {
            if (foreground) {
                if (Build.VERSION.SDK_INT >= 24) stopForeground(STOP_FOREGROUND_REMOVE)
                else @Suppress("DEPRECATION") stopForeground(true)
            }
        } catch (error: RuntimeException) {
            AlarmHost.warn(this, "ringing", "移除闹钟前台通知失败，音频已释放：${error.message}")
        } finally {
            // 即使系统通知清理失败也必须结束服务，不能留下没有 live 项的常驻 FGS。
            foreground = false
            stopSelf()
        }
    }

    override fun onDestroy() {
        destroyed = true
        live.clear()
        stopWhenEmpty()
        AlarmHost.unregisterService(this)
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null
}
