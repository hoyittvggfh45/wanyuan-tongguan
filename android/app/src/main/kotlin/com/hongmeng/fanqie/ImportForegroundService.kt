package com.hongmeng.fanqie

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat

/**
 * 数据库导入前台服务（2026-11-28 后台导入批）：导入大文件要
 * 十几分钟，切后台/锁屏时没有原生承载，容器可能暂停或杀掉
 * 进程。本服务只做承载：常驻一条低优先级通知（标题固定
 * 「正在导入数据库」，文本随 Dart 侧进度节流刷新），并在存
 * 在期间持 PARTIAL_WAKE_LOCK 防 CPU 休眠；导入逻辑仍在 Dart
 * 侧的 ImportJobService 里跑，本服务不碰任何文件。
 *
 * 结束口径：Dart 侧 stop 时先换一条「导入完成/失败」的普通
 * 通知（可划除、点开回应用），再 stopSelf 撤前台身份。
 */
class ImportForegroundService : Service() {

    private var wakeLock: PowerManager.WakeLock? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        // 在跑自报（2026-11-29 后台导入修复批）：Dart 侧的
        // start 调用没抛错只证明命令投递出去了，服务到底起
        // 没起来靠这个标记区分——插件 status 方法读它回执
        // 给 Dart，确认不到即保活没生效、能定性不靠猜。
        runningSinceMs = System.currentTimeMillis()
        createNotificationChannel()
        acquireWakeLock()
    }

    override fun onDestroy() {
        runningSinceMs = 0L
        releaseWakeLock()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            stopForeground(STOP_FOREGROUND_REMOVE)
        } else {
            @Suppress("DEPRECATION")
            stopForeground(true)
        }
        super.onDestroy()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_STOP -> {
                val success = intent.getBooleanExtra(EXTRA_SUCCESS, false)
                resultOkText = intent.getStringExtra(EXTRA_RESULT_OK) ?: "数据库导入完成"
                resultFailText = intent.getStringExtra(EXTRA_RESULT_FAIL) ?: "数据库导入失败"
                val text = intent.getStringExtra(EXTRA_TEXT)
                    ?: if (success) resultOkText else resultFailText
                postResultNotification(success, text)
                stopSelf()
                return START_NOT_STICKY
            }
            ACTION_UPDATE -> {
                val text = intent.getStringExtra(EXTRA_TEXT) ?: currentText
                val fraction = intent.getDoubleExtra(EXTRA_FRACTION, -1.0)
                currentText = text
                // 更新也必须保持前台身份（2026-12-21 后台导入批）：
                // 服务若曾被系统降级/重建，只 notify 不 startForeground
                // 就只是条普通通知，进程照样可被容器暂停。每次更新
                // 都重新声明前台，保活不靠第一次启动的余荫。
                startForegroundCompat(buildProgressNotification(text, fraction))
                return START_STICKY
            }
            else -> {
                // 承载方自报标题（导入缺省、爬取传自己的）：没传
                // 标题的启动一律复位缺省，防上一家的标题残留。
                currentTitle = intent?.getStringExtra(EXTRA_TITLE) ?: "正在导入数据库"
                val text = intent?.getStringExtra(EXTRA_TEXT) ?: currentText
                currentText = text
                startForegroundCompat(buildProgressNotification(text, -1.0))
                // STICKY：进程被系统回收后服务自恢复前台身份与
                // 唤醒锁（导入逻辑在 Dart 侧，恢复只保承载、不
                // 假装续导；Dart 侧中断识别会如实提示重导）。
                return START_STICKY
            }
        }
    }

    private fun startForegroundCompat(notification: Notification) {
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                ServiceCompat.startForeground(
                    this,
                    NOTIFICATION_ID,
                    notification,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC
                )
            } else {
                startForeground(NOTIFICATION_ID, notification)
            }
        } catch (_: Throwable) {
            // 前台声明被容器拒时退回普通通知：至少进度可见，
            // 唤醒锁仍在，不反噬导入本身。
            try {
                val manager =
                    getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
                manager.notify(NOTIFICATION_ID, notification)
            } catch (_: Throwable) {
            }
        }
    }

    /** 用户从最近任务划掉应用：导入还在跑就不自停——前台
     *  服务的意义正是切走/划走都继续导完，结果通知报终局。 */
    override fun onTaskRemoved(rootIntent: Intent?) {
        startForegroundCompat(buildProgressNotification(currentText, -1.0))
        super.onTaskRemoved(rootIntent)
    }

    private fun buildProgressNotification(text: String, fraction: Double): Notification {
        val builder = NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle(currentTitle)
            .setContentText(text)
            .setContentIntent(contentIntent())
            .setOngoing(true)
            .setSilent(true)
            .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
            .setPriority(NotificationCompat.PRIORITY_LOW)
        if (fraction >= 0) {
            builder.setProgress(100, (fraction * 100).toInt().coerceIn(0, 100), false)
        } else {
            builder.setProgress(0, 0, true)
        }
        return builder.build()
    }

    /** 结束通知：普通通知（非 ongoing），用户可划除。 */
    private fun postResultNotification(success: Boolean, text: String) {
        val notification = NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle(if (success) resultOkText else resultFailText)
            .setContentText(text)
            .setContentIntent(contentIntent())
            .setOngoing(false)
            .setAutoCancel(true)
            .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
            .setPriority(NotificationCompat.PRIORITY_DEFAULT)
            .build()
        val manager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        manager.notify(RESULT_NOTIFICATION_ID, notification)
    }

    private fun contentIntent(): PendingIntent? {
        val launchIntent = packageManager.getLaunchIntentForPackage(packageName)?.apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        } ?: return null
        return PendingIntent.getActivity(
            this,
            0,
            launchIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
    }

    private fun createNotificationChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val manager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            if (manager.getNotificationChannel(CHANNEL_ID) == null) {
                val channel = NotificationChannel(
                    CHANNEL_ID,
                    "数据库导入",
                    NotificationManager.IMPORTANCE_LOW
                ).apply {
                    description = "数据库导入进度"
                    setShowBadge(false)
                }
                manager.createNotificationChannel(channel)
            }
        }
    }

    private fun acquireWakeLock() {
        try {
            val power = getSystemService(Context.POWER_SERVICE) as PowerManager
            wakeLock = power.newWakeLock(
                PowerManager.PARTIAL_WAKE_LOCK,
                "fqapp:import"
            ).apply {
                setReferenceCounted(false)
                // 兜底超时：导入最长按 2 小时算，防异常情况下永久持锁。
                acquire(2 * 60 * 60 * 1000L)
            }
        } catch (_: Throwable) {
            wakeLock = null
        }
    }

    private fun releaseWakeLock() {
        try {
            if (wakeLock?.isHeld == true) wakeLock?.release()
        } catch (_: Throwable) {
        }
        wakeLock = null
    }

    companion object {
        const val CHANNEL_ID = "database_import"
        const val NOTIFICATION_ID = 48
        const val RESULT_NOTIFICATION_ID = 49

        const val ACTION_UPDATE = "com.hongmeng.fanqie.IMPORT_UPDATE"
        const val ACTION_STOP = "com.hongmeng.fanqie.IMPORT_STOP"

        const val EXTRA_TEXT = "text"
        const val EXTRA_FRACTION = "fraction"
        const val EXTRA_SUCCESS = "success"
        const val EXTRA_TITLE = "title"
        const val EXTRA_RESULT_OK = "resultOk"
        const val EXTRA_RESULT_FAIL = "resultFail"

        @Volatile
        private var currentText: String = "正在导入数据库…"

        /** 通知标题随承载方走：缺省是导入文案，爬取启动时
         *  传自己的标题进来。 */
        @Volatile
        private var currentTitle: String = "正在导入数据库"

        @Volatile
        private var resultOkText: String = "数据库导入完成"

        @Volatile
        private var resultFailText: String = "数据库导入失败"

        /** 服务在跑自报：onCreate 置为启动时刻、onDestroy
         *  清零。插件 status 方法据此向 Dart 回执。 */
        @Volatile
        var runningSinceMs: Long = 0L
    }
}
