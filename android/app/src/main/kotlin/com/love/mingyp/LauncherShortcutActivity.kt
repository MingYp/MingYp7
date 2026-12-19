/*
 * 职责：自定义桌面快捷方式的跳转页。把启动请求转交给主页面，然后立即结束自己，不显示任何内容。
 * 对外入口：AndroidManifest 中声明的 LauncherShortcutActivity；只由本应用的快捷方式启动，不导出。
 * 取舍：系统启动快捷方式时会附带清空目标任务，直接指向主页面会把用户正在看的页面关掉。
 *       这个页面用自己的临时任务接住「清空」，再按与点应用图标相同的方式把主页面的原任务带回前台。
 *       窗口全透明、无进出动画，不会闪一下白屏。
 */
package com.love.mingyp

import android.app.Activity
import android.content.Intent
import android.os.Bundle
import android.util.Log

class LauncherShortcutActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val open = Intent(this, MainActivity::class.java)
            .setAction(Intent.ACTION_MAIN)
            // 与朗读通知点开主页面用的是同一组标志：回到已有的主页面任务，而不是新开一个。
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP)
        try {
            startActivity(open)
        } catch (error: RuntimeException) {
            // 极少数情况下主页面无法启动；这里不留一个空白窗口，记日志后直接回到桌面。
            Log.w(TAG, "从桌面快捷方式打开主页面失败：${error.message}")
        }
        finish()
    }

    companion object {
        private const val TAG = "MingYpLauncher"
    }
}
