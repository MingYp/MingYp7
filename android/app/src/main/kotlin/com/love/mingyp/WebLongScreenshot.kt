/*
 * 职责：网页长截图：按视口高度分段滚动页面并逐段抓取，最后拼成一张完整长图。
 * 对外入口：WebLongScreenshot.capture(view, activity, callback)。
 * 取舍：页面本身不截图，而是用系统 PixelCopy 抓窗口区域（API 26+），旧系统退回 WebView 自绘；
 *       抓完恢复原始滚动位置，不改变用户看到的页面；单页段数与总高度有上限，避免超大页面耗尽内存。
 */
package com.love.mingyp

import android.app.Activity
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Rect
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.view.PixelCopy
import android.view.View
import android.webkit.WebView
import java.io.ByteArrayOutputStream

/** 网页长截图采集器：负责测量、滚动抓取与拼接。 */
class WebLongScreenshot(
    private val view: WebView,
    private val activity: Activity,
) {
    companion object {
        /** 每段之间重叠的像素：避免段与段之间出现空白缝。 */
        private const val OVERLAP = 48

        /** 最多抓取的段数：超长页面只截取前面这些段，避免内存爆掉。 */
        private const val MAX_TILES = 24

        /** 单段抓取之间的等待毫秒：给网页滚动与重绘留出时间。 */
        private const val TILE_DELAY = 420L

        /** 等待网页执行测量脚本的回调超时。 */
        private const val MEASURE_TIMEOUT = 4_000L
    }

    /** 主线程处理器：串行安排滚动与抓取。 */
    private val handler = Handler(Looper.getMainLooper())

    /**
     * 开始采集：先测量页面尺寸，再逐段抓取并拼接。
     *
     * [onSuccess] 收到 PNG 字节；[onError] 收到中文失败原因。
     */
    fun capture(onSuccess: (ByteArray) -> Unit, onError: (String) -> Unit) {
        val metrics = Metrics()
        measure(metrics) { ok ->
            if (!ok) {
                onError("无法读取网页尺寸，页面可能尚未加载完成")
                return@measure
            }
            if (metrics.viewportHeight <= 0 || metrics.contentHeight <= 0) {
                onError("网页尺寸无效，无法长截图")
                return@measure
            }
            val step = (metrics.viewportHeight - OVERLAP).coerceAtLeast(1)
            val tiles = ((metrics.contentHeight - metrics.viewportHeight) / step + 1)
                .coerceAtMost(MAX_TILES)
            // 记录原始滚动位置，采集完恢复，不改变用户看到的页面。
            val originalScroll = metrics.scrollY
            val bitmaps = mutableListOf<Bitmap>()
            var index = 0
            fun captureNext() {
                if (index >= tiles) {
                    finish(bitmaps, originalScroll, onSuccess, onError)
                    return
                }
                val target = (index * step).coerceAtMost(
                    (metrics.contentHeight - metrics.viewportHeight).coerceAtLeast(0),
                )
                scrollTo(target) {
                    handler.postDelayed({
                        val bitmap = grab()
                        if (bitmap == null) {
                            finish(bitmaps, originalScroll, onSuccess, onError)
                            return@postDelayed
                        }
                        bitmaps.add(bitmap)
                        index++
                        captureNext()
                    }, TILE_DELAY)
                }
            }
            captureNext()
        }
    }

    /**
     * 拼接各段成一张长图并回调结果；失败时释放已抓到的位图。
     */
    private fun finish(
        bitmaps: List<Bitmap>,
        originalScroll: Int,
        onSuccess: (ByteArray) -> Unit,
        onError: (String) -> Unit,
    ) {
        // 无论成败都恢复用户原来的滚动位置。
        scrollTo(originalScroll) {}
        if (bitmaps.isEmpty()) {
            onError("没有抓到任何页面内容")
            return
        }
        try {
            // 每段去掉与上一段重叠的部分，只保留新增区域。
            val width = bitmaps.first().width
            var totalHeight = 0
            for ((position, bitmap) in bitmaps.withIndex()) {
                totalHeight += if (position == 0) bitmap.height else bitmap.height - OVERLAP
            }
            // 总高度受像素上限约束，超长页面按比例截断而不是崩溃。
            val maxPixels = 12_000_000
            val clipped = totalHeight > maxPixels
            val output = Bitmap.createBitmap(
                width,
                if (clipped) maxPixels / width else totalHeight,
                Bitmap.Config.ARGB_8888,
            )
            val canvas = Canvas(output)
            var offset = 0
            for ((position, bitmap) in bitmaps.withIndex()) {
                if (offset >= output.height) break
                val cropTop = if (position == 0) 0 else OVERLAP
                val visible = minOf(bitmap.height - cropTop, output.height - offset)
                if (visible <= 0) break
                canvas.drawBitmap(
                    bitmap,
                    Rect(0, cropTop, bitmap.width, cropTop + visible),
                    Rect(0, offset, bitmap.width, offset + visible),
                    null,
                )
                offset += visible
            }
            val stream = ByteArrayOutputStream()
            output.compress(Bitmap.CompressFormat.PNG, 92, stream)
            output.recycle()
            bitmaps.forEach { it.recycle() }
            onSuccess(stream.toByteArray())
        } catch (error: Exception) {
            bitmaps.forEach { it.recycle() }
            onError("拼接长截图失败：${error.message}")
        }
    }

    /**
     * 抓取当前视口：API 26+ 用 PixelCopy 复制窗口区域，旧系统用 WebView 自绘。
     */
    private fun grab(): Bitmap? {
        val location = IntArray(2)
        view.getLocationOnScreen(location)
        val width = view.width
        val height = view.height
        // 视口尺寸为 0 说明网页还没布局出来，等下一段再试。
        if (width <= 0 || height <= 0) return null
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            grabWithPixelCopy(location, width, height)
        } else {
            grabWithDraw(width, height)
        }
    }

    /**
     * 用 PixelCopy 抓取窗口中 WebView 所在区域。
     */
    private fun grabWithPixelCopy(location: IntArray, width: Int, height: Int): Bitmap? {
        val decor = activity.window?.decorView ?: return null
        val windowLocation = IntArray(2)
        decor.getLocationOnScreen(windowLocation)
        val rect = Rect(
            location[0] - windowLocation[0],
            location[1] - windowLocation[1],
            location[0] - windowLocation[0] + width,
            location[1] - windowLocation[1] + height,
        )
        val bitmap = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
        var copied = false
        PixelCopy.request(activity.window, rect, bitmap, { result ->
            // 复制失败时位图内容无效，交给上层判空处理。
            copied = result == PixelCopy.SUCCESS
        }, handler)
        // PixelCopy 是异步的；这里等待其回调完成后再返回结果。
        val deadline = System.currentTimeMillis() + 1_500
        while (!copied && System.currentTimeMillis() < deadline) {
            try {
                Thread.sleep(16)
            } catch (error: InterruptedException) {
                Thread.currentThread().interrupt()
                break
            }
        }
        if (!copied) {
            bitmap.recycle()
            return null
        }
        return bitmap
    }

    /**
     * 旧系统回退：把 WebView 画进位图；硬件加速层可能画不出内容，此时返回空。
     */
    private fun grabWithDraw(width: Int, height: Int): Bitmap? {
        return try {
            val bitmap = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
            view.draw(Canvas(bitmap))
            bitmap
        } catch (error: Exception) {
            null
        }
    }

    /**
     * 执行滚动脚本；完成后回调，脚本失败也回调以免流程卡住。
     */
    private fun scrollTo(y: Int, done: () -> Unit) {
        view.evaluateJavascript("window.scrollTo(0, $y);", { done() })
        // 脚本没有回调时兜底继续，避免整条流程停在这一段。
        handler.postDelayed({ done() }, 600)
    }

    /**
     * 执行测量脚本并把结果读进 [metrics]。
     */
    private fun measure(metrics: Metrics, done: (Boolean) -> Unit) {
        val script = "(function(){try{" +
            "var d=document.documentElement,b=document.body;" +
            "return JSON.stringify({" +
            "contentHeight:Math.max(d?d.scrollHeight:0,b?b.scrollHeight:0,d?d.offsetHeight:0)," +
            "viewportHeight:window.innerHeight||0," +
            "scrollY:window.scrollY||0});" +
            "}catch(e){return '';}})();"
        view.evaluateJavascript(script, { value ->
            val text = value?.trim().orEmpty().trim('"')
            if (text.isEmpty()) {
                done(false)
                return@evaluateJavascript
            }
            try {
                val map = text
                    .removePrefix("{")
                    .removeSuffix("}")
                    .split(",")
                    .mapNotNull { part ->
                        val pair = part.split(":", limit = 2)
                        if (pair.size != 2) null else pair[0].trim() to pair[1].trim()
                    }
                    .toMap()
                metrics.contentHeight =
                    map["contentHeight"]?.toDoubleOrNull()?.toInt() ?: 0
                metrics.viewportHeight =
                    map["viewportHeight"]?.toDoubleOrNull()?.toInt() ?: 0
                metrics.scrollY = map["scrollY"]?.toDoubleOrNull()?.toInt() ?: 0
                done(true)
            } catch (error: Exception) {
                done(false)
            }
        })
        // 脚本没有回调时兜底结束，避免一直等不到结果。
        handler.postDelayed({ done(metrics.contentHeight > 0) }, MEASURE_TIMEOUT)
    }

    /** 页面尺寸测量结果。 */
    private class Metrics {
        /** 整个文档内容高度（像素）。 */
        var contentHeight = 0

        /** 当前视口高度（像素）。 */
        var viewportHeight = 0

        /** 采集前的滚动位置。 */
        var scrollY = 0
    }
}
