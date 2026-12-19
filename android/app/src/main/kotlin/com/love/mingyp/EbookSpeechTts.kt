/*
 * 职责：Android 系统 TextToSpeech、严格离线 Voice、媒体音频焦点与有界唤醒锁适配。
 * 对外入口：EbookSpeechService/Host 的 initialize、voices、configure、speak、stop、shutdown。
 * 取舍：只接收 Dart 已分好的文本与 token；不拆段、不计算章节、不读写 SQLite。
 *       任何失焦立即 stop，再原样通知 Dart pause；AUDIOFOCUS_GAIN 永不触发自动播放。
 */
package com.love.mingyp

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.speech.tts.TextToSpeech
import android.speech.tts.UtteranceProgressListener
import android.speech.tts.Voice
import android.util.Log
import io.flutter.plugin.common.MethodChannel
import java.util.Locale

/** 只拥有本服务的系统资源，临时查询实例永不获取音频焦点或唤醒锁。 */
internal class EbookSpeechTts(
    context: Context,
    private val eventSink: (Map<String, Any?>) -> Unit,
) {
    companion object {
        private const val INIT_TIMEOUT_MS = 10_000L
        private const val WAKE_TIMEOUT_MS = 10L * 60L * 1_000L
        private const val TAG = "MingYpEbookTts"

        /** 短暂初始化系统声音后必定 shutdown，不通过 FGS 或后台业务引擎查询。 */
        fun queryOfflineVoices(context: Context, result: MethodChannel.Result) {
            val query = EbookSpeechTts(context.applicationContext) {}
            query.initialize { error ->
                try {
                    if (error != null) error.reply(result) else result.success(query.voices())
                } catch (failure: EbookSpeechFailure) {
                    failure.reply(result)
                } catch (failure: RuntimeException) {
                    result.error("VOICE_QUERY_FAILED", "查询系统离线声音失败。", failure.message)
                } finally {
                    query.shutdown()
                }
            }
        }
    }

    // ---------------- 有界异步初始化：所有结果回到主线程 ----------------

    private val app = context.applicationContext
    private val handler = Handler(Looper.getMainLooper())
    private val audio = app.getSystemService(Context.AUDIO_SERVICE) as AudioManager
    private val attributes = AudioAttributes.Builder()
        .setUsage(AudioAttributes.USAGE_MEDIA)
        .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
        .build()
    private var tts: TextToSpeech? = null
    private var initializing = false
    private var initialized = false
    private var closed = false
    private var initializationTimeout: Runnable? = null
    private val initializers = mutableListOf<(EbookSpeechFailure?) -> Unit>()
    private var activeToken: String? = null
    private var hasFocus = false
    private var focusGeneration = 0L
    private var focusListener: AudioManager.OnAudioFocusChangeListener? = null
    private var focusRequest: AudioFocusRequest? = null
    private var wakeLock: PowerManager.WakeLock? = null

    /** 初始化完成前排队，不用阻塞等待系统 Binder 回调，也不让 Future 无限挂起。 */
    fun initialize(completion: (EbookSpeechFailure?) -> Unit) {
        if (closed) {
            completion(EbookSpeechFailure("TTS_CLOSED", "系统朗读引擎已经关闭。"))
            return
        }
        if (initialized) {
            completion(null)
            return
        }
        initializers.add(completion)
        if (initializing) return
        initializing = true
        val timeout = Runnable {
            if (initializing && !closed) {
                finishInitialization(EbookSpeechFailure("TTS_INIT_TIMEOUT", "系统语音初始化超时，请检查已安装的离线语音包。"))
            }
        }
        initializationTimeout = timeout
        handler.postDelayed(timeout, INIT_TIMEOUT_MS)
        try {
            // OnInit 可能由 Binder 线程返回，post 后再访问赋值完成的 TextToSpeech 实例。
            tts = TextToSpeech(app) { status -> handler.post { onInitialized(status) } }
        } catch (error: RuntimeException) {
            finishInitialization(EbookSpeechFailure("TTS_INIT_FAILED", "系统语音初始化失败。", error.message))
        }
    }

    private fun onInitialized(status: Int) {
        if (!initializing || closed) return
        if (status != TextToSpeech.SUCCESS) {
            finishInitialization(EbookSpeechFailure("TTS_INIT_FAILED", "无法连接系统语音引擎，请安装并启用离线 TTS。", status))
            return
        }
        try {
            val system = tts ?: throw EbookSpeechFailure("TTS_UNAVAILABLE", "系统语音实例不可用。")
            if (system.setAudioAttributes(attributes) != TextToSpeech.SUCCESS) {
                throw EbookSpeechFailure("TTS_AUDIO_ATTRIBUTES_FAILED", "系统语音不能使用媒体朗读音频属性。")
            }
            if (system.setOnUtteranceProgressListener(progressListener) != TextToSpeech.SUCCESS) {
                throw EbookSpeechFailure("TTS_LISTENER_FAILED", "系统语音不能安装带 token 的朗读回调。")
            }
            if (offlineVoices(system).isEmpty()) throw noOfflineVoice()
            initialized = true
            finishInitialization(null)
        } catch (error: EbookSpeechFailure) {
            finishInitialization(error)
        } catch (error: RuntimeException) {
            finishInitialization(EbookSpeechFailure("TTS_INIT_FAILED", "系统离线语音准备失败。", error.message))
        }
    }

    private fun finishInitialization(error: EbookSpeechFailure?) {
        initializationTimeout?.let { handler.removeCallbacks(it) }
        initializationTimeout = null
        initializing = false
        val callbacks = initializers.toList()
        initializers.clear()
        if (error != null) {
            initialized = false
            closed = true
            val failed = tts
            tts = null
            try {
                failed?.shutdown()
            } catch (cleanup: RuntimeException) {
                Log.e(TAG, "回收失败的系统语音引擎异常", cleanup)
            }
        }
        callbacks.forEach { it(error) }
    }

    // ---------------- 已安装离线声音：setVoice 成功才允许 speak ----------------

    private fun system(): TextToSpeech =
        tts?.takeIf { initialized && !closed }
            ?: throw EbookSpeechFailure("TTS_NOT_READY", "系统离线语音尚未准备好。")

    private fun offlineVoices(system: TextToSpeech): List<Voice> =
        (system.voices ?: emptySet()).filter { voice ->
            !voice.isNetworkConnectionRequired &&
                voice.features?.none { feature ->
                    feature.equals(TextToSpeech.Engine.KEY_FEATURE_NOT_INSTALLED, ignoreCase = true) ||
                        feature.equals("notInstalled", ignoreCase = true)
                } != false
        }.sortedWith(compareBy<Voice> { it.locale.toLanguageTag() }.thenBy { it.name })

    /** 只返回系统已安装、无需网络且没有 notInstalled 特征的 Voice。 */
    fun voices(): List<Map<String, String>> = offlineVoices(system()).map { voice ->
        mapOf("id" to voice.name, "name" to voice.name, "locale" to voice.locale.toLanguageTag())
    }

    /** 每次配置重新检查安装状态；显式选择失效时不静默更换声音或联网兜底。 */
    fun configure(rate: Double, voiceId: String?): String {
        if (!rate.isFinite() || rate < 0.5 || rate > 2.0) {
            throw EbookSpeechFailure("INVALID_RATE", "朗读语速只允许 0.5 至 2.0。")
        }
        val system = system()
        val installed = offlineVoices(system)
        if (installed.isEmpty()) throw noOfflineVoice()
        val selected = if (voiceId != null) {
            installed.firstOrNull { it.name == voiceId }
                ?: throw EbookSpeechFailure("OFFLINE_VOICE_UNAVAILABLE", "所选声音未安装或需要网络，请重新选择已安装的离线声音。")
        } else {
            // 无显式声音时优先系统当前的离线声音，再取本地语言；选择结果必须交回 Dart。
            installed.firstOrNull { it.name == system.voice?.name }
                ?: installed.firstOrNull { it.locale.language == Locale.getDefault().language }
                ?: installed.firstOrNull { it.locale.language == "zh" }
                ?: installed.first()
        }
        if (system.setVoice(selected) != TextToSpeech.SUCCESS || system.voice?.name != selected.name) {
            throw EbookSpeechFailure("OFFLINE_VOICE_SET_FAILED", "系统无法启用所选离线声音，朗读未开始；不会改用网络语音。")
        }
        if (system.setSpeechRate(rate.toFloat()) != TextToSpeech.SUCCESS) {
            throw EbookSpeechFailure("TTS_RATE_SET_FAILED", "系统无法设置朗读语速。")
        }
        return selected.name
    }

    /** 只接收完整原文与 Dart token，系统上限不足直接拒绝，不在 Kotlin 拆文本。 */
    fun speak(arguments: Map<*, *>) {
        val token = arguments["token"] as? String
            ?: throw EbookSpeechFailure("INVALID_TOKEN", "朗读 token 缺失。")
        val text = arguments["text"] as? String
            ?: throw EbookSpeechFailure("INVALID_TEXT", "朗读文本缺失。")
        val voice = arguments["voiceId"] as? String
            ?: throw EbookSpeechFailure("INVALID_VOICE", "必须明确选择离线声音才能朗读。")
        val rate = (arguments["rate"] as? Number)?.toDouble()
            ?: throw EbookSpeechFailure("INVALID_RATE", "朗读语速缺失。")
        if (token.isEmpty() || text.isEmpty() || text.length > TextToSpeech.getMaxSpeechInputLength()) {
            throw EbookSpeechFailure("INVALID_UTTERANCE", "朗读片段为空或超过系统输入上限，请重新开始。")
        }
        configure(rate, voice)
        activeToken = token
        try {
            if (!requestFocus()) {
                throw EbookSpeechFailure("AUDIO_FOCUS_DENIED", "系统音频焦点正在被其它声音占用，朗读已暂停，请手动重试。")
            }
            holdWakeLock()
            if (system().speak(text, TextToSpeech.QUEUE_FLUSH, Bundle(), token) != TextToSpeech.SUCCESS) {
                throw EbookSpeechFailure("TTS_SPEAK_FAILED", "系统未接受当前朗读片段，朗读已暂停。")
            }
        } catch (error: RuntimeException) {
            stopSafely()
            throw error
        }
    }

    private fun noOfflineVoice() = EbookSpeechFailure(
        "NO_OFFLINE_VOICE", "未找到已安装的离线声音，请先在系统文字转语音设置中下载离线语音包。",
    )

    // ---------------- 媒体焦点与唤醒：抢占只暂停，gain 不重新发声 ----------------

    @Suppress("DEPRECATION")
    private fun requestFocus(): Boolean {
        if (hasFocus) return true
        val generation = ++focusGeneration
        val listener = AudioManager.OnAudioFocusChangeListener { change ->
            handler.post {
                if (generation != focusGeneration || !hasFocus || closed) return@post
                when (change) {
                    AudioManager.AUDIOFOCUS_LOSS,
                    AudioManager.AUDIOFOCUS_LOSS_TRANSIENT,
                    AudioManager.AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK -> {
                        val token = activeToken
                        // 闹钟的 TRANSIENT 也必须真正 stop，而非 TTS 自己在 gain 时恢复。
                        stopSafely()
                        if (token != null) eventSink(mapOf("kind" to "focusLost", "token" to token, "change" to change))
                    }
                    AudioManager.AUDIOFOCUS_GAIN -> Unit
                }
            }
        }
        focusListener = listener
        val result = if (Build.VERSION.SDK_INT >= 26) {
            val request = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN)
                .setAudioAttributes(attributes)
                .setAcceptsDelayedFocusGain(false)
                .setWillPauseWhenDucked(true)
                .setOnAudioFocusChangeListener(listener, handler)
                .build()
            focusRequest = request
            audio.requestAudioFocus(request)
        } else {
            audio.requestAudioFocus(listener, AudioManager.STREAM_MUSIC, AudioManager.AUDIOFOCUS_GAIN)
        }
        hasFocus = result == AudioManager.AUDIOFOCUS_REQUEST_GRANTED
        return hasFocus
    }

    private fun holdWakeLock() {
        val lock = wakeLock ?: (app.getSystemService(Context.POWER_SERVICE) as PowerManager)
            .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "mingyp:ebookSpeech")
            .apply { setReferenceCounted(false) }.also { wakeLock = it }
        // 每个短片段续期，有界而非永久锁；paused/stop/失焦均立即释放。
        if (lock.isHeld) lock.release()
        lock.acquire(WAKE_TIMEOUT_MS)
    }

    @Suppress("DEPRECATION")
    private fun releaseFocusAndWakeLock() {
        ++focusGeneration
        hasFocus = false
        try {
            if (Build.VERSION.SDK_INT >= 26) focusRequest?.let { audio.abandonAudioFocusRequest(it) }
            else focusListener?.let { audio.abandonAudioFocus(it) }
        } catch (error: RuntimeException) {
            Log.e(TAG, "释放朗读音频焦点失败", error)
        }
        focusRequest = null
        focusListener = null
        try {
            wakeLock?.takeIf { it.isHeld }?.release()
        } catch (error: RuntimeException) {
            Log.e(TAG, "释放朗读唤醒锁失败", error)
        }
    }

    /** 先作废当前 token，再 stop 和释放资源；暂停不 shutdown，通知由 Dart 快照决定。 */
    fun stop() {
        activeToken = null
        try {
            if (tts?.stop() == TextToSpeech.ERROR) {
                throw EbookSpeechFailure("TTS_STOP_FAILED", "系统未确认停止朗读，已释放音频焦点。")
            }
        } finally {
            releaseFocusAndWakeLock()
        }
    }

    private fun stopSafely() {
        try {
            stop()
        } catch (error: RuntimeException) {
            Log.e(TAG, "停止系统朗读失败", error)
        }
    }

    /** 服务结束/临时查询完成时关闭 Binder 连接，绝不把语音资源留给旧 UI。 */
    fun shutdown() {
        if (closed && tts == null && initializers.isEmpty()) return
        stopSafely()
        closed = true
        initialized = false
        initializing = false
        initializationTimeout?.let { handler.removeCallbacks(it) }
        initializationTimeout = null
        val pending = initializers.toList()
        initializers.clear()
        val old = tts
        tts = null
        try {
            old?.shutdown()
        } catch (error: RuntimeException) {
            Log.e(TAG, "关闭系统朗读引擎失败", error)
        }
        pending.forEach { it(EbookSpeechFailure("TTS_CLOSED", "系统朗读引擎已在准备期间关闭。")) }
    }

    // ---------------- token 原样回调：只合并线程，不转换位置 ----------------

    private val progressListener = object : UtteranceProgressListener() {
        override fun onStart(utteranceId: String?) = Unit

        override fun onRangeStart(utteranceId: String?, start: Int, end: Int, frame: Int) {
            handler.post {
                if (!closed && utteranceId != null && activeToken == utteranceId) {
                    eventSink(mapOf("kind" to "range", "token" to utteranceId, "start" to start, "end" to end))
                }
            }
        }

        override fun onDone(utteranceId: String?) {
            handler.post {
                if (!closed && utteranceId != null && activeToken == utteranceId) {
                    // 保留 token/焦点跨段落间隙，以便此时发生的 TRANSIENT 也能交给 Dart 暂停。
                    eventSink(mapOf("kind" to "done", "token" to utteranceId))
                }
            }
        }

        @Deprecated("旧系统仍可能使用无错误码回调，统一交给带码的实现。")
        override fun onError(utteranceId: String?) = onError(utteranceId, TextToSpeech.ERROR)

        override fun onError(utteranceId: String?, errorCode: Int) {
            handler.post {
                if (!closed && utteranceId != null && activeToken == utteranceId) {
                    stopSafely()
                    eventSink(mapOf("kind" to "error", "token" to utteranceId, "code" to errorCode))
                }
            }
        }
    }
}

/** 平台错误统一保留中文原因；异步原生回调不能吞掉原始调用者的 Future。 */
internal class EbookSpeechFailure(
    val code: String,
    override val message: String,
    val details: Any? = null,
) : RuntimeException(message) {
    /** 仅包装平台错误，业务快照仍由 Dart 生成。 */
    fun reply(result: MethodChannel.Result) = result.error(code, message, details)
}
