// 职责：下载的Cookie读取与SAF流式保存边界；入口由主引擎注册，网络进度和重试仍在Dart。
// 取舍：只接受本应用cache/browser_downloads下的完成文件，不接受任意宿主路径，不自动安装或打开文件。
package com.love.mingyp

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.webkit.CookieManager
import android.webkit.WebSettings
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry
import java.io.File

/** 单一主引擎下载文件保存桥；不持久保存Cookie或把它加入备份。 */
class BrowserDownloadDocuments : FlutterPlugin, ActivityAware, MethodChannel.MethodCallHandler, PluginRegistry.ActivityResultListener {
    private var app: Context? = null
    private var binding: ActivityPluginBinding? = null
    private var channel: MethodChannel? = null
    private var pending: MethodChannel.Result? = null
    private var source: File? = null
    private var copying = false
    private val worker = java.util.concurrent.Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())

    /** 注册受限文件桥，不预读网页登录信息或扫描缓存内容。 */
    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        app = binding.applicationContext
        channel = MethodChannel(binding.binaryMessenger, "com.love.mingyp/browser_download_documents").also { it.setMethodCallHandler(this) }
    }

    /** 引擎结束释放通道，文件提供方已开始的保存仍由工作线程收尾。 */
    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null); channel = null; app = null
    }

    /** 保存器结果只归当前主窗口，后台引擎没有弹出系统文件选择的入口。 */
    override fun onAttachedToActivity(binding: ActivityPluginBinding) { this.binding = binding; binding.addActivityResultListener(this) }

    /** 配置变化仅撤窗口监听，重建后继续等待同一次系统结果。 */
    override fun onDetachedFromActivityForConfigChanges() { binding?.removeActivityResultListener(this); binding = null }

    /** 新窗口接回待保存任务，不重开第二个保存器。 */
    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) = onAttachedToActivity(binding)

    /** 永久退出明确结束等待者，避免下载页面永远显示保存中。 */
    override fun onDetachedFromActivity() {
        onDetachedFromActivityForConfigChanges()
        // 流式复制已经开始时由线程按实际结果收尾，不能先返回失败造成重复保存。
        if (!copying) { pending?.error("DETACHED", "保存窗口已结束，请重试", null); pending = null; source = null }
    }

    /** 调用方路径只用作固定缓存文件身份，逐层规范校验后才授予流式读取。 */
    private fun sourceFile(context: Context, path: String): File {
        val cache = context.cacheDir.canonicalFile
        val root = File(cache, "browser_downloads")
        val supplied = File(path)
        val parent = supplied.parentFile ?: error("下载缓存路径无效")
        // Android的应用根路径可带系统别名；只在根内严格排除目录或文件的符号链接。
        require(parent.name.startsWith("download_") && supplied.name == "payload")
        require(parent.canonicalFile == File(root, parent.name) && root.canonicalFile == root)
        val file = File(parent.canonicalFile, "payload")
        require(file.canonicalFile == file)
        require(file.isFile) { "本次下载文件已不可用" }
        return file
    }

    /** 只读指定HTTP(S)的Cookie或导出完成缓存，未知方法不具有文件权限。 */
    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val context = app ?: return result.error("DETACHED", "下载连接已结束", null)
        // 系统保存器或Cookie查询异常只回复固定原因，不泄露私人路径或Cookie。
        try {
            when (call.method) {
                // Cookie只在用户已明确下载后按目标网址查询，不跨站复用原请求头。
                "headers" -> {
                    val url = call.argument<String>("url") ?: ""
                    val uri = Uri.parse(url)
                    require(uri.scheme?.lowercase() in listOf("http", "https") && !uri.host.isNullOrEmpty())
                    result.success(mapOf("cookie" to (CookieManager.getInstance().getCookie(url) ?: ""), "userAgent" to WebSettings.getDefaultUserAgent(context)))
                }
                // 保存位置由系统SAF确定，原文件仅限本次完成的私有缓存。
                "save" -> {
                    require(pending == null && !copying) { "正在保存另一份文件" }
                    val host = binding?.activity ?: error("请回到应用前台")
                    source = sourceFile(context, call.argument<String>("path") ?: "")
                    val name = (call.argument<String>("name") ?: "download").replace(Regex("[\\\\/:*?\"<>|\\p{Cntrl}]"), "_").take(180).ifBlank { "download" }
                    pending = result
                    host.startActivityForResult(Intent(Intent.ACTION_CREATE_DOCUMENT).addCategory(Intent.CATEGORY_OPENABLE).setType("application/octet-stream").putExtra(Intent.EXTRA_TITLE, name), 57321)
                }
                // 不提供任意读取或文件打开能力，下载完成也不自动执行内容。
                else -> result.notImplemented()
            }
        } catch (_: Exception) {
            // 仅撤销本次已经登记的保存请求，其他Cookie调用失败不能清掉正在等待的保存器。
            if (pending === result) { pending = null; source = null }
            result.error("DOWNLOAD_DOCUMENT", "下载文件操作未完成，请重新选择保存位置后重试", null)
        }
    }

    /** 系统确认位置后流式复制，完整关闭成功才回复保存完成。 */
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        // 其他插件的选择结果必须继续转发。
        if (requestCode != 57321) return false
        val reply = pending ?: return true
        val context = app
        val file = source
        val uri = data?.data
        // 用户取消只结束保存选择，本次完成的缓存仍可从下载页再次另存。
        if (resultCode != Activity.RESULT_OK || uri == null || context == null || file == null) {
            pending = null; source = null; reply.success(null); return true
        }
        copying = true
        worker.execute {
            // 复制失败可能留下不完整目标，不能把选位成功当作文件保存成功。
            try {
                val checked = sourceFile(context, file.path)
                val expected = checked.length()
                var copied = 0L
                checked.inputStream().buffered().use { input ->
                    (context.contentResolver.openOutputStream(uri, "wt") ?: error("无法打开保存位置")).buffered().use { output ->
                        val buffer = ByteArray(256 * 1024)
                        // 固定缓冲不把大下载文件整体加载进Dart或原生堆。
                        while (true) {
                            val count = input.read(buffer)
                            // 真实EOF才结束，短读继续写入。
                            if (count < 0) break
                            output.write(buffer, 0, count); copied += count
                        }
                    }
                }
                require(copied == expected) { "下载缓存复制不完整" }
                main.post { pending = null; source = null; copying = false; reply.success(uri.toString()) }
            } catch (_: Exception) {
                // 源缓存保留供重试，目标半文件需由用户在文件管理器检查清理。
                main.post { pending = null; source = null; copying = false; reply.error("SAVE_FAILED", "保存未完成，目标位置可能留下不完整文件，请重试", null) }
            }
        }
        return true
    }
}
