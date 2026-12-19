// 职责：定位现有 Flutter SDK，声明 Android 构建插件及应用模块；入口由 Gradle 读取。
// 取舍：只补齐本机 Flutter 3.50 的 AGP/Kotlin 最低兼容版本，不跳过检查或变更 SDK/NDK/包名。

// ---------------- 插件解析：沿用工程现有仓库与 Flutter 复合构建 ----------------
pluginManagement {
    val flutterSdkPath =
        run {
            val properties = java.util.Properties()
            file("local.properties").inputStream().use { properties.load(it) }
            val flutterSdkPath = properties.getProperty("flutter.sdk")
            require(flutterSdkPath != null) { "flutter.sdk not set in local.properties" }
            flutterSdkPath
        }

    includeBuild("$flutterSdkPath/packages/flutter_tools/gradle")

    repositories {
        google()
        mavenCentral()
        gradlePluginPortal()
    }
}

plugins {
    id("dev.flutter.flutter-plugin-loader") version "1.0.0"
    // 按当前Flutter提示协调升级已发布的稳定版本，保留原SDK/NDK与包名。
    id("com.android.application") version "9.3.1" apply false
    id("org.jetbrains.kotlin.android") version "2.4.20" apply false
}

include(":app")
