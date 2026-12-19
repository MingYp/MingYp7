/*
 * 职责：闹钟专属显式广播入口：精确唤醒、系统恢复、通知停止/稍后。
 * 对外入口：Manifest 中三个 non-exported receiver；广播只转发已验证的系统事件。
 * 取舍：只有合法 exact alarm 投递可新启 mediaPlayback FGS；BOOT/校时等只启动
 *       goAsync + 20 秒有界临时 worker，不补响镜像里的过去计划、不解释周期。
 */
package com.love.mingyp

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.SystemClock

/** 校验持久镜像后消费投递，先启动原生响铃，再异步交 Dart 更新数据库与下一次计划。 */
class AlarmReceiver : BroadcastReceiver() {
    companion object {
        const val ACTION_FIRE = "com.love.mingyp.alarm.FIRE"
    }

    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != ACTION_FIRE) return
        val id = intent.getIntExtra("id", -1)
        val generation = intent.getIntExtra("generation", -1)
        val kind = intent.getStringExtra("kind") ?: return
        val expectedAt = intent.getLongExtra("expectedAt", -1L)
        val plan = AlarmHost.eligible(context, id, generation, kind, expectedAt) ?: return
        val pending = goAsync()
        var transferred = false
        try {
            val at = System.currentTimeMillis()
            val elapsedAt = SystemClock.elapsedRealtime()
            // 消费与事件落盘必须先于 FGS，重投或进程重启不会因重试 fire 再次播放声音。
            AlarmHost.store(context).consumeAndQueue(plan, kind, expectedAt, at)
            try {
                val service = Intent(context, AlarmRingingService::class.java)
                    .setAction(AlarmRingingService.ACTION_RING)
                    .putExtra("id", id).putExtra("generation", generation)
                    .putExtra("kind", kind).putExtra("expectedAt", expectedAt)
                    .putExtra("at", at).putExtra("elapsedAt", elapsedAt)
                // 此调用只能留在精确投递分支；不可从恢复 receiver、worker 或普通 sync 绕过启动限制。
                if (Build.VERSION.SDK_INT >= 26) context.startForegroundService(service)
                else context.startService(service)
            } catch (error: RuntimeException) {
                AlarmHost.warn(context, "ringing", "系统拒绝启动闹钟响铃，数据库事件仍将处理：${error.message}")
            }
            AlarmWorkerDispatcher.retry(context, completion = { pending.finish() })
            transferred = true
        } catch (error: Exception) {
            AlarmHost.warn(context, "receiver", "闹钟投递处理失败，请打开闹钟页恢复：${error.message}")
        } finally {
            if (!transferred) pending.finish()
        }
    }
}

/** 系统恢复只置门、撤销旧计划并排队 Dart 重排；禁止 BOOT 直接或间接启动媒体服务。 */
class AlarmRecoveryReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val reason = when (intent.action) {
            Intent.ACTION_BOOT_COMPLETED -> "boot"
            Intent.ACTION_TIME_CHANGED -> "timeChanged"
            Intent.ACTION_TIMEZONE_CHANGED -> "timezoneChanged"
            Intent.ACTION_MY_PACKAGE_REPLACED -> "packageReplaced"
            else -> return
        }
        val pending = goAsync()
        var transferred = false
        try {
            // 先持久阻断，防止用户校时后的旧绝对 PI 与异步 Dart 重排竞争；不停止已响的 live ring。
            AlarmHost.cancelForReschedule(context)
            AlarmHost.store(context).queue(mapOf("action" to "reschedule", "reason" to reason, "at" to System.currentTimeMillis()))
            AlarmWorkerDispatcher.retry(context, completion = { pending.finish() })
            transferred = true
        } catch (error: Exception) {
            AlarmHost.warn(context, "recovery", "闹钟恢复尚未完成，旧计划保持暂停：${error.message}")
        } finally {
            if (!transferred) pending.finish()
        }
    }
}

/** 通知 action 使用显式 non-exported 组件和不可变 PendingIntent，外部应用不能伪造停止/稍后。 */
class AlarmControlReceiver : BroadcastReceiver() {
    companion object {
        const val ACTION_STOP = "com.love.mingyp.alarm.STOP"
        const val ACTION_SNOOZE = "com.love.mingyp.alarm.SNOOZE"
    }

    override fun onReceive(context: Context, intent: Intent) {
        val action = when (intent.action) {
            ACTION_STOP -> "stop"
            ACTION_SNOOZE -> "snooze"
            else -> return
        }
        val pending = goAsync()
        var transferred = false
        try {
            AlarmHost.control(context, action) { pending.finish() }
            transferred = true
        } catch (error: Exception) {
            AlarmHost.warn(context, "control", "闹钟已停止，但控制操作未确认，请打开闹钟页查看警告：${error.message}")
        } finally {
            // 排队失败时没有交给 dispatcher，必须由 receiver 自己结束 goAsync，不能泄漏广播寿命。
            if (!transferred) pending.finish()
        }
    }
}
