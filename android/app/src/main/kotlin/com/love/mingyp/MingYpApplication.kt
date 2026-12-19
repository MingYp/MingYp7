// 职责：在任何 Flutter 引擎打开 SQLite 以前，初始化 Android sqflite 的进程级工作池。
// 对外入口：AndroidManifest 的 Application。UI、计时引擎和闹钟恢复 worker 都使用同一份配置。
// 取舍：不改连接、WAL 或业务事务，只避免一个连接等锁时占满整个进程唯一的 SQLite 工作线程。
package com.love.mingyp

import android.app.Application
import android.app.ActivityManager
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.Process
import android.util.Log
import com.tekartik.sqflite.SqflitePlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/** 仅设置固定的插件选项，不启动 Flutter，不打开任何用户数据库。 */
class MingYpApplication : Application() {
    /** SQLite初始化前先检查维护门，任何广播或服务都不能在冷态文件复制期间重新打开库。 */
    override fun onCreate() {
        super.onCreate()
        val processName = if (Build.VERSION.SDK_INT >= 28) getProcessName()
            else (getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager).runningAppProcesses?.firstOrNull { it.pid == Process.myPid() }?.processName
        // 独立维护进程不安装Flutter或sqflite工作池，只执行已确认的文件任务。
        if (processName == "$packageName:maintenance") return
        // 主进程发现维护门时必须退出，连广播唤起也不能抢先建立业务连接。
        if (BackupMaintenance.pending(this)) {
            // 重启或系统广播撞上维护时优先恢复日志；背景启动窗口失败也必须保持禁止写入。
            try { startActivity(Intent(this, BackupMaintenanceActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)) }
            // 后台启动限制只影响窗口显示，不能因此绕过持久化维护门。
            catch (_: Exception) { /* 用户从桌面再次打开仍会进入同一维护门，不能绕过。 */ }
            Process.killProcess(Process.myPid())
            return
        }
        // options 是已锁定版本插件的配置入口；进程尚无 SQLite worker，不会造成运行中换池。
        // 计时库存在独立引擎连接，保留多个 worker，别让等待事务的连接堵住其他工具。
        SqflitePlugin().onMethodCall(
            MethodCall("options", mapOf("androidThreadCount" to 4)),
            object : MethodChannel.Result {
                /** 固定选项成功无需额外动作，避免启动时意外打开业务模块。 */
                override fun success(result: Any?) = Unit

                /** 只记录固定插件配置错误，不读取或输出用户数据库内容。 */
                override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
                    Log.e("MingYpStorage", "设置 SQLite 工作池失败：$errorCode")
                }

                /** 插件接口变更时保留可诊断信息，不擅自重试其他工作池配置。 */
                override fun notImplemented() {
                    Log.e("MingYpStorage", "当前 SQLite 插件不支持已声明的工作池配置")
                }
            },
        )
    }
}
