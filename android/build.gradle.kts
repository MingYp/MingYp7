// 职责：配置 Android 子项目仓库、统一构建产物目录与 JNI 原生依赖的 NDK。
// 对外入口：Gradle 根构建脚本；应用自己的版本/签名仍由 app 配置负责。
// 取舍：JNI 插件原本单独跟随 Flutter 默认 NDK，项目层覆盖为已确认的 r30，
//       不修改 Pub 缓存源码，也不改变其它插件的 SDK、Kotlin 或普通业务。

// ---------------- 依赖仓库 ----------------
allprojects {
    repositories {
        google()
        mavenCentral()
        // 本地 OCR 用的 Tesseract4Android 只在 jitpack 上发布；仓库按 group 限定，
        // 避免让其它依赖去 jitpack 找包。
        maven {
            url = uri("https://jitpack.io")
            content {
                includeGroup("cz.adaptech.tesseract4android")
            }
        }
    }
}

// ---------------- 产物目录 ----------------
// 沿用 Flutter 根 build 目录，保持安装包和各插件产物的既有定位。
val newBuildDir: Directory =
    rootProject.layout.buildDirectory
        .dir("../../build")
        .get()
rootProject.layout.buildDirectory.value(newBuildDir)

subprojects {
    val newSubprojectBuildDir: Directory = newBuildDir.dir(project.name)
    project.layout.buildDirectory.value(newSubprojectBuildDir)
}

// ---------------- 原生依赖工具链 ----------------
subprojects {
    if (project.name == "jni") {
        // 在插件脚本填入 flutter.ndkVersion 之后、AGP 建立变体之前覆盖，避免重新下载旧 NDK。
        project.afterEvaluate {
            if (project.plugins.hasPlugin("com.android.library")) {
                project.extensions.configure<com.android.build.gradle.LibraryExtension> {
                    ndkVersion = "30.0.16248370"
                }
            }
        }
    }
}
subprojects {
    // Flutter 插件依赖应用项目的扩展配置，仍保持应用先完成求值的原有顺序。
    project.evaluationDependsOn(":app")
}

// ---------------- 构建清理入口 ----------------
// 仅注册用户显式调用的 clean；正常编译不清理应用或用户书籍数据。
tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}
