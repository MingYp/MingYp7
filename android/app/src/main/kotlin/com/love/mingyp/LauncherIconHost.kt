/*
 * 职责：桌面入口的唯一事实来源之一。切换内置图标对应的 activity-alias、生成并申请自定义快捷方式、
 *       处理导入的图片，并在固定成功、回到前台、开机和应用更新后让桌面与保存的设置重新一致。
 * 对外入口：LauncherIconHost 的 status / showOnlyAlias / requestCustom / importImage / clearImage /
 *           previewPng / saveIntent / reconcile / reconcileAsync，供平台插件和广播接收器调用；
 *           除 previewPng 外都需要后台线程。
 * 取舍：不持有 Flutter 引擎，也不读取任何工具数据。除系统状态（组件启用状态、快捷方式）之外，
 *       只留一份极小的原生偏好（内置图标选了哪套、是否自定义），给没有 Dart 引擎的广播接收器做自检。
 *       桌面上始终只留一个入口：自定义快捷方式确实固定在桌面之后，才隐藏内置图标；
 *       快捷方式被用户删掉后，下一次自检（回到前台、开机、应用更新）会把内置图标放回来，
 *       保证应用不会从此找不到。
 */
package com.love.mingyp

import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ShortcutInfo
import android.content.pm.ShortcutManager
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.drawable.Icon
import android.media.ExifInterface
import android.os.Build
import android.util.Log
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileOutputStream
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import kotlin.math.max

object LauncherIconHost {
    // ---------------- 固定身份 ----------------

    /** 自定义快捷方式的 ID；同名只会有一个，重复申请时优先原地更新。 */
    const val SHORTCUT_ID = "mingyp_launcher"

    /** 第一套内置图标：清单里默认启用的那个入口，也是任何异常情况下的兜底。 */
    const val DEFAULT_ICON = "dots"

    /** 与 Dart 枚举 ToolboxLauncherIcon 一一对应、顺序一致；不在表内的图标名一律拒绝。 */
    val BUILTIN_ICONS = listOf("dots", "dots_dark", "dots_light", "mono", "mono_dark", "ring", "grid", "lines")

    private const val ALIAS_PREFIX = "com.love.mingyp.launcher."
    private const val PREFS = "launcher_icon"
    private const val DIR = "launcher"
    private const val IMAGE_FILE = "custom_source.png"

    // 自适应图标画布 108dp、可见区 72dp，安全区是直径 66dp 的圆；这里按 4 倍像素出图，各密度桌面都够用。
    private const val CANVAS_PX = 432
    // 安全区圆的内接正方形边长（264 / √2）：方图缩到这里面，连圆形桌面也裁不到四个角。
    private const val SAFE_SQUARE_PX = 186
    private const val PREVIEW_PX = 216
    private const val SOURCE_PX = 648
    private const val MAX_DECODE_PX = 2600

    private const val TAG = "MingYpLauncher"

    // 改桌面入口的操作全部排到这一条线程上：用户切换、固定成功的回调与回到前台的自检不会同时改组件状态。
    private val executor: ExecutorService = Executors.newSingleThreadExecutor { runnable ->
        Thread(runnable, "MingYpLauncherIcon")
    }

    /** 把一段会改动桌面入口的工作排到工作线程并等待结果，供平台通道调用（通道本身已在后台线程）。 */
    fun <T> serialized(block: () -> T): T = executor.submit<T> { block() }.get()

    /** 应用默认名称，取自清单，不在代码里重复写死。 */
    fun defaultName(context: Context): String =
        context.packageManager.getApplicationLabel(context.applicationInfo).toString()

    // ---------------- 已保存的选择 ----------------

    private fun prefs(context: Context) = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    /** 是否处于「自定义」模式：桌面入口应是快捷方式而不是内置图标。 */
    fun isCustom(context: Context): Boolean = prefs(context).getString("mode", "builtin") == "custom"

    /** 选中的内置图标；记录缺失或不合法时回落到第一套。 */
    fun builtinId(context: Context): String =
        prefs(context).getString("builtin", DEFAULT_ICON)?.takeIf { it in BUILTIN_ICONS } ?: DEFAULT_ICON

    /** 由 Dart 在设置保存后调用：把设置值抄一份到原生偏好，广播接收器没有 Dart 引擎也能照着自检。 */
    fun saveIntent(context: Context, icon: String, custom: Boolean) {
        prefs(context).edit()
            .putString("mode", if (custom) "custom" else "builtin")
            .putString("builtin", icon.takeIf { it in BUILTIN_ICONS } ?: DEFAULT_ICON)
            .apply()
    }

    // ---------------- 内置图标：activity-alias ----------------

    private fun alias(context: Context, iconId: String) = ComponentName(context, ALIAS_PREFIX + iconId)

    private fun iconResource(context: Context, iconId: String): Int =
        context.resources.getIdentifier("ic_launcher_$iconId", "mipmap", context.packageName)

    /** 某个内置入口此刻是否出现在桌面上。从未改动过的组件取清单默认值：清单里只有第一套图标默认启用。 */
    private fun isShown(manager: PackageManager, component: ComponentName, id: String): Boolean =
        when (manager.getComponentEnabledSetting(component)) {
            PackageManager.COMPONENT_ENABLED_STATE_DEFAULT -> id == DEFAULT_ICON
            PackageManager.COMPONENT_ENABLED_STATE_ENABLED -> true
            else -> false
        }

    /** 目标状态与现状不同才写系统设置，避免每次同步都触发一轮桌面刷新。绝不杀进程：用户可能正开着某个工具。 */
    private fun setAlias(manager: PackageManager, component: ComponentName, id: String, shown: Boolean) {
        if (isShown(manager, component, id) == shown) return
        manager.setComponentEnabledSetting(
            component,
            if (shown) PackageManager.COMPONENT_ENABLED_STATE_ENABLED else PackageManager.COMPONENT_ENABLED_STATE_DISABLED,
            PackageManager.DONT_KILL_APP,
        )
    }

    /**
     * 让内置入口进入指定状态：只启用 iconId 这一套，或传 null 表示全部隐藏。
     * 先启用目标入口、再停用其它入口：切换图标时中途出错最多是多显示一个入口，不会一个入口都没有。
     * 全部隐藏只在自定义快捷方式已经固定在桌面之后调用，由 reconcile 统一判断。
     */
    fun showOnlyAlias(context: Context, iconId: String?) {
        require(iconId == null || iconId in BUILTIN_ICONS) { "未知的内置图标：$iconId" }
        val manager = context.packageManager
        if (iconId != null) setAlias(manager, alias(context, iconId), iconId, true)
        for (id in BUILTIN_ICONS) {
            if (id != iconId) setAlias(manager, alias(context, id), id, false)
        }
    }

    // ---------------- 自定义快捷方式 ----------------

    private fun shortcuts(context: Context): ShortcutManager? =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) context.getSystemService(ShortcutManager::class.java) else null

    /** 当前桌面是否支持把快捷方式固定到主屏幕。Android 8.0 以下没有这个机制。 */
    fun pinSupported(context: Context): Boolean =
        shortcuts(context)?.isRequestPinShortcutSupported == true

    /** 本应用的自定义快捷方式此刻是否真的在桌面上。 */
    fun pinned(context: Context): Boolean =
        shortcuts(context)?.pinnedShortcuts?.any { it.id == SHORTCUT_ID } == true

    /** 桌面上那个自定义快捷方式当前显示的名称；不在桌面上时为 null。 */
    fun pinnedLabel(context: Context): String? =
        shortcuts(context)?.pinnedShortcuts?.firstOrNull { it.id == SHORTCUT_ID }?.shortLabel?.toString()

    private fun imageFile(context: Context): File = File(context.filesDir, "$DIR/$IMAGE_FILE")

    private fun clippedName(context: Context, name: String): String {
        // 系统对快捷方式的短名称上限是 10 个字符，超出会被直接拒绝；这里先截断，保证一定能建出来。
        val trimmed = name.trim().take(10)
        return trimmed.ifEmpty { defaultName(context) }
    }

    /** 把导入的正方形原图按摆放方式画成一张完整的自适应图标画布。 */
    private fun composeIcon(source: Bitmap, fit: String, background: Int): Bitmap {
        val canvas = Bitmap.createBitmap(CANVAS_PX, CANVAS_PX, Bitmap.Config.ARGB_8888)
        val painter = Canvas(canvas)
        painter.drawColor(background)
        // 「完整显示」时把图缩到安全区的内接正方形，任何桌面形状（包括圆形）都不会裁到内容；
        // 「裁切铺满」则铺满整个画布，桌面只露出中间约三分之二。
        val side = if (fit == "contain") SAFE_SQUARE_PX else CANVAS_PX
        val scaled = Bitmap.createScaledBitmap(source, side, side, true)
        val paint = Paint(Paint.FILTER_BITMAP_FLAG or Paint.ANTI_ALIAS_FLAG)
        painter.drawBitmap(scaled, ((CANVAS_PX - side) / 2).toFloat(), ((CANVAS_PX - side) / 2).toFloat(), paint)
        return canvas
    }

    /**
     * 申请把自定义名称和图标作为一个快捷方式放到桌面；成功后桌面上只留这一个入口。
     * 返回 "updated"：桌面上已有同一个快捷方式并原地更新成功；
     *      "requested"：系统确认框已弹出；"unsupported"：当前桌面不支持，或系统拒绝了这次请求。
     * fallbackIcon 是没有导入图片时沿用的那套内置图标，由 Dart 按已保存的设置传入。
     */
    fun requestCustom(context: Context, name: String, fit: String, background: Int, fallbackIcon: String): String {
        val manager = shortcuts(context)
        if (manager == null || !manager.isRequestPinShortcutSupported) return "unsupported"
        require(fallbackIcon in BUILTIN_ICONS) { "未知的内置图标：$fallbackIcon" }
        val label = clippedName(context, name)
        val sourceFile = imageFile(context)
        val icon = if (sourceFile.isFile) {
            val source = BitmapFactory.decodeFile(sourceFile.absolutePath)
                ?: return "unsupported"
            Icon.createWithAdaptiveBitmap(composeIcon(source, fit, background))
        } else {
            // 没有换图时，快捷方式沿用选中的内置图标，这样「只改名」也能保持原图标的样子。
            Icon.createWithResource(context, iconResource(context, fallbackIcon))
        }
        // 快捷方式先落到一个透明的跳转页：系统启动快捷方式时会附带清空目标任务，直接指向主页面会把
        // 用户正在看的页面清掉；跳转页用自己的临时任务接住这一下，再把主页面的原任务带回前台。
        val launch = Intent(context, LauncherShortcutActivity::class.java).setAction(Intent.ACTION_MAIN)
        val info = ShortcutInfo.Builder(context, SHORTCUT_ID)
            .setShortLabel(label)
            .setLongLabel(label)
            .setIcon(icon)
            .setActivity(ComponentName(context, MainActivity::class.java))
            .setIntent(launch)
            .build()
        saveIntent(context, fallbackIcon, custom = true)
        // 已经固定过时先尝试原地更新：名称或图标能直接改掉就不必再弹一次确认、桌面也不会多出一个旧的。
        if (pinned(context)) {
            val updated = try {
                manager.updateShortcuts(listOf(info))
            } catch (_: IllegalArgumentException) {
                false
            }
            if (updated) {
                reconcile(context)
                return "updated"
            }
        }
        // 只有前台窗口才能发起确认；被系统拒绝时如实返回，由界面提示稍后重试。
        // 用户点「添加」后系统回发广播，接收器届时才隐藏内置图标——提前隐藏的话，用户取消就没有入口了。
        val accepted = try {
            manager.requestPinShortcut(info, pinnedCallback(context).intentSender)
        } catch (_: IllegalStateException) {
            false
        }
        return if (accepted) "requested" else "unsupported"
    }

    /** 固定成功后系统回发的广播；不能省略，否则应用无从得知用户到底点没点「添加」。 */
    private fun pinnedCallback(context: Context): android.app.PendingIntent {
        val intent = Intent(context, LauncherIconReceiver::class.java).setAction(LauncherIconReceiver.ACTION_PINNED)
        return android.app.PendingIntent.getBroadcast(
            context,
            0,
            intent,
            android.app.PendingIntent.FLAG_IMMUTABLE or android.app.PendingIntent.FLAG_UPDATE_CURRENT,
        )
    }

    // ---------------- 自检：桌面与设置重新一致 ----------------

    /**
     * 让桌面入口与保存的设置一致，任何时刻桌面上都只留一个入口。
     * 自定义模式下快捷方式确实在桌面：隐藏全部内置图标；
     * 其余情况——内置模式，或自定义但快捷方式已被用户删掉、还没来得及添加——都显示选中的内置图标，
     * 保证应用始终能从桌面打开。
     */
    fun reconcile(context: Context) {
        val hidden = isCustom(context) && pinned(context)
        showOnlyAlias(context, if (hidden) null else builtinId(context))
    }

    /** 在后台线程做一次自检，不等待结果：供主页面回到前台和广播接收器调用，不拖慢界面、不占主线程。 */
    fun reconcileAsync(context: Context) {
        val app = context.applicationContext
        executor.execute {
            try {
                reconcile(app)
            } catch (error: Exception) {
                // 自检失败不影响使用工具：下次回到前台、开机或更新时还会再做一次。
                Log.w(TAG, "核对桌面入口失败：${error.message}")
            }
        }
    }

    /** 给界面看的实况。 */
    fun status(context: Context): Map<String, Any?> = mapOf(
        "pinSupported" to pinSupported(context),
        "pinned" to pinned(context),
        "label" to pinnedLabel(context),
        "defaultName" to defaultName(context),
    )

    // ---------------- 导入图片 ----------------

    /** 解码用户选的图并从正中裁成正方形；自动按拍摄方向摆正，不用用户先去旋转照片。 */
    private fun decodeSquare(path: String): Bitmap {
        val file = File(path)
        require(file.isFile && file.canRead()) { "图片无法读取，请换一张试试" }
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeFile(path, bounds)
        require(bounds.outWidth > 0 && bounds.outHeight > 0) { "这不是可识别的图片" }
        val sample = max(1, max(bounds.outWidth, bounds.outHeight) / MAX_DECODE_PX)
        val decoded = BitmapFactory.decodeFile(path, BitmapFactory.Options().apply { inSampleSize = sample })
            ?: throw IllegalArgumentException("图片无法读取，请换一张试试")
        // Android 9 起系统解码器会自己按 EXIF 方向摆正；更早的系统要读出角度手动转一次。
        val upright = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) decoded else {
            val degrees = when (ExifInterface(path).getAttributeInt(ExifInterface.TAG_ORIENTATION, ExifInterface.ORIENTATION_NORMAL)) {
                ExifInterface.ORIENTATION_ROTATE_90 -> 90f
                ExifInterface.ORIENTATION_ROTATE_180 -> 180f
                ExifInterface.ORIENTATION_ROTATE_270 -> 270f
                else -> 0f
            }
            if (degrees == 0f) decoded else {
                val turned = Bitmap.createBitmap(decoded, 0, 0, decoded.width, decoded.height, android.graphics.Matrix().apply { postRotate(degrees) }, true)
                if (turned !== decoded) decoded.recycle()
                turned
            }
        }
        val side = minOf(upright.width, upright.height)
        val left = (upright.width - side) / 2
        val top = (upright.height - side) / 2
        val square = Bitmap.createBitmap(upright, left, top, side, side)
        if (square !== upright) upright.recycle()
        val scaled = Bitmap.createScaledBitmap(square, SOURCE_PX, SOURCE_PX, true)
        if (scaled !== square) square.recycle()
        return scaled
    }

    /** 保存导入的图片并返回预览小图；预览给界面用，原图留给生成图标用。 */
    fun importImage(context: Context, path: String): ByteArray {
        val source = decodeSquare(path)
        val target = imageFile(context)
        target.parentFile?.mkdirs()
        FileOutputStream(target).use { source.compress(Bitmap.CompressFormat.PNG, 100, it) }
        val preview = previewPng(source)
        source.recycle()
        return preview
    }

    /** 读取已保存图片的预览；没有图片时返回 null。 */
    fun previewPng(context: Context): ByteArray? {
        val file = imageFile(context)
        if (!file.isFile) return null
        val source = BitmapFactory.decodeFile(file.absolutePath) ?: return null
        val bytes = previewPng(source)
        source.recycle()
        return bytes
    }

    private fun previewPng(source: Bitmap): ByteArray {
        val small = Bitmap.createScaledBitmap(source, PREVIEW_PX, PREVIEW_PX, true)
        val out = ByteArrayOutputStream()
        small.compress(Bitmap.CompressFormat.PNG, 100, out)
        if (small !== source) small.recycle()
        return out.toByteArray()
    }

    /** 删除导入的图片。之后新生成的自定义快捷方式会改用选中的内置图标。 */
    fun clearImage(context: Context) {
        imageFile(context).delete()
    }
}
