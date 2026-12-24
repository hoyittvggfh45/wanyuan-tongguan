package com.hongmeng.fanqie

import android.annotation.SuppressLint
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.PixelFormat
import android.graphics.drawable.GradientDrawable
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.support.v4.media.MediaMetadataCompat
import android.support.v4.media.session.MediaSessionCompat
import android.support.v4.media.session.PlaybackStateCompat
import android.text.TextUtils
import android.util.Log
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.WindowManager
import android.widget.ImageButton
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.TextView
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import androidx.media.app.NotificationCompat.MediaStyle
import androidx.media.session.MediaButtonReceiver
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL
import java.util.concurrent.Executors
import kotlin.math.abs

// androidx.media:media 1.7.0 把这三个类只发在 android.support.v4.media 下
// （androidx/media/session/ 里只有 MediaButtonReceiver）。写成 androidx.media.session
// 会直接编译不过——别照直觉"修正"回 androidx。
// 它们留在 import 块里会被 ktlint 的 import-ordering 判违规（注释阻住自动修复），
// 所以把说明放在导入之后，导入本身按字典序排：android.* → androidx.* → java.*。

/**
 * 听书 / 听视频（listen mode）的前台保活服务：
 * 1. 提高进程优先级，防 MIUI / HyperOS / ColorOS 等厂商系统冻结后台进程导致音频中断。
 * 2. 常驻媒体通知卡片：展示当前书名/剧名与章节名，提供「上一章/集」、「播放/暂停」、
 *    「下一章/集」、「关闭」控制。
 * 3. 点击通知主体或系统媒体卡片快速拉起应用回到播放页。
 * 4. 灵动岛胶囊：切后台且听书在播时在桌面上显示悬浮胶囊（封面 + 标题 +
 *    播放/暂停 + 关闭），可拖动贴边，点胶囊主体回应用。胶囊只是往
 *    WindowManager 加一个视图，复用本服务的前台身份，不新建服务——服务
 *    在播时已在前台，所以不受 Android 12+ 后台启动前台服务的禁令限制。
 *    悬浮窗权限拿不到时不显示胶囊，通知栏与锁屏媒体卡照常（诚实降级）。
 *
 * Note: 通知走 MediaStyle + MediaSessionCompat，不是普通通知——普通通知在 Android 12+
 * 折叠态不显示动作按钮，也不会进系统媒体卡片 / 锁屏媒体控制 / 耳机按键路由。
 *
 * 通知大图与媒体卡封面用当前作品封面（issue #123），对齐官方 `dn2/i.java`
 * （`PlayNotificationImpl`）：官方把 `bookInfo.thumbUrl` 交给
 * `ImageLoaderUtils.fetchBitmap` 下载解码，然后同一张 Bitmap 既写进通知的
 * `setLargeIcon`，也写进媒体会话的 `METADATA_KEY_ALBUM_ART`；拿不到或下载失败
 * 时回退成应用图标。
 */
class ListenKeepAliveService : Service() {

    /**
     * 播放期间持 PARTIAL_WAKE_LOCK（2026-12-18 听书后台自动停定根）：
     * 前台服务只抬进程优先级，不阻止 CPU 休眠；此前本服务没持锁、
     * ExoPlayer 也没设 wake mode，息屏后 CPU/网络休眠、缓冲（50 秒）
     * 耗尽就自动停播。导入/刮削服务早已持锁，唯独听书漏了。
     * 只在播放意图为真时持锁，暂停/停止/销毁立即释放，不白耗电。
     */
    private var wakeLock: PowerManager.WakeLock? = null
    private var wakeLockExpiresAtMs: Long = 0L

    private fun syncWakeLock(playing: Boolean) {
        try {
            if (playing) {
                // 已持锁且离兜底超时还远就不动；心跳同步会在临近超时时续锁。
                if (wakeLock?.isHeld == true &&
                    System.currentTimeMillis() < wakeLockExpiresAtMs - 60 * 60 * 1000L
                ) return
                releaseWakeLock()
                val power = getSystemService(Context.POWER_SERVICE) as PowerManager
                wakeLock = power.newWakeLock(
                    PowerManager.PARTIAL_WAKE_LOCK,
                    "fqapp:listen"
                ).apply {
                    setReferenceCounted(false)
                    // 兜底超时 12 小时：防异常路径永久持锁，正常暂停即释放；
                    // 长听书靠每次状态同步续锁（isHeld 时不重复 acquire，
                    // 超时前必有章节切换/心跳同步重新进来）。
                    acquire(12 * 60 * 60 * 1000L)
                    wakeLockExpiresAtMs =
                        System.currentTimeMillis() + 12 * 60 * 60 * 1000L
                }
            } else {
                releaseWakeLock()
            }
        } catch (_: Throwable) {
            // 拿不到锁不挡播放，退回旧行为。
        }
    }

    private fun releaseWakeLock() {
        try {
            if (wakeLock?.isHeld == true) wakeLock?.release()
        } catch (_: Throwable) {
        }
        wakeLock = null
        wakeLockExpiresAtMs = 0L
    }

    private var currentTitle: String = ""
    private var currentCoverUrl: String = ""

    /** 通知大图的缓存（同一张封面只下载 + 解码一次）。 */
    private val coverCache = CoverBitmapCache<Bitmap>()

    /** 只是取封面，不阻塞 `onStartCommand`：网络请求不能跑在主线程。 */
    private val coverLoader = Executors.newSingleThreadExecutor { runnable ->
        Thread(runnable, "fqapp-listen-cover").apply { isDaemon = true }
    }

    private var currentEpisode: String = ""
    private var isPlaying: Boolean = true
    private var hasPrev: Boolean = true
    private var hasNext: Boolean = true
    private var mediaSession: MediaSessionCompat? = null
    private var positionMs: Long = 0L
    private var durationMs: Long = 0L
    private var speed: Float = 1f

    /** 灵动岛胶囊的悬浮窗状态：视图只在切后台且听书在播时加上，回前台先藏起。 */
    private var capsuleWindowManager: WindowManager? = null
    private var capsuleParams: WindowManager.LayoutParams? = null
    private var capsuleView: LinearLayout? = null
    private var capsuleCoverView: ImageView? = null
    private var capsuleTitleView: TextView? = null
    private var capsulePlayPauseButton: ImageButton? = null
    private var capsuleAdded: Boolean = false
    private var capsuleEdgeAnimator: android.animation.ValueAnimator? = null

    override fun onBind(intent: Intent?): IBinder? = null

    /**
     * 服务自心跳（强制后台播放不杀进程）：Dart 5 秒心跳在进程被
     * 容器冻结时跑不了，唤醒锁临近兜底超时/前台身份被系统回收
     * 就无人续命。服务自己每 30 秒在播放意图为真时重申前台身份
     * 与唤醒锁，不依赖 Dart 活着。
     */
    private val heartbeatHandler = Handler(Looper.getMainLooper())
    private val heartbeat = object : Runnable {
        override fun run() {
            if (isPlaying) {
                syncWakeLock(true)
                // 只 notify 刷通知不重申前台身份：容器把服务降级/
                // 摘掉前台标记后，进程优先级掉回后台档，锁屏一久
                // 被冻结回收，听书听着听着就停。每拍真调一次
                // startForeground 把身份钉死（已在前台时是幂等刷新）。
                try {
                    val notification = buildNotification(
                        currentTitle, currentEpisode, isPlaying, hasPrev, hasNext
                    )
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                        ServiceCompat.startForeground(
                            this@ListenKeepAliveService,
                            NOTIFICATION_ID,
                            notification,
                            ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK
                        )
                    } else {
                        startForeground(NOTIFICATION_ID, notification)
                    }
                } catch (_: Throwable) {
                    // 重申失败不挡心跳下一拍，退回只刷通知。
                    refreshNotification()
                }
            }
            heartbeatHandler.postDelayed(this, 30_000L)
        }
    }

    override fun onCreate() {
        super.onCreate()
        activeService = this
        createNotificationChannel()
        heartbeatHandler.postDelayed(heartbeat, 30_000L)
    }

    override fun onTaskRemoved(rootIntent: Intent?) {
        // 强制后台播放不杀进程：听书在播时划掉任务不自杀，前台服务
        // 与通知卡继续常驻，播放不断；已暂停才随任务一起停。
        if (!isPlaying) {
            stopSelf()
        } else {
            syncWakeLock(true)
            refreshNotification()
        }
        super.onTaskRemoved(rootIntent)
    }

    override fun onDestroy() {
        heartbeatHandler.removeCallbacks(heartbeat)
        releaseWakeLock()
        if (activeService === this) activeService = null
        removeCapsuleView()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            stopForeground(STOP_FOREGROUND_REMOVE)
        } else {
            stopForeground(true)
        }
        (getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager)
            .cancel(NOTIFICATION_ID)
        mediaSession?.release()
        mediaSession = null
        coverLoader.shutdownNow()
        super.onDestroy()
    }

    private fun createNotificationChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val manager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            // 锁屏迷你播放器（用户2026-12-21 23:46报后台播放锁屏没有卡）：
            // v1 IMPORTANCE_LOW、v2 又可能被容器/用户降成静默或锁屏隐藏，
            // 渠道建好后重要性/锁屏可见性改不动，只能换 v3 新渠道重建：
            // DEFAULT 重要性但无声无震，锁屏公开，媒体卡才露暂停/上下章。
            manager.deleteNotificationChannel(LEGACY_CHANNEL_ID)
            manager.deleteNotificationChannel(LEGACY_CHANNEL_ID_V2)
            if (manager.getNotificationChannel(CHANNEL_ID) == null) {
                val channel = NotificationChannel(
                    CHANNEL_ID,
                    getString(R.string.listen_channel_name),
                    NotificationManager.IMPORTANCE_DEFAULT
                ).apply {
                    description = getString(R.string.listen_channel_name)
                    setShowBadge(false)
                    setSound(null, null)
                    enableVibration(false)
                    lockscreenVisibility = Notification.VISIBILITY_PUBLIC
                }
                manager.createNotificationChannel(channel)
            }
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val action = intent?.action
        if (action != null) {
            when (action) {
                ACTION_PLAY_PAUSE -> {
                    NativePlayerPlugin.dispatchNotificationAction(ACTION_NAME_PLAY_PAUSE)
                    return START_STICKY
                }

                ACTION_PREV -> {
                    NativePlayerPlugin.dispatchNotificationAction(ACTION_NAME_PREV)
                    return START_STICKY
                }

                ACTION_NEXT -> {
                    NativePlayerPlugin.dispatchNotificationAction(ACTION_NAME_NEXT)
                    return START_STICKY
                }

                ACTION_STOP -> {
                    NativePlayerPlugin.dispatchNotificationAction(ACTION_NAME_STOP)
                    stopSelf()
                    return START_NOT_STICKY
                }
            }
        }

        val title = intent?.getStringExtra(EXTRA_TITLE)?.takeIf { it.isNotBlank() }
            ?: currentTitle.takeIf { it.isNotBlank() }
            ?: getString(R.string.listen_notification_title)
        val episode = intent?.getStringExtra(EXTRA_EPISODE)
            ?: currentEpisode
        val coverUrl = intent?.getStringExtra(EXTRA_COVER_URL) ?: currentCoverUrl
        val playing = intent?.getBooleanExtra(EXTRA_PLAYING, isPlaying) ?: isPlaying
        val prev = intent?.getBooleanExtra(EXTRA_HAS_PREV, hasPrev) ?: hasPrev
        val next = intent?.getBooleanExtra(EXTRA_HAS_NEXT, hasNext) ?: hasNext
        val position = intent?.getLongExtra(EXTRA_POSITION_MS, positionMs) ?: positionMs
        val duration = intent?.getLongExtra(EXTRA_DURATION_MS, durationMs) ?: durationMs
        val rate = intent?.getFloatExtra(EXTRA_SPEED, speed) ?: speed

        currentTitle = title
        currentEpisode = episode
        currentCoverUrl = coverUrl
        isPlaying = playing
        hasPrev = prev
        hasNext = next
        positionMs = position
        durationMs = duration
        speed = rate

        syncWakeLock(isPlaying)
        // 先把元数据/播放态喂给 MediaSession 再发通知：卓易通锁屏按发卡
        // 瞬间的会话状态分类，先发空会话卡再补状态会被当普通静默通知藏掉。
        syncPlaybackState(isPlaying, positionMs, durationMs, speed)
        val notification = buildNotification(title, episode, isPlaying, hasPrev, hasNext)
        // 封面是异步的：当前这一张还在路上时先用应用图标顶上，取到之后再刷一遍
        // 通知（官方 `dn2/i.java` 的 `FMPlayerSDK.updateNotification` 是同一做法）。
        ensureCover(coverUrl)
        // 胶囊在屏上时跟通知一起刷（标题/播放态）；没胶囊时是空操作。
        refreshCapsuleView()

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            ServiceCompat.startForeground(
                this,
                NOTIFICATION_ID,
                notification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK
            )
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }
        return START_STICKY
    }

    private fun buildNotification(title: String, episode: String, playing: Boolean, hasPrev: Boolean, hasNext: Boolean): Notification {
        val text = episode.ifBlank { getString(R.string.listen_notification_text) }

        val contentPendingIntent = contentIntent()

        val flags = PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE

        val builder = NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle(title)
            .setContentText(text)
            .setContentIntent(contentPendingIntent)
            .setOngoing(playing)
            // 不许 setSilent(true)：静默标记会让华为/卓易通把媒体卡归进
            // 静默通知区、锁屏不露迷你播放器。无声靠渠道无声无震 +
            // onlyAlertOnce，不靠静默标记。
            .setOnlyAlertOnce(true)
            .setShowWhen(false)
            .setForegroundServiceBehavior(
                NotificationCompat.FOREGROUND_SERVICE_IMMEDIATE
            )
            .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
            .setCategory(NotificationCompat.CATEGORY_TRANSPORT)
            .setPriority(NotificationCompat.PRIORITY_DEFAULT)
            // 媒体通知样式：折叠态直接露出控制，并进系统媒体卡片/锁屏媒体控制。
            // 普通通知在 Android 12+ 会把动作按钮藏在展开态里，且不进媒体区。
            .setStyle(
                MediaStyle()
                    .setMediaSession(ensureMediaSession().sessionToken)
                    .setShowActionsInCompactView(0, 1, 2)
            )

        // 大图 = 当前作品封面。没封面（或还没下载完）时不设，系统会用应用
        // 图标补位——这正是 issue #123 里「一大一小两个应用图标」的现状。
        coverCache.value?.let { builder.setLargeIcon(it) }

        // 上一章 / 上一集
        val prevIntent = PendingIntent.getService(
            this,
            REQUEST_PREV,
            Intent(this, ListenKeepAliveService::class.java).apply { action = ACTION_PREV },
            flags
        )
        builder.addAction(
            NotificationCompat.Action.Builder(
                android.R.drawable.ic_media_previous,
                getString(R.string.listen_prev),
                prevIntent
            ).setShowsUserInterface(false).build()
        )

        // 播放 / 暂停
        val playPauseIcon = if (playing) android.R.drawable.ic_media_pause else android.R.drawable.ic_media_play
        val playPauseText = if (playing) getString(R.string.listen_pause) else getString(R.string.listen_play)
        val playPauseIntent = PendingIntent.getService(
            this,
            REQUEST_PLAY_PAUSE,
            Intent(this, ListenKeepAliveService::class.java).apply { action = ACTION_PLAY_PAUSE },
            flags
        )
        builder.addAction(
            NotificationCompat.Action.Builder(
                playPauseIcon,
                playPauseText,
                playPauseIntent
            ).setShowsUserInterface(false).build()
        )

        // 下一章 / 下一集
        val nextIntent = PendingIntent.getService(
            this,
            REQUEST_NEXT,
            Intent(this, ListenKeepAliveService::class.java).apply { action = ACTION_NEXT },
            flags
        )
        builder.addAction(
            NotificationCompat.Action.Builder(
                android.R.drawable.ic_media_next,
                getString(R.string.listen_next),
                nextIntent
            ).setShowsUserInterface(false).build()
        )

        // 关闭：暂停并撤掉常驻通知。播放中通知是 ongoing，没有这个按钮用户划不掉它。
        val stopIntent = PendingIntent.getService(
            this,
            REQUEST_STOP,
            Intent(this, ListenKeepAliveService::class.java).apply { action = ACTION_STOP },
            flags
        )
        builder.addAction(
            NotificationCompat.Action.Builder(
                android.R.drawable.ic_menu_close_clear_cancel,
                getString(R.string.listen_stop),
                stopIntent
            ).build()
        )

        return builder.build()
    }

    /**
     * 取当前封面的 Bitmap。只在 URL 变了的时候真的去下载；同一个 URL 只解码一次。
     *
     * 取到之后刷一次通知与媒体元数据——系统把大图缓存在通知对象里，只 setLargeIcon
     * 而不重新 notify 是不会更新的（官方 `dn2/i.java` 的 `FMPlayerSDK.updateNotification`
     * 就是这一步）。
     */
    private fun ensureCover(url: String) {
        if (!coverCache.select(url)) return
        // 没有封面：`select` 已经把缓存清空了，下一次 buildNotification 自然不
        // 带大图，不会把上一本的封面留在通知上；此刻也不需要提前 notify。
        if (url.isBlank()) return
        coverLoader.execute {
            val bitmap = downloadCover(url)
            // 回到主线程再动通知 / 媒体会话。
            Handler(Looper.getMainLooper()).post {
                // 下载期间又换了书：丢掉这份结果（官方用 URL 比较做同一件事）。
                if (!coverCache.accept(url, bitmap)) return@post
                refreshNotification()
            }
        }
    }

    /** 用当前状态重建并重发通知（通知栏与媒体会话一起刷）。 */
    private fun refreshNotification() {
        createNotificationChannel()
        syncPlaybackState(isPlaying, positionMs, durationMs, speed)
        val manager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        manager.notify(
            NOTIFICATION_ID,
            buildNotification(currentTitle, currentEpisode, isPlaying, hasPrev, hasNext)
        )
        // 封面刚取到时胶囊的大图也要换同一张；没胶囊时是空操作。
        refreshCapsuleView()
    }

    /** 下载 + 解码封面。失败一律返回 null，调用方按「没有封面」处理。 */
    private fun downloadCover(url: String): Bitmap? {
        coverCache.value?.let { return it }
        return try {
            val connection = URL(url).openConnection() as HttpURLConnection
            connection.connectTimeout = COVER_TIMEOUT_MS
            connection.readTimeout = COVER_TIMEOUT_MS
            connection.instanceFollowRedirects = true
            connection.setRequestProperty("User-Agent", "fqapp")
            try {
                // 通知大图最大也就 256dp@3x 上下，按 512px 采样解码，别把整张
                // 原图读进内存。
                val options = BitmapFactory.Options().apply { inSampleSize = 2 }
                connection.inputStream.use { BitmapFactory.decodeStream(it, null, options) }
            } finally {
                connection.disconnect()
            }
        } catch (error: IOException) {
            Log.w(TAG, "listen cover download failed", error)
            null
        } catch (error: SecurityException) {
            // 缺少 INTERNET 权限或明文 HTTP 被禁：当作没有封面处理。
            Log.w(TAG, "listen cover blocked", error)
            null
        }
    }

    /** 点击通知卡片 / 系统媒体卡片都拉起主界面。 */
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

    /**
     * 通知用的媒体会话：系统媒体卡片、锁屏控制与耳机/蓝牙按键都靠它路由。
     * 回调与通知按钮共用 [NativePlayerPlugin.dispatchNotificationAction] 这一条通路，
     * 不另起一套控制逻辑。
     */
    private fun ensureMediaSession(): MediaSessionCompat {
        mediaSession?.let { return it }
        // 会话必须绑 MediaButtonReceiver 组件：只在 Manifest 注册接收器
        // 不绑会话，系统/卓易通不把本会话认成锁屏媒体会话。
        val session = MediaSessionCompat(
            this,
            MEDIA_SESSION_TAG,
            ComponentName(this, MediaButtonReceiver::class.java),
            null
        )
        // 不声明这两个标志，华为等 OEM 锁屏/耳机不把会话当媒体会话路由，
        // 息屏就看不到暂停播放按钮（用户2026-12-21报我们的壳没有）。
        @Suppress("DEPRECATION")
        session.setFlags(
            MediaSessionCompat.FLAG_HANDLES_MEDIA_BUTTONS or
                MediaSessionCompat.FLAG_HANDLES_TRANSPORT_CONTROLS
        )
        session.setCallback(object : MediaSessionCompat.Callback() {
            // 锁屏发的是明确 play/pause，不是切换：共用 playPause 切换会在
            // 状态已同步时把暂停按成播放。分开下发，Dart 侧按意图幂等处理。
            override fun onPlay() = NativePlayerPlugin.dispatchNotificationAction(ACTION_NAME_PLAY)

            override fun onPause() = NativePlayerPlugin.dispatchNotificationAction(ACTION_NAME_PAUSE)

            override fun onSeekTo(pos: Long) =
                NativePlayerPlugin.dispatchNotificationAction(ACTION_NAME_SEEK, pos)

            override fun onSkipToPrevious() = NativePlayerPlugin.dispatchNotificationAction(ACTION_NAME_PREV)

            override fun onSkipToNext() = NativePlayerPlugin.dispatchNotificationAction(ACTION_NAME_NEXT)

            override fun onStop() = NativePlayerPlugin.dispatchNotificationAction(ACTION_NAME_STOP)
        })
        session.setSessionActivity(contentIntent())
        session.isActive = true
        mediaSession = session
        return session
    }

    /**
     * 把播放状态与时长告诉系统：系统媒体卡片的进度条与两侧时间就来自这里。
     *
     * [positionMs] + [speed] 交给 `setState` 后由系统**自行外推**（位置 = position +
     * 经过时间 × speed），所以不必按帧刷新，只在播放/暂停、切章、拖动、倍速变化时同步即可。
     * 总时长必须放进 [MediaMetadataCompat]，否则卡片两侧都是 00:00。
     */
    private fun syncPlaybackState(playing: Boolean, positionMs: Long, durationMs: Long, speed: Float) {
        val session = ensureMediaSession()
        val metadata = MediaMetadataCompat.Builder()
            .putString(
                MediaMetadataCompat.METADATA_KEY_MEDIA_ID,
                "$currentTitle|$currentEpisode"
            )
            .putString(MediaMetadataCompat.METADATA_KEY_TITLE, currentTitle)
            .putString(MediaMetadataCompat.METADATA_KEY_DISPLAY_TITLE, currentTitle)
            .putString(MediaMetadataCompat.METADATA_KEY_DISPLAY_SUBTITLE, currentEpisode)
            .putString(MediaMetadataCompat.METADATA_KEY_DISPLAY_DESCRIPTION, currentEpisode)
            .putString(MediaMetadataCompat.METADATA_KEY_ALBUM, currentTitle)
            .putString(MediaMetadataCompat.METADATA_KEY_ARTIST, currentEpisode)
            .putLong(
                MediaMetadataCompat.METADATA_KEY_DURATION,
                durationMs.coerceAtLeast(0L)
            )
        // 系统媒体卡片 / 锁屏的封面来自这里（官方 `w06/a.java` 的
        // `METADATA_KEY_ALBUM_ART`）。通知的 setLargeIcon 与它是同一张 Bitmap。
        coverCache.value?.let {
            metadata.putBitmap(MediaMetadataCompat.METADATA_KEY_ALBUM_ART, it)
            metadata.putBitmap(MediaMetadataCompat.METADATA_KEY_ART, it)
            metadata.putBitmap(MediaMetadataCompat.METADATA_KEY_DISPLAY_ICON, it)
        }
        if (currentCoverUrl.isNotBlank()) {
            metadata.putString(
                MediaMetadataCompat.METADATA_KEY_ALBUM_ART_URI,
                currentCoverUrl
            )
            metadata.putString(
                MediaMetadataCompat.METADATA_KEY_ART_URI,
                currentCoverUrl
            )
            metadata.putString(
                MediaMetadataCompat.METADATA_KEY_DISPLAY_ICON_URI,
                currentCoverUrl
            )
        }
        session.setMetadata(metadata.build())
        // ACTION_SEEK_TO 与 onSeekTo + Dart seek 处理同批落地：锁屏媒体卡
        // 进度条拖动真跳位置，不再是拖了没反应的摆设。
        val actions = PlaybackStateCompat.ACTION_PLAY or
            PlaybackStateCompat.ACTION_PAUSE or
            PlaybackStateCompat.ACTION_PLAY_PAUSE or
            PlaybackStateCompat.ACTION_SKIP_TO_PREVIOUS or
            PlaybackStateCompat.ACTION_SKIP_TO_NEXT or
            PlaybackStateCompat.ACTION_SEEK_TO or
            PlaybackStateCompat.ACTION_STOP
        val state = if (playing) {
            PlaybackStateCompat.STATE_PLAYING
        } else {
            PlaybackStateCompat.STATE_PAUSED
        }
        session.setPlaybackState(
            PlaybackStateCompat.Builder()
                .setActions(actions)
                .setState(
                    state,
                    positionMs.coerceAtLeast(0L),
                    if (speed > 0f) speed else 1f
                )
                .build()
        )
    }

    // ── 灵动岛胶囊 ──────────────────────────────────────────────────────

    /**
     * 显示胶囊：先吃 extras 里带来的最新状态，再把视图加进 WindowManager。
     *
     * 与视频悬浮窗互斥：已有悬浮窗播放会话时不显示；反过来，视频悬浮窗
     * 启动时会主动把胶囊藏掉（见 NativePlayerPlugin 的 startFloating）。
     */
    private fun showCapsuleView(extras: Map<String, Any?>) {
        if (NativePlayerPlugin.desiredFloatingOwner() != null) return
        readCapsuleExtras(extras)
        if (capsuleView == null) createCapsuleView()
        val view = capsuleView ?: return
        val lp = capsuleParams ?: return
        if (!capsuleAdded) {
            try {
                capsuleWindowManager?.addView(view, lp)
                capsuleAdded = true
            } catch (error: Throwable) {
                // 卓易通容器可能拦截悬浮窗：撤掉并记日志，不崩、不影响播放。
                Log.w(TAG, "audio capsule addView failed", error)
                removeCapsuleView()
                return
            }
        }
        refreshCapsuleView()
        view.visibility = View.VISIBLE
    }

    /** 胶囊内容同步：标题/章节/封面/播放态。视图不存在时是空操作。 */
    private fun updateCapsuleView(extras: Map<String, Any?>) {
        readCapsuleExtras(extras)
        refreshCapsuleView()
    }

    /** 藏起胶囊（视图留在 WindowManager 里，下次显示不用重建）。 */
    private fun hideCapsuleView() {
        capsuleView?.visibility = View.GONE
    }

    /** 彻底撤掉胶囊视图（服务销毁时调用）。 */
    private fun removeCapsuleView() {
        capsuleEdgeAnimator?.cancel()
        capsuleEdgeAnimator = null
        try {
            if (capsuleAdded && capsuleView != null) {
                capsuleWindowManager?.removeView(capsuleView)
            }
        } catch (_: IllegalArgumentException) {
            // 视图已被 WindowManager 撤掉，无剩余归属。
        } catch (error: Throwable) {
            Log.w(TAG, "audio capsule remove failed", error)
        }
        capsuleAdded = false
        capsuleView = null
        capsuleParams = null
        capsuleWindowManager = null
        capsuleCoverView = null
        capsuleTitleView = null
        capsulePlayPauseButton = null
    }

    /** 吃掉 Dart 侧带来的状态（与前台同步 intent 共用同一套 extra 键名）。 */
    private fun readCapsuleExtras(extras: Map<String, Any?>) {
        (extras[EXTRA_TITLE] as? String)?.takeIf { it.isNotBlank() }?.let {
            currentTitle = it
        }
        (extras[EXTRA_EPISODE] as? String)?.let { currentEpisode = it }
        (extras[EXTRA_PLAYING] as? Boolean)?.let { isPlaying = it }
        (extras[EXTRA_COVER_URL] as? String)?.let {
            if (it != currentCoverUrl) {
                currentCoverUrl = it
                ensureCover(it)
            }
        }
    }

    /**
     * 建胶囊视图：圆角深色横条，封面 + 一行标题 + 播放/暂停 + 关闭。
     * 只建不加：等 Dart 确认切后台后再由 showCapsuleView 加进 WindowManager。
     */
    private fun createCapsuleView() {
        val wm = getSystemService(WINDOW_SERVICE) as WindowManager
        capsuleWindowManager = wm
        val metrics = resources.displayMetrics
        val density = metrics.density
        val screenWidth = metrics.widthPixels
        val capsuleWidth = (screenWidth * 0.78f).toInt()
        val coverSize = (36 * density).toInt()
        val buttonSize = (36 * density).toInt()
        val row = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(
                (10 * density).toInt(),
                (6 * density).toInt(),
                (10 * density).toInt(),
                (6 * density).toInt()
            )
            background = GradientDrawable().apply {
                shape = GradientDrawable.RECTANGLE
                cornerRadius = 28 * density
                setColor(0xE6000000.toInt())
            }
        }
        val cover = ImageView(this).apply {
            layoutParams = LinearLayout.LayoutParams(coverSize, coverSize)
            scaleType = ImageView.ScaleType.CENTER_CROP
        }
        capsuleCoverView = cover
        row.addView(cover)
        val title = TextView(this).apply {
            setTextColor(0xFFFFFFFF.toInt())
            textSize = 13f
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
            layoutParams = LinearLayout.LayoutParams(
                0,
                LinearLayout.LayoutParams.WRAP_CONTENT,
                1f
            ).apply {
                marginStart = (8 * density).toInt()
                marginEnd = (4 * density).toInt()
            }
        }
        capsuleTitleView = title
        row.addView(title)
        val playPause = ImageButton(this).apply {
            layoutParams = LinearLayout.LayoutParams(buttonSize, buttonSize)
            setImageResource(
                if (isPlaying) android.R.drawable.ic_media_pause
                else android.R.drawable.ic_media_play
            )
            setBackgroundColor(0x00000000)
            setOnClickListener {
                NativePlayerPlugin.dispatchNotificationAction(ACTION_NAME_PLAY_PAUSE)
            }
        }
        capsulePlayPauseButton = playPause
        row.addView(playPause)
        val close = ImageButton(this).apply {
            layoutParams = LinearLayout.LayoutParams(buttonSize, buttonSize)
            setImageResource(android.R.drawable.ic_menu_close_clear_cancel)
            setBackgroundColor(0x00000000)
            setOnClickListener {
                // 与通知栏关闭钮同一条路：先撤胶囊，再发 stop、停服务。
                hideCapsuleView()
                NativePlayerPlugin.dispatchNotificationAction(ACTION_NAME_STOP)
                stopSelf()
            }
        }
        row.addView(close)

        row.setOnTouchListener(CapsuleTouchListener(row))
        val layoutParams = WindowManager.LayoutParams(
            capsuleWidth,
            WindowManager.LayoutParams.WRAP_CONTENT,
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY
            } else {
                @Suppress("DEPRECATION")
                WindowManager.LayoutParams.TYPE_PHONE
            },
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                WindowManager.LayoutParams.FLAG_HARDWARE_ACCELERATED or
                WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS,
            PixelFormat.TRANSLUCENT
        ).apply {
            gravity = Gravity.START or Gravity.TOP
            x = (screenWidth - capsuleWidth) / 2
            y = (24 * density).toInt()
        }
        capsuleParams = layoutParams
        capsuleView = row
    }

    /** 按当前状态刷胶囊内容（标题/图标/封面）；视图不存在时是空操作。 */
    private fun refreshCapsuleView() {
        val titleView = capsuleTitleView ?: return
        titleView.text = if (currentEpisode.isNotBlank()) {
            "$currentTitle · $currentEpisode"
        } else {
            currentTitle
        }
        capsulePlayPauseButton?.setImageResource(
            if (isPlaying) android.R.drawable.ic_media_pause
            else android.R.drawable.ic_media_play
        )
        // 封面复用通知大图同一张 Bitmap；没封面时把位置收掉，不留空框。
        val cover = coverCache.value
        if (cover != null) {
            capsuleCoverView?.setImageBitmap(cover)
            capsuleCoverView?.visibility = View.VISIBLE
        } else {
            capsuleCoverView?.setImageBitmap(null)
            capsuleCoverView?.visibility = View.GONE
        }
    }

    /** 点胶囊主体：撤掉胶囊、拉起应用、告诉 Dart 收起胶囊态。 */
    private fun onCapsuleTap() {
        hideCapsuleView()
        bringAppToFront()
        NativePlayerPlugin.dispatchNotificationAction(ACTION_NAME_CAPSULE_TAP)
    }

    /** 拉起主界面（与视频悬浮窗的 bringAppToFront 同款 launch intent）。 */
    private fun bringAppToFront() {
        val launch = packageManager.getLaunchIntentForPackage(packageName)?.apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        } ?: return
        try {
            startActivity(launch)
        } catch (_: Throwable) {
        }
    }

    /**
     * 胶囊拖动与点按：照抄 FloatingVideoService 的 FloatingTouchListener
     * （拖动超 20px 算拖动，松手贴边；否则算点按，回应用）。按钮区域的
     * 触摸先被按钮自己吃掉，不会落到这里。
     */
    private inner class CapsuleTouchListener(private val view: View) : View.OnTouchListener {
        private var initialTouchX = 0f
        private var initialTouchY = 0f
        private var initialX = 0
        private var initialY = 0
        private var isClick = true

        @SuppressLint("ClickableViewAccessibility")
        override fun onTouch(v: View, event: MotionEvent): Boolean {
            if (capsuleView !== view) return false
            val lp = capsuleParams ?: return false
            when (event.action) {
                MotionEvent.ACTION_DOWN -> {
                    isClick = true
                    initialTouchX = event.rawX
                    initialTouchY = event.rawY
                    initialX = lp.x
                    initialY = lp.y
                }
                MotionEvent.ACTION_MOVE -> {
                    val deltaX = event.rawX - initialTouchX
                    val deltaY = event.rawY - initialTouchY
                    if (abs(deltaX) > 20 || abs(deltaY) > 20) {
                        isClick = false
                        lp.x = (initialX + deltaX).toInt()
                        lp.y = (initialY + deltaY).toInt()
                        updateCapsulePosition()
                    }
                }
                MotionEvent.ACTION_UP -> {
                    if (isClick) {
                        onCapsuleTap()
                    } else {
                        snapCapsuleToEdge()
                    }
                }
            }
            return true
        }
    }

    private fun updateCapsulePosition() {
        val view = capsuleView ?: return
        val lp = capsuleParams ?: return
        if (!capsuleAdded) return
        try {
            capsuleWindowManager?.updateViewLayout(view, lp)
        } catch (_: Throwable) {
        }
    }

    private fun snapCapsuleToEdge() {
        val lp = capsuleParams ?: return
        val view = capsuleView ?: return
        val screenWidth = resources.displayMetrics.widthPixels
        val screenHeight = resources.displayMetrics.heightPixels
        val targetX = if (lp.x + view.width / 2 > screenWidth / 2) {
            screenWidth - view.width - 16
        } else {
            16
        }
        val targetY = lp.y.coerceIn(16, (screenHeight - view.height - 16).coerceAtLeast(16))
        val startX = lp.x
        val startY = lp.y
        capsuleEdgeAnimator?.cancel()
        val animator = android.animation.ValueAnimator.ofFloat(0f, 1f).apply {
            duration = 180
            addUpdateListener { animation ->
                if (capsuleView !== view) return@addUpdateListener
                val t = animation.animatedValue as Float
                lp.x = (startX + (targetX - startX) * t).toInt()
                lp.y = (startY + (targetY - startY) * t).toInt()
                updateCapsulePosition()
            }
        }
        capsuleEdgeAnimator = animator
        animator.start()
    }

    companion object {
        const val CHANNEL_ID = "listen_playback_v3"
        private const val LEGACY_CHANNEL_ID = "listen_playback"
        private const val LEGACY_CHANNEL_ID_V2 = "listen_playback_v2"
        const val NOTIFICATION_ID = 47

        const val EXTRA_TITLE = "title"
        const val EXTRA_EPISODE = "episode"
        const val EXTRA_PLAYING = "playing"
        const val EXTRA_HAS_PREV = "hasPrev"
        const val EXTRA_HAS_NEXT = "hasNext"
        const val EXTRA_POSITION_MS = "positionMs"
        const val EXTRA_DURATION_MS = "durationMs"
        const val EXTRA_SPEED = "speed"
        const val EXTRA_COVER_URL = "coverUrl"

        const val ACTION_PLAY_PAUSE = "com.hongmeng.fanqie.ACTION_PLAY_PAUSE"
        const val ACTION_PREV = "com.hongmeng.fanqie.ACTION_PREV"
        const val ACTION_NEXT = "com.hongmeng.fanqie.ACTION_NEXT"
        const val ACTION_STOP = "com.hongmeng.fanqie.ACTION_STOP"

        private const val REQUEST_PREV = 101
        private const val REQUEST_PLAY_PAUSE = 102
        private const val REQUEST_NEXT = 103

        private const val REQUEST_STOP = 104

        private const val MEDIA_SESSION_TAG = "fqapp-listen"

        private const val TAG = "fqapp-listen"

        /** 封面下载的建连 / 读超时：后台服务里不能挂住太久。 */
        private const val COVER_TIMEOUT_MS = 8_000

        /** Dart 侧 `_handleRemoteAction` 认识的动作名；通知按钮与媒体会话共用一份。 */
        private const val ACTION_NAME_PLAY_PAUSE = "playPause"
        private const val ACTION_NAME_PLAY = "play"
        private const val ACTION_NAME_PAUSE = "pause"
        private const val ACTION_NAME_SEEK = "seek"
        private const val ACTION_NAME_PREV = "prev"
        private const val ACTION_NAME_NEXT = "next"
        private const val ACTION_NAME_STOP = "stop"

        /** 胶囊点按：Dart 侧只收起胶囊态，不动播放、不导航。 */
        private const val ACTION_NAME_CAPSULE_TAP = "capsuleTap"

        private var activeService: ListenKeepAliveService? = null
        private val capsuleHandler = Handler(Looper.getMainLooper())

        /**
         * 胶囊命令入口（NativePlayerPlugin 的 show/hide/updateAudioCapsule
         * 调这里）：直接发给已常驻的服务实例，不走 startService——切后台
         * 后再发 intent 会撞上后台启动服务的限制，而服务实例调用没有这个
         * 问题（与 FloatingVideoService.show/update 同款模式）。
         */
        fun showCapsule(extras: Map<String, Any?>) {
            onCapsuleMain { activeService?.showCapsuleView(extras) }
        }

        fun hideCapsule() {
            onCapsuleMain { activeService?.hideCapsuleView() }
        }

        fun updateCapsule(extras: Map<String, Any?>) {
            onCapsuleMain { activeService?.updateCapsuleView(extras) }
        }

        /**
         * 通知权限刚授予时重发媒体卡：服务可能已在前台播放，但权限未授
         * 时发出的通知被系统藏掉，不重发锁屏一直没有迷你播放器。
         */
        fun refreshActiveNotification() {
            onCapsuleMain { activeService?.refreshNotification() }
        }

        private fun onCapsuleMain(action: () -> Unit) {
            if (Looper.myLooper() == Looper.getMainLooper()) action()
            else capsuleHandler.post { action() }
        }
    }
}
