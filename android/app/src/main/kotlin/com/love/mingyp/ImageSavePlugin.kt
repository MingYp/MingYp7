/*
 * 职责：把应用内置的图片资源（如首页赞赏码、好友二维码）原图字节写入系统相册。
 * 对外入口：主引擎注册的 FlutterPlugin；Dart 经 com.love.mingyp/image_save 调用 saveAssetToGallery。
 * 取舍：Android 10（API 29）及以上走 MediaStore 直接写入 Pictures/MingYp 并置 IS_PENDING 发布，
 *       无需申请任何存储权限即可在相册中看到；低版本退到应用外部图片目录并用 MediaScanner 扫描入库。
 *       不引入第三方相册插件，保持依赖零新增；文件读写放在后台线程，结果回主线程回调。
 */
package com.love.mingyp

import android.content.ContentValues
import android.content.Context
import android.media.MediaScannerConnection
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import android.util.Log
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

class ImageSavePlugin : FlutterPlugin, MethodChannel.MethodCallHandler {
    // 引擎断开时上下文置空，避免后台线程访问已销毁的应用引用。
    @Volatile private var context: Context? = null
    private var channel: MethodChannel? = null
    private val mainHandler = Handler(Looper.getMainLooper())

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        channel = MethodChannel(binding.binaryMessenger, CHANNEL).also {
            it.setMethodCallHandler(this)
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null)
        channel = null
        context = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val app = context
        if (app == null) {
            result.error("IMAGE_SAVE_DETACHED", "应用连接已断开，请返回后重试。", null)
            return
        }
        if (call.method != "saveAssetToGallery") {
            result.notImplemented()
            return
        }
        val asset = call.argument<String>("asset")?.trim().orEmpty()
        val rawName = call.argument<String>("fileName")?.trim().orEmpty()
        if (asset.isEmpty()) {
            result.error("IMAGE_ASSET_MISSING", "缺少要保存的图片资源名。", null)
            return
        }
        // 清理文件名里的非法路径分隔符，避免拼出子目录导致写入失败。
        val safeBase = (if (rawName.isEmpty()) "MingYp_Image" else rawName)
            .replace(Regex("[\\\\/:*?\"<>|]"), "_")
            .take(60)
        // 在后台线程读取打包资源并写相册，主线程只接收最终结果。
        Thread {
            try {
                val message = saveAsset(app, asset, safeBase)
                mainHandler.post { result.success(mapOf("message" to message)) }
            } catch (error: Exception) {
                Log.e(TAG, "保存内置图片到相册失败", error)
                mainHandler.post {
                    result.error("IMAGE_SAVE_FAILED", error.message ?: "保存图片失败，请稍后重试。", null)
                }
            }
        }.start()
    }

    /** 读取 flutter_assets 下的图片字节并写入相册；返回给用户看的保存位置说明。 */
    private fun saveAsset(context: Context, asset: String, baseName: String): String {
        val bytes = context.assets.open("flutter_assets/$asset").use { input ->
            input.readBytes()
        }
        val fileName = "$baseName.png"
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val resolver = context.contentResolver
            val values = ContentValues().apply {
                put(MediaStore.Images.Media.DISPLAY_NAME, fileName)
                put(MediaStore.Images.Media.MIME_TYPE, "image/png")
                // 存进 Pictures/MingYp 文件夹，系统相册里能按「MingYp」相册直接找到。
                put(
                    MediaStore.Images.Media.RELATIVE_PATH,
                    Environment.DIRECTORY_PICTURES + "/MingYp",
                )
                put(MediaStore.Images.Media.IS_PENDING, 1)
            }
            val uri = resolver.insert(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, values)
                ?: throw IllegalStateException("系统相册创建文件失败，请检查存储空间。")
            try {
                resolver.openOutputStream(uri)?.use { output ->
                    output.write(bytes)
                    output.flush()
                } ?: throw IllegalStateException("系统相册写入流打开失败。")
                // 写完后再去掉 IS_PENDING 正式发布，其它相册 App 不会读到半截文件。
                values.clear()
                values.put(MediaStore.Images.Media.IS_PENDING, 0)
                resolver.update(uri, values, null, null)
            } catch (error: Exception) {
                // 任何中途失败都删除未完成的相册条目，不留坏图。
                try {
                    resolver.delete(uri, null, null)
                } catch (_: Exception) {
                    // 清理失败不覆盖原始错误。
                }
                throw error
            }
            return "相册（Pictures/MingYp 目录）"
        }
        // Android 9 及以下：写入应用专属外部图片目录后用媒体扫描注册，免写存储权限。
        val dir = context.getExternalFilesDir(Environment.DIRECTORY_PICTURES)
            ?: throw IllegalStateException("外部存储当前不可用，请稍后重试。")
        if (!dir.exists()) dir.mkdirs()
        val target = java.io.File(dir, fileName)
        target.outputStream().use { output ->
            output.write(bytes)
            output.flush()
        }
        MediaScannerConnection.scanFile(context, arrayOf(target.absolutePath), arrayOf("image/png"), null)
        return target.absolutePath
    }

    companion object {
        private const val TAG = "ImageSavePlugin"
        const val CHANNEL = "com.love.mingyp/image_save"
    }
}
