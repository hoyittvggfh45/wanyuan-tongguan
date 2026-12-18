package com.hongmeng.fanqie

import android.app.Activity
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import android.os.Process
import android.provider.Settings
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.security.MessageDigest

/**
 * 启动鉴权所需的「自身身份」读取（fqapp/auth）。
 *
 * Dart 侧拿到包名与签名证书 SHA-256 后自己判，原生这里只负责读：
 * 包名、签名、版本号，以及「立刻退出进程」。
 *
 * 为什么要原生读签名：Flutter 侧拿不到 ApplicationInfo.signatures，
 * 只能经 PackageManager。签名比对必须在启动第一步做，见 lib/auth/auth_gate.dart。
 */
object AuthChannel {
    private const val CHANNEL = "fqapp/auth"

    fun register(messenger: BinaryMessenger, activity: Activity) {
        MethodChannel(messenger, CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "packageInfo" -> {
                    try {
                        result.success(packageInfo(activity))
                    } catch (error: Exception) {
                        result.error("auth_info_failed", error.message, null)
                    }
                }
                // 篡改（包名不符 / 签名不符）时立刻退出：不弹提示、不写日志、
                // 不显示任何界面。先移除任务再杀进程，避免最近任务里留缩略图。
                "exit" -> {
                    result.success(true)
                    try {
                        activity.finishAndRemoveTask()
                    } catch (_: Throwable) {
                    }
                    Process.killProcess(Process.myPid())
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun packageInfo(context: Context): Map<String, Any?> {
        val pm = context.packageManager
        val pkg = context.packageName
        val info = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            pm.getPackageInfo(pkg, PackageManager.PackageInfoFlags.of(0))
        } else {
            @Suppress("DEPRECATION")
            pm.getPackageInfo(pkg, 0)
        }
        val signers = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            val signing = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                pm.getPackageInfo(
                    pkg,
                    PackageManager.PackageInfoFlags.of(
                        PackageManager.GET_SIGNING_CERTIFICATES.toLong(),
                    ),
                ).signingInfo
            } else {
                @Suppress("DEPRECATION")
                pm.getPackageInfo(pkg, PackageManager.GET_SIGNING_CERTIFICATES).signingInfo
            }
            signing?.apkContentsSigners
        } else {
            @Suppress("DEPRECATION")
            pm.getPackageInfo(pkg, PackageManager.GET_SIGNATURES).signatures
        }
        val first = signers?.firstOrNull()
        val sha256 = first?.let { sha256Hex(it.toByteArray()) }
        // 签名轮换 lineage 历史（旧钥 -> 新钥）：不同 API 读到的当前
        // 签名者不同，Dart 鉴权门逐个试解核心，任一官方钥命中放行。
        val history = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            val signing = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                pm.getPackageInfo(
                    pkg,
                    PackageManager.PackageInfoFlags.of(
                        PackageManager.GET_SIGNING_CERTIFICATES.toLong(),
                    ),
                ).signingInfo
            } else {
                @Suppress("DEPRECATION")
                pm.getPackageInfo(pkg, PackageManager.GET_SIGNING_CERTIFICATES).signingInfo
            }
            signing?.signingCertificateHistory
        } else {
            null
        }
        val signatures = (history?.toList() ?: signers?.toList() ?: emptyList())
            .map { sha256Hex(it.toByteArray()) }
            .distinct()
        // 绑定设备ID提取（2026-12-18 用户令）：ANDROID_ID 同签名
        // 同用户重装不变，作激活码绑定的稳定设备标识。只回
        // 双盐哈希不回原值：deviceKeyHash 派生 device_id，
        // deviceSecretSeed 派生设备密钥，知 device_id 推不出密钥。
        val androidId = try {
            Settings.Secure.getString(
                context.contentResolver, Settings.Secure.ANDROID_ID)
        } catch (_: Throwable) { null }
        val validAndroidId = androidId?.takeIf {
            it.length >= 8 && it != "9774d56d682e549c"
        }
        return mapOf(
            "packageName" to pkg,
            "deviceKeyHash" to validAndroidId?.let {
                sha256Hex("hm-device-key-v1:$it".toByteArray())
            },
            "deviceSecretSeed" to validAndroidId?.let {
                sha256Hex("hm-device-secret-v1:$it".toByteArray())
            },
            // 本机安装包路径：Dart 侧读签名块个人标识（机器人下载
            // 个人版注入，首启免输入自动鉴权，见 package_auth.dart）。
            "sourceDir" to (context.applicationInfo.sourceDir ?: ""),
            "signature" to sha256,
            "signatures" to signatures,
            "signerCount" to (signers?.size ?: 0),
            "versionName" to (info.versionName ?: ""),
            "versionCode" to if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                info.longVersionCode
            } else {
                @Suppress("DEPRECATION")
                info.versionCode.toLong()
            },
        )
    }

    private fun sha256Hex(bytes: ByteArray): String {
        val digest = MessageDigest.getInstance("SHA-256").digest(bytes)
        val out = StringBuilder(digest.size * 2)
        for (b in digest) {
            val v = b.toInt() and 0xff
            if (v < 0x10) out.append('0')
            out.append(Integer.toHexString(v))
        }
        return out.toString()
    }
}
