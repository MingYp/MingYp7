// 职责：主引擎入口注册各模块的平台通道，不持有网页或计时业务数据。
// 对外入口：Android Activity 生命周期；浏览器/签到只注册主引擎，闹钟另有有界临时 worker。
// 取舍：离线朗读独立宿主只登记主 UI 与 resumed 资格，不影响旧闹钟锁屏黑盖或计时双引擎。
package com.love.mingyp

import android.app.KeyguardManager
import android.content.Intent
import android.graphics.Color
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.Manifest
import android.content.pm.PackageManager
import android.location.Location
import android.location.LocationManager
import android.view.View
import android.view.ViewGroup
import android.view.ViewTreeObserver
import android.view.WindowManager
import io.flutter.plugin.common.MethodCall
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat

/**
 * 职责：主 Flutter 页面的 Android 入口，注册各模块平台桥并托管闹钟的有条件锁屏窗口。
 * 对外入口：Activity 生命周期、timer_ui、alarm_platform 与各模块插件；状态互不共享。
 * 取舍：计时双引擎仍归 TimerHost；闹钟导航等待 Flutter 完整帧，旧工具内容用本窗口黑盖保护，不另建引擎或 Activity。
 *       回到前台时顺带核对一次桌面图标入口（后台线程），自定义快捷方式被删后内置图标能及时回来。
 */
class MainActivity : FlutterActivity() {
    // ---------------- 主 UI 连接 ----------------

    // 保存本 Activity 的通道，清理时只注销自己，不能影响独立后台引擎。
    private var timerUiChannel: MethodChannel? = null
    // 音乐主界面通道：生命周期跟随主 Activity，播放服务与悬浮窗不随它销毁。
    private var musicUiChannel: MethodChannel? = null
    // 朗读通道独立 owner，detach 只拆自己的 UI，不终止已有后台声音或改闹钟窗口。
    private var ebookSpeechUiChannel: MethodChannel? = null
    // 系统分享接收通道：其他应用分享纯文本后转交 Dart 新建笔记。
    private var shareUiChannel: MethodChannel? = null
    // 局域网权限申请回调：等待 Android 17 本地网络权限弹窗结果时暂存一次，回调后清空。
    private var lanPermissionResult: MethodChannel.Result? = null
    // 冷启动时缓存分享内容（文字或图片临时副本路径），等 Dart 主动调用 consumeSharedText 领取。
    private var pendingShare: Map<String, Any?>? = null
    // 桌面小组件通道：写快照与回传点击动作都走这里，卸载时一起注销。
    private var homeWidgetPlugin: HomeWidgetPlugin? = null
    // 保护层只归当前窗口，不能沿用配置重建前的 View；异步首帧回调用对象身份防止复活旧 cover。
    private var alarmCover: View? = null
    private var alarmWindowRequested = false
    private var alarmWindowReady = false

    /** 主引擎按身份注册本地桥，配置重建不能叠加同一个插件或创建业务后台引擎。 */
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // 本地插件仅做 Android 原生查找/系统浏览器能力适配，不改网页业务或计时架构。
        if (!flutterEngine.plugins.has(BrowserPlatformPlugin::class.java)) {
            flutterEngine.plugins.add(BrowserPlatformPlugin())
        }
        // 音乐导出为 MP3 与转码桥：只在主引擎注册，通过 SAF 保存到用户选的位置，不进入独立后台引擎。
        if (!flutterEngine.plugins.has(MusicExportPlugin::class.java)) {
            flutterEngine.plugins.add(MusicExportPlugin())
        }
        // 首页赞赏码/好友二维码保存到相册：只在主引擎注册，MediaStore 免存储权限写原图。
        if (!flutterEngine.plugins.has(ImageSavePlugin::class.java)) {
            flutterEngine.plugins.add(ImageSavePlugin())
        }
        // 签到只获得当前主 Activity 的 App 列表/启动能力，不能进入独立计时引擎。
        if (!flutterEngine.plugins.has(CheckinPlatformPlugin::class.java)) {
            flutterEngine.plugins.add(CheckinPlatformPlugin())
        }
        // 闹钟系统桥另在临时 worker 手工注册；绝不注册或复用旧计时后台引擎。
        if (!flutterEngine.plugins.has(AlarmPlatformPlugin::class.java)) {
            flutterEngine.plugins.add(AlarmPlatformPlugin())
        }
        // 桌面图标切换需要前台窗口发起系统确认框，所以只挂在主引擎；后台引擎用不到也不注册。
        if (!flutterEngine.plugins.has(LauncherIconPlugin::class.java)) {
            flutterEngine.plugins.add(LauncherIconPlugin())
        }
        // 诊断只在主UI挂载，背景worker不为查询状态创建另一套聚合入口。
        if (!flutterEngine.plugins.has(AppDiagnosticsPlugin::class.java)) {
            flutterEngine.plugins.add(AppDiagnosticsPlugin())
        }
        // 整包文件维护只从主UI显式发起，业务worker没有选择文件或覆盖数据的入口。
        if (!flutterEngine.plugins.has(BackupPlugin::class.java)) {
            flutterEngine.plugins.add(BackupPlugin())
        }
        // 下载只增加主UI的SAF流式另存桥，不进入计时/听书引擎或扩大存储权限。
        if (!flutterEngine.plugins.has(BrowserDownloadDocuments::class.java)) {
            flutterEngine.plugins.add(BrowserDownloadDocuments())
        }
        // 白噪音合成只挂在主引擎：后台 worker 不播放专注音，避免引擎残留声音。
        if (!flutterEngine.plugins.has(FocusSoundPlugin::class.java)) {
            flutterEngine.plugins.add(FocusSoundPlugin())
        }
        // PDF 渲染只挂在主引擎：阅读页按需打开本地 PDF，不进入后台引擎。
        if (!flutterEngine.plugins.has(PdfRenderPlugin::class.java)) {
            flutterEngine.plugins.add(PdfRenderPlugin())
        }
        // 本地 OCR：只在主引擎注册，识别在后台线程完成，不阻塞界面。
        if (!flutterEngine.plugins.has(OcrPlugin::class.java)) {
            flutterEngine.plugins.add(OcrPlugin(applicationContext))
        }
        // 桌面小组件通道：只在主引擎注册，接收显示快照与点击动作。
        homeWidgetPlugin = HomeWidgetPlugin(applicationContext)
        homeWidgetPlugin?.attach(flutterEngine.dartExecutor.binaryMessenger)
        val channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, TimerHost.UI_CHANNEL)
        timerUiChannel = channel
        TimerHost.registerUi(this, channel)
        // 音乐界面通道只连接当前主窗口，离开页面后由原生播放服务保管播放与通知。
        val musicChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, MusicHost.UI_CHANNEL)
        musicUiChannel = musicChannel
        MusicHost.registerUi(this, musicChannel)
        // 只连接主 UI 平台转发，不创建朗读引擎、申请权限或初始化其它后台工具。
        val speechChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, EbookSpeechHost.UI_CHANNEL)
        ebookSpeechUiChannel = speechChannel
        EbookSpeechHost.registerUi(this, speechChannel)
        // 系统分享接收：只暴露 consumeSharedText 一个读取入口和一个 sharedText 事件。
        val shareChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.love.mingyp/share_receive")
        shareUiChannel = shareChannel
        shareChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "consumeSharedText" -> {
                    val share = pendingShare
                    pendingShare = null
                    result.success(share)
                }
                else -> result.notImplemented()
            }
        }
        // 天气定位只响应用户点击，由系统运行时授权控制粗略位置读取。
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.love.mingyp/weather_location").setMethodCallHandler { call, result ->
            if (call.method != "current") { result.notImplemented(); return@setMethodCallHandler }
            if (ContextCompat.checkSelfPermission(this, Manifest.permission.ACCESS_COARSE_LOCATION) != PackageManager.PERMISSION_GRANTED) {
                ActivityCompat.requestPermissions(this, arrayOf(Manifest.permission.ACCESS_COARSE_LOCATION), 7314)
                result.error("permission_denied", "请允许粗略定位后重试", null)
                return@setMethodCallHandler
            }
            val manager = getSystemService(LOCATION_SERVICE) as LocationManager
            val location: Location? = manager.getLastKnownLocation(LocationManager.NETWORK_PROVIDER) ?: manager.getLastKnownLocation(LocationManager.PASSIVE_PROVIDER)
            if (location == null) result.error("location_unavailable", "暂时无法获取位置", null)
            else result.success(mapOf("name" to "当前位置", "latitude" to location.latitude, "longitude" to location.longitude, "region" to ""))
        }
        // 局域网房间：Android 17（API 37）本地网络权限（ACCESS_LOCAL_NETWORK）运行时检查与申请。
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.love.mingyp/lan_network").setMethodCallHandler { call, result ->
            if (call.method != "ensurePermission") { result.notImplemented(); return@setMethodCallHandler }
            val permission = "android.permission.ACCESS_LOCAL_NETWORK"
            if (android.os.Build.VERSION.SDK_INT < 37 || ContextCompat.checkSelfPermission(this, permission) == PackageManager.PERMISSION_GRANTED) {
                result.success(true)
                return@setMethodCallHandler
            }
            lanPermissionResult?.success(false)
            lanPermissionResult = result
            ActivityCompat.requestPermissions(this, arrayOf(permission), 7319)
        }
        // 阅读屏幕常亮：只改当前窗口的 FLAG_KEEP_SCREEN_ON，不申请权限、不改系统设置。
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.love.mingyp/keep_awake")
            .setMethodCallHandler { call: MethodCall, result ->
                if (call.method == "set") {
                    val enabled = call.argument<Boolean>("enabled") == true
                    runOnUiThread {
                        if (enabled) window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                        else window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                    }
                    result.success(null)
                } else {
                    result.notImplemented()
                }
            }
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        // Flutter 主引擎销毁前撤销本页监听，后台计时与悬浮窗口不跟随主页面销毁。
        timerUiChannel?.let { TimerHost.unregisterUi(this, it) }
        timerUiChannel = null
        // 主引擎销毁只解除音乐 UI 关联，正在播放的前台服务与悬浮窗继续运行。
        musicUiChannel?.let { MusicHost.unregisterUi(this, it) }
        musicUiChannel = null
        ebookSpeechUiChannel?.let { EbookSpeechHost.unregisterUi(this, it) }
        ebookSpeechUiChannel = null
        shareUiChannel?.setMethodCallHandler(null)
        shareUiChannel = null
        lanPermissionResult?.success(false)
        lanPermissionResult = null
        super.cleanUpFlutterEngine(flutterEngine)
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == 7319) {
            val granted = grantResults.isNotEmpty() && grantResults[0] == PackageManager.PERMISSION_GRANTED
            lanPermissionResult?.success(granted)
            lanPermissionResult = null
        }
    }

    // ---------------- 打开计时器与前台资格 ----------------

    override fun onCreate(savedInstanceState: Bundle?) {
        // 先缓存再让 Flutter 初始化，防止入口意图比 Dart 安装监听更早到达。
        cacheOpenTimerIntent(intent)
        // 音乐通知/悬浮窗打开应用时先缓存导航意图，等 Dart attach 后再交付。
        cacheOpenMusicIntent(intent)
        // 小组件点击的冷启动意图：同样先缓存，等 Dart 领取。
        homeWidgetPlugin?.onNewIntent(intent)
        cacheOpenAlarmIntent(intent)
        cacheOpenEbookIntent(intent)
        cacheSharedTextIntent(intent)
        super.onCreate(savedInstanceState)
        AlarmHost.setActivity(this, false)
    }

    override fun onNewIntent(intent: Intent) {
        // 通知/浮窗用 CLEAR_TOP + SINGLE_TOP 回到已有页面；缓存优先，attach 后才能交付事件。
        setIntent(intent)
        // 小组件点击：识别出动作后交给 Dart 决定打开哪个页面。
        homeWidgetPlugin?.onNewIntent(intent)
        cacheOpenTimerIntent(intent)
        // 已有任务栈收到音乐通知点击时也缓存并立即尝试导航到音乐页。
        cacheOpenMusicIntent(intent)
        cacheOpenAlarmIntent(intent)
        cacheOpenEbookIntent(intent)
        cacheSharedTextIntent(intent)
        super.onNewIntent(intent)
        TimerHost.deliverOpenTimerIfAttached()
        // 等主界面通道挂上后再交付音乐导航，避免冷启动时找不到 Dart 监听。
        MusicHost.deliverOpenMusicIfAttached()
        AlarmHost.deliverOpenAlarmIfAttached()
        EbookSpeechHost.deliverOpenBookIfAttached()
        deliverPendingSharedText()
    }

    override fun onResume() {
        super.onResume()
        // 只有真正 resumed 的主页面能发起系统权限页或新的前台悬浮服务。
        TimerHost.setResumedActivity(this, true)
        TimerHost.deliverOpenTimerIfAttached()
        // 音乐悬浮授权与前台服务只允许真实 resumed 的主窗口发起或交付导航。
        MusicHost.setResumedActivity(this, true)
        MusicHost.deliverOpenMusicIfAttached()
        // 仅主窗口 resumed 才允许用户按钮打开系统权限页；恢复原始待处理事件不复活旧声音。
        AlarmHost.setActivity(this, true)
        AlarmHost.deliverOpenAlarmIfAttached()
        AlarmWorkerDispatcher.retry(applicationContext)
        EbookSpeechHost.setResumedActivity(this, true)
        EbookSpeechHost.deliverOpenBookIfAttached()
        // 回到应用时核对一次桌面入口（后台线程）：自定义快捷方式若已被用户从桌面删掉，内置图标在这里被放回来。
        LauncherIconHost.reconcileAsync(applicationContext)
    }

    override fun onPause() {
        EbookSpeechHost.setResumedActivity(this, false)
        AlarmHost.setActivity(this, false)
        TimerHost.setResumedActivity(this, false)
        // 主页面离开前台后不再允许音乐借用 resumed 资格发起系统授权页。
        MusicHost.setResumedActivity(this, false)
        super.onPause()
    }

    override fun onDestroy() {
        // Activity 销毁只解除 UI 关联，TimerHost 的 applicationContext 引擎继续存在。
        TimerHost.setResumedActivity(this, false)
        // 音乐只解除当前 Activity 的 UI 引用，播放服务与悬浮窗继续运行。
        MusicHost.setResumedActivity(this, false)
        MusicHost.removeActivity(this)
        AlarmHost.removeActivity(this)
        timerUiChannel?.let { TimerHost.unregisterUi(this, it) }
        timerUiChannel = null
        musicUiChannel?.let { MusicHost.unregisterUi(this, it) }
        musicUiChannel = null
        EbookSpeechHost.removeActivity(this)
        ebookSpeechUiChannel?.let { EbookSpeechHost.unregisterUi(this, it) }
        ebookSpeechUiChannel = null
        super.onDestroy()
    }

    // ---------------- 朗读通知：正常认证后导航，不更改现有锁屏保护 ----------------

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        // 部分系统解锁只改变窗口焦点，不再次 onResume；宿主仍会同时检查 resumed 与 Keyguard。
        if (hasFocus) EbookSpeechHost.deliverOpenBookIfAttached()
    }

    private fun cacheOpenEbookIntent(intent: Intent?) {
        val bookId = intent?.getIntExtra(EbookSpeechHost.EXTRA_OPEN_BOOK, -1) ?: return
        if (bookId > 0) {
            EbookSpeechHost.cacheOpenBookRequest(bookId)
            // 只取走本模块一次性 extra，不能改闹钟/计时的意图与窗口握手。
            intent.removeExtra(EbookSpeechHost.EXTRA_OPEN_BOOK)
        }
    }

    // ---------------- 闹钟导航与有条件锁屏：全部停止后撤销，不污染其它工具窗口 ----------------

    private fun cacheOpenAlarmIntent(intent: Intent?) {
        if (intent?.getBooleanExtra(AlarmHost.EXTRA_OPEN_ALARM, false) == true) {
            AlarmHost.cacheOpenAlarmRequest()
            // 转存到 native 宿主后取走一次性 extra，Dart attach 可以消费首次通知导航。
            intent.removeExtra(AlarmHost.EXTRA_OPEN_ALARM)
        }
    }

    /** 请求与完整帧资格分开；锁屏过渡先遮住旧工具内容，不能因 live ring 把整个工具箱直接露在 Keyguard 上。 */
    internal fun setAlarmLockscreen(requested: Boolean, ready: Boolean) {
        alarmWindowRequested = requested
        alarmWindowReady = ready
        if (!requested) {
            // 必须先让系统恢复 Keyguard 遮挡，再清黑盖/恢复窗口透明度，禁止返回笔记时露出上一帧。
            applyAlarmWindowFlags(false)
            removeAlarmCover()
            return
        }
        if (!ready) {
            val locked = (getSystemService(KEYGUARD_SERVICE) as KeyguardManager).isKeyguardLocked
            if (locked) {
                // 保护层先进入原窗口；短暂 alpha=0 防止 WMS 在新黑帧提交前重显旧的敏感 Surface 缓存。
                ensureAlarmCover()
                applyAlarmWindowFlags(true)
            } else {
                // 未锁定且页面尚未完整时不开放锁屏资格；若过渡中锁定，系统先遮挡、生命周期再安装黑盖。
                applyAlarmWindowFlags(false)
                removeAlarmCover()
            }
            return
        }
        // Flutter 已确认完整响铃帧，此时移除 cover 才只会展示响铃内容；不调用任何 Keyguard 解锁 API。
        applyAlarmWindowFlags(true)
        removeAlarmCover()
    }

    private fun applyAlarmWindowFlags(active: Boolean) {
        if (Build.VERSION.SDK_INT >= 27) {
            setShowWhenLocked(active)
            setTurnScreenOn(active)
        } else {
            @Suppress("DEPRECATION")
            val flags = WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED or WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON
            if (active) window.addFlags(flags) else window.clearFlags(flags)
        }
    }

    // ---------------- 原窗口的过渡黑盖：不另建 Activity/引擎，不让输入穿透旧工具页面 ----------------

    private fun ensureAlarmCover() {
        if (alarmCover != null) return
        setAlarmWindowAlpha(0f)
        val decor = window.decorView as ViewGroup
        val cover = View(this).apply {
            setBackgroundColor(Color.BLACK)
            isClickable = true
            isFocusable = true
            isFocusableInTouchMode = true
            importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS
            // 层级在 Flutter Surface 上方且填满整个 decor，不只遮住内容区的一部分。
            elevation = 100f
        }
        alarmCover = cover
        decor.addView(cover, ViewGroup.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT))
        cover.requestFocus()
        if (cover.isAttachedToWindow) {
            awaitAlarmCoverFrame(cover)
        } else {
            cover.addOnAttachStateChangeListener(object : View.OnAttachStateChangeListener {
                override fun onViewAttachedToWindow(view: View) {
                    view.removeOnAttachStateChangeListener(this)
                    if (alarmCover === view) awaitAlarmCoverFrame(view)
                }
                override fun onViewDetachedFromWindow(view: View) = Unit
            })
        }
    }

    private fun awaitAlarmCoverFrame(cover: View) {
        val observer = cover.viewTreeObserver
        if (Build.VERSION.SDK_INT >= 29 && window.decorView.isHardwareAccelerated) {
            // 硬件绘制提交后恢复可见性；旧 Surface 从未以 showWhenLocked=true 的可见 alpha 暴露。
            observer.registerFrameCommitCallback { cover.post { revealCommittedAlarmCover(cover) } }
        } else {
            // 旧系统没有帧提交回调，至少等黑盖参与整窗 draw 后下一主线程机会再显示，不能先露旧页面。
            observer.addOnDrawListener(object : ViewTreeObserver.OnDrawListener {
                private var posted = false
                override fun onDraw() {
                    if (posted) return
                    posted = true
                    cover.post {
                        if (observer.isAlive) observer.removeOnDrawListener(this)
                        revealCommittedAlarmCover(cover)
                    }
                }
            })
        }
        cover.postInvalidateOnAnimation()
    }

    private fun revealCommittedAlarmCover(cover: View) {
        if (isDestroyed || alarmCover !== cover || !alarmWindowRequested || alarmWindowReady) return
        setAlarmWindowAlpha(1f)
    }

    private fun removeAlarmCover() {
        val cover = alarmCover
        alarmCover = null
        (cover?.parent as? ViewGroup)?.removeView(cover)
        setAlarmWindowAlpha(1f)
    }

    private fun setAlarmWindowAlpha(alpha: Float) {
        val attributes = window.attributes
        if (attributes.alpha == alpha) return
        attributes.alpha = alpha
        window.attributes = attributes
    }

    private fun cacheOpenTimerIntent(intent: Intent?) {
        if (intent?.getBooleanExtra(TimerHost.EXTRA_OPEN_TIMER, false) == true) {
            TimerHost.cacheOpenTimerRequest()
            // 意图已转存到宿主，移除一次性标记，避免 Activity 重建重复打开计时器。
            intent.removeExtra(TimerHost.EXTRA_OPEN_TIMER)
        }
    }

    /** 缓存「打开音乐页」启动标记；从音乐通知或悬浮窗回到应用时导航到音乐页。 */
    private fun cacheOpenMusicIntent(intent: Intent?) {
        // 只有携带音乐打开标记的意图才转存，其它启动保持原有导航行为。
        if (intent?.getBooleanExtra(MusicHost.EXTRA_OPEN_MUSIC, false) == true) {
            MusicHost.cacheOpenMusicRequest()
            // 意图已转存到宿主，移除一次性标记，避免 Activity 重建重复打开音乐页。
            intent.removeExtra(MusicHost.EXTRA_OPEN_MUSIC)
        }
    }

    /**
     * 缓存系统分享内容：ACTION_SEND 的 text/… 取 EXTRA_TEXT 文字；image/… 把 EXTRA_STREAM 图片
     * 复制到缓存目录临时副本（最多 10 MB）并把路径交给 Dart；ACTION_PROCESS_TEXT 取系统划词
     * 菜单传来的选中文字，同样按纯文本处理。重复分享覆盖尚未领取的旧内容。
     */
    private fun cacheSharedTextIntent(intent: Intent?) {
        // 只接收明确的两种入口：系统分享与划词「处理文字」；其它 action 一律忽略。
        val action = intent?.action
        if (action != Intent.ACTION_SEND && action != Intent.ACTION_PROCESS_TEXT) return
        // 划词菜单的文字在 EXTRA_PROCESS_TEXT 里，与分享文字走同一份缓存结构。
        if (action == Intent.ACTION_PROCESS_TEXT) {
            val text = intent.getCharSequenceExtra(Intent.EXTRA_PROCESS_TEXT)?.toString()?.trim()
            if (!text.isNullOrEmpty()) pendingShare = mapOf("kind" to "text", "text" to text)
            return
        }
        val type = intent.type ?: return
        if (type.startsWith("text/")) {
            val text = intent.getCharSequenceExtra(Intent.EXTRA_TEXT)?.toString()?.trim()
            if (!text.isNullOrEmpty()) pendingShare = mapOf("kind" to "text", "text" to text)
            return
        }
        if (!type.startsWith("image/")) return
        val uri: Uri = intent.getParcelableExtra(Intent.EXTRA_STREAM) ?: return
        val ext = when {
            type.contains("png") -> "png"
            type.contains("webp") -> "webp"
            type.contains("gif") -> "gif"
            else -> "jpg"
        }
        val file = File(cacheDir, "shared_image_${System.currentTimeMillis()}.$ext")
        try {
            val input = contentResolver.openInputStream(uri) ?: return
            input.use { source ->
                file.outputStream().use { target ->
                    val buffer = ByteArray(8192)
                    var total = 0L
                    while (true) {
                        val read = source.read(buffer)
                        if (read <= 0) break
                        total += read
                        // 超过 10 MB 的分享图片拒绝接收，避免占满缓存。
                        if (total > 10L * 1024L * 1024L) throw IllegalStateException("图片过大")
                        target.write(buffer, 0, read)
                    }
                }
            }
            if (file.length() > 0L) pendingShare = mapOf("kind" to "image", "path" to file.absolutePath)
        } catch (_: Exception) {
            // 图片读取失败删除不完整临时文件，不影响文字分享。
            file.delete()
        }
    }

    /**
     * 把待处理分享文本发给已连接的 Dart 侧；Dart 尚未连接时保留到主动领取。
     */
    private fun deliverPendingSharedText() {
        val channel = shareUiChannel ?: return
        val share = pendingShare ?: return
        pendingShare = null
        channel.invokeMethod("sharedText", share)
    }
}
