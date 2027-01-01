package com.hongmeng.fanqie

import android.content.Intent
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.provider.OpenableColumns
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry
import java.io.File
import java.util.concurrent.Executors

/**
 * 外部打开接收（导入核查第二卷）：用户在电报/文件管理器里点开
 * .py/.json/.idjplugin/.sql/.vpm 等文件、选了本 App 打开时，
 * Manifest 的 ACTION_VIEW 关联把 intent 交到 MainActivity；把
 * .py/.vpm 分享给本 App 时走 ACTION_SEND（2026-12-16 用户令
 * py 外部分享打开自动进站置顶、2026-12-23 用户令「vpm要外部
 * 分享打开」，文件在 EXTRA_STREAM 里；多选分享走
 * ACTION_SEND_MULTIPLE，逐个排队）。各路都由本插件接住：
 * content URI 流式拷进 cacheDir（**保留原始文件名**，Dart 侧判型与
 * 报错都要用原名），file URI 直接用原路径不拷贝；拷好后把
 * {name, path, ownedCopy} 存为待处理项，并经通道
 * `fqapp/external_intake` 的 onExternalFile 推给 Dart 的 intake
 * 分流（lib/services/external_file_intake.dart）。
 *
 * 待处理项不因推送自动清：Dart 冷启动时推送可能赶在监听注册
 * 之前，清理由 Dart 处理完后调 clearPendingFile 完成；启动时
 * Dart 也会主动 takePendingFile 兜底取一次，双路都不会丢文件。
 * 本插件只搬文件、不判型、不落账——判型与导入全在 Dart 现行链。
 */
class ExternalIntakePlugin : FlutterPlugin, ActivityAware,
    MethodChannel.MethodCallHandler, PluginRegistry.NewIntentListener {
    private lateinit var appContext: android.content.Context
    private lateinit var channel: MethodChannel
    private var activityBinding: ActivityPluginBinding? = null
    private val mainHandler = Handler(Looper.getMainLooper())
    private val ioExecutor = Executors.newSingleThreadExecutor()

    /** 待处理文件队列：{name, path, ownedCopy}，Dart 逐个处理
     *  完按路径清。多文件分享一次送多个，单槽会被后一个覆盖
     *  丢文件，所以用队列；takePendingFile 只取队首兜底。 */
    private val pendingFiles = ArrayDeque<Map<String, Any?>>()

    /** 已接住的 intent 对象：配置变更重挂载时 Activity 的启动
     *  intent 是同一个对象、会被再送一次，按对象身份跳过重复
     *  投递；用户新点开一个文件是新对象，不受此守卫影响。 */
    private var lastHandledIntent: Intent? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        appContext = binding.applicationContext
        channel = MethodChannel(binding.binaryMessenger, "fqapp/external_intake")
        channel.setMethodCallHandler(this)
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activityBinding = binding
        binding.addOnNewIntentListener(this)
        // 冷启动入口：拉起 App 的那个 VIEW intent 在 Activity 的
        // 启动 intent 里，引擎装配时先接住它。
        binding.activity.intent?.let { handleExternalIntent(it) }
    }

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) =
        onAttachedToActivity(binding)

    override fun onDetachedFromActivityForConfigChanges() {
        activityBinding?.removeOnNewIntentListener(this)
        activityBinding = null
    }

    override fun onDetachedFromActivity() = onDetachedFromActivityForConfigChanges()

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel.setMethodCallHandler(null)
        ioExecutor.shutdownNow()
    }

    override fun onNewIntent(intent: Intent): Boolean {
        // App 已在运行时再点开一个文件：singleTop 把新 intent
        // 送到这里，同路接住。返回 false 不拦截，Flutter 侧
        // 自己的 intent 处理（如果有）照常。
        handleExternalIntent(intent)
        return false
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            // 启动兜底取：返回待处理项（不清除，处理完由 Dart 调
            // clearPendingFile 清，避免推送与兜底取双路重复处理
            // 的判定散在原生侧——去重口径在 Dart 协调层一处）。
            "takePendingFile" -> result.success(
                synchronized(pendingFiles) { pendingFiles.firstOrNull() }
            )
            "clearPendingFile" -> {
                // Dart 按处理完那份的路径清（多文件分享时队列里
                // 还有别的，不能整队清掉）；没带路径的旧口径清队首。
                val clearPath = (call.arguments as? Map<*, *>)
                    ?.get("path") as? String
                val pending = synchronized(pendingFiles) {
                    val index = if (clearPath == null) {
                        if (pendingFiles.isEmpty()) -1 else 0
                    } else {
                        pendingFiles.indexOfFirst { it["path"] == clearPath }
                    }
                    if (index >= 0) pendingFiles.removeAt(index) else null
                }
                // 我们拷的临时副本处理完即删（file URI 的原文件
                // 不是我们的，绝不能删）。
                if (pending?.get("ownedCopy") == true) {
                    val path = pending["path"] as? String
                    if (path != null) {
                        ioExecutor.execute {
                            runCatching {
                                val file = File(path)
                                file.delete()
                                file.parentFile?.delete()
                            }
                        }
                    }
                }
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    private fun handleExternalIntent(intent: Intent) {
        // 点开打开走 ACTION_VIEW（文件在 data），分享进来走
        // ACTION_SEND / ACTION_SEND_MULTIPLE（文件在
        // EXTRA_STREAM）；其余 intent 不接。
        val uris = when (intent.action) {
            Intent.ACTION_VIEW -> listOfNotNull(intent.data)
            Intent.ACTION_SEND -> listOfNotNull(streamUri(intent))
            Intent.ACTION_SEND_MULTIPLE -> streamUris(intent)
            else -> return
        }
        if (uris.isEmpty()) return
        if (intent === lastHandledIntent) return
        lastHandledIntent = intent
        ioExecutor.execute {
            // 多文件逐个准备、逐个入队推送，Dart 侧排队逐个
            // 分流（vpm 装完打开、py 置顶打开都照常）。
            uris.forEachIndexed { index, uri ->
                val prepared = runCatching { prepareFile(uri, index) }
                mainHandler.post {
                    val payload = prepared.fold(
                        onSuccess = { it },
                        onFailure = {
                            mapOf(
                                "name" to displayName(uri),
                                "path" to null,
                                "ownedCopy" to false,
                                "error" to "读取外部文件失败",
                            )
                        },
                    )
                    synchronized(pendingFiles) { pendingFiles.addLast(payload) }
                    // Dart 监听已就绪时立刻推；没就绪时待处理项
                    // 留着，Dart 启动后 takePendingFile 兜底取队首、
                    // 处理完再取下一份（呈现层排空后补取）。
                    runCatching { channel.invokeMethod("onExternalFile", payload) }
                }
            }
        }
    }

    /** 分享 intent 里的文件 URI：EXTRA_STREAM（个别发送方只放
     *  ClipData，兜底取第一项）。 */
    @Suppress("DEPRECATION")
    private fun streamUri(intent: Intent): Uri? {
        val stream = if (android.os.Build.VERSION.SDK_INT >= 33) {
            intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
        } else {
            intent.getParcelableExtra<Uri>(Intent.EXTRA_STREAM)
        }
        if (stream != null) return stream
        val clip = intent.clipData
        return if (clip != null && clip.itemCount > 0) clip.getItemAt(0).uri else null
    }

    /** 多文件分享的全部 URI：EXTRA_STREAM 列表优先，ClipData
     *  兜底（个别发送方只放 ClipData）。 */
    @Suppress("DEPRECATION")
    private fun streamUris(intent: Intent): List<Uri> {
        val streams = if (android.os.Build.VERSION.SDK_INT >= 33) {
            intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri::class.java)
        } else {
            intent.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM)
        }
        if (!streams.isNullOrEmpty()) return streams
        val clip = intent.clipData ?: return emptyList()
        return (0 until clip.itemCount).mapNotNull { clip.getItemAt(it).uri }
    }

    /** 把 intent 的文件准备成本地路径：file URI 用原路径，
     *  content URI 流式拷到 cacheDir 并保留原始文件名。 */
    private fun prepareFile(uri: Uri, index: Int = 0): Map<String, Any?> {
        val name = displayName(uri)
        if (uri.scheme == "file") {
            val path = uri.path
            if (path != null && File(path).isFile) {
                return mapOf("name" to name, "path" to path, "ownedCopy" to false)
            }
        }
        // 目录带纳秒+序号：多文件同毫秒同名也不互相覆盖。
        val dir = File(
            appContext.cacheDir,
            "external_intake/${System.nanoTime()}-$index",
        )
        check(dir.mkdirs() || dir.isDirectory) { "无法创建接收目录" }
        val target = File(dir, name.replace('/', '_').replace('\\', '_'))
        val input = appContext.contentResolver.openInputStream(uri)
            ?: error("无法读取所选文件")
        input.use { stream ->
            target.outputStream().use { out -> stream.copyTo(out, 64 * 1024) }
        }
        return mapOf("name" to name, "path" to target.absolutePath, "ownedCopy" to true)
    }

    /** 原始文件名：优先问提供方的 DISPLAY_NAME，其次 URI 路径末段，
     *  都没有时给中文兜底名（Dart 报错时会原样带上它）。 */
    private fun displayName(uri: Uri): String {
        val queried = runCatching {
            appContext.contentResolver.query(
                uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null,
            )?.use { cursor ->
                if (cursor.moveToFirst()) cursor.getString(0)?.take(240) else null
            }
        }.getOrNull()
        val fromPath = uri.lastPathSegment
            ?.substringAfterLast('/')
            ?.takeIf { it.isNotBlank() }
        return queried?.takeIf { it.isNotBlank() } ?: fromPath ?: "外部文件"
    }
}
