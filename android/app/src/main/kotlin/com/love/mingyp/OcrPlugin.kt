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
import com.googlecode.tesseract.android.TessBaseAPI.PageIteratorLevel
import io.flutter.FlutterInjector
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
        /** 语言包在工程里的路径（即 pubspec 里登记的名字）；打包后它在 APK 里的真实路径要经 Flutter 加载器换算。 */
        private const val ASSET_DIR = "assets/tessdata"
        /** 语言包复制到私有目录后的目录名。 */
        private const val DATA_DIR = "tessdata"
        /** 单张图片解码后的最大边长；超过则按比例缩小，避免大图耗尽内存。 */
        private const val MAX_EDGE = 2000
        /** 识别超时（毫秒）；超时按失败处理，避免长时间占住通道。 */
        private const val TIMEOUT_MS = 25_000L
        /** 第二遍识别时图片的最大边长：把图缩小后，大字号文字才落到引擎的正常识别范围。 */
        private const val COARSE_EDGE = 600
        /** 行高达到正文的这个倍数即视为大字号文字。 */
        private const val LARGE_LINE_RATIO = 1.3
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
                }
                // 逐行结果连同行高一起读出来，行高用来区分正文与超大字号的文字。
                val recognized = readLines(api)
                val lines = recognized.map { it.text }.ifEmpty {
                    // 取不到逐行结果时退回按换行切分整段文字。
                    text.split('\n').map { line -> line.trim() }.filter { line -> line.isNotEmpty() }
                }
                // 再缩小图片识别一遍，补上原尺寸下被整行漏掉的大字号文字（支付截图的金额常是全图最大的字）。
                // 这一遍只是补充：出错时按没有大字号文字处理，不影响第一遍的结果。
                val bigLines = runCatching {
                    recognizeLargeText(api, bitmap, medianHeight(recognized))
                }.getOrDefault(emptyList())
                return mapOf(
                    "text" to text.trim(),
                    "lines" to lines,
                    "bigLines" to bigLines,
                )
            } finally {
                // 引擎必须在用完后释放，否则 native 内存持续增长。
                api.recycle()
            }
        } finally {
            bitmap.recycle()
        }
    }

    /**
     * 读取上一轮识别结果的逐行文字与行高；没有结果时返回空列表。
     */
    private fun readLines(api: TessBaseAPI): List<OcrLine> {
        val lines = mutableListOf<OcrLine>()
        val iterator = api.resultIterator ?: return lines
        try {
            do {
                val lineText = iterator.getUTF8Text(PageIteratorLevel.RIL_TEXTLINE)?.trim().orEmpty()
                // 空行没有内容，不进结果。
                if (lineText.isNotEmpty()) {
                    val box = iterator.getBoundingBox(PageIteratorLevel.RIL_TEXTLINE)
                    // 行高取不到时按 0 记，后面当普通行处理。
                    val height = if (box != null && box.size >= 4) box[3] - box[1] else 0
                    lines.add(OcrLine(lineText, height))
                }
            } while (iterator.next(PageIteratorLevel.RIL_TEXTLINE))
        } finally {
            // 迭代器持有 native 对象，用完立即释放。
            iterator.delete()
        }
        return lines
    }

    /**
     * 取各行高的中位数（忽略取不到行高的行）；没有可用行高时返回 0。
     */
    private fun medianHeight(lines: List<OcrLine>): Int {
        val heights = lines.map { it.height }.filter { it > 0 }.sorted()
        // 没有任何有效行高就返回 0，让调用方改用图高估算。
        if (heights.isEmpty()) return 0
        return heights[heights.size / 2]
    }

    /**
     * 缩小图片再识别一遍，只保留字号明显大于正文的行（如支付截图里的大号金额）。
     */
    private fun recognizeLargeText(
        api: TessBaseAPI,
        source: Bitmap,
        bodyHeight: Int,
    ): List<String> {
        val maxEdge = maxOf(source.width, source.height)
        // 图本身不超过缩小目标时无需缩小，直接用原图。
        val scale = if (maxEdge > COARSE_EDGE) COARSE_EDGE.toDouble() / maxEdge else 1.0
        val coarse = if (scale < 1.0) {
            Bitmap.createScaledBitmap(
                source,
                (source.width * scale).toInt().coerceAtLeast(1),
                (source.height * scale).toInt().coerceAtLeast(1),
                true,
            )
        } else {
            source
        }
        try {
            api.clear()
            // 稀疏文本模式不假设版面，能找到的文字都拿出来，再按行高筛。
            api.setPageSegMode(TessBaseAPI.PageSegMode.PSM_SPARSE_TEXT)
            api.setImage(coarse)
            api.getUTF8Text()
            // 行高门槛：正文的 1.3 倍（换算到缩小后的尺寸）；正文行高取不到时按图高的 5% 估算。
            val threshold = if (bodyHeight > 0) {
                bodyHeight * scale * LARGE_LINE_RATIO
            } else {
                coarse.height * 0.05
            }
            val bigLines = mutableListOf<String>()
            for (line in readLines(api)) {
                // 缩小后的正文多半是乱码，只保留明显大于正文的行，避免乱码参与金额判断。
                if (line.height >= threshold) bigLines.add(line.text)
            }
            return bigLines
        } finally {
            if (coarse != source) coarse.recycle()
        }
    }

    /** 一行识别结果：文字与它在图里的像素高度。 */
    private class OcrLine(val text: String, val height: Int)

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
        // Tesseract 约定：init() 收到的是「数据根目录」，它自己会再拼一层 tessdata 去找
        // 语言包。语言包在 files/tessdata/ 里，所以必须传上一级 files/，否则引擎会去
        // files/tessdata/tessdata/ 找，永远失败（init 返回 false → 报“语言包初始化失败”）。
        return target.parentFile.absolutePath
    }

    /**
     * 把一个 assets 文件复制到目标路径；已存在且非空时跳过。
     */
    private fun copyAsset(assetPath: String, target: File) {
        if (target.exists() && target.length() > 0) return
        // Flutter 会把 assets/ 下的资源统一打进 APK 的 flutter_assets/ 里，直接按 assets/ 路径读会找不到文件，
        // 必须先经加载器换成 APK 里的真实路径再读。
        val lookupKey = FlutterInjector.instance().flutterLoader().getLookupKeyForAsset(assetPath)
        val input: InputStream = context.assets.open(lookupKey)
        input.use { source ->
            FileOutputStream(target).use { output ->
                source.copyTo(output)
            }
        }
    }
}
