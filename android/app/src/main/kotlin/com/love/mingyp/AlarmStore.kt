/*
 * 职责：闹钟系统适配的持久镜像、最高快照版本、已消费投递与待转发事件。
 * 对外入口：AlarmHost 同步绝对计划，AlarmReceiver 校验投递，临时 worker 确认事件。
 * 取舍：仅使用私有 SharedPreferences 保存系统镜像，绝不读取 SQLite 或推算周期；
 *       提交先于系统副作用，避免跨引擎旧快照、重复广播和进程死亡复活旧响铃。
 */
package com.love.mingyp

import android.content.Context
import org.json.JSONArray
import org.json.JSONObject
import java.util.UUID

/** 只保存 Dart 已计算的绝对 UTC 时刻；空时刻表示没有该种待调度项，不表示停止当前响铃。 */
internal data class AlarmPlan(
    val id: Int,
    val generation: Int,
    val title: String,
    val vibrate: Boolean,
    val nextAt: Long?,
    val snoozeAt: Long?,
    /** 自定义铃声 URI；空串表示沿用系统默认闹铃。 */
    val ringtoneUri: String = "",
) {
    // ---------------- 无业务含义的序列化 ----------------

    fun expectedAt(kind: String): Long? = when (kind) {
        "regular" -> nextAt
        "snooze" -> snoozeAt
        else -> null
    }

    fun toJson(): JSONObject = JSONObject().apply {
        put("id", id)
        put("generation", generation)
        put("title", title)
        put("vibrate", vibrate)
        put("ringtoneUri", ringtoneUri)
        put("nextAt", nextAt ?: JSONObject.NULL)
        put("snoozeAt", snoozeAt ?: JSONObject.NULL)
    }

    companion object {
        /** 严格校验完整快照，不能把不完整数据误解为用户删除全部计划。 */
        fun fromMap(value: Map<*, *>): AlarmPlan {
            val id = (value["id"] as? Number)?.toInt() ?: error("闹钟 id 缺失")
            val generation = (value["generation"] as? Number)?.toInt() ?: error("闹钟 generation 缺失")
            require(id >= 0 && generation >= 0) { "闹钟标识与配置代数不能为负数" }
            fun time(key: String): Long? {
                val raw = value[key] ?: return null
                return (raw as? Number)?.toLong() ?: error("$key 必须是毫秒绝对时间")
            }
            return AlarmPlan(
                id, generation,
                value["title"] as? String ?: error("闹钟 title 缺失"),
                value["vibrate"] as? Boolean ?: error("闹钟 vibrate 缺失"),
                time("nextAt"), time("snoozeAt"),
                value["ringtoneUri"] as? String ?: "",
            )
        }

        fun fromJson(value: JSONObject): AlarmPlan = AlarmPlan(
            value.getInt("id"), value.getInt("generation"), value.getString("title"),
            value.getBoolean("vibrate"),
            if (value.isNull("nextAt")) null else value.getLong("nextAt"),
            if (value.isNull("snoozeAt")) null else value.getLong("snoozeAt"),
            value.optString("ringtoneUri", ""),
        )
    }
}

/** 待处理事件的内部信封不进入 Dart 协议；重试保留原始事件时间和字段。 */
internal data class AlarmQueuedEvent(val token: String, val event: Map<String, Any?>)

/** 所有入口汇合到 Android 主线程；同步提交同时为广播验证提供进程死亡后的依据。 */
internal class AlarmStore(context: Context) {
    // ---------------- 单份持久镜像 ----------------

    private val preferences = context.applicationContext.getSharedPreferences("alarm_platform_v1", Context.MODE_PRIVATE)
    var version: Long = -1L
        private set
    var plans: Map<Int, AlarmPlan> = emptyMap()
        private set
    private val consumed = linkedSetOf<String>()
    private val pending = mutableListOf<AlarmQueuedEvent>()
    private val warnings = linkedMapOf<String, String>()
    var recoveryBlocked: Boolean = false
        private set
    var recoveryToken: String? = null
        private set

    init {
        try {
            val root = JSONObject(preferences.getString("state", "{}") ?: "{}")
            version = root.optLong("version", -1L)
            recoveryBlocked = root.optBoolean("recoveryBlocked", false)
            recoveryToken = if (root.isNull("recoveryToken")) null else root.optString("recoveryToken").ifEmpty { null }
            val items = root.optJSONArray("plans") ?: JSONArray()
            plans = (0 until items.length()).map { AlarmPlan.fromJson(items.getJSONObject(it)) }.associateBy { it.id }
            val tokens = root.optJSONArray("consumed") ?: JSONArray()
            for (index in 0 until tokens.length()) consumed.add(tokens.getString(index))
            val events = root.optJSONArray("pending") ?: JSONArray()
            for (index in 0 until events.length()) {
                val item = events.getJSONObject(index)
                pending.add(AlarmQueuedEvent(item.getString("token"), jsonMap(item.getJSONObject("event"))))
            }
            val savedWarnings = root.optJSONObject("warnings") ?: JSONObject()
            for (key in savedWarnings.keys()) warnings[key] = savedWarnings.getString(key)
        } catch (error: Exception) {
            // 损坏镜像不能作为响铃授权；保留错误，等待 Dart 完整快照重新建立计划。
            version = -1L
            plans = emptyMap()
            consumed.clear()
            pending.clear()
            // 解析损坏后已无可确认的恢复消息，必须同步清门/token，允许权威 Dart 完整快照重建而非永久锁死。
            recoveryBlocked = false
            recoveryToken = null
            warnings["storage"] = "闹钟系统镜像读取失败，请打开闹钟页重新同步：${error.message}"
        }
    }

    /** 只接受单调版本；相等必须是同一份完整内容，不能允许旧引擎以同版本偷换配置。 */
    fun replace(nextVersion: Long, nextPlans: Map<Int, AlarmPlan>): Boolean {
        if (nextVersion < version) return false
        if (nextVersion == version) {
            require(nextPlans == plans) { "相同闹钟版本包含不同快照，请重新读取数据库" }
            return true
        }
        val oldVersion = version
        val oldPlans = plans
        version = nextVersion
        plans = nextPlans
        try {
            persist()
        } catch (error: Exception) {
            version = oldVersion
            plans = oldPlans
            throw error
        }
        return true
    }

    /** 消费身份包含种类、配置代数和预期时刻，避免单次已触发后被相等版本重新安排。 */
    fun isConsumed(id: Int, generation: Int, kind: String, expectedAt: Long): Boolean =
        consumed.contains(fireToken(id, generation, kind, expectedAt))

    /** 消费标记与 fire 事件一次提交；只有提交成功后 receiver 才有资格启动响铃服务。 */
    fun consumeAndQueue(plan: AlarmPlan, kind: String, expectedAt: Long, at: Long): AlarmQueuedEvent {
        val token = fireToken(plan.id, plan.generation, kind, expectedAt)
        require(!consumed.contains(token)) { "闹钟投递已经消费" }
        consumed.add(token)
        val queued = newEvent(mapOf(
            "action" to "fire", "id" to plan.id, "generation" to plan.generation,
            "kind" to kind, "expectedAt" to expectedAt, "at" to at,
        ))
        pending.add(queued)
        try {
            persist()
        } catch (error: Exception) {
            consumed.remove(token)
            pending.remove(queued)
            throw error
        }
        return queued
    }

    /** 控制和恢复只保存原始消息，不在此处修改启用状态或计算稍后时间。 */
    fun queue(event: Map<String, Any?>): AlarmQueuedEvent {
        val queued = newEvent(event)
        val oldRecoveryToken = recoveryToken
        pending.add(queued)
        if (event["action"] == "reschedule") recoveryToken = queued.token
        try {
            persist()
        } catch (error: Exception) {
            pending.remove(queued)
            recoveryToken = oldRecoveryToken
            throw error
        }
        return queued
    }

    /** 恢复门内先处理最新恢复消息，避免旧 fire/control 等不到恢复 sync 而把队列永久卡住。 */
    fun firstPending(): AlarmQueuedEvent? = if (recoveryBlocked) {
        pending.firstOrNull { it.token == recoveryToken } ?: pending.firstOrNull { it.event["action"] == "reschedule" }
            ?: pending.firstOrNull()
    } else pending.firstOrNull()

    /** 只有 Dart runEvent 成功应答才删消息；迟到/失败回复不允许静默丢失用户稍后请求。 */
    fun acknowledge(token: String) {
        val index = pending.indexOfFirst { it.token == token }
        if (index < 0) return
        val previous = pending.toList()
        if (token == recoveryToken && pending[index].event["action"] == "reschedule") {
            // 最新当地重排已经成功，早先的恢复消息被覆盖；不能再用旧恢复事件回滚绝对安排。
            pending.removeAll { it.event["action"] == "reschedule" }
        } else {
            pending.removeAt(index)
        }
        try {
            persist()
        } catch (error: Exception) {
            pending.clear()
            pending.addAll(previous)
            throw error
        }
    }

    fun warning(): String? = warnings.values.takeIf { it.isNotEmpty() }?.joinToString("\n")

    /** 分类保存警告，恢复 worker 成功不能抹掉仍存在的音频或系统调度错误。 */
    fun setWarning(source: String, message: String?) {
        if (message == null) warnings.remove(source) else warnings[source] = message
        persist()
    }

    /** 恢复门持久化在撤销之前，防止校时后到达的旧绝对 Intent 先于 Dart 重排响铃。 */
    fun setRecoveryBlocked(blocked: Boolean) {
        val old = recoveryBlocked
        recoveryBlocked = blocked
        try {
            persist()
        } catch (error: Exception) {
            // 打开门失败必须维持阻断，不能让落盘失败变成旧计划重新生效。
            recoveryBlocked = if (blocked) true else old
            throw error
        }
    }

    // ---------------- 序列化工具：无数据库、周期或日期解释 ----------------

    private fun newEvent(event: Map<String, Any?>) = AlarmQueuedEvent(UUID.randomUUID().toString(), event)
    private fun fireToken(id: Int, generation: Int, kind: String, at: Long) = "$kind:$id:$generation:$at"

    private fun persist() {
        val root = JSONObject().apply {
            put("version", version)
            put("recoveryBlocked", recoveryBlocked)
            put("recoveryToken", recoveryToken ?: JSONObject.NULL)
            put("plans", JSONArray(plans.values.map { it.toJson() }))
            put("consumed", JSONArray(consumed.toList()))
            put("pending", JSONArray(pending.map { item ->
                JSONObject().put("token", item.token).put("event", JSONObject(item.event))
            }))
            put("warnings", JSONObject(warnings as Map<*, *>))
        }
        check(preferences.edit().putString("state", root.toString()).commit()) { "保存闹钟系统镜像失败" }
    }

    private fun jsonMap(value: JSONObject): Map<String, Any?> = value.keys().asSequence().associateWith { key ->
        jsonValue(value.get(key))
    }

    private fun jsonValue(value: Any?): Any? = when (value) {
        null, JSONObject.NULL -> null
        is JSONObject -> jsonMap(value)
        is JSONArray -> (0 until value.length()).map { jsonValue(value.get(it)) }
        else -> value
    }
}
