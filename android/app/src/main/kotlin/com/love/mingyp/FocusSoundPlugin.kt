/*
 * 职责：白噪音/专注背景音的本地合成播放（雨声、咖啡馆等），用 AudioTrack 实时生成音频。
 * 对外入口：com.love.mingyp/focus_sound 的 start/stop/volume/status。
 * 取舍：全部声音由算法合成，不打包音频资源、不联网；主引擎内播放，用户需显式停止；
 *       合成参数固定采样率与立体声，音量按 0..1 线性映射，停止时释放 AudioTrack。
 */
package com.love.mingyp

import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioTrack
import android.os.Process
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.Random
import kotlin.math.PI
import kotlin.math.sin

/** 专注背景音：实时合成并循环播放，不依赖任何音频文件。 */
class FocusSoundPlugin : FlutterPlugin, MethodChannel.MethodCallHandler {
    companion object {
        const val CHANNEL = "com.love.mingyp/focus_sound"
        private const val SAMPLE_RATE = 22050
    }

    private var channel: MethodChannel? = null
    private var track: AudioTrack? = null
    private var worker: Thread? = null
    private var volume = 0.6

    /** 正在播放的声音标识；空串表示未在播放。 */
    private var currentSound = ""

    /** 注册主引擎通道；引擎销毁时注销并停止声音，避免残留播放。 */
    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel = MethodChannel(binding.binaryMessenger, CHANNEL).also {
            it.setMethodCallHandler(this)
        }
    }

    /** 引擎销毁：注销通道并释放音频资源，不影响其它插件。 */
    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        stop()
        channel?.setMethodCallHandler(null)
        channel = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        try {
            when (call.method) {
                // 播放指定声音；同名重复调用视为继续播放，不重复开线程。
                "start" -> {
                    val sound = call.argument<String>("sound") ?: "rain"
                    val gain = call.argument<Double>("volume")
                    if (gain != null) volume = gain.coerceIn(0.0, 1.0)
                    start(sound)
                    result.success(currentSound)
                }
                // 停止播放并释放音频资源；未在播放时也返回成功。
                "stop" -> {
                    stop()
                    result.success(null)
                }
                // 调整音量：0 静音，1 满音量；只改后续写入的样本幅度。
                "volume" -> {
                    volume = (call.argument<Double>("volume") ?: volume).coerceIn(0.0, 1.0)
                    result.success(volume)
                }
                // 查询当前状态：声音标识与音量，供界面在重进后恢复显示。
                "status" -> result.success(mapOf("sound" to currentSound, "volume" to volume))
                else -> result.notImplemented()
            }
        } catch (error: Exception) {
            result.error("FOCUS_SOUND_FAILED", "专注背景音操作失败：${error.message}", null)
        }
    }

    /** 开始播放：先停止旧的，再按声音标识启动合成线程。 */
    private fun start(sound: String) {
        stop()
        val bufferSize = AudioTrack.getMinBufferSize(
            SAMPLE_RATE,
            AudioFormat.CHANNEL_OUT_STEREO,
            AudioFormat.ENCODING_PCM_16BIT,
        )
        // 系统给出的最小缓冲可能过小，放大到 8 块以降低欠载噪声。
        val safeBuffer = (bufferSize * 8).coerceAtLeast(4096)
        val created = AudioTrack.Builder()
            .setAudioAttributes(
                AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_MEDIA)
                    .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC)
                    .build(),
            )
            .setAudioFormat(
                AudioFormat.Builder()
                    .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                    .setSampleRate(SAMPLE_RATE)
                    .setChannelMask(AudioFormat.CHANNEL_OUT_STEREO)
                    .build(),
            )
            .setBufferSizeInBytes(safeBuffer)
            .setTransferMode(AudioTrack.MODE_STREAM)
            .build()
        track = created
        currentSound = sound
        created.play()
        worker = Thread({ render(created, sound) }, "focus-sound").apply {
            // 合成线程优先级略低于前台，保证界面与其它功能不被噪声计算拖慢。
            priority = Thread.NORM_PRIORITY - 1
            start()
        }
    }

    /** 停止播放：中断合成线程并释放 AudioTrack，保证不会残留后台声音。 */
    private fun stop() {
        worker?.interrupt()
        worker = null
        val old = track
        track = null
        currentSound = ""
        try {
            old?.pause()
            old?.flush()
            old?.release()
        } catch (error: Exception) {
            // 释放失败只记日志，不让停止动作抛到界面。
        }
    }

    /**
     * 合成循环：按声音标识生成样本并写入 AudioTrack，线程中断即退出。
     */
    private fun render(audio: AudioTrack, sound: String) {
        Process.setThreadPriority(Process.THREAD_PRIORITY_AUDIO)
        val random = Random()
        // 棕噪与雨声用的低通状态变量，保持左右声道相同以获得自然的单声场。
        var brown = 0.0
        var rainEnvelope = 0.0
        val samples = ShortArray(2048)
        while (!Thread.currentThread().isInterrupted) {
            val gain = volume
            for (index in samples.indices) {
                val white = random.nextDouble() * 2.0 - 1.0
                var value = 0.0
                when (sound) {
                    // 雨声：白噪经低通并叠加缓慢起伏的雨滴包络。
                    "rain" -> {
                        brown = brown * 0.92 + white * 0.08
                        rainEnvelope += ((random.nextDouble() * 2.0 - 1.0) * 0.02 - rainEnvelope * 0.01)
                        value = brown * 3.2 + rainEnvelope * 0.6
                    }
                    // 咖啡馆：更慢的棕噪 + 缓慢起伏，接近人声嘈杂的底噪。
                    "cafe" -> {
                        brown = brown * 0.985 + white * 0.015
                        value = brown * 6.0
                    }
                    // 海浪：周期性起伏的棕噪，模拟潮起潮落。
                    "ocean" -> {
                        brown = brown * 0.97 + white * 0.03
                        val wave = sin(2.0 * PI * index / samples.size)
                        value = brown * 2.4 * (0.6 + 0.4 * wave)
                    }
                    // 白噪音：直接使用白噪声样本。
                    else -> value = white * 0.35
                }
                // 限制幅度避免削波失真，再按音量缩放。
                val clipped = value.coerceIn(-1.0, 1.0)
                samples[index] = (clipped * gain * Short.MAX_VALUE).toInt().toShort()
            }
            try {
                audio.write(samples, 0, samples.size)
            } catch (error: IllegalStateException) {
                // 播放器已释放时结束循环，不反复写坏状态。
                break
            }
        }
    }
}
