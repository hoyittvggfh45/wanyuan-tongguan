package com.hongmeng.fanqie

import android.content.Context
import android.os.Handler
import android.os.Looper
import com.chaquo.python.Python
import com.chaquo.python.android.AndroidPlatform
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors

class PyBridge(context: Context) {
    private val appContext = context.applicationContext
    private val executor = Executors.newCachedThreadPool()
    private val mainHandler = Handler(Looper.getMainLooper())

    init {
        rememberContext(appContext)
    }

    fun register(messenger: io.flutter.plugin.common.BinaryMessenger): MethodChannel {
        val channel = MethodChannel(messenger, "juhe/pybridge")
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "status" -> runAsync(result) { status() }
                "validate" -> {
                    val source = call.argument<String>("source")
                    if (source == null) {
                        result.error("invalid_argument", "缺少蜘蛛源码", null)
                    } else {
                        runAsync(result) { validate(source) }
                    }
                }
                "call" -> {
                    val path = call.argument<String>("path")
                    val request = call.argument<String>("request")
                    if (path == null || request == null) {
                        result.error("invalid_argument", "缺少蜘蛛路径或请求", null)
                    } else {
                        runAsync(result) { dispatch(path, request) }
                    }
                }
                "runScript" -> {
                    val name = call.argument<String>("name") ?: "script.py"
                    val source = call.argument<String>("source")
                    if (source == null) {
                        result.error("invalid_argument", "缺少脚本源码", null)
                    } else {
                        val workDir = call.argument<String>("workDir") ?: ""
                        val args = call.argument<List<String>>("args") ?: emptyList()
                        val extraPaths =
                            call.argument<List<String>>("extraPaths") ?: emptyList()
                        val logFile = call.argument<String>("logFile") ?: ""
                        runAsync(result) {
                            runScript(name, source, workDir, args, extraPaths, logFile)
                        }
                    }
                }
                "dispose" -> {
                    val path = call.argument<String>("path")
                    if (path == null) {
                        result.error("invalid_argument", "缺少蜘蛛路径", null)
                    } else {
                        runAsync(result) { dispose(path) }
                    }
                }
                "disposeAll" -> runAsync(result) { disposeAll() }
                "setProxy" -> {
                    val url = call.argument<String>("url") ?: ""
                    runAsync(result) { setProxy(url) }
                }
                else -> result.notImplemented()
            }
        }
        return channel
    }

    private fun runAsync(result: MethodChannel.Result, block: () -> String) {
        executor.execute {
            try {
                val value = block()
                mainHandler.post { result.success(value) }
            } catch (error: Throwable) {
                val message = error.message ?: error.toString()
                mainHandler.post { result.error("py_runtime_error", message, null) }
            }
        }
    }

    private fun python(): Python = startPython(appContext)

    private fun host() = python().getModule("py_spider_host")

    private fun status(): String {
        val py = python()
        val version = py.getModule("sys").get("version")?.toString()?.lineSequence()?.firstOrNull() ?: ""
        return """{"available":true,"python":${jsonString(version)}}"""
    }

    private fun validate(source: String): String =
        host().callAttr("validate_source_json", source).toString()

    private fun dispatch(path: String, request: String): String =
        host().callAttr("handle", path, request).toString()

    private fun runScript(
        name: String,
        source: String,
        workDir: String,
        args: List<String>,
        extraPaths: List<String>,
        logFile: String,
    ): String {
        fun jsonArray(values: List<String>): String =
            values.joinToString(",", "[", "]") { jsonString(it) }
        return host().callAttr(
            "run_generic_script_json",
            name,
            source,
            workDir,
            jsonArray(args),
            jsonArray(extraPaths),
            logFile,
        ).toString()
    }

    private fun dispose(path: String): String =
        host().callAttr("dispose", path).toString()

    private fun disposeAll(): String =
        host().callAttr("dispose_all").toString()

    private fun setProxy(url: String): String =
        host().callAttr("set_shell_proxy", url).toString()

    private fun jsonString(value: String): String {
        val escaped = value
            .replace("\\", "\\\\")
            .replace("\"", "\\\"")
            .replace("\n", "\\n")
            .replace("\r", "\\r")
        return "\"$escaped\""
    }

    fun shutdown() {
        executor.shutdownNow()
    }

    companion object {
        /// 云盾兜底通道给 QuickJS 的 fetch 用（同步调用，见 QuickJSBridge.fetch）。
        /// QuickJSBridge 没有 Context，这里由 PyBridge 构造时记一份全局。
        @Volatile
        private var globalContext: Context? = null

        fun rememberContext(context: Context) {
            globalContext = context.applicationContext
        }

        @Volatile
        private var overrideInserted = false

        /**
         * 启动 Python 并把热更新补丁包 python/ 目录插到
         * sys.path 最前：py_spider_host 与纯 Python 包/扩展
         * 随补丁包热更，不用整包。只插一次，失败不挡启动。
         */
        fun startPython(context: Context): Python {
            if (!Python.isStarted()) {
                Python.start(AndroidPlatform(context.applicationContext))
            }
            val py = Python.getInstance()
            if (!overrideInserted) {
                overrideInserted = true
                try {
                    val override = HotPatchStore.pythonOverrideDir(context)
                    if (override != null) {
                        val path = py.getModule("sys").get("path")
                        val count = path?.callAttr("count", override.absolutePath)
                            ?.toInt() ?: 0
                        if (count == 0) {
                            path?.callAttr("insert", 0, override.absolutePath)
                        }
                    }
                } catch (error: Throwable) {
                    // 覆盖插入失败走包内 Python，不挡蜘蛛链。
                }
            }
            return py
        }

        /// 同步调 Python 的 cf_fetch：urllib → curl_cffi 伪装浏览器 TLS
        /// 指纹重取一次。返回 Python 侧原样 JSON 串，失败回 null（调用方
        /// 按「没有这条通道」处理，不抛错）。
        fun cfFetchSync(url: String, headersJson: String, method: String, body: String): String? {
            val context = globalContext ?: return null
            return try {
                startPython(context)
                    .getModule("py_spider_host")
                    .callAttr("cf_fetch", url, headersJson, method, body)
                    .toString()
            } catch (error: Throwable) {
                null
            }
        }

        /// 取流字节通道（2026-12-07）：播放器取 m3u8/分片被 Cloudflare
        /// 按客户端指纹 403 时，原生 HTTP 换多少请求头都过不去，只能换
        /// 客户端取——Python 侧用同一条 cloudscraper 会话取原始字节，
        /// base64 回传（文本通道会把二进制分片解坏，见 cf_fetch_bytes）。
        /// 返回 Python 侧原样 JSON 串，失败回 null。
        fun cfFetchBytesSync(url: String, headersJson: String): String? {
            val context = globalContext ?: return null
            return try {
                startPython(context)
                    .getModule("py_spider_host")
                    .callAttr("cf_fetch_bytes", url, headersJson)
                    .toString()
            } catch (error: Throwable) {
                null
            }
        }
    }
}
