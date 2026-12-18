package com.hongmeng.fanqie

import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import android.os.Debug
import android.util.Log
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.security.MessageDigest
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/**
 * 壳加密加固原生侧（2026-12-18 A 档 + B 精简版，方案见
 * shell_hardening_20261218/REPORT.md）：
 * - 密钥分片：本文件只存掩码分片（非明文），Dart 侧另一份，
 *   运行时异或重组主密钥；主密钥本体只在签名备份目录。
 * - 完整性自检：签名指纹 + libapp.so/dex 哈希 + 软检测信号，
 *   只回 Dart 记录降级，永不硬杀（卓易通容器特征像注入，
 *   硬杀必误杀真机）。
 * - B 精简版 libapp 加密存放：开关默认关（SharedPreferences
 *   hm_libapp_enc 默认 false，无界面入口），开启且加密资产/
 *   加密补丁在场时解密到私有目录短窗文件交引擎加载，任何
 *   失败回落包内明文 libapp，绝不挡启动。卓易通兼容未真机
 *   验前不许默认开。
 */
object HardeningNative {
    private const val TAG = "Hardening"
    const val PREF_LIBAPP_ENC = "hm_libapp_enc"

    // 掩码分片（非明文）：与 Dart 侧分片异或重组主密钥。
    private val maskedShardA = byteArrayOf(-45,64,-113,103,18,-63,86,-61,0,21,28,-6,-24,-68,120,31,-59,-106,-92,23,110,-92,-34,118,-67,-30,71,-3,-75,-28,3,-35)
    private val maskedShardB = byteArrayOf(88,121,-109,-15,6,-100,38,-32,77,30,-12,-71,-42,-52,-92,53,46,-119,-11,113,91,-110,-128,0,-123,122,-56,83,27,23,-9,-12)

    /** 回 Dart 的掩码 B 分片（通道里也不走明文分片）。 */
    fun maskedShardBForDart(): ByteArray = maskedShardB.copyOf()

    private fun unmask(masked: ByteArray, seed: String): ByteArray {
        val out = ByteArray(masked.size)
        var offset = 0
        var counter = 0
        val md = MessageDigest.getInstance("SHA-256")
        while (offset < masked.size) {
            md.reset()
            md.update(seed.toByteArray(Charsets.UTF_8))
            md.update(
                byteArrayOf(
                    (counter and 0xff).toByte(),
                    ((counter shr 8) and 0xff).toByte(),
                    ((counter shr 16) and 0xff).toByte(),
                    ((counter shr 24) and 0xff).toByte(),
                ),
            )
            val block = md.digest()
            var i = 0
            while (i < block.size && offset < masked.size) {
                out[offset] = (masked[offset].toInt() xor block[i].toInt()).toByte()
                offset++
                i++
            }
            counter++
        }
        return out
    }

    private fun masterKey(): ByteArray {
        val a = unmask(maskedShardA, "hm-mask-native-a-v1")
        val b = unmask(maskedShardB, "hm-mask-native-b-v1")
        return ByteArray(32) { i -> (a[i].toInt() xor b[i].toInt()).toByte() }
    }

    fun isContainer(head: ByteArray): Boolean {
        if (head.size < 45) return false
        val magic = byteArrayOf(0x48, 0x4D, 0x45, 0x4E, 0x43, 0x31, 0, 0)
        for (i in magic.indices) if (head[i] != magic[i]) return false
        return head[8].toInt() == 1
    }

    /** 解 HMENC1 容器（AES-256-GCM，purpose 进 AAD）。失败回 null。 */
    fun decryptContainer(bytes: ByteArray, purpose: String): ByteArray? {
        if (!isContainer(bytes)) return null
        return try {
            val nonce = bytes.copyOfRange(17, 29)
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(
                Cipher.DECRYPT_MODE,
                SecretKeySpec(masterKey(), "AES"),
                GCMParameterSpec(128, nonce),
            )
            cipher.updateAAD(purpose.toByteArray(Charsets.UTF_8))
            cipher.doFinal(bytes, 29, bytes.size - 29)
        } catch (e: Exception) {
            Log.w(TAG, "容器解密失败 purpose=$purpose", e)
            null
        }
    }

    fun libAppEncEnabled(context: Context): Boolean =
        context.getSharedPreferences("hardening", Context.MODE_PRIVATE)
            .getBoolean(PREF_LIBAPP_ENC, false)

    /**
     * B 精简版短窗解密：加密 libapp（资产或补丁文件）解密到
     * filesDir/hardening_run/libapp.so 交引擎。调用方负责在
     * 下次启动/确认后清窗。任何失败回 null 走包内明文。
     */
    fun decryptLibAppToShortWindow(
        context: Context,
        encrypted: ByteArray,
        purpose: String,
    ): File? {
        if (!libAppEncEnabled(context)) return null
        val plain = decryptContainer(encrypted, purpose) ?: return null
        if (!isArm64Elf(plain)) return null
        return try {
            val dir = File(context.filesDir, "hardening_run").apply { mkdirs() }
            val dest = File(dir, "libapp.so")
            val tmp = File(dir, "libapp.so.tmp")
            tmp.writeBytes(plain)
            tmp.setReadable(true, true)
            tmp.setExecutable(true, true)
            if (dest.exists()) dest.delete()
            if (!tmp.renameTo(dest)) {
                tmp.delete()
                return null
            }
            Log.i(TAG, "B档短窗解密完成 ${plain.size} B（默认关，手动开启）")
            dest
        } catch (e: Exception) {
            Log.w(TAG, "B档短窗解密落盘失败，回落包内", e)
            null
        }
    }

    fun clearShortWindow(context: Context) {
        try {
            File(context.filesDir, "hardening_run").deleteRecursively()
        } catch (_: Exception) {
        }
    }

    private fun isArm64Elf(head: ByteArray): Boolean {
        if (head.size < 20) return false
        if (head[0] != 0x7F.toByte() || head[1] != 'E'.code.toByte() ||
            head[2] != 'L'.code.toByte() || head[3] != 'F'.code.toByte()
        ) {
            return false
        }
        if (head[4] != 2.toByte() || head[5] != 1.toByte()) return false
        val machine = (head[18].toInt() and 0xFF) or ((head[19].toInt() and 0xFF) shl 8)
        return machine == 183
    }

    private fun sha256Hex(bytes: ByteArray): String =
        MessageDigest.getInstance("SHA-256").digest(bytes)
            .joinToString("") { "%02x".format(it) }

    private fun sha256File(file: File): String? = try {
        val md = MessageDigest.getInstance("SHA-256")
        file.inputStream().use { input ->
            val buf = ByteArray(64 * 1024)
            while (true) {
                val n = input.read(buf)
                if (n <= 0) break
                md.update(buf, 0, n)
            }
        }
        md.digest().joinToString("") { "%02x".format(it) }
    } catch (_: Exception) {
        null
    }

    fun integrity(context: Context): Map<String, Any?> {
        val signatures = mutableListOf<String>()
        try {
            val pm = context.packageManager
            val pkg = context.packageName
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                val info = pm.getPackageInfo(pkg, PackageManager.GET_SIGNING_CERTIFICATES)
                info.signingInfo?.let { si ->
                    (si.signingCertificateHistory?.toList()
                        ?: si.apkContentsSigners?.toList()
                        ?: emptyList()).forEach { signatures.add(sha256Hex(it.toByteArray())) }
                }
            } else {
                @Suppress("DEPRECATION")
                pm.getPackageInfo(pkg, PackageManager.GET_SIGNATURES)
                    .signatures?.forEach { signatures.add(sha256Hex(it.toByteArray())) }
            }
        } catch (e: Exception) {
            Log.w(TAG, "签名指纹读取失败", e)
        }
        val hashes = mutableMapOf<String, String>()
        try {
            val nativeDir = context.applicationInfo.nativeLibraryDir
            if (!nativeDir.isNullOrEmpty()) {
                sha256File(File(nativeDir, "libapp.so"))?.let { hashes["libapp.so"] = it }
                sha256File(File(nativeDir, "libflutter.so"))?.let { hashes["libflutter.so"] = it }
            }
            context.applicationInfo.sourceDir?.let { src ->
                sha256File(File(src))?.let { hashes["base.apk"] = it }
            }
        } catch (e: Exception) {
            Log.w(TAG, "关键文件哈希失败", e)
        }
        return mapOf(
            "signatures" to signatures.distinct(),
            "fileHashes" to hashes,
            "signals" to softSignals(context),
            "libAppEncEnabled" to libAppEncEnabled(context),
        )
    }

    /**
     * root/Frida/注入软检测：只回信号给 Dart 打分记录。
     * 卓易通容器自身的虚拟化特征不计入（不查容器包名/挂载），
     * 只认明确的 frida/xposed/root 痕迹，防误杀真机。
     */
    fun softSignals(context: Context): Map<String, Any?> {
        var tracerPid = 0
        try {
            File("/proc/self/status").forEachLine { line ->
                if (line.startsWith("TracerPid:")) {
                    tracerPid = line.substringAfter(":").trim().toIntOrNull() ?: 0
                }
            }
        } catch (_: Exception) {
        }
        var frida = false
        var xposed = false
        try {
            File("/proc/self/maps").forEachLine { line ->
                val lower = line.lowercase()
                if (lower.contains("frida") || lower.contains("gum-js-loop")) frida = true
                if (lower.contains("xposed") || lower.contains("lsposed")) xposed = true
            }
        } catch (_: Exception) {
        }
        if (!frida) {
            frida = listOf(
                "/data/local/tmp/frida-server",
                "/data/local/tmp/re.frida.server",
            ).any { File(it).exists() }
        }
        val root = listOf(
            "/system/bin/su", "/system/xbin/su", "/sbin/su",
            "/data/local/bin/su", "/system/app/Superuser.apk",
            "/system/app/Magisk.apk",
        ).any { File(it).exists() } ||
            (Build.TAGS?.contains("test-keys") == true)
        val emulator = Build.FINGERPRINT.startsWith("generic") ||
            Build.MODEL.contains("Emulator") ||
            Build.MANUFACTURER.contains("Genymotion") ||
            Build.HARDWARE.contains("ranchu") ||
            Build.HARDWARE.contains("goldfish")
        return mapOf(
            "debugger" to Debug.isDebuggerConnected(),
            "tracerPid" to tracerPid,
            "frida" to frida,
            "xposed" to xposed,
            "root" to root,
            "emulator" to emulator,
            "testKeys" to (Build.TAGS?.contains("test-keys") == true),
        )
    }
}

/** 通道 fqapp/hardening：shardB/integrity。 */
class HardeningPlugin : FlutterPlugin, MethodChannel.MethodCallHandler {
    private lateinit var channel: MethodChannel
    private var context: Context? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        channel = MethodChannel(binding.binaryMessenger, "fqapp/hardening")
        channel.setMethodCallHandler(this)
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
                "shardB" -> result.success(HardeningNative.maskedShardBForDart())
                "integrity" -> result.success(HardeningNative.integrity(ctx))
                else -> result.notImplemented()
            }
        } catch (e: Exception) {
            result.error("hardening_failed", e.message, null)
        }
    }
}
