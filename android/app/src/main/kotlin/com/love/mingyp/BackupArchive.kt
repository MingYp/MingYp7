// 职责：整包备份的文件清单、流式ZIP、SHA-256校验及离线SQLite完整性检查。
// 对外入口：BackupArchive；仅接受固定业务根，不接触WebView、Cookie、登录状态或任意宿主路径。
package com.love.mingyp

import android.content.Context
import android.database.sqlite.SQLiteDatabase
import android.net.Uri
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.FileOutputStream
import java.io.FilterOutputStream
import java.io.OutputStream
import java.security.MessageDigest
import java.util.zip.ZipEntry
import java.util.zip.ZipInputStream
import java.util.zip.ZipOutputStream

/** 物理文件维护边界；调用者必须先停止业务进程才可扫描当前业务根。 */
internal object BackupArchive {
    /** 统计真正写往保存器的压缩字节，未知文件提供方大小不被误报为零。 */
    private class ArchiveCounter(output: OutputStream) : FilterOutputStream(output) {
        var bytes = 0L
            private set

        /** 直接写向下游并计数，避免父类逐字节回调造成重复累计。 */
        override fun write(value: Int) { out.write(value); bytes++ }

        /** 块写入保持固定缓冲，不把整份备份加载进内存只为计算文件大小。 */
        override fun write(buffer: ByteArray, offset: Int, length: Int) {
            out.write(buffer, offset, length)
            bytes += length
        }
    }
    // 白名单版本与在用的 Dart 数据库迁移版本同步；表格工具已移除，不再纳入整包备份。
    val versions = linkedMapOf("notes.db" to 7, "ebook.db" to 8, "timer.db" to 12,
        "checkin.db" to 14, "browser.db" to 6, "ledger.db" to 12, "calc.db" to 7,
        "music.db" to 1, "toolbox.db" to 1, "leisure.db" to 2)
    val keys = versions.keys.map { "databases/$it" } + listOf(
        "app_flutter/notes", "app_flutter/ebook", "app_flutter/browser", "app_flutter/music",
        "app_flutter/leisure", "files/launcher", "files/music_covers",
        "shared_prefs/launcher_icon.xml", "shared_prefs/alarm_platform_v1.xml")
    private const val MAX_FILES = 200000
    private const val MAX_TOTAL = 34359738368L

    /** 固定根内解析；拒绝符号链接和越界路径，ZIP名称不获得文件系统权限。 */
    fun resolve(base: File, relative: String): File {
        require(relative.isNotEmpty() && !relative.startsWith("/") && !relative.contains('\\') && !relative.contains(':')) { "备份路径无效" }
        require(relative.split('/').none { it.isEmpty() || it == "." || it == ".." }) { "备份路径越界" }
        // 系统dataDir祖先本身可为Android合法别名；先规范固定根，再拒绝包内条目的链接。
        val file = File(base.canonicalFile, relative)
        require(file.canonicalPath == file.absolutePath && file.canonicalPath.startsWith(base.canonicalPath + File.separator)) { "备份包含链接或越界路径" }
        return file
    }

    /** 每个文件名必须属于已知根，未知目录一律拒绝，不接受WebView目录或系统偏好。 */
    fun allowed(name: String): Boolean = keys.any { key -> name == key || (key in listOf("app_flutter/notes", "app_flutter/ebook", "app_flutter/browser", "app_flutter/music", "app_flutter/leisure", "files/launcher", "files/music_covers") && name.startsWith("$key/")) }

    /** 冷态数据库先检查点再核对完整性；WAL繁忙表明仍有连接，整份中止。 */
    fun checkDatabase(file: File, name: String, checkpoint: Boolean): Int {
        val flags = if (checkpoint) SQLiteDatabase.OPEN_READWRITE else SQLiteDatabase.OPEN_READONLY
        val version = SQLiteDatabase.openDatabase(file.absolutePath, null, flags).use { db ->
            // 只有主进程已经退出的冷态源才允许合并WAL，不能在UI正常运行时调用。
            if (checkpoint) db.rawQuery("PRAGMA wal_checkpoint(TRUNCATE)", null).use { cursor ->
                require(cursor.moveToFirst() && cursor.getInt(0) == 0) { "数据库仍繁忙，未复制" }
            }
            db.rawQuery("PRAGMA integrity_check", null).use { cursor ->
                require(cursor.moveToFirst() && cursor.getString(0) == "ok" && !cursor.moveToNext()) { "数据库完整性检查失败" }
            }
            db.rawQuery("PRAGMA foreign_key_check", null).use { cursor ->
                require(!cursor.moveToFirst()) { "数据库关联完整性检查失败" }
            }
            val version = db.version
            require(version in 1..versions.getValue(name)) { "备份数据库版本高于当前应用，或版本无效" }
            version
        }
        // WAL库只读打开也可能产生空旁路文件，关闭连接后清理，避免污染后续文件清单。
        clearColdSidecars(file)
        return version
    }

    /** 仅供无连接的维护进程使用；非空事务文件拒绝删除，避免遗漏正文依赖的数据。 */
    fun clearColdSidecars(file: File) {
        // SHM只保存索引，WAL和回滚日志则必须为空才可安全移除。
        for (suffix in listOf("-wal", "-shm", "-journal")) {
            val sidecar = File(file.absolutePath + suffix)
            // 缺失属于已经清理的正常状态，保证中断恢复可以反复执行。
            if (sidecar.exists()) {
                require(suffix == "-shm" || sidecar.length() == 0L) { "冷态数据库仍有事务旁路数据，未继续替换" }
                check(sidecar.delete()) { "无法清理冷态数据库旁路文件" }
            }
        }
    }

    /** 流式散列读取，不把书籍或全部附件复制到内存。 */
    private fun digest(file: File): String {
        val hash = MessageDigest.getInstance("SHA-256")
        file.inputStream().buffered().use { input ->
            val buffer = ByteArray(256 * 1024)
            // 每次只保留一个小块，原文件任意大小都使用固定缓冲。
            while (true) {
                val count = input.read(buffer)
                // 真实EOF才结束，不能因某个缓冲块较短就截断散列。
                if (count < 0) break
                hash.update(buffer, 0, count)
            }
        }
        return hash.digest().joinToString("") { "%02x".format(it.toInt() and 255) }
    }

    /** 只枚举固定业务根；空目录用presentRoots保留，未初始化的数据库不凭空创建。 */
    fun manifest(context: Context): JSONObject {
        val root = File(context.applicationInfo.dataDir).canonicalFile
        val files = JSONArray()
        val present = JSONArray()
        val dbVersions = JSONObject()
        var total = 0L
        // 冷态源所有连接已结束，逐库检查点后才开始枚举或散列。
        for ((name, _) in versions) {
            val file = context.getDatabasePath(name)
            // 未初始化模块不创建空库，备份只记录用户已有的数据范围。
            if (file.exists()) {
                dbVersions.put(name, checkDatabase(file, name, checkpoint = true))
            }
        }
        // 附件和偏好仅遍历固定白名单，浏览器登录目录始终排除。
        for (key in keys) {
            val item = resolve(root, key)
            // 未建立功能库是合法状态，恢复时对应目标根应整体移除。
            if (!item.exists()) continue
            present.put(key)
            val candidates = if (item.isDirectory) item.walkTopDown().filter { it.isFile }.toList() else listOf(item)
            // 每个真实文件独立核对路径与技术上限，再写大小和散列。
            for (file in candidates) {
                val relative = file.relativeTo(root).invariantSeparatorsPath
                require(allowed(relative)) { "备份含未知业务路径" }
                resolve(root, relative)
                total += file.length()
                require(files.length() < MAX_FILES && total <= MAX_TOTAL) { "备份超过文件数量或32GiB技术范围" }
                files.put(JSONObject().put("path", relative).put("size", file.length()).put("sha256", digest(file)))
            }
        }
        // 版本取实际安装包元数据，避免源码构建号升级后仍导出固定旧版本说明。
        val packageInfo = context.packageManager.getPackageInfo(context.packageName, 0)
        val versionCode = if (android.os.Build.VERSION.SDK_INT >= 28) {
            // 新系统保留完整长版本号，拆分架构包也记录真实安装元数据。
            packageInfo.longVersionCode
        } else {
            // 旧系统只有整型接口，提升到Long后沿用相同清单格式。
            packageInfo.versionCode.toLong()
        }
        return JSONObject().put("format", "MingYp-local-backup").put("formatVersion", 1)
            .put("createdAt", System.currentTimeMillis()).put("appVersion", "${packageInfo.versionName} (versionCode $versionCode)")
            .put("cookieIncluded", false).put("encrypted", false).put("totalBytes", total)
            .put("presentRoots", present).put("databaseVersions", dbVersions).put("files", files)
    }

    /** 关闭ZIP成功后才报告导出完成；失败文件可能留在用户选择位置，结果必须说明。 */
    fun export(context: Context, destination: Uri): JSONObject {
        val manifest = manifest(context)
        val root = File(context.applicationInfo.dataDir).canonicalFile
        val output = context.contentResolver.openOutputStream(destination, "wt") ?: error("无法打开备份保存位置")
        val counter = ArchiveCounter(output)
        ZipOutputStream(counter.buffered()).use { zip ->
            zip.putNextEntry(ZipEntry("manifest.json"))
            zip.write(manifest.toString().toByteArray(Charsets.UTF_8)); zip.closeEntry()
            val files = manifest.getJSONArray("files")
            // 清单与归档都基于同一冷态根，复制期间业务进程仍被维护门禁止启动。
            for (index in 0 until files.length()) {
                val name = files.getJSONObject(index).getString("path")
                zip.putNextEntry(ZipEntry("payload/$name"))
                resolve(root, name).inputStream().buffered().use { it.copyTo(zip, 256 * 1024) }
                zip.closeEntry()
            }
        }
        // ZIP和保存器都完整关闭后再返回真实写出大小，失败不会产生新的成功记录。
        return manifest.put("archiveBytes", counter.bytes)
    }

    /** 只在独占暂存目录展开，逐项限制实际解压字节，绝不直接写当前业务文件。 */
    fun unpack(context: Context, source: Uri, stage: File): JSONObject {
        require(!stage.exists()) { "恢复暂存目录已存在" }
        check(stage.mkdirs()) { "无法建立恢复暂存目录" }
        var manifest: JSONObject? = null
        val seen = mutableSetOf<String>()
        var total = 0L
        val input = context.contentResolver.openInputStream(source) ?: error("无法读取备份文件")
        ZipInputStream(input.buffered()).use { zip ->
            // ZIP条目按真实字节展开，声明尺寸不能绕过上限。
            while (true) {
                val entry = zip.nextEntry ?: break
                val name = entry.name
                require(!entry.isDirectory && seen.add(name) && seen.size <= MAX_FILES + 1) { "备份含重复、目录或过多条目" }
                // 清单和业务载荷分别处理，清单只进内存并限制体积。
                if (name == "manifest.json") {
                    val bytes = java.io.ByteArrayOutputStream()
                    val buffer = ByteArray(65536)
                    // 按实际展开大小限制清单，不能依赖ZIP提供的声明长度。
                    while (true) {
                        val n = zip.read(buffer)
                        // 只在当前条目结束时交给JSON解析，不能把部分清单当作完整范围。
                        if (n < 0) break
                        require(bytes.size() + n <= 32 * 1024 * 1024) { "备份清单过大" }
                        bytes.write(buffer, 0, n)
                    }
                    manifest = JSONObject(bytes.toString("UTF-8"))
                } else {
                    // 所有非清单条目都必须是已允许业务路径，不能接受任意宿主文件。
                    require(name.startsWith("payload/")) { "备份含未知条目" }
                    val relative = name.removePrefix("payload/")
                    require(allowed(relative)) { "备份包含不允许恢复的路径" }
                    val file = resolve(stage, relative)
                    check(file.parentFile!!.mkdirs() || file.parentFile!!.isDirectory)
                    FileOutputStream(file).use { output ->
                        val buffer = ByteArray(256 * 1024)
                        // 磁盘写入前计数，ZIP炸弹不能靠虚假entry.size突破总量限制。
                        while (true) {
                            val n = zip.read(buffer)
                            // 当前文件完整结束才关闭并同步，短读继续处理。
                            if (n < 0) break
                            total += n; require(total <= MAX_TOTAL) { "备份展开超过32GiB技术范围" }
                            output.write(buffer, 0, n)
                        }
                        output.fd.sync()
                    }
                }
                zip.closeEntry()
            }
        }
        val result = manifest ?: error("备份缺少清单")
        verify(stage, result)
        return result
    }

    /** 校验每个文件的大小、散列、根清单及数据库版本，不接受额外未声明文件。 */
    fun verify(stage: File, manifest: JSONObject, live: Boolean = false) {
        require(manifest.getString("format") == "MingYp-local-backup" && manifest.getInt("formatVersion") == 1 && !manifest.getBoolean("cookieIncluded") && !manifest.getBoolean("encrypted")) { "备份格式不兼容" }
        val expected = mutableSetOf<String>()
        val files = manifest.getJSONArray("files")
        require(files.length() <= MAX_FILES) { "备份文件过多" }
        var total = 0L
        // 哈希先全部通过才允许预览确认；任何缺失、截断或重复都拒绝。
        for (index in 0 until files.length()) {
            val row = files.getJSONObject(index); val name = row.getString("path")
            require(allowed(name) && expected.add(name)) { "清单路径重复或不允许" }
            val file = resolve(stage, name)
            require(file.isFile && file.length() == row.getLong("size") && digest(file) == row.getString("sha256")) { "备份文件校验失败" }
            total += file.length(); require(total <= MAX_TOTAL)
        }
        require(total == manifest.getLong("totalBytes")) { "备份总大小不一致" }
        // 当前应用根还含Cookie等排除目录，只枚举白名单；暂存根则拒绝任何额外文件。
        val actual = if (live) keys.flatMap { key ->
            val item = resolve(stage, key)
            // 缺失根为空集，文件根取自身，目录根只枚举文件以匹配清单语义。
            if (!item.exists()) emptyList() else if (item.isFile) listOf(key)
            else item.walkTopDown().filter { it.isFile }.map { it.relativeTo(stage).invariantSeparatorsPath }.toList()
        }.toSet() else stage.walkTopDown().filter { it.isFile }.map { it.relativeTo(stage).invariantSeparatorsPath }.toSet()
        require(actual == expected) { "备份含有未声明文件" }
        val roots = manifest.getJSONArray("presentRoots")
        val present = (0 until roots.length()).map { roots.getString(it) }
        require(present.toSet().size == present.size && present.all { it in keys } && expected.all { name -> present.any { name == it || name.startsWith("$it/") } }) { "备份根目录清单不一致" }
        // 空目录也需恢复，创建动作仅发生在本次独占暂存内。
        for (key in present) {
            // 只有目录型业务根可补空目录，数据库或偏好根不能变成目录。
            if (key in listOf("app_flutter/notes", "app_flutter/ebook", "app_flutter/browser", "app_flutter/music", "app_flutter/leisure", "files/launcher", "files/music_covers")) resolve(stage, key).mkdirs()
        }
        val dbVersions = manifest.getJSONObject("databaseVersions")
        // 逐库核对实际schema版本，高版本包在用户最终确认前就拒绝。
        for ((name, _) in versions) {
            val file = File(stage, "databases/$name")
            // 实体存在必须有版本声明；实体缺失也不能谎报含有该数据库。
            if (file.exists()) require(dbVersions.has(name) && checkDatabase(file, name, checkpoint = false) == dbVersions.getInt(name)) { "数据库版本与清单不一致" }
            // 缺库是合法未初始化状态，但清单不能包含虚假的版本。
            else require(!dbVersions.has(name)) { "备份缺少清单声明的数据库" }
        }
    }

    /** 结果只向Flutter提供可读计数和范围，不把宿主绝对路径放进恢复预览。 */
    fun preview(manifest: JSONObject): Map<String, Any?> = mapOf(
        "createdAt" to manifest.getLong("createdAt"), "appVersion" to manifest.getString("appVersion"),
        "fileCount" to manifest.getJSONArray("files").length(), "bytes" to manifest.getLong("totalBytes"),
        "databases" to manifest.getJSONObject("databaseVersions").keys().asSequence().toList(),
        "presentRoots" to (0 until manifest.getJSONArray("presentRoots").length()).map { manifest.getJSONArray("presentRoots").getString(it) },
    )
}
