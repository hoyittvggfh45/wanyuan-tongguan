package com.hongmeng.fanqie

import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import android.util.Log
import dalvik.system.DexClassLoader
import dalvik.system.InMemoryDexClassLoader
import java.nio.ByteBuffer
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import org.json.JSONArray
import org.json.JSONObject

/**
 * 仓库热更新原生侧（2026-12-15 用户令「从仓库热更新」；
 * 2026-12-19 用户令「所有热更新版本要支持所有版本，没有
 * 升级上来的版本可以通过热更新更新版本号」+「哪些不能通过
 * 热更新的要让他通过热更新更新」）：
 *
 * - 单补丁：新 Dart AOT libapp.so，引擎 --aot-shared-library-name
 *   优先加载，重启生效不用重装。
 * - 全版本：补丁可带目标版 targetVersion/Code，旧基线在
 *   清单适用范围内直接吃最新补丁，active.json 记已装基线+
 *   目标版，版本号认目标版；整包升级到不低于目标版后旧
 *   补丁自动失效摘掉，不拿旧代码盖新包。
 * - 补丁包 bundle：zip 解包落 filesDir/hotpatch/bundle 目录，
 *   内含 libapp.so、native 下 .so（attachBaseContext 阶段
 *   System.load 预加载，含 libflutter/插件/Rust/QuickJS 等，
 *   后续 loadLibrary 同 SONAME 复用已加载的）、assets 下文件
 *   （Dart 资产覆盖层优先于包内）、python 下文件（Chaquopy
 *   sys.path 优先，py_spider_host 与纯 Python 包可热更）、
 *   dex 下 .dex（入口类 com.hongmeng.hotpatch.Entry 实现
 *   FlutterPlugin，configureFlutterEngine 时动态加载注册，
 *   Kotlin/Java 新通道代码可热更）、exec 下工具（可执行工具）。
 * - 唯一系统硬边界：AndroidManifest 新权限/新组件/启动器
 *   图标是安装期声明，热更新改不了已装包清单；补丁声明的
 *   permissions 原生核对已声明与否，缺的经 status 明示
 *   missingPermissions，须整包，其余照常热更。
 *
 * 安全闸：Dart 侧验清单签名+整包 SHA+逐文件 SHA 后才交原生
 * 落盘；原生再验路径白名单/ELF/dex 魔数，原子改名不留半截；
 * 启动尝试计数在预加载前记，连续 2 次没 confirmBoot（启动
 * 崩/原生库加载失败）自动回滚包内并按 目标版:补丁号 拉黑。
 */
object HotPatchStore {
    private const val TAG = "HotPatch"
    private const val DIR = "hotpatch"
    private const val ACTIVE = "active.json"
    private const val ATTEMPTS = "boot_attempts"
    private const val BLACKLIST = "blacklist.json"
    private const val MAX_BOOT_ATTEMPTS = 2
    private const val DEX_ENTRY_CLASS = "com.hongmeng.hotpatch.Entry"

    private var countedThisProcess = false
    private var dexLoadedThisProcess = false
    private var dexVpmHostRegistered = false

    /** 本进程实际生效的补丁号（0=包内代码），status 回 Dart。 */
    @Volatile
    var runningPatch: Int = 0
        private set

    @Volatile
    var runningTargetVersionCode: Long = 0
        private set

    @Volatile
    var runningTargetVersion: String = ""
        private set

    @Volatile
    var dexError: String = ""
        private set

    private fun dir(context: Context): File =
        File(context.filesDir, DIR).apply { mkdirs() }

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

    /** 黑名单条目 "目标版:补丁号"；旧格式 "基线:补丁号" 同义保留。 */
    fun blacklist(context: Context): List<String> {
        val file = File(dir(context), BLACKLIST)
        if (!file.isFile) return emptyList()
        return try {
            val arr = JSONObject(file.readText()).optJSONArray("patches")
                ?: return emptyList()
            (0 until arr.length()).mapNotNull {
                val s = arr.optString(it)
                val parts = s.split(":")
                if (parts.size == 2 &&
                    (parts[0].toLongOrNull() ?: 0) > 0 &&
                    (parts[1].toIntOrNull() ?: 0) > 0
                ) {
                    s
                } else {
                    null
                }
            }
        } catch (e: Exception) {
            emptyList()
        }
    }

    private fun addBlacklist(context: Context, target: Long, patch: Int) {
        val next = (blacklist(context) + "$target:$patch").distinct().sorted()
        File(dir(context), BLACKLIST).writeText(
            JSONObject().put("patches", JSONArray(next)).toString(),
        )
    }

    private fun targetOf(active: JSONObject, installedBase: Long): Long {
        val target = active.optLong("targetVersionCode", 0L)
        return if (target > 0) target else installedBase
    }

    /** active 是否适用于已装包：基线一致、flavor 一致、目标不降级。 */
    private fun activeValid(context: Context, active: JSONObject): Boolean {
        val installed = versionCodeOf(context)
        val patch = active.optInt("patch", 0)
        if (patch <= 0) return false
        if (active.optLong("baseVersionCode", -1L) != installed) return false
        if (active.optString("flavor", "") != flavorOf(context)) return false
        if (targetOf(active, installed) < installed) return false
        return true
    }

    private fun discardActive(context: Context, active: JSONObject?) {
        val rel = active?.optString("file", "").orEmpty()
        if (rel.isNotEmpty()) File(dir(context), rel).delete()
        val bundle = active?.optString("bundleDir", "").orEmpty()
        if (bundle.isNotEmpty()) File(dir(context), bundle).deleteRecursively()
        clearActive(context)
        runningPatch = 0
        runningTargetVersionCode = 0
        runningTargetVersion = ""
    }

    /**
     * 冷启动最早期（MainActivity.attachBaseContext）调用：
     * 记启动尝试、预加载补丁包原生库。任何失败回滚包内，
     * 热更新绝不挡启动。重复调用只跑一次。
     */
    fun beginBoot(context: Context) {
        if (countedThisProcess) return
        countedThisProcess = true
        try {
            val active = readActive(context) ?: return
            if (!activeValid(context, active)) {
                Log.i(TAG, "补丁与当前包不匹配，摘掉回包内")
                discardActive(context, active)
                return
            }
            val patch = active.optInt("patch", 0)
            val target = targetOf(active, versionCodeOf(context))
            val attempts = readAttempts(context) + 1
            // 真试满 MAX 次、再下一次启动才回滚：旧口径
            // attempts>=2 在第二次启动开头就回滚拉黑，等于
            // 只给一次机会——首启 20 秒确认窗内被系统/容器
            // 杀掉（没崩）就永久拉黑该补丁号，自动更新再也
            // 吃不到它（2026-12-29 群反馈同链）。
            if (attempts > MAX_BOOT_ATTEMPTS) {
                Log.e(TAG, "补丁$patch(目标$target) 连续 $attempts 次启动未确认，回滚包内")
                addBlacklist(context, target, patch)
                discardActive(context, active)
                return
            }
            File(dir(context), ATTEMPTS).writeText(attempts.toString())
            // 预加载补丁包原生库（清单顺序，libflutter 在前）：
            // System.load 绝对路径后，后续 loadLibrary 同
            // SONAME 复用已加载库，引擎/插件/Rust/QuickJS 等
            // 原生变更随补丁包生效。加载失败整包回滚拉黑，
            // 不让 Dart 新代码配旧原生半吊子运行。
            val libs = active.optJSONArray("nativeLibs")
            if (libs != null) {
                for (i in 0 until libs.length()) {
                    val rel = libs.optString(i)
                    val lib = File(dir(context), rel)
                    if (!lib.isFile || !isArm64Elf(lib)) {
                        throw UnsatisfiedLinkError("补丁原生库缺失/坏: $rel")
                    }
                    System.load(lib.absolutePath)
                    Log.i(TAG, "补丁原生库已预加载: $rel")
                }
            }
            runningPatch = patch
            runningTargetVersionCode = target
            runningTargetVersion = active.optString("targetVersion", "")
        } catch (e: Throwable) {
            Log.e(TAG, "补丁预加载失败，回滚包内", e)
            try {
                val active = readActive(context)
                if (active != null) {
                    addBlacklist(
                        context,
                        targetOf(active, versionCodeOf(context)),
                        active.optInt("patch", 0),
                    )
                    discardActive(context, active)
                }
            } catch (_: Throwable) {
            }
        }
    }

    /**
     * 引擎启动前调用：有可用 libapp 补丁回 shell 参数，
     * 否则 null 走包内（补丁包无 libapp 时原生/资产/Python/
     * dex 仍已生效，Dart 跑包内代码）。
     */
    fun shellArg(context: Context): String? {
        return try {
            beginBoot(context)
            val active = readActive(context) ?: return null
            if (!activeValid(context, active)) {
                discardActive(context, active)
                return null
            }
            val rel = active.optString("file", "")
            if (rel.isEmpty()) return null
            val lib = File(dir(context), rel)
            if (!lib.isFile || lib.length() == 0L) {
                discardActive(context, active)
                return null
            }
            if (active.optString("enc", "") == "hmenc1") {
                val plain = HardeningNative.decryptLibAppToShortWindow(
                    context,
                    lib.readBytes(),
                    "hotpatch-libapp",
                )
                if (plain == null) {
                    Log.w(TAG, "加密补丁短窗解密不可用，走包内")
                    return null
                }
                return "--aot-shared-library-name=${plain.absolutePath}"
            }
            "--aot-shared-library-name=${lib.absolutePath}"
        } catch (e: Throwable) {
            Log.w(TAG, "补丁判定失败，走包内代码", e)
            null
        }
    }

    /**
     * 动态加载补丁包 dex 入口插件（Kotlin/Java 新通道代码）：
     * 约定入口类 com.hongmeng.hotpatch.Entry 实现 FlutterPlugin，
     * 编译期只依赖 Flutter embedding 与已装基线已有类。
     * dex 文件落盘后已设只读（Android 动态代码加载要求）。
     * 失败记 dexError 并拉黑回滚（下次启动包内），本进程不崩。
     */
    /**
     * 补丁 dex 子优先加载器：hotpatch 入口/宿主与模块接口
     * 类先从补丁 dex 找，找不到再回落父加载器。整包同源
     * 编译进 APK 后，普通 DexClassLoader parent-first 会
     * 把补丁 dex 的同名新类遮蔽成包内旧类，宿主修复随
     * 补丁下发也永远不生效（2026-12-24 唱KTV 同错复盘）。
     * Flutter/Android 框架类不在子优先名单，照常父优先，
     * 接口身份不分裂。
     */
    private class PatchDexClassLoader(
        dexPath: String,
        optDir: String,
        parent: ClassLoader,
    ) : DexClassLoader(dexPath, optDir, null, parent) {
        override fun loadClass(name: String, resolve: Boolean): Class<*> {
            if (name.startsWith("com.hongmeng.hotpatch.") ||
                name.startsWith("com.fongmi.vodplus.module.")
            ) {
                synchronized(this) {
                    findLoadedClass(name)?.let { return it }
                    try {
                        val clazz = findClass(name)
                        if (resolve) resolveClass(clazz)
                        return clazz
                    } catch (_: ClassNotFoundException) {
                        // 补丁 dex 没有这个类，回落父加载器。
                    }
                }
            }
            return super.loadClass(name, resolve)
        }
    }

    /** 返回补丁 dex 是否已注册带 vpm 宿主的 Entry
     * （DEX_VERSION>=2），MainActivity 据此决定要不要
     * 再注册包内 VpmModuleHost 兜底，避免双注册分脑：
     * view factory 先注册者生效、channel 后注册者覆盖，
     * 两份宿主静态状态若类不同源就不共享。 */
    fun loadDexPlugins(context: Context, engine: FlutterEngine): Boolean {
        if (dexLoadedThisProcess) return dexVpmHostRegistered
        dexLoadedThisProcess = true
        try {
            val active = readActive(context) ?: return false
            if (!activeValid(context, active)) return false
            val dexArr = active.optJSONArray("dex") ?: return false
            if (dexArr.length() == 0) return false
            val paths = (0 until dexArr.length()).map {
                File(dir(context), dexArr.optString(it)).absolutePath
            }
            val optDir = File(dir(context), "dex-opt").apply { mkdirs() }
            val entryClass = try {
                val loader = PatchDexClassLoader(
                    paths.joinToString(File.pathSeparator),
                    optDir.absolutePath,
                    context.classLoader,
                )
                loader.loadClass(DEX_ENTRY_CLASS)
            } catch (e: Throwable) {
                // dex-opt 旧 oat 对不上/系统拒开 dex 文件时
                // 整份加载失败、VpmModuleHost 没注册，唱KTV
                // 与 MusicK 一起报宿主缺失（2026-12-24
                // 10:19/10:20 截图）。清缓存后改内存加载
                // dex 字节，不看文件权限与 oat，宿主照常
                // 注册；内存路再失败才走回滚拉黑。
                Log.w(TAG, "补丁 dex 文件加载失败，清 dex-opt 改内存加载", e)
                optDir.deleteRecursively()
                if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) throw e
                // direct buffer：只读堆 buffer 的 array() 会抛
                // ReadOnlyBufferException，内存加载兜底必死
                // （唱KTV dex 损坏同根，2026-12-24 群反馈）。
                val buffers = paths.map {
                    val bytes = File(it).readBytes()
                    ByteBuffer.allocateDirect(bytes.size).apply {
                        put(bytes)
                        flip()
                    }
                }.toTypedArray()
                InMemoryDexClassLoader(buffers, context.classLoader)
                    .loadClass(DEX_ENTRY_CLASS)
            }
            val instance = entryClass.getDeclaredConstructor().newInstance()
            if (instance is FlutterPlugin) {
                engine.plugins.add(instance)
                val version = try {
                    entryClass.getField("DEX_VERSION").getInt(null)
                } catch (_: Throwable) {
                    0
                }
                dexVpmHostRegistered = version >= 2
                Log.i(TAG, "补丁 dex 入口插件已注册: $DEX_ENTRY_CLASS v$version")
            } else {
                throw IllegalStateException("dex 入口未实现 FlutterPlugin")
            }
        } catch (e: Throwable) {
            dexError = e.message ?: e.toString()
            Log.e(TAG, "补丁 dex 加载失败，回滚拉黑", e)
            try {
                val active = readActive(context)
                if (active != null) {
                    addBlacklist(
                        context,
                        targetOf(active, versionCodeOf(context)),
                        active.optInt("patch", 0),
                    )
                    discardActive(context, active)
                }
            } catch (_: Throwable) {
            }
        }
        return dexVpmHostRegistered
    }

    /** 补丁包 Python 覆盖目录（sys.path 优先），没有回 null。 */
    fun pythonOverrideDir(context: Context): File? {
        return try {
            val active = readActive(context) ?: return null
            if (!activeValid(context, active)) return null
            val bundle = active.optString("bundleDir", "")
            if (bundle.isEmpty()) return null
            File(dir(context), "$bundle/python").takeIf { it.isDirectory }
        } catch (e: Throwable) {
            null
        }
    }

    /** Dart 稳定运行后确认启动成功，清启动尝试计数。 */
    fun confirmBoot(context: Context) {
        try {
            File(dir(context), ATTEMPTS).delete()
        } catch (e: Exception) {
            Log.w(TAG, "confirmBoot 清计数失败", e)
        }
    }

    private fun writeActive(context: Context, active: JSONObject): Boolean {
        val tmp = File(dir(context), "$ACTIVE.tmp")
        tmp.writeText(active.toString())
        val file = File(dir(context), ACTIVE)
        if (file.exists()) file.delete()
        return tmp.renameTo(file)
    }

    private fun cleanOldPatchDirs(context: Context, keep: String) {
        dir(context).listFiles()?.forEach { child ->
            if (child.isDirectory && child.name != keep && child.name != "dex-opt") {
                child.deleteRecursively()
            }
        }
    }

    /**
     * 落单 libapp 补丁：Dart 已验签名+SHA，原生再验 ELF，
     * 原子写 active.json（含目标版）。下次冷启动生效。
     */
    fun install(
        context: Context,
        patch: Int,
        baseVersionCode: Long,
        flavor: String,
        sha256: String,
        tempPath: String,
        enc: String = "",
        targetVersionCode: Long = 0,
        targetVersion: String = "",
    ): Boolean {
        val src = File(tempPath)
        if (!src.isFile || src.length() == 0L) return false
        if (baseVersionCode != versionCodeOf(context)) return false
        if (flavor != flavorOf(context)) return false
        val target = if (targetVersionCode > 0) targetVersionCode else baseVersionCode
        if (target < baseVersionCode) return false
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
        val rel = if (encrypted) "patch-$target-$patch/libapp.so.hmenc" else "patch-$target-$patch/libapp.so"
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
            .put("targetVersionCode", target)
            .put("targetVersion", targetVersion)
            .put("flavor", flavor)
            .put("sha256", sha256)
            .put("enc", if (encrypted) "hmenc1" else "")
            .put("file", rel)
        if (!writeActive(context, active)) return false
        File(dir(context), ATTEMPTS).delete()
        cleanOldPatchDirs(context, "patch-$target-$patch")
        Log.i(TAG, "补丁$patch(目标$target) 已落盘，重启生效")
        return true
    }

    private fun bundlePathAllowed(path: String): Boolean {
        if (path.isEmpty() || path.startsWith("/") || path.contains("\\")) {
            return false
        }
        val parts = path.split("/")
        if (parts.any { it.isEmpty() || it == "." || it == ".." }) return false
        if (path == "libapp.so") return true
        if (parts.size == 2 && parts[0] == "native" && path.endsWith(".so")) return true
        if (parts.size >= 2 && parts[0] == "assets") return true
        if (parts.size >= 2 && parts[0] == "python") return true
        if (parts.size == 2 && parts[0] == "dex" && path.endsWith(".dex")) return true
        if (parts.size == 2 && parts[0] == "exec") return true
        return false
    }

    /**
     * 落补丁包：Dart 已解包逐文件验 SHA 到临时目录，原生按
     * 清单路径白名单再验存在/ELF/dex 魔数，整目录原子改名
     * 到 bundle-<目标>-<补丁>，写 active.json。下次冷启动
     * beginBoot 预加载原生库、shellArg 加载 libapp、资产/
     * Python/dex 各走覆盖层。
     */
    fun installBundle(
        context: Context,
        patch: Int,
        baseVersionCode: Long,
        flavor: String,
        sha256: String,
        stagingPath: String,
        files: List<String>,
        targetVersionCode: Long = 0,
        targetVersion: String = "",
        permissions: List<String> = emptyList(),
    ): Boolean {
        if (baseVersionCode != versionCodeOf(context)) return false
        if (flavor != flavorOf(context)) return false
        val target = if (targetVersionCode > 0) targetVersionCode else baseVersionCode
        if (target < baseVersionCode || files.isEmpty()) return false
        val staging = File(stagingPath)
        if (!staging.isDirectory) return false
        for (path in files) {
            if (!bundlePathAllowed(path)) return false
            val f = File(staging, path)
            if (!f.isFile || f.length() == 0L) return false
            if (path.endsWith(".so") && !isArm64Elf(f)) return false
            if (path.endsWith(".dex") && !isDex(f)) return false
        }
        val bundleName = "bundle-$target-$patch"
        val dest = File(dir(context), bundleName)
        val tmpDest = File(dir(context), "$bundleName.tmp")
        tmpDest.deleteRecursively()
        if (!copyTree(staging, tmpDest, files)) {
            tmpDest.deleteRecursively()
            return false
        }
        // dex 只读（动态加载要求）、exec 可执行。
        for (path in files) {
            val f = File(tmpDest, path)
            if (path.startsWith("dex/")) f.setReadOnly()
            if (path.startsWith("exec/")) f.setExecutable(true, false)
        }
        dest.deleteRecursively()
        if (!tmpDest.renameTo(dest)) {
            tmpDest.deleteRecursively()
            return false
        }
        // 带 dex 落盘清 dex-opt 旧 oat（与 Dart 落盘后清同
        // 口径，原生后台落盘也走这里）：每包 dex 同名
        // classes.dex 共用 dex-opt，旧 oat 对不上新 dex 时
        // DexClassLoader 整份拒开、宿主没注册（补丁73定根）。
        if (files.any { it.startsWith("dex/") }) {
            File(dir(context), "dex-opt").deleteRecursively()
        }
        val nativeLibs = files.filter { it.startsWith("native/") }
            .map { "$bundleName/$it" }
        val dexFiles = files.filter { it.startsWith("dex/") }
            .map { "$bundleName/$it" }
        val active = JSONObject()
            .put("patch", patch)
            .put("baseVersionCode", baseVersionCode)
            .put("targetVersionCode", target)
            .put("targetVersion", targetVersion)
            .put("flavor", flavor)
            .put("sha256", sha256)
            .put("enc", "")
            .put(
                "file",
                if (files.contains("libapp.so")) "$bundleName/libapp.so" else "",
            )
            .put("bundleDir", bundleName)
            .put("nativeLibs", JSONArray(nativeLibs))
            .put("dex", JSONArray(dexFiles))
            .put("permissions", JSONArray(permissions))
        if (!writeActive(context, active)) return false
        File(dir(context), ATTEMPTS).delete()
        cleanOldPatchDirs(context, bundleName)
        Log.i(TAG, "补丁包$patch(目标$target, ${files.size}文件) 已落盘，重启生效")
        return true
    }

    private fun copyTree(srcRoot: File, destRoot: File, files: List<String>): Boolean {
        return try {
            for (path in files) {
                val src = File(srcRoot, path)
                val dest = File(destRoot, path)
                dest.parentFile?.mkdirs()
                src.inputStream().use { input ->
                    dest.outputStream().use { output -> input.copyTo(output) }
                }
            }
            true
        } catch (e: Exception) {
            Log.w(TAG, "补丁包拷贝失败", e)
            false
        }
    }

    fun rollback(context: Context) {
        HardeningNative.clearShortWindow(context)
        discardActive(context, readActive(context))
    }

    fun status(context: Context): Map<String, Any?> {
        val active = readActive(context)
        val valid = active != null && activeValid(context, active)
        val installed = versionCodeOf(context)
        val bundleRel = if (valid) active?.optString("bundleDir", "").orEmpty() else ""
        // 补丁声明权限与已装包清单声明核对：未声明的是系统
        // 硬边界，明示给 Dart 展示须整包，其余热更照常。
        val declared = try {
            val info = context.packageManager.getPackageInfo(
                context.packageName,
                PackageManager.GET_PERMISSIONS,
            )
            info.requestedPermissions?.toSet() ?: emptySet()
        } catch (e: Exception) {
            emptySet()
        }
        val wanted = mutableListOf<String>()
        val permArr = if (valid) active?.optJSONArray("permissions") else null
        if (permArr != null) {
            for (i in 0 until permArr.length()) wanted.add(permArr.optString(i))
        }
        return mapOf(
            "runningPatch" to runningPatch,
            "runningTargetVersionCode" to runningTargetVersionCode,
            "runningTargetVersion" to runningTargetVersion,
            "nextPatch" to if (valid) {
                active?.optInt("patch", 0)?.takeIf { it > 0 }
            } else {
                null
            },
            "nextTargetVersionCode" to if (valid && active != null) {
                targetOf(active, installed)
            } else {
                0L
            },
            "nextTargetVersion" to if (valid) {
                active?.optString("targetVersion", "") ?: ""
            } else {
                ""
            },
            "baseVersionCode" to installed,
            "flavor" to flavorOf(context),
            "blacklist" to blacklist(context),
            "bundleDir" to if (bundleRel.isNotEmpty()) {
                File(dir(context), bundleRel).absolutePath
            } else {
                ""
            },
            "missingPermissions" to wanted.filter { it !in declared },
            "dexError" to dexError,
        )
    }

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

    private fun isDex(file: File): Boolean {
        return try {
            val head = ByteArray(4)
            val read = file.inputStream().use { it.read(head) }
            read == 4 &&
                head[0] == 'd'.code.toByte() &&
                head[1] == 'e'.code.toByte() &&
                head[2] == 'x'.code.toByte() &&
                head[3] == 0x0A.toByte()
        } catch (e: Exception) {
            false
        }
    }
}

/** 通道 fqapp/hot_patch：status/install/installBundle/confirmBoot/rollback。 */
class HotPatchPlugin : FlutterPlugin, MethodChannel.MethodCallHandler {
    private lateinit var channel: MethodChannel
    private var context: Context? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        channel = MethodChannel(binding.binaryMessenger, "fqapp/hot_patch")
        channel.setMethodCallHandler(this)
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
                        targetVersionCode = (call.argument<Number>(
                            "targetVersionCode",
                        )?.toLong() ?: 0L),
                        targetVersion = call.argument<String>("targetVersion")
                            .orEmpty(),
                    )
                    result.success(ok)
                }
                "installBundle" -> {
                    val ok = HotPatchStore.installBundle(
                        ctx,
                        patch = call.argument<Int>("patch") ?: 0,
                        baseVersionCode = (call.argument<Number>("baseVersionCode")
                            ?.toLong() ?: -1L),
                        flavor = call.argument<String>("flavor").orEmpty(),
                        sha256 = call.argument<String>("sha256").orEmpty(),
                        stagingPath = call.argument<String>("path").orEmpty(),
                        files = call.argument<List<String>>("files")
                            ?: emptyList(),
                        targetVersionCode = (call.argument<Number>(
                            "targetVersionCode",
                        )?.toLong() ?: 0L),
                        targetVersion = call.argument<String>("targetVersion")
                            .orEmpty(),
                        permissions = call.argument<List<String>>("permissions")
                            ?: emptyList(),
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
