package com.hongmeng.fanqie

import android.app.AlarmManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.PowerManager
import android.os.SystemClock
import android.util.Base64
import android.util.Log
import java.io.File
import java.net.HttpURLConnection
import java.net.URL
import java.security.KeyFactory
import java.security.MessageDigest
import java.security.Signature
import java.security.spec.ECGenParameterSpec
import java.security.spec.ECParameterSpec
import java.security.spec.ECPoint
import java.security.spec.ECPublicKeySpec
import java.security.AlgorithmParameters
import java.util.zip.ZipFile
import org.json.JSONObject

/**
 * 热补丁原生后台推送下载（2026-12-18 用户令「热更新补丁要自动
 * 推送给 app 自动后台下载」「仓库要推送更新包」）：无 FCM 真推送，
 * 原生闹钟每 15 分钟唤醒进程查仓库推送信号 latest.json，见新
 * 补丁号拉清单（四路竞速取最新）、验 ECDSA 签名+大小+SHA-256、
 * 镜像优先下载落盘，下次打开 Dart 侧见待重启补丁立即弹窗显示
 * 更新内容。Dart 定时器在后台/息屏/进程被杀时不跑，这条原生链
 * 补上；须随整包生效，热补丁带不了。
 */
object HotPatchBackground {
    private const val TAG = "HotPatchBg"
    private const val INTERVAL_MS = 15L * 60L * 1000L
    private const val FLUTTER_VERSION = "3.50.0"
    private val SIGNAL_URLS = listOf(
        "https://raw.githubusercontent.com/hoyittvggfh45/fanren-apk-plugins/main/hotpatch/latest.json",
        "https://cdn.jsdelivr.net/gh/hoyittvggfh45/fanren-apk-plugins@main/hotpatch/latest.json",
        "https://gh-proxy.com/https://raw.githubusercontent.com/hoyittvggfh45/fanren-apk-plugins/main/hotpatch/latest.json",
        "https://gh-proxy.playdreamer.cn/https://raw.githubusercontent.com/hoyittvggfh45/fanren-apk-plugins/main/hotpatch/latest.json",
    )
    private val MANIFEST_URLS = listOf(
        "https://raw.githubusercontent.com/hoyittvggfh45/fanren-apk-plugins/main/hotpatch/manifest.json",
        "https://cdn.jsdelivr.net/gh/hoyittvggfh45/fanren-apk-plugins@main/hotpatch/manifest.json",
        "https://gh-proxy.com/https://raw.githubusercontent.com/hoyittvggfh45/fanren-apk-plugins/main/hotpatch/manifest.json",
        "https://gh-proxy.playdreamer.cn/https://raw.githubusercontent.com/hoyittvggfh45/fanren-apk-plugins/main/hotpatch/manifest.json",
    )

    fun schedule(context: Context) {
        try {
            val alarm = context.getSystemService(Context.ALARM_SERVICE) as AlarmManager
            val intent = Intent(context, HotPatchAlarmReceiver::class.java)
            val pending = PendingIntent.getBroadcast(
                context, 148001, intent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
            alarm.setAndAllowWhileIdle(
                AlarmManager.ELAPSED_REALTIME_WAKEUP,
                SystemClock.elapsedRealtime() + INTERVAL_MS,
                pending,
            )
        } catch (e: Exception) {
            Log.w(TAG, "闹钟排程失败", e)
        }
    }

    private fun fetchText(url: String, timeoutMs: Int = 20000): String? {
        return try {
            // jsDelivr @main 边缘缓存滞后数小时（2026-12-24
            // raw 补丁78、jsDelivr 停补丁73），带 5 分钟桶
            // 查询串绕旧缓存，与 Dart 侧 hotPatchCacheBustUrl 同口径。
            val effective = if (url.contains("cdn.jsdelivr.net")) {
                val bucket = System.currentTimeMillis() / (5L * 60L * 1000L)
                if (url.contains("?")) "$url&v=$bucket" else "$url?v=$bucket"
            } else {
                url
            }
            val conn = URL(effective).openConnection() as HttpURLConnection
            conn.connectTimeout = timeoutMs
            conn.readTimeout = timeoutMs
            conn.setRequestProperty("Cache-Control", "no-cache")
            if (conn.responseCode != 200) {
                conn.disconnect()
                null
            } else {
                conn.inputStream.bufferedReader().use { it.readText() }
            }
        } catch (e: Exception) {
            null
        }
    }

    /** 条目/信号是否适用于已装基线：带 min/max 认范围（上界
     * 缺省认目标版），不带认 baseVersionCode 精确相等。与 Dart
     * HotPatchEntry.appliesToBase 同口径。 */
    private fun appliesToBase(json: JSONObject, base: Long): Boolean {
        val min = json.optLong("minBaseVersionCode")
        val max = json.optLong("maxBaseVersionCode")
        if (min <= 0 && max <= 0) {
            return json.optLong("baseVersionCode") == base
        }
        if (min > 0 && base < min) return false
        val effectiveMax = if (max > 0) max
        else json.optLong("targetVersionCode")
            .takeIf { it > 0 } ?: json.optLong("baseVersionCode")
        return base <= effectiveMax
    }

    /** 查信号+清单，有新补丁就下载落盘。已下载/已应用不重复下。 */
    fun checkAndDownload(context: Context) {
        // 听书在播标记新鲜时整轮跳过（随下一整包）：闹钟唤醒+
        // 四路查信号+下载叠在听书上是「听一段时间就重启」的
        // 定时触发之一，Dart 侧防护认不到原生链。标记由 Dart
        // 在播心跳落 SharedPreferences，暂停/关闭即清。
        try {
            val prefs = context.getSharedPreferences(
                "FlutterSharedPreferences", Context.MODE_PRIVATE,
            )
            val raw = prefs.getString(
                "flutter.listening_restore_marker_v1", null,
            )
            if (raw != null) {
                val atMs = JSONObject(raw).optLong("atMs")
                if (atMs > 0 &&
                    System.currentTimeMillis() - atMs < 2L * 60L * 60L * 1000L
                ) {
                    return
                }
            }
        } catch (_: Exception) {
        }
        val status = HotPatchStore.status(context)
        val base = HotPatchStore.versionCodeOf(context)
        val installed = maxOf(
            (status["runningPatch"] as? Int) ?: 0,
            (status["nextPatch"] as? Int) ?: 0,
        )
        // 推送信号四路取最大号；信号不比已装新直接收工省流量。
        // 信号 baseVersionCode 恒为范围下界（151），适用认
        // min/max 范围+perBase，旧口径只认基线相等时 152-154
        // 信号恒 0（靠清单兜底才没全断）。
        var signal = 0
        for (url in SIGNAL_URLS) {
            val text = fetchText(url, 15000) ?: continue
            try {
                val json = JSONObject(text)
                if (appliesToBase(json, base)) {
                    val perBase = json.optJSONObject("perBase")
                    val patch = perBase?.optInt(base.toString(), 0)
                        ?.takeIf { it > 0 } ?: json.optInt("patch")
                    signal = maxOf(signal, patch)
                }
            } catch (_: Exception) {
            }
        }
        if (signal in 1..installed) return
        // 清单四路取补丁号最新的一份，防 jsDelivr 旧缓存挡新补丁。
        var best: JSONObject? = null
        var bestPatch = installed
        val blacklist = HotPatchStore.blacklist(context).toSet()
        for (url in MANIFEST_URLS) {
            val text = fetchText(url, 30000) ?: continue
            try {
                val patches = JSONObject(text).optJSONArray("patches") ?: continue
                for (i in 0 until patches.length()) {
                    val e = patches.optJSONObject(i) ?: continue
                    if (e.optString("flavor") != "auth") continue
                    // 条目 baseVersionCode 恒范围下界 151，适用认
                    // min/max 范围；旧口径认相等时 152-154 后台
                    // 清单条目全被跳过、后台永远下不到补丁。
                    if (!appliesToBase(e, base)) continue
                    if (e.optString("flutter") != FLUTTER_VERSION) continue
                    val patch = e.optInt("patch")
                    val target = e.optLong("targetVersionCode").takeIf { it > 0 } ?: base
                    if (patch <= bestPatch || blacklist.contains("$target:$patch")) continue
                    if (!verifyEntry(e)) continue
                    best = e
                    bestPatch = patch
                }
            } catch (_: Exception) {
            }
        }
        val entry = best ?: return
        downloadAndInstall(context, entry)
    }

    private fun entryUrls(e: JSONObject): List<String> {
        val urls = mutableListOf(e.optString("url"))
        val mirrors = e.optJSONArray("mirrors")
        if (mirrors != null) {
            for (i in 0 until mirrors.length()) urls.add(mirrors.optString(i))
        }
        return urls.filter { it.isNotEmpty() }
    }

    private fun urlAllowed(url: String): Boolean {
        if (!url.startsWith("https://")) return false
        val host = try {
            URL(url).host
        } catch (_: Exception) {
            return false
        }
        val hosts = setOf(
            "github.com", "raw.githubusercontent.com", "cdn.jsdelivr.net",
            "gh-proxy.com", "gh-proxy.org", "gh-proxy.playdreamer.cn",
        )
        return hosts.contains(host) &&
            (url.contains("hoyittvggfh45/fanren-apk-plugins") ||
                url.contains("hoyittvggfh45/wanyuan-tongguan"))
    }

    /** ECDSA P-256 验清单条目签名，与 Dart 侧同公钥同原文双认。 */
    private fun verifyEntry(e: JSONObject): Boolean {
        val urls = entryUrls(e)
        if (urls.isEmpty() || !urls.all { urlAllowed(it) }) return false
        val sigB64 = e.optString("sig")
        if (sigB64.isEmpty()) {
            return e.optLong("baseVersionCode") == 202612148L && e.optInt("patch") <= 4
        }
        return try {
            val raw = Base64.decode(sigB64, Base64.URL_SAFE or Base64.NO_WRAP)
            if (raw.size != 64) return false
            val params = AlgorithmParameters.getInstance("EC").apply {
                init(ECGenParameterSpec("secp256r1"))
            }.getParameterSpec(ECParameterSpec::class.java)
            fun coord(b64: String): java.math.BigInteger {
                val bytes = Base64.decode(b64, Base64.URL_SAFE or Base64.NO_WRAP)
                return java.math.BigInteger(1, bytes)
            }
            val point = ECPoint(
                coord("LZFY8BuqozDd9bf26xuSSG7TxARLWFULaaVwuNNzdKw"),
                coord("OCCK1CnaHGQeCfUnm_9HexuJceOX2i6IuyXIL0nJKcE"),
            )
            val key = KeyFactory.getInstance("EC")
                .generatePublic(ECPublicKeySpec(point, params))
            val der = rawToDer(raw)
            fun canonical(withNotes: Boolean): String {
                val lines = mutableListOf(
                    "hotpatch-v1", e.optString("flavor"),
                    e.optLong("baseVersionCode").toString(),
                    e.optInt("patch").toString(), e.optString("flutter"),
                    e.optString("sha256").lowercase(),
                    e.optLong("size").toString(),
                )
                lines.addAll(urls)
                if (withNotes) lines.add(e.optString("notes"))
                return lines.joinToString("\n")
            }
            // 带范围/目标版/bundle 文件清单的条目签的是 v3
            // 原文（与 Dart hotPatchEntryCanonicalV3 同口径）。
            // 旧口径原生只认 v1，151-154 范围 bundle 条目
            // 验签恒失败、后台闹钟永远下不到补丁（2026-12-29
            // 群反馈 92 起不自动热更新定根之一，Dart 前台链
            // 被听书暂停会话挡住时后台链也救不回来）。
            fun canonicalV3(): String {
                val lines = mutableListOf(
                    "hotpatch-v3", e.optString("flavor"),
                    e.optLong("baseVersionCode").toString(),
                    e.optInt("patch").toString(), e.optString("flutter"),
                    e.optString("sha256").lowercase(),
                    e.optLong("size").toString(),
                )
                lines.addAll(urls)
                lines.add(e.optString("notes"))
                lines.add(e.optString("enc"))
                lines.add(e.optString("plainSha256").lowercase())
                lines.add(e.optLong("plainSize").toString())
                lines.add(e.optLong("minBaseVersionCode").toString())
                lines.add(e.optLong("maxBaseVersionCode").toString())
                lines.add(e.optString("targetVersion"))
                lines.add(e.optLong("targetVersionCode").toString())
                lines.add(e.optString("kind"))
                val files = e.optJSONArray("files")
                if (files != null) {
                    for (i in 0 until files.length()) {
                        val f = files.optJSONObject(i) ?: continue
                        lines.add(
                            "${f.optString("path")}:" +
                                "${f.optString("sha256").lowercase()}:" +
                                f.optLong("size"),
                        )
                    }
                }
                val perms = e.optJSONArray("permissions")
                if (perms != null) {
                    for (i in 0 until perms.length()) {
                        lines.add("perm:${perms.optString(i)}")
                    }
                }
                return lines.joinToString("\n")
            }
            val hasV3 = e.optLong("minBaseVersionCode") > 0 ||
                e.optLong("maxBaseVersionCode") > 0 ||
                e.optLong("targetVersionCode") > 0 ||
                e.optString("targetVersion").isNotEmpty() ||
                e.optString("kind").isNotEmpty() ||
                (e.optJSONArray("files")?.length() ?: 0) > 0 ||
                (e.optJSONArray("permissions")?.length() ?: 0) > 0
            val candidates = if (hasV3) {
                listOf(canonicalV3())
            } else {
                listOf(canonical(true), canonical(false))
            }
            candidates.any { text ->
                val verifier = Signature.getInstance("SHA256withECDSA")
                verifier.initVerify(key)
                verifier.update(text.toByteArray(Charsets.UTF_8))
                verifier.verify(der)
            }
        } catch (ex: Exception) {
            Log.w(TAG, "验签失败", ex)
            false
        }
    }

    private fun rawToDer(raw: ByteArray): ByteArray {
        fun intBytes(part: ByteArray): ByteArray {
            var start = 0
            while (start < part.size - 1 && part[start] == 0.toByte()) start++
            val trimmed = part.copyOfRange(start, part.size)
            return if (trimmed[0].toInt() and 0x80 != 0) {
                byteArrayOf(0) + trimmed
            } else {
                trimmed
            }
        }
        val r = intBytes(raw.copyOfRange(0, 32))
        val s = intBytes(raw.copyOfRange(32, 64))
        val body = byteArrayOf(0x02, r.size.toByte()) + r +
            byteArrayOf(0x02, s.size.toByte()) + s
        return byteArrayOf(0x30, body.size.toByte()) + body
    }

    private fun downloadAndInstall(context: Context, entry: JSONObject) {
        val patch = entry.optInt("patch")
        val size = entry.optLong("size")
        val sha = entry.optString("sha256").lowercase()
        if (size <= 0 || sha.length != 64) return
        val urls = entryUrls(entry)
        val candidates = mutableListOf<String>()
        candidates.addAll(urls.drop(1))
        for (u in urls) {
            val bare = u.replace(Regex("^https://gh-proxy[^/]*/"), "")
            if (bare.startsWith("https://github.com/")) {
                candidates.add("https://gh-proxy.playdreamer.cn/$bare")
                candidates.add("https://gh-proxy.com/$bare")
                candidates.add("https://gh-proxy.org/$bare")
            }
        }
        candidates.addAll(urls)
        val tmp = File(context.cacheDir, "hotpatch-bg-$patch.so")
        for (url in candidates.distinct()) {
            try {
                val conn = URL(url).openConnection() as HttpURLConnection
                conn.connectTimeout = 20000
                conn.readTimeout = 30000
                if (conn.responseCode != 200) {
                    conn.disconnect()
                    continue
                }
                var received = 0L
                conn.inputStream.use { input ->
                    tmp.outputStream().use { output ->
                        val buf = ByteArray(64 * 1024)
                        while (true) {
                            val n = input.read(buf)
                            if (n < 0) break
                            received += n
                            if (received > size) throw IllegalStateException("超大小")
                            output.write(buf, 0, n)
                        }
                    }
                }
                if (tmp.length() != size) continue
                val digest = MessageDigest.getInstance("SHA-256")
                tmp.inputStream().use { input ->
                    val buf = ByteArray(64 * 1024)
                    while (true) {
                        val n = input.read(buf)
                        if (n < 0) break
                        digest.update(buf, 0, n)
                    }
                }
                val hex = digest.digest().joinToString("") { "%02x".format(it) }
                if (hex != sha) continue
                // 现行补丁全是 bundle 包：旧口径只会单 libapp
                // install（拿 zip 当 ELF 验必失败）且传条目
                // baseVersionCode=151 与已装 154 不等，后台
                // 下载从没落盘成功过。bundle 走解包逐件验
                // 哈希+继承未变件+installBundle，基线传已装
                // 基线与 Dart 路同口径。
                val installedBase = HotPatchStore.versionCodeOf(context)
                val ok = if (entry.optString("kind") == "bundle") {
                    installBundleFromZip(context, entry, tmp, installedBase)
                } else {
                    HotPatchStore.install(
                        context, patch, installedBase,
                        entry.optString("flavor"), sha, tmp.absolutePath,
                        targetVersionCode = entry.optLong("targetVersionCode"),
                        targetVersion = entry.optString("targetVersion"),
                    )
                }
                Log.i(TAG, "后台补丁$patch 下载落盘 ok=$ok")
                tmp.delete()
                if (ok) return
            } catch (e: Exception) {
                Log.w(TAG, "后台下载换路 $url", e)
                tmp.delete()
            }
        }
    }

    /** bundle 包后台落盘：按清单 files 逐件解包验大小+SHA，
     * 继承现行 bundle 未变 native/dex/assets（瘦身口径与
     * Dart hotPatchCarryOverPaths 一致，exec/python 不继承
     * 防已删模块复活，旧双份 assets 归一单份），再交
     * installBundle 原子落盘。任一件不过整包不落。 */
    private fun installBundleFromZip(
        context: Context,
        entry: JSONObject,
        zipFile: File,
        installedBase: Long,
    ): Boolean {
        val patch = entry.optInt("patch")
        val specs = entry.optJSONArray("files") ?: return false
        if (specs.length() == 0) return false
        val staging = File(context.cacheDir, "hotpatch-bg-bundle-$patch")
        staging.deleteRecursively()
        staging.mkdirs()
        try {
            val landed = mutableListOf<String>()
            ZipFile(zipFile).use { zip ->
                for (i in 0 until specs.length()) {
                    val spec = specs.optJSONObject(i) ?: return false
                    val path = spec.optString("path")
                    val member = zip.getEntry(path) ?: return false
                    val target = File(staging, path)
                    // zip slip 防护：落点必须在 staging 内。
                    if (!target.canonicalPath.startsWith(
                            staging.canonicalPath + File.separator,
                        )
                    ) {
                        return false
                    }
                    target.parentFile?.mkdirs()
                    val digest = MessageDigest.getInstance("SHA-256")
                    var received = 0L
                    zip.getInputStream(member).use { input ->
                        target.outputStream().use { output ->
                            val buf = ByteArray(64 * 1024)
                            while (true) {
                                val n = input.read(buf)
                                if (n < 0) break
                                received += n
                                digest.update(buf, 0, n)
                                output.write(buf, 0, n)
                            }
                        }
                    }
                    val hex = digest.digest()
                        .joinToString("") { "%02x".format(it) }
                    if (received != spec.optLong("size") ||
                        hex != spec.optString("sha256").lowercase()
                    ) {
                        Log.w(TAG, "后台 bundle 件校验不过 $path")
                        return false
                    }
                    landed.add(path)
                }
            }
            // 继承未变持久件：现行 bundle 根由 status 登记。
            val prevBundle = HotPatchStore.status(context)["bundleDir"]
                as? String
            if (!prevBundle.isNullOrEmpty()) {
                val prevRoot = File(prevBundle)
                if (prevRoot.isDirectory &&
                    prevRoot.canonicalPath != staging.canonicalPath
                ) {
                    val landedSet = landed.toSet()
                    prevRoot.walkTopDown().filter { it.isFile }
                        .forEach { src ->
                            val raw = src.relativeTo(prevRoot).path
                                .replace('\\', '/')
                            var path = raw
                            while (path.startsWith("assets/assets/")) {
                                path = path.removePrefix("assets/")
                            }
                            val parts = path.split("/")
                            val inherit =
                                (parts.size == 2 && parts[0] == "native") ||
                                    (parts.size == 2 && parts[0] == "dex") ||
                                    (parts.size >= 2 && parts[0] == "assets")
                            if (!inherit || path in landedSet ||
                                src.length() == 0L
                            ) {
                                return@forEach
                            }
                            try {
                                val target = File(staging, path)
                                target.parentFile?.mkdirs()
                                src.inputStream().use { input ->
                                    target.outputStream().use { output ->
                                        input.copyTo(output)
                                    }
                                }
                                landed.add(path)
                            } catch (e: Exception) {
                                Log.w(TAG, "后台继承件失败 $path", e)
                            }
                        }
                }
            }
            val permissions = mutableListOf<String>()
            val permArr = entry.optJSONArray("permissions")
            if (permArr != null) {
                for (i in 0 until permArr.length()) {
                    permissions.add(permArr.optString(i))
                }
            }
            return HotPatchStore.installBundle(
                context, patch, installedBase,
                entry.optString("flavor"),
                entry.optString("sha256").lowercase(),
                staging.absolutePath, landed,
                targetVersionCode = entry.optLong("targetVersionCode"),
                targetVersion = entry.optString("targetVersion"),
                permissions = permissions,
            )
        } finally {
            staging.deleteRecursively()
        }
    }
}

/** 闹钟接收器：唤醒后后台线程查信号下载，完了排下一轮。 */
class HotPatchAlarmReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent?) {
        val pending = goAsync()
        val appContext = context.applicationContext
        Thread {
            val pm = appContext.getSystemService(Context.POWER_SERVICE) as PowerManager
            val lock = pm.newWakeLock(
                PowerManager.PARTIAL_WAKE_LOCK, "hongmeng:hotpatch-bg",
            )
            try {
                lock.acquire(10L * 60L * 1000L)
                HotPatchBackground.checkAndDownload(appContext)
            } catch (e: Exception) {
                Log.w("HotPatchBg", "后台检查失败", e)
            } finally {
                if (lock.isHeld) lock.release()
                HotPatchBackground.schedule(appContext)
                pending.finish()
            }
        }.start()
    }
}

/** 开机后恢复闹钟排程。 */
class HotPatchBootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent?) {
        HotPatchBackground.schedule(context.applicationContext)
    }
}
