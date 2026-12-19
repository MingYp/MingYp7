/*
 * 职责：网页长截图：按视口高度分段滚动页面，逐段抓取网页自身画面，最后拼成一张完整长图。
 * 对外入口：WebLongScreenshot(view, activity).capture(onSuccess, onError)。
 * 取舍：整条链路用回调串接，任何线程都不原地等待——上一版在主线程循环等主线程回调，必然超时。
 *       抓取首选取屏幕上实际显示的画面（PixelCopy）：等网页的最新滚动位置真正显示后再取，看到的就是截到的。
 *       网页所在的图层要单独找：Flutter 把网页内容合成进它自己的 SurfaceView，对窗口或网页父容器取图是透明的。
 *       WebView.draw 软件绘制实测只画得出初始可见区域附近的内容，滚动后是大段空白，
 *       所以只留作 Android 8.0 以下、或系统拒绝取图时的退路。WebView 的访问全部留在主线程，
 *       拼图与压缩放后台线程，结果再回主线程回调。
 *       每次滚动后等网页报告“画面已就绪”再截，避免截到滚动前的旧画面；总高度有上限，超限明确报错；
 *       采集前临时隐藏小的吸顶、悬浮元素，结束后恢复；抓完恢复原滚动位置，不改变用户看到的页面。
 */
package com.love.mingyp

import android.app.Activity
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Rect
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.view.PixelCopy
import android.view.SurfaceView
import android.view.View
import android.view.ViewGroup
import android.webkit.WebView
import java.io.ByteArrayOutputStream
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

/** 网页长截图采集器：测量、滚动、抓取都在主线程用回调串接，拼接与压缩在后台线程。 */
class WebLongScreenshot(
    private val view: WebView,
    private val activity: Activity,
) {
    companion object {
        /** 段与段之间重叠的 CSS 像素：抵消滚动取整和延迟加载带来的细小偏差。 */
        private const val OVERLAP_CSS = 64

        /** 最多抓取的段数：超长页面明确报错，而不是悄悄只截一半。 */
        private const val MAX_TILES = 40

        /** 长图总像素上限：约 1500 万像素（ARGB_8888 约 60MB），超限明确报错。 */
        private const val MAX_PIXELS = 15_000_000L

        /** 等网页报告“画面已就绪”的兜底毫秒数：超时也照常截，避免链路卡死。 */
        private const val VISUAL_TIMEOUT_MS = 600L

        /** 点菜单项后等这么久再开始抓取：让菜单的退场动画走完，不把它拍进第一段。 */
        private const val MENU_CLOSE_DELAY_MS = 500L

        /** 等网页脚本回调的兜底超时。 */
        private const val SCRIPT_TIMEOUT_MS = 4_000L

        /**
         * 一段最多核对多少次画面（每次等两帧，合计约一秒）：
         * 渲染慢的设备要多等几帧，但一直在变的页面不能无限等。
         */
        private const val MAX_SETTLE_ATTEMPTS = 30

        /** 核对画面时的抽样间隔（像素）：每隔这么多像素取一个点比较，不必逐像素扫描。 */
        private const val SETTLE_SAMPLE_STEP = 12

        /** 核对画面时允许的颜色误差：抗锯齿、视频压缩带来的细微差别不算不同。 */
        private const val SETTLE_COLOR_TOLERANCE = 24

        /** 重叠区至少有这么高才用来核对画面；太窄的一两条容易被取整误差抹掉。 */
        private const val SETTLE_MIN_OVERLAP = 16

        /** 读取页面尺寸的脚本：依次返回视口宽、视口高、内容总高、当前滚动位置，用逗号拼接。 */
        private const val MEASURE_JS =
            "(function(){var d=document.documentElement,b=document.body;" +
                "return [window.innerWidth||0,window.innerHeight||0," +
                "Math.max(d?d.scrollHeight:0,b?b.scrollHeight:0,d?d.offsetHeight:0,b?b.offsetHeight:0)," +
                "(window.pageYOffset||(d?d.scrollTop:0))||0].join(',');})()"

        /**
         * 临时隐藏吸顶、悬浮元素的脚本：它们在每一段里都会重复出现，拼出来很乱。
         * 只隐藏高度不足四分之一屏的，整屏应用的固定根容器不动，避免把正文一起藏掉。
         * 原来的 visibility 记在自定义属性里，供恢复脚本还原。
         */
        private const val HIDE_JS =
            "(function(){var h=window.innerHeight||1,n=0,all=document.querySelectorAll('body *');" +
                "for(var i=0;i<all.length;i++){var e=all[i],s=getComputedStyle(e);" +
                "if((s.position==='fixed'||s.position==='sticky')&&e.offsetHeight<h*0.25){" +
                "e.setAttribute('data-mingyp-ls',e.style.visibility||'');" +
                "e.style.visibility='hidden';n++;}}return String(n);})()"

        /** 恢复被临时隐藏的元素。 */
        private const val RESTORE_JS =
            "(function(){var a=document.querySelectorAll('[data-mingyp-ls]');" +
                "for(var i=0;i<a.length;i++){a[i].style.visibility=a[i].getAttribute('data-mingyp-ls')||'';" +
                "a[i].removeAttribute('data-mingyp-ls');}return String(a.length);})()"
    }

    /** 页面尺寸（CSS 像素）：测量一次，全程复用。 */
    private class Metrics {
        var viewportWidth = 0
        var viewportHeight = 0
        var contentHeight = 0
        var scrollY = 0
    }

    /** 已抓到的一段：top 是它在长图里的纵向位置（物理像素）。 */
    private class Tile(val top: Int, val bitmap: Bitmap)

    /** 主线程处理器：脚本超时兜底与结果回传都靠它。 */
    private val mainHandler = Handler(Looper.getMainLooper())

    /** 后台单线程：只做拼图和 PNG 压缩，不碰 WebView。 */
    private val executor = Executors.newSingleThreadExecutor()

    /** 结果是否已经交付：保证成功、失败只回一次，收尾逻辑不重复执行。 */
    private val delivered = AtomicBoolean(false)

    private val metrics = Metrics()

    /** 已抓到的分段，按滚动顺序排列。 */
    private val tiles = ArrayList<Tile>()

    /** 每一段的滚动位置（CSS 像素），最后一段固定停在页面最底部。 */
    private var positions = IntArray(0)

    /** 下一段的下标。 */
    private var index = 0

    /** 物理像素与 CSS 像素的比例：滚动位置换算成长图坐标时用。 */
    private var scale = 1f

    /** 视口的物理像素尺寸：在主线程量好，后台拼图只读这两个值。 */
    private var tileWidth = 0
    private var tileHeight = 0

    /** 规划分段失败时的原因。 */
    private var planError = ""

    private var onSuccess: ((ByteArray) -> Unit)? = null
    private var onError: ((String) -> Unit)? = null

    /** 开始采集：先量页面，再逐段滚动抓取，最后拼图。成功回传 PNG 字节，失败回传中文原因。 */
    fun capture(onSuccess: (ByteArray) -> Unit, onError: (String) -> Unit) {
        this.onSuccess = onSuccess
        this.onError = onError
        // 长截图是从菜单里点的：菜单退场动画有零点几秒还在画面上，稍等片刻再开始，免得把它拍进第一段。
        mainHandler.postDelayed({ startCapture() }, MENU_CLOSE_DELAY_MS)
    }

    /** 量好视口尺寸后开始：先隐藏悬浮元素并测量页面，再逐段滚动抓取。 */
    private fun startCapture() {
        // 等待期间页面可能已关闭。
        if (isCancelled()) return
        tileWidth = view.width
        tileHeight = view.height
        // 视图没显示出来就没有可抓的画面：直接报错，而不是截出一张空图。
        if (!view.isAttachedToWindow || tileWidth <= 0 || tileHeight <= 0) {
            fail("网页视图还没有显示出来，无法长截图")
            return
        }
        runJs(HIDE_JS) {
            // 悬浮元素隐藏后布局可能有细微变化，所以尺寸要在隐藏之后再量。
            runJs(MEASURE_JS) { value ->
                // 尺寸读不到说明页面还没准备好：先恢复页面再报错。
                if (!parseMetrics(value)) {
                    restoreThen { fail("无法读取网页尺寸，页面可能尚未加载完成") }
                    return@runJs
                }
                // 超出上限的页面拒绝整次截图，由用户决定是否换更短的页面。
                if (!plan()) {
                    val reason = planError
                    restoreThen { fail(reason) }
                    return@runJs
                }
                index = 0
                tiles.clear()
                captureNext()
            }
        }
    }

    /** 执行一段网页脚本并把返回值交给回调；超时或脚本异常时回调收到 null，保证只回调一次。 */
    private fun runJs(script: String, callback: (String?) -> Unit) {
        val done = AtomicBoolean(false)
        // 兜底：个别页面会拦住脚本回调，到时间照样往下走，避免整条链路卡住。
        mainHandler.postDelayed(
            { if (done.compareAndSet(false, true)) callback(null) },
            SCRIPT_TIMEOUT_MS,
        )
        try {
            view.evaluateJavascript(script) { value ->
                if (done.compareAndSet(false, true)) callback(value)
            }
        } catch (error: Exception) {
            // WebView 已销毁等情况会直接抛错，按“没有结果”处理。
            if (done.compareAndSet(false, true)) callback(null)
        }
    }

    /** 把测量脚本的返回值解析成页面尺寸；任何一项无效都返回 false。 */
    private fun parseMetrics(value: String?): Boolean {
        // 超时或脚本失败时没有返回值。
        if (value == null || value == "null") return false
        val parts = value.trim().trim('"').split(',')
        if (parts.size < 4) return false
        metrics.viewportWidth = parts[0].trim().toFloatOrNull()?.toInt() ?: return false
        metrics.viewportHeight = parts[1].trim().toFloatOrNull()?.toInt() ?: return false
        metrics.contentHeight = parts[2].trim().toFloatOrNull()?.toInt() ?: return false
        metrics.scrollY = parts[3].trim().toFloatOrNull()?.toInt() ?: 0
        // 视口或内容高度为 0 说明页面是空白，按无效处理。
        return metrics.viewportWidth > 0 && metrics.viewportHeight > 0 && metrics.contentHeight > 0
    }

    /** 规划分段：算出每段滚动位置并检查上限；超限时把原因写进 planError 并返回 false。 */
    private fun plan(): Boolean {
        scale =
            // 视口宽为 0 时无法换算，按 1:1 处理，后续由抓取结果决定成败。
            if (metrics.viewportWidth > 0) tileWidth.toFloat() / metrics.viewportWidth else 1f
        val maxScroll = max(0, metrics.contentHeight - metrics.viewportHeight)
        // 内容不足一屏时步长可能算成 0，这里保证至少前进 1 像素。
        val step = max(1, metrics.viewportHeight - OVERLAP_CSS)
        val list = ArrayList<Int>()
        var y = 0
        while (true) {
            list.add(y)
            // 已经排到页面最底部就结束；否则前进一段，最后一段必须正好停在底部。
            if (y >= maxScroll) break
            y = min(y + step, maxScroll)
            // 段数超限直接拒绝，避免悄悄只截一半。
            if (list.size > MAX_TILES) {
                planError = "网页太长，超出长截图上限（最多 $MAX_TILES 段）"
                return false
            }
        }
        // 先按“段数 × 整屏”粗估总像素，内存吃不消的页面提前拒绝。
        if (tileWidth.toLong() * tileHeight * list.size > MAX_PIXELS) {
            planError = "网页太长，生成长图会占用过多内存"
            return false
        }
        positions = list.toIntArray()
        return true
    }

    /** 抓下一段；全部抓完后恢复页面原状，再去后台拼图。 */
    private fun captureNext() {
        // 页面已关闭时静默停止。
        if (isCancelled()) return
        if (index >= positions.size) {
            restoreThen { stitch() }
            return
        }
        val target = positions[index]
        runJs("window.scrollTo(0, $target);") {
            // 滚动命令没有回调也要继续；等画面就绪后再截，避免截到旧画面。
            awaitVisual { grab(target) }
        }
    }

    /** 等网页把最新滚动位置画出来再继续；个别页面不通知时到时间也照常继续。 */
    private fun awaitVisual(then: () -> Unit) {
        val done = AtomicBoolean(false)
        // 应用最低支持 Android 7.0（API 24），这个接口从 API 23 起就有，不必再判版本。
        view.postVisualStateCallback(
            System.nanoTime(),
            object : WebView.VisualStateCallback() {
                override fun onComplete(requestId: Long) {
                    // 就绪通知表示下一次绘制已包含最新状态，抓取排到下一帧的动画回调里。
                    if (done.compareAndSet(false, true)) view.postOnAnimation { then() }
                }
            },
        )
        mainHandler.postDelayed(
            { if (done.compareAndSet(false, true)) then() },
            VISUAL_TIMEOUT_MS,
        )
    }

    /** 抓取当前视口：Android 8.0 起等窗口画出最新滚动位置后直接取窗口画面；更老的系统用软件绘制。 */
    private fun grab(target: Int) {
        // 抓取发生在异步回调里，动手前再看一眼页面是否还在。
        if (isCancelled()) return
        val bitmap =
            try {
                Bitmap.createBitmap(tileWidth, tileHeight, Bitmap.Config.ARGB_8888)
            } catch (error: OutOfMemoryError) {
                // 单段都分配不出来，继续下去只会更糟。
                failAfterRestore("内存不足，无法生成长截图")
                return
            }
        // Android 8.0 起才有取窗口画面的接口：先等两帧，再取图并核对画面是否已经滚动到位。
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            awaitFrames { captureWhenSettled(bitmap, target, 0) }
            return
        }
        // 更老的系统没有取窗口画面的接口，只能软件绘制。
        drawToBitmap(bitmap, target, "当前系统无法抓取网页画面")
    }

    /**
     * 连等两帧再继续：第一帧把网页的最新滚动位置合成到窗口上，第二帧才开始取图，
     * 避免取到滚动前的那一帧。
     */
    private fun awaitFrames(then: () -> Unit) {
        view.postOnAnimation { view.postOnAnimation { then() } }
    }

    /**
     * 退路：让 WebView 把内容软件绘制到位图里，画不出内容时按给定原因报错。
     * 实测这种方式只画得出初始可见区域附近的内容，所以只在取不了窗口画面时使用。
     */
    private fun drawToBitmap(bitmap: Bitmap, target: Int, failureReason: String) {
        var drawn = false
        try {
            view.draw(Canvas(bitmap))
            // 软件绘制不被支持时位图会保持全透明，用它判断这条路走不通。
            drawn = !isFullyTransparent(bitmap)
        } catch (error: Exception) {
            // 绘制抛错同样视为软件绘制不可用。
            drawn = false
        }
        if (drawn) {
            // 画出了内容：记下这一段，接着抓下一段。
            record(bitmap, target)
        } else {
            bitmap.recycle()
            failAfterRestore(failureReason)
        }
    }

    /** 抽样检查位图是否整张全透明：用于识别“软件绘制什么都没画出来”。 */
    private fun isFullyTransparent(bitmap: Bitmap): Boolean {
        // 每隔 24 像素取一个点，覆盖足够判断整张图，又不必逐像素扫描。
        val step = 24
        var y = 0
        while (y < bitmap.height) {
            var x = 0
            while (x < bitmap.width) {
                // 只要有一个不透明点，就说明画面画出来了。
                if (bitmap.getPixel(x, y) ushr 24 != 0) return false
                x += step
            }
            y += step
        }
        return true
    }

    /**
     * 取屏幕上实际显示的画面，取到后回调 true。Flutter 把网页内容合成进它自己的 SurfaceView
     * （FlutterSurfaceView），对整个窗口或网页的父容器取图都只会得到整张透明；所以按
     * 「承载全部画面的 SurfaceView → 网页所在的 SurfaceView → 整个窗口」的顺序逐个尝试。
     */
    private fun copySources(bitmap: Bitmap, onDone: (Boolean) -> Unit) {
        tryCopyFrom(0, listOf(backingSurfaceView(), enclosingSurfaceView()), bitmap, onDone)
    }

    /** 依次对候选 SurfaceView 取图；取不到或取到整张透明就试下一个，全部不行再对窗口取图。 */
    private fun tryCopyFrom(
        index: Int,
        sources: List<SurfaceView?>,
        bitmap: Bitmap,
        onDone: (Boolean) -> Unit,
    ) {
        // SurfaceView 都试过还不行，最后对整个窗口取图。
        if (index >= sources.size) {
            copyFromWindow(bitmap, onDone)
            return
        }
        val surface = sources[index]
        // 没有这一类图层就试下一个。
        if (surface == null) {
            tryCopyFrom(index + 1, sources, bitmap, onDone)
            return
        }
        val location = IntArray(2)
        val origin = IntArray(2)
        view.getLocationOnScreen(location)
        surface.getLocationOnScreen(origin)
        // PixelCopy 要的是相对该 SurfaceView 的区域，所以先换算过去。
        val rect =
            Rect(
                location[0] - origin[0],
                location[1] - origin[1],
                location[0] - origin[0] + tileWidth,
                location[1] - origin[1] + tileHeight,
            )
        PixelCopy.request(
            surface,
            rect,
            bitmap,
            { result ->
                // 系统报成功但整张透明，说明这个图层里没有网页画面，同样换下一个来源。
                onDone(result == PixelCopy.SUCCESS && !isFullyTransparent(bitmap))
            },
            mainHandler,
        )
    }

    /**
     * 找承载全部画面的 SurfaceView：从网页往上走，某一层祖先下若有「不在网页所在分支上的 SurfaceView」，
     * 它就是合成器自己的图层（Flutter 的 FlutterSurfaceView）；找不到返回 null。
     */
    private fun backingSurfaceView(): SurfaceView? {
        var current: View? = view
        while (current != null) {
            val parent = current.parent as? ViewGroup ?: return null
            // 同一层里的其它 SurfaceView 就是合成器的图层。
            for (i in 0 until parent.childCount) {
                val sibling = parent.getChildAt(i)
                if (sibling !== current && sibling is SurfaceView) return sibling
            }
            current = parent
        }
        return null
    }

    /** 从网页视图往上找最近的 SurfaceView；网页不在 SurfaceView 里时返回 null。 */
    private fun enclosingSurfaceView(): SurfaceView? {
        var current: View? = view
        while (current != null) {
            if (current is SurfaceView) return current
            current = current.parent as? View
        }
        return null
    }

    /** 退路之一：对整个窗口取图，区域是 WebView 在窗口里占的那一块；取到后回调 true。 */
    private fun copyFromWindow(bitmap: Bitmap, onDone: (Boolean) -> Unit) {
        val decor = activity.window.decorView
        val location = IntArray(2)
        val decorLocation = IntArray(2)
        view.getLocationOnScreen(location)
        decor.getLocationOnScreen(decorLocation)
        // PixelCopy 要的是相对窗口的区域，所以先换成窗口坐标。
        val rect =
            Rect(
                location[0] - decorLocation[0],
                location[1] - decorLocation[1],
                location[0] - decorLocation[0] + tileWidth,
                location[1] - decorLocation[1] + tileHeight,
            )
        PixelCopy.request(
            activity.window,
            rect,
            bitmap,
            { result ->
                // 同样把整张透明视为这个来源取不到画面。
                onDone(result == PixelCopy.SUCCESS && !isFullyTransparent(bitmap))
            },
            mainHandler,
        )
    }

    /**
     * 取图并确认画面确实已经滚动到目标位置，没到就再等一帧重取。
     *
     * 系统取图拿到的是「最近一次显示的画面」，刚滚动完时往往还是上一段，渲染慢的设备上更是如此，
     * 所以每段都要核对，不能取一次就算数。
     */
    private fun captureWhenSettled(bitmap: Bitmap, target: Int, attempt: Int) {
        // 抓取发生在异步回调里，动手前再看一眼页面是否还在。
        if (isCancelled()) {
            bitmap.recycle()
            return
        }
        copySources(bitmap) { copied ->
            // 所有来源都取不到画面：退回软件绘制，由它决定记录还是报错。
            if (!copied) {
                drawToBitmap(bitmap, target, "抓取网页画面失败（系统拒绝取图）")
                return@copySources
            }
            // 等待次数用完就不再等：个别页面一直在变，不能无限卡住。
            if (attempt >= MAX_SETTLE_ATTEMPTS || isSettled(bitmap, target)) {
                record(bitmap, target)
            } else {
                // 画面还是滚动前的：请网页重绘一次，再等两帧后重取；渲染慢的设备出一帧往往要几十毫秒。
                view.postInvalidate()
                awaitFrames { captureWhenSettled(bitmap, target, attempt + 1) }
            }
        }
    }

    /**
     * 判断新取到的一段是否已经是滚动后的画面。
     *
     * 它顶部与上一段底部重叠的那部分应当和上一段一致；页面有动画或延迟加载时重叠区会对不上，
     * 这时改看「和上一段整体差别够大」——没滚动到的画面除了动画几乎和上一段一样。
     * 第一段没有对比对象，按已就绪处理（开始采集前的两次脚本调用已经留足了显示时间）。
     */
    private fun isSettled(bitmap: Bitmap, target: Int): Boolean {
        val previous = tiles.lastOrNull() ?: return true
        val thisTop = (target * scale).roundToInt()
        val overlap = min(tileHeight, previous.top + tileHeight - thisTop)
        // 重叠区够大才比：至少九成采样点颜色一致才算滚动到位。
        if (overlap >= SETTLE_MIN_OVERLAP &&
            differFraction(previous.bitmap, tileHeight - overlap, bitmap, 0, overlap) <= 0.1
        ) {
            return true
        }
        // 重叠区对不上：整段和上一段差别超过两成，说明确实换了画面。
        return differFraction(previous.bitmap, 0, bitmap, 0, tileHeight) >= 0.2
    }

    /** 抽样比较两张位图里等大的两条横向区域，返回颜色明显不同的采样点占比（0~1）。 */
    private fun differFraction(
        first: Bitmap,
        firstTop: Int,
        second: Bitmap,
        secondTop: Int,
        rows: Int,
    ): Double {
        var total = 0
        var different = 0
        var y = 0
        while (y < rows) {
            var x = 0
            while (x < tileWidth) {
                total++
                // 任一颜色通道相差超过容差才算不同，抗锯齿带来的细微差别不算。
                val a = first.getPixel(x, firstTop + y)
                val b = second.getPixel(x, secondTop + y)
                if (Math.abs(Color.red(a) - Color.red(b)) > SETTLE_COLOR_TOLERANCE ||
                    Math.abs(Color.green(a) - Color.green(b)) > SETTLE_COLOR_TOLERANCE ||
                    Math.abs(Color.blue(a) - Color.blue(b)) > SETTLE_COLOR_TOLERANCE
                ) {
                    different++
                }
                x += SETTLE_SAMPLE_STEP
            }
            y += SETTLE_SAMPLE_STEP
        }
        // 没有采样点时当作没有差别。
        return if (total == 0) 0.0 else different.toDouble() / total
    }

    /** 记录抓到的一段并继续下一段；段的纵坐标按滚动位置换算成物理像素。 */
    private fun record(bitmap: Bitmap, target: Int) {
        tiles.add(Tile((target * scale).roundToInt(), bitmap))
        index++
        captureNext()
    }

    /** 恢复被隐藏的元素和原滚动位置，然后执行下一步；恢复脚本没有回调也照样继续。 */
    private fun restoreThen(next: () -> Unit) {
        runJs(RESTORE_JS) {
            runJs("window.scrollTo(0, ${metrics.scrollY});") { next() }
        }
    }

    /** 截图过程中途失败：先恢复页面，再把原因交给用户。 */
    private fun failAfterRestore(reason: String) {
        restoreThen { fail(reason) }
    }

    /** 在后台线程拼接全部分段并压缩成 PNG，结果回主线程交付。 */
    private fun stitch() {
        executor.execute {
            try {
                val png = stitchAndCompress()
                mainHandler.post { deliver { onSuccess?.invoke(png) } }
            } catch (error: OutOfMemoryError) {
                mainHandler.post { fail("内存不足，无法生成长截图") }
            } catch (error: Exception) {
                mainHandler.post { fail("拼接长图失败：${error.message}") }
            } finally {
                // 无论成败，分段位图和后台线程都不再需要。
                recycleTiles()
                executor.shutdown()
            }
        }
    }

    /** 把分段按纵坐标拼成一张长图并压成 PNG；只画每段未被前一段覆盖的部分，避免内容重复。 */
    private fun stitchAndCompress(): ByteArray {
        val last = tiles.last()
        // 长图高度：最后一段的底边就是页面底边；内容不足一屏时按内容高度裁掉下方空白。
        val contentHeight = (metrics.contentHeight * scale).roundToInt()
        val totalHeight = min(last.top + tileHeight, contentHeight).coerceAtLeast(1)
        val output = Bitmap.createBitmap(tileWidth, totalHeight, Bitmap.Config.ARGB_8888)
        try {
            val canvas = Canvas(output)
            var written = 0
            for (tile in tiles) {
                // 段与段之间有重叠：跳过已经被前一段画过的行。
                val sourceTop = max(0, written - tile.top)
                val rows = min(tile.bitmap.height - sourceTop, totalHeight - written)
                if (rows <= 0) continue
                canvas.drawBitmap(
                    tile.bitmap,
                    Rect(0, sourceTop, tile.bitmap.width, sourceTop + rows),
                    Rect(0, written, tileWidth, written + rows),
                    null,
                )
                written += rows
            }
            val stream = ByteArrayOutputStream()
            output.compress(Bitmap.CompressFormat.PNG, 100, stream)
            return stream.toByteArray()
        } finally {
            output.recycle()
        }
    }

    /** 页面已关闭或结果已交付时返回 true，并顺手释放资源。 */
    private fun isCancelled(): Boolean {
        if (delivered.get() || activity.isFinishing || activity.isDestroyed) {
            // 不再回调用户：窗口都没了，回调也没有意义。
            delivered.set(true)
            recycleTiles()
            executor.shutdown()
            return true
        }
        return false
    }

    /** 释放全部分段位图。 */
    private fun recycleTiles() {
        for (tile in tiles) tile.bitmap.recycle()
        tiles.clear()
    }

    /** 保证成功、失败只交付一次。 */
    private fun deliver(action: () -> Unit) {
        if (delivered.compareAndSet(false, true)) action()
    }

    /** 统一的失败出口：回到主线程、释放资源后把中文原因交给用户，只回一次。 */
    private fun fail(reason: String) {
        mainHandler.post {
            recycleTiles()
            executor.shutdown()
            deliver { onError?.invoke(reason) }
        }
    }
}
