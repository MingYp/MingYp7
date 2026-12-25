// ─────────────────────────────────────────────────────────────
// 职责：音乐桌面悬浮窗的原生容器与前台通知：把独立 Flutter 引擎挂到系统悬浮层，
//       管理各悬浮样式的窗口尺寸、接收 Dart 拖动位移移动窗口、权限撤回与关闭清理。
// 入口：MusicHost 的显示/隐藏请求、系统 Service 生命周期、通知栏关闭按钮。
// 取舍：悬浮窗是独立 Flutter 引擎，不依赖主界面存活；关闭悬浮窗只销毁这个引擎与前台服务，
//       MusicPlaybackService 继续在后台播放。拖动由自定义 OverlayDragContainer 拦截触摸完成：
//       不在 FlutterView 上盖任何遮挡 View；未超过滑动阈值时触摸全给 Flutter 按钮，超过阈值后
//       原生按屏幕绝对坐标 rawX/rawY 相对按下点移动窗口，不依赖逐帧增量累加，跟手且不抖。
// ─────────────────────────────────────────────────────────────
package com.love.mingyp

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.content.res.Configuration
import android.graphics.PixelFormat
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.util.Log
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.ViewConfiguration
import android.view.WindowInsets
import android.view.WindowManager
import android.widget.FrameLayout
import io.flutter.FlutterInjector
import io.flutter.embedding.android.FlutterTextureView
import io.flutter.embedding.android.FlutterView
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel
import kotlin.math.roundToInt

/** 音乐悬浮窗前台服务：原生只做窗口与引擎托管，界面和播放状态由 Dart/播放服务提供。 */
class MusicOverlayService : Service() {
    companion object {
        const val ACTION_SHOW = "com.love.mingyp.music.overlay.SHOW"
        const val ACTION_HIDE = "com.love.mingyp.music.overlay.HIDE"
        const val EXTRA_STYLE = "style"
        private const val NOTIFICATION_ID = 920020
        private const val CHANNEL_ID = "music_overlay_service"
        private const val TAG = "MingYpMusicOverlay"
        // 与 Dart 悬浮入口 _resizeForStyle 请求的逻辑像素尺寸保持一致：样式决定窗口逻辑像素大小。
        private const val MINI_WIDTH_DP = 280
        private const val MINI_HEIGHT_DP = 172
        private const val LYRICS_WIDTH_DP = 330
        private const val LYRICS_HEIGHT_DP = 216
        private const val LYRICS_HEIGHT_ONE_LINE_DP = 196
        private const val STATUS_BAR_WIDTH_DP = 240
        private const val STATUS_BAR_HEIGHT_DP = 32
        private const val PILL_WIDTH_DP = 340
        private const val PILL_HEIGHT_DP = 72
        private const val GLASS_WIDTH_DP = 340
        private const val GLASS_HEIGHT_DP = 194
        private const val GLASS_HEIGHT_ONE_LINE_DP = 176
        private const val MINIMAL_WIDTH_DP = 340
        private const val MINIMAL_HEIGHT_DP = 130
        private const val MINIMAL_HEIGHT_ONE_LINE_DP = 96
        private const val VINYL_WIDTH_DP = 336
        private const val VINYL_HEIGHT_DP = 176

        // 原生认可的全部七种样式标识；集中维护供切换与挂载共用。
        private val KNOWN_STYLES = setOf(
            "mini", "lyrics", "statusBar", "pill", "glass", "minimal", "vinyl",
        )
    }

    // 所有 WindowManager 与通道操作都在主线程执行，关闭流程只允许完成一次。
    var isStopping = false
        private set
    private var destroyed = false
    private var window: FrameLayout? = null
    private var flutterView: FlutterView? = null
    private var engine: FlutterEngine? = null
    private var channel: MethodChannel? = null
    private lateinit var manager: WindowManager
    private var parameters: WindowManager.LayoutParams? = null
    // 当前悬浮样式决定窗口宽高；主界面切换样式时同步到这里。
    private var currentStyle = "mini"
    // 当前歌词显示行数（1 或 2）；桌面歌词与透明歌词按它计算窗口高度。
    private var currentLines = 2
    // 最后一次失败原因；只用于避免重复上报同一个错误。
    private var failureMessage: String? = null
    private val handler = Handler(Looper.getMainLooper())

    // 每秒核对一次悬浮权限；用户从系统设置撤回后移除小窗，不偷偷重新申请或重启。
    private val permissionCheck = object : Runnable {
        /** 每秒复查悬浮权限；撤回后关闭小窗，不偷偷重新申请或重启。 */
        override fun run() {
            // 小窗已经关闭或服务正在收尾时不再检查权限。
            if (isStopping || window == null) return
            // 仍有权继续下一轮检查；失去权限则报错并收尾。
            if (!MusicHost.canOverlay(this@MusicOverlayService)) {
                fail("系统悬浮权限已撤回，音乐悬浮窗已关闭。")
            } else {
                // 仍有权限时每秒继续复查，方便及时发现用户从设置里撤回授权。
                handler.postDelayed(this, 1000L)
            }
        }
    }

    /** 服务创建：登记宿主并立即进入前台，满足 startForegroundService 的 5 秒要求。 */
    override fun onCreate() {
        super.onCreate()
        manager = getSystemService(WINDOW_SERVICE) as WindowManager
        currentStyle = MusicHost.overlayStyleNow()
        currentLines = MusicHost.overlayLinesNow()
        MusicHost.onOverlayServiceCreated(this)
        // 创建服务后立刻进入前台，失败时由 catch 通知宿主并结束空服务。
        try {
            // 先进入前台再创建 Flutter 引擎，避免引擎启动慢触发系统 ANR 或 FGS 异常。
            val notification = createNotification()
            // Android 14 起显式声明 specialUse 类型，旧系统沿用默认类型。
            if (Build.VERSION.SDK_INT >= 34) {
                startForeground(
                    NOTIFICATION_ID,
                    notification,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE,
                )
            } else {
                // 旧系统没有 specialUse 类型常量，使用两参数重载进入前台。
                startForeground(NOTIFICATION_ID, notification)
            }
        } catch (error: RuntimeException) {
            // 前台启动失败时立即上报并关闭，避免留下一个不可见的空悬浮服务。
            fail("音乐悬浮窗前台服务启动失败：${error.message}")
        }
    }

    /** 处理显示/隐藏动作；未知动作直接关闭，不留下空前置服务。 */
    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        // 已进入关闭流程时忽略迟到的动作，避免正在销毁的服务重新挂窗。
        if (!isStopping) {
            when (intent?.action) {
                ACTION_SHOW -> {
                    // 宿主记录的最新样式优先；启动排队期间再次切样式也能用上最终值。
                    currentStyle = MusicHost.overlayStyleNow()
                    // 行数同样取宿主最新值，避免连续切换样式和行数时窗口高度用旧数据。
                    currentLines = MusicHost.overlayLinesNow()
                    showWindow()
                }
                // 关闭小窗只卸载悬浮窗与服务，音乐播放服务不受影响。
                ACTION_HIDE -> hideWindowAndStop()
                // 未知或空动作同样按关闭处理，防止留下不可见的常驻悬浮服务。
                else -> hideWindowAndStop()
            }
        }
        // 关闭后不自动恢复悬浮窗；播放仍在 MusicPlaybackService 中继续。
        return START_NOT_STICKY
    }

    /** 挂载窗口与独立 Flutter 引擎；已有窗口时只刷新样式与位置。 */
    private fun showWindow() {
        // 服务已经进入关闭流程时拒绝重新显示。
        if (isStopping) return
        // 没有系统悬浮权限时直接报错关闭，不偷偷弹出设置页。
        if (!MusicHost.canOverlay(this)) {
            fail("请先允许「显示在其他应用上层」再打开音乐悬浮窗。")
            return
        }
        // 窗口已挂载时只刷新样式尺寸并重复确认可见，避免重建引擎。
        if (window?.isAttachedToWindow == true) {
            applyStyleSize()
            MusicHost.onOverlayWindowShown(this)
            return
        }
        // 初始化独立引擎并挂载窗口；中途任一步失败都由 catch 统一清理。
        try {
            // 先确保 Flutter 初始化完成，再创建只跑悬浮入口的独立引擎。
            val loader = FlutterInjector.instance().flutterLoader()
            loader.startInitialization(applicationContext)
            loader.ensureInitializationComplete(applicationContext, null)
            val overlayEngine = FlutterEngine(applicationContext)
            engine = overlayEngine
            val overlayChannel = MethodChannel(
                overlayEngine.dartExecutor.binaryMessenger,
                MusicHost.OVERLAY_CHANNEL,
            )
            channel = overlayChannel
            // 必须在执行 Dart 入口前安装唯一 handler，ready 与后续状态推送都走这里。
            MusicHost.registerOverlay(this, overlayChannel)
            overlayEngine.dartExecutor.executeDartEntrypoint(
                DartExecutor.DartEntrypoint(loader.findAppBundlePath(), "musicOverlayMain"),
            )

            val texture = FlutterTextureView(this).apply { isOpaque = false }
            val flutter = FlutterView(this, texture)
            // 容器本身负责识别拖动：不加任何覆盖子 View，不挡按钮点击也不干扰触摸分发。
            val container = OverlayDragContainer(this)
            flutterView = flutter
            window = container
            container.addView(
                flutter,
                FrameLayout.LayoutParams(
                    FrameLayout.LayoutParams.MATCH_PARENT,
                    FrameLayout.LayoutParams.MATCH_PARENT,
                ),
            )
            // 不再在 FlutterView 上方覆盖原生拖动 View，所有触摸直接交给对应区域的 Flutter 组件。

            // Android 8 起使用应用悬浮窗类型，旧系统退回电话悬浮层类型。
            val layout = WindowManager.LayoutParams(
                dp(styleWidthDp()),
                dp(styleHeightDp()),
                if (Build.VERSION.SDK_INT >= 26) WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY
                else @Suppress("DEPRECATION") WindowManager.LayoutParams.TYPE_PHONE,
                WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                    WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL or
                    WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN or
                    // 关键：不加 NO_LIMITS 时系统会把 TYPE_APPLICATION_OVERLAY 夹进状态栏/导航栏内框，
                    // 导致 y=0 被二次偏移到状态栏下沿、上下左右永远差一截。加上后由本服务 clampToScreen 自行控制边界。
                    WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS,
                PixelFormat.TRANSLUCENT,
            ).apply {
                // API 30+ 不再为系统栏 inset 适配窗口位置，保证 layout.x/y 与全屏物理像素 1:1 对应。
                if (Build.VERSION.SDK_INT >= 30) {
                    fitInsetsTypes = 0
                }
                gravity = Gravity.TOP or Gravity.LEFT
                applyInitialPosition(this, currentStyle)
            }
            parameters = layout
            clampToScreen(layout)
            // 独立纹理视图支持半透明圆角，并且不占用主页面引擎。
            flutter.attachToFlutterEngine(overlayEngine)
            // 没有 Activity 替独立引擎发送生命周期，挂载时显式开启绘帧。
            overlayEngine.lifecycleChannel.appIsResumed()
            manager.addView(container, layout)
            container.addOnAttachStateChangeListener(object : View.OnAttachStateChangeListener {
                /** 挂载成功无需额外动作，显示确认由下面的 post 统一完成。 */
                override fun onViewAttachedToWindow(view: View) = Unit

                /** 系统或用户移除窗口时主动失败收尾，避免服务挂着一个不存在的窗口。 */
                override fun onViewDetachedFromWindow(view: View) {
                    // 只处理当前窗口且未在主动关闭时的分离，主动关闭不重复上报错误。
                    if (!isStopping && window === view) {
                        fail("系统已移除音乐悬浮窗。")
                    }
                }
            })
            // 等主线程完成一次布局后确认窗口真正附加，避免把加入失败当成显示成功。
            container.post {
                // 这期间服务已被关闭时不再确认显示或安排权限巡检。
                if (isStopping) return@post
                // 已附加才通知宿主可见并开始权限巡检；否则按挂载失败收尾。
                if (container.isAttachedToWindow) {
                    MusicHost.onOverlayWindowShown(this)
                    handler.removeCallbacks(permissionCheck)
                    handler.postDelayed(permissionCheck, 1000L)
                } else {
                    // 系统没有真正附加窗口时按挂载失败收尾，避免留下不可见服务。
                    fail("系统未能挂载音乐悬浮窗。")
                }
            }
        } catch (error: Throwable) {
            // 引擎或窗口初始化中途失败时统一清理，避免遗留半透明空窗或前台服务。
            Log.e(TAG, "音乐悬浮窗挂载失败", error)
            fail("音乐悬浮窗挂载失败：${error.message}")
        }
    }

    /** 主界面在悬浮窗已显示时切换样式与歌词行数：更新窗口大小，并通知 Dart 重排界面。 */
    fun setStyle(style: String, lines: Int) {
        // 服务已销毁时迟到的样式更新不处理。
        if (destroyed) return
        val previousStyle = currentStyle
        // 只接受七种已知样式值，其它值回落迷你播放器，避免窗口按异常布局渲染。
        currentStyle = if (style in KNOWN_STYLES) style else "mini"
        // 行数只接受 1 或 2；其它输入统一按双行处理。
        currentLines = if (lines == 1) 1 else 2
        // 仅在真正从别的样式切入状态栏歌词时给一个合适的默认落点；
        // 之后切行数、重排或重新显示都保留参数/拖动位置，不再强制拉回顶部。
        if (previousStyle != currentStyle && currentStyle == "statusBar") {
            parameters?.let { layout ->
                applyInitialPosition(layout, currentStyle)
            }
        }
        applyStyleSize()
    }

    /** 按当前样式计算窗口逻辑像素宽，与 Dart _resizeForStyle 保持一致。 */
    private fun styleWidthDp(): Int = when (currentStyle) {
        "lyrics" -> LYRICS_WIDTH_DP
        "statusBar" -> STATUS_BAR_WIDTH_DP
        "pill" -> PILL_WIDTH_DP
        "glass" -> GLASS_WIDTH_DP
        "minimal" -> MINIMAL_WIDTH_DP
        "vinyl" -> VINYL_WIDTH_DP
        // 迷你播放器及其余默认情况使用固定宽度。
        else -> MINI_WIDTH_DP
    }

    /** 按当前样式与歌词行数计算窗口逻辑像素高，与 Dart _resizeForStyle 保持一致。 */
    private fun styleHeightDp(): Int = when (currentStyle) {
        "lyrics" -> if (currentLines == 1) LYRICS_HEIGHT_ONE_LINE_DP else LYRICS_HEIGHT_DP

        "statusBar" -> STATUS_BAR_HEIGHT_DP
        "pill" -> PILL_HEIGHT_DP
        "glass" -> if (currentLines == 1) GLASS_HEIGHT_ONE_LINE_DP else GLASS_HEIGHT_DP
        "minimal" -> if (currentLines == 1) MINIMAL_HEIGHT_ONE_LINE_DP else MINIMAL_HEIGHT_DP
        "vinyl" -> VINYL_HEIGHT_DP
        // 迷你播放器使用固定高度，不受歌词行数设置影响。
        else -> MINI_HEIGHT_DP
    }

    /** 计算状态栏与刘海下方的安全顶边像素，确保歌词不会被系统状态栏遮挡或吞掉触摸。 */
    private fun statusBarBottomPx(): Int {
        if (Build.VERSION.SDK_INT >= 30) {
            val insets = manager.currentWindowMetrics.windowInsets.getInsetsIgnoringVisibility(
                WindowInsets.Type.statusBars() or WindowInsets.Type.displayCutout(),
            )
            return insets.top.coerceAtLeast(0)
        }
        val id = resources.getIdentifier("status_bar_height", "dimen", "android")
        return if (id > 0) resources.getDimensionPixelSize(id) else dp(24)
    }

    /** 给指定样式设置默认落点：状态栏/透明歌词在状态栏下方水平居中，其它卡片在右上角下方。 */
    private fun applyInitialPosition(layout: WindowManager.LayoutParams, style: String) {
        val screenW = resources.displayMetrics.widthPixels
        val targetW = dp(styleWidthDp())
        when (style) {
            "statusBar" -> {
                layout.x = ((screenW - targetW) / 2).coerceAtLeast(0)
                layout.y = statusBarBottomPx() + dp(4)
            }

            else -> {
                layout.x = (screenW - targetW - dp(12)).coerceAtLeast(0)
                layout.y = dp(84)
            }
        }
    }

    /** 把窗口宽高改为当前样式，并在屏幕内重新钳制位置（不改变用户已拖好的位置）。 */
    private fun applyStyleSize() {
        // 窗口尚未挂载时没有布局可改；挂载时使用的就是最新样式尺寸。
        if (isStopping || destroyed) return
        val layout = parameters ?: return
        val container = window ?: return
        layout.width = dp(styleWidthDp())
        layout.height = dp(styleHeightDp())
        clampToScreen(layout)
        // 窗口仍在显示时刷新布局参数，失败只记日志不打断播放。
        try {
            // 只在窗口仍附加时更新布局，避免系统已移除后抛出异常。
            if (container.isAttachedToWindow) manager.updateViewLayout(container, layout)
        } catch (error: RuntimeException) {
            // 尺寸刷新失败只记日志，窗口仍保持原尺寸，不影响后台播放。
            Log.e(TAG, "更新音乐悬浮窗样式尺寸失败", error)
        }
    }

    /** 供 MusicHost 响应悬浮引擎的 resize 请求；参数是 Dart 逻辑像素宽高。 */
    fun resizeWindow(width: Float, height: Float, xLogical: Float? = null, yLogical: Float? = null) {
        // 窗口未挂载或正在关闭时直接报错，让悬浮界面能显示可读提示。
        if (isStopping || destroyed) throw IllegalStateException("音乐悬浮窗正在关闭。")
        val layout = parameters ?: throw IllegalStateException("音乐悬浮窗尚未挂载。")
        val container = window ?: throw IllegalStateException("音乐悬浮窗窗口已不存在。")
        layout.width = dp(width.roundToInt().coerceAtLeast(1))
        layout.height = dp(height.roundToInt().coerceAtLeast(1))
        val density = resources.displayMetrics.density
        // 状态栏歌词由滑块指定左上角坐标；未传坐标时保留用户已拖好的位置。
        if (xLogical != null) layout.x = (xLogical * density).roundToInt()
        if (yLogical != null) layout.y = (yLogical * density).roundToInt()
        clampToScreen(layout)
        // 按请求尺寸更新原生窗口，失败时把原因回传给悬浮 Dart 界面。
        try {
            // 已附加窗口才需要通知系统重新布局；未附加时布局参数会随 addView 生效。
            if (container.isAttachedToWindow) manager.updateViewLayout(container, layout)
        } catch (error: RuntimeException) {
            // 把更新失败抛回悬浮 Dart 界面，让用户看到可读错误而不是静默错位。
            throw IllegalStateException("调整音乐悬浮窗尺寸失败：${error.message}", error)
        }
    }

    /** 隐藏小窗并结束后台悬浮服务；只动窗口，不停音乐播放。 */
    fun hideWindowAndStop() {
        // 已销毁或已在关闭中时不重复执行卸载流程。
        if (destroyed || isStopping) return
        isStopping = true
        removeWindow()
        // 退出悬浮服务前台并移除常驻小窗通知，失败仍继续 stopSelf。
        try {
            // Android 7 起显式移除前台通知，旧系统沿用布尔参数。
            if (Build.VERSION.SDK_INT >= 24) stopForeground(STOP_FOREGROUND_REMOVE)
            else @Suppress("DEPRECATION") stopForeground(true)
        } catch (error: RuntimeException) {
            // 移除前台通知失败只记录；stopSelf 仍会结束服务，不阻断关闭流程。
            Log.e(TAG, "移除音乐悬浮通知失败", error)
        }
        stopSelf()
    }

    /** 记录失败原因并通知主界面后关闭悬浮窗，失败不会停止音乐。 */
    private fun fail(message: String) {
        // 已销毁后不再上报，避免关闭回调里重复弹提示。
        if (destroyed) return
        // 同一失败原因只上报一次，防止权限巡检每秒重复推错误。
        if (failureMessage == message) return
        failureMessage = message
        MusicHost.onOverlayServiceFailure(this, message)
        hideWindowAndStop()
    }

    /** 移除系统悬浮窗口并断开 FlutterView；不销毁引擎，由 onDestroy 统一回收。 */
    private fun removeWindow() {
        handler.removeCallbacks(permissionCheck)
        val container = window
        window = null
        // 立即从 WindowManager 移除窗口，失败仍进入 finally 清理 FlutterView。
        try {
            // 窗口仍在 WindowManager 中时立即移除，防止残留透明触摸层。
            if (container?.isAttachedToWindow == true) manager.removeViewImmediate(container)
        } catch (error: RuntimeException) {
            // 系统已移除窗口时再删会抛异常，只记录并继续清理 FlutterView。
            Log.e(TAG, "移除音乐悬浮窗口失败", error)
        } finally {
            // 只在确实挂载过视图时断开并停止绘帧，重复调用保持幂等。
            if (flutterView != null) {
                flutterView?.detachFromFlutterEngine()
                engine?.lifecycleChannel?.appIsDetached()
            }
            flutterView = null
            parameters = null
            // 无论第一次卸载还是 onDestroy 二次清理，都同步宿主隐藏状态。
            MusicHost.onOverlayWindowHidden(this)
        }
    }

    /** 服务销毁：回收独立 Flutter 引擎并通知宿主，播放服务保持运行。 */
    override fun onDestroy() {
        isStopping = true
        destroyed = true
        removeWindow()
        channel?.setMethodCallHandler(null)
        channel = null
        val overlayEngine = engine
        engine = null
        // 回收独立 Flutter 引擎，失败只记日志，避免阻断后续宿主清理。
        try {
            // 隐藏悬浮窗后不再需要这个引擎，销毁释放内存；下次显示会新建引擎。
            overlayEngine?.destroy()
        } catch (error: Throwable) {
            // 引擎销毁异常不能阻断宿主清理，否则主界面会一直以为悬浮窗仍在。
            Log.e(TAG, "销毁音乐悬浮引擎失败", error)
        }
        MusicHost.onOverlayServiceDestroyed(this)
        super.onDestroy()
    }

    /** 悬浮服务不提供 Binder 绑定，所有交互经宿主通道与 Intent 完成。 */
    override fun onBind(intent: Intent?): IBinder? = null

    /** 横竖屏切换时重新按当前样式钳制尺寸与位置，避免悬浮窗跑出屏幕。 */
    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        val layout = parameters ?: return
        val container = window ?: return
        layout.width = dp(styleWidthDp())
        layout.height = dp(styleHeightDp())
        clampToScreen(layout)
        // 旋屏后按新屏幕边界更新窗口布局，失败只记日志并保留原窗口。
        try {
            // 已附加时立即更新布局；未附加时参数会随下一次 addView 生效。
            if (container.isAttachedToWindow) manager.updateViewLayout(container, layout)
        } catch (error: RuntimeException) {
            // 旋转失败只记日志，窗口仍保留，用户可继续拖动。
            Log.e(TAG, "旋转后更新音乐悬浮窗失败", error)
        }
    }

    /**
     * 悬浮窗承载容器：用标准 ViewGroup 触摸拦截实现零抖动拖动。
     *
     * 原理：ACTION_DOWN 与轻微位移（未超 touchSlop）全部放行给 Flutter 按钮与歌词；
     * 一旦位移超过系统 touchSlop 才拦截后续事件（子 View 收到 ACTION_CANCEL 不会误点），
     * 之后每次 MOVE 直接按手指屏幕绝对坐标 rawX/rawY 相对按下点的偏移设置窗口 x/y，
     * 不经 MethodChannel 排队、不做增量累加，也不受窗口移动后 Flutter 局部坐标变化影响。
     */
    // 交互锁定与可拖区域边界（由悬浮 Dart 经 setOverlayInteraction 下发）。
    @Volatile private var dragLocked = false
    @Volatile private var dragBottomLimitPx: Float? = null

    /** 设置拖动锁定与顶部可拖动区域底边（逻辑像素转物理像素；底部控制面板区域不拦截滑动）。 */
    fun setOverlayInteraction(locked: Boolean, dragBottomLogical: Float?) {
        dragLocked = locked
        dragBottomLimitPx = dragBottomLogical?.let { it * resources.displayMetrics.density }
    }

    /** 给悬浮 Dart 返回屏幕宽高的逻辑像素与状态栏下沿逻辑像素，便于按设置滑块计算固定坐标。 */
    fun overlayMetricsMap(): Map<String, Any> {
        val density = resources.displayMetrics.density.coerceAtLeast(0.1f)
        var screenW = resources.displayMetrics.widthPixels.toFloat()
        var screenH = resources.displayMetrics.heightPixels.toFloat()
        if (Build.VERSION.SDK_INT >= 30) {
            val bounds = manager.currentWindowMetrics.bounds
            screenW = bounds.width().toFloat()
            screenH = bounds.height().toFloat()
        }
        return mapOf(
            "screenWidth" to (screenW / density).toDouble(),
            "screenHeight" to (screenH / density).toDouble(),
            "statusBarBottom" to (statusBarBottomPx() / density).toDouble(),
        )
    }

    private inner class OverlayDragContainer(context: Context) : FrameLayout(context) {
        private var dragging = false
        private var downRawX = 0f
        private var downRawY = 0f
        private var startWinX = 0
        private var startWinY = 0

        override fun onInterceptTouchEvent(ev: MotionEvent): Boolean {
            if (isStopping || destroyed) return false
            when (ev.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    dragging = false
                    downRawX = ev.rawX
                    downRawY = ev.rawY
                    parameters?.let {
                        startWinX = it.x
                        startWinY = it.y
                    }
                }
                MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                    dragging = false
                    return false
                }
            }
            // 状态栏歌词永远固定位置不可手拖；桌面歌词锁定后也不可拖（点击照常传给 Flutter）。
            if (currentStyle == "statusBar" || dragLocked) {
                dragging = false
                return false
            }
            if (dragging) return true
            // 桌面歌词展开控制台后，只限制歌词文字区可起拖；控制台内的滑块和按钮完全不拦截。
            val limitBottom = dragBottomLimitPx
            if (limitBottom != null && ev.y > limitBottom) return false
            val slop = ViewConfiguration.get(context).scaledTouchSlop.toFloat()
            if (kotlin.math.abs(ev.rawX - downRawX) > slop || kotlin.math.abs(ev.rawY - downRawY) > slop) {
                dragging = true
                return true
            }
            return false
        }

        override fun onTouchEvent(event: MotionEvent): Boolean {
            if (!dragging) return false
            when (event.actionMasked) {
                MotionEvent.ACTION_MOVE -> {
                    val layout = parameters ?: return true
                    layout.x = startWinX + (event.rawX - downRawX).roundToInt()
                    layout.y = startWinY + (event.rawY - downRawY).roundToInt()
                    clampToScreen(layout)
                    try {
                        window?.let {
                            if (it.isAttachedToWindow) manager.updateViewLayout(it, layout)
                        }
                    } catch (error: RuntimeException) {
                        // 拖动中窗口短暂重排失败只忽略本次，下一帧按绝对坐标自然修正。
                        Log.w(TAG, "原生拖动更新坐标跳过", error)
                    }
                }
                MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                    dragging = false
                }
            }
            return true
        }

        override fun requestDisallowInterceptTouchEvent(disallowIntercept: Boolean) {
            // 不允许子 View 禁掉父容器的拖动识别，保证按钮上起拖与把手拖动始终一致可靠。
            super.requestDisallowInterceptTouchEvent(false)
        }
    }

    /** 把窗口限制在屏幕系统栏与刘海安全区以内（所有样式都不许钻进系统状态栏被系统吞触摸）。 */
    private fun clampToScreen(layout: WindowManager.LayoutParams) {
        val metrics = resources.displayMetrics
        var width = metrics.widthPixels
        var height = metrics.heightPixels
        var left = 0
        var top = 0
        var right = 0
        var bottom = 0
        if (Build.VERSION.SDK_INT >= 30) {
            // Android 11 起用 WindowMetrics 获取真实可用边界与系统栏/刘海安全边界。
            val bounds = manager.currentWindowMetrics
            width = bounds.bounds.width()
            height = bounds.bounds.height()
            val insets = bounds.windowInsets.getInsetsIgnoringVisibility(
                WindowInsets.Type.systemBars() or WindowInsets.Type.displayCutout(),
            )
            left = insets.left
            top = insets.top
            right = insets.right
            bottom = insets.bottom
        } else {
            // Android 10 及以下用资源状态栏高度兜底 top 边界，防止状态栏歌词被压进状态栏。
            top = statusBarBottomPx()
        }
        // 状态栏歌词放开全屏横纵定位：上下可到 y=0（状态栏处）或屏幕最底，左右可贴屏幕左右边缘，只受屏幕总边界约束。
        val fullScreen = currentStyle == "statusBar"
        val topBound = if (fullScreen) 0 else top
        val bottomInset = if (fullScreen) 0 else bottom
        val leftBound = if (fullScreen) 0 else left
        val rightInset = if (fullScreen) 0 else right
        val availableWidth = (width - leftBound - rightInset).coerceAtLeast(1)
        val availableHeight = (height - topBound - bottomInset).coerceAtLeast(1)
        // 小屏幕放不下完整宽度时缩小到可用区域，保证窗口始终可见。
        layout.width = layout.width.coerceIn(1, availableWidth)
        layout.height = layout.height.coerceIn(1, availableHeight)
        layout.x = layout.x.coerceIn(
            leftBound,
            (width - rightInset - layout.width).coerceAtLeast(leftBound),
        )
        layout.y = layout.y.coerceIn(
            topBound,
            (height - bottomInset - layout.height).coerceAtLeast(topBound),
        )
    }

    /** dp 转物理像素；使用四舍五入避免小尺寸被截断。 */
    private fun dp(value: Int): Int =
        (value * resources.displayMetrics.density + 0.5f).toInt()

    /** 悬浮窗常驻前台通知：告诉用户小窗运行中，并提供打开应用/关闭小窗入口。 */
    private fun createNotification(): Notification {
        val notificationManager = getSystemService(NOTIFICATION_SERVICE) as NotificationManager
        // Android 8 起通知必须归属通道；低版本没有通道概念，直接跳过注册。
        if (Build.VERSION.SDK_INT >= 26) {
            notificationManager.createNotificationChannel(
                NotificationChannel(
                    CHANNEL_ID,
                    "音乐悬浮窗",
                    NotificationManager.IMPORTANCE_LOW,
                ).apply {
                    description = "用户打开音乐桌面悬浮窗时的前台运行状态"
                },
            )
        }
        val immutable = PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        // 通知点击回到主应用音乐页；关闭按钮发送 ACTION_HIDE，只结束悬浮服务。
        val open = PendingIntent.getActivity(
            this,
            920021,
            Intent(this, MainActivity::class.java)
                .addFlags(
                    Intent.FLAG_ACTIVITY_NEW_TASK or
                        Intent.FLAG_ACTIVITY_CLEAR_TOP or
                        Intent.FLAG_ACTIVITY_SINGLE_TOP,
                )
                .putExtra(MusicHost.EXTRA_OPEN_MUSIC, true),
            immutable,
        )
        val close = PendingIntent.getService(
            this,
            920022,
            Intent(this, MusicOverlayService::class.java).setAction(ACTION_HIDE),
            immutable,
        )
        // 新旧系统分别用带通道和旧构造器创建 Builder。
        val builder = if (Build.VERSION.SDK_INT >= 26) {
            Notification.Builder(this, CHANNEL_ID)
        } else {
            // 旧系统没有通知通道概念，使用单参数旧构造器。
            @Suppress("DEPRECATION") Notification.Builder(this)
        }
        return builder
            .setSmallIcon(R.drawable.ic_stat_mingyp)
            .setContentTitle("音乐悬浮窗运行中")
            .setContentText("打开应用查看音乐；关闭小窗不停止播放")
            .setContentIntent(open)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setCategory(Notification.CATEGORY_SERVICE)
            .addAction(Notification.Action.Builder(null, "关闭小窗", close).build())
            .build()
    }
}
