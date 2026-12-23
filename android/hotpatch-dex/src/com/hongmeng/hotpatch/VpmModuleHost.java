package com.hongmeng.hotpatch;

import android.app.Activity;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.content.pm.PackageManager;
import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.media.AudioManager;
import android.view.KeyEvent;
import android.net.Uri;
import android.os.Bundle;
import android.os.Handler;
import android.os.Build;
import android.os.Looper;
import android.view.Window;
import android.util.Base64;
import android.util.Log;
import android.util.LruCache;
import android.view.View;
import android.view.ViewGroup;
import android.webkit.WebView;
import android.widget.FrameLayout;
import android.widget.ImageView;
import android.widget.TextView;
import android.widget.Toast;

import com.fongmi.vodplus.module.ExternalResult;
import com.fongmi.vodplus.module.HostServices;
import com.fongmi.vodplus.module.ModuleEntry;
import com.fongmi.vodplus.module.ModuleSource;
import com.fongmi.vodplus.module.media.MediaResolver;
import com.fongmi.vodplus.module.media.ModuleEpisode;
import com.fongmi.vodplus.module.media.ModuleLine;
import com.fongmi.vodplus.module.media.ModuleMedia;
import com.fongmi.vodplus.module.ModuleEnvironment;
import com.fongmi.vodplus.module.ModulePage;
import com.fongmi.vodplus.module.ModuleTab;
import com.fongmi.vodplus.module.PageHost;

import dalvik.system.DexClassLoader;
import dalvik.system.InMemoryDexClassLoader;

import io.flutter.embedding.engine.plugins.FlutterPlugin;
import io.flutter.embedding.engine.plugins.activity.ActivityAware;
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding;
import io.flutter.plugin.common.MethodCall;
import io.flutter.plugin.common.MethodChannel;
import io.flutter.plugin.common.PluginRegistry;
import io.flutter.plugin.common.StandardMessageCodec;
import io.flutter.plugin.platform.PlatformView;
import io.flutter.plugin.platform.PlatformViewFactory;

import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.InputStream;
import java.nio.ByteBuffer;
import java.util.zip.ZipEntry;
import java.util.zip.ZipFile;
import java.net.HttpURLConnection;
import java.net.URL;
import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collections;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.WeakHashMap;
import java.util.concurrent.Callable;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.ThreadFactory;
import java.util.function.Consumer;

/**
 * VPM UI 模块宿主（2026-12-23 用户令「适配添加这种音乐模块」，
 * 首个模块 MusicBox v0.9.165）：加载模块 dex、实例化其
 * ModuleEntry、在 PlatformView 容器内维护模块页栈，并给模块页
 * 提供 PageHost 服务（权限/外部 Activity/图片/后台请求/提示/
 * MV 交壳播放器）。随热补丁 dex 下发，151-154 不用整包即可
 * 适配；整包侧同源编译进 APK（build.gradle.kts sourceSets），
 * MainActivity 与 dex 入口 Entry 各注册一份时靠静态共享状态
 * 防分脑：channel handler 后注册者覆盖、view factory 先注册
 * 者生效，两份实例读写同一份模块/视图/回调表。
 *
 * Dart 契约（勿改）：AndroidView viewType=fqapp/vpm_module_page，
 * creationParams {moduleId, dexPath, entry, route, dataDir}
 * （StandardMessageCodec）；MethodChannel fqapp/vpm_module：
 * ping()->{version:1,features:[...]}、back({viewId})->bool
 * （页栈>1 弹栈或当前页 onBack 消费为 true；false 表示根页
 * 未消费，Dart 关页）、close({moduleId})->bool（entry.close
 * 并卸 loader）；native->Dart invoke play {url,title}。
 *
 * 纯 Java 8、只依赖 framework + Flutter embedding（无 AndroidX，
 * 权限走 Activity.requestPermissions）。改不了 Manifest：
 * RECORD_AUDIO / READ_MEDIA_AUDIO / READ_EXTERNAL_STORAGE
 * 声明随整包生效，热补丁基线未声明时权限请求被系统直接拒绝，
 * 模块按拒绝态提示，不崩。
 */
public class VpmModuleHost implements FlutterPlugin, ActivityAware,
        MethodChannel.MethodCallHandler,
        PluginRegistry.ActivityResultListener,
        PluginRegistry.RequestPermissionsResultListener {

    private static final String TAG = "VpmModuleHost";
    static final String CHANNEL = "fqapp/vpm_module";
    static final String VIEW_TYPE = "fqapp/vpm_module_page";
    // 权限/外部 Activity 请求码段，避开 Entry 选择器 0x4844 与
    // Flutter/插件常用低段；只认自己 pending 表里的码。
    private static final int REQUEST_BASE = 0x5600;
    private static final int REQUEST_LIMIT = 0x5700;
    private static final int MAX_IMAGE_PX = 1280;

    // ---- 静态共享状态（双注册防分脑，见类注释） ----
    private static Context appContext;
    private static Activity activity;
    private static MethodChannel channel;
    private static final Map<String, LoadedModule> MODULES = new HashMap<>();
    private static final Map<Integer, VpmPlatformView> VIEWS = new HashMap<>();
    private static final Map<Integer, Consumer<ExternalResult>> LAUNCH_PENDING =
            new HashMap<>();
    private static final Map<Integer, PendingPermissions> PERM_PENDING =
            new HashMap<>();
    private static int nextRequestCode = REQUEST_BASE;
    private static final Handler MAIN = new Handler(Looper.getMainLooper());
    private static final ExecutorService IO = Executors.newCachedThreadPool(
            new ThreadFactory() {
                private int seq;

                @Override
                public synchronized Thread newThread(Runnable runnable) {
                    Thread thread = new Thread(runnable,
                            "vpm-host-io-" + (++seq));
                    thread.setDaemon(true);
                    return thread;
                }
            });
    private static final LruCache<String, Bitmap> IMAGE_CACHE =
            new LruCache<String, Bitmap>(16 * 1024) {
                @Override
                protected int sizeOf(String key, Bitmap bitmap) {
                    return Math.max(1, bitmap.getByteCount() / 1024);
                }
            };
    // 防串图：ImageView 当前期望的 url（不用 setTag，模块可能自用）。
    private static final Map<ImageView, String> IMAGE_EXPECTED =
            Collections.synchronizedMap(new WeakHashMap<ImageView, String>());

    private ActivityPluginBinding activityBinding;

    // ---------- FlutterPlugin / ActivityAware ----------

    @Override
    public void onAttachedToEngine(FlutterPluginBinding binding) {
        appContext = binding.getApplicationContext();
        channel = new MethodChannel(binding.getBinaryMessenger(), CHANNEL);
        channel.setMethodCallHandler(this);
        try {
            // 重复注册返回 false 不抛；先注册的 factory 生效，
            // 后注册的实例靠静态状态与它互通。
            binding.getPlatformViewRegistry().registerViewFactory(
                    VIEW_TYPE, new VpmViewFactory());
        } catch (Throwable t) {
            Log.w(TAG, "view factory 注册失败（可能已注册）", t);
        }
    }

    @Override
    public void onDetachedFromEngine(FlutterPluginBinding binding) {
        if (channel != null) channel.setMethodCallHandler(null);
        channel = null;
    }

    @Override
    public void onAttachedToActivity(ActivityPluginBinding binding) {
        activityBinding = binding;
        activity = binding.getActivity();
        binding.addActivityResultListener(this);
        binding.addRequestPermissionsResultListener(this);
    }

    @Override
    public void onReattachedToActivityForConfigChanges(
            ActivityPluginBinding binding) {
        onAttachedToActivity(binding);
    }

    @Override
    public void onDetachedFromActivityForConfigChanges() {
        detachActivity();
    }

    @Override
    public void onDetachedFromActivity() {
        detachActivity();
    }

    private void detachActivity() {
        if (activityBinding != null) {
            activityBinding.removeActivityResultListener(this);
            activityBinding.removeRequestPermissionsResultListener(this);
        }
        activityBinding = null;
        // 双实例时另一份可能还挂着同一 Activity；只清自己指向的。
        // activity 为静态活值，下一份 attach 会覆写，这里直接清。
        activity = null;
    }

    private static Context liveContext() {
        Activity a = activity;
        return a != null ? a : appContext;
    }

    // ---------- MethodChannel（Dart 契约） ----------

    @Override
    public void onMethodCall(MethodCall call, MethodChannel.Result result) {
        switch (call.method) {
            case "ping": {
                Map<String, Object> info = new HashMap<>();
                info.put("version", 1);
                info.put("features", Arrays.asList(
                        "vpm_module", "platform_view", "page_stack",
                        "permissions", "launch", "image", "request",
                        "play", "native_backend", "host_services",
                        "system_bars", "open_media", "mini_player",
                        "media_key", "ktv_db_preload"));
                result.success(info);
                break;
            }
            case "back": {
                Integer viewId = intArg(call, "viewId");
                VpmPlatformView view = viewId == null ? null
                        : VIEWS.get(viewId);
                result.success(view != null && view.handleBack());
                break;
            }
            case "mediaKey": {
                // 迷你播放器控制（2026-12-23 20:07 令）：模块
                // 播放器无宿主控制契约，走系统媒体键——注册了
                // MediaSession/音频焦点的播放器（锁屏控制同路）
                // 收到 playPause/next/previous 即生效。
                String action = stringArg(call, "action");
                result.success(dispatchMediaKey(action));
                break;
            }
            case "musicActive": {
                // 迷你条图标回读：本机是否有音乐在出声。
                AudioManager am = audioManager();
                result.success(am != null && am.isMusicActive());
                break;
            }
            case "close": {
                String moduleId = stringArg(call, "moduleId");
                result.success(moduleId != null && closeModule(moduleId));
                break;
            }
            case "ktvDbPreload": {
                // 音乐数据库内置自动加载（用户 2026-12-23
                // 20:15 令）：唱KTV 已装时 app 启动/装好即
                // 后台预载曲库，不等用户打开模块再手动点
                // 下载。只排队、立即回 true，下载在 IO 线程。
                final String moduleId = stringArg(call, "moduleId");
                final String dexPath = stringArg(call, "dexPath");
                final String entry = stringArg(call, "entry");
                final String dataDir = stringArg(call, "dataDir");
                if (!"org.local.ktv".equals(moduleId)
                        || dexPath == null || entry == null) {
                    result.success(false);
                    break;
                }
                IO.execute(new Runnable() {
                    @Override
                    public void run() {
                        preloadKtvMusicDb(moduleId, dexPath, entry,
                                dataDir == null ? null
                                        : new File(dataDir));
                    }
                });
                result.success(true);
                break;
            }
            default:
                result.notImplemented();
                break;
        }
    }

    private static AudioManager audioManager() {
        Context ctx = liveContext();
        if (ctx == null) return null;
        Object svc = ctx.getSystemService(Context.AUDIO_SERVICE);
        return svc instanceof AudioManager ? (AudioManager) svc : null;
    }

    private static boolean dispatchMediaKey(String action) {
        AudioManager am = audioManager();
        if (am == null || action == null) return false;
        int code;
        switch (action) {
            case "playPause":
                code = KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE;
                break;
            case "next":
                code = KeyEvent.KEYCODE_MEDIA_NEXT;
                break;
            case "previous":
                code = KeyEvent.KEYCODE_MEDIA_PREVIOUS;
                break;
            default:
                return false;
        }
        long now = android.os.SystemClock.uptimeMillis();
        am.dispatchMediaKeyEvent(
                new KeyEvent(now, now, KeyEvent.ACTION_DOWN, code, 0));
        am.dispatchMediaKeyEvent(
                new KeyEvent(now, now, KeyEvent.ACTION_UP, code, 0));
        return true;
    }

    private static String stringArg(MethodCall call, String key) {
        Object value = call.argument(key);
        return value instanceof String ? (String) value : null;
    }

    private static Integer intArg(MethodCall call, String key) {
        Object value = call.argument(key);
        return value instanceof Number ? ((Number) value).intValue() : null;
    }

    // ---------- 模块加载 / 卸载 ----------

    private static final class LoadedModule {
        final String moduleId;
        final String dexPath;
        final String entryClass;
        ClassLoader loader;
        ModuleEntry entry;
        EnvImpl env;

        LoadedModule(String moduleId, String dexPath, String entryClass) {
            this.moduleId = moduleId;
            this.dexPath = dexPath;
            this.entryClass = entryClass;
        }
    }

    private static final class EnvImpl implements ModuleEnvironment {
        volatile File dataDir;
        volatile File moduleDir;
        final String moduleId;

        EnvImpl(File dataDir) {
            this(dataDir, null, null);
        }

        EnvImpl(File dataDir, File moduleDir, String moduleId) {
            this.dataDir = dataDir;
            this.moduleDir = moduleDir;
            this.moduleId = moduleId;
        }

        @Override
        public Context context() {
            return liveContext();
        }

        @Override
        public File dataDirectory() {
            File dir = dataDir;
            if (dir != null) {
                //noinspection ResultOfMethodCallIgnored
                dir.mkdirs();
            }
            return dir;
        }

        @Override
        public String moduleId() {
            return moduleId != null ? moduleId : "";
        }

        @Override
        public HostServices host() {
            return new HostServices() {
                @Override
                public void registerSource(ModuleSource source) {
                    // 站源登记：本壳模块页内播放为主，站源进
                    // 点播区的接线另行；先登记日志不抛异常，
                    // 模块 attach 不因注册失败中断后端拉起。
                    if (source != null) {
                        Log.i(TAG, "模块站源注册: " + source.moduleId
                                + " " + source.name + " " + source.api);
                        REGISTERED_SOURCES.put(
                                source.moduleId + ":" + source.instanceId,
                                source);
                    }
                }
            };
        }

        @Override
        public File archive() {
            File dir = moduleDir;
            if (dir == null) return null;
            File pkg = new File(dir, "package.vpm");
            return pkg.isFile() ? pkg : null;
        }

        @Override
        public File nativeDirectory() {
            File dir = moduleDir;
            if (dir == null) return null;
            File nativeDir = new File(dir, "lib/arm64-v8a");
            //noinspection ResultOfMethodCallIgnored
            nativeDir.mkdirs();
            return nativeDir;
        }

        @Override
        public boolean supports(String capability) {
            return capability != null && (capability.contains("native")
                    || capability.contains("media")
                    || capability.contains("source"));
        }
    }

    private static final Map<String, ModuleSource> REGISTERED_SOURCES =
            new HashMap<>();

    /**
     * 按 moduleId 缓存复用入口（页面离开不 close，音乐后台续播）；
     * 同 id 换 dexPath/entry（模块升级）先 close 旧的再加载。
     */
    private static synchronized LoadedModule loadModule(String moduleId,
            String dexPath, String entryClass, File dataDir)
            throws Exception {
        sanitizeKtvDbConfig(moduleId);
        LoadedModule cached = MODULES.get(moduleId);
        if (cached != null && cached.dexPath.equals(dexPath)
                && cached.entryClass.equals(entryClass)) {
            if (dataDir != null) cached.env.dataDir = dataDir;
            cached.env.moduleDir = new File(dexPath).getParentFile();
            return cached;
        }
        if (cached != null) closeModuleLocked(moduleId);

        File dexFile = new File(dexPath);
        if (!dexFile.isFile()) {
            throw new IllegalStateException("模块 dex 不存在: " + dexPath);
        }
        // Android 14+ 动态加载的 dex 须只读，落盘侧已 chmod，
        // 这里防御性再设一次（已只读时 setReadOnly 回 true）。
        if (dexFile.canWrite()) {
            //noinspection ResultOfMethodCallIgnored
            dexFile.setReadOnly();
        }
        File baseDir = dataDir != null ? dataDir
                : new File(appContext.getFilesDir(), "vpm_modules");
        File optDir = new File(baseDir, "dex-opt");
        //noinspection ResultOfMethodCallIgnored
        optDir.mkdirs();
        // 父加载器必须能看见 com.fongmi.vodplus.module 接口：
        // 热补丁场景接口在本 dex 里（父加载器是补丁 loader），
        // 整包场景接口在 APK 里（父加载器即 app loader）。
        // 用 app classLoader 作父在补丁场景看不见接口、必崩。
        ClassLoader parent = VpmModuleHost.class.getClassLoader();
        ClassLoader loader = new DexClassLoader(
                dexFile.getAbsolutePath(), optDir.getAbsolutePath(),
                null, parent);
        Class<?> clazz;
        try {
            clazz = loader.loadClass(entryClass);
        } catch (ClassNotFoundException | NoClassDefFoundError e) {
            // DexPathList 为空（用户 2026-12-24 01:23 与
            // 07:18 两次截图唱KTV 入口类找不到）是系统整份
            // 拒开 dex 文件：dex-opt 旧 oat 与现 dex 对不上、
            // dex 文件可写被安卓14+动态加载禁令拒、或卓易通
            // 容器文件权限口径不同，都会这样。补丁67 只清
            // dex-opt 重试且 67/68 连发时手机只下最新 68、
            // 68 按瘦身口径省略 dex 继承 66 旧宿主，重试
            // 根本没到手机，同错原样还在。现行兜底链：
            // 清 dex-opt 文件重试 -> dex 字节内存加载
            // （InMemoryDexClassLoader 不看文件权限与 oat
            // 缓存）-> 原包 package.vpm 内 classes.dex
            // 字节内存加载。任一通即打开，不再把系统拒开
            // 文件当 dex 损坏报给用户。
            Log.w(TAG, "模块入口类文件加载失败，清 dex-opt 重试: "
                    + moduleId, e);
            deleteRecursively(optDir);
            //noinspection ResultOfMethodCallIgnored
            optDir.mkdirs();
            loader = new DexClassLoader(
                    dexFile.getAbsolutePath(), optDir.getAbsolutePath(),
                    null, parent);
            try {
                clazz = loader.loadClass(entryClass);
            } catch (ClassNotFoundException | NoClassDefFoundError e2) {
                Log.w(TAG, "模块 dex 文件仍被拒开，改内存加载: "
                        + moduleId, e2);
                ClassLoader memoryLoader = null;
                Class<?> memoryClazz = null;
                Throwable lastError = e2;
                for (byte[] dexBytes : moduleDexByteCandidates(dexFile)) {
                    try {
                        memoryLoader = inMemoryLoader(dexBytes, parent);
                        memoryClazz = memoryLoader.loadClass(entryClass);
                        break;
                    } catch (Throwable t) {
                        lastError = t;
                        memoryLoader = null;
                        memoryClazz = null;
                    }
                }
                if (memoryClazz == null) {
                    throw new IllegalStateException(
                            "模块 dex 已损坏，入口类找不到（" + entryClass
                                    + "），重新打开将自动修复", lastError);
                }
                loader = memoryLoader;
                clazz = memoryClazz;
                Log.i(TAG, "VPM 模块内存加载成功: " + moduleId);
            }
        }
        Object instance = clazz.getDeclaredConstructor().newInstance();
        if (!(instance instanceof ModuleEntry)) {
            throw new IllegalStateException(
                    "模块入口未实现 ModuleEntry: " + entryClass);
        }
        LoadedModule module = new LoadedModule(moduleId, dexPath, entryClass);
        module.loader = loader;
        module.entry = (ModuleEntry) instance;
        module.env = new EnvImpl(baseDir, dexFile.getParentFile(), moduleId);
        module.entry.attach(module.env);
        try {
            // tabs 校验可选：声明坏了不挡模块打开。
            List<ModuleTab> tabs = module.entry.tabs();
            if (tabs != null) {
                for (ModuleTab tab : tabs) {
                    if (tab == null || tab.route == null) {
                        Log.w(TAG, "模块 " + moduleId + " 页签声明不完整");
                        break;
                    }
                }
            }
        } catch (Throwable t) {
            Log.w(TAG, "模块 " + moduleId + " tabs() 异常，忽略", t);
        }
        MODULES.put(moduleId, module);
        Log.i(TAG, "VPM 模块已加载: " + moduleId + " entry=" + entryClass);
        return module;
    }

    private static void deleteRecursively(File file) {
        if (file == null || !file.exists()) return;
        File[] children = file.listFiles();
        if (children != null) {
            for (File child : children) deleteRecursively(child);
        }
        //noinspection ResultOfMethodCallIgnored
        file.delete();
    }

    /** 内存加载候选 dex 字节：落盘 classes.dex 优先，
     * 原包 package.vpm 内 classes.dex 兜底（落盘件被截断/
     * 改坏时原包还在）。 */
    private static List<byte[]> moduleDexByteCandidates(File dexFile) {
        List<byte[]> out = new ArrayList<>();
        try {
            out.add(readAllBytes(dexFile));
        } catch (Throwable t) {
            Log.w(TAG, "读模块 dex 字节失败", t);
        }
        File pkg = new File(dexFile.getParentFile(), "package.vpm");
        if (pkg.isFile()) {
            try (ZipFile zip = new ZipFile(pkg)) {
                ZipEntry entry = zip.getEntry("classes.dex");
                if (entry != null) {
                    try (InputStream in = zip.getInputStream(entry)) {
                        out.add(readAllBytes(in));
                    }
                }
            } catch (Throwable t) {
                Log.w(TAG, "读模块原包 dex 字节失败", t);
            }
        }
        return out;
    }

    private static ClassLoader inMemoryLoader(byte[] dexBytes,
            ClassLoader parent) {
        if (Build.VERSION.SDK_INT < 26) {
            throw new IllegalStateException(
                    "本机安卓版本不支持内存加载 dex");
        }
        // ByteBuffer 须只读且内容完整，ART 直接 mmap 这份字节，
        // 不走文件权限/dex-opt，系统拒开文件时照样能加载。
        ByteBuffer buffer = ByteBuffer.wrap(dexBytes).asReadOnlyBuffer();
        return new InMemoryDexClassLoader(buffer, parent);
    }

    private static byte[] readAllBytes(File file) throws Exception {
        try (InputStream in = new FileInputStream(file)) {
            return readAllBytes(in);
        }
    }

    private static byte[] readAllBytes(InputStream in) throws Exception {
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        byte[] chunk = new byte[64 * 1024];
        int n;
        while ((n = in.read(chunk)) > 0) out.write(chunk, 0, n);
        return out.toByteArray();
    }

    /**
     * 唱KTV 曲库是在线 DB 整包下载（不是在线 SQL 查询）：
     * 模块先 POST {base}client/v5/app_db_version/latest 拿
     * {url,versionName}，再把整份 song.db（约 110MB）下载到
     * files/song.db，之后全部点歌/歌手/分类查询都走本地
     * SQLite（song/singer/song_type 表），播放地址再按歌曲
     * number 向其官方接口换取。所以曲库与播放接口是同一套
     * 编号体系，麦动 Muse 曲库（songs/singers 表、filename
     * 播放）表结构与编号都不同，整包塞过来也查不了、播不了，
     * 不能拿 GitHub 仓库地址当曲库源：模块会把自定义地址
     * 拼上 client/v5/app_db_version/latest 去 POST，仓库页
     * 返回 404、无 url，截图「曲库下载失败 github…」即此。
     * 适配口径：打开唱KTV 前把误填的 GitHub 仓库类自定义
     * 地址清掉、切回在线源，走模块默认双域名在线 DB 下载；
     * 用户真填的 .db 直链或 app_db_version 接口地址不动。
     */
    private static void sanitizeKtvDbConfig(String moduleId) {
        if (!"org.local.ktv".equals(moduleId) || appContext == null) return;
        try {
            SharedPreferences prefs = appContext.getSharedPreferences(
                    "feimao_ktv_prefs", Context.MODE_PRIVATE);
            String url = prefs.getString("db_online_url", "");
            if (url == null) return;
            String lower = url.trim().toLowerCase(java.util.Locale.ROOT);
            boolean bad = lower.contains("github.com/ktv668899/maidong-ktv")
                    || (lower.contains("github.com/")
                            && !lower.endsWith(".db"));
            if (bad) {
                prefs.edit()
                        .putString("db_online_url", "")
                        .putString("db_source", "online")
                        .apply();
                Log.i(TAG, "唱KTV 曲库自定义地址误填仓库页已清除，"
                        + "切回默认在线 DB 下载");
            }
        } catch (Throwable t) {
            Log.w(TAG, "唱KTV 曲库配置清理失败，忽略", t);
        }
    }

    /**
     * 音乐曲库内置自动加载：后台拉起唱KTV 模块（attach 只
     * 登记上下文、无界面副作用，入口进缓存与打开时同一份），
     * 再调模块自己的 FeimaoDb.ensureDb(null)——曲库已就绪
     * 只探活不重下，缺失/损坏走模块默认在线 DB 整包下载到
     * files/song.db（约 110MB 不塞进补丁包，每补丁都带
     * 一份不划算），用户选了本地源则尊重不自动下载。签名
     * 协议不复制进壳，下载全走模块自己的链；打开模块时
     * 界面 ensureDb 撞上正在下载会接上进度显示。失败只记
     * 日志，下次启动/打开再试，不挡主界面。
     */
    private static void preloadKtvMusicDb(String moduleId,
            String dexPath, String entryClass, File dataDir) {
        try {
            LoadedModule module = loadModule(moduleId, dexPath,
                    entryClass, dataDir);
            Class<?> dbClass = Class.forName("org.local.ktv.FeimaoDb",
                    true, module.loader);
            Class<?> cbClass = Class.forName(
                    "org.local.ktv.FeimaoDb$DlCb", true, module.loader);
            dbClass.getMethod("ensureDb", cbClass)
                    .invoke(null, new Object[]{null});
            Log.i(TAG, "唱KTV 曲库自动加载已触发（后台预载）");
        } catch (Throwable t) {
            Log.w(TAG, "唱KTV 曲库自动加载失败，下次启动再试", t);
        }
    }

    private static synchronized boolean closeModule(String moduleId) {
        return closeModuleLocked(moduleId);
    }

    private static boolean closeModuleLocked(String moduleId) {
        LoadedModule module = MODULES.remove(moduleId);
        if (module == null) return false;
        // 还开着的视图先销毁其页面，避免调进已 close 的入口。
        for (VpmPlatformView view
                : new ArrayList<>(VIEWS.values())) {
            if (moduleId.equals(view.moduleId)) view.destroyAllPages();
        }
        try {
            module.entry.close();
        } catch (Throwable t) {
            Log.w(TAG, "模块 " + moduleId + " close() 异常", t);
        }
        module.loader = null;
        module.entry = null;
        Log.i(TAG, "VPM 模块已卸载: " + moduleId);
        return true;
    }

    // ---------- PlatformView ----------

    private static final class VpmViewFactory extends PlatformViewFactory {
        VpmViewFactory() {
            super(StandardMessageCodec.INSTANCE);
        }

        @Override
        public PlatformView create(Context context, int viewId, Object args) {
            Map<String, Object> params = new HashMap<>();
            if (args instanceof Map) {
                for (Map.Entry<?, ?> entry : ((Map<?, ?>) args).entrySet()) {
                    if (entry.getKey() instanceof String) {
                        params.put((String) entry.getKey(), entry.getValue());
                    }
                }
            }
            VpmPlatformView view = new VpmPlatformView(context, viewId, params);
            VIEWS.put(viewId, view);
            return view;
        }
    }

    private static final class PageRecord {
        final ModulePage page;
        final View view;
        final String route;
        final String instanceId;

        PageRecord(ModulePage page, View view, String route,
                String instanceId) {
            this.page = page;
            this.view = view;
            this.route = route;
            this.instanceId = instanceId;
        }
    }

    static final class VpmPlatformView implements PlatformView, PageHost {
        final int viewId;
        final String moduleId;
        private final FrameLayout container;
        private final ArrayDeque<PageRecord> stack = new ArrayDeque<>();
        private LoadedModule module;
        private boolean disposed;
        private final Handler loopGuardHandler =
                new Handler(Looper.getMainLooper());
        private boolean loopGuardRunning;

        VpmPlatformView(Context factoryContext, int viewId,
                Map<String, Object> params) {
            this.viewId = viewId;
            Context ctx = liveContext() != null
                    ? liveContext() : factoryContext;
            container = new FrameLayout(ctx);
            container.setLayoutParams(new FrameLayout.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT,
                    ViewGroup.LayoutParams.MATCH_PARENT));
            String id = strParam(params, "moduleId");
            moduleId = id != null ? id : "unknown";
            String dexPath = strParam(params, "dexPath");
            String entry = strParam(params, "entry");
            String route = strParam(params, "route");
            String dataDirPath = strParam(params, "dataDir");
            try {
                if (dexPath == null || entry == null) {
                    throw new IllegalStateException(
                            "creationParams 缺 dexPath/entry");
                }
                File dataDir = dataDirPath != null
                        ? new File(dataDirPath) : null;
                module = loadModule(moduleId, dexPath, entry, dataDir);
                // 首页路由走入口 homeRoute() 契约：MusicK 在
                // 这里拉起原生后端（2591）再回 "home"，宿主
                // 此前从不调它、只按清单 route 直开页面，后端
                // 靠页面 startFlow 兜底才起（用户 2026-12-23
                // 截图「要这个的界面」首页整页）。回空/异常
                // 回落清单 route，不挡打开。
                String initialRoute = route != null ? route : "home";
                try {
                    String home = module.entry.homeRoute(instanceId());
                    if (home != null && !home.trim().isEmpty()) {
                        initialRoute = home.trim();
                    }
                } catch (Throwable t) {
                    Log.w(TAG, "模块 homeRoute 异常，回落清单 route", t);
                }
                pushPage(initialRoute, instanceId());
            } catch (Throwable t) {
                Log.e(TAG, "VPM 模块打开失败: " + moduleId, t);
                showError(ctx, t);
            }
            startSingleLoopGuard();
        }

        /**
         * 单曲循环守卫（用户 2026-12-23 20:57「单曲循环
         * 唱完就停止了没有循环」）：MusicK 等 WebView 音乐
         * 模块的单曲循环只靠页面 JS 在 ended 时
         * currentTime=0 再 play()，且 play() 失败被 catch
         * 吞掉不重试——解析链过期/失效、回跳要重新拉流
         * 失败时就停在歌尾不循环。模块包是现成 vpm、
         * 本机源码又是旧版不能重打降级，宿主在模块
         * WebView 里注入守卫：单曲模式给 audio 设原生
         * loop（ended 不触发、从缓冲直接重播），睡眠
         * 定时「播完当前首」时不设 loop 照常停；万一
         * 仍 ended 停在歌尾且用户没暂停，兜底回跳重播，
         * 还起不来就走模块自己的 playerToggle 重解析
         * 当前首。页面重载守卫标记即消失，宿主周期
         * 重注入；视图保活收起成迷你条时不 dispose，
         * 守卫照跑，后台单曲循环不断。非 __MU 页面
         * 注入后直接空转，不影响唱KTV 等其它模块。
         */
        private static final String SINGLE_LOOP_GUARD_JS =
                "(function(){try{"
                + "if(window.__hmSingleLoopGuard)return;"
                + "window.__hmSingleLoopGuard=1;"
                + "var lastFix=0;"
                + "setInterval(function(){try{"
                + "var MU=window.__MU;if(!MU||!MU.P)return;"
                + "var P=MU.P,a=P.audio;if(!a)return;"
                + "var sleepAfter=false;"
                + "try{sleepAfter=!!(MU.sleepState&&MU.sleepState()"
                + "&&MU.sleepState().mode==='after');}catch(e){}"
                + "var wantLoop=P.mode==='one'&&!sleepAfter;"
                + "if(a.loop!==wantLoop)a.loop=wantLoop;"
                + "if(!wantLoop||!P.wantPlay||P.loading)return;"
                + "var dur=(a.duration&&isFinite(a.duration))"
                + "?a.duration:0;"
                + "var atEnd=a.ended||(dur>0&&a.paused"
                + "&&(a.currentTime||0)>=dur-0.35);"
                + "if(!atEnd)return;"
                + "var now=Date.now();"
                + "if(now-lastFix<2500)return;lastFix=now;"
                + "try{a.currentTime=0;}catch(e){}"
                + "var p=a.play();"
                + "if(p&&p.catch)p.catch(function(){try{"
                + "if(MU.playerToggle)MU.playerToggle();"
                + "}catch(e){}});"
                + "setTimeout(function(){try{"
                + "if(P.mode==='one'&&P.wantPlay&&a.paused"
                + "&&MU.playerToggle)MU.playerToggle();"
                + "}catch(e){}},1800);"
                + "}catch(e){}},500);"
                + "}catch(e){}})();";

        private final Runnable loopGuardTick = new Runnable() {
            @Override
            public void run() {
                if (disposed || !loopGuardRunning) return;
                try {
                    List<WebView> webViews = new ArrayList<>();
                    collectWebViews(container, webViews);
                    for (WebView webView : webViews) {
                        try {
                            webView.evaluateJavascript(
                                    SINGLE_LOOP_GUARD_JS, null);
                        } catch (Throwable ignored) {
                        }
                    }
                } catch (Throwable ignored) {
                }
                loopGuardHandler.postDelayed(this, 1500);
            }
        };

        private void startSingleLoopGuard() {
            if (loopGuardRunning) return;
            loopGuardRunning = true;
            loopGuardHandler.postDelayed(loopGuardTick, 800);
        }

        private void stopSingleLoopGuard() {
            loopGuardRunning = false;
            loopGuardHandler.removeCallbacks(loopGuardTick);
        }

        private static void collectWebViews(View view,
                List<WebView> out) {
            if (view instanceof WebView) {
                out.add((WebView) view);
                return;
            }
            if (view instanceof ViewGroup) {
                ViewGroup group = (ViewGroup) view;
                for (int i = 0; i < group.getChildCount(); i++) {
                    collectWebViews(group.getChildAt(i), out);
                }
            }
        }

        private static String strParam(Map<String, Object> params,
                String key) {
            Object value = params.get(key);
            return value instanceof String && !((String) value).isEmpty()
                    ? (String) value : null;
        }

        private void showError(Context ctx, Throwable t) {
            TextView text = new TextView(ctx);
            String detail = t.getMessage() != null
                    ? t.getMessage() : t.toString();
            text.setText("音乐模块打开失败\n" + detail);
            text.setTextSize(15);
            int pad = (int) (24 * ctx.getResources()
                    .getDisplayMetrics().density);
            text.setPadding(pad, pad, pad, pad);
            container.removeAllViews();
            container.addView(text, new FrameLayout.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT,
                    ViewGroup.LayoutParams.MATCH_PARENT));
        }

        @Override
        public View getView() {
            return container;
        }

        @Override
        public void dispose() {
            disposed = true;
            stopSingleLoopGuard();
            VIEWS.remove(viewId);
            // 只销毁页面，不 close 入口：音乐后台续播，
            // 入口按 moduleId 缓存，下次打开复用。
            destroyAllPages();
        }

        void destroyAllPages() {
            while (!stack.isEmpty()) {
                PageRecord record = stack.removeLast();
                destroyQuietly(record);
            }
            container.removeAllViews();
        }

        private void destroyQuietly(PageRecord record) {
            try {
                record.page.destroy();
            } catch (Throwable t) {
                Log.w(TAG, "模块页 destroy 异常 route=" + record.route, t);
            }
        }

        /** back 契约：当前页 onBack 消费或页栈>1 弹栈为 true。 */
        boolean handleBack() {
            if (disposed || stack.isEmpty()) return false;
            PageRecord top = stack.peekLast();
            try {
                if (top.page.onBack()) return true;
            } catch (Throwable t) {
                Log.w(TAG, "模块页 onBack 异常 route=" + top.route, t);
            }
            if (stack.size() > 1) {
                popPage();
                return true;
            }
            return false;
        }

        private void popPage() {
            PageRecord top = stack.removeLast();
            container.removeView(top.view);
            destroyQuietly(top);
            PageRecord next = stack.peekLast();
            if (next != null) {
                next.view.setVisibility(View.VISIBLE);
                visibleQuietly(next);
            }
        }

        private void visibleQuietly(PageRecord record) {
            try {
                record.page.onVisible();
            } catch (Throwable t) {
                Log.w(TAG, "模块页 onVisible 异常 route=" + record.route, t);
            }
        }

        private void hiddenQuietly(PageRecord record) {
            try {
                record.page.onHidden();
            } catch (Throwable t) {
                Log.w(TAG, "模块页 onHidden 异常 route=" + record.route, t);
            }
        }

        /**
         * push 新页；同 route+instanceId 已在栈中则弹回该页
         * （instanceId 语义：同一实例不重复开），栈顶相同则无操作。
         */
        void pushPage(String route, String instanceId) {
            if (disposed || module == null || module.entry == null) return;
            if (instanceId != null && !instanceId.isEmpty()) {
                List<PageRecord> records = new ArrayList<>(stack);
                for (int i = records.size() - 1; i >= 0; i--) {
                    PageRecord record = records.get(i);
                    if (route.equals(record.route)
                            && instanceId.equals(record.instanceId)) {
                        if (i == records.size() - 1) return;
                        while (stack.size() > i + 1) {
                            PageRecord top = stack.removeLast();
                            container.removeView(top.view);
                            destroyQuietly(top);
                        }
                        record.view.setVisibility(View.VISIBLE);
                        visibleQuietly(record);
                        return;
                    }
                }
            }
            ModulePage page;
            View view;
            try {
                page = module.entry.pages().create(route, instanceId);
                if (page == null) {
                    throw new IllegalStateException(
                            "模块未建出页面 route=" + route);
                }
                Bundle bundle = new Bundle();
                bundle.putString("route", route);
                bundle.putString("instanceId", instanceId);
                bundle.putString("moduleId", moduleId);
                view = page.createView(this, bundle);
                if (view == null) {
                    throw new IllegalStateException(
                            "模块页 View 为空 route=" + route);
                }
            } catch (Throwable t) {
                Log.e(TAG, "模块页打开失败 route=" + route, t);
                message("页面打开失败：" + route);
                return;
            }
            PageRecord oldTop = stack.peekLast();
            if (oldTop != null) {
                hiddenQuietly(oldTop);
                oldTop.view.setVisibility(View.GONE);
            }
            if (view.getParent() instanceof ViewGroup) {
                ((ViewGroup) view.getParent()).removeView(view);
            }
            container.addView(view, new FrameLayout.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT,
                    ViewGroup.LayoutParams.MATCH_PARENT));
            PageRecord record = new PageRecord(page, view, route, instanceId);
            stack.addLast(record);
            visibleQuietly(record);
        }

        // ---------- PageHost ----------

        @Override
        public Context context() {
            Context ctx = liveContext();
            return ctx != null ? ctx : container.getContext();
        }

        @Override
        public ModuleEnvironment environment() {
            return module != null ? module.env : null;
        }

        @Override
        public String instanceId() {
            return moduleId + "#" + viewId;
        }

        @Override
        public void message(String text) {
            VpmModuleHost.message(text);
        }

        @Override
        public void image(String url, ImageView view) {
            VpmModuleHost.image(url, view);
        }

        @Override
        public <T> void request(Callable<T> callable, Consumer<T> success,
                Consumer<Throwable> error) {
            VpmModuleHost.request(callable, success, error);
        }

        @Override
        public void openPage(String route, String instanceId) {
            if (route == null) return;
            if (Looper.myLooper() == Looper.getMainLooper()) {
                pushPage(route, instanceId);
            } else {
                MAIN.post(() -> pushPage(route, instanceId));
            }
        }

        @Override
        public void back() {
            // 唱KTV 页内返回钮走 PageHost.back()：子页弹栈，
            // 根页经通道通知 Dart 关模块页（不调当前页 onBack，
            // 避免模块主动返回又被自己消费成死循环）。
            Runnable action = () -> {
                if (disposed || stack.isEmpty()) return;
                if (stack.size() > 1) {
                    popPage();
                    return;
                }
                MethodChannel ch = channel;
                if (ch == null) return;
                Map<String, Object> args = new HashMap<>();
                args.put("moduleId", moduleId);
                args.put("viewId", viewId);
                try {
                    ch.invokeMethod("closePage", args);
                } catch (Throwable t) {
                    Log.w(TAG, "closePage invoke 失败", t);
                }
            };
            if (Looper.myLooper() == Looper.getMainLooper()) {
                action.run();
            } else {
                MAIN.post(action);
            }
        }

        @Override
        public void permissions(String[] permissions,
                Consumer<Map<String, Boolean>> callback) {
            VpmModuleHost.permissions(permissions, callback);
        }

        @Override
        public void launch(Intent intent, Consumer<ExternalResult> callback) {
            VpmModuleHost.launch(intent, callback);
        }

        @Override
        public void play(String url, String title) {
            VpmModuleHost.play(url, title, moduleId);
        }

        @Override
        public boolean isVodHome() {
            return false;
        }

        @Override
        public void openDetail(String sourceKey, String vodId,
                String title, String poster) {
            Log.i(TAG, "openDetail " + sourceKey + " " + vodId
                    + " " + title);
            message(title != null && !title.isEmpty()
                    ? title : "详情");
        }

        @Override
        public void openMedia(ModuleMedia media) {
            if (media == null || module == null || module.entry == null) {
                return;
            }
            // 起播集：startLine/startEpisode 命中优先，否则首线首集。
            ModuleLine line = null;
            ModuleEpisode episode = null;
            for (ModuleLine candidate : media.lines) {
                if (line == null) line = candidate;
                if (media.startLine != null
                        && media.startLine.equals(candidate.name)) {
                    line = candidate;
                    break;
                }
            }
            if (line != null) {
                for (ModuleEpisode candidate : line.episodes) {
                    if (episode == null) episode = candidate;
                    if (media.startEpisode != null
                            && media.startEpisode.equals(candidate.id)) {
                        episode = candidate;
                        break;
                    }
                }
            }
            if (episode == null) {
                message("没有可播放的集");
                return;
            }
            final ModuleLine playLine = line;
            final ModuleEpisode playEpisode = episode;
            final MediaResolver resolver;
            try {
                resolver = module.entry.media();
            } catch (Throwable t) {
                Log.w(TAG, "media() 异常", t);
                return;
            }
            if (resolver == null || !playEpisode.dynamic) {
                // 直链集直接交壳播放器。
                if (playEpisode.resource != null
                        && playEpisode.resource.startsWith("http")) {
                    play(playEpisode.resource,
                            media.title != null ? media.title
                                    : playEpisode.label);
                    return;
                }
                if (resolver == null) return;
            }
            IO.execute(() -> {
                try {
                    org.json.JSONObject resolved = resolver.resolve(
                            instanceId(), media.id,
                            playLine != null ? playLine.name : "",
                            playEpisode);
                    String url = resolved != null
                            ? resolved.optString("url", "") : "";
                    if (!url.isEmpty()) {
                        play(url, media.title != null ? media.title
                                : playEpisode.label);
                    } else {
                        message("解析无播放地址");
                    }
                } catch (Throwable t) {
                    Log.w(TAG, "openMedia resolve 失败", t);
                    message("播放解析失败");
                }
            });
        }

        @Override
        public boolean systemBars(int statusBarColor,
                int navigationBarColor, boolean lightBars) {
            Activity a = activity;
            if (a == null) return false;
            MAIN.post(() -> {
                try {
                    Window window = a.getWindow();
                    window.setStatusBarColor(statusBarColor);
                    window.setNavigationBarColor(navigationBarColor);
                    if (Build.VERSION.SDK_INT >= 23) {
                        int flags = window.getDecorView()
                                .getSystemUiVisibility();
                        if (lightBars) {
                            flags |= View.SYSTEM_UI_FLAG_LIGHT_STATUS_BAR;
                        } else {
                            flags &= ~View.SYSTEM_UI_FLAG_LIGHT_STATUS_BAR;
                        }
                        if (Build.VERSION.SDK_INT >= 26) {
                            if (lightBars) {
                                flags |= View
                                        .SYSTEM_UI_FLAG_LIGHT_NAVIGATION_BAR;
                            } else {
                                flags &= ~View
                                        .SYSTEM_UI_FLAG_LIGHT_NAVIGATION_BAR;
                            }
                        }
                        window.getDecorView().setSystemUiVisibility(flags);
                    }
                } catch (Throwable t) {
                    Log.w(TAG, "systemBars 失败", t);
                }
            });
            return true;
        }
    }

    // ---------- PageHost 服务实现 ----------

    private static void message(String text) {
        if (text == null || text.isEmpty()) return;
        MAIN.post(() -> {
            Context ctx = liveContext();
            if (ctx != null) {
                Toast.makeText(ctx, text, Toast.LENGTH_SHORT).show();
            }
        });
    }

    private static void play(String url, String title, String moduleId) {
        if (url == null || url.isEmpty()) return;
        MAIN.post(() -> {
            MethodChannel ch = channel;
            if (ch == null) {
                Log.w(TAG, "play 无通道（Dart 未就绪）: " + url);
                return;
            }
            Map<String, Object> args = new HashMap<>();
            args.put("url", url);
            args.put("title", title != null ? title : "");
            // 契约外附加：Dart 按 moduleId 过滤多模块页的 play。
            args.put("moduleId", moduleId != null ? moduleId : "");
            try {
                ch.invokeMethod("play", args);
            } catch (Throwable t) {
                Log.w(TAG, "play invoke 失败", t);
            }
        });
    }

    private static <T> void request(Callable<T> callable,
            Consumer<T> success, Consumer<Throwable> error) {
        if (callable == null) return;
        IO.execute(() -> {
            T value;
            try {
                value = callable.call();
            } catch (Throwable t) {
                if (error != null) MAIN.post(() -> acceptQuietly(error, t));
                return;
            }
            if (success != null) {
                T result = value;
                MAIN.post(() -> acceptQuietly(success, result));
            }
        });
    }

    private static <T> void acceptQuietly(Consumer<T> consumer, T value) {
        try {
            consumer.accept(value);
        } catch (Throwable t) {
            Log.w(TAG, "模块回调异常", t);
        }
    }

    private static synchronized int allocateRequestCode() {
        int code = nextRequestCode;
        nextRequestCode = code + 1 >= REQUEST_LIMIT
                ? REQUEST_BASE : code + 1;
        return code;
    }

    private static final class PendingPermissions {
        final String[] permissions;
        final Consumer<Map<String, Boolean>> callback;

        PendingPermissions(String[] permissions,
                Consumer<Map<String, Boolean>> callback) {
            this.permissions = permissions;
            this.callback = callback;
        }
    }

    private static void permissions(String[] permissions,
            Consumer<Map<String, Boolean>> callback) {
        if (callback == null) return;
        String[] perms = permissions != null
                ? permissions : new String[0];
        MAIN.post(() -> {
            Map<String, Boolean> granted = new HashMap<>();
            List<String> missing = new ArrayList<>();
            Context ctx = liveContext();
            for (String perm : perms) {
                boolean ok = ctx != null && ctx.checkSelfPermission(perm)
                        == PackageManager.PERMISSION_GRANTED;
                granted.put(perm, ok);
                if (!ok) missing.add(perm);
            }
            Activity a = activity;
            if (missing.isEmpty() || a == null) {
                acceptQuietly(callback, granted);
                return;
            }
            int code = allocateRequestCode();
            synchronized (PERM_PENDING) {
                PERM_PENDING.put(code,
                        new PendingPermissions(perms, callback));
            }
            try {
                // 无 AndroidX：Activity.requestPermissions（API 23+，
                // minSdk 24）。未在 Manifest 声明的权限系统直接拒绝
                // 并回调，不抛异常。
                a.requestPermissions(
                        missing.toArray(new String[0]), code);
            } catch (Throwable t) {
                synchronized (PERM_PENDING) {
                    PERM_PENDING.remove(code);
                }
                Log.w(TAG, "权限请求失败", t);
                acceptQuietly(callback, granted);
            }
        });
    }

    @Override
    public boolean onRequestPermissionsResult(int requestCode,
            String[] permissions, int[] grantResults) {
        PendingPermissions pending;
        synchronized (PERM_PENDING) {
            pending = PERM_PENDING.remove(requestCode);
        }
        if (pending == null) return false;
        Map<String, Boolean> result = new HashMap<>();
        Context ctx = liveContext();
        for (String perm : pending.permissions) {
            boolean ok = ctx != null && ctx.checkSelfPermission(perm)
                    == PackageManager.PERMISSION_GRANTED;
            if (!ok && permissions != null && grantResults != null) {
                for (int i = 0; i < permissions.length
                        && i < grantResults.length; i++) {
                    if (perm.equals(permissions[i])) {
                        ok = grantResults[i]
                                == PackageManager.PERMISSION_GRANTED;
                        break;
                    }
                }
            }
            result.put(perm, ok);
        }
        acceptQuietly(pending.callback, result);
        return true;
    }

    private static void launch(Intent intent,
            Consumer<ExternalResult> callback) {
        if (callback == null) return;
        MAIN.post(() -> {
            Activity a = activity;
            if (a == null || intent == null) {
                acceptQuietly(callback, new ExternalResult(
                        Activity.RESULT_CANCELED, null));
                return;
            }
            int code = allocateRequestCode();
            synchronized (LAUNCH_PENDING) {
                LAUNCH_PENDING.put(code, callback);
            }
            try {
                a.startActivityForResult(intent, code);
            } catch (Throwable t) {
                synchronized (LAUNCH_PENDING) {
                    LAUNCH_PENDING.remove(code);
                }
                Log.w(TAG, "launch 失败", t);
                acceptQuietly(callback, new ExternalResult(
                        Activity.RESULT_CANCELED, null));
            }
        });
    }

    @Override
    public boolean onActivityResult(int requestCode, int resultCode,
            Intent data) {
        Consumer<ExternalResult> callback;
        synchronized (LAUNCH_PENDING) {
            callback = LAUNCH_PENDING.remove(requestCode);
        }
        if (callback == null) return false;
        acceptQuietly(callback, new ExternalResult(resultCode, data));
        return true;
    }

    // ---------- 图片加载 ----------

    private static void image(String url, ImageView view) {
        if (url == null || url.isEmpty() || view == null) return;
        IMAGE_EXPECTED.put(view, url);
        Bitmap cached = IMAGE_CACHE.get(url);
        if (cached != null) {
            MAIN.post(() -> {
                if (url.equals(IMAGE_EXPECTED.get(view))) {
                    view.setImageBitmap(cached);
                }
            });
            return;
        }
        IO.execute(() -> {
            Bitmap bitmap = null;
            try {
                bitmap = loadBitmap(url);
            } catch (Throwable t) {
                Log.w(TAG, "图片加载失败: " + url, t);
            }
            if (bitmap == null) return;
            IMAGE_CACHE.put(url, bitmap);
            Bitmap result = bitmap;
            MAIN.post(() -> {
                if (url.equals(IMAGE_EXPECTED.get(view))) {
                    view.setImageBitmap(result);
                }
            });
        });
    }

    private static Bitmap loadBitmap(String url) throws Exception {
        byte[] bytes;
        if (url.startsWith("data:")) {
            int comma = url.indexOf(',');
            if (comma < 0) return null;
            bytes = Base64.decode(url.substring(comma + 1), Base64.DEFAULT);
        } else if (url.startsWith("http://") || url.startsWith("https://")) {
            bytes = fetchBytes(url);
        } else if (url.startsWith("content://")) {
            Context ctx = liveContext();
            if (ctx == null) return null;
            try (InputStream input = ctx.getContentResolver()
                    .openInputStream(Uri.parse(url))) {
                if (input == null) return null;
                bytes = readAll(input);
            }
        } else {
            String path = url.startsWith("file://")
                    ? Uri.parse(url).getPath() : url;
            if (path == null) return null;
            try (InputStream input = new FileInputStream(path)) {
                bytes = readAll(input);
            }
        }
        if (bytes == null || bytes.length == 0) return null;
        BitmapFactory.Options bounds = new BitmapFactory.Options();
        bounds.inJustDecodeBounds = true;
        BitmapFactory.decodeByteArray(bytes, 0, bytes.length, bounds);
        BitmapFactory.Options options = new BitmapFactory.Options();
        options.inSampleSize = sampleSize(bounds.outWidth, bounds.outHeight);
        return BitmapFactory.decodeByteArray(bytes, 0, bytes.length, options);
    }

    private static int sampleSize(int width, int height) {
        int sample = 1;
        while (width / (sample * 2) >= MAX_IMAGE_PX
                || height / (sample * 2) >= MAX_IMAGE_PX) {
            sample *= 2;
        }
        return sample;
    }

    private static byte[] fetchBytes(String url) throws Exception {
        HttpURLConnection conn = (HttpURLConnection)
                new URL(url).openConnection();
        conn.setConnectTimeout(10_000);
        conn.setReadTimeout(15_000);
        conn.setInstanceFollowRedirects(true);
        conn.setRequestProperty("User-Agent",
                "Mozilla/5.0 (Linux; Android) AppleWebKit/537.36");
        try {
            int code = conn.getResponseCode();
            if (code < 200 || code >= 300) return null;
            try (InputStream input = conn.getInputStream()) {
                return readAll(input);
            }
        } finally {
            conn.disconnect();
        }
    }

    private static byte[] readAll(InputStream input) throws Exception {
        ByteArrayOutputStream output = new ByteArrayOutputStream();
        byte[] buffer = new byte[16 * 1024];
        int count;
        int total = 0;
        while ((count = input.read(buffer)) >= 0) {
            total += count;
            if (total > 24 * 1024 * 1024) {
                throw new IllegalStateException("图片过大");
            }
            output.write(buffer, 0, count);
        }
        return output.toByteArray();
    }
}
