package com.hongmeng.fanqie

import android.content.Context
import android.os.Handler
import android.os.Looper
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.IOException
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

/**
 * 爬虫工具运行时执行器（2026-12-16 用户令 Termux 整合进爬虫）：
 * 不搬 Termux（GPLv3/包名写死），借其工具包模型做受控执行——
 * 只跑白名单工具、参数数组直传不拼 shell、超时杀进程、输出限长、
 * HOME/TMPDIR/PREFIX 隔离在工具目录。工具二进制由 Dart 侧校验后
 * 落 <root>/bin/<tool>（插件市场 format=crawler-tool），或随包
 * nativeLibraryDir/libtool_<tool>.so；直接 exec 被 W^X/SELinux
 * 拒时走 /system/bin/linker64 兜底（与 Bytevc2VerifyPlugin 同路）。
 */
class CrawlerToolPlugin : FlutterPlugin, MethodChannel.MethodCallHandler {
    private lateinit var channel: MethodChannel
    private lateinit var context: Context
    private val worker = Executors.newFixedThreadPool(2) { r ->
        Thread(r, "crawler-tool")
    }
    private val main = Handler(Looper.getMainLooper())

    @Volatile
    private var currentProcess: Process? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        channel = MethodChannel(binding.binaryMessenger, CHANNEL)
        channel.setMethodCallHandler(this)
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel.setMethodCallHandler(null)
        worker.shutdownNow()
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "probe" -> result.success(probe(call.argument<String>("root") ?: ""))
            "run" -> runTool(call, result)
            "cancel" -> {
                currentProcess?.destroy()
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    private fun probe(root: String): Map<String, Any?> {
        val linker = listOf("/system/bin/linker64", "/system/bin/linker")
            .firstOrNull { File(it).exists() }
        val binDir = File(root, "bin")
        val installed = if (binDir.isDirectory) {
            binDir.listFiles()?.map { it.name }?.filter { it in WHITELIST }
                ?: emptyList()
        } else {
            emptyList()
        }
        return mapOf(
            "available" to true,
            "nativeLibraryDir" to context.applicationInfo.nativeLibraryDir,
            "linker" to (linker ?: ""),
            "root" to root,
            "installed" to installed,
            "whitelist" to WHITELIST.toList(),
        )
    }

    private fun resolveBinary(root: String, tool: String): File? {
        val downloaded = File(File(root, "bin"), tool)
        if (downloaded.isFile) return downloaded
        val bundled = File(context.applicationInfo.nativeLibraryDir, "libtool_$tool.so")
        if (bundled.isFile) return bundled
        return null
    }

    private fun runTool(call: MethodCall, result: MethodChannel.Result) {
        val root = call.argument<String>("root") ?: ""
        val tool = call.argument<String>("tool") ?: ""
        val args = call.argument<List<String>>("args") ?: emptyList()
        val timeoutMs = (call.argument<Number>("timeoutMs")?.toLong()
            ?: DEFAULT_TIMEOUT_MS).coerceIn(1_000, 300_000)
        // 保存文件统一（2026-12-18 用户令）：Dart 传统一保存
        // 目录（与原爬虫同一保存路径），工具工作目录与 HOME
        // 都落那里，相对路径写的文件直接进统一目录；工具本体
        // 与依赖仍在 root（PREFIX/PYTHONHOME 不动）。
        val workDir = call.argument<String>("workDir")?.takeIf { it.isNotBlank() }
        val outputFile = call.argument<String>("outputFile")?.takeIf { it.isNotBlank() }
        if (tool !in WHITELIST) {
            result.success(
                mapOf("ok" to false, "exitCode" to -1, "output" to "不在白名单的爬虫工具：$tool"),
            )
            return
        }
        val binary = resolveBinary(root, tool)
        if (binary == null) {
            result.success(
                mapOf(
                    "ok" to false,
                    "exitCode" to -1,
                    "output" to "爬虫工具 $tool 未安装（插件市场装爬虫工具运行时后可用）",
                ),
            )
            return
        }
        worker.execute {
            val outcome: Map<String, Any?> = try {
                if (!binary.canExecute()) binary.setExecutable(true, false)
                val direct = listOf(binary.absolutePath) + args
                val run = try {
                    runCaptured(direct, root, timeoutMs, workDir, outputFile)
                } catch (error: IOException) {
                    // W^X/SELinux 拒直接 exec：linker64 拉起同一 ELF。
                    val linker = listOf("/system/bin/linker64", "/system/bin/linker")
                        .firstOrNull { File(it).exists() } ?: throw error
                    runCaptured(listOf(linker) + direct, root, timeoutMs, workDir, outputFile)
                }
                mapOf(
                    "ok" to (run.first == 0),
                    "exitCode" to run.first,
                    "output" to run.second,
                )
            } catch (error: Exception) {
                mapOf(
                    "ok" to false,
                    "exitCode" to -1,
                    "output" to (error.message ?: error.toString()),
                )
            }
            main.post { result.success(outcome) }
        }
    }

    /** 跑命令收输出：环境隔离、超时杀进程、输出尾段限长。 */
    private fun runCaptured(
        args: List<String>,
        root: String,
        timeoutMs: Long,
        workDir: String? = null,
        outputFile: String? = null,
    ): Pair<Int, String> {
        val rootDir = File(root).apply { mkdirs() }
        val tmpDir = File(rootDir, "tmp").apply { mkdirs() }
        val saveDir = workDir?.let { File(it).apply { mkdirs() } }
            ?.takeIf { it.isDirectory }
        val builder = ProcessBuilder(args)
            .directory(saveDir ?: rootDir)
            .redirectErrorStream(true)
        builder.environment().apply {
            put("HOME", (saveDir ?: rootDir).absolutePath)
            if (saveDir != null) {
                put("PWD", saveDir.absolutePath)
                put("CRAWLER_SAVE_DIR", saveDir.absolutePath)
            }
            put("TMPDIR", tmpDir.absolutePath)
            put("PREFIX", rootDir.absolutePath)
            put("PATH", File(rootDir, "bin").absolutePath + ":/system/bin")
            put("LD_LIBRARY_PATH", File(rootDir, "lib").absolutePath)
            put("SSL_CERT_FILE", File(rootDir, "lib/cacert.pem").absolutePath)
            // node 全局模块与 python 标准库都落在工具根 lib/ 下
            put("NODE_PATH", File(rootDir, "lib/node_modules").absolutePath)
            put("PYTHONHOME", rootDir.absolutePath)
            put("PYTHONPATH", File(rootDir, "lib").absolutePath)
            remove("LD_PRELOAD")
        }
        val process = builder.start()
        currentProcess = process
        val outFile = outputFile?.let { File(it) }
        try {
            outFile?.parentFile?.mkdirs()
            outFile?.writeText("")
        } catch (_: Exception) {
        }
        val output = StringBuilder()
        val reader = Thread {
            try {
                process.inputStream.bufferedReader().use { r ->
                    val buf = CharArray(4096)
                    while (true) {
                        val n = r.read(buf)
                        if (n < 0) break
                        try {
                            outFile?.appendText(String(buf, 0, n))
                        } catch (_: Exception) {
                        }
                        synchronized(output) {
                            output.append(buf, 0, n)
                            if (output.length > MAX_OUTPUT_CHARS * 2) {
                                output.delete(0, output.length - MAX_OUTPUT_CHARS)
                            }
                        }
                    }
                }
            } catch (_: Exception) {
            }
        }
        reader.isDaemon = true
        reader.start()
        val finished = process.waitFor(timeoutMs, TimeUnit.MILLISECONDS)
        if (currentProcess === process) currentProcess = null
        if (!finished) {
            process.destroy()
            if (!process.waitFor(2, TimeUnit.SECONDS)) process.destroyForcibly()
            reader.join(1_000)
            return -2 to tail(output) + "\n[爬虫工具超时 ${timeoutMs}ms 已杀进程]"
        }
        reader.join(2_000)
        return process.exitValue() to tail(output)
    }

    private fun tail(output: StringBuilder): String = synchronized(output) {
        val text = output.toString()
        if (text.length <= MAX_OUTPUT_CHARS) text
        else text.substring(text.length - MAX_OUTPUT_CHARS)
    }

    companion object {
        private const val CHANNEL = "fqapp/crawler_tools"
        private const val DEFAULT_TIMEOUT_MS = 30_000L
        private const val MAX_OUTPUT_CHARS = 256 * 1024
        private val WHITELIST = setOf(
            "curl", "sqlite3", "node", "git", "openssl", "ca-certificates", "python",
        )
    }
}
