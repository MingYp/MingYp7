// 职责：跨进程维护门、冷态整包覆盖日志与回退；对外入口由BackupPlugin/维护Activity调用。
// 取舍：数据库只在业务进程结束后检查点，先完整校验再替换；中断日志存在时不启动业务引擎。
package com.love.mingyp

import android.content.Context
import android.net.Uri
import android.os.Process
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.FileOutputStream

internal object BackupMaintenance {
    /** 独立内部目录不在备份白名单内，恢复不会覆盖自身日志或回退副本。 */
    fun root(context: Context): File = File(context.noBackupFilesDir, "local_maintenance").also { check(it.mkdirs() || it.isDirectory) }

    /** 使用临时文件fsync后重命名，进程退出不会把半份JSON当作有效指令。 */
    fun writeJson(file: File, value: JSONObject) {
        val temp = File(file.parentFile, file.name + ".new")
        FileOutputStream(temp).use { output -> output.write(value.toString().toByteArray(Charsets.UTF_8)); output.fd.sync() }
        check(temp.renameTo(file)) { "无法原子保存维护日志" }
        syncDirectory(file.parentFile!!)
    }

    /** 日志文件和根目录重命名都需同步父目录，避免突然掉电只保留数据而丢失恢复指针。 */
    private fun syncDirectory(directory: File) {
        val descriptor = android.system.Os.open(directory.absolutePath, android.system.OsConstants.O_RDONLY, 0)
        // 无论同步结果如何都关闭描述符，避免维护失败时耗尽文件句柄。
        try { android.system.Os.fsync(descriptor) }
        finally { android.system.Os.close(descriptor) }
    }

    /** 回退指针先同步文件再原子替换，父目录同步不能替代文件数据落盘。 */
    private fun writePointer(base: File, value: String) {
        val temp = File(base, "latest_rollback.new")
        FileOutputStream(temp).use { output -> output.write(value.toByteArray(Charsets.UTF_8)); output.fd.sync() }
        check(temp.renameTo(File(base, "latest_rollback"))) { "无法保存回退指针" }
        syncDirectory(base)
    }

    /** 新包逐文件fsync，完成前绝不删除覆盖日志；没有业务正文解析或内容改写。 */
    private fun copyDurably(source: File, target: File) {
        require(!target.exists()) { "恢复目标已存在" }
        // 目录保留附件层级，普通文件逐份同步，整根完成后才处理下一根。
        if (source.isDirectory) {
            check(target.mkdirs())
            // 目录内所有文件均已通过暂存清单校验，仍逐项拒绝链接并保持相对层级。
            for (child in source.listFiles() ?: error("无法枚举恢复目录")) {
                require(child.canonicalPath == child.absolutePath) { "恢复源包含链接" }
                copyDurably(child, File(target, child.name))
            }
            syncDirectory(target)
        } else {
            // 内容先落盘，再由下方同步父目录中新建的目录项。
            source.inputStream().buffered().use { input ->
                FileOutputStream(target).use { output -> input.copyTo(output, 256 * 1024); output.fd.sync() }
            }
        }
        syncDirectory(target.parentFile!!)
    }

    /** 所有输入路径只能落在维护目录下，不能把Dart传来的路径直接当作操作目标。 */
    fun staged(context: Context, token: String): File {
        require(Regex("[a-f0-9-]{36}").matches(token)) { "暂存身份无效" }
        return BackupArchive.resolve(root(context), "staged/$token")
    }

    /** 标记由当前UI进程写入，独立进程启动后先核对并结束所有业务引擎。 */
    fun begin(context: Context, operation: String, uri: String? = null, token: String? = null) {
        require(operation in setOf("export", "restore", "rollback", "recover"))
        val base = root(context)
        require(!File(base, "active.json").exists()) { "已有维护任务，请先完成或恢复" }
        writeJson(File(base, "active.json"), JSONObject().put("operation", operation).put("uri", uri).put("token", token).put("sourcePid", Process.myPid()))
    }

    /** 维护未完成时只启动独立维护进程，任何广播/服务都不能重建SQLite连接。 */
    fun pending(context: Context): Boolean = File(root(context), "active.json").exists() || File(root(context), "journal.json").exists()

    /** 业务进程已结束后运行；文件校验失败时原包不变，覆盖失败时先执行回退。 */
    fun execute(context: Context): String {
        val base = root(context)
        // 上次中断最先恢复原包，绝不能在一半新一半旧的业务根上继续导出。
        if (File(base, "journal.json").exists()) {
            recover(context)
            finish(context, "上次恢复中断，已回退原数据。请重新打开应用检查。")
            return "上次恢复中断，已回退原数据。"
        }
        val job = JSONObject(File(base, "active.json").readText())
        // 已校验提交但尚未来得及解除维护门时，重启只补结束步骤，不能再次覆盖并改变回退基准。
        if (job.optBoolean("committed", false)) {
            val message = "整包维护已完成，恢复前数据仍保留在本地回退副本。请重新打开应用。"
            finish(context, message)
            return message
        }
        val message = when (job.getString("operation")) {
            // 普通备份只导出冷态快照，不取消提醒或覆盖业务文件。
            "export" -> {
                val manifest = BackupArchive.export(context, Uri.parse(job.getString("uri")))
                // 导出成功记录只由完整关闭的ZIP推进，记录失败需与已写成的备份分开说明。
                val recorded = try { StorageManagement.recordSuccessfulExport(context, manifest); true }
                    catch (_: Exception) { false /* 备份本身已完成，失败仅限本机管理记录。 */ }
                // 导出事实与本机记录更新分别反馈，记录失败不能诱导用户误删已经写成的备份。
                "备份已保存：${manifest.getJSONArray("files").length()}个文件。此包未加密，含私人资料，不含Cookie/登录状态。" +
                    if (recorded) "" else " 最近成功导出记录未能更新，请保留本次备份文件。"
            }
            // 暂存预览后仍重新校验，确认之后的数据损坏也不能进入业务根。
            "restore" -> {
                val stage = staged(context, job.getString("token"))
                val manifest = JSONObject(File(stage, "manifest.json").readText())
                BackupArchive.verify(File(stage, "payload"), manifest)
                replace(context, File(stage, "payload"), manifest)
                "整包恢复完成；恢复前原包已保留为本地回退副本。请重新打开应用；系统权限和桌面快捷方式需按系统实际状态核对。"
            }
            // 回退也是完整替换，本次操作前的当前包仍会再保留一份。
            "rollback" -> {
                val token = File(base, "latest_rollback").readText().trim()
                val stage = BackupArchive.resolve(base, "rollbacks/$token")
                val manifest = JSONObject(File(stage, "manifest.json").readText())
                BackupArchive.verify(File(stage, "payload"), manifest)
                replace(context, File(stage, "payload"), manifest)
                "已恢复到上次整包恢复前的数据；本次替换前数据另存为新的回退副本。请重新打开应用。"
            }
            // 未知任务不推断为恢复，避免错误指令触发数据覆盖。
            else -> error("没有可恢复的中断日志")
        }
        finish(context, message)
        return message
    }

    /** 每次覆盖先冻结原包清单，再按固定根移动；失败由日志恢复，不依赖内存中的步骤号。 */
    private fun replace(context: Context, source: File, incoming: JSONObject) {
        val base = root(context)
        val live = File(context.applicationInfo.dataDir).canonicalFile
        val oldManifest = BackupArchive.manifest(context)
        val id = java.util.UUID.randomUUID().toString()
        val rollback = BackupArchive.resolve(base, "rollbacks/$id")
        check(File(rollback, "payload").mkdirs())
        writeJson(File(rollback, "manifest.json"), oldManifest)
        val original = oldManifest.getJSONArray("presentRoots")
        // 日志先fsync，后续任意根重命名前都已有可恢复的原始存在性证据。
        writeJson(File(base, "journal.json"), JSONObject().put("rollback", id).put("originalRoots", original)
            .put("previousRollback", File(base, "latest_rollback").takeIf { it.isFile }?.readText()?.trim()))
        // 开始替换后的所有失败都经过日志补偿，禁止开放混合版本数据。
        try {
            // 取消旧系统身份只在真正覆盖时执行；普通备份完全保留现有提醒安排。
            cancelSystemSchedules(context)
            // 所有目标只来自固定白名单；源数据已在独占暂存中完整验证。
            for (key in BackupArchive.keys) {
                val target = BackupArchive.resolve(live, key)
                val old = BackupArchive.resolve(File(rollback, "payload"), key)
                val next = BackupArchive.resolve(source, key)
                check(old.parentFile!!.mkdirs() || old.parentFile!!.isDirectory)
                // 原根存在时先移入回退目录，永远不先删除用户原文件。
                if (target.exists()) {
                    check(target.renameTo(old)) { "无法保留原数据，已中止覆盖" }
                    // 两个父目录先落盘，确保开始复制新包前已经可以找到旧根。
                    syncDirectory(old.parentFile!!)
                    syncDirectory(target.parentFile!!)
                }
                check(target.parentFile!!.mkdirs() || target.parentFile!!.isDirectory)
                // 新包缺少此根时保持移除状态，整包覆盖不能掺入旧模块内容。
                if (next.exists()) {
                    // 来源保留完整副本；即使这是回退包，失败后也不能把该包移动得残缺。
                    copyDurably(next, target)
                }
            }
            // 替换后仍在冷态，按相同清单复核全部文件再宣告成功。
            BackupArchive.verify(live, incoming, live = true)
            writePointer(base, id)
            // 提交标记仍和journal共存；恢复入口先检查journal，以整份校验为最终边界。
            val active = File(base, "active.json")
            val job = JSONObject(active.readText()).put("committed", true)
            writeJson(active, job)
            check(File(base, "journal.json").delete()) { "恢复成功但日志清理未完成，将在下次启动安全回退" }
            syncDirectory(base)
        } catch (error: Exception) {
            // 提交日志已删除时不能再声称回退，保留已提交标记供下次补齐收尾。
            if (!File(base, "journal.json").exists()) {
                throw IllegalStateException("整包已替换，但维护收尾未完成；请重新打开应用继续收尾", error)
            }
            // 回退失败时保留journal和active，主进程门持续关闭，禁止使用混合数据。
            recover(context)
            throw IllegalStateException("整包恢复未提交，原数据已回退；请重新选择备份", error)
        }
    }

    /** 中断恢复只读取日志列出的回退根；原先不存在的根才允许移除新建目标。 */
    fun recover(context: Context) {
        val base = root(context)
        val log = File(base, "journal.json")
        // 没有日志代表尚未开始覆盖，用户文件无需补偿。
        if (!log.exists()) return
        val journal = JSONObject(log.readText())
        val id = journal.getString("rollback")
        require(Regex("[a-f0-9-]{36}").matches(id))
        val rollback = BackupArchive.resolve(base, "rollbacks/$id/payload")
        val live = File(context.applicationInfo.dataDir).canonicalFile
        val roots = journal.getJSONArray("originalRoots")
        val original = (0 until roots.length()).map { roots.getString(it) }.toSet()
        require(original.all { it in BackupArchive.keys })
        // 只有已移出的旧根才覆盖回去，尚未处理的原根保持原位。
        for (key in BackupArchive.keys) {
            val old = BackupArchive.resolve(rollback, key)
            val target = BackupArchive.resolve(live, key)
            // 冷态校验可能创建空旁路文件，复原旧库前排除新库身份残留。
            if (key.startsWith("databases/")) BackupArchive.clearColdSidecars(target)
            // 旧根尚在回退目录才补偿，已经复原的根在重试时保持原位。
            if (old.exists()) {
                // 目标已被新包占据才删除；已核对为固定业务根且旧根仍在回退目录。
                if (target.exists()) check(target.deleteRecursively()) { "无法移除中断的新数据" }
                check(target.parentFile!!.mkdirs() || target.parentFile!!.isDirectory)
                check(old.renameTo(target)) { "原数据回退尚未完成" }
                syncDirectory(target.parentFile!!)
                syncDirectory(old.parentFile!!)
            } else if (key !in original && target.exists()) {
                // 原始清单证实此根原先不存在，仅撤销本次新创建的根。
                check(target.deleteRecursively()) { "无法撤销本次新根" }
                syncDirectory(target.parentFile!!)
            }
        }
        val previous = journal.optString("previousRollback").takeIf { Regex("[a-f0-9-]{36}").matches(it) }
        val pointer = File(base, "latest_rollback")
        // 回退完成后恢复原指针，不能指向已被本次补偿移空的目录。
        if (previous == null) {
            // 首次覆盖前没有回退包，补偿后不能指向已经移空的目录。
            if (pointer.exists()) check(pointer.delete())
            syncDirectory(base)
        } else {
            // 恢复原指针，让用户仍可访问本次操作前已有的完整回退包。
            writePointer(base, previous)
        }
        check(log.delete()) { "回退日志尚未清理" }
        syncDirectory(base)
    }

    /** 正常结束才解除维护门，结果保存在维护目录供下次Flutter页面读取。 */
    fun finish(context: Context, message: String) {
        val base = root(context)
        require(!File(base, "journal.json").exists()) { "仍有未完成回退，不能开放业务引擎" }
        writeJson(File(base, "result.json"), JSONObject().put("message", message).put("time", System.currentTimeMillis()))
        val active = File(base, "active.json")
        // active不存在也可能是上次只留下journal，已回退后允许正常退出维护。
        if (active.exists()) check(active.delete()) { "无法解除维护门" }
        syncDirectory(base)
    }

    /** 与锁定通知插件23.0.1的调度身份一致，仅撤销本应用PendingIntent，不影响其他应用。 */
    private fun cancelSystemSchedules(context: Context) {
        val base = root(context)
        // 标记先落盘；覆盖失败回退后也需要重建被撤销的旧包提醒。
        writeJson(File(base, "reschedule.json"), JSONObject().put("required", true))
        AlarmHost.cancelForRestore(context)
        val prefs = context.getSharedPreferences("scheduled_notifications", Context.MODE_PRIVATE)
        val rows = JSONArray(prefs.getString("scheduled_notifications", "[]") ?: "[]")
        val manager = context.getSystemService(Context.ALARM_SERVICE) as android.app.AlarmManager
        // 系统调度逐身份撤销，不能只清插件缓存却遗留已注册通知。
        for (index in 0 until rows.length()) {
            val id = rows.getJSONObject(index).getInt("id")
            val intent = android.content.Intent(context, com.dexterous.flutterlocalnotifications.ScheduledNotificationReceiver::class.java)
            val pending = android.app.PendingIntent.getBroadcast(context, id, intent, android.app.PendingIntent.FLAG_NO_CREATE or android.app.PendingIntent.FLAG_IMMUTABLE)
            // 身份不存在时无需构造新提醒，存在则撤销调度并销毁旧意图。
            if (pending != null) { manager.cancel(pending); pending.cancel() }
        }
        check(prefs.edit().putString("scheduled_notifications", "[]").commit()) { "无法重置旧提醒缓存" }
        (context.getSystemService(Context.NOTIFICATION_SERVICE) as android.app.NotificationManager).cancelAll()
    }
}
