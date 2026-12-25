// 职责：只读空间统计、最近成功导出记录与用户选定旧回退副本的删除；入口由BackupPlugin调用。
// 取舍：不打开运行中的业务SQLite、不读正文，不清缓存；删除只允许固定维护根下非最新的完整身份目录。
package com.love.mingyp

import android.content.Context
import org.json.JSONObject
import java.io.File
import java.io.RandomAccessFile

/** 平台只提供字节计数和维护身份，Flutter负责展示与逐份确认。 */
internal object StorageManagement {
    private val tokenPattern = Regex("[a-f0-9-]{36}")

    /** 大小只描述文件采样，不读取正文或使用数据库页统计冒充实际磁盘占用。 */
    private data class Usage(val bytes: Long, val files: Long)

    /** 校验整个子树的真实路径，目录链接不能扩大统计或删除的范围。 */
    private fun filesWithin(root: File): List<File> {
        val result = mutableListOf<File>()
        // 从固定根递归，普通扫描期间文件被系统移除时跳过其已不存在的身份。
        fun visit(file: File) {
            // 已被系统清理的身份无需再访问，不能把正常采样变化当成可删除新路径。
            if (!file.exists()) return
            require(file.canonicalFile == file.absoluteFile) { "统计范围包含链接" }
            require(file == root || file.absolutePath.startsWith(root.absolutePath + File.separator))
            result.add(file)
            // 只遍历真实目录，文件长度不需要打开内容或映射到内存。
            if (file.isDirectory) {
                // 逐层核对全部后代再授予删除资格，链接或不可读目录使整次校验失败。
                for (child in file.listFiles() ?: error("目录暂时无法读取")) visit(child)
            }
        }
        visit(root)
        return result
    }

    /** 可排除一个已单独计数的子树，防止图片或回退副本在总计中重复相加。 */
    private fun usage(root: File, exclude: File? = null): Usage {
        var bytes = 0L
        var files = 0L
        // 只保留递归栈与计数，书籍或回退目录很大时也不常驻全部文件路径。
        fun visit(file: File) {
            // 被单独计数的子树在进入前排除，不为了过滤再完整遍历一次。
            if (file == exclude || !file.exists()) return
            require(file.canonicalFile == file.absoluteFile) { "统计范围包含链接" }
            // 只读元数据，正常业务写入可能让采样值变化，但不影响数据库连接。
            if (file.isDirectory) {
                // 只枚举当前层子项，统计不常驻整棵目录的路径集合。
                for (child in file.listFiles() ?: error("目录暂时无法读取")) visit(child)
            } else {
                // 普通文件只读长度，目录项本身不伪装成内容字节。
                bytes += file.length()
                files++
            }
        }
        visit(root)
        return Usage(bytes, files)
    }

    /** 最新回退指针损坏时整次管理失败，不能把未知保护身份视为可删除。 */
    private fun latest(base: File): String? {
        val pointer = File(base, "latest_rollback")
        // 首次使用没有回退指针属于正常状态。
        if (!pointer.exists()) return null
        val token = pointer.readText().trim()
        require(tokenPattern.matches(token)) { "最近回退身份无效" }
        return token
    }

    /** 和冷态维护共用跨进程文件锁；任何未完成维护存在时都拒绝管理旧副本。 */
    private fun <T> locked(context: Context, action: (File) -> T): T {
        val base = BackupMaintenance.root(context).canonicalFile
        RandomAccessFile(File(base, "operation.lock"), "rw").channel.use { channel ->
            val ownership = channel.tryLock() ?: error("正在进行文件维护")
            ownership.use {
                require(!BackupMaintenance.pending(context)) { "请先完成当前维护或中断回退" }
                return action(base)
            }
        }
    }

    /** 扫描发生在插件工作线程；业务数据库只统计库文件和现存WAL/SHM，不另开连接。 */
    fun snapshot(context: Context): Map<String, Any?> = locked(context) { base ->
        val live = File(context.applicationInfo.dataDir).canonicalFile
        val groups = mutableListOf<Map<String, Any?>>()
        val names = mapOf("notes.db" to "笔记数据库（含模板与历史图片快照）", "ebook.db" to "阅读数据库（含批注与最近删除）",
            "timer.db" to "时间数据库", "checkin.db" to "记忆数据库", "browser.db" to "上网数据库（含离线文本）",
            "ledger.db" to "记账数据库（含截图附件）", "calc.db" to "计算数据库",
            "music.db" to "音乐数据库（含媒体库元数据与歌词）", "toolbox.db" to "工具箱设置数据库",
            "leisure.db" to "休闲数据库（含HTML游戏索引与内置小游戏最好成绩）")
        // 业务边界用固定白名单命名，不返回书名、笔记标题、网址或账目内容。
        for ((name, _) in BackupArchive.versions) {
            val main = File(live, "databases/$name")
            val files = listOf(main) + listOf("-wal", "-shm", "-journal").map { File(main.absolutePath + it) }
            val values = files.map { usage(it) }
            groups.add(mapOf("label" to names.getValue(name), "bytes" to values.sumOf { it.bytes }, "files" to values.sumOf { it.files }))
        }
        val images = File(live, "app_flutter/notes/images")
        val rollbacks = File(base, "rollbacks")
        val otherGroups = listOf(
            Triple("笔记正文与其他私有文件", File(live, "app_flutter/notes"), images),
            Triple("笔记私有图片", images, null), Triple("书籍私有副本", File(live, "app_flutter/ebook"), null),
            Triple("本地音乐私有音频副本", File(live, "app_flutter/music"), null),
            Triple("音乐封面缓存", File(live, "files/music_covers"), null),
            Triple("上网私有文件", File(live, "app_flutter/browser"), null),
            Triple("休闲HTML小游戏私有副本", File(live, "app_flutter/leisure"), null), Triple("自定义桌面图片", File(live, "files/launcher"), null),
            Triple("应用缓存（含阅读解析缓存与临时选图）", context.cacheDir.canonicalFile, null),
            Triple("系统代码缓存", context.codeCacheDir.canonicalFile, null), Triple("网页本地数据", File(live, "app_webview"), null),
            Triple("本地回退副本", rollbacks, null), Triple("维护暂存与日志", base, rollbacks))
        // 各组互不重叠，列出的总量不宣称等于Android系统设置里的整个应用大小。
        for ((label, root, excluded) in otherGroups) {
            val value = usage(root, excluded)
            groups.add(mapOf("label" to label, "bytes" to value.bytes, "files" to value.files))
        }
        val protected = latest(base)
        val snapshots = mutableListOf<Map<String, Any?>>()
        // 只有平台生成的固定UUID目录可成为可管理条目，未知维护文件不开放删除。
        for (directory in rollbacks.listFiles().orEmpty()) {
            // 未知名字或非目录均不开放管理入口，避免把维护文件误作旧副本。
            if (!directory.isDirectory || !tokenPattern.matches(directory.name)) continue
            val safe = BackupArchive.resolve(base, "rollbacks/${directory.name}")
            val value = usage(safe)
            val manifestFile = File(safe, "manifest.json")
            val metadata = runCatching { JSONObject(manifestFile.readText()) }.getOrNull()
            snapshots.add(mapOf("id" to directory.name, "protected" to (directory.name == protected),
                "createdAt" to (metadata?.optLong("createdAt") ?: directory.lastModified()),
                "version" to (metadata?.optString("appVersion") ?: "清单不可读取"),
                "bytes" to value.bytes, "files" to value.files))
        }
        val exportFile = File(base, "last_export.json")
        val lastExport = if (exportFile.isFile) {
            // 记录损坏明确报错，不把未知状态显示成从未备份。
            val record = JSONObject(exportFile.readText())
            mapOf("completedAt" to record.getLong("completedAt"), "archiveBytes" to record.getLong("archiveBytes"),
                "sourceBytes" to record.getLong("sourceBytes"), "fileCount" to record.getInt("fileCount"), "version" to record.getString("version"))
        } else {
            // 历史版本没有记录是正常状态，不凭回退副本猜测一次成功导出。
            null
        }
        mapOf("sampledAt" to System.currentTimeMillis(), "groups" to groups,
            "rollbacks" to snapshots.sortedByDescending { it["createdAt"] as Long }, "lastExport" to lastExport)
    }

    /** ZIP已经完整关闭后才写成功记录，失败导出或恢复操作都不会推进此时间。 */
    fun recordSuccessfulExport(context: Context, manifest: JSONObject) {
        BackupMaintenance.writeJson(File(BackupMaintenance.root(context), "last_export.json"), JSONObject()
            .put("completedAt", System.currentTimeMillis()).put("archiveBytes", manifest.getLong("archiveBytes"))
            .put("sourceBytes", manifest.getLong("totalBytes")).put("fileCount", manifest.getJSONArray("files").length())
            .put("version", manifest.getString("appVersion")))
    }

    /** 每次删除都在锁内重新核对最新指针，不信任Flutter先前展示的可删除资格。 */
    fun deleteRollback(context: Context, token: String): Map<String, Any?> = locked(context) { base ->
        require(tokenPattern.matches(token)) { "回退副本身份无效" }
        require(token != latest(base)) { "最近一次回退副本受保护" }
        val target = BackupArchive.resolve(base, "rollbacks/$token")
        require(target.isDirectory) { "该副本已不存在" }
        val entries = filesWithin(target)
        val bytes = entries.filter { it.isFile }.sumOf { it.length() }
        // 全部路径先验证，再从最深子项删除；失败保留剩余文件并由页面刷新实际占用。
        for (entry in entries.asReversed()) {
            require(entry.canonicalFile == entry.absoluteFile && (entry == target || entry.absolutePath.startsWith(target.absolutePath + File.separator)))
            check(entry.delete()) { "副本未能完整清理，请刷新查看剩余占用" }
        }
        mapOf("removed" to true, "bytes" to bytes)
    }
}
