/*
 * 职责：快捷设置磁贴：下拉系统快捷设置时出现「MingYp」磁贴，点击直接打开应用。
 * 对外入口：android.service.quicksettings.action.QS_TILE（系统绑定，见 AndroidManifest）。
 * 取舍：磁贴只负责把用户带到应用本体，不在磁贴里执行任何业务动作或后台计算；
 *       打开方式按系统版本区分——API 31 起系统只接受 PendingIntent 版本的
 *       startActivityAndCollapse，旧系统继续用 Intent 重载，两个分支都不申请新权限。
 */
package com.love.mingyp

import android.app.PendingIntent
import android.content.Intent
import android.os.Build
import android.service.quicksettings.TileService

/** 快捷设置磁贴服务：点击后打开应用主页，不承载其它业务。 */
class QuickTileService : TileService() {
    /**
     * 用户点击磁贴：构造回到主窗口的待发意图并展开应用。
     *
     * 磁贴回调运行在系统绑定的服务进程里；应用以 NEW_TASK 方式启动，
     * 不依赖磁贴自身存在任务栈。启动失败（如系统限制）静默放弃，不抛异常。
     */
    override fun onClick() {
        super.onClick()
        // 点击意图始终指向主窗口；singleTop 让重复点击不会压出多个主页。
        val intent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP
        }
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                // Android 12 起的签名只接受 PendingIntent；立即失效时间设为 0，仅本次点击有效。
                val pending = PendingIntent.getActivity(
                    this,
                    0,
                    intent,
                    PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
                )
                startActivityAndCollapse(pending)
            } else {
                @Suppress("DEPRECATION")
                startActivityAndCollapse(intent)
            }
        } catch (_: Exception) {
            // 系统在少数状态下会拒绝从磁贴启动 Activity；放弃本次点击，不影响磁贴本身。
        }
    }
}
