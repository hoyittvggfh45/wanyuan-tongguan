package com.hongmeng.fanqie

import android.content.Context
import android.os.Build
import android.util.Log
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import org.json.JSONObject

/**
 * 仓库热更新原生侧（2026-12-15 用户令「从仓库热更新」，不用
 * Shorebird 账号）：补丁就是一份新的 Dart AOT libapp.so，壳从
 * 公开仓库（fanren-apk-plugins 的 hotpatch/manifest.json + Release
 * 资产）下载、验 SHA-256 后经本通道落到 filesDir/hotpatch/，
 * 下次冷启动 MainActivity.getFlutterShellArgs 把
 * --aot-shared-library-name=<补丁路径> 交给引擎，引擎优先加载
 * 补丁 Dart 代码，重启即生效、不用重装。Flutter 3.50 引擎官方
 * 支持该参数（release 允许，路径须在 filesDir 内且以 .so 结尾，
 * FlutterLoader 校验后插到参数表首位，包内 libapp.so 兜底）。
 *
 * 安全闸：
 * - 补丁绑基线 versionCode + flavor（包名判正式/测试）：整包
 *   升级后旧补丁自动失效删除，绝不拿旧补丁盖新包。
 * - 启动崩溃回滚：补丁启用后每次冷启动记一次尝试，Dart 首帧
 *   后 confirmBoot 清零；连续 2 次没确认（启动即崩）自动摘掉
 *   补丁回包内代码，并把该补丁号记黑名单，Dart 侧不再重复下。
 * - install 只收 Dart 侧已验 SHA-256 的文件，原生再验 ELF
 *   魔数 + arm64 机器码，落盘走临时文件改名，不留半截补丁。
 */
object HotPatchStore {
    private const val TAG = "HotPatch"
    private const val DIR = "hotpatch"
    private const val ACTIVE = "active.json"
    private const val ATTEMPTS = "boot_attempts"
    private const val BLACKLIST = "blacklist.json"
    private const val MAX_BOOT_ATTEMPTS = 2

    /** 本进程是否已记过启动尝试（getFlutterShellArgs 可能被引擎重建重复调）。 */
    private var countedThisProcess = false

    /** 本进程实际加载的补丁号（0=包内代码），status 回 Dart 展示。 */
    @Volatile
    var runningPatch: Int = 0
        private set

    private fun dir(context: Context): File =
        File(context.filesDir, DIR).apply { mkdirs() }

    // 测试版走鉴权通道(定版):Dart恒选auth条目,原生按包名判test会恒拒
    // 落盘且反复重下30MB。双版同认auth,基线versionCode仍分版校验。
    fun flavorOf(context: Context): String = "auth"

    fun versionCodeOf(context: Context): Long {
        val info = context.packageManager.getPackageInfo(context.packageName, 0)
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            info.longVersionCode
        } else {
            @Suppress("DEPRECATION")
            info.versionCode.toLong()
        }
    }

    private fun readActive(context: Context): JSONObject? {
        val file = File(dir(context), ACTIVE)
        if (!file.isFile) return null
        return try {
            JSONObject(file.readText())
        } catch (e: Exception) {
            Log.w(TAG, "active.json 读不出，摘补丁回包内", e)
            clearActive(context)
            null
        }
    }

    private fun clearActive(context: Context) {
        File(dir(context), ACTIVE).delete()
        File(dir(context), ATTEMPTS).delete()
    }

    private fun readAttempts(context: Context): Int =
        File(dir(context), ATTEMPTS).let {
            if (it.isFile) it.readText().trim().toIntOrNull() ?: 0 else 0
        }

    fun blacklist(context: Context): List<Int> {
        val file = File(dir(context), BLACKLIST)
        if (!file.isFile) return emptyList()
        return try {
            val arr = JSONObject(file.readText()).optJSONArray("patches")
            if (arr == null) {
                emptyList()
            } else {
                // 条目"base:patch",只认当前基线:旧基线补丁1崩过不能
                // 误杀新整包的补丁1。旧格式裸号无基线信息直接丢弃。
                val base = versionCodeOf(context)
                (0 until arr.length()).mapNotNull {
                    val s = arr.optString(it)
                    val parts = s.split(":")
                    if (parts.size == 2 && parts[0].toLongOrNull() == base) {
                        parts[1].toIntOrNull()?.takeIf { n -> n > 0 }
                    } else null
                }
            }
        } catch (e: Exception) {
            emptyList()
        }
    }

    private fun addBlacklist(context: Context, patch: Int) {
        val base = versionCodeOf(context)
        val next = (blacklist(context) + patch).distinct().sorted()
            .map { "$base:$it" }
        File(dir(context), BLACKLIST).writeText(
            JSONObject().put("patches", org.json.JSONArray(next)).toString(),
        )
    }

    /**
     * 引擎启动前调用：有可用补丁回 shell 参数，否则 null 走包内。
     * 任何异常都回 null——热更新绝不挡启动。
     */
    fun shellArg(context: Context): String? {
        return try {
            val active = readActive(context) ?: return null
            val patch = active.optInt("patch", 0)
            val base = active.optLong("baseVersionCode", -1L)
            val flavor = active.optString("flavor", "")
            val rel = active.optString("file", "")
            if (patch <= 0 || rel.isEmpty()) {
                clearActive(context)
                return null
            }
            // 整包升级/换 flavor 后旧补丁作废：原生与 assets 已变，
            // 旧 Dart 补丁盖上去只会崩，直接摘掉。
            if (base != versionCodeOf(context) || flavor != flavorOf(context)) {
                Log.i(TAG, "补丁$patch 与当前包不匹配(base=$base flavor=$flavor)，摘掉")
                File(dir(context), rel).delete()
                clearActive(context)
                return null
            }
            val lib = File(dir(context), rel)
            if (!lib.isFile || lib.length() == 0L) {
                clearActive(context)
                return null
            }
            if (!countedThisProcess) {
                countedThisProcess = true
                val attempts = readAttempts(context) + 1
                if (attempts >= MAX_BOOT_ATTEMPTS) {
                    // 连续冷启动没等到 Dart 首帧确认：补丁把启动弄崩了，
                    // 摘掉回包内并拉黑，本次启动直接跑包内代码自救。
                    Log.e(TAG, "补丁$patch 连续 $attempts 次启动未确认，回滚包内")
                    addBlacklist(context, patch)
                    lib.delete()
                    clearActive(context)
                    return null
                }
                File(dir(context), ATTEMPTS).writeText(attempts.toString())
            }
            // B 精简版：补丁加密存放（active.enc=hmenc1）且开关开时
            // 原生解密短窗文件交引擎；开关关/解密失败回包内代码，
            // 绝不把密文路径交引擎（必崩）。默认关时此路不走，
            // Dart 侧默认落明文补丁，行为与从前一致。
            if (active.optString("enc", "") == "hmenc1") {
                val plain = HardeningNative.decryptLibAppToShortWindow(
                    context,
                    lib.readBytes(),
                    "hotpatch-libapp",
                )
                if (plain == null) {
                    Log.w(TAG, "加密补丁$patch 短窗解密不可用（开关关/失败），走包内")
                    return null
                }
                runningPatch = patch
                return "--aot-shared-library-name=${plain.absolutePath}"
            }
            runningPatch = patch
            "--aot-shared-library-name=${lib.absolutePath}"
        } catch (e: Exception) {
            Log.w(TAG, "补丁判定失败，走包内代码", e)
            null
        }
    }

    /** Dart 首帧后确认启动成功，清启动尝试计数。 */
    fun confirmBoot(context: Context) {
        try {
            File(dir(context), ATTEMPTS).delete()
        } catch (e: Exception) {
            Log.w(TAG, "confirmBoot 清计数失败", e)
        }
    }

    /**
     * 落补丁：Dart 已下载并验过 SHA-256 的临时文件拷进
     * filesDir/hotpatch/patch-<n>/libapp.so，原子写 active.json。
     * 下次冷启动生效，本进程不换代码。
     */
    fun install(
        context: Context,
        patch: Int,
        baseVersionCode: Long,
        flavor: String,
        sha256: String,
        tempPath: String,
        enc: String = "",
    ): Boolean {
        val src = File(tempPath)
        if (!src.isFile || src.length() == 0L) return false
        if (baseVersionCode != versionCodeOf(context)) return false
        if (flavor != flavorOf(context)) return false
        // B 精简版加密存放：验容器魔数代替 ELF（明文已由 Dart
        // 下载后解密验过 plainSha+ELF 再交密文落盘）。
        val encrypted = enc == "hmenc1"
        if (encrypted) {
            val head = ByteArray(64)
            val read = src.inputStream().use { it.read(head) }
            if (read < 45 || !HardeningNative.isContainer(head.copyOf(read))) {
                return false
            }
        } else if (!isArm64Elf(src)) {
            return false
        }
        val rel = if (encrypted) "patch-$patch/libapp.so.hmenc" else "patch-$patch/libapp.so"
        val dest = File(dir(context), rel)
        dest.parentFile?.mkdirs()
        val tmp = File(dest.parentFile, dest.name + ".tmp")
        src.inputStream().use { input ->
            tmp.outputStream().use { output -> input.copyTo(output) }
        }
        if (dest.exists()) dest.delete()
        if (!tmp.renameTo(dest)) {
            tmp.delete()
            return false
        }
        val active = JSONObject()
            .put("patch", patch)
            .put("baseVersionCode", baseVersionCode)
            .put("flavor", flavor)
            .put("sha256", sha256)
            .put("enc", if (encrypted) "hmenc1" else "")
            .put("file", rel)
        val activeTmp = File(dir(context), "$ACTIVE.tmp")
        activeTmp.writeText(active.toString())
        val activeFile = File(dir(context), ACTIVE)
        if (activeFile.exists()) activeFile.delete()
        if (!activeTmp.renameTo(activeFile)) return false
        File(dir(context), ATTEMPTS).delete()
        // 旧补丁文件顺手清掉，只留当前一份，不占手机空间。
        dir(context).listFiles()?.forEach { child ->
            if (child.isDirectory && child.name != "patch-$patch") {
                child.deleteRecursively()
            }
        }
        Log.i(TAG, "补丁$patch 已落盘，重启生效")
        return true
    }

    fun rollback(context: Context) {
        HardeningNative.clearShortWindow(context)
        val active = readActive(context)
        val rel = active?.optString("file", "").orEmpty()
        if (rel.isNotEmpty()) File(dir(context), rel).delete()
        clearActive(context)
    }

    fun status(context: Context): Map<String, Any?> {
        val active = readActive(context)
        return mapOf(
            "runningPatch" to runningPatch,
            "nextPatch" to (active?.optInt("patch", 0)?.takeIf { it > 0 }),
            "baseVersionCode" to versionCodeOf(context),
            "flavor" to flavorOf(context),
            "blacklist" to blacklist(context),
        )
    }

    /** ELF 魔数 + 64 位小端 + e_machine=AArch64(183)，挡错包/半截文件。 */
    private fun isArm64Elf(file: File): Boolean {
        return try {
            val head = ByteArray(20)
            val read = file.inputStream().use { it.read(head) }
            if (read < 20) return false
            if (head[0] != 0x7F.toByte() || head[1] != 'E'.code.toByte() ||
                head[2] != 'L'.code.toByte() || head[3] != 'F'.code.toByte()
            ) {
                return false
            }
            if (head[4] != 2.toByte() || head[5] != 1.toByte()) return false
            val machine = (head[18].toInt() and 0xFF) or ((head[19].toInt() and 0xFF) shl 8)
            machine == 183
        } catch (e: Exception) {
            false
        }
    }
}

/** 通道 fqapp/hot_patch：status/install/confirmBoot/rollback。 */
class HotPatchPlugin : FlutterPlugin, MethodChannel.MethodCallHandler {
    private lateinit var channel: MethodChannel
    private var context: Context? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        channel = MethodChannel(binding.binaryMessenger, "fqapp/hot_patch")
        channel.setMethodCallHandler(this)
        // 排原生后台闹钟：息屏/后台/进程被杀也周期查仓库推送
        // 信号自动下载补丁（随整包生效）。
        HotPatchBackground.schedule(binding.applicationContext)
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel.setMethodCallHandler(null)
        context = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val ctx = context
        if (ctx == null) {
            result.error("no_context", "通道未附着到引擎", null)
            return
        }
        try {
            when (call.method) {
                "status" -> result.success(HotPatchStore.status(ctx))
                "confirmBoot" -> {
                    HotPatchStore.confirmBoot(ctx)
                    result.success(true)
                }
                "rollback" -> {
                    HotPatchStore.rollback(ctx)
                    result.success(true)
                }
                "install" -> {
                    val ok = HotPatchStore.install(
                        ctx,
                        patch = call.argument<Int>("patch") ?: 0,
                        baseVersionCode = (call.argument<Number>("baseVersionCode")
                            ?.toLong() ?: -1L),
                        flavor = call.argument<String>("flavor").orEmpty(),
                        sha256 = call.argument<String>("sha256").orEmpty(),
                        tempPath = call.argument<String>("path").orEmpty(),
                        enc = call.argument<String>("enc").orEmpty(),
                    )
                    result.success(ok)
                }
                else -> result.notImplemented()
            }
        } catch (e: Exception) {
            result.error("hot_patch_failed", e.message, null)
        }
    }
}
