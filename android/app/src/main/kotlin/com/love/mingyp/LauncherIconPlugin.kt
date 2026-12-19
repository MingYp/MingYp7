/*
 * 职责：把 Dart 的「桌面图标与名称」请求转给 LauncherIconHost。
 * 对外入口：主引擎注册的 FlutterPlugin；Dart 经 com.love.mingyp/launcher_icon 调用。
 * 取舍：通道挂在后台队列上，切换别名、查询快捷方式这类跨进程调用不会占住 Flutter 主线程；
 *       每个请求都交给 LauncherIconHost 的同一条工作线程执行并等待结果，连续两次切换不会互相覆盖。
 *       只由主引擎注册——后台引擎没有窗口，发起不了系统确认框。
 *       失败一律带中文说明回传，由界面决定怎么提示。
 */
package com.love.mingyp

import android.content.Context
import android.util.Log
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMethodCodec

class LauncherIconPlugin : FlutterPlugin, MethodChannel.MethodCallHandler {
    // 引擎断开后引用置空，之后到达的调用直接报错而不是访问已失效的上下文。
    @Volatile private var context: Context? = null
    private var channel: MethodChannel? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        channel = MethodChannel(
            binding.binaryMessenger,
            CHANNEL,
            StandardMethodCodec.INSTANCE,
            binding.binaryMessenger.makeBackgroundTaskQueue(),
        ).also { it.setMethodCallHandler(this) }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null)
        channel = null
        context = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val app = context
        if (app == null) {
            result.error("LAUNCHER_DETACHED", "应用连接已断开，请返回后重试", null)
            return
        }
        try {
            when (call.method) {
                "status" -> run(app, result) { LauncherIconHost.status(app) }
                "applyBuiltin" -> run(app, result) {
                    // 选内置图标等于放弃自定义：把这份选择抄给原生层，之后的开机自检才知道该显示哪一套。
                    val icon = text(call, "icon")
                    LauncherIconHost.saveIntent(app, icon, custom = false)
                    LauncherIconHost.showOnlyAlias(app, icon)
                }
                "importImage" -> run(app, result) {
                    LauncherIconHost.importImage(app, text(call, "path"))
                }
                "clearImage" -> run(app, result) { LauncherIconHost.clearImage(app) }
                "imagePreview" -> run(app, result) { LauncherIconHost.previewPng(app) }
                "requestCustom" -> run(app, result) {
                    LauncherIconHost.requestCustom(
                        app,
                        name = call.argument<String>("name") ?: "",
                        fit = call.argument<String>("fit") ?: "cover",
                        background = number(call, "background"),
                        fallbackIcon = text(call, "icon"),
                    )
                }
                // 启动同步：按 Dart 保存的设置抄一份给原生层，再让桌面入口与之重新一致。
                "sync" -> run(app, result) {
                    LauncherIconHost.saveIntent(
                        app,
                        icon = text(call, "icon"),
                        custom = call.argument<Boolean>("custom") == true,
                    )
                    LauncherIconHost.reconcile(app)
                }
                else -> result.notImplemented()
            }
        } catch (error: IllegalArgumentException) {
            // 参数不合法时用原生层给出的中文说明，界面直接展示。
            result.error("LAUNCHER_BAD_ARGUMENT", error.message ?: "桌面图标参数不正确", null)
        } catch (error: Exception) {
            Log.w(TAG, "桌面图标操作失败：${error::class.java.simpleName} ${error.message}")
            result.error("LAUNCHER_FAILED", "更改桌面图标失败，请重试", null)
        }
    }

    /** 在工作线程上执行并回传结果；没有返回值的操作回传 null（通道不认识 Kotlin 的 Unit）。 */
    private fun run(app: Context, result: MethodChannel.Result, block: () -> Any?) {
        val value = LauncherIconHost.serialized { block() }
        result.success(if (value is Unit) null else value)
    }

    /** 必填字符串；缺失时给出明确原因而不是抛类型转换异常。 */
    private fun text(call: MethodCall, key: String): String =
        call.argument<String>(key)?.takeIf { it.isNotBlank() }
            ?: throw IllegalArgumentException("缺少必要参数：$key")

    /** 颜色等整数可能以 32 位或 64 位到达，统一按数字读取再转成 Int。 */
    private fun number(call: MethodCall, key: String): Int = call.argument<Number>(key)?.toInt() ?: 0

    companion object {
        // 与工具箱、计时、闹钟等通道各自独立，改桌面图标不触碰其它模块的平台能力。
        private const val CHANNEL = "com.love.mingyp/launcher_icon"
        private const val TAG = "MingYpLauncher"
    }
}
