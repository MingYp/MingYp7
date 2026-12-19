// ─────────────────────────────────────────────────────────────
// 职责：用户主动打开的系统计时悬浮容器与前台通知，不实现倒计时或秒表业务。
// 入口：TimerHost 显示/隐藏请求、系统 Service 生命周期、前台通知关闭动作。
// 取舍：独立缓存 FlutterEngine 的界面挂载到 TYPE_APPLICATION_OVERLAY；
//       顶部28dp透明层仅拖动，下方触摸完整交给 Flutter。关闭释放窗口和
//       前台服务但不销毁业务引擎，不自动重启，不承诺杀进程或重启恢复秒表。
// ─────────────────────────────────────────────────────────────
package com.love.mingyp

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Intent
import android.content.res.Configuration
import android.content.pm.ServiceInfo
import android.graphics.PixelFormat
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.WindowInsets
import android.view.WindowManager
import android.widget.FrameLayout
import io.flutter.embedding.android.FlutterTextureView
import io.flutter.embedding.android.FlutterView
import kotlin.math.min

/** 原生只管理宿主和权限；所有小窗文字、按钮和计时状态由同一个 Dart 引擎提供。 */
class TimerOverlayService : Service() {
    companion object {
        const val ACTION_SHOW = "com.love.mingyp.timer.SHOW"
        const val ACTION_HIDE = "com.love.mingyp.timer.HIDE"
        const val EXTRA_REQUEST_ID = "overlayRequestId"
        private const val NOTIFICATION_ID = 910001
        private const val CHANNEL_ID = "timer_floating_service"
    }

    // 所有 WindowManager 和通道操作在主线程执行，关闭只完成一次。
    var isStopping = false
        private set
    private var destroyed = false
    private var window: FrameLayout? = null
    private var flutterView: FlutterView? = null
    private lateinit var manager: WindowManager
    private var parameters: WindowManager.LayoutParams? = null
    private var failure: TimerHostError? = null
    private val closeCallbacks = mutableListOf<(TimerHostError?) -> Unit>()
    private val handler = Handler(Looper.getMainLooper())

    // 只检查已挂载窗口的权限；拒绝或撤回后移除，不偷偷重新申请或重启。
    private val permissionCheck = object : Runnable {
        override fun run() {
            if (isStopping || window == null) return
            if (!TimerHost.canOverlay(this@TimerOverlayService)) {
                fail(TimerHostError("OVERLAY_PERMISSION_REVOKED", "系统悬浮权限已撤回，小窗已关闭。"))
            } else {
                handler.postDelayed(this, 1000L)
            }
        }
    }

    override fun onCreate() {
        super.onCreate()
        manager = getSystemService(WINDOW_SERVICE) as WindowManager
        TimerHost.onOverlayServiceCreated(this)
        try {
            // startForegroundService 启动后必须立即进入前台，不能等 Flutter 首帧或读库。
            val notification = createNotification()
            if (Build.VERSION.SDK_INT >= 34) {
                startForeground(NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE)
            } else {
                startForeground(NOTIFICATION_ID, notification)
            }
        } catch (error: RuntimeException) {
            fail(TimerHostError("FOREGROUND_SERVICE_FAILED", "计时悬浮前台服务启动失败。", error.message))
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (!isStopping) {
            when (intent?.action) {
                ACTION_HIDE -> TimerHost.hideFromNotification(this)
                ACTION_SHOW -> TimerHost.onOverlayServiceStart(this, intent.getLongExtra(EXTRA_REQUEST_ID, -1L))
                else -> hideWindowAndStop {}
            }
        }
        // 明确关闭后不复活浮窗；进程死亡后的倒计时提醒由已调度系统闹钟负责。
        return START_NOT_STICKY
    }

    /** 挂载成功才回复；迟到的已取消请求不能把用户关闭的窗口重新显示。 */
    internal fun showWindow(requestId: Long, callback: (TimerHostError?) -> Unit) {
        if (isStopping || !TimerHost.isOverlayRequestActive(requestId)) {
            callback(TimerHostError("OVERLAY_REQUEST_CANCELLED", "悬浮请求已失效，请重新点击。"))
            return
        }
        if (!TimerHost.canOverlay(this)) {
            val error = TimerHostError("OVERLAY_PERMISSION_DENIED", "请先授予显示在其他应用上层的权限。")
            callback(error)
            fail(error)
            return
        }
        if (window?.isAttachedToWindow == true) {
            TimerHost.notifyOverlayChanged(true)
            callback(null)
            return
        }
        val engine = TimerHost.readyEngine()
        if (engine == null) {
            val error = TimerHostError("BACKEND_NOT_READY", "独立计时引擎尚未准备好。")
            callback(error)
            fail(error)
            return
        }
        try {
            val texture = FlutterTextureView(this).apply { isOpaque = false }
            val flutter = FlutterView(this, texture)
            val container = FrameLayout(this)
            flutterView = flutter
            window = container
            container.addView(flutter, FrameLayout.LayoutParams(-1, -1))
            // 只有顶部预留区域负责拖动，不能在整个 FlutterView 上吃掉暂停/关闭触摸。
            val dragStrip = View(this)
            container.addView(dragStrip, FrameLayout.LayoutParams(-1, dp(28)))
            installDrag(dragStrip)
            val layout = WindowManager.LayoutParams(
                dp(250), dp(180),
                if (Build.VERSION.SDK_INT >= 26) WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY
                else @Suppress("DEPRECATION") WindowManager.LayoutParams.TYPE_PHONE,
                WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                    WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL or
                    WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN,
                PixelFormat.TRANSLUCENT,
            ).apply {
                gravity = Gravity.TOP or Gravity.LEFT
                x = resources.displayMetrics.widthPixels - width - dp(12)
                y = dp(84)
            }
            parameters = layout
            clampToScreen(layout)
            // 独立纹理视图支持透明圆角，并且不抢走主 Activity 的 Flutter 引擎。
            flutter.attachToFlutterEngine(engine)
            // 独立引擎没有 Activity 替它发送生命周期，挂载窗口时显式开启绘帧。
            engine.lifecycleChannel.appIsResumed()
            manager.addView(container, layout)
            container.addOnAttachStateChangeListener(object : View.OnAttachStateChangeListener {
                override fun onViewAttachedToWindow(view: View) = Unit
                override fun onViewDetachedFromWindow(view: View) {
                    if (!isStopping && window === view) {
                        fail(TimerHostError("OVERLAY_REMOVED", "系统已移除计时小窗。"))
                    }
                }
            })
            container.post {
                if (isStopping || !TimerHost.isOverlayRequestActive(requestId)) {
                    callback(TimerHostError("OVERLAY_REQUEST_CANCELLED", "小窗显示请求已取消。"))
                    hideWindowAndStop {}
                } else if (container.isAttachedToWindow) {
                    TimerHost.notifyOverlayChanged(true)
                    handler.removeCallbacks(permissionCheck)
                    handler.postDelayed(permissionCheck, 1000L)
                    callback(null)
                } else {
                    val error = TimerHostError("OVERLAY_NOT_ATTACHED", "系统未能挂载计时小窗。")
                    callback(error)
                    fail(error)
                }
            }
        } catch (error: RuntimeException) {
            val hostError = TimerHostError("OVERLAY_ATTACH_FAILED", "悬浮窗挂载失败。", error.message)
            callback(hostError)
            fail(hostError)
        }
    }

    /** 关闭窗口与前台服务；回调在 onDestroy 完成清理后应答，不停止 Dart 计时。 */
    internal fun hideWindowAndStop(callback: (TimerHostError?) -> Unit) {
        if (destroyed) {
            callback(failure)
            return
        }
        closeCallbacks.add(callback)
        if (isStopping) return
        isStopping = true
        removeWindow()
        if (Build.VERSION.SDK_INT >= 24) stopForeground(STOP_FOREGROUND_REMOVE)
        else @Suppress("DEPRECATION") stopForeground(true)
        stopSelf()
    }

    private fun fail(error: TimerHostError) {
        failure = error
        TimerHost.onOverlayServiceFailure(this, error)
        hideWindowAndStop {}
    }

    private fun removeWindow() {
        handler.removeCallbacks(permissionCheck)
        val container = window
        window = null
        try {
            if (container?.isAttachedToWindow == true) manager.removeViewImmediate(container)
        } catch (error: RuntimeException) {
            failure = TimerHostError("OVERLAY_REMOVE_FAILED", "小窗移除失败。", error.message)
        } finally {
            flutterView?.detachFromFlutterEngine()
            // 隐藏后停止无窗口绘帧，但不销毁后台引擎或暂停其业务秒表。
            TimerHost.readyEngine()?.lifecycleChannel?.appIsDetached()
            flutterView = null
            parameters = null
            TimerHost.notifyOverlayChanged(false)
        }
    }

    override fun onDestroy() {
        isStopping = true
        destroyed = true
        removeWindow()
        TimerHost.onOverlayServiceDestroyed(this, failure)
        val callbacks = closeCallbacks.toList()
        closeCallbacks.clear()
        callbacks.forEach { it(failure) }
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        // 横竖屏切换重新钳制尺寸与位置，避免小窗被拖到当前屏幕范围之外。
        val layout = parameters ?: return
        val container = window ?: return
        clampToScreen(layout)
        try {
            manager.updateViewLayout(container, layout)
        } catch (error: RuntimeException) {
            fail(TimerHostError("OVERLAY_RELAYOUT_FAILED", "悬浮窗位置更新失败。", error.message))
        }
    }

    private fun installDrag(strip: View) {
        var downX = 0f
        var downY = 0f
        var originalX = 0
        var originalY = 0
        strip.setOnTouchListener { _, event ->
            val layout = parameters ?: return@setOnTouchListener false
            when (event.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    downX = event.rawX
                    downY = event.rawY
                    originalX = layout.x
                    originalY = layout.y
                    true
                }
                MotionEvent.ACTION_MOVE -> {
                    layout.x = originalX + (event.rawX - downX).toInt()
                    layout.y = originalY + (event.rawY - downY).toInt()
                    clampToScreen(layout)
                    try {
                        window?.let { manager.updateViewLayout(it, layout) }
                    } catch (error: RuntimeException) {
                        fail(TimerHostError("OVERLAY_MOVE_FAILED", "小窗移动失败。", error.message))
                    }
                    true
                }
                MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> true
                else -> false
            }
        }
    }

    private fun clampToScreen(layout: WindowManager.LayoutParams) {
        val metrics = resources.displayMetrics
        var width = metrics.widthPixels
        var height = metrics.heightPixels
        var left = 0
        var top = 0
        var right = 0
        var bottom = 0
        if (Build.VERSION.SDK_INT >= 30) {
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
        }
        // 极小屏幕也必须留在可见边界；Flutter 时间区域自行缩放而不是出屏。
        layout.width = min(dp(250), (width - left - right).coerceAtLeast(1))
        layout.height = min(dp(180), (height - top - bottom).coerceAtLeast(1))
        layout.x = layout.x.coerceIn(left, (width - right - layout.width).coerceAtLeast(left))
        layout.y = layout.y.coerceIn(top, (height - bottom - layout.height).coerceAtLeast(top))
    }

    private fun dp(value: Int): Int = (value * resources.displayMetrics.density + 0.5f).toInt()

    private fun createNotification(): Notification {
        val manager = getSystemService(NOTIFICATION_SERVICE) as NotificationManager
        if (Build.VERSION.SDK_INT >= 26) {
            manager.createNotificationChannel(NotificationChannel(
                CHANNEL_ID, "计时悬浮窗", NotificationManager.IMPORTANCE_LOW,
            ).apply { description = "用户打开系统计时小窗时的前台运行状态" })
        }
        val immutable = PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        val open = PendingIntent.getActivity(this, 910010, Intent(this, MainActivity::class.java)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP)
            .putExtra(TimerHost.EXTRA_OPEN_TIMER, true), immutable)
        val close = PendingIntent.getService(this, 910011,
            Intent(this, TimerOverlayService::class.java).setAction(ACTION_HIDE), immutable)
        val builder = if (Build.VERSION.SDK_INT >= 26) Notification.Builder(this, CHANNEL_ID)
            else @Suppress("DEPRECATION") Notification.Builder(this)
        return builder.setSmallIcon(android.R.drawable.ic_lock_idle_alarm)
            .setContentTitle("计时悬浮窗运行中")
            .setContentText("打开应用查看计时；关闭小窗不停止计时")
            .setContentIntent(open).setOngoing(true).setOnlyAlertOnce(true)
            .setCategory(Notification.CATEGORY_SERVICE)
            .addAction(Notification.Action.Builder(null, "关闭小窗", close).build()).build()
    }
}
