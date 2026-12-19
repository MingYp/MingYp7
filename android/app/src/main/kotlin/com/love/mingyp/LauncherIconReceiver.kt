/*
 * 职责：接收三类系统事件——自定义快捷方式被固定到桌面、开机完成、应用被覆盖安装——并让桌面入口与设置一致。
 * 对外入口：AndroidManifest 中声明的 LauncherIconReceiver；不导出，只接受本应用的回调与系统广播。
 * 取舍：广播里没有 Dart 引擎，所以只依据原生保存的那份选择做事；工作放后台线程并用 goAsync 等它做完，
 *       不占用主线程，也不因为接收器过早结束而丢失这次自检。
 *       这个接收器是「删掉快捷方式后图标还能回来」的保障：应用此时可能没有任何桌面入口，只能靠系统事件唤醒。
 */
package com.love.mingyp

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.util.Log

class LauncherIconReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val action = intent.action ?: return
        if (action != ACTION_PINNED && action != Intent.ACTION_BOOT_COMPLETED && action != Intent.ACTION_MY_PACKAGE_REPLACED) return
        // 用 goAsync 延长接收器的存活，并等后台线程把自检做完才结束这次广播；
        // 否则进程可能在自检完成前就被回收，内置图标就回不来了。
        val app = context.applicationContext
        val pending = goAsync()
        Thread({
            try {
                // 排到桌面入口的专用线程上，与用户正在做的切换按先后顺序执行，不会互相覆盖。
                LauncherIconHost.serialized { LauncherIconHost.reconcile(app) }
            } catch (error: Exception) {
                Log.w(TAG, "核对桌面入口失败：${error.message}")
            } finally {
                pending.finish()
            }
        }, "MingYpLauncherReconcile").start()
    }

    companion object {
        private const val TAG = "MingYpLauncher"

        /** 用户在确认框点了「添加」后系统回发的广播动作。 */
        const val ACTION_PINNED = "com.love.mingyp.launcher.PINNED"
    }
}
