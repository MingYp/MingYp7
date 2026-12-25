// ─────────────────────────────────────────────────────────────
// 职责：本地与在线音乐播放的原生前台服务与 MediaSession：MediaPlayer 播放（支持 URL 与请求头）、队列与模式、
//       音频焦点/耳机拔出暂停、媒体通知与锁屏控制、播放进度快照广播。
// 入口：MusicHost 的播放命令与通知/媒体键 Intent；服务启动后先进入 mediaPlayback 前台。
// 取舍：队列与播放状态只活在服务内，Dart 界面只是镜像；离开页面、锁屏或划走任务
//       仍可继续播放。START_NOT_STICKY，进程被杀后不恢复旧队列或旧进度。
//       单曲循环只用于自动结束，手动下一首仍按模式切歌；顺序播完释放服务。
// ─────────────────────────────────────────────────────────────
package com.love.mingyp

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ServiceInfo
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.media.MediaMetadata
import android.media.MediaPlayer
import android.media.session.MediaSession
import android.media.session.PlaybackState
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.util.Log

/** 音乐播放服务：所有播放资源与队列只在主线程访问。 */
class MusicPlaybackService : Service() {
    // ---------------- 协议与常量 ----------------
    companion object {
        const val ACTION_ENSURE = "com.love.mingyp.music.ENSURE"
        const val ACTION_TOGGLE = "com.love.mingyp.music.TOGGLE"
        const val ACTION_NEXT = "com.love.mingyp.music.NEXT"
        const val ACTION_PREVIOUS = "com.love.mingyp.music.PREVIOUS"
        const val ACTION_STOP = "com.love.mingyp.music.STOP"
        private const val NOTIFICATION_ID = 920001
        private const val CHANNEL_ID = "music_playback"
        private const val TAG = "MingYpMusicPlayback"
        private const val TICK_MS = 500L
    }

    /** 播放模式；id 与 Dart 的 MusicPlayMode.id 一致。 */
    private enum class PlayMode(val id: String) {
        SEQUENCE("sequence"),
        REPEAT_ALL("repeatAll"),
        REPEAT_ONE("repeatOne"),
        SHUFFLE("shuffle");

        companion object {
            /** 未知或缺失的模式值回落到列表循环，与 Dart 默认一致。 */
            fun fromId(id: String?): PlayMode =
                entries.firstOrNull { it.id == id } ?: REPEAT_ALL
        }
    }

    /** 原生队列条目；path 为稳定标识（在线歌用 qq://songmid），playUrl 为实际拉流地址。 */
    private data class TrackInfo(
        val path: String,
        val title: String,
        val artist: String,
        val album: String,
        val durationMs: Long,
        val coverPath: String?,
        val lrc: String?,
        val source: String = "local",
        val playUrl: String? = null,
        val headers: Map<String, String> = emptyMap(),
    ) {
        /** 推给 Dart 的歌曲快照；不携带 playUrl/headers，避免临时链接和请求头在快照里扩散。 */
        fun toMap(): Map<String, Any?> = mapOf(
            "path" to path,
            "title" to title,
            "artist" to artist,
            "album" to album,
            "durationMs" to durationMs,
            "coverPath" to coverPath,
            "lrc" to lrc,
            "source" to source,
        )
    }

    // ---------------- 服务与音频资源 ----------------

    private val handler = Handler(Looper.getMainLooper())
    private lateinit var notifications: NotificationManager
    private lateinit var audioManager: AudioManager
    private lateinit var wakeLock: PowerManager.WakeLock
    private var session: MediaSession? = null
    private var player: MediaPlayer? = null
    private var queue: List<TrackInfo> = emptyList()
    private var index: Int = -1
    private var mode: PlayMode = PlayMode.REPEAT_ALL
    private var prepared = false
    private var playing = false
    private var pendingAutoplay = false
    private var pendingPositionMs = 0L
    private var hasFocus = false
    private var resumeOnFocusGain = false
    private var focusRequest: AudioFocusRequest? = null
    private var destroyed = false
    private var foreground = false
    private var tickerRunning = false
    private var noisyRegistered = false
    private var coverCachePath: String? = null
    private var coverCache: Bitmap? = null

    /** 播放中的 500ms 进度推送；只推位置，不重复携带歌词正文。 */
    private val ticker = object : Runnable {
        /** 每次定时触发只推进位置；暂停或销毁后自动停止下一轮调度。 */
        override fun run() {
            // 已销毁或已暂停时结束循环，不再发状态。
            if (destroyed || !playing) {
                tickerRunning = false
                return
            }
            // 高频快照不带 track，界面沿用当前歌曲只推进度。
            MusicHost.onPlaybackState(snapshot(includeTrack = false))
            handler.postDelayed(this, TICK_MS)
        }
    }

    /** 音频焦点变化统一切回主线程处理，避免 MediaPlayer 跨线程状态竞争。 */
    private val focusListener = AudioManager.OnAudioFocusChangeListener { change ->
        handler.post { handleFocusChange(change) }
    }

    /** 耳机拔出/蓝牙断开时暂停，避免突然从外放继续播放。 */
    private val noisyReceiver = object : BroadcastReceiver() {
        /** 系统广播耳机断开时把播放暂停，保留当前歌曲与进度。 */
        override fun onReceive(context: Context?, intent: Intent?) {
            // 只响应系统定义的 becoming noisy，其他广播忽略。
            if (intent?.action != AudioManager.ACTION_AUDIO_BECOMING_NOISY) return
            // 只在正在播放时暂停；已经暂停时不重复发状态。
            if (playing) pausePlayback()
        }
    }

    /** 播放音频属性：媒体用途、音乐内容，让系统按媒体音量与焦点策略管理。 */
    private val audioAttributes: AudioAttributes = AudioAttributes.Builder()
        .setUsage(AudioAttributes.USAGE_MEDIA)
        .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC)
        .build()

    // ---------------- 生命周期 ----------------

    /** 服务创建：初始化通知、音频焦点与播放器依赖，并立即进入 mediaPlayback 前台。 */
    override fun onCreate() {
        super.onCreate()
        notifications = getSystemService(NOTIFICATION_SERVICE) as NotificationManager
        audioManager = getSystemService(AUDIO_SERVICE) as AudioManager
        wakeLock = (getSystemService(POWER_SERVICE) as PowerManager)
            .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "MingYpMusic:playback")
            .apply { setReferenceCounted(false) }
        createChannel()
        createSession()
        registerNoisyReceiver()
        // 服务创建后立即进入 mediaPlayback 前台，避免 startForegroundService 超时。
        try {
            // startForegroundService 启动后必须立即进入前台，不能等 Dart 首帧或媒体准备。
            enterForeground(createNotification())
        } catch (error: RuntimeException) {
            // 前台启动失败时提示用户并结束空服务，避免留在后台占用资源。
            MusicHost.onPlaybackWarning("音乐前台服务启动失败：${error.message}")
            stopSelf()
            return
        }
        // 前台已显示再通知宿主，宿主随后按顺序下发排队命令。
        MusicHost.onServiceCreated(this)
    }

    /** 处理通知/宿主 Intent：按动作分发播放控制，未知动作在无队列时收尾。 */
    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        // 已进入销毁流程时不再处理任何 Intent，避免复活旧队列。
        if (destroyed) return START_NOT_STICKY
        when (intent?.action) {
            // ACTION_ENSURE 只负责确保服务在前台创建，命令由宿主随后直接调用。
            ACTION_ENSURE -> Unit
            // 通知栏播放/暂停按钮：与主界面走同一套状态机。
            ACTION_TOGGLE -> toggle()
            // 通知下一首按钮按用户手动切歌处理。
            ACTION_NEXT -> next(user = true)
            // 通知上一首按钮沿用 3 秒内切歌、超过 3 秒回开头的规则。
            ACTION_PREVIOUS -> previous()
            // 通知停止按钮结束播放并移除媒体通知。
            ACTION_STOP -> stopPlayback(stopService = true)
            // 未知动作在没有队列时结束服务，不让空服务常驻。
            else -> if (queue.isEmpty() && player == null) stopSelf()
        }
        // 不自动恢复旧播放；用户下次点歌由主界面重新下发队列。
        return START_NOT_STICKY
    }

    /** 服务不提供 Binder 绑定，所有控制经宿主、通知按钮和 MediaSession 到达。 */
    override fun onBind(intent: Intent?): IBinder? = null

    /** 服务销毁：释放播放器、MediaSession、耳机监听与前台通知。 */
    override fun onDestroy() {
        destroyed = true
        handler.removeCallbacksAndMessages(null)
        releasePlayer()
        // 先停用并释放系统媒体会话，失败时仍继续清理其它资源。
        try {
            session?.isActive = false
            session?.release()
        } catch (error: RuntimeException) {
            // 释放系统会话失败时仍继续清理其它资源。
            Log.e(TAG, "释放 MediaSession 失败", error)
        }
        session = null
        // 只有确实注册过耳机广播才尝试注销，避免未注册异常。
        if (noisyRegistered) {
            // 注销系统耳机广播监听，失败只记录日志不阻断服务结束。
            try {
                unregisterReceiver(noisyReceiver)
            } catch (error: RuntimeException) {
                // 注销失败只记日志，服务仍会正常结束。
                Log.e(TAG, "注销耳机广播失败", error)
            }
            noisyRegistered = false
        }
        // 退出媒体前台并移除常驻通知，失败时仍继续通知清理与宿主回调。
        try {
            // Android 7 起使用显式停止前台并移除通知，旧系统用旧布尔参数。
            if (Build.VERSION.SDK_INT >= 24) stopForeground(STOP_FOREGROUND_REMOVE)
            else @Suppress("DEPRECATION") stopForeground(true)
        } catch (error: RuntimeException) {
            // 退出前台异常不阻断通知清理和宿主回调。
            Log.e(TAG, "退出前台失败", error)
        }
        notifications.cancel(NOTIFICATION_ID)
        MusicHost.onServiceDestroyed(this)
        super.onDestroy()
    }

    // ---------------- 命令入口 ----------------

    /** 执行宿主转发的播放命令；参数由 Dart 组装，原生只做类型校验与播放。 */
    fun command(arguments: Map<*, *>) {
        // 服务已经销毁时拒绝新人命令，防止操作已释放的播放器。
        if (destroyed) throw IllegalStateException("音乐服务已结束")
        when (val op = arguments["op"] as? String) {
            // setQueue：导入/删除或点歌时整批替换队列。
            "setQueue" -> setQueue(arguments)
            // playIndex：从指定下标开始自动播放。
            "playIndex" -> {
                val target = (arguments["index"] as? Number)?.toInt() ?: 0
                startTrack(target, autoplay = true)
            }
            // toggle/play/pause：主界面与悬浮窗的播放按钮。
            "toggle" -> toggle()
            "play" -> play()
            "pause" -> pausePlayback()
            // next/previous：切歌，上一首保留 3 秒回开头行为。
            "next" -> next(user = true)
            "previous" -> previous()
            // seek：准备前记录待跳位置，准备后再应用。
            "seek" -> seekTo((arguments["positionMs"] as? Number)?.toLong() ?: 0L)
            // setMode：切换顺序/循环/随机模式，不重启当前歌曲。
            "setMode" -> setMode(arguments["mode"] as? String)
            // replaceOnlineStream：Dart 取到在线地址或重取成功后替换当前流并从指定进度续播。
            "replaceOnlineStream" -> replaceOnlineStream(arguments)
            // updateTrackMeta：在线歌词或封面异步就绪后更新队列项展示字段，不打断播放。
            "updateTrackMeta" -> updateTrackMeta(arguments)
            // stop：清空队列、结束前台并停止服务。
            "stop" -> stopPlayback(stopService = true)
            // 未知命令直接抛错，由宿主转成可读消息而不是静默忽略。
            else -> throw IllegalArgumentException("未知播放命令：$op")
        }
    }

    /** 替换队列：自动播放时从指定下标开始，保留当前歌曲时只更新队列和下标。 */
    private fun setQueue(arguments: Map<*, *>) {
        val parsed = parseQueue(arguments["queue"])
        val requestedMode = arguments["mode"] as? String
        // 命令携带模式时一并更新，避免切歌与模式切换分两次往返。
        if (requestedMode != null) mode = PlayMode.fromId(requestedMode)
        // 空队列意味着没有可播放内容，直接停止并释放服务。
        if (parsed.isEmpty()) {
            stopPlayback(stopService = true)
            return
        }
        val autoplay = arguments["autoplay"] == true
        val oldPath = currentTrack()?.path
        val keepPath = arguments["currentPath"] as? String ?: oldPath
        val requestedIndex = ((arguments["index"] as? Number)?.toInt() ?: 0)
            .coerceIn(0, parsed.lastIndex)
        queue = parsed
        // 非自动播放用于导入/删除后的队列同步，目标是保留原歌曲和进度。
        if (!autoplay) {
            // 有要保留的歌曲时按路径找新队列中的位置。
            if (keepPath != null) {
                val keepIndex = parsed.indexOfFirst { it.path == keepPath }
                // 当前歌曲仍在队列里：只改下标与队列，不重启 MediaPlayer。
                if (keepIndex >= 0) {
                    index = keepIndex
                    publishState(includeTrack = true)
                    updateSession()
                    updateNotification()
                    return
                }
                // 当前歌曲已被删除：没有可保留的播放，立即停止并结束服务。
                stopPlayback(stopService = true)
                return
            }
            // 尚无当前歌曲也没要求自动播放时只记录队列与默认下标。
            index = requestedIndex
            publishState(includeTrack = true)
            return
        }
        // 自动播放：从合法下标开始重新准备并播放。
        index = requestedIndex
        startTrack(requestedIndex, autoplay = true)
    }

    /** 把 Dart 传来的队列解析成原生条目；缺少 path 的项丢弃，在线未取链项允许 playUrl 暂空。 */
    private fun parseQueue(raw: Any?): List<TrackInfo> {
        val list = raw as? List<*> ?: return emptyList()
        return list.mapNotNull { item ->
            // 非 Map 的条目结构不完整，直接跳过。
            val map = item as? Map<*, *> ?: return@mapNotNull null
            val path = (map["path"] as? String)?.trim().orEmpty()
            // 没有稳定标识的条目无法追踪与保留进度，直接忽略。
            if (path.isEmpty()) return@mapNotNull null
            TrackInfo(
                path = path,
                title = (map["title"] as? String).orEmpty(),
                artist = (map["artist"] as? String).orEmpty(),
                album = (map["album"] as? String).orEmpty(),
                durationMs = (map["durationMs"] as? Number)?.toLong() ?: 0L,
                coverPath = map["coverPath"] as? String,
                lrc = map["lrc"] as? String,
                source = (map["source"] as? String)?.trim()?.ifEmpty { "local" } ?: "local",
                playUrl = (map["playUrl"] as? String)?.trim()?.takeIf { it.isNotEmpty() },
                headers = parseHeaders(map["headers"]),
            )
        }
    }

    /** 把 Dart Map 里的字符串请求头安全转成 Map<String, String>；非字符串项跳过。 */
    private fun parseHeaders(raw: Any?): Map<String, String> {
        val map = raw as? Map<*, *> ?: return emptyMap()
        val result = LinkedHashMap<String, String>()
        // 逐个过滤空键与非字符串值，防止 MethodChannel 脏类型让 setDataSource 抛异常。
        for ((key, value) in map) {
            if (key is String && key.isNotBlank() && value is String) result[key] = value
        }
        return result
    }

    /** 替换指定在线曲目（按 path 定位，忽略迟到的旧队列结果）的播放地址并重新准备播放。 */
    private fun replaceOnlineStream(arguments: Map<*, *>) {
        val path = (arguments["path"] as? String)?.trim().orEmpty()
        val target = if (path.isNotEmpty()) queue.indexOfFirst { it.path == path } else -1
        // 队列里已找不到这首歌（例如用户已手动切歌或换队列）时忽略迟到结果。
        if (target < 0 || target !in queue.indices) return
        val playUrl = (arguments["playUrl"] as? String)?.trim().orEmpty()
        if (playUrl.isEmpty()) return
        val headers = parseHeaders(arguments["headers"])
        val positionMs = (arguments["positionMs"] as? Number)?.toLong() ?: 0L
        val autoplay = arguments["autoplay"] == true
        // 只更新目标项的临时地址与请求头，其余队列项保持不变。
        queue = queue.toMutableList().apply {
            set(target, queue[target].copy(playUrl = playUrl, headers = headers))
        }
        startTrack(target, autoplay = autoplay, positionMs = positionMs)
    }

    /** 更新队列中指定 path 的歌词与封面路径；更新当前项时同步刷新通知和推送快照。 */
    private fun updateTrackMeta(arguments: Map<*, *>) {
        val path = (arguments["path"] as? String)?.trim().orEmpty()
        if (path.isEmpty()) return
        val target = queue.indexOfFirst { it.path == path }
        if (target < 0 || target !in queue.indices) return
        val existing = queue[target]
        val newCover = if (arguments.containsKey("coverPath")) arguments["coverPath"] as? String else existing.coverPath
        val newLrc = if (arguments.containsKey("lrc")) arguments["lrc"] as? String else existing.lrc
        queue = queue.toMutableList().apply {
            set(target, existing.copy(coverPath = newCover, lrc = newLrc))
        }
        // 只有更新的是当前播放项才立即重推 track 并刷新媒体通知。
        if (target == index) {
            publishState(includeTrack = true)
            updateSession()
            updateNotification()
        }
    }

    // ---------------- 播放控制 ----------------

    /** 开始播放第 [target] 首；[autoplay] 为假时只准备并停在首帧。 */
    private fun startTrack(target: Int, autoplay: Boolean, positionMs: Long = 0L) {
        // 队列为空时没有可准备的媒体。
        if (queue.isEmpty()) return
        val safeIndex = target.coerceIn(0, queue.lastIndex)
        releasePlayer()
        index = safeIndex
        pendingAutoplay = autoplay
        pendingPositionMs = positionMs.coerceAtLeast(0L)
        val info = queue[safeIndex]
        // 在线项还没有可用 playUrl（自动切歌到了未预解析曲目）时先向 Dart 请求取链，不创建空 MediaPlayer。
        if (info.source == "qq" && info.playUrl.isNullOrBlank()) {
            val delivered = MusicHost.onOnlineTrackNeeded(
                index,
                info.path,
                info.title,
                pendingPositionMs,
                pendingAutoplay,
            )
            publishState(includeTrack = true)
            updateSession()
            updateNotification()
            // 主界面未连接无法取链时保持暂停并给出警告，不崩溃也不无限重试。
            if (!delivered) {
                MusicHost.onPlaybackWarning("无法获取「${info.title}」的在线地址：请回到音乐页重试")
            }
            return
        }
        val media = MediaPlayer()
        player = media
        // 初始化播放器并异步准备；同步失败由 catch 统一提示并回退到未准备状态。
        try {
            media.setAudioAttributes(audioAttributes)
            // 有 playUrl 用临时流地址拉流并附防盗链请求头；本地歌照旧按文件路径播放。
            val sourceUrl = info.playUrl?.takeIf { it.isNotBlank() } ?: info.path
            if (sourceUrl.startsWith("http://") || sourceUrl.startsWith("https://")) {
                // Android 8+ 使用 Context/Uri/headers 三参重载；更老的 24~25 系统退化为仅 URL 拉流。
                if (Build.VERSION.SDK_INT >= 26) {
                    media.setDataSource(applicationContext, Uri.parse(sourceUrl), info.headers)
                } else {
                    media.setDataSource(sourceUrl)
                }
            } else {
                media.setDataSource(sourceUrl)
            }
            media.setOnPreparedListener { mp ->
                // 播放器可能已被下一首替换，旧回调直接忽略。
                if (player === mp) onPrepared(mp)
            }
            media.setOnCompletionListener { mp ->
                // 旧播放器的完成回调不能推进当前队列。
                if (player === mp) onCompletion()
            }
            media.setOnErrorListener { mp, what, extra ->
                // 只处理当前播放器的错误；已替换的旧实例返回 true 即可。
                if (player === mp) onPlayerError(what, extra)
                true
            }
            media.prepareAsync()
        } catch (error: Exception) {
            // 本地文件丢失或解码器不支持等同步错误：提示并回到未准备状态。
            MusicHost.onPlaybackWarning("无法播放「${info.title.ifBlank { "未命名音频" }}」：${error.message}")
            releasePlayer()
            publishState(includeTrack = true)
            updateSession()
            updateNotification()
            return
        }
        publishState(includeTrack = true)
        updateSession()
        updateNotification()
    }

    /** MediaPlayer 出错：在线流交给 Dart 重取地址或跳下一首；本地文件照旧提示并停止服务。 */
    private fun onPlayerError(what: Int, extra: Int) {
        val info = currentTrack()
        // 在线流常见失败是临时链接过期/防盗链拒绝：保留队列并记录出错前进度，交给 Dart 决策。
        if (info != null && info.source == "qq") {
            val pos = currentPositionMs()
            val idx = index
            val title = info.title.ifBlank { "未命名音频" }
            releasePlayer()
            pendingPositionMs = pos
            publishState(includeTrack = true)
            updateSession()
            updateNotification()
            val delivered = MusicHost.onOnlinePlayError(idx, info.path, title, pos, what, extra)
            if (!delivered) {
                MusicHost.onPlaybackWarning("播放「$title」失败（错误码 $what/$extra），已暂停在线播放。")
            }
            return
        }
        val title = info?.title?.ifBlank { "未命名音频" } ?: "当前歌曲"
        MusicHost.onPlaybackWarning("播放「$title」失败（错误码 $what/$extra），已停止播放。")
        stopPlayback(stopService = true)
    }

    /** MediaPlayer 准备完成：应用待跳转位置，并按需立刻开始播放。 */
    private fun onPrepared(media: MediaPlayer) {
        prepared = true
        val seek = pendingPositionMs
        pendingPositionMs = 0L
        // 恢复同一首歌的进度时，在开始播放前跳转以减少可听见的错位。
        if (seek > 0L) {
            // 准备完成后应用待跳位置，异常只记录日志、继续按当前位置播放。
            try {
                media.seekTo(seek.coerceAtMost(Int.MAX_VALUE.toLong()).toInt())
            } catch (error: IllegalStateException) {
                // 跳转失败就从头播放，不阻断已经准备完成的歌曲。
                Log.e(TAG, "准备后跳转失败", error)
            }
        }
        // 用户点了播放就立即开始；仅同步队列的导入/删除不改播放状态。
        if (pendingAutoplay) {
            startPlayback()
        } else {
            // 只是准备歌曲或同步队列时保持暂停，并刷新界面、锁屏卡与通知。
            publishState(includeTrack = true)
            updateSession()
            updateNotification()
        }
    }

    /** 真正开始发声：先取音频焦点与唤醒锁，失败时保持暂停并提示。 */
    private fun startPlayback() {
        val media = player ?: return
        // 还没准备好时只记下播放意图，等 onPrepared 再启动。
        if (!prepared) {
            pendingAutoplay = true
            return
        }
        // 音乐播放必须获得音频焦点，避免与通话、其它播放器叠加出声。
        if (!requestFocus()) {
            MusicHost.onPlaybackWarning("未获得音频焦点，暂时无法播放。")
            playing = false
            publishState(includeTrack = true)
            updateSession()
            updateNotification()
            return
        }
        // 真正调用系统播放器开始发声；状态异常时由 catch 回退为暂停并提示。
        try {
            // 只有当前未在播放时才调用 start，避免重复启动打断音频输出。
            if (!media.isPlaying) media.start()
        } catch (error: IllegalStateException) {
            // 播放器状态异常时保持暂停并上报，不把未播放误报为播放中。
            MusicHost.onPlaybackWarning("开始播放失败：${error.message}")
            playing = false
            publishState(includeTrack = true)
            updateSession()
            updateNotification()
            return
        }
        playing = true
        acquireWakeLock()
        startTicker()
        publishState(includeTrack = true)
        updateSession()
        updateNotification()
    }

    /** 暂停播放；默认交出音频焦点，焦点丢失回调传 false 保留焦点等待恢复。 */
    private fun pausePlayback(abandonFocus: Boolean = true) {
        val media = player ?: return
        // 仅暂停确实在播放的播放器；状态异常时仍继续归位状态与释放资源。
        try {
            // 只在正在播放时调用 pause，避免对已暂停播放器重复操作。
            if (media.isPlaying) media.pause()
        } catch (error: IllegalStateException) {
            // 暂停调用异常时仍把状态归位并释放唤醒锁，避免界面停在播放中。
            Log.e(TAG, "暂停播放失败", error)
        }
        playing = false
        stopTicker()
        releaseWakeLock()
        // 用户主动暂停时不再占用音频焦点，让其它媒体可以播放。
        if (abandonFocus) this.abandonFocus()
        publishState(includeTrack = true)
        updateSession()
        updateNotification()
    }

    /** 播放/暂停切换；暂停在已准备歌曲上恢复，从未准备时从头准备。 */
    private fun toggle() {
        when {
            // 正在播放则暂停；已暂停且已准备则直接恢复，不重新缓冲。
            playing -> pausePlayback()
            prepared -> startPlayback()
            // 还没准备但已有队列时重新准备当前曲目。
            queue.isNotEmpty() -> startTrack(index.coerceAtLeast(0), autoplay = true)
            // 空队列没有可播放对象，保持停止状态。
            else -> Unit
        }
    }

    /** 播放：暂停中恢复，未准备时重新准备当前曲目。 */
    private fun play() {
        // 已经播放时不重复调用 start，避免打断当前音频输出。
        if (playing) return
        // 准备好时直接恢复；尚未准备且有队列时重新准备当前歌曲。
        if (prepared) startPlayback()
        else if (queue.isNotEmpty()) startTrack(index.coerceAtLeast(0), autoplay = true)
    }

    /** 自动完成时的下一首处理；顺序模式到末尾直接停止。 */
    private fun onCompletion() {
        // 队列被清空后没有下一首可推进，直接停止并结束服务。
        if (queue.isEmpty()) {
            stopPlayback(stopService = true)
            return
        }
        when (mode) {
            // 单曲循环：回到开头并保持播放。
            PlayMode.REPEAT_ONE -> {
                // 先把当前播放器位置归零，失败时只记录日志并继续尝试恢复播放。
                try {
                    player?.seekTo(0)
                } catch (error: IllegalStateException) {
                    // 回到开头失败时只记录日志，下面 startPlayback 会按当前状态恢复。
                    Log.e(TAG, "单曲循环回到开头失败", error)
                }
                startPlayback()
            }
            // 随机播放：从其它歌曲里随机选一首。
            PlayMode.SHUFFLE -> {
                val target = randomOtherIndex()
                // 有其它歌曲才切歌；只有一首时按无法随机处理并停止。
                if (target >= 0) startTrack(target, autoplay = true) else stopPlayback(true)
            }
            // 列表循环：末尾回到第一首。
            PlayMode.REPEAT_ALL -> startTrack((index + 1) % queue.size, autoplay = true)
            // 顺序播放：有下一首就继续，到末尾释放服务。
            PlayMode.SEQUENCE -> {
                // 不是最后一首时播下一首，否则结束前台服务。
                if (index + 1 < queue.size) startTrack(index + 1, autoplay = true)
                else stopPlayback(stopService = true)
            }
        }
    }

    /** 手动或自动切换下一首；[user] 表示来自按钮/媒体键而不是自然播完。 */
    private fun next(user: Boolean) {
        // 空队列没有可切换的目标。
        if (queue.isEmpty()) return
        // 随机模式每次从其它歌曲中选，避免连续重复同一首。
        if (mode == PlayMode.SHUFFLE) {
            val target = randomOtherIndex()
            // 只有一首时随机不到别的歌，保持当前播放不改变状态。
            if (target >= 0) startTrack(target, autoplay = true)
            return
        }
        // 后面还有歌曲时直接切到下一首。
        if (index + 1 < queue.size) {
            startTrack(index + 1, autoplay = true)
            return
        }
        // 列表循环在末尾回到开头。
        if (mode == PlayMode.REPEAT_ALL) {
            startTrack(0, autoplay = true)
            return
        }
        // 顺序/单曲循环的末尾自动结束后停止；单曲循环在下一首按钮上仍可回开头。
        if (!user) {
            stopPlayback(stopService = true)
        } else {
            // 手动点击下一首时重播当前曲目，避免末尾按钮变成无反馈。
            startTrack(index.coerceAtLeast(0), autoplay = true)
        }
    }

    /** 上一首：播放超过 3 秒先回本曲开头，否则切到上一首。 */
    private fun previous() {
        // 空队列没有上一首可切。
        if (queue.isEmpty()) return
        // 播放中超过 3 秒时按常见播放器行为先重播当前歌曲。
        if (labelPosition() > 3000L) {
            seekTo(0L)
            return
        }
        // 随机模式切到另一首；上一首与下一首共用同一个随机候选集合。
        if (mode == PlayMode.SHUFFLE) {
            val target = randomOtherIndex()
            // 只有一首时没有其它歌曲，保持当前播放。
            if (target >= 0) startTrack(target, autoplay = true)
            return
        }
        // 前面还有歌曲时直接切到上一首。
        if (index > 0) {
            startTrack(index - 1, autoplay = true)
            return
        }
        // 列表循环在第一首时回到最后一首。
        if (mode == PlayMode.REPEAT_ALL) {
            startTrack(queue.lastIndex, autoplay = true)
            return
        }
        // 顺序/单曲循环在第一首时后退只回到本曲开头。
        seekTo(0L)
    }

    /** 跳转到指定毫秒；准备前只记录待跳位置，准备完成后再应用。 */
    private fun seekTo(positionMs: Long) {
        val media = player ?: return
        // MediaPlayer 尚未准备时只缓存目标位置，等 onPrepared 再跳转。
        if (!prepared) {
            pendingPositionMs = positionMs.coerceAtLeast(0L)
            return
        }
        val total = durationMs()
        // 已知总时长时钳到结尾，未知时只保证不小于 0，避免跳到非法位置。
        val target = positionMs.coerceIn(0L, if (total > 0L) total else Long.MAX_VALUE)
        // MediaPlayer 跳转限制在 Int 范围，异常时保留原播放位置并记录日志。
        try {
            media.seekTo(target.coerceAtMost(Int.MAX_VALUE.toLong()).toInt())
        } catch (error: IllegalStateException) {
            // 跳转失败时保留原播放位置，只记录日志提醒排查。
            Log.e(TAG, "跳转播放位置失败", error)
            return
        }
        publishState(includeTrack = true)
        updateSession()
    }

    /** 切换播放模式；不重启当前歌曲。 */
    private fun setMode(id: String?) {
        mode = PlayMode.fromId(id)
        publishState(includeTrack = false)
        updateSession()
    }

    /** 随机选一首不是当前歌曲的曲目；只有一首时返回 -1。 */
    private fun randomOtherIndex(): Int {
        val count = queue.size
        // 一首歌无法随机到别的曲目，由调用方决定循环或停止。
        if (count <= 1) return -1
        val candidates = (0 until count).filter { it != index }
        return candidates.random()
    }

    /** 停止播放并清空队列；[stopService] 为真时同时退出前台并结束服务。 */
    private fun stopPlayback(stopService: Boolean) {
        releasePlayer()
        queue = emptyList()
        index = -1
        pendingAutoplay = false
        pendingPositionMs = 0L
        resumeOnFocusGain = false
        publishState(includeTrack = true)
        updateSession()
        // 需要结束服务时退出前台并移除媒体通知，否则保留通知供继续控制。
        if (stopService) {
            // 退出媒体前台；失败只记录日志，仍继续取消通知并结束服务。
            try {
                // Android 7 起使用显式移除，旧系统沿用旧布尔参数。
                if (Build.VERSION.SDK_INT >= 24) stopForeground(STOP_FOREGROUND_REMOVE)
                else @Suppress("DEPRECATION") stopForeground(true)
            } catch (error: RuntimeException) {
                // 退出前台失败只记日志，stopSelf 仍会结束服务。
                Log.e(TAG, "退出前台失败", error)
            }
            notifications.cancel(NOTIFICATION_ID)
            stopSelf()
        }
    }

    /** 释放 MediaPlayer 与音频资源；不主动发状态，由调用方决定新状态。 */
    private fun releasePlayer() {
        stopTicker()
        // 先重置播放器，失败只记日志，随后仍要调用 release 释放底层资源。
        try {
            player?.reset()
        } catch (error: IllegalStateException) {
            // 播放器可能已处于错误状态，重置失败仍继续 release。
            Log.e(TAG, "重置播放器失败", error)
        }
        // 释放底层 MediaPlayer；释放异常不能阻止清空引用与焦点。
        try {
            player?.release()
        } catch (error: RuntimeException) {
            // 释放异常不阻止清空引用与焦点，避免泄漏播放器对象。
            Log.e(TAG, "释放播放器失败", error)
        }
        player = null
        prepared = false
        playing = false
        abandonFocus()
        releaseWakeLock()
    }

    // ---------------- 音频焦点与唤醒锁 ----------------

    /** 请求音频焦点；已有焦点或系统授予时返回 true。 */
    private fun requestFocus(): Boolean {
        // 已经持有焦点时不重复请求，避免系统重复回调打扰状态。
        if (hasFocus) return true
        // 按系统版本选择 AudioFocusRequest 或旧监听器接口请求媒体焦点。
        val result = if (Build.VERSION.SDK_INT >= 26) {
            // Android 8 起用 AudioFocusRequest，缓存请求对象以便之后准确释放。
            val request = focusRequest ?: AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN)
                .setAudioAttributes(audioAttributes)
                .setOnAudioFocusChangeListener(focusListener)
                .build()
                .also { focusRequest = it }
            audioManager.requestAudioFocus(request)
        } else {
            // 旧系统使用旧的监听器重载，流类型为媒体音乐。
            @Suppress("DEPRECATION")
            audioManager.requestAudioFocus(
                focusListener,
                AudioManager.STREAM_MUSIC,
                AudioManager.AUDIOFOCUS_GAIN,
            )
        }
        hasFocus = result == AudioManager.AUDIOFOCUS_REQUEST_GRANTED
        return hasFocus
    }

    /** 交回音频焦点；没有焦点时不重复请求。 */
    private fun abandonFocus() {
        // 当前未持有焦点时无需向系统释放。
        if (!hasFocus) return
        hasFocus = false
        // 按请求时使用的系统版本 API 对称释放焦点。
        if (Build.VERSION.SDK_INT >= 26) {
            // Android 8 起释放缓存的 AudioFocusRequest。
            focusRequest?.let { audioManager.abandonAudioFocusRequest(it) }
        } else {
            // 旧系统按同一个监听器交还焦点。
            @Suppress("DEPRECATION")
            audioManager.abandonAudioFocus(focusListener)
        }
    }

    /** 处理焦点变化：永久失焦暂停，临时失焦暂停并等待恢复，可 duck 时降低音量。 */
    private fun handleFocusChange(change: Int) {
        // 服务已销毁时不再响应迟到的系统焦点回调。
        if (destroyed) return
        when (change) {
            // 永久失焦（通话/其它媒体长期占用）：暂停且不再自动恢复。
            AudioManager.AUDIOFOCUS_LOSS -> {
                resumeOnFocusGain = false
                hasFocus = false
                // 只在正在播放时暂停，已经暂停则保持现状。
                if (playing) pausePlayback(abandonFocus = false)
            }
            // 短暂失焦：记录当前是否播放，失去焦点后暂停并等恢复事件。
            AudioManager.AUDIOFOCUS_LOSS_TRANSIENT -> {
                resumeOnFocusGain = playing
                hasFocus = false
                // 正在播放则暂停并等待焦点恢复，不主动交出焦点。
                if (playing) pausePlayback(abandonFocus = false)
            }
            // 允许 duck：不暂停，只把播放器音量临时降到 25%。
            AudioManager.AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK -> {
                // 临时降低播放器音量，状态异常时只记录不改变暂停状态。
                try {
                    player?.setVolume(0.25f, 0.25f)
                } catch (error: IllegalStateException) {
                    // 播放器状态异常时忽略降音量失败，声音状态由系统管理。
                    Log.e(TAG, "降低音量失败", error)
                }
            }
            // 重新获得焦点：恢复音量，并在临时失焦前正在播放时自动恢复播放。
            AudioManager.AUDIOFOCUS_GAIN -> {
                hasFocus = true
                // 恢复系统媒体音量，失败只记录日志，仍继续判断是否需要自动恢复播放。
                try {
                    player?.setVolume(1f, 1f)
                } catch (error: IllegalStateException) {
                    // 恢复音量失败只记日志，仍尝试按需恢复播放。
                    Log.e(TAG, "恢复音量失败", error)
                }
                // 临时失焦前正在播放才恢复，不把用户主动暂停的歌曲重新播起来。
                if (resumeOnFocusGain) {
                    resumeOnFocusGain = false
                    if (prepared && !playing) startPlayback()
                }
            }
        }
    }

    /** 播放期间持有短时唤醒锁，防止熄屏后 CPU 休眠导致音频断续。 */
    private fun acquireWakeLock() {
        // 申请播放期间短时唤醒锁，失败不阻断音频播放。
        try {
            // 持有最多 10 分钟，避免异常退出时永久占用电池。
            if (!wakeLock.isHeld) wakeLock.acquire(10 * 60 * 1000L)
        } catch (error: RuntimeException) {
            // 唤醒锁申请失败不阻断播放，只记录日志供诊断。
            Log.e(TAG, "获取唤醒锁失败", error)
        }
    }

    /** 暂停/停止时释放唤醒锁，不在前台服务存活期间长期占用。 */
    private fun releaseWakeLock() {
        // 释放已持有的唤醒锁，异常时只记录日志避免影响暂停流程。
        try {
            // 只有系统报告持有中时才需要释放。
            if (wakeLock.isHeld) wakeLock.release()
        } catch (error: RuntimeException) {
            // 唤醒锁可能已被系统回收，释放失败只记录不抛出。
            Log.e(TAG, "释放唤醒锁失败", error)
        }
    }

    // ---------------- 进度计时与状态快照 ----------------

    /** 启动 500ms 进度推送；重复调用不叠加定时回调。 */
    private fun startTicker() {
        // 已有循环在跑时不重复 post，避免回调越积越多。
        if (tickerRunning) return
        tickerRunning = true
        handler.postDelayed(ticker, TICK_MS)
    }

    /** 停止进度推送；暂停、停止与释放播放器都会调用。 */
    private fun stopTicker() {
        tickerRunning = false
        handler.removeCallbacks(ticker)
    }

    /** 当前播放位置；未准备好或状态异常时返回最近待跳位置或 0。 */
    private fun currentPositionMs(): Long {
        val media = player ?: return if (pendingPositionMs > 0L) pendingPositionMs else 0L
        // 准备阶段的当前位置不可靠，直接当作 0 或待跳位置。
        if (!prepared) return pendingPositionMs.coerceAtLeast(0L)
        // 读取播放器实时位置，状态异常时用 0 兜底避免进度推送崩溃。
        return try {
            media.currentPosition.toLong().coerceAtLeast(0L)
        } catch (error: IllegalStateException) {
            // 播放器状态异常时用 0 兜底，避免进度推送把服务打崩。
            0L
        }
    }

    /** 播放标签位置；状态快照与 Sessions 共用同一个只读口径。 */
    private fun labelPosition(): Long = currentPositionMs()

    /** 当前总时长：优先 MediaPlayer 报告的时长，未准备时退回导入时的标签时长。 */
    private fun durationMs(): Long {
        val media = player
        // 只有已准备且播放器仍存在时才询问真实时长。
        if (prepared && media != null) {
            // 读取播放器报告的总时长，读取异常时退回导入时保存的标签时长。
            try {
                val duration = media.duration.toLong()
                // 播放器报告有效正时长时优先采用。
                if (duration > 0L) return duration
            } catch (error: IllegalStateException) {
                // 播放器状态异常时继续使用标签时长兜底。
            }
        }
        // 播放器不可用时退回导入时保存的时长，保证界面仍有总时长可展示。
        return currentTrack()?.durationMs ?: 0L
    }

    /** 当前队列项；下标越界或已停止时返回 null。 */
    private fun currentTrack(): TrackInfo? =
        // 只有下标仍在队列范围内才返回对应歌曲，否则视为没有当前曲目。
        if (index in queue.indices) queue[index] else null

    /** 生成状态快照；高频位置更新不携带 track 与歌词，减少通道负荷。 */
    private fun snapshot(includeTrack: Boolean): Map<String, Any?> {
        val info = currentTrack()
        val map = linkedMapOf<String, Any?>(
            "playing" to playing,
            "prepared" to prepared,
            "positionMs" to currentPositionMs(),
            "durationMs" to durationMs(),
            "index" to index,
            "mode" to mode.id,
            "queueLength" to queue.size,
        )
        // 只有切歌、准备、暂停等事件带歌曲信息；高频进度更新省略该键。
        if (includeTrack) map["track"] = info?.toMap()
        return map
    }

    /** 把快照推给宿主；宿主再分发到主界面与悬浮窗。 */
    private fun publishState(includeTrack: Boolean) {
        MusicHost.onPlaybackState(snapshot(includeTrack))
    }

    // ---------------- MediaSession、通知与封面 ----------------

    /** 创建系统 MediaSession，接管耳机线控、蓝牙与锁屏媒体控制。 */
    private fun createSession() {
        val mediaSession = MediaSession(this, "MingYpMusic")
        // 系统媒体键回调在主线程执行，直接转交播放状态机。
        mediaSession.setCallback(object : MediaSession.Callback() {
            /** 耳机线控或锁屏点播放时恢复/开始播放。 */
            override fun onPlay() {
                handler.post { play() }
            }

            /** 耳机线控或锁屏点暂停时暂停并释放焦点。 */
            override fun onPause() {
                handler.post { pausePlayback() }
            }

            /** 媒体键下一首切歌，按用户手动行为处理。 */
            override fun onSkipToNext() {
                handler.post { next(user = true) }
            }

            /** 媒体键上一首保留 3 秒回开头规则。 */
            override fun onSkipToPrevious() {
                handler.post { previous() }
            }

            /** 锁屏或蓝牙拖动进度条时跳转到目标位置。 */
            override fun onSeekTo(pos: Long) {
                handler.post { seekTo(pos) }
            }

            /** 系统媒体卡点停止时结束服务并移除通知。 */
            override fun onStop() {
                handler.post { stopPlayback(stopService = true) }
            }
        })
        mediaSession.isActive = true
        session = mediaSession
    }

    /** 更新锁屏/系统媒体卡片：歌曲标签、封面、播放状态与可执行动作。 */
    private fun updateSession() {
        val mediaSession = session ?: return
        val info = currentTrack()
        val metadata = MediaMetadata.Builder()
        // 有当前歌曲时写入标题、歌手、专辑、时长与可选封面。
        if (info != null) {
            metadata.putString(MediaMetadata.METADATA_KEY_TITLE, info.title)
            metadata.putString(MediaMetadata.METADATA_KEY_ARTIST, info.artist)
            metadata.putString(MediaMetadata.METADATA_KEY_ALBUM, info.album)
            metadata.putLong(MediaMetadata.METADATA_KEY_DURATION, durationMs())
            val cover = coverBitmap(info)
            // 只有成功解码的封面才写给系统媒体卡，避免空白大图。
            if (cover != null) {
                metadata.putBitmap(MediaMetadata.METADATA_KEY_ALBUM_ART, cover)
            }
        }
        mediaSession.setMetadata(metadata.build())
        val state = when {
            // 正在发声时媒体卡片显示播放态，控制按钮可切换为暂停。
            playing -> PlaybackState.STATE_PLAYING
            // 已准备好但暂停时显示暂停态，进度条仍可获取当前位置。
            prepared -> PlaybackState.STATE_PAUSED
            // 没有可播放歌曲时清空媒体卡片状态，避免显示上一首的残留信息。
            else -> PlaybackState.STATE_NONE
        }
        val actions = PlaybackState.ACTION_PLAY or
            PlaybackState.ACTION_PAUSE or
            PlaybackState.ACTION_PLAY_PAUSE or
            PlaybackState.ACTION_SKIP_TO_NEXT or
            PlaybackState.ACTION_SKIP_TO_PREVIOUS or
            PlaybackState.ACTION_STOP or
            PlaybackState.ACTION_SEEK_TO
        mediaSession.setPlaybackState(
            PlaybackState.Builder()
                .setActions(actions)
                .setState(state, currentPositionMs(), if (playing) 1f else 0f)
                .build(),
        )
        mediaSession.isActive = true
    }

    /** 读取并缓存当前封面位图；路径不变时复用同一张 Bitmap。 */
    private fun coverBitmap(info: TrackInfo): Bitmap? {
        val path = info.coverPath?.takeIf { it.isNotBlank() } ?: return null
        // 同一路径直接复用，避免每次通知更新都重新解码图片。
        if (path == coverCachePath) return coverCache
        coverCachePath = path
        coverCache = runCatching { BitmapFactory.decodeFile(path) }.getOrNull()
        return coverCache
    }

    /** 创建通知通道：低优先级、无提示音，只作为常驻媒体控制。 */
    private fun createChannel() {
        // Android 8 以下没有通知通道，直接跳过。
        if (Build.VERSION.SDK_INT < 26) return
        val channel = NotificationChannel(
            CHANNEL_ID,
            "音乐播放",
            NotificationManager.IMPORTANCE_LOW,
        ).apply {
            description = "后台音乐播放与上一首、播放暂停、下一首、停止控制"
            setSound(null, null)
            enableVibration(false)
            lockscreenVisibility = Notification.VISIBILITY_PUBLIC
        }
        notifications.createNotificationChannel(channel)
    }

    /** 进入 mediaPlayback 前台；Android 10 起显式声明前台类型。 */
    private fun enterForeground(notification: Notification) {
        // Android 10 起需要显式声明 mediaPlayback 前台类型，旧系统沿用旧签名。
        if (Build.VERSION.SDK_INT >= 29) {
            startForeground(NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK)
        } else {
            // Android 10 以下没有前台类型参数，使用旧两参数签名。
            startForeground(NOTIFICATION_ID, notification)
        }
        foreground = true
    }

    /** 刷新常驻媒体通知；通知权限被拒或通道关闭时仅记录日志，不中断播放。 */
    private fun updateNotification() {
        // 服务已销毁或还没进入前台时没有可刷新的通知。
        if (destroyed || !foreground) return
        // 刷新常驻媒体通知，权限或系统限制异常只记日志，不中断音频播放。
        try {
            notifications.notify(NOTIFICATION_ID, createNotification())
        } catch (error: SecurityException) {
            // Android 13 未授予通知权限时 notify 会被拒绝，播放继续但不显示新通知。
            Log.e(TAG, "更新音乐通知被拒绝", error)
        } catch (error: RuntimeException) {
            // 其它通知构建或系统限制错误只记日志，不影响音频播放。
            Log.e(TAG, "更新音乐通知失败", error)
        }
    }

    /** 构建媒体通知：歌曲信息、封面、打开应用入口与四个控制按钮。 */
    private fun createNotification(): Notification {
        val info = currentTrack()
        val immutable = PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        // 通知点击回到主应用音乐页；四个控制按钮都通过同一服务的 Intent 动作回到播放状态机。
        val openIntent = Intent(this, MainActivity::class.java).apply {
            addFlags(
                Intent.FLAG_ACTIVITY_NEW_TASK or
                    Intent.FLAG_ACTIVITY_CLEAR_TOP or
                    Intent.FLAG_ACTIVITY_SINGLE_TOP,
            )
            putExtra(MusicHost.EXTRA_OPEN_MUSIC, true)
        }
        val openPending = PendingIntent.getActivity(this, 920010, openIntent, immutable)
        val previousPending = PendingIntent.getService(
            this,
            920011,
            Intent(this, MusicPlaybackService::class.java).setAction(ACTION_PREVIOUS),
            immutable,
        )
        val togglePending = PendingIntent.getService(
            this,
            920012,
            Intent(this, MusicPlaybackService::class.java).setAction(ACTION_TOGGLE),
            immutable,
        )
        val nextPending = PendingIntent.getService(
            this,
            920013,
            Intent(this, MusicPlaybackService::class.java).setAction(ACTION_NEXT),
            immutable,
        )
        val stopPending = PendingIntent.getService(
            this,
            920014,
            Intent(this, MusicPlaybackService::class.java).setAction(ACTION_STOP),
            immutable,
        )
        // 按系统版本选择带通知通道或旧构造器。
        val builder = if (Build.VERSION.SDK_INT >= 26) {
            Notification.Builder(this, CHANNEL_ID)
        } else {
            // 旧系统没有通知通道，使用单参数构造器并忽略弃用告警。
            @Suppress("DEPRECATION") Notification.Builder(this)
        }
        builder
            .setSmallIcon(R.drawable.ic_stat_mingyp)
            .setContentTitle(info?.title?.takeIf { it.isNotBlank() } ?: "音乐播放器")
            .setContentText(
                info?.artist?.takeIf { it.isNotBlank() }
                    ?: info?.album?.takeIf { it.isNotBlank() }
                    ?: "本地音乐",
            )
            .setContentIntent(openPending)
            .setOngoing(playing)
            .setOnlyAlertOnce(true)
            .setShowWhen(false)
            .setVisibility(Notification.VISIBILITY_PUBLIC)
            .setCategory(Notification.CATEGORY_TRANSPORT)
        val cover = info?.let { coverBitmap(it) }
        // 有内嵌封面时作为通知大图显示；没有封面保留系统默认样式。
        if (cover != null) builder.setLargeIcon(cover)
        // 通知按钮依次提供上一首、播放/暂停、下一首与停止，动作复用服务 Intent。
        builder.addAction(
            Notification.Action.Builder(
                android.R.drawable.ic_media_previous,
                "上一首",
                previousPending,
            ).build(),
        )
        // 主按钮图标与文案随播放状态切换，方便在通知栏直接看当前状态。
        builder.addAction(
            Notification.Action.Builder(
                if (playing) android.R.drawable.ic_media_pause else android.R.drawable.ic_media_play,
                if (playing) "暂停" else "播放",
                togglePending,
            ).build(),
        )
        // 下一首按钮用于顺序播放时跳过当前歌曲。
        builder.addAction(
            Notification.Action.Builder(
                android.R.drawable.ic_media_next,
                "下一首",
                nextPending,
            ).build(),
        )
        // 停止按钮会结束前台播放服务并移除媒体通知。
        builder.addAction(
            Notification.Action.Builder(
                android.R.drawable.ic_menu_close_clear_cancel,
                "停止",
                stopPending,
            ).build(),
        )
        val mediaSession = session
        // 绑定 MediaSession 后通知会变成系统媒体卡片，锁屏也能看到控制。
        if (mediaSession != null) {
            builder.setStyle(
                Notification.MediaStyle()
                    .setMediaSession(mediaSession.sessionToken)
                    .setShowActionsInCompactView(0, 1, 2),
            )
        }
        return builder.build()
    }

    /** 注册耳机拔出广播；Android 13+ 用带导出标记的写法兼容旧系统。 */
    private fun registerNoisyReceiver() {
        // 注册系统耳机断开广播，失败只影响拔出自动暂停，不影响播放功能。
        try {
            val filter = IntentFilter(AudioManager.ACTION_AUDIO_BECOMING_NOISY)
            // Android 13 起动态注册必须声明是否导出，这里只接系统广播所以不导出。
            if (Build.VERSION.SDK_INT >= 33) {
                registerReceiver(noisyReceiver, filter, Context.RECEIVER_NOT_EXPORTED)
            } else {
                // 旧系统没有导出标记参数，使用旧重载注册同一个系统广播。
                registerReceiver(noisyReceiver, filter)
            }
            noisyRegistered = true
        } catch (error: RuntimeException) {
            // 注册失败只影响耳机拔出自动暂停，播放功能仍可用。
            Log.e(TAG, "注册耳机广播失败", error)
        }
    }
}
