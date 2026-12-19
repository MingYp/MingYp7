// 职责：独立:maintenance进程承载系统文件维护进度，主业务进程退出后才开始I/O。
// 对外入口：私有BackupMaintenanceActivity；只显示进度和重新打开应用，不承载普通业务界面。
package com.love.mingyp

import android.app.Activity
import android.app.ActivityManager
import android.app.AlertDialog
import android.content.Context
import android.content.Intent
import android.os.Bundle
import android.os.Process
import android.widget.LinearLayout
import android.widget.ProgressBar
import android.widget.TextView
import java.io.File
import org.json.JSONObject

/** 单独进程避免任何Flutter引擎持有待复制SQLite/WAL或附件句柄。 */
class BackupMaintenanceActivity : Activity() {
    private var working = false
    private lateinit var message: TextView

    /** 系统维护窗口仅在已确认的任务或中断回退存在时运行，其他显式启动不触碰数据。 */
    override fun onCreate(state: Bundle?) {
        super.onCreate(state)
        val layout = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL; setPadding(40, 80, 40, 40)
        }
        message = TextView(this).apply { text = "正在结束业务进程并处理本地文件，请勿关闭应用或关机…"; textSize = 18f }
        layout.addView(ProgressBar(this)); layout.addView(message); setContentView(layout)
        // 旋转交给清单配置，任务只由独占文件锁持有者执行一次。
        if (!BackupMaintenance.pending(this)) { showResult("当前没有待执行的文件维护任务", false); return }
        working = true
        Thread({ runMaintenance() }, "MingYpFileMaintenance").start()
    }

    /** 同UID进程核对后结束旧主进程；门已落盘，系统广播也不能重建业务连接。 */
    private fun runMaintenance() {
        val base = BackupMaintenance.root(this)
        val lock = java.io.RandomAccessFile(File(base, "operation.lock"), "rw").channel
        // 独占文件锁覆盖全部冷态操作，重复Activity也不能并行替换数据。
        try {
            lock.use { channel ->
                val ownership = channel.tryLock() ?: error("已有文件维护正在执行")
                ownership.use {
                    val manager = getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager
                    // 只结束本包主进程，不接触维护进程自身或任何其他应用。
                    manager.runningAppProcesses.orEmpty().filter { it.uid == Process.myUid() && it.processName == packageName && it.pid != Process.myPid() }.forEach { Process.killProcess(it.pid) }
                    // 通过/proc确认原业务进程已退出，而不是把kill已派发当作数据库已关闭。
                    val active = File(base, "active.json")
                    val sourcePid = if (active.exists()) JSONObject(active.readText()).optInt("sourcePid", -1) else -1
                    val deadline = android.os.SystemClock.elapsedRealtime() + 10000
                    // 限时等待业务进程真实消失，不能把kill派发当作数据库句柄已关闭。
                    while (sourcePid > 0 && File("/proc/$sourcePid").exists() && android.os.SystemClock.elapsedRealtime() < deadline) Thread.sleep(50)
                    require(sourcePid <= 0 || !File("/proc/$sourcePid").exists()) { "业务进程尚未退出，未复制数据库" }
                    val result = BackupMaintenance.execute(this)
                    runOnUiThread { showResult(result, false) }
                }
            }
        } catch (_: Exception) {
            // 覆盖日志仍存在时维持业务门，只能重试回退，绝不放行混合数据库。
            val needsRecovery = File(base, "journal.json").exists()
            val active = File(base, "active.json")
            val committed = !needsRecovery && active.isFile && runCatching { JSONObject(active.readText()).optBoolean("committed", false) }.getOrDefault(false)
            val failureMessage = if (committed) "整包数据已替换并校验，维护收尾曾中断；恢复前数据仍保留为本地回退副本。请重新打开应用。"
                else "本地文件维护失败，原数据未覆盖或已安全回退。导出位置可能留下不完整文件，请勿作为可用备份。"
            // 提交边界之后的收尾错误不能声称已经回退，结果根据持久化标记给出。
            if (!needsRecovery) {
                // 没有覆盖日志才允许收尾开门；有日志时必须保留独立回退入口。
                try { BackupMaintenance.finish(this, failureMessage) }
                catch (_: Exception) { /* 门未解除则继续显示回退入口，禁止绕过日志。 */ }
            }
            runOnUiThread { showResult(if (needsRecovery) "恢复中断，原包回退尚未完成。请保留存储空间并重试回退；应用会阻止使用混合数据。" else failureMessage, BackupMaintenance.pending(this)) }
        }
    }

    /** 完成后用户主动重开业务进程；失败且有日志时只允许重试回退。 */
    private fun showResult(text: String, recover: Boolean) {
        working = false; message.text = text
        AlertDialog.Builder(this).setTitle(if (recover) "需要完成回退" else "本地文件维护结果").setMessage(text).setCancelable(false)
            .setPositiveButton(if (recover) "重试回退" else "重新打开应用") { _, _ ->
                // 操作日志未清理时不能打开Flutter，只继续独立进程维护。
                if (recover) { working = true; Thread({ runMaintenance() }, "MingYpFileRecovery").start() }
                else {
                    // 用户明确重开后才启动主Activity，旧维护进程结束释放静态偏好缓存。
                    startActivity(Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK))
                    finishAndRemoveTask()
                    Process.killProcess(Process.myPid())
                }
            }.show()
    }

    /** 维护过程中返回键不终止文件写入；系统强杀仍由持久日志在下次接管。 */
    @Deprecated("维护窗口使用传统Activity返回拦截，完成后由明确按钮退出")
    override fun onBackPressed() {
        // 正在处理或尚有日志时保持窗口，避免回到被阻断的业务任务。
        if (working || BackupMaintenance.pending(this)) return
        super.onBackPressed()
    }
}
