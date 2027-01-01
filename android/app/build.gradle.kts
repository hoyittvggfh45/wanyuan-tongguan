import java.io.DataInputStream
import java.io.IOException
import java.util.Properties

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
    id("com.chaquo.python")
}

chaquopy {
    defaultConfig {
        version = "3.11"
        // 宿主机要有一个 3.11 解释器来做 pip 解析（chaquopy 只认真实 3.11，
        // 系统 python 是 3.12 时不指定就会报 "Couldn't find Python 3.11"）。
        // 本机/CI 都通过环境变量 CHARCODE... 见 build-local.sh。
        providers.environmentVariable("CHAQUOPY_BUILD_PYTHON").orNull
            ?.let { buildPython(it) }
        pip {
            install("requests")
            install("pycryptodome")
            install("beautifulsoup4")
            install("lxml")
            install("pyquery")
            install("cloudscraper")
            install("websocket-client")
            install("httpx")
            // 2026-12-18 用户令集成常用依赖：站点 py 统计实耗
            // requests/Crypto 已随包，以下给外部导入站储备
            // （纯 Python/chaquopy 有轮子的才加，整包生效）。
            install("pyyaml")
            install("pillow")
            install("tldextract")
            install("w3lib")
            install("parsel")
            install("fake-useragent")
            install("rsa")
            // 注：2026-12-06 用户令，tdtg（TG短剧）整套下线——随包的
            // libtdjson / libmihomo 和内置离线依赖都已移除，这里不需要
            // telethon，别再加回来。
        }
    }
}

// Release signing material is deliberately optional: without it the release
// build still succeeds but produces an UNSIGNED package, so the task stays
// usable for someone who only wants to inspect the build. What must never
// happen is a release silently signed with the public debug key, so the
// expected certificate is pinned in CI as RELEASE_SIGNER_SHA256 instead.
//
// Local builds read android/keystore.properties, which is git-ignored and kept
// outside version control. CI supplies the same four values as environment
// variables. See docs/release-signing.md.
val keystoreProperties = Properties().apply {
    val file = rootProject.file("keystore.properties")
    if (file.isFile) file.inputStream().use { load(it) }
}

fun signingValue(key: String, vararg environmentNames: String): String? =
    keystoreProperties.getProperty(key)?.takeIf { it.isNotBlank() }
        ?: environmentNames.firstNotNullOfOrNull { name ->
            System.getenv(name)?.takeIf { it.isNotBlank() }
        }

val releaseStoreFile = signingValue("storeFile", "RELEASE_KEYSTORE_FILE")
val releaseStorePassword = signingValue("storePassword", "RELEASE_STORE_PASSWORD")
val releaseKeyAlias = signingValue("keyAlias", "RELEASE_KEY_ALIAS")
val releaseKeyPassword = signingValue("keyPassword", "RELEASE_KEY_PASSWORD")
val hasReleaseSigning = listOf(
    releaseStoreFile,
    releaseStorePassword,
    releaseKeyAlias,
    releaseKeyPassword,
).all { it != null }

android {
    namespace = "com.hongmeng.fanqie"
    compileSdk = flutter.compileSdkVersion
    // Compile the in-repository crypto core with the NDK's 16 KiB support.
    ndkVersion = "28.2.13676358"

    // bytevc2 转码验证批（43 轮）：转码器 libbvc2transcode.so 是改名的可执行
    // 文件，靠直接 exec 运行，必须让安装期把全部原生库解包落盘到
    // nativeLibraryDir，否则 APK 内映射形态没有可执行文件。副作用是全包
    // 原生库都改压缩存储+安装后解包，回归面见 BYTEVC2_REPORT.md。
    packaging {
        jniLibs {
            useLegacyPackaging = true
        }
    }

    // 包内站点库是 .sql.gz：aapt/AGP 默认会把 .gz 资源就地解压成 .sql
    // （45MB），而 App 读的是 .gz 资产，解压后站点库读不到、站点列表
    // 只剩名字、点站打不开。这里钉住 gz 不进解压流程。
    androidResources {
        noCompress.add("gz")
    }

    externalNativeBuild {
        cmake {
            path = file("../../native/CMakeLists.txt")
            version = "3.22.1"
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    // 热补丁 dex 源码同源进整包（2026-12-23 VPM 音乐模块宿主）：
    // android/hotpatch-dex/src 的 Entry / VpmModuleHost /
    // com.fongmi.vodplus.module 接口既编热补丁 dex（151-154
    // 不用整包适配 MusicBox），也编进 APK。整包后补丁 dex 的
    // 同名类被包内版遮蔽（DexClassLoader parent-first），行为
    // 一致；VpmModuleHost 由 MainActivity 注册、Entry 加载时
    // 再注册一份，channel handler 后者覆盖、view factory 先者
    // 生效，两份靠静态共享状态互通（见 VpmModuleHost 类注释）。
    sourceSets {
        getByName("main") {
            java.srcDirs("src/main/java", "../hotpatch-dex/src")
        }
    }

    defaultConfig {
        // 测试版身份（2026-12-15 用户令整树覆盖）：HMYS_TEST=1 时
        // 独立包名 com.hongmeng.yingshi + 应用名「鸿蒙影视」免鉴权
        // 共存；不带此变量正式版包名 com.hongmeng.shijie + 应用名
        // 「鸿蒙视界」不变（覆盖装数据不丢），界面功能与测试版全同、
        // 鉴权保留（Dart 侧 kHmysUi/kHmysTest 拆分，见 app_variant）。
        val hmysTest = System.getenv("HMYS_TEST") == "1"
        applicationId = if (hmysTest) "com.hongmeng.yingshi" else "com.hongmeng.shijie.stable"
        manifestPlaceholders["appLabel"] = if (hmysTest) "鸿蒙影视" else "鸿蒙视界·稳定版"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        // Single architecture: this product ships arm64-v8a only.
        // Chaquopy (on-device Python host) requires ndk.abiFilters at
        // configuration time, and AGP rejects abiFilters whenever splits
        // are set -- so this build does NOT use --split-per-abi. Do not
        // re-add --split-per-abi without removing abiFilters first, and
        // do not remove abiFilters while Chaquopy is applied: either
        // change breaks configuration. A plain fat `flutter build apk`
        // would include an x86_64 slice with no Rust backend; the
        // --target-platform flag in CI keeps the build to arm64, and
        // scripts/verify_android_apk.py --abi rejects any unexpected
        // ABI in the APK.
        // 鸿蒙番茄（2026-12-04 接手定版）：只出 arm64-v8a 64 位单架构包。
        // 此前两档通吃（arm64 + armeabi-v7a）在 CI 的 1.5G Gradle 堆下
        // packageRelease / mergeReleaseNativeDebugMetadata 必 OOM，
        // v2026.12.20 / v2026.12.21 构建皆死于此、发布页从未出包。
        // flutter build 的 --target-platform 和校验脚本的 --abi 必须与
        // 这份列表一致（workflow android-apk.yml 同步对齐）。
        ndk {
            abiFilters.clear()
            abiFilters += listOf("arm64-v8a")
        }
        externalNativeBuild {
            cmake {
                // shortplay_tempo 是 issue #129 的 WSOLA 时伸缩库，必须一起打包；
                // 漏在这里 Gradle 不会编译它，运行期 System.loadLibrary 会抛
                // UnsatisfiedLinkError。huoyi_quickjs 同理：JS 蜘蛛引擎的库，
                // QuickJSBridge 在引擎装配时就加载它，漏掉会在启动时直接闪退。
                targets += listOf("shortplay_crypto", "shortplay_tempo", "huoyi_quickjs")
            }
        }
    }

    signingConfigs {
        getByName("debug") {
            // CI supplies an absolute path instead of relying on the runner's
            // Android user-directory defaults for debug.keystore.
            providers.environmentVariable("FQAPP_DEBUG_KEYSTORE").orNull?.let { keystorePath ->
                storeFile = file(keystorePath)
            }
        }
        if (hasReleaseSigning) {
            create("release") {
                storeFile = rootProject.file(releaseStoreFile!!)
                storePassword = releaseStorePassword
                keyAlias = releaseKeyAlias
                keyPassword = releaseKeyPassword
                // minSdk is 24, so V2 alone installs on every supported device;
                // V1 stays enabled because some OEM installers on Android 7
                // still verify it. V3 on for the 2026-12-15 certificate
                // rotation: CI re-signs with old+new lineage dual-sign
                // (v2 old key, v3.1 new key) so the new-certificate
                // package overwrite-installs the old one, data kept.
                enableV1Signing = true
                enableV2Signing = true
                enableV3Signing = true
                enableV4Signing = false
            }
        }
    }

    buildTypes {
        debug {
            // Opt-in local runs may coexist with an installed release whose
            // signing certificate cannot be replaced by the debug key.
            val debugSuffix = providers.gradleProperty("fqappDebugApplicationIdSuffix")
                .orElse(providers.environmentVariable("FQAPP_DEBUG_APPLICATION_ID_SUFFIX"))
                .orNull
            if (debugSuffix == ".debug") {
                applicationIdSuffix = ".debug"
            }
        }
        release {
            // The release APK carries its own signing identity. Debug builds
            // keep the debug key so `flutter run` and overwrite-installing a
            // local test build keep working. A package signed by the older test
            // key cannot be overwritten by these -- it must be uninstalled.
            if (hasReleaseSigning) {
                signingConfig = signingConfigs.getByName("release")
            }
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro",
            )
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

dependencies {
    // OkHttp powers HttpBridge.httpRange, the range fetcher the C crypto
    // core calls back into for streaming CENC decrypt.
    implementation("com.squareup.okhttp3:okhttp:4.12.0")

    // Jsoup powers the JS spider host selectors (pdfa/pdfh/pd).
    implementation("org.jsoup:jsoup:1.18.1")
    // 离线 OCR：ML Kit 中文文本识别，模型随包打包不依赖 Play 服务。
    implementation("com.google.mlkit:text-recognition-chinese:16.0.1")

    // Gson powers the catvod Java support code (Json helper used by the
    // jar spider bridge); without it compileReleaseJavaWithJavac fails
    // with "package com.google.gson does not exist".
    implementation("com.google.code.gson:gson:2.10.1")

    // Media3 ExoPlayer — NativePlayerPlugin host for short-drama playback.
    // media3-exoplayer-hls 必须在：原生播放器用默认 MediaSourceFactory，
    // 无此模块时任何 .m3u8 都建不出 HLS 源，报“视频解析失败/格式不支持”。
    // 火蚁TV 同款依赖里有这一行，本树此前漏了。
    val media3Version = "1.4.1"
    implementation("androidx.media3:media3-exoplayer:$media3Version")
    implementation("androidx.media3:media3-exoplayer-hls:$media3Version")
    implementation("androidx.media3:media3-common:$media3Version")
    implementation("androidx.media3:media3-datasource:$media3Version")

    // MediaStyle + MediaSessionCompat for the listen-mode foreground notification.
    // Without a media session the notification is a plain one: on Android 12+ its
    // action buttons stay hidden until the user expands it, and the app never shows
    // up in the system media controls (Quick Settings card, lock screen, headset keys).
    implementation("androidx.media:media:1.7.0")

    testImplementation("junit:junit:4.13.2")
    // 海阔规则链的白盒单测要用真 JVM 版 org.json（android.jar 里的
    // 那套在单测里只会抛 "not mocked"）。
    testImplementation("org.json:json:20240303")
    testImplementation("org.mockito:mockito-core:5.23.0")
}

// media3 版本锁定：video_player_android 2.13.0（随 video_player 2.14.1 进树）
// 传递依赖 media3 1.9.2，会把本模块声明的 1.4.1 顶掉（Gradle 取最高版）。
// 1.9.2 的 ExoPlayer 静态初始化在 JVM 单测里因 Build.FINGERPRINT 为 null 而
// NPE（Util.isRunningOnEmulator），且原生播放器一直按 1.4.1 验证——所有
// media3 请求一律改写回 1.4.1，不许传递依赖静默升级。
configurations.all {
    resolutionStrategy.eachDependency {
        if (requested.group == "androidx.media3") {
            useVersion("1.4.1")
            because("media3 pinned to 1.4.1; transitive upgrades from video_player_android must not win")
        }
    }
}

flutter {
    source = "../.."
}

// The Rust core library is the only external native build input. The crypto
// library is compiled from native/ by externalNativeBuild. Keep this check at
// packaging time so pure JVM tests can still run without the Rust artifact
// (scripts/build_rust_backend.ps1 / .sh produce it).
val verifyRequiredNativeLibraries = tasks.register("verifyRequiredNativeLibraries") {
    group = "verification"
    description = "Checks the external Android Rust core libraries (ARM64 + ARMv7) before packaging."
    // ABI directory -> (ELF class byte, e_machine). arm64-v8a is ELF64/AArch64
    // (class 2, machine 183); armeabi-v7a is ELF32/ARM (class 1, machine 40).
    val nativeLibraries = listOf(
        Triple("arm64-v8a", 2, 183),
        Triple("armeabi-v7a", 1, 40),
    )
    val nativeFiles = nativeLibraries.map { (abi, _, _) ->
        layout.projectDirectory.file("src/main/jniLibs/$abi/libfqapi_core.so").asFile
    }
    // Optional inputs let the task report missing files with setup guidance,
    // instead of Gradle failing input validation before our check can run.
    inputs.files(nativeFiles).withPropertyName("requiredNativeLibraries").optional()
    doLast {
        // The legacy prebuilt crypto library must not come back in either ABI
        // directory: native/ now builds it automatically for every ABI.
        for ((abi, _, _) in nativeLibraries) {
            val legacyCrypto = layout.projectDirectory.file(
                "src/main/jniLibs/$abi/libshortplay_crypto.so"
            ).asFile
            if (legacyCrypto.exists()) {
                throw GradleException(
                    "Remove the legacy prebuilt crypto library from jniLibs before packaging: " +
                        legacyCrypto.path +
                        ". Keep a backup outside jniLibs; native/ now builds this library automatically."
                )
            }
        }
        val failures = nativeLibraries.mapIndexedNotNull { index, (abi, elfClass, machine) ->
            val library = nativeFiles[index]
            when {
                !library.isFile -> "${library.name} ($abi): missing (${library.path})"
                library.length() == 0L -> "${library.name} ($abi): empty file"
                library.length() < 64L -> "${library.name} ($abi): truncated ELF header"
                else -> {
                    try {
                        val header = ByteArray(64)
                        DataInputStream(library.inputStream()).use { it.readFully(header) }
                        fun byteAt(index: Int) = header[index].toInt() and 0xff
                        fun shortAt(index: Int) = byteAt(index) or (byteAt(index + 1) shl 8)
                        val compatible = byteAt(0) == 0x7f &&
                            byteAt(1) == 'E'.code && byteAt(2) == 'L'.code && byteAt(3) == 'F'.code &&
                            byteAt(4) == elfClass && byteAt(5) == 1 && byteAt(6) == 1 &&
                            shortAt(16) == 3 && shortAt(18) == machine
                        if (compatible) null else
                            "${library.name} ($abi): expected an " +
                                (if (elfClass == 2) "ELF64 little-endian AArch64" else "ELF32 little-endian ARM") +
                                " shared object"
                    } catch (error: IOException) {
                        "${library.name} ($abi): cannot read ELF header (${error.message})"
                    }
                }
            }
        }
        if (failures.isNotEmpty()) {
            throw GradleException(
                "Required Android native libraries are missing or incompatible:\n" +
                    failures.joinToString("\n") +
                    "\nSee the native library setup in the repository README.md. " +
                    "scripts/build_rust_backend.ps1 / .sh build libfqapi_core.so. " +
                    "The crypto library is built automatically from native/."
            )
        }
    }
}

tasks.configureEach {
    if (name.startsWith("merge") && name.endsWith("NativeLibs")) {
        dependsOn(verifyRequiredNativeLibraries)
    }
}

// NOTE: the Rust core runs in-process over flutter_rust_bridge, so there is no
// standalone backend executable to strip from the Flutter asset bundle anymore.
// The Android packaging path only needs jniLibs (libfqapi_core.so) plus the
// crypto library built from native/.
