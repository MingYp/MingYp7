/*
 * 职责：专属不可变通知 PendingIntent 的 pause/resume/stop 入口，只转发原始命令。
 * 对外入口：EbookSpeechService 控制按钮；Manifest exported=false，不接受外部隐式广播。
 * 取舍：只控制已有前台服务，进程死亡后的残留按钮不能任意后台启动或恢复旧书。
 *       不算章节/位置、不写 SQLite，不借闹钟或计时器的 receiver/通知身份。
 */
package com.love.mingyp

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/** onReceive 不等待引擎/数据库；已有可见 FGS 保持宿主，结果由 Host 有界中继。 */
class EbookSpeechControlReceiver : BroadcastReceiver() {
    companion object {
        const val ACTION_CONTROL = "com.love.mingyp.ebookSpeech.CONTROL"
        const val EXTRA_OPERATION = "ebookSpeechOperation"
    }

    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != ACTION_CONTROL) return
        val operation = intent.getStringExtra(EXTRA_OPERATION) ?: return
        if (operation !in setOf("pause", "resume", "stop")) return
        EbookSpeechHost.controlFromNotification(context.applicationContext, operation)
    }
}
