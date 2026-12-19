/*
 * 职责：闹钟平台进程内宿主，统一绝对时间调度、主界面订阅、锁屏资格与原始事件转发。
 * 对外入口：AlarmPlatformPlugin、MainActivity、闹钟专属 receiver/service。
 * 取舍：与 TimerHost 完全独立；只镜像 Dart 快照，不读 SQLite，不计算周期或稍后目标。
 */
package com.love.mingyp

import android.Manifest
import android.app.AlarmManager
import android.app.KeyguardManager
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.util.Log
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.MethodChannel
import java.lang.ref.WeakReference

/** 本宿主只存在于进程内，重启依靠镜像和有界 Dart worker 重建未来安排。 */
internal object AlarmHost {
    const val CHANNEL = "com.love.mingyp/alarm_platform"
    const val EXTRA_OPEN_ALARM = "openAlarm"
    const val NOTIFICATION_ID = 41001
    const val NOTIFICATION_CHANNEL = "alarm_ring"
    private const val TAG = "MingYpAlarm"
    private val kinds = listOf("regular", "snooze")
    private var mirror: AlarmStore? = null
    private var ui: UiConnection? = null
    private var activity = WeakReference<MainActivity>(null)
    private var resumed = WeakReference<MainActivity>(null)
    private var pendingOpenAlarm = false
    // 锁屏请求与 Flutter 完整响铃帧分开，不能把“声音正在响”当作整页工具箱可在锁屏下展示的资格。
    private var ringingViewRequested = false
    private var ringingViewReady = false
    private var service: AlarmRingingService? = null

    private class UiConnection(val owner: AlarmPlatformPlugin, val channel: MethodChannel)

    // ---------------- 镜像与系统调度：版本优先于任何系统副作用 ----------------

    fun store(context: Context): AlarmStore {
        return mirror ?: AlarmStore(context.applicationContext).also { mirror = it }
    }

    /** 全量快照只安排未来绝对时刻；相等快照可恢复系统丢失的 PendingIntent 而不复活已消费项。 */
    fun sync(context: Context, arguments: Map<*, *>, fromWorker: Boolean = false): Map<String, Any?> {
        val nextVersion = (arguments["version"] as? Number)?.toLong() ?: error("闹钟 version 缺失")
        require(nextVersion >= 0L) { "闹钟版本不能为负数" }
        val values = arguments["alarms"] as? List<*> ?: error("alarms 必须为完整列表")
        val nextPlans = values.map { AlarmPlan.fromMap(it as? Map<*, *> ?: error("闹钟计划必须是 Map")) }
        require(nextPlans.map { it.id }.toSet().size == nextPlans.size) { "闹钟快照存在重复 id" }
        val state = store(context)
        val previous = state.plans
        if (!state.replace(nextVersion, nextPlans.associateBy { it.id })) {
            if (fromWorker) AlarmWorkerDispatcher.recordSync(false)
            return mapOf("warning" to if (fromWorker) "系统已有更新版本的闹钟快照，请重新读取数据库后同步。" else null)
        }

        // 删除、新代数、时刻变化都取消原有身份；即使撤销系统项失败，镜像也会拒绝旧广播。
        val errors = mutableListOf<String>()
        for (id in previous.keys + state.plans.keys) {
            for (kind in kinds) {
                try {
                    cancel(context, id, kind)
                } catch (error: RuntimeException) {
                    errors.add("撤销闹钟系统安排失败：${error.message}")
                }
            }
        }
        // 单次响过后 nextAt=null 而 generation 不变，不能因此停止正在响的同一次。
        service?.reconcile(state.plans)
        val now = System.currentTimeMillis()
        val rescheduling = fromWorker && AlarmWorkerDispatcher.isRescheduleEvent(state.recoveryToken)
        val blocked = state.recoveryBlocked && !rescheduling
        val notificationsAllowed = canNotify(context)
        val exactAllowed = canExact(context)
        val hasFuture = state.plans.values.any { plan -> kinds.any { kind ->
            val at = plan.expectedAt(kind)
            at != null && at > now && !state.isConsumed(plan.id, plan.generation, kind, at)
        } }
        if (blocked) errors.add("系统时间发生变化，正在等待 Dart 按当地时间重排闹钟。")
        // 与 Dart 保存/启用的基础权限门保持一致；恢复也不能在通知被禁用时宣称未来计划已安排。
        if (hasFuture && !notificationsAllowed) {
            errors.add("通知权限或闹钟通知通道未开启，未来闹钟暂未安排，请开启后重新同步。")
        }
        if (hasFuture && !exactAllowed) {
            errors.add("尚未获得精确闹钟权限，未来闹钟暂未安排，请授权后重新同步。")
        }
        if (!blocked && notificationsAllowed && exactAllowed) {
            val manager = context.getSystemService(Context.ALARM_SERVICE) as AlarmManager
            for (plan in state.plans.values) {
                for (kind in kinds) {
                    val at = plan.expectedAt(kind) ?: continue
                    if (at <= System.currentTimeMillis() || state.isConsumed(plan.id, plan.generation, kind, at)) continue
                    try {
                        // 用户可见闹钟用 AlarmClock 避免 Doze 的 allow-while-idle 频率限制；仅传 Dart 的绝对时刻。
                        val pending = alarmPending(context, plan.id, kind, plan.generation, at)
                        manager.setAlarmClock(AlarmManager.AlarmClockInfo(at, showAlarmsPending(context)), pending)
                    } catch (error: RuntimeException) {
                        errors.add("安排闹钟失败：${error.message}")
                    }
                }
            }
        }
        // 只有恢复事件中的完整 sync 已成功安排才打开恢复门；普通旧快照不能替代当地重排。
        if (state.recoveryBlocked && rescheduling && errors.isEmpty()) state.setRecoveryBlocked(false)
        if (fromWorker) AlarmWorkerDispatcher.recordSync(errors.isEmpty() && !state.recoveryBlocked)
        val schedulingWarning = errors.takeIf { it.isNotEmpty() }?.distinct()?.joinToString("\n")
        warn(context, "schedule", schedulingWarning)
        // worker 可只改下一次时间而名单不变；通知主引擎只读重载数据库，避免列表停在旧时区快照。
        ringingChanged()
        // sync 只汇报本次安排结果；历史音频/worker 警告归 status，不能反过来卡住已成功 fire 的确认。
        return mapOf("warning" to schedulingWarning)
    }

    /** 校时/时区恢复必须先撤销原系统安排，等待 Dart 按当地时间给新快照，禁止 native 猜周期。 */
    fun cancelForReschedule(context: Context) {
        store(context).setRecoveryBlocked(true)
        val errors = mutableListOf<String>()
        for (id in store(context).plans.keys) {
            for (kind in kinds) {
                try {
                    cancel(context, id, kind)
                } catch (error: RuntimeException) {
                    errors.add("恢复前撤销旧闹钟失败：${error.message}")
                }
            }
        }
        if (errors.isNotEmpty()) warn(context, "schedule", errors.distinct().joinToString("\n"))
    }

    /** 身份使用专属显式组件与 kind/id URI，regular 与 snooze 永不互相覆盖或碰其它功能通知。 */
    private fun alarmPending(context: Context, id: Int, kind: String, generation: Int, at: Long): PendingIntent =
        PendingIntent.getBroadcast(
            context, 0,
            alarmIntent(context, id, kind).putExtra("generation", generation).putExtra("expectedAt", at),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

    /** 系统“下次闹钟”仅打开 Flutter 闹钟 hub，不带响铃 extra 或锁屏请求，不触碰旧计时宿主内部逻辑。 */
    private fun showAlarmsPending(context: Context): PendingIntent = PendingIntent.getActivity(
        context, NOTIFICATION_ID,
        Intent(context, MainActivity::class.java)
            .setData(Uri.parse("mingyp-alarm://show-plans"))
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP)
            .putExtra(TimerHost.EXTRA_OPEN_TIMER, true),
        PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
    )

    private fun alarmIntent(context: Context, id: Int, kind: String): Intent =
        Intent(context, AlarmReceiver::class.java).setAction(AlarmReceiver.ACTION_FIRE)
            .setData(Uri.parse("mingyp-alarm://scheduled/$kind/$id"))
            .putExtra("id", id).putExtra("kind", kind)

    private fun cancel(context: Context, id: Int, kind: String) {
        val pending = PendingIntent.getBroadcast(
            context, 0, alarmIntent(context, id, kind),
            PendingIntent.FLAG_NO_CREATE or PendingIntent.FLAG_IMMUTABLE,
        ) ?: return
        (context.getSystemService(Context.ALARM_SERVICE) as AlarmManager).cancel(pending)
        pending.cancel()
    }

    /** 仅独立冷态维护进程使用；恢复前撤销旧包闹钟身份，恢复后由Dart权威快照重新安排。 */
    fun cancelForRestore(context: Context) {
        // 此进程没有业务引擎，镜像只用于查原系统身份，不解释或改写提醒周期。
        for (id in store(context).plans.keys) {
            // 同一闹钟的各调度种类全部撤销，不能只取消主响铃而残留预提醒。
            for (kind in kinds) cancel(context, id, kind)
        }
    }

    /** receiver 必须匹配镜像且尚未消费；到点后新快照使旧 expectedAt 的迟到广播失去资格。 */
    fun eligible(context: Context, id: Int, generation: Int, kind: String, expectedAt: Long): AlarmPlan? {
        if (kind !in kinds || expectedAt > System.currentTimeMillis()) return null
        val state = store(context)
        if (state.recoveryBlocked) return null
        return state.plans[id]?.takeIf {
            it.generation == generation && it.expectedAt(kind) == expectedAt &&
                !state.isConsumed(id, generation, kind, expectedAt)
        }
    }

    /** Service 启动期间仍校验代数与消费凭证，但不以 nextAt=null 误杀已合法消费的单次响铃。 */
    fun consumedPlan(context: Context, id: Int, generation: Int, kind: String, expectedAt: Long): AlarmPlan? {
        val state = store(context)
        if (state.recoveryBlocked) return null
        return state.plans[id]?.takeIf {
            it.generation == generation && state.isConsumed(id, generation, kind, expectedAt)
        }
    }

    // ---------------- 主 Activity 订阅：worker 无窗口，不得接走导航事件 ----------------

    fun attach(owner: AlarmPlatformPlugin, channel: MethodChannel): Map<String, Any?> {
        ui = UiConnection(owner, channel)
        val open = pendingOpenAlarm
        pendingOpenAlarm = false
        return mapOf("openAlarm" to open, "ringing" to rings())
    }

    fun detach(owner: AlarmPlatformPlugin) {
        if (ui?.owner === owner) ui = null
    }

    fun cacheOpenAlarmRequest() {
        pendingOpenAlarm = true
        // 已完整显示的同一响铃页再次点通知不重新黑盖；新请求或配置重建后的页面仍须完整帧确认。
        if (!ringingViewRequested) ringingViewReady = false
        ringingViewRequested = true
        updateLockscreen()
        // 同一 Flutter 路由可能已存在却尚无 native ready，补列表事件让它在新完整帧重握手，避免黑盖卡住。
        if (!ringingViewReady && rings().isNotEmpty()) ringingChanged()
    }

    fun deliverOpenAlarmIfAttached() {
        val connection = ui ?: return
        if (!pendingOpenAlarm) return
        pendingOpenAlarm = false
        try {
            connection.channel.invokeMethod("openAlarm", null)
        } catch (error: RuntimeException) {
            // 主引擎暂时拆除时保留导航缓存，不能让 UI 通道错误影响正在响的原生服务。
            pendingOpenAlarm = true
            if (ui === connection) ui = null
            Log.e(TAG, "向主页面转发闹钟入口失败", error)
        }
    }

    fun setActivity(owner: MainActivity, isResumed: Boolean) {
        // 旧 Activity 迟到的 onPause 不能抢回新窗口引用；新窗口不能沿用旧 Surface 的完整帧资格。
        val changedOwner = activity.get() !== owner && (isResumed || activity.get() == null)
        if (changedOwner) ringingViewReady = false
        if (isResumed || activity.get() == null || activity.get() === owner) activity = WeakReference(owner)
        if (isResumed) resumed = WeakReference(owner)
        else if (resumed.get() === owner) resumed.clear()
        updateLockscreen()
        // 同一 isolate 可随配置保留，重建后补实际列表让 Flutter 在新完整帧/恢复生命周期重报 ready。
        if (changedOwner && ringingViewRequested) ringingChanged()
    }

    /** 配置 detach 保留引擎订阅与展示请求，但失效旧窗口 ready，避免新 Activity 短暂露出敏感旧页。 */
    fun ringingWindowDetached(owner: MainActivity) {
        owner.setAlarmLockscreen(false, false)
        if (activity.get() === owner) {
            ringingViewReady = false
            activity.clear()
        }
        if (resumed.get() === owner) resumed.clear()
    }

    fun removeActivity(owner: MainActivity) {
        ringingWindowDetached(owner)
    }

    fun foregroundActivity(): MainActivity? = resumed.get()?.takeUnless { it.isFinishing || it.isDestroyed }

    fun rings(): List<Map<String, Any?>> = service?.ringMaps() ?: emptyList()

    fun registerService(owner: AlarmRingingService) {
        service = owner
    }

    fun unregisterService(owner: AlarmRingingService) {
        if (service !== owner) return
        service = null
        ringingChanged()
    }

    /** 同步真实 live map；最后一项结束立即撤销资格，普通列表变化绝不主动开放整页工具箱锁屏可见。 */
    fun ringingChanged() {
        if (rings().isEmpty()) {
            ringingViewRequested = false
            ringingViewReady = false
        }
        // 撤销窗口资格先于 Dart 的异步导航/重载，避免空列表返回其他工具时仍带 showWhenLocked。
        updateLockscreen()
        val connection = ui
        try {
            connection?.channel?.invokeMethod("ringingChanged", rings())
        } catch (error: RuntimeException) {
            // 页面销毁只断开订阅；音频与每项单调期限必须继续由 service 独立托管。
            if (ui === connection) ui = null
            Log.e(TAG, "推送当前响铃列表失败", error)
        }
        updateLockscreen()
    }

    private fun updateLockscreen() {
        activity.get()?.takeUnless { it.isDestroyed }?.setAlarmLockscreen(
            ringingViewRequested && rings().isNotEmpty(), ringingViewReady,
        )
    }

    // ---------------- 响铃页窗口握手：只认可主引擎，绝不替用户解锁设备 ----------------

    /** Flutter 确认首个完整响铃帧后才去掉过渡保护；旧插件/无请求的迟到确认不能开放窗口。 */
    fun markRingingViewReady(owner: AlarmPlatformPlugin) {
        if (ui?.owner !== owner || !ringingViewRequested || rings().isEmpty()) return
        ringingViewReady = true
        updateLockscreen()
    }

    /** 真正离页前先撤销资格，再由 Flutter pop；dispose 兜底幂等，不改变闹铃播放与普通业务数据。 */
    fun markRingingViewHidden(owner: AlarmPlatformPlugin) {
        if (ui?.owner !== owner) return
        ringingViewRequested = false
        ringingViewReady = false
        updateLockscreen()
    }

    /** 读取真实 Keyguard 状态而非生命周期猜测；仍锁定且有 live ring 时拒绝返回敏感工具。 */
    fun canLeaveRinging(context: Context): Boolean {
        if (rings().isEmpty()) {
            ringingViewRequested = false
            ringingViewReady = false
            updateLockscreen()
            return true
        }
        return !(context.getSystemService(Context.KEYGUARD_SERVICE) as KeyguardManager).isKeyguardLocked
    }

    /** 操作作用于按下时全部 live rings，先停声音，再把原始 at 与身份交 Dart 事务处理。 */
    fun control(context: Context, action: String, completion: ((String?) -> Unit)? = null) {
        require(action == "stop" || action == "snooze") { "未知响铃控制动作" }
        val at = System.currentTimeMillis()
        val captured = service?.stopAllForControl() ?: emptyList()
        if (captured.isEmpty()) {
            completion?.invoke(null)
            return
        }
        try {
            val queued = store(context).queue(mapOf("action" to action, "alarms" to captured, "at" to at))
            // Future 只等自己的原始控制事件，不能被后续无关事件的成功/失败冒充结果。
            AlarmWorkerDispatcher.retry(context, completion, eventToken = queued.token)
        } catch (error: Exception) {
            warn(context, "worker", "响铃已停止，但操作尚未交给 Dart，请打开闹钟页重试：${error.message}")
            throw error
        }
    }

    // ---------------- 能力查询与持久警告：打开设置不等于授权 ----------------

    fun canExact(context: Context): Boolean = Build.VERSION.SDK_INT < Build.VERSION_CODES.S ||
        (context.getSystemService(Context.ALARM_SERVICE) as AlarmManager).canScheduleExactAlarms()

    fun canFullScreen(context: Context): Boolean = Build.VERSION.SDK_INT < 34 ||
        (context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager).canUseFullScreenIntent()

    /** status 与 sync 共用同一真实通知资格，包含运行时授权、应用总开关与闹钟通道禁用。 */
    private fun canNotify(context: Context): Boolean {
        val permission = Build.VERSION.SDK_INT < 33 || ContextCompat.checkSelfPermission(
            context, Manifest.permission.POST_NOTIFICATIONS,
        ) == PackageManager.PERMISSION_GRANTED
        val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val channelAllowed = Build.VERSION.SDK_INT < 26 ||
            manager.getNotificationChannel(NOTIFICATION_CHANNEL)?.importance != NotificationManager.IMPORTANCE_NONE
        return permission && NotificationManagerCompat.from(context).areNotificationsEnabled() && channelAllowed
    }

    fun status(context: Context): Map<String, Any?> {
        return mapOf(
            "notifications" to canNotify(context),
            "exactAlarms" to canExact(context), "fullScreen" to canFullScreen(context),
            "warning" to store(context).warning(),
        )
    }

    /** 警告落盘失败也写日志，不让 Service 清理或广播 finally 因二次异常中断。 */
    fun warn(context: Context, source: String, message: String?) {
        try {
            store(context).setWarning(source, message)
            // 只记录出现过警告及时间，不把原message或提醒名称写入统一摘要。
            if (message != null) AppDiagnosticLog.record(context, "alarm", "BACKGROUND_WARNING")
        } catch (error: Exception) {
            Log.e(TAG, "保存闹钟警告失败：$message", error)
        }
    }
}
