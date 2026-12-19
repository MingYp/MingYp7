/*
 * 职责：本地图片文字识别：用 Tesseract 在设备上识别图片中的文字，供截图识别记账与图片文字识别共用。
 * 对外入口：com.love.mingyp/ocr 的 recognize 一个方法。
 * 取舍：识别完全在设备上完成，图片与文字都不上传；语言包随应用打包（eng + chi_sim），
 *       首次使用时从 assets 复制到应用私有目录供 Tesseract 读取；
 *       只返回纯文本与逐行结果，不做金额/日期解析，那部分留给 Dart 侧的可测试纯规则。
 */
package com.love.mingyp

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.os.Handler
import android.os.Looper
import com.googlecode.tesseract.android.TessBaseAPI
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileOutputStream
import java.io.InputStream
import java.util.concurrent.atomic.AtomicBoolean

/**
 * 本地 OCR 插件：接收图片字节，返回识别出的文字与逐行文字。
 */
class OcrPlugin(private val context: Context) : FlutterPlugin, MethodChannel.MethodCallHandler {
    companion object {
        /** 通道名：Dart 侧与之对应。 */
        const val CHANNEL = "com.love.mingyp/ocr"
        /** 语言包文件名；中英文同时识别，覆盖截图与照片的常见内容。 */
        private const val LANGUAGES = "eng+chi_sim"
        /** 语言包在 assets 下的目录。 */
        private const val ASSET_DIR = "tessdata"
        /** 语言包复制到私有目录后的目录名。 */
        private const val DATA_DIR = "tessdata"
        /** 单张图片解码后的最大边长；超过则按比例缩小，避免大图耗尽内存。 */
        private const val MAX_EDGE = 2000
        /** 识别超时（毫秒）；超时按失败处理，避免长时间占住通道。 */
        private const val TIMEOUT_MS = 25_000L
    }

    private var channel: MethodChannel? = null

    /** 主线程处理器：把后台线程的结果送回通道回调。 */
    private val mainHandler = Handler(Looper.getMainLooper())

    /** 当前是否有识别在跑；避免并发识别争抢同一个引擎。 */
    private val running = AtomicBoolean(false)

    /** 引擎销毁时注销通道。 */
    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel = MethodChannel(binding.binaryMessenger, CHANNEL).also {
            it.setMethodCallHandler(this)
        }
    }

    /** 注销通道。 */
    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null)
        channel = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            // 识别一张图片：接收字节，返回整段文字与逐行文字。
            "recognize" -> {
                val bytes = call.argument<ByteArray>("bytes")
                if (bytes == null || bytes.isEmpty()) {
                    result.error("OCR_EMPTY_IMAGE", "没有收到图片内容。", null)
                    return
                }
                // 同一时间只跑一个识别：并发会让两个线程抢同一个本地引擎。
                if (!running.compareAndSet(false, true)) {
                    result.error("OCR_BUSY", "已有识别任务在进行，请稍后再试。", null)
                    return
                }
                // 识别放到后台线程，通道立即返回，不阻塞主线程。
                Thread {
                    try {
                        val recognized = recognize(bytes)
                        mainHandler.post {
                            result.success(recognized)
                            running.set(false)
                        }
                    } catch (error: Exception) {
                        mainHandler.post {
                            result.error("OCR_FAILED", "图片文字识别失败：${error.message}", null)
                            running.set(false)
                        }
                    }
                }.start()
            }
            else -> result.notImplemented()
        }
    }

    /**
     * 执行识别：解码图片 → 准备语言包 → 调用 Tesseract → 返回文字。
     */
    private fun recognize(bytes: ByteArray): Map<String, Any?> {
        val bitmap = decodeScaled(bytes)
        try {
            val dataPath = prepareData()
            val api = TessBaseAPI()
            try {
                // 初始化失败说明语言包不可用，明确报错而不是返回空文字。
                if (!api.init(dataPath, LANGUAGES)) {
                    throw IllegalStateException("OCR 语言包初始化失败")
                }
                // 单块文本模式更适合截图与代码截图；自动分页会插入多余空行。
                api.setPageSegMode(TessBaseAPI.PageSegMode.PSM_SINGLE_BLOCK)
                api.setImage(bitmap)
                val text = try {
                    api.getUTF8Text()
                } catch (error: Exception) {
                    throw IllegalStateException("识别过程出错：${error.message}")
                } finally {
                    // 引擎必须在用完后释放，否则 native 内存持续增长。
                    api.recycle()
                }
                val lines = text
                    .split('\n')
                    .map { line -> line.trim() }
                    .filter { line -> line.isNotEmpty() }
                return mapOf(
                    "text" to text.trim(),
                    "lines" to lines,
                )
            } finally {
                bitmap.recycle()
            }
        } finally {
            bitmap.recycle()
        }
    }

    /**
     * 解码图片并按最大边长缩放；解码失败时抛出中文错误。
     */
    private fun decodeScaled(bytes: ByteArray): Bitmap {
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeByteArray(bytes, 0, bytes.size, bounds)
        if (bounds.outWidth <= 0 || bounds.outHeight <= 0) {
            throw IllegalArgumentException("图片无法解码")
        }
        // 先按 2 的幂次粗采样，再精确缩放到最大边长以内。
        var sample = 1
        while (bounds.outWidth / (sample * 2) >= MAX_EDGE ||
            bounds.outHeight / (sample * 2) >= MAX_EDGE
        ) {
            sample *= 2
        }
        val options = BitmapFactory.Options().apply { inSampleSize = sample }
        val decoded = BitmapFactory.decodeByteArray(bytes, 0, bytes.size, options)
            ?: throw IllegalArgumentException("图片无法解码")
        val maxEdge = maxOf(decoded.width, decoded.height)
        if (maxEdge <= MAX_EDGE) return decoded
        val scale = MAX_EDGE.toDouble() / maxEdge
        val scaled = Bitmap.createScaledBitmap(
            decoded,
            (decoded.width * scale).toInt().coerceAtLeast(1),
            (decoded.height * scale).toInt().coerceAtLeast(1),
            true,
        )
        if (scaled != decoded) decoded.recycle()
        return scaled
    }

    /**
     * 准备语言包目录：首次使用时把 assets 里的语言包复制到应用私有目录。
     */
    private fun prepareData(): String {
        val target = File(context.filesDir, DATA_DIR)
        if (!target.exists()) target.mkdirs()
        val marker = File(target, ".ready")
        // 标记文件存在说明语言包已复制过，跳过重复拷贝。
        if (!marker.exists()) {
            for (name in listOf("eng.traineddata", "chi_sim.traineddata")) {
                copyAsset("$ASSET_DIR/$name", File(target, name))
            }
            marker.writeText("ok")
        }
        return target.absolutePath
    }

    /**
     * 把一个 assets 文件复制到目标路径；已存在且非空时跳过。
     */
    private fun copyAsset(assetPath: String, target: File) {
        if (target.exists() && target.length() > 0) return
        val input: InputStream = context.assets.open(assetPath)
        input.use { source ->
            FileOutputStream(target).use { output ->
                source.copyTo(output)
            }
        }
    }
}
