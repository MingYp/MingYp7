// 职责：配置 Android 应用的 SDK/NDK、编译目标、签名和核心库脱糖；由 Gradle 构建入口读取。
// 取舍：按用户要求固定本机已安装的 NDK 30，不再随 Flutter 默认 NDK 变化；其他版本与签名保持原样。

// ---------------- 构建插件 ----------------
plugins {
    id("com.android.application")
    // Flutter 插件放在 Android 插件之后，让其读取已建立的 Android 构建模型。
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "com.love.mingyp"
    compileSdk = 37
    // 官方平台采用37.0目标名，显式minor=0避免仅整数37找不到已安装的平台；API级别不降低。
    compileSdkMinor = 0
    // 显式使用已安装的 r30，避免升级 Flutter 后默认 NDK 改变或退回 r28。
    ndkVersion = "30.0.16248370"

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
        // flutter_local_notifications 要求开启核心库脱糖（desugaring）：
        // 插件在 Android 8 以下兼容层用到了 java.time 等 API。
        // 没有这一项 + 下面的 desugar 依赖，运行时/构建期会直接报错。
        isCoreLibraryDesugaringEnabled = true
    }

    // 音乐非 MP3 转 MP3 转码所需的内置 LAME 编码器；保持上方 ndkVersion 不变，不限制原有 abiFilters。
    externalNativeBuild {
        cmake {
            path = file("src/main/cpp/CMakeLists.txt")
            version = "3.22.1"
        }
    }

    defaultConfig {
        // 保持原包名，确保安装升级仍识别为同一应用，不影响已有数据。
        applicationId = "com.love.mingyp"
        // 最低系统版本仍跟随 Flutter，目标 API 保持项目原有配置，本次不扩大 NDK 之外的改动。
        minSdk = flutter.minSdkVersion
        targetSdk = 37
        // 版本仍由 Flutter 项目配置提供，不因切换 NDK 擅自改变应用版本。
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    buildTypes {
        release {
            // 沿用原有调试签名设置；正式签名不属于本次 NDK 调整，不替用户选择。
            signingConfig = signingConfigs.getByName("debug")
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}

// 脱糖库依赖：配合上方 isCoreLibraryDesugaringEnabled（flutter_local_notifications 必需）。
dependencies {
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.5")
    // 屏蔽元素需要在页面脚本运行前注入：WebViewCompat 提供文档开始注入的稳定接口，
    // 否则 closed shadow root 一旦创建就无法进入。版本与 WebView 插件自带的一致。
    implementation("androidx.webkit:webkit:1.15.0")
    // 本地 OCR 引擎：截图识别记账与图片文字识别共用同一套识别能力，
    // 全部在设备上完成，图片与文字都不上传任何服务器。
    implementation("cz.adaptech.tesseract4android:tesseract4android:4.8.0")
}
