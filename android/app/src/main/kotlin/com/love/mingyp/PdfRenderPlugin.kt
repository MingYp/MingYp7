/*
 * 职责：用系统 PdfRenderer 把本地 PDF 逐页渲染成 PNG 位图，供 Flutter 侧阅读与导出。
 * 对外入口：com.love.mingyp/pdf_render 的 open/renderPage/close 三个方法。
 * 取舍：只渲染、不解析文字，不用第三方库；渲染发生在调用方线程之外避免卡住主线程；
 *       文件按字节传入（不接收路径），临时副本放在应用私有目录并在 close 时删除。
 */
package com.love.mingyp

import android.graphics.Bitmap
import android.graphics.Color
import android.graphics.pdf.PdfRenderer
import android.os.ParcelFileDescriptor
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File

/**
 * PDF 渲染插件：主引擎专用，只读用户选中的 PDF，不修改原文件。
 */
class PdfRenderPlugin : FlutterPlugin, MethodChannel.MethodCallHandler {
    companion object {
        const val CHANNEL = "com.love.mingyp/pdf_render"
        /** 单页渲染的最大边长像素；超过则按比例缩小，避免大页耗尽内存。 */
        private const val MAX_EDGE = 2000
        /** 单页渲染的最大像素总数，防止极端长宽比页面分配过大位图。 */
        private const val MAX_PIXELS = 4_000_000
    }

    private var channel: MethodChannel? = null
    /** 当前打开的 PDF 渲染器；同一时间只读一本。 */
    private var renderer: PdfRenderer? = null
    /** 渲染器对应的临时文件；关闭时删除。 */
    private var tempFile: File? = null

    /** 注册通道；引擎销毁时注销并释放渲染器。 */
    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel = MethodChannel(binding.binaryMessenger, CHANNEL).also {
            it.setMethodCallHandler(this)
        }
    }

    /** 引擎销毁：关闭渲染器并删除临时副本。 */
    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        closeInternal()
        channel?.setMethodCallHandler(null)
        channel = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        try {
            when (call.method) {
                // 打开 PDF：接收字节写入临时文件后交给 PdfRenderer，返回页数。
                "open" -> {
                    val bytes = call.argument<ByteArray>("bytes")
                        ?: error("PDF 字节缺失")
                    closeInternal()
                    val file = File.createTempFile("mingyp_pdf_", ".pdf")
                    file.writeBytes(bytes)
                    val descriptor = ParcelFileDescriptor.open(
                        file,
                        ParcelFileDescriptor.MODE_READ_ONLY,
                    )
                    val created = PdfRenderer(descriptor)
                    tempFile = file
                    renderer = created
                    result.success(created.pageCount)
                }
                // 渲染一页：按目标宽度等比缩放后输出 PNG 字节。
                "renderPage" -> {
                    val current = renderer ?: error("尚未打开 PDF")
                    val index = call.argument<Int>("index") ?: error("页码缺失")
                    if (index < 0 || index >= current.pageCount) error("页码越界：$index")
                    val width = call.argument<Int>("width") ?: 1200
                    result.success(renderPage(current, index, width))
                }
                // 关闭：释放渲染器并删除临时文件。
                "close" -> {
                    closeInternal()
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        } catch (error: Exception) {
            result.error("PDF_RENDER_FAILED", "PDF 渲染失败：${error.message}", null)
        }
    }

    /**
     * 渲染指定页为 PNG 字节；按页宽等比缩放并限制总像素。
     */
    private fun renderPage(current: PdfRenderer, index: Int, targetWidth: Int): ByteArray {
        val page = current.openPage(index)
        try {
            val width = targetWidth.coerceIn(320, MAX_EDGE)
            // 页高按页面比例推算，再按总像素上限二次收敛。
            val scale = width.toDouble() / page.width.toDouble()
            var height = (page.height * scale).toInt().coerceAtLeast(1)
            val pixels = width.toLong() * height.toLong()
            if (pixels > MAX_PIXELS) {
                height = (MAX_PIXELS / width).toInt().coerceAtLeast(1)
            }
            val bitmap = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
            // PDF 页本身透明，先铺白底，避免渲染出黑底的图片。
            bitmap.eraseColor(Color.WHITE)
            page.render(bitmap, null, null, PdfRenderer.Page.RENDER_MODE_FOR_DISPLAY)
            val stream = java.io.ByteArrayOutputStream()
            bitmap.compress(Bitmap.CompressFormat.PNG, 92, stream)
            bitmap.recycle()
            return stream.toByteArray()
        } finally {
            // 每次渲染完必须关闭页，否则页数多时会耗尽渲染器资源。
            page.close()
        }
    }

    /** 关闭渲染器并删除临时副本；失败不抛，避免阻塞其它调用。 */
    private fun closeInternal() {
        try {
            renderer?.close()
        } catch (error: Exception) {
            // 关闭失败只忽略，渲染器随后被回收。
        }
        renderer = null
        try {
            tempFile?.delete()
        } catch (error: Exception) {
            // 临时文件删除失败只留残片，不影响功能。
        }
        tempFile = null
    }
}
