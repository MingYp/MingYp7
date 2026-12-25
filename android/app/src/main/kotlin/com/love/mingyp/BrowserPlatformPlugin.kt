/*
 * 职责：浏览器按需使用的 Android 小桥，只接页内查找、下载提示、手动系统浏览器、网页长截图与本地收藏 HTML 加载。
 * 对外入口：主引擎注册本 FlutterPlugin；Dart 经 com.love.mingyp/browser_platform 调用。
 * 取舍：通过 WebView 插件公开 ExternalApi 取得指定实例，不反射、不改依赖源码；
 *       查找词交给原生 WebView 而不是网页 JavaScript，下载只通知、不保存文件。
 *       HTTP(s) 外开只选通用浏览器，不把网页深链交给其它应用，也不清任何存储；
 *       长截图只抓当前窗口里可见的页面区域，采集完恢复原滚动位置，不改网页内容。
 */
package com.love.mingyp

import android.app.Activity
import android.content.ComponentName
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ResolveInfo
import android.net.Uri
import android.os.Build
import android.view.View
import android.view.WindowInsets
import android.view.WindowInsetsController
import android.webkit.WebView
import androidx.webkit.WebViewCompat
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugins.webviewflutter.WebViewFlutterAndroidExternalApi
import java.lang.ref.WeakReference

/**
 * 每个主引擎单独持有通道，实例和会话双重定位防止旧页面误操作新的 WebView。
 * ActivityAware 仅提供当前窗口；计时后台引擎不注册本插件，不共享其状态。
 */
class BrowserPlatformPlugin : FlutterPlugin, ActivityAware, MethodChannel.MethodCallHandler {
    // ---------------- 引擎与窗口生命周期 ----------------

    private var engineBinding: FlutterPlugin.FlutterPluginBinding? = null
    private var channel: MethodChannel? = null
    private var activity: Activity? = null
    private val views = mutableMapOf<Long, Binding>()
    private var fullscreenOwner: Pair<Long, Long>? = null
    // 文档开始注入的脚本句柄；重设时先移除旧句柄，避免叠加多份监听。
    private val documentScripts = mutableMapOf<Long, Pair<Long, Any>>()

    // 弱引用不阻止平台视图释放，会话号让迟到的 detach 无法拆掉新页面的监听。
    private data class Binding(val view: WeakReference<WebView>, val session: Long)

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        engineBinding = binding
        channel = MethodChannel(binding.binaryMessenger, CHANNEL).also {
            it.setMethodCallHandler(this)
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        // 引擎销毁时只撤销自己注册的回调，不能改变数据库、cookie 或计时服务。
        views.values.forEach { removeListeners(it) }
        views.clear()
        documentScripts.clear()
        if (fullscreenOwner != null) showSystemBars()
        fullscreenOwner = null
        channel?.setMethodCallHandler(null)
        channel = null
        engineBinding = null
        activity = null
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activity = binding.activity
    }

    override fun onDetachedFromActivityForConfigChanges() {
        // 配置重建不销毁引擎/平台视图，暂时停止窗口操作即可，不偷清已有回调。
        activity = null
    }

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) {
        activity = binding.activity
        if (fullscreenOwner != null) hideSystemBars()
    }

    override fun onDetachedFromActivity() {
        if (fullscreenOwner != null) showSystemBars()
        fullscreenOwner = null
        activity = null
    }

    // ---------------- 受限的平台命令 ----------------

    /** 所有命令按实例和会话隔离，多标签暂停不能误停其他WebView或后台引擎。 */
    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        // 平台异常统一转为可见错误，不能返回成功后让Dart误认操作已完成。
        try {
            // 每个入口只负责对应能力，未知方法不放宽到任意原生操作。
            when (call.method) {
                // 首次连接为指定视图安装原回调，不覆盖其他标签的绑定。
                "attach" -> {
                    val id = number(call, "id")
                    val session = number(call, "session")
                    attachView(id, session)
                    result.success(null)
                }
                // 离页只拆除当前会话，迟到销毁不能影响替代页面。
                "detach" -> {
                    detachView(number(call, "id"), number(call, "session"))
                    result.success(null)
                }
                // 查找保持原生实现，不把词语注入网页脚本环境。
                "find" -> {
                    val id = number(call, "id")
                    val session = number(call, "session")
                    val binding = requireView(id, session)
                    val requestId = number(call, "requestId")
                    val query = call.argument<String>("query") ?: ""
                    val view = binding.view.get() ?: error("网页视图已经释放。")
                    // WebView 原生计数/定位不会把查找词注入不可信网站的脚本环境。
                    view.setFindListener { active, total, done ->
                        // 只把仍有效会话的计数交回Flutter，旧查找不得污染新标签。
                        if (views[id]?.session == session) {
                            channel?.invokeMethod("findResult", mapOf(
                                "id" to id, "session" to session, "requestId" to requestId,
                                "activeIndex" to active, "total" to total, "done" to done
                            ))
                        }
                    }
                    view.findAllAsync(query)
                    result.success(null)
                }
                // 只推进本标签已建立的查找结果。
                "findNext" -> {
                    requireView(number(call, "id"), number(call, "session"))
                        .view.get()?.findNext(call.argument<Boolean>("forward") ?: true)
                    result.success(null)
                }
                "stopLoading" -> {
                    // Flutter 通用控制器未暴露停止入口，直接停止本会话对应的原生 WebView。
                    requireView(number(call, "id"), number(call, "session")).view.get()?.stopLoading()
                    result.success(null)
                }
                // 本地 HTML 由原标签自己的 WebView 加载，历史地址也使用同一虚拟地址。
                "loadLocalHtml" -> {
                    val view = requireView(number(call, "id"), number(call, "session")).view.get()
                        ?: error("网页视图已经释放。")
                    val baseUrl = call.argument<String>("baseUrl") ?: error("本地 HTML 地址为空")
                    val html = call.argument<String>("html") ?: error("本地 HTML 正文为空")
                    // 只允许本应用生成的地址，原生桥不接受任意网络或真实文件路径。
                    require(baseUrl.startsWith("mingyp-local-html://html/")) { "本地 HTML 地址无效" }
                    // 历史地址也用虚拟地址，前进后退可回到同一份收藏而不是 about:blank。
                    view.loadDataWithBaseURL(baseUrl, html, "text/html", "UTF-8", baseUrl)
                    result.success(null)
                }
                // 标签隐藏时暂停自己的媒体与视图，切回不重新加载或清理网页状态。
                "tabActive" -> {
                    setTabActive(number(call, "id"), number(call, "session"), call.argument<Boolean>("active") == true)
                    result.success(null)
                }
                // 前进后退目标只来自该WebView自己的原生历史栈。
                "historyTarget" -> {
                    // 读取目标 URL 让 Dart 区分同文档锚点，避免后退把锚点误记为新访问。
                    val view = requireView(number(call, "id"), number(call, "session")).view.get()
                    val history = view?.copyBackForwardList()
                    // 前进和后退只移动一个原生栈位置，不能借用其他标签的历史。
                    val index = (history?.currentIndex ?: -1) +
                        if (call.argument<Boolean>("forward") == true) 1 else -1
                    // 目标索引有效才返回网址，栈边界不猜测其他标签页面。
                    val target = if (history != null && index >= 0 && index < history.size) {
                        history.getItemAtIndex(index).url
                    } else null
                    result.success(target)
                }
                // 清除当前实例高亮，保留其他标签各自的查找状态。
                "clearFind" -> {
                    val view = requireView(number(call, "id"), number(call, "session")).view.get()
                    // 先取消监听再清标记，迟到的旧计数不会重填已经关闭的查找条。
                    view?.setFindListener(null)
                    view?.clearMatches()
                    result.success(null)
                }
                // 全屏继续受实例所有权约束，隐藏标签不能接管窗口。
                "systemFullscreen" -> {
                    setFullscreen(number(call, "id"), number(call, "session"),
                        call.argument<Boolean>("enabled") ?: false)
                    result.success(null)
                }
                // 外开只接受用户明确触发的原HTTP浏览器边界。
                "openSystemBrowser" -> {
                    openSystemBrowser(call.argument<String>("url") ?: "")
                    // 仅确认请求已交给系统，不声称用户完成选择或网页成功加载。
                    result.success(true)
                }
                // 把当前页面标题与网址交给系统分享面板，由用户选择目标应用。
                "shareText" -> {
                    val shared = shareText(call.argument<String>("text") ?: "")
                    // 返回是否真的发出分享选择请求，不声称用户已分享成功。
                    result.success(shared)
                }
                // 每标签独立安装原文档开始脚本，不让新标签跳过原安全配置。
                "setDocumentScript" -> {
                    // 文档开始前注入：站点的 closed shadow root 在这之前就会创建，
                    // 事后无法从外部打开，只能抢先改写 attachShadow 让屏蔽脚本能进去。
                    val id = number(call, "id")
                    val session = number(call, "session")
                    val script = call.argument<String>("script") ?: ""
                    val binding = requireView(id, session)
                    val view = binding.view.get() ?: error("网页视图已经释放。")
                    // 已有句柄先移除，避免重复注入叠加监听；ScriptHandler 没有公开
                    // 的「按 id 移除」接口，只能调用句柄自己的 remove()。
                    documentScripts[id]?.second?.let { old ->
                        // 先撤销旧脚本句柄，插件句柄失效时仍继续替换本次配置。
                        try {
                            (old as androidx.webkit.ScriptHandler).remove()
                        } catch (_: Exception) {
                            // 旧句柄已失效时继续清理本地登记，避免妨碍用户替换本次脚本。
                        }
                    }
                    documentScripts.remove(id)
                    // 空脚本表示明确移除，不额外注册一个空监听。
                    if (script.isNotEmpty()) {
                        val handle = WebViewCompat.addDocumentStartJavaScript(
                            view, script, setOf("*")
                        )
                        documentScripts[id] = Pair(session, handle)
                    }
                    result.success(true)
                }
                // 网页长截图：分段滚动抓取并拼成一张长图，失败时给出中文原因。
                "longScreenshot" -> {
                    val id = number(call, "id")
                    val session = number(call, "session")
                    val view = requireView(id, session).view.get()
                        ?: error("网页视图已经释放。")
                    val host = activity ?: error("当前没有可用窗口，无法长截图。")
                    WebLongScreenshot(view, host).capture(
                        { png -> result.success(png) },
                        { reason -> result.error("BROWSER_LONG_SCREENSHOT", reason, null) },
                    )
                }
                // 不认识的协议交还Flutter，不做宽泛的任意命令执行。
                else -> result.notImplemented()
            }
        } catch (error: Exception) {
            // 将当前命令失败回传所属标签，调用方才能保留原状态并提供重试。
            result.error("browser_platform", error.message ?: "浏览器平台操作失败。", null)
        }
    }

    /** 单标签暂停不销毁导航/滚动现场，不使用会暂停所有WebView的全局计时器API。 */
    private fun setTabActive(id: Long, session: Long, active: Boolean) {
        val view = requireView(id, session).view.get() ?: error("网页视图已经释放。")
        // 切回仅恢复该WebView，不自动恢复曾被用户暂停的音视频播放。
        if (active) {
            // 先恢复 Android 视图可见性让 Chromium 收到页面可见通知，再恢复 WebView。
            view.visibility = View.VISIBLE
            view.onResume()
        } else {
            // 隐藏前暂停现有媒体，防止离屏标签继续发声；不改页面表单或历史栈。
            view.evaluateJavascript("document.querySelectorAll('video,audio').forEach(function(media){ media.pause(); });", null)
            // WebView.onPause() 官方不暂停 JS 计时器与 requestAnimationFrame/WebGL 循环；
            // 将视图设为 INVISIBLE 触发 Chromium 页面隐藏态以停止后台帧调度，同时保留原尺寸不触发布局重排。
            view.visibility = View.INVISIBLE
            view.onPause()
        }
    }

    // 参数只来自受控 Dart 桥，仍检查缺失值，避免把空标识误当作另一个实例。
    private fun number(call: MethodCall, name: String): Long =
        call.argument<Number>(name)?.toLong() ?: error("缺少网页平台参数：$name。")

    private fun attachView(id: Long, session: Long) {
        val binding = engineBinding ?: error("浏览器主引擎尚未连接。")
        val view = WebViewFlutterAndroidExternalApi.getWebView(binding, id)
            ?: error("网页视图尚未就绪，请重试。")
        views[id]?.let { removeListeners(it) }
        views[id] = Binding(WeakReference(view), session)
        // 只上报下载请求供 Flutter 提示；没有 DownloadManager、文件写入或自动外开。
        view.setDownloadListener { url, _, _, _, _ ->
            if (views[id]?.session == session) {
                channel?.invokeMethod("downloadRequested", mapOf(
                    "id" to id, "session" to session, "url" to (url ?: "")
                ))
            }
        }
    }

    private fun requireView(id: Long, session: Long): Binding {
        val binding = views[id] ?: error("网页平台连接已断开，请重新打开页面。")
        if (binding.session != session || binding.view.get() == null) {
            error("网页会话已经变化，旧操作已取消。")
        }
        return binding
    }

    private fun detachView(id: Long, session: Long) {
        val binding = views[id]
        if (binding?.session == session) {
            removeListeners(binding)
            views.remove(id)
        }
        if (fullscreenOwner == Pair(id, session)) {
            showSystemBars()
            fullscreenOwner = null
        }
    }

    private fun removeListeners(binding: Binding) {
        binding.view.get()?.let { view ->
            view.setFindListener(null)
            view.clearMatches()
            view.setDownloadListener(null)
        }
    }

    // ---------------- 仅手动打开通用系统浏览器 ----------------

    private fun openSystemBrowser(url: String) {
        val current = activity ?: error("请回到浏览器前台后再打开。")
        if (current.isFinishing || current.isDestroyed || !current.hasWindowFocus()) {
            error("当前窗口不在前台，请返回后重试。")
        }
        val uri = Uri.parse(url)
        if (uri.scheme?.lowercase() !in listOf("http", "https") || uri.host.isNullOrBlank()) {
            error("只能手动把 HTTP 或 HTTPS 网址交给系统浏览器。")
        }
        val browsers = browserActivities(current)
        if (browsers.isEmpty()) error("没有可用的系统浏览器，未跳转到其它应用。")
        // 显式组件只来自通用网页处理器，关联的支付/社交应用不进入候选列表。
        val targets = browsers.map { info ->
            Intent(Intent.ACTION_VIEW, uri).apply {
                addCategory(Intent.CATEGORY_BROWSABLE)
                component = ComponentName(info.activityInfo.packageName, info.activityInfo.name)
            }
        }
        if (targets.size == 1) {
            current.startActivity(targets.first())
        } else {
            val chooser = Intent.createChooser(targets.first(), "选择系统浏览器")
            chooser.putExtra(Intent.EXTRA_INITIAL_INTENTS, targets.drop(1).toTypedArray())
            current.startActivity(chooser)
        }
    }

    /**
     * 用系统分享面板发送纯文本（当前网页标题与网址）；不自动指定分享目标，
     * 不申请额外权限，用户取消选择也不会产生返回错误。
     */
    private fun shareText(text: String): Boolean {
        val current = activity ?: return false
        if (current.isFinishing || current.isDestroyed || text.isBlank()) return false
        val send = Intent(Intent.ACTION_SEND).apply {
            type = "text/plain"
            putExtra(Intent.EXTRA_TEXT, text)
        }
        // 交给系统选择器：不预先绑定其他应用、不读取其数据。
        current.startActivity(Intent.createChooser(send, "分享网页"))
        return true
    }

    @Suppress("DEPRECATION")
    private fun browserActivities(current: Activity): List<ResolveInfo> {
        // 探测仅做本机 Intent 匹配，.invalid 不会被网络访问；不申请查询所有应用权限。
        return listOf("http", "https").flatMap { scheme ->
            val probe = Intent(Intent.ACTION_VIEW, Uri.parse("$scheme://browser-probe.invalid/"))
                .addCategory(Intent.CATEGORY_BROWSABLE)
            current.packageManager.queryIntentActivities(probe,
                PackageManager.MATCH_DEFAULT_ONLY or PackageManager.GET_RESOLVED_FILTER)
        }.filter { info ->
            // 只接无特定域名/路径/协议子段限制的网页过滤器，不依赖 SDK 隐藏的 ResolveInfo 字段。
            // 域名关联的支付/社交深链有 authority/path 限制，不会成为此处候选。
            val filter = info.filter
            info.activityInfo != null && info.activityInfo.exported && info.activityInfo.enabled &&
                filter != null && filter.countDataAuthorities() == 0 &&
                filter.countDataPaths() == 0 && filter.countDataSchemeSpecificParts() == 0
        }.distinctBy { it.activityInfo.packageName }
    }

    // ---------------- 全屏系统栏：补足新 Android 的边缘到边缘限制 ----------------

    private fun setFullscreen(id: Long, session: Long, enabled: Boolean) {
        if (enabled) {
            requireView(id, session)
            fullscreenOwner = Pair(id, session)
            hideSystemBars()
        } else if (fullscreenOwner == Pair(id, session)) {
            showSystemBars()
            fullscreenOwner = null
        }
    }

    @Suppress("DEPRECATION")
    private fun hideSystemBars() {
        val window = activity?.window ?: return
        if (Build.VERSION.SDK_INT >= 30) {
            window.insetsController?.apply {
                systemBarsBehavior = WindowInsetsController.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
                hide(WindowInsets.Type.systemBars())
            }
        } else {
            window.decorView.systemUiVisibility = View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY or
                View.SYSTEM_UI_FLAG_FULLSCREEN or View.SYSTEM_UI_FLAG_HIDE_NAVIGATION or
                View.SYSTEM_UI_FLAG_LAYOUT_STABLE or View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION or
                View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN
        }
    }

    @Suppress("DEPRECATION")
    private fun showSystemBars() {
        val window = activity?.window ?: return
        if (Build.VERSION.SDK_INT >= 30) {
            window.insetsController?.show(WindowInsets.Type.systemBars())
        } else {
            window.decorView.systemUiVisibility = View.SYSTEM_UI_FLAG_LAYOUT_STABLE or
                View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION or View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN
        }
    }

    companion object {
        // 通道仅绑定主引擎，不与计时通道或数据库连接共用。
        const val CHANNEL = "com.love.mingyp/browser_platform"
    }
}
