/*
 * 职责：签到模块专用 Android 适配，仅查询桌面可启动 App 和执行用户主动的启动。
 * 对外入口：主引擎注册 FlutterPlugin，Dart 经 com.love.mingyp/checkin_apps 调用。
 * 取舍：PackageManager 查询运行在平台串行后台队列，列表搜索和展示仍归 Flutter；
 *       启动切回当前 Activity 主线程，不接收深链、不写数据库、不自动签到。
 *       只声明 MAIN/LAUNCHER 可见性，不申请 QUERY_ALL_PACKAGES，不查询后台服务。
 */
package com.love.mingyp

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ResolveInfo
import android.os.Build
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMethodCodec

/** 只由主引擎持有，后台计时引擎不注册；平台异常带中文信息交给签到页提示。 */
class CheckinPlatformPlugin : FlutterPlugin, ActivityAware, MethodChannel.MethodCallHandler {
    // ---------------- 引擎与前台窗口 ----------------

    // 查询在后台队列、窗口绑定在主线程发生，用可见字段避免读取已销毁的 Activity。
    @Volatile private var context: Context? = null
    @Volatile private var activity: Activity? = null
    private var channel: MethodChannel? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        // 大量应用标签查询不阻塞 Flutter 主线程，任务队列随引擎管理，不自行常驻线程。
        channel = MethodChannel(
            binding.binaryMessenger,
            CHANNEL,
            StandardMethodCodec.INSTANCE,
            binding.binaryMessenger.makeBackgroundTaskQueue(),
        ).also { it.setMethodCallHandler(this) }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        // 只拆自己的通道与引用，不撤销任何用户设置或其它模块的服务。
        channel?.setMethodCallHandler(null)
        channel = null
        context = null
        activity = null
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activity = binding.activity
    }

    override fun onDetachedFromActivityForConfigChanges() {
        // 旋转等配置重建期间仍可查询应用，但没有窗口时必须拒绝启动。
        activity = null
    }

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) {
        activity = binding.activity
    }

    override fun onDetachedFromActivity() {
        activity = null
    }

    // ---------------- 仅列表和打开两项平台能力 ----------------

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        try {
            when (call.method) {
                "listApps" -> result.success(listApps())
                "openApp" -> openApp(call.argument<String>("packageName"), result)
                else -> result.notImplemented()
            }
        } catch (error: Exception) {
            // 查询整体失败明确报错，而非伪造“手机没有 App”的空结果。
            result.error("APP_QUERY_FAILED", "获取 App 列表失败，请重试：${error.message}", null)
        }
    }

    /** 按包名去重桌面入口，只列可由其它应用启动的启用组件。 */
    private fun listApps(): List<Map<String, String>> {
        val manager = (context ?: error("打卡平台连接已关闭")).packageManager
        val query = Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER)
        val byPackage = linkedMapOf<String, Map<String, String>>()
        for (resolved in launcherActivities(manager, query)) {
            val info = resolved.activityInfo ?: continue
            if (!info.exported || !info.enabled || !info.applicationInfo.enabled) continue
            val packageName = info.packageName
            if (byPackage.containsKey(packageName)) continue
            // App 在查询后被卸载时只略过这一项，不让一次列表查询整体失败。
            val name = try {
                info.applicationInfo.loadLabel(manager).toString().trim().ifEmpty { packageName }
            } catch (_: PackageManager.NameNotFoundException) {
                continue
            }
            byPackage[packageName] = mapOf("packageName" to packageName, "name" to name)
        }
        return byPackage.values.toList()
    }

    /** Android 13 起使用类型化查询 flags，旧系统保留等价调用而不增加可见权限。 */
    @Suppress("DEPRECATION")
    private fun launcherActivities(manager: PackageManager, query: Intent): List<ResolveInfo> =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            manager.queryIntentActivities(query, PackageManager.ResolveInfoFlags.of(0L))
        } else {
            manager.queryIntentActivities(query, 0)
        }

    /** 只接受包名并从当前前台窗口启动；不可启动时保留配置、提示重新选择。 */
    private fun openApp(packageName: String?, result: MethodChannel.Result) {
        val target = packageName?.trim().orEmpty()
        if (!PACKAGE_PATTERN.matches(target)) {
            result.error("APP_BAD_PACKAGE", "目标 App 无效，请重新选择 App", null)
            return
        }
        val host = activity
        if (host == null || host.isFinishing || host.isDestroyed) {
            result.error("APP_NO_ACTIVITY", "当前页面不可用，请返回打卡页后重试", null)
            return
        }
        host.runOnUiThread {
            // 等待主线程期间窗口可能重建，旧 Activity 不得替新页面执行启动。
            if (activity !== host || host.isFinishing || host.isDestroyed) {
                result.error("APP_NO_ACTIVITY", "当前页面已变化，请返回打卡页后重试", null)
                return@runOnUiThread
            }
            try {
                val intent = host.packageManager.getLaunchIntentForPackage(target)
                if (intent == null) {
                    result.error("APP_NOT_LAUNCHABLE", "目标 App 未安装或不可启动，请重新选择 App", null)
                    return@runOnUiThread
                }
                // 使用系统启动 Intent 打开首页，既不拼 URI，也不猜测 App 的签到页面。
                host.startActivity(intent)
                result.success(null)
            } catch (_: Exception) {
                result.error("APP_OPEN_FAILED", "目标 App 未安装或不可启动，请重新选择 App", null)
            }
        }
    }

    companion object {
        // 与浏览器、计时通道独立，包名格式拒绝将网址或 Scheme 混入此平台能力。
        private const val CHANNEL = "com.love.mingyp/checkin_apps"
        private val PACKAGE_PATTERN = Regex("^[A-Za-z0-9_]+(?:\\.[A-Za-z0-9_]+)*$")
    }
}
