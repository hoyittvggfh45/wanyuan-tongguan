package com.hongmeng.fanqie

import android.content.Context
import android.content.Intent
import android.content.res.Configuration
import android.hardware.display.DisplayManager
import android.os.Build
import android.os.Bundle
import android.view.Display
import android.view.KeyEvent
import com.hongmeng.hotpatch.VpmModuleHost
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterShellArgs
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    override fun attachBaseContext(newBase: Context) {
        super.attachBaseContext(newBase)
        // 热更新补丁包原生库预加载（引擎/插件 loadLibrary 之前）：
        // native/*.so 先 System.load，后续同 SONAME 复用。
        HotPatchStore.beginBoot(this)
    }

    // 系统画中画桥：插件本身是 ActivityAware，但 PiP 模式变化与
    // onUserLeaveHint 是 Activity 方法、插件拿不到，只能在这里转发。
    private var pipPlugin: PipPlugin? = null
    // 音量键翻页桥。Dart 侧在阅读页且开启“音量键翻页”时通过 setEnabled(true)
    // 通知原生拦截音量键，原生 dispatchKeyEvent 吃掉按键（系统音量不再变化）并通过
    // volumeKey 回调让 Dart 翻页。该方案在原生层拦截，不受 Flutter 生命周期
    // 过渡事件漏发导致的 HardwareKeyboard 派发丢失影响。
    private var volumeKeyEnabled = false
    private var volumeChannel: MethodChannel? = null
    // 换核重启桥（fqapp/core_restart）：换核心必须换进程，
    // 这里只负责把重启交给独立进程的交接页。
    private var coreRestartChannel: MethodChannel? = null
    // 取流过盾通道（fqapp/cf_fetch）：本地媒体代理取 m3u8/分片被
    // Cloudflare 按客户端指纹挡回 403 时，改由 Python 侧那条
    // cloudscraper 会话取原始字节（playback 主链路在 Dart，见
    // local_media_proxy.dart）。取流是批量小请求，用固定线程池。
    private var cfFetchChannel: MethodChannel? = null
    private var refreshRateChannel: MethodChannel? = null
    private var displayListener: DisplayManager.DisplayListener? = null
    private val cfFetchExecutor = java.util.concurrent.Executors.newFixedThreadPool(2)
    private val cfFetchMain = android.os.Handler(android.os.Looper.getMainLooper())

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        registerDisplayRefreshRateListener()
        requestHighRefreshRate()
    }

    override fun onResume() {
        super.onResume()
        // 回前台时重新评估：用户可能刚在系统设置里改了刷新率或省电策略。
        requestHighRefreshRate()
        notifyRefreshRateChanged()
    }

    override fun onDestroy() {
        displayListener?.let { listener ->
            try {
                (getSystemService(Context.DISPLAY_SERVICE) as? DisplayManager)
                    ?.unregisterDisplayListener(listener)
            } catch (_: Throwable) {
                // 忽略反注册失败。
            }
        }
        displayListener = null
        super.onDestroy()
    }

    // 向系统请求当前分辨率下最高刷新率的显示模式。仅设置本窗口偏好
    // （preferredDisplayModeId），不改系统设置、不改分辨率；系统仍可按
    // 省电/温控等策略把它压回更低刷新率。(上游 6fcbec73a1，sync30)
    private fun requestHighRefreshRate() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return
        try {
            val currentDisplay = currentDisplayOrNull() ?: return
            val currentMode = currentDisplay.mode ?: return
            val modes = currentDisplay.supportedModes.map { mode ->
                DisplayRefreshRate.Mode(
                    id = mode.modeId,
                    width = mode.physicalWidth,
                    height = mode.physicalHeight,
                    refreshRate = mode.refreshRate.toDouble(),
                )
            }
            val targetId =
                DisplayRefreshRate.selectMode(modes, currentMode.modeId) ?: return
            val attributes = window.attributes
            if (attributes.preferredDisplayModeId == targetId) return
            attributes.preferredDisplayModeId = targetId
            window.attributes = attributes
        } catch (_: Throwable) {
            // 个别 ROM 的 Display/Mode 接口会抛异常；刷新率只是优化，失败保持系统默认。
        }
    }

    @Suppress("DEPRECATION")
    private fun currentDisplayOrNull(): Display? =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) display
        else windowManager.defaultDisplay

    /** 当前默认显示器的实时刷新率（Hz）；拿不到返回 null。 */
    private fun currentRefreshRate(): Double? {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return null
        return try {
            val rate = currentDisplayOrNull()?.refreshRate?.toDouble() ?: return null
            if (rate.isFinite() && rate > 0.0) rate else null
        } catch (_: Throwable) {
            null
        }
    }

    // Dart 的 Display.refreshRate 是引擎启动快照，后续模式变化不会推到
    // Dart；这里把当前刷新率主动推给 Dart 侧 DisplayRefreshRate。
    private fun notifyRefreshRateChanged() {
        val channel = refreshRateChannel ?: return
        val rate = currentRefreshRate() ?: return
        try {
            channel.invokeMethod("refreshRateChanged", rate)
        } catch (_: Throwable) {
            // 通道尚未就绪/引擎已销毁：Dart 侧下次 getRefreshRate 会再取。
        }
    }

    private fun registerDisplayRefreshRateListener() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return
        try {
            val manager =
                getSystemService(Context.DISPLAY_SERVICE) as? DisplayManager ?: return
            val listener = object : DisplayManager.DisplayListener {
                override fun onDisplayAdded(displayId: Int) {}

                override fun onDisplayRemoved(displayId: Int) {}

                override fun onDisplayChanged(displayId: Int) {
                    if (displayId == Display.DEFAULT_DISPLAY) {
                        notifyRefreshRateChanged()
                    }
                }
            }
            manager.registerDisplayListener(listener, null)
            displayListener = listener
        } catch (_: Throwable) {
            // 个别 ROM 的 DisplayManager 监听注册失败不影响主流程。
        }
    }

    override fun getFlutterShellArgs(): FlutterShellArgs = super.getFlutterShellArgs().also {
        // Runs before the engine/FlutterLoader starts; configureFlutterEngine is
        // too late to select the process-wide rendering backend.
        RendererCompatibility.configure(it)
        // 仓库热更新：有已下载补丁就让引擎加载补丁 libapp.so
        // （filesDir 内，引擎校验后优先于包内），没有/不匹配/
        // 启动崩溃回滚时不加参数，照常跑包内代码。见 HotPatch.kt。
        HotPatchStore.shellArg(this)?.let { arg -> it.add(arg) }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        // Native ExoPlayer host for DRM short dramas (CENC streaming decrypt).
        // Android 11+ 最近进程退出原因诊断（ApplicationExitInfo，上游 413d2ba0）。
        flutterEngine.plugins.add(ApplicationExitInfoPlugin())
        flutterEngine.plugins.add(NativePlayerPlugin())
        flutterEngine.plugins.add(ReaderDevicePlugin())
        flutterEngine.plugins.add(SystemInsetsPlugin())
        // 全屏播放用 WindowInsetsController 隐藏系统栏；immersiveSticky 在
        // target SDK 36 的 edge-to-edge 下已不生效（issue #176）。
        flutterEngine.plugins.add(PlayerSystemUiPlugin())
        flutterEngine.plugins.add(SystemTtsPlugin())
        flutterEngine.plugins.add(LocalBookPickerPlugin())
        // 外部打开接收（fqapp/external_intake）：电报/文件管理器点开
        // 站源文件选本 App 时，接住 VIEW intent、保留原名交 Dart
        // 的 intake 分流，见 ExternalIntakePlugin。
        flutterEngine.plugins.add(ExternalIntakePlugin())
        flutterEngine.plugins.add(LibraryBackupPlugin())
        flutterEngine.plugins.add(FanqieAccountPlugin())
        // 官方系统分享是 Intent.ACTION_SEND；没有可分享的应用时回 false。
        flutterEngine.plugins.add(SharePlugin())
        // 整本 TXT 导出：MediaStore.Downloads 或应用外部目录，见 DownloadsPlugin。
        flutterEngine.plugins.add(DownloadsPlugin())
        // 本地数据库公开目录（手机根目录火蚁聚合文件夹）：Android 11+ 需
        // 全部文件访问权限，用户在系统设置页亲手开一次，见 PublicFolderPlugin。
        flutterEngine.plugins.add(PublicFolderPlugin())
        // 演员库存储授权（fqapp/actress_storage）：SAF 目录/文件持久
        // 读授权 + 镜像拷贝，全部文件访问之外的第二条授权路。
        flutterEngine.plugins.add(ActressStoragePlugin())
        // 海信墨水屏整屏刷新（压残影）：反射调用厂商 EPD 接口。
        flutterEngine.plugins.add(EinkRefreshPlugin())
        // 小米澎湃 OS 公平运行内存：收 TRIM/KILL 广播，转发 Dart 处理后回系统。
        flutterEngine.plugins.add(FairMemoryPlugin())
        // 软件内更新桥（fqapp/appupdate）：读包版本、调系统安装器、开浏览器。
        flutterEngine.plugins.add(AppUpdatePlugin())
        // 仓库热更新桥（fqapp/hot_patch）：补丁落盘/启动确认/回滚，
        // 见 HotPatch.kt 与 lib/services/hot_update.dart。
        flutterEngine.plugins.add(HotPatchPlugin())
        // 热更新补丁包 dex 入口插件先注册（Kotlin/Java 新
        // 通道代码，含 VPM 模块宿主）：补丁 dex 类子优先
        // 加载，宿主修复随补丁生效，不被包内同源旧类遮蔽。
        val dexVpmHost = HotPatchStore.loadDexPlugins(this, flutterEngine)
        // VPM UI 模块宿主兜底：无补丁 dex/旧 dex 无宿主时
        // 才注册包内一份。双注册会分脑（view factory 先者
        // 生效、channel 后者覆盖、静态状态不共享），不许
        // 两份同场（2026-12-24 唱KTV 同错复盘）。
        if (!dexVpmHost) {
            flutterEngine.plugins.add(VpmModuleHost())
        }
        // 壳加密加固桥（fqapp/hardening）：密钥分片/完整性自检/
        // 软检测，见 HardeningPlugin.kt。只记录降级不硬杀。
        flutterEngine.plugins.add(HardeningPlugin())
        // 启动鉴权身份通道（fqapp/auth）：Dart 侧读自身包名 + 签名证书 SHA-256，
        // 与 TG 鉴权帖比对；不符由 Dart 侧回调 exit 立刻退出进程。
        AuthChannel.register(flutterEngine.dartExecutor.binaryMessenger, this)
        // 数据库导入前台服务桥（fqapp/import_foreground）：导入切后台保活承载。
        flutterEngine.plugins.add(ImportForegroundPlugin())
        // 网盘刮削前台服务桥（fqapp/pan_scrape_foreground）：后台刮削保活承载。
        flutterEngine.plugins.add(PanScrapeForegroundPlugin())
        // 选集第一帧截帧（fqapp/episode_still）：无 TMDB 集图时截该集画面，见 EpisodeStillPlugin。
        flutterEngine.plugins.add(EpisodeStillPlugin())
        // 系统代理读取：读手机的系统代理交给 Rust 核心当出口代理，见
        // SystemProxyPlugin（通道 fqapp/system-proxy）。
        flutterEngine.plugins.add(SystemProxyPlugin())
        // bytevc2 转码验证（43 轮验证批）：设置页验证入口的四项探测通道。
        flutterEngine.plugins.add(Bytevc2VerifyPlugin())
        // 爬虫工具运行时（fqapp/crawler_tools）：白名单工具受控执行，见 CrawlerToolPlugin。
        flutterEngine.plugins.add(CrawlerToolPlugin())
        // 系统画中画桥（fqapp/pip）：进窗/权限/参数同步，见 PipPlugin。
        pipPlugin = PipPlugin()
        flutterEngine.plugins.add(pipPlugin!!)
        // 蜘蛛引擎：Python 蜘蛛走 Chaquopy，jar 蜘蛛走 Dex 加载，JS 蜘蛛走 QuickJS。
        JarBridge.register(flutterEngine.dartExecutor.binaryMessenger, this)
        PyBridge(this).register(flutterEngine.dartExecutor.binaryMessenger)
        QuickJSBridge().register(flutterEngine.dartExecutor.binaryMessenger)
        // 离线 OCR（juhe/ocr）：图形字幕转文字、验证码识别，ML Kit 中文模型随包。
        OcrBridge().register(flutterEngine.dartExecutor.binaryMessenger)

        // 音量键翻页通道：Dart -> 原生 setEnabled 控制是否拦截；原生 -> Dart
        // volumeKey 回调翻页方向（+1 下一页 / -1 上一页）。
        refreshRateChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "fqapp/display_refresh_rate",
        ).also { channel ->
            channel.setMethodCallHandler { call, result ->
                if (call.method == "getRefreshRate") {
                    result.success(currentRefreshRate())
                } else {
                    result.notImplemented()
                }
            }
        }

        volumeChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "fqapp/volume-key",
        ).also { ch ->
            ch.setMethodCallHandler { call, result ->
                when (call.method) {
                    "setEnabled" -> {
                        volumeKeyEnabled = call.arguments as? Boolean ?: false
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
        }

        // 换核重启通道：Dart 侧导入并校验完新核心后调 restart。
        coreRestartChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "fqapp/core_restart",
        ).also { ch ->
            ch.setMethodCallHandler { call, result ->
                if (call.method == "restart") {
                    scheduleAppRestart(result)
                } else {
                    result.notImplemented()
                }
            }
        }

        // 取流过盾通道（fqapp/cf_fetch）：播放链路取 m3u8/分片被
        // Cloudflare 按客户端指纹挡回 403 时，Dart 侧本地代理改来这里
        // 走 Python 的 cloudscraper 会话取原始字节（base64 回传）。
        // 同步调 Python 必须离开主线程。
        cfFetchChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "fqapp/cf_fetch",
        ).also { ch ->
            ch.setMethodCallHandler { call, result ->
                when (call.method) {
                    "fetch" -> {
                        val url = call.argument<String>("url")
                        val headers = call.argument<String>("headers") ?: "{}"
                        if (url.isNullOrEmpty()) {
                            result.error("invalid_argument", "缺少取流地址", null)
                        } else {
                            cfFetchExecutor.execute {
                                val raw = PyBridge.cfFetchBytesSync(url, headers)
                                cfFetchMain.post {
                                    result.success(raw)
                                }
                            }
                        }
                    }
                    else -> result.notImplemented()
                }
            }
        }
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        volumeChannel?.setMethodCallHandler(null)
        volumeChannel = null
        coreRestartChannel?.setMethodCallHandler(null)
        coreRestartChannel = null
        cfFetchChannel?.setMethodCallHandler(null)
        cfFetchChannel = null
        refreshRateChannel?.setMethodCallHandler(null)
        refreshRateChannel = null
        super.cleanUpFlutterEngine(flutterEngine)
    }

    private fun scheduleAppRestart(result: MethodChannel.Result) {
        try {
            val intent = Intent(this, CoreRestartActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK
                putExtra(CoreRestartActivity.EXTRA_MAIN_PID, android.os.Process.myPid())
            }
            startActivity(intent)
            result.success(true)
        } catch (error: Exception) {
            result.error(
                "RESTART_FAILED",
                "Unable to schedule app restart",
                error.message,
            )
        }
    }

    override fun onPictureInPictureModeChanged(
        isInPictureInPictureMode: Boolean,
        newConfig: Configuration,
    ) {
        super.onPictureInPictureModeChanged(isInPictureInPictureMode, newConfig)
        pipPlugin?.onPipModeChanged(isInPictureInPictureMode)
    }

    override fun onUserLeaveHint() {
        super.onUserLeaveHint()
        pipPlugin?.onUserLeaveHint()
    }

    override fun dispatchKeyEvent(event: KeyEvent?): Boolean {
        if (volumeKeyEnabled && event != null) {
            val key = event.keyCode
            if (key == KeyEvent.KEYCODE_VOLUME_DOWN || key == KeyEvent.KEYCODE_VOLUME_UP) {
                // 仅在首次按下（非长按重复）触发一次翻页，避免按住连翻。
                if (event.action == KeyEvent.ACTION_DOWN && event.repeatCount == 0) {
                    val direction = if (key == KeyEvent.KEYCODE_VOLUME_DOWN) 1 else -1
                    volumeChannel?.invokeMethod("volumeKey", direction)
                }
                // 无论按下/抬起都吃掉音量键，系统音量面板不再弹出。
                return true
            }
        }
        return super.dispatchKeyEvent(event)
    }
}
