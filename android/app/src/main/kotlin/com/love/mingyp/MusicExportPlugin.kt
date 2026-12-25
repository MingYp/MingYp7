// 职责：本地音乐导出为 MP3 的原生桥：SAF 单曲另存为、SAF 选文件夹批量写入（带进度与取消）、非 MP3 自动转码。
// 对外入口：主引擎注册本 FlutterPlugin；Dart 经 com.love.mingyp/music_export 调用。
// 取舍：所有文件读取、转码与流式写出都在单线程执行器串行执行，不把大音频字节数组塞进 MethodChannel；
//       导出已是 MP3 的文件直接复制（无损不重编码），非 MP3 文件先用 MusicMp3Transcoder 转成真正 MP3；
//       写入中断或失败时清理目标半成品文档，避免留下看似正常的损坏 MP3。
package com.love.mingyp

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.provider.DocumentsContract
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry
import java.io.File
import java.util.UUID
import java.util.concurrent.Executors

/** 只注册在主 Flutter 引擎上的本地音乐 MP3 导出桥。 */
class MusicExportPlugin :
    FlutterPlugin,
    ActivityAware,
    MethodChannel.MethodCallHandler,
    PluginRegistry.ActivityResultListener {

    companion object {
        const val CHANNEL = "com.love.mingyp/music_export"
        private const val REQ_CREATE_MP3 = 6121
        private const val REQ_PICK_FOLDER = 6122
    }

    private var appContext: Context? = null
    private var channel: MethodChannel? = null
    private var activity: Activity? = null
    private var activityBinding: ActivityPluginBinding? = null
    private val mainHandler = Handler(Looper.getMainLooper())
    private val executor = Executors.newSingleThreadExecutor()

    // 系统文件/文件夹选择互斥：pendingReply 非空时不允许同时打开第二个 SAF 选择器。
    private var pendingReply: MethodChannel.Result? = null
    private var pendingKind: String? = null
    private var pendingSingleArgs: Map<String, Any?>? = null

    // 导出或转码进行中用户点了「取消」时置 true，执行器在每个文件和每个解码循环检查。
    @Volatile private var cancelled = false

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        appContext = binding.applicationContext
        channel = MethodChannel(binding.binaryMessenger, CHANNEL).also {
            it.setMethodCallHandler(this)
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null)
        channel = null
        appContext = null
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activityBinding = binding
        activity = binding.activity
        binding.addActivityResultListener(this)
    }

    override fun onDetachedFromActivityForConfigChanges() {
        activityBinding?.removeActivityResultListener(this)
        activityBinding = null
        activity = null
    }

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) {
        onAttachedToActivity(binding)
    }

    override fun onDetachedFromActivity() {
        onDetachedFromActivityForConfigChanges()
        // 窗口永久关闭时把还在等系统选择器的请求结掉，避免 Dart 永远 await。
        pendingReply?.error("DETACHED", "文件保存窗口已关闭", null)
        pendingReply = null
        pendingKind = null
        pendingSingleArgs = null
    }

    // ---------------- 方法分发 ----------------

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        try {
            when (call.method) {
                // 取消当前批量导出或单曲转码：只置标记位，立即回给 Dart 让界面响应取消按钮。
                "cancelExport" -> {
                    cancelled = true
                    result.success(null)
                }
                // 供在线下载等非界面场景把非 MP3 文件转码成临时 MP3 文件路径（后台执行后异步返回）。
                "transcodeToMp3File" -> {
                    val args = asMap(call.arguments)
                    val sourcePath = args?.get("sourcePath") as? String
                    if (sourcePath.isNullOrBlank()) {
                        result.error("INVALID_ARGS", "缺少源音频路径", null)
                        return
                    }
                    val title = args["title"] as? String
                    val artist = args["artist"] as? String
                    val album = args["album"] as? String
                    executor.execute {
                        try {
                            val outputFile = transcodeToCacheFileSync(sourcePath, title, artist, album)
                            mainHandler.post { result.success(outputFile.absolutePath) }
                        } catch (error: Exception) {
                            mainHandler.post { result.error("TRANSCODE_FAILED", cleanMessage(error), null) }
                        }
                    }
                }
                "exportSingleMp3" -> startSingleExport(asMap(call.arguments), result)
                "pickExportFolder" -> startPickFolder(result)
                "exportBatchMp3" -> startBatchExport(asMap(call.arguments), result)
                else -> result.notImplemented()
            }
        } catch (error: Exception) {
            result.error("EXPORT_FAILED", cleanMessage(error), null)
        }
    }

    /** 把 arguments 安全转换成 Map；非 Map 一律拒绝。 */
    private fun asMap(raw: Any?): Map<*, *>? = raw as? Map<*, *>

    /** 转码到应用缓存目录一个带随机名的 .mp3 文件，供后台直接调用后立刻返回结果路径。 */
    private fun transcodeToCacheFileSync(
        sourcePath: String,
        title: String?,
        artist: String?,
        album: String?,
    ): File {
        val ctx = appContext ?: throw IllegalStateException("应用上下文不可用")
        val dest = File(ctx.cacheDir, "transcode_${System.currentTimeMillis()}_${UUID.randomUUID().toString().take(8)}.mp3")
        // 后台纯转码任务不受前台界面「取消导出」按钮干扰。
        MusicMp3Transcoder.transcode(ctx, sourcePath, dest, title, artist, album) { false }
        return dest
    }

    // ---------------- 系统选择器启动与结果 ----------------

    private fun startSingleExport(args: Map<*, *>?, result: MethodChannel.Result) {
        if (args == null || pendingReply != null) {
            result.error("BUSY_OR_INVALID", "正在处理另一个导出或缺少参数", null)
            return
        }
        val sourcePath = args["sourcePath"] as? String
        val fileName = safeMp3FileName(args["fileName"] as? String)
        if (sourcePath.isNullOrBlank() || fileName == null) {
            result.error("INVALID_ARGS", "歌曲路径或导出文件名无效", null)
            return
        }
        val act = activity
        if (act == null) {
            result.error("NO_ACTIVITY", "请回到应用界面后再导出", null)
            return
        }
        pendingReply = result
        pendingKind = "single"
        pendingSingleArgs = args.toStringMap()
        cancelled = false
        val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "audio/mpeg"
            putExtra(Intent.EXTRA_TITLE, fileName)
        }
        try {
            act.startActivityForResult(intent, REQ_CREATE_MP3)
        } catch (error: Exception) {
            pendingReply = null
            pendingKind = null
            pendingSingleArgs = null
            result.error("EXPORT_FAILED", "无法打开系统保存位置选择器：${cleanMessage(error)}", null)
        }
    }

    private fun startPickFolder(result: MethodChannel.Result) {
        if (pendingReply != null) {
            result.error("BUSY", "请先完成或关闭当前文件选择窗口", null)
            return
        }
        val act = activity
        if (act == null) {
            result.error("NO_ACTIVITY", "请回到应用界面后再选择文件夹", null)
            return
        }
        pendingReply = result
        pendingKind = "folder"
        cancelled = false
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
            addFlags(Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION or Intent.FLAG_GRANT_PREFIX_URI_PERMISSION)
        }
        try {
            act.startActivityForResult(intent, REQ_PICK_FOLDER)
        } catch (error: Exception) {
            pendingReply = null
            pendingKind = null
            result.error("EXPORT_FAILED", "无法打开系统文件夹选择器：${cleanMessage(error)}", null)
        }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != REQ_CREATE_MP3 && requestCode != REQ_PICK_FOLDER) return false
        val reply = pendingReply
        pendingReply = null
        val kind = pendingKind
        pendingKind = null
        val singleArgs = pendingSingleArgs
        pendingSingleArgs = null
        val uri = data?.data
        // 用户取消或系统返回空地址：统一回 null，界面提示已取消。
        if (reply == null || resultCode != Activity.RESULT_OK || uri == null) {
            reply?.success(null)
            return true
        }
        // 持久授权失败不阻断本次导出（本次会话内临时权限仍有效）。
        try {
            val flags = (data.flags and
                (Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION))
            appContext?.contentResolver?.takePersistableUriPermission(uri, flags)
        } catch (_: Exception) {
        }

        when (kind) {
            "folder" -> reply.success(uri.toString())
            "single" -> writeSingleMp3(uri, singleArgs, reply)
            else -> reply.success(null)
        }
        return true
    }

    // ---------------- 后台写出 ----------------

    private fun writeSingleMp3(uri: Uri, args: Map<String, Any?>?, reply: MethodChannel.Result) {
        val ctx = appContext
        val sourcePath = args?.get("sourcePath") as? String
        val transcode = args?.get("transcode") as? Boolean ?: false
        if (ctx == null || sourcePath.isNullOrBlank()) {
            reply.error("EXPORT_FAILED", "应用上下文或源路径不可用", null)
            return
        }
        executor.execute {
            var tempFile: File? = null
            try {
                cancelled = false
                val sourceFile = File(sourcePath)
                require(sourceFile.isFile) { "源音频文件不存在或已被删除" }
                val fileToWrite: File = if (transcode) {
                    transcodeToCacheFileSync(
                        sourcePath,
                        args["title"] as? String,
                        args["artist"] as? String,
                        args["album"] as? String,
                    ).also { tempFile = it }
                } else sourceFile
                copyFileToDocument(fileToWrite, uri, isCancelled = { cancelled })
                mainHandler.post { reply.success(true) }
            } catch (cancel: MusicExportCancelledException) {
                // 取消时尽量删掉系统保存器里刚创建的半成品文件。
                deleteQuietly(ctx, uri)
                mainHandler.post { reply.success(null) }
            } catch (error: Exception) {
                deleteQuietly(ctx, uri)
                mainHandler.post { reply.error("EXPORT_FAILED", cleanMessage(error), null) }
            } finally {
                tempFile?.let { if (it.exists()) it.delete() }
                cancelled = false
            }
        }
    }

    private fun startBatchExport(args: Map<*, *>?, result: MethodChannel.Result) {
        val ctx = appContext
        val treeUriString = args?.get("treeUri") as? String
        val items = args?.get("items") as? List<*>
        if (ctx == null || treeUriString.isNullOrBlank() || items == null) {
            result.error("INVALID_ARGS", "缺少目标文件夹或导出列表", null)
            return
        }
        val treeUri = Uri.parse(treeUriString)
        // 取出列表快照再交给后台线程，避免 Dart 后续修改集合。
        val jobs = mutableListOf<Map<String, Any?>>()
        for (raw in items) {
            val map = asMap(raw) ?: continue
            val path = map["sourcePath"] as? String ?: continue
            val name = safeMp3FileName(map["fileName"] as? String) ?: continue
            jobs.add(
                mapOf(
                    "sourcePath" to path,
                    "fileName" to name,
                    "transcode" to (map["transcode"] as? Boolean ?: false),
                    "title" to (map["title"] as? String ?: ""),
                    "artist" to (map["artist"] as? String ?: ""),
                    "album" to (map["album"] as? String ?: ""),
                    "displayTitle" to (map["title"] as? String ?: name),
                ),
            )
        }
        cancelled = false
        executor.execute {
            var directCount = 0
            var convertedCount = 0
            val failures = mutableListOf<String>()
            var cancelledOut = false
            val resolver = ctx.contentResolver
            val parentUri = try {
                DocumentsContract.buildDocumentUriUsingTree(treeUri, DocumentsContract.getTreeDocumentId(treeUri))
            } catch (_: Exception) {
                treeUri
            }

            for ((index, job) in jobs.withIndex()) {
                if (cancelled) {
                    cancelledOut = true
                    break
                }
                val title = job["displayTitle"] as? String ?: "第${index + 1}首"
                val progress = mapOf("index" to (index + 1), "total" to jobs.size, "title" to title)
                mainHandler.post { channel?.invokeMethod("onExportProgress", progress) }

                val safeName = safeMp3FileName(job["fileName"] as? String) ?: "track.mp3"
                var createdDoc: Uri? = null
                var tempFile: File? = null
                try {
                    createdDoc = DocumentsContract.createDocument(resolver, parentUri, "audio/mpeg", safeName)
                        ?: throw IllegalStateException("目标文件夹无法创建该文件")
                    val sourcePath = job["sourcePath"] as? String ?: ""
                    val sourceFile = File(sourcePath)
                    require(sourceFile.isFile) { "源音频文件不存在" }
                    val transcode = job["transcode"] as? Boolean ?: false
                    val toWrite: File = if (transcode) {
                        transcodeToCacheFileSync(
                            sourcePath,
                            job["title"] as? String,
                            job["artist"] as? String,
                            job["album"] as? String,
                        ).also { tempFile = it }
                    } else sourceFile
                    copyFileToDocument(toWrite, createdDoc, isCancelled = { cancelled })
                    // 已完整写完才计入成功数。
                    if (transcode) convertedCount++ else directCount++
                } catch (cancel: MusicExportCancelledException) {
                    // 取消当前半成品文件时把它从用户目标文件夹里删掉，不留半截 MP3。
                    createdDoc?.let { deleteQuietly(ctx, it) }
                    cancelledOut = true
                    tempFile?.let { if (it.exists()) it.delete() }
                    break
                } catch (error: Exception) {
                    createdDoc?.let { deleteQuietly(ctx, it) }
                    failures.add("$title（${cleanMessage(error)}）")
                } finally {
                    tempFile?.let { if (it.exists()) it.delete() }
                }
            }
            cancelled = false
            val summary = mapOf(
                "directCount" to directCount,
                "convertedCount" to convertedCount,
                "failures" to failures,
                "cancelled" to cancelledOut,
            )
            mainHandler.post { result.success(summary) }
        }
    }

    /** 把本地 MP3 文件流式复制到 SAF 目标 Uri；使用 wt 模式先截断避免覆盖同名旧文件残留尾巴。 */
    private fun copyFileToDocument(file: File, targetUri: Uri, isCancelled: () -> Boolean) {
        val resolver = appContext?.contentResolver ?: throw IllegalStateException("内容解析器不可用")
        val out = try {
            resolver.openOutputStream(targetUri, "wt")
        } catch (_: Exception) {
            resolver.openOutputStream(targetUri, "w")
        } ?: throw IllegalStateException("系统拒绝写入所选位置")

        out.use { output ->
            file.inputStream().use { input ->
                val buffer = ByteArray(64 * 1024)
                while (true) {
                    if (isCancelled()) throw MusicExportCancelledException("已取消")
                    val read = input.read(buffer)
                    if (read <= 0) break
                    output.write(buffer, 0, read)
                }
                output.flush()
            }
        }
    }

    /** 尽力删除目标半成品文档；删除失败只忽略原错误，不覆盖主错误信息。 */
    private fun deleteQuietly(ctx: Context, uri: Uri) {
        try {
            DocumentsContract.deleteDocument(ctx.contentResolver, uri)
        } catch (_: Exception) {
        }
    }

    /** 清理文件名中的路径分隔符和非法字符，保证以 .mp3 结尾且长度合理。 */
    private fun safeMp3FileName(raw: String?): String? {
        val trimmed = raw?.trim() ?: return null
        val cleaned = trimmed.replace('/', '_').replace('\\', '_')
            .replace(Regex("[\\u0000-\\u001F]"), "").take(120).trim()
        if (cleaned.isEmpty()) return null
        return if (cleaned.lowercase().endsWith(".mp3")) cleaned else "$cleaned.mp3"
    }

    /** 提取适合直接展示给用户的错误描述；去掉底层路径噪音并限制长度。 */
    private fun cleanMessage(error: Throwable): String {
        val raw = error.message?.trim().orEmpty()
        val base = if (raw.isEmpty()) "未知错误" else raw
        return base.take(160)
    }
}

// ---------------- 小工具扩展 ----------------

/** Map<*, *> 转为键均为 String 的 MutableMap，供参数跨线程保存使用。 */
private fun Map<*, *>.toStringMap(): Map<String, Any?> {
    val result = HashMap<String, Any?>()
    for ((key, value) in entries) {
        if (key is String) result[key] = value
    }
    return result
}
