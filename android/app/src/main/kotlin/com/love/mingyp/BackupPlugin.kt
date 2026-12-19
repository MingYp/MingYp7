// 职责：Flutter备份页与Android SAF/独立维护进程的桥接，不在运行中的业务库上复制文件。
// 对外入口：BackupPlugin；选取恢复包只写独占暂存，确认后才建立维护门。
package com.love.mingyp

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Handler
import android.os.Looper
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry
import org.json.JSONObject
import java.io.File

/** 单次文件选择与解压互斥，路由取消不改变原业务目录。 */
class BackupPlugin : FlutterPlugin, ActivityAware, MethodChannel.MethodCallHandler, PluginRegistry.ActivityResultListener {
    private var app: Context? = null
    private var host: Activity? = null
    private var binding: ActivityPluginBinding? = null
    private var channel: MethodChannel? = null
    private var pending: MethodChannel.Result? = null
    private var pickingExport = false
    private var busy = false
    private val handler = Handler(Looper.getMainLooper())
    private val executor = java.util.concurrent.Executors.newSingleThreadExecutor()

    /** 只安装主引擎通道，不扫描私人文件或启动维护。 */
    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        app = binding.applicationContext
        channel = MethodChannel(binding.binaryMessenger, "com.love.mingyp/backup").also { it.setMethodCallHandler(this) }
    }
    /** 引擎结束时撤监听，已启动的独立维护由自己的日志继续负责。 */
    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null); channel = null; app = null
    }
    /** SAF必须由真实Activity发起，不能借后台引擎弹系统选择器。 */
    override fun onAttachedToActivity(binding: ActivityPluginBinding) { this.binding = binding; host = binding.activity; binding.addActivityResultListener(this) }
    /** 配置重建时只移除旧Activity监听，Future仍等新窗口接回结果。 */
    override fun onDetachedFromActivityForConfigChanges() { binding?.removeActivityResultListener(this); binding = null; host = null }
    /** 重建后接回同一文件选择请求，不重开另一个选择器。 */
    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) = onAttachedToActivity(binding)
    /** 永久退出时给仍在等待的系统选择明确失败，不保留过期窗口。 */
    override fun onDetachedFromActivity() { onDetachedFromActivityForConfigChanges(); pending?.error("DETACHED", "文件选择窗口已结束", null); pending = null }

    /** 维护资格每次最终提交前重读，禁止活动秒表、朗读或响铃被整包操作强行中断。 */
    private fun requireIdle() {
        val timer = TimerHost.diagnostics()
        val speech = EbookSpeechHost.diagnostics()
        require(timer["stopwatchRunning"] != true && timer["pending"] == 0 && speech["engine"] != true && speech["service"] != true && AlarmHost.rings().isEmpty()) { "请先停止秒表和听书、关闭计时浮窗并结束响铃，等待后台操作完成" }
        require(timer["overlay"] != true) { "请先关闭计时浮窗" }
    }

    /** 只有预览和确认两阶段，原始异常不带入可复制诊断或结果。 */
    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val context = app ?: return result.error("DETACHED", "备份连接已结束", null)
        // 平台前置资格失败只回报未开始，不能建立半份维护任务。
        try {
            when (call.method) {
                // 统计与旧副本清理只走工作线程，和SAF/恢复共用本插件互斥状态。
                "storageSnapshot", "deleteOldRollback" -> {
                    require(!busy && pending == null) { "正在处理上一份文件" }
                    val token = call.argument<String>("id")
                    busy = true
                    executor.execute {
                        // 删除只接受固定维护身份，原生在持锁后重新核对最新回退保护。
                        try {
                            val data = if (call.method == "storageSnapshot") {
                                // 统计仅采样元数据，不打开业务库或删除文件。
                                StorageManagement.snapshot(context)
                            } else {
                                // 另一合法方法才允许逐份删除，持锁后仍复核保护资格。
                                StorageManagement.deleteRollback(context, token ?: "")
                            }
                            handler.post { busy = false; result.success(data) }
                        } catch (_: Exception) {
                            // 失败不声称已经清理完整；页面会重新读取实际剩余占用。
                            handler.post { busy = false; result.error("STORAGE_UNAVAILABLE", "操作未完整完成，请刷新。最近一次回退副本和未完成维护受保护。", null) }
                        }
                    }
                }
                // 状态只返回维护结果和资格，业务内容不穿过此通道。
                "status" -> {
                    val base = BackupMaintenance.root(context)
                    val log = File(base, "result.json")
                    val rollback = File(base, "latest_rollback")
                    result.success(mapOf("result" to if (log.isFile) JSONObject(log.readText()).optString("message") else null, "rollback" to rollback.exists(), "reschedule" to File(base, "reschedule.json").exists()))
                }
                // Dart完整重排成功才清标记，失败留待下次启动重试。
                "rescheduleCompleted" -> {
                    val marker = File(BackupMaintenance.root(context), "reschedule.json")
                    // 只有Dart的提醒重建全部成功才清标记；失败留待下次打开继续重试。
                    if (marker.exists()) check(marker.delete())
                    result.success(null)
                }
                // 回退预览只读清单，真正覆盖前仍重新检查整个包。
                "rollbackPreview" -> {
                    val base = BackupMaintenance.root(context)
                    val token = File(base, "latest_rollback").readText().trim()
                    require(Regex("[a-f0-9-]{36}").matches(token))
                    val stage = BackupArchive.resolve(base, "rollbacks/$token")
                    result.success(BackupArchive.preview(JSONObject(File(stage, "manifest.json").readText())))
                }
                // 取消预览只清其随机暂存，原业务包和回退副本不在此范围。
                "discardStage" -> {
                    require(!busy)
                    val stage = BackupMaintenance.staged(context, call.argument<String>("token") ?: "")
                    // 只清理用户取消预览对应的独占暂存，所有业务根和回退副本均不在此处。
                    if (stage.exists()) check(stage.deleteRecursively())
                    result.success(null)
                }
                // 文件选择阶段互斥，不能让导出结果被另一个恢复请求接走。
                "pickExport", "pickRestore" -> {
                    require(!busy && pending == null) { "正在处理上一份文件" }
                    requireIdle()
                    val activity = host ?: error("请回到应用前台")
                    pickingExport = call.method == "pickExport"
                    val intent = if (pickingExport) Intent(Intent.ACTION_CREATE_DOCUMENT).setType("application/zip").putExtra(Intent.EXTRA_TITLE, "MingYp-backup-${System.currentTimeMillis()}.zip")
                        else Intent(Intent.ACTION_OPEN_DOCUMENT).setType("*/*")
                    intent.addCategory(Intent.CATEGORY_OPENABLE).addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION or Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION)
                    pending = result
                    // 系统选择器启动失败必须释放等待者，否则后续重试会永远被占用。
                    try { activity.startActivityForResult(intent, 57320) }
                    catch (error: Exception) { pending = null; throw error }
                }
                // 最终替换前再次读后台资格，预览期间开启的会话也会阻止覆盖。
                "restore", "rollback" -> {
                    require(!busy && pending == null) { "正在校验文件" }
                    requireIdle()
                    val token = call.argument<String>("token")
                    // 预览身份只来自独占维护目录，调用者不能传入任意路径。
                    if (call.method == "restore") require(File(BackupMaintenance.staged(context, token ?: ""), "manifest.json").isFile) { "请先选择并校验备份" }
                    begin(context, call.method, token = token)
                    result.success(null)
                }
                // 未定义方法不具有任何文件维护权限。
                else -> result.notImplemented()
            }
        } catch (_: Exception) {
            // 返回固定可操作提示，底层异常中可能包含私人路径，不能直接透传。
            result.error("BACKUP_UNAVAILABLE", "文件维护未开始。请先停止秒表/听书、关闭浮窗与响铃，等待其他操作结束，并重新选择可访问的本地文件。", null)
        }
    }

    /** 系统选择取消直接返回null；恢复解压在工作线程完成后返回完整预览身份。 */
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        // 其他插件的选择结果必须继续分派，不能被备份桥误消费。
        if (requestCode != 57320) return false
        val reply = pending ?: return true
        pending = null
        val context = app ?: return true
        val uri = data?.data
        // 取消不是空备份，不建立维护门也不创建业务记录。
        if (resultCode != Activity.RESULT_OK || uri == null) { reply.success(null); return true }
        // URI资格和解压调度同属一次系统选择结果，错误需明确回复Dart等待者。
        try {
            val flags = (data.flags and (Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION))
            context.contentResolver.takePersistableUriPermission(uri, flags)
            // 导出选定目标后立即切冷态；恢复先只解压预览，不动业务根。
            if (pickingExport) {
                // 保存器选择位置前已有Flutter确认，返回后再次复核宿主资格才切冷态。
                requireIdle(); begin(context, "export", uri = uri.toString()); reply.success(mapOf("started" to true))
            } else {
                // 大包校验放工作线程，主线程仍能显示等待和系统窗口。
                busy = true
                val token = java.util.UUID.randomUUID().toString()
                val stage = BackupMaintenance.staged(context, token)
                executor.execute {
                    // 每次随机暂存独立，任何解压失败都不会碰到上次有效包。
                    try {
                        check(stage.mkdirs())
                        val manifest = BackupArchive.unpack(context, uri, File(stage, "payload"))
                        BackupMaintenance.writeJson(File(stage, "manifest.json"), manifest)
                        handler.post { busy = false; reply.success(BackupArchive.preview(manifest) + mapOf("token" to token)) }
                    } catch (_: Exception) {
                        // 删除前stage由随机身份在固定维护根解析，且只属于本次失败的解压。
                        if (stage.canonicalPath.startsWith(BackupMaintenance.root(context).canonicalPath + File.separator)) stage.deleteRecursively()
                        handler.post { busy = false; reply.error("INVALID_BACKUP", "备份读取或校验失败：格式、路径、散列、容量或数据库版本不兼容。当前数据完全未改动。", null) }
                    }
                }
            }
        // 权限失败发生在维护门建立前，只回复错误，用户原包保持原位。
        } catch (_: Exception) { reply.error("BACKUP_URI_FAILED", "无法取得所选文件权限或后台仍有会话，维护未开始，请重新选择本地文件。", null) }
        return true
    }

    /** 先持久化维护门再启动独立进程，主进程由维护窗口核对身份后结束。 */
    private fun begin(context: Context, operation: String, uri: String? = null, token: String? = null) {
        BackupMaintenance.begin(context, operation, uri, token)
        // 维护门必须先落盘；窗口启动失败再明确解除，不能留半份入口状态。
        try {
            context.startActivity(Intent(context, BackupMaintenanceActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        } catch (error: Exception) {
            // 独立窗口未启动则没有复制/覆盖；解除本次门避免把应用永久挡住。
            BackupMaintenance.finish(context, "维护窗口未能启动，数据未改动。")
            throw error
        }
    }
}
