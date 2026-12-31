package com.hongmeng.hotpatch;

import android.app.Activity;
import android.app.Application;
import android.content.ComponentCallbacks2;
import android.content.res.Configuration;
import android.graphics.Rect;
import android.net.ConnectivityManager;
import android.net.Network;
import android.net.NetworkCapabilities;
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
import android.app.AlertDialog;
import android.graphics.drawable.Drawable;
import android.text.InputType;
import android.widget.Button;
import android.widget.EditText;
import android.widget.HorizontalScrollView;
import android.widget.LinearLayout;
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
import com.fongmi.vodplus.module.ModuleTasks;
import com.fongmi.vodplus.module.actress.ActressHost;
import com.fongmi.vodplus.module.slot.SlotHost;
import com.fongmi.vodplus.module.slot.SlotInfo;
import com.fongmi.vodplus.module.ModuleTab;
import com.fongmi.vodplus.module.CrawlerEngine;
import com.fongmi.vodplus.module.ModuleUi;
import com.fongmi.vodplus.module.NativeLibraries;
import com.fongmi.vodplus.module.PageHost;
import com.fongmi.vodplus.module.PageWidgets;
import com.fongmi.vodplus.module.ProxyHost;
import com.fongmi.vodplus.module.SourceRequest;
import com.fongmi.vodplus.module.VpnControl;
import com.github.catvod.Proxy;
import com.github.catvod.crawler.Spider;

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
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.ScheduledFuture;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.HashSet;
import java.util.Set;
import java.util.function.Consumer;
import java.util.function.IntConsumer;

import org.json.JSONArray;
import org.json.JSONObject;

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
        registerHostLifecycleCallbacks();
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
                        "media_key", "ktv_db_preload", "engine_call",
                        "native_libraries", "module_ui", "vpn_stub",
                        "sdk12", "lifecycle", "lifecycle.visibility",
                        "tasks", "network.events", "page.toolbar",
                        "actress.host.v1", "play.lines",
                        "page.edgeToEdge", "slots"));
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
                Object uninstallArg = call.argument("uninstall");
                boolean uninstall = Boolean.TRUE.equals(uninstallArg);
                result.success(moduleId != null
                        && closeModule(moduleId, uninstall));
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
            case "loadModule": {
                // 引擎模块装完/启动即加载登记站源，不等打开页。
                final String moduleId = stringArg(call, "moduleId");
                final String dexPath = stringArg(call, "dexPath");
                final String entry = stringArg(call, "entry");
                final String dataDir = stringArg(call, "dataDir");
                final boolean lifecycle = Boolean.TRUE.equals(
                        call.argument("lifecycle"));
                final Integer versionCode = intArg(call, "versionCode");
                final String event = stringArg(call, "event");
                final Integer previousVersionCode =
                        intArg(call, "previousVersionCode");
                final Integer proxyPort = intArg(call, "proxyPort");
                if (proxyPort != null) Proxy.setPort(proxyPort);
                if (moduleId == null || dexPath == null || entry == null) {
                    result.success(false);
                    break;
                }
                IO.execute(() -> {
                    boolean ok = true;
                    try {
                        loadModule(moduleId, dexPath, entry,
                                dataDir == null ? null : new File(dataDir),
                                lifecycle,
                                versionCode == null ? 0 : versionCode,
                                event,
                                previousVersionCode == null
                                        ? 0 : previousVersionCode);
                    } catch (Throwable t) {
                        ok = false;
                        Log.w(TAG, "loadModule 失败 " + moduleId, t);
                    }
                    final boolean done = ok;
                    MAIN.post(() -> result.success(done));
                });
                break;
            }
            case "registeredSources": {
                List<Map<String, Object>> rows = new ArrayList<>();
                for (ModuleSource source : REGISTERED_SOURCES.values()) {
                    Map<String, Object> row = new HashMap<>();
                    row.put("moduleId", source.moduleId);
                    row.put("instanceId", source.instanceId);
                    row.put("name", source.name);
                    row.put("api", source.api);
                    row.put("extension", source.extension);
                    rows.add(row);
                }
                result.success(rows);
                break;
            }
            case "engineCall": {
                final Integer engineProxyPort = intArg(call, "proxyPort");
                if (engineProxyPort != null) {
                    Proxy.setPort(engineProxyPort);
                }
                // 引擎站源调用在 IO 线程跑 Spider，JSON 回 Dart。
                final Map<String, Object> args = new HashMap<>();
                if (call.arguments instanceof Map) {
                    for (Map.Entry<?, ?> e
                            : ((Map<?, ?>) call.arguments).entrySet()) {
                        if (e.getKey() instanceof String) {
                            args.put((String) e.getKey(), e.getValue());
                        }
                    }
                }
                IO.execute(() -> {
                    try {
                        Map<String, Object> out = engineCall(args);
                        MAIN.post(() -> result.success(out));
                    } catch (Throwable t) {
                        Log.w(TAG, "engineCall 失败", t);
                        final String message = t.getMessage() != null
                                ? t.getMessage() : String.valueOf(t);
                        MAIN.post(() -> result.error(
                                "engine_call", message, null));
                    }
                });
                break;
            }
            case "playFailed": {
                // 播失败回调换线（批1）：Dart 播放器线路失败
                // 通知插件 entry.onPlayFailed，插件可换线重播。
                String failedModuleId = stringArg(call, "moduleId");
                LoadedModule failedModule = failedModuleId == null
                        ? null : MODULES.get(failedModuleId);
                boolean delivered = false;
                if (failedModule != null && failedModule.entry != null) {
                    try {
                        Integer lineIndex = intArg(call, "lineIndex");
                        failedModule.entry.onPlayFailed(
                                stringArg(call, "bookId"),
                                lineIndex == null ? 0 : lineIndex,
                                stringArg(call, "url"));
                        delivered = true;
                    } catch (Throwable t) {
                        Log.w(TAG, "onPlayFailed 回调异常", t);
                    }
                }
                result.success(delivered);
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
        // dex 内容指纹（长度+修改时间）：路径固定不变，
        // 换 dex 后缓存命中只比路径会拿旧入口实例。
        long dexLength;
        long dexModified;
        ClassLoader loader;
        ModuleEntry entry;
        EnvImpl env;
        CrawlerEngine engine;
        boolean lifecycle;
        int versionCode;
        volatile boolean ready;
        TasksImpl tasks;
        final Map<String, Spider> spiders = new HashMap<>();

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
                    // 站源登记真进站源列表（2026-12-24 审计：
                    // 此前只记日志存 map 无消费端）：通知 Dart
                    // 登记行，打开走 engineCall 调 Spider。
                    if (source != null) {
                        Log.i(TAG, "模块站源注册: " + source.moduleId
                                + " " + source.name + " " + source.api);
                        REGISTERED_SOURCES.put(
                                source.moduleId + ":" + source.instanceId,
                                source);
                        Map<String, Object> args = new HashMap<>();
                        args.put("moduleId", source.moduleId);
                        args.put("instanceId", source.instanceId);
                        args.put("name", source.name);
                        args.put("api", source.api);
                        args.put("extension", source.extension);
                        notifyDart("sourceRegistered", args);
                    }
                }

                @Override
                public void removeSource(String mid, String instanceId) {
                    REGISTERED_SOURCES.remove(mid + ":" + instanceId);
                    Map<String, Object> args = new HashMap<>();
                    args.put("moduleId", mid);
                    args.put("instanceId", instanceId);
                    notifyDart("sourceRemoved", args);
                }

                @Override
                public void showModulePage(String mid, String route,
                        String title) {
                    Map<String, Object> args = new HashMap<>();
                    args.put("moduleId", mid);
                    args.put("route", route);
                    args.put("title", title);
                    notifyDart("showModulePage", args);
                }
            };
        }

        @Override
        public File assetsDirectory() {
            File dir = moduleDir;
            if (dir == null) return null;
            File assets = new File(dir, "assets");
            //noinspection ResultOfMethodCallIgnored
            assets.mkdirs();
            return assets;
        }

        @Override
        public ProxyHost proxy() {
            return PROXY_HOST;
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
            if (capability == null) return false;
            switch (capability) {
                case "lifecycle":
                case "lifecycle.visibility":
                case "tasks":
                case "network.events":
                case "page.toolbar":
                case "page.edgeToEdge":
                case "slots":
                    return true;
                case "actress.host.v1":
                    return "com.fanren.actress".equals(moduleId);
                default:
                    return capability.contains("native")
                            || capability.contains("media")
                            || capability.contains("source");
            }
        }

        @Override
        public ModuleTasks tasks() {
            LoadedModule module = MODULES.get(moduleId);
            if (module == null) {
                throw new IllegalStateException("模块未加载: " + moduleId);
            }
            if (module.tasks == null) module.tasks = new TasksImpl(module);
            return module.tasks;
        }

        @Override
        public ActressHost actress() {
            // 演员库宿主桥真实现（批1）：转发 Dart 桥，
            // 仅演员库插件可调，其余模块回错误 JSON。
            return (method, argsJson, callback) -> {
                java.util.function.Consumer<String> cb = callback;
                if (!"com.fanren.actress".equals(moduleId)) {
                    if (cb != null) {
                        cb.accept("{\"ok\":false,"
                                + "\"error\":\"宿主桥只对演员库插件开放\"}");
                    }
                    return;
                }
                MethodChannel ch = channel;
                if (ch == null) {
                    if (cb != null) {
                        cb.accept("{\"ok\":false,"
                                + "\"error\":\"宿主通道未就绪\"}");
                    }
                    return;
                }
                Map<String, Object> args = new HashMap<>();
                args.put("moduleId", moduleId);
                args.put("method", method);
                args.put("argsJson", argsJson == null ? "" : argsJson);
                Runnable action = () -> ch.invokeMethod(
                        "actressHostCall", args,
                        new MethodChannel.Result() {
                            @Override
                            public void success(Object result) {
                                if (cb != null) {
                                    cb.accept(result instanceof String
                                            ? (String) result
                                            : "{\"ok\":true}");
                                }
                            }

                            @Override
                            public void error(String code,
                                    String message, Object details) {
                                if (cb != null) {
                                    cb.accept("{\"ok\":false,"
                                            + "\"error\":\"宿主桥调用失败\"}");
                                }
                            }

                            @Override
                            public void notImplemented() {
                                if (cb != null) {
                                    cb.accept("{\"ok\":false,"
                                            + "\"error\":\"宿主桥未实现\"}");
                                }
                            }
                        });
                if (Looper.myLooper() == Looper.getMainLooper()) {
                    action.run();
                } else {
                    MAIN.post(action);
                }
            };
        }
    }

    /** sdk12 任务实现：单线程调度、周期不重叠、停用全取消。 */
    private static final class TasksImpl implements ModuleTasks {
        private final LoadedModule module;
        private final ScheduledExecutorService executor;
        private final Set<Handle> handles = new HashSet<>();
        private final AtomicBoolean active = new AtomicBoolean(true);
        private ConnectivityManager.NetworkCallback networkCallback;

        TasksImpl(LoadedModule module) {
            this.module = module;
            this.executor = Executors.newSingleThreadScheduledExecutor(
                    runnable -> {
                        Thread thread = new Thread(runnable,
                                "vpm-tasks-" + module.moduleId);
                        thread.setDaemon(true);
                        return thread;
                    });
        }

        @Override
        public boolean isActive() {
            return active.get();
        }

        private Handle track(ScheduledFuture<?> future) {
            Handle handle = new Handle() {
                @Override
                public void cancel() {
                    future.cancel(false);
                    synchronized (handles) {
                        handles.remove(this);
                    }
                }
            };
            synchronized (handles) {
                handles.add(handle);
            }
            return handle;
        }

        private Runnable guarded(Runnable action) {
            return () -> {
                if (!active.get()) return;
                try {
                    action.run();
                } catch (Throwable t) {
                    Log.w(TAG, "模块任务异常 " + module.moduleId, t);
                }
            };
        }

        @Override
        public Handle schedule(Runnable action, long delay,
                TimeUnit unit) {
            return track(executor.schedule(guarded(action),
                    Math.max(0, delay), unit));
        }

        @Override
        public Handle scheduleAtFixedRate(Runnable action, long delay,
                long period, TimeUnit unit) {
            // scheduleWithFixedDelay 保证同一任务不重叠、
            // 错过周期不补跑。
            return track(executor.scheduleWithFixedDelay(
                    guarded(action), Math.max(0, delay),
                    Math.max(1, period), unit));
        }

        @Override
        public Handle onNetworkChanged(Consumer<Boolean> listener) {
            ConnectivityManager cm = connectivityManager();
            AtomicBoolean cancelled = new AtomicBoolean(false);
            Handle handle = new Handle() {
                @Override
                public void cancel() {
                    cancelled.set(true);
                    synchronized (handles) {
                        handles.remove(this);
                    }
                }
            };
            synchronized (handles) {
                handles.add(handle);
            }
            if (cm == null) {
                executor.execute(() -> {
                    if (!cancelled.get() && active.get()) {
                        listener.accept(false);
                    }
                });
                return handle;
            }
            executor.execute(() -> {
                if (!cancelled.get() && active.get()) {
                    listener.accept(hasNetwork(cm));
                }
            });
            if (Build.VERSION.SDK_INT >= 24) {
                ConnectivityManager.NetworkCallback callback =
                        new ConnectivityManager.NetworkCallback() {
                            @Override
                            public void onAvailable(Network network) {
                                notifyNetwork(listener, cancelled, true);
                            }

                            @Override
                            public void onLost(Network network) {
                                notifyNetwork(listener, cancelled,
                                        hasNetwork(cm));
                            }
                        };
                networkCallback = callback;
                boolean registered = false;
                try {
                    cm.registerDefaultNetworkCallback(callback);
                    registered = true;
                } catch (Throwable t) {
                    Log.w(TAG, "网络监听注册失败，轮询兜底", t);
                }
                if (!registered) {
                    final boolean[] last = {hasNetwork(cm)};
                    scheduleAtFixedRate(() -> {
                        boolean now = hasNetwork(cm);
                        if (now != last[0]) {
                            last[0] = now;
                            notifyNetwork(listener, cancelled, now);
                        }
                    }, 5, 5, TimeUnit.SECONDS);
                }
            }
            return handle;
        }

        private void notifyNetwork(Consumer<Boolean> listener,
                AtomicBoolean cancelled, boolean online) {
            if (cancelled.get() || !active.get()) return;
            executor.execute(() -> {
                if (!cancelled.get() && active.get()) {
                    try {
                        listener.accept(online);
                    } catch (Throwable t) {
                        Log.w(TAG, "网络回调异常", t);
                    }
                }
            });
        }

        @Override
        public void cancelAll() {
            active.set(false);
            synchronized (handles) {
                for (Handle handle : new ArrayList<>(handles)) {
                    try {
                        handle.cancel();
                    } catch (Throwable ignored) {
                    }
                }
                handles.clear();
            }
            ConnectivityManager cm = connectivityManager();
            if (cm != null && networkCallback != null
                    && Build.VERSION.SDK_INT >= 24) {
                try {
                    cm.unregisterNetworkCallback(networkCallback);
                } catch (Throwable ignored) {
                }
            }
            executor.shutdownNow();
        }
    }

    private static ConnectivityManager connectivityManager() {
        Context ctx = liveContext();
        if (ctx == null) return null;
        Object svc = ctx.getSystemService(Context.CONNECTIVITY_SERVICE);
        return svc instanceof ConnectivityManager
                ? (ConnectivityManager) svc : null;
    }

    private static boolean hasNetwork(ConnectivityManager cm) {
        try {
            if (Build.VERSION.SDK_INT >= 23) {
                Network network = cm.getActiveNetwork();
                if (network == null) return false;
                NetworkCapabilities caps =
                        cm.getNetworkCapabilities(network);
                return caps != null && caps.hasCapability(
                        NetworkCapabilities.NET_CAPABILITY_INTERNET);
            }
            return cm.getActiveNetworkInfo() != null
                    && cm.getActiveNetworkInfo().isConnected();
        } catch (Throwable t) {
            // 无 ACCESS_NETWORK_STATE（补丁版存量包）：
            // 网卡枚举兜底，不假报离线。
            return hasNetworkInterface();
        }
    }

    private static boolean hasNetworkInterface() {
        try {
            java.util.Enumeration<java.net.NetworkInterface> all =
                    java.net.NetworkInterface.getNetworkInterfaces();
            while (all != null && all.hasMoreElements()) {
                java.net.NetworkInterface nic = all.nextElement();
                if (nic.isUp() && !nic.isLoopback()
                        && nic.getInetAddresses().hasMoreElements()) {
                    return true;
                }
            }
        } catch (Throwable ignored) {
        }
        return false;
    }

    // ---- sdk12 前后台/内存派发 ----
    private static boolean hostCallbacksRegistered;
    private static int startedActivities;

    private static synchronized void registerHostLifecycleCallbacks() {
        if (hostCallbacksRegistered || appContext == null) return;
        hostCallbacksRegistered = true;
        Context ctx = appContext;
        if (ctx instanceof Application) {
            ((Application) ctx).registerActivityLifecycleCallbacks(
                    new Application.ActivityLifecycleCallbacks() {
                        @Override
                        public void onActivityCreated(Activity a,
                                Bundle state) {
                        }

                        @Override
                        public void onActivityStarted(Activity a) {
                            synchronized (VpmModuleHost.class) {
                                startedActivities++;
                                if (startedActivities == 1) {
                                    dispatchVisibility(true);
                                }
                            }
                        }

                        @Override
                        public void onActivityResumed(Activity a) {
                        }

                        @Override
                        public void onActivityPaused(Activity a) {
                        }

                        @Override
                        public void onActivityStopped(Activity a) {
                            synchronized (VpmModuleHost.class) {
                                startedActivities = Math.max(0,
                                        startedActivities - 1);
                                if (startedActivities == 0) {
                                    dispatchVisibility(false);
                                }
                            }
                        }

                        @Override
                        public void onActivitySaveInstanceState(
                                Activity a, Bundle state) {
                        }

                        @Override
                        public void onActivityDestroyed(Activity a) {
                        }
                    });
        }
        ctx.registerComponentCallbacks(new ComponentCallbacks2() {
            @Override
            public void onTrimMemory(int level) {
                for (LoadedModule module
                        : new ArrayList<>(MODULES.values())) {
                    if (module.lifecycle && module.ready
                            && module.entry != null) {
                        try {
                            module.entry.onTrimMemory(level);
                        } catch (Throwable t) {
                            Log.w(TAG, "onTrimMemory 异常 "
                                    + module.moduleId, t);
                        }
                    }
                }
            }

            @Override
            public void onConfigurationChanged(Configuration config) {
            }

            @Override
            public void onLowMemory() {
                onTrimMemory(ComponentCallbacks2.TRIM_MEMORY_COMPLETE);
            }
        });
    }

    private static void dispatchVisibility(boolean foreground) {
        for (LoadedModule module : new ArrayList<>(MODULES.values())) {
            if (!module.lifecycle || !module.ready
                    || module.entry == null) {
                continue;
            }
            try {
                if (foreground) {
                    module.entry.onHostForeground();
                } else {
                    module.entry.onHostBackground();
                }
            } catch (Throwable t) {
                Log.w(TAG, "前后台回调异常 " + module.moduleId, t);
            }
        }
    }

    private static final Map<String, ModuleSource> REGISTERED_SOURCES =
            new HashMap<>();

    /** 代理状态桩：记状态不假报已接管设备流量（须整包 VPN）。 */
    private static final ProxyHost PROXY_HOST = new ProxyHost() {
        private final Set<String> excluded = new HashSet<>();
        private final Map<String, String> scopes = new HashMap<>();

        @Override
        public void connected(int port, boolean udp) {
            Log.i(TAG, "模块代理已连接 port=" + port + " udp=" + udp);
        }

        @Override
        public void disconnected() {
            Log.i(TAG, "模块代理已断开");
        }

        @Override
        public void exclude(Set<String> packages) {
            excluded.clear();
            if (packages != null) excluded.addAll(packages);
        }

        @Override
        public Set<String> excluded() {
            return new HashSet<>(excluded);
        }

        @Override
        public void resumeInternal(boolean resume) {
        }

        @Override
        public Map<String, String> scopes() {
            return new HashMap<>(scopes);
        }
    };

    private static void notifyDart(String method,
            Map<String, Object> args) {
        MethodChannel ch = channel;
        if (ch == null) return;
        Runnable action = () -> {
            try {
                ch.invokeMethod(method, args);
            } catch (Throwable t) {
                Log.w(TAG, method + " invoke 失败", t);
            }
        };
        if (Looper.myLooper() == Looper.getMainLooper()) {
            action.run();
        } else {
            MAIN.post(action);
        }
    }

    /**
     * 按 moduleId 缓存复用入口（页面离开不 close，音乐后台续播）；
     * 同 id 换 dexPath/entry（模块升级）先 close 旧的再加载。
     */
    private static synchronized LoadedModule loadModule(String moduleId,
            String dexPath, String entryClass, File dataDir)
            throws Exception {
        return loadModule(moduleId, dexPath, entryClass, dataDir,
                false, 0, null, 0);
    }

    private static synchronized LoadedModule loadModule(String moduleId,
            String dexPath, String entryClass, File dataDir,
            boolean lifecycle, int versionCode, String event,
            int previousVersionCode)
            throws Exception {
        sanitizeKtvDbConfig(moduleId);
        File dexFileEarly = new File(dexPath);
        LoadedModule cached = MODULES.get(moduleId);
        if (cached != null && cached.dexPath.equals(dexPath)
                && cached.entryClass.equals(entryClass)
                && cached.dexLength == dexFileEarly.length()
                && cached.dexModified == dexFileEarly.lastModified()) {
            if (dataDir != null) cached.env.dataDir = dataDir;
            cached.env.moduleDir = new File(dexPath).getParentFile();
            if (lifecycle && !cached.lifecycle) {
                cached.lifecycle = true;
                cached.versionCode = versionCode;
                dispatchLifecycleReady(cached, event,
                        previousVersionCode);
            }
            return cached;
        }
        // dex 文件被删但缓存实例还活着：不驱逐活实例，
        // 继续用（重装落盘后指纹变化自然换新）。
        if (cached != null && !dexFileEarly.isFile()
                && cached.entryClass.equals(entryClass)) {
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
        // librarySearchPath 传模块 lib 目录：模块
        // System.loadLibrary 找得到自己 .so（此前传 null）。
        File moduleLibDir = new File(dexFile.getParentFile(),
                "lib/arm64-v8a");
        String librarySearchPath = moduleLibDir.isDirectory()
                ? moduleLibDir.getAbsolutePath() : null;
        ClassLoader loader = null;
        Class<?> clazz;
        try {
            // 构造器也在兜底内：optDir 被弄成普通文件/不可写
            // 时构造器直接抛，此前在 try 外内存兜底走不到。
            loader = new DexClassLoader(
                    dexFile.getAbsolutePath(), optDir.getAbsolutePath(),
                    librarySearchPath, parent);
            clazz = loader.loadClass(entryClass);
        } catch (ClassNotFoundException | NoClassDefFoundError
                | RuntimeException e) {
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
            try {
                loader = new DexClassLoader(
                        dexFile.getAbsolutePath(), optDir.getAbsolutePath(),
                        librarySearchPath, parent);
                clazz = loader.loadClass(entryClass);
            } catch (ClassNotFoundException | NoClassDefFoundError
                    | RuntimeException e2) {
                Log.w(TAG, "模块 dex 文件仍被拒开，改内存加载: "
                        + moduleId, e2);
                ClassLoader memoryLoader = null;
                Class<?> memoryClazz = null;
                Throwable lastError = e2;
                for (byte[] dexBytes : moduleDexByteCandidates(dexFile)) {
                    try {
                        memoryLoader = inMemoryLoader(dexBytes,
                                librarySearchPath, parent);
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
        module.dexLength = dexFile.length();
        module.dexModified = dexFile.lastModified();
        module.loader = loader;
        module.entry = (ModuleEntry) instance;
        module.env = new EnvImpl(baseDir, dexFile.getParentFile(), moduleId);
        module.lifecycle = lifecycle;
        module.versionCode = versionCode;
        NativeLibraries.bind(dexFile.getParentFile());
        try {
            module.entry.attach(module.env);
            // 引擎模块 attach 后即调 engine() 缓存，registerSource
            // 在 attach/engine 内发生并通知 Dart 登记站源。
            try {
                module.engine = module.entry.engine();
            } catch (Throwable t) {
                Log.w(TAG, "模块 " + moduleId + " engine() 异常", t);
            }
        } finally {
            NativeLibraries.unbind();
        }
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
        if (module.lifecycle) {
            dispatchLifecycleReady(module, event, previousVersionCode);
        }
        return module;
    }

    /** lifecycle 串行派发：install/update -> enable -> hostReady。 */
    private static void dispatchLifecycleReady(LoadedModule module,
            String event, int previousVersionCode) {
        IO.execute(() -> {
            try {
                if ("install".equals(event)) {
                    module.entry.onInstall();
                } else if ("update".equals(event)) {
                    module.entry.onUpdate(previousVersionCode);
                }
                module.entry.onEnable();
                module.entry.onHostReady();
                module.ready = true;
            } catch (Throwable t) {
                Log.w(TAG, "lifecycle 派发异常 " + module.moduleId, t);
            }
        });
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
            String librarySearchPath, ClassLoader parent) {
        if (Build.VERSION.SDK_INT < 26) {
            throw new IllegalStateException(
                    "本机安卓版本不支持内存加载 dex");
        }
        // 必须 direct buffer：AOSP DexFile.openInMemoryDexFiles
        // 对非 direct buffer 调 array() 取 backing array，而
        // ByteBuffer.wrap(bytes).asReadOnlyBuffer() 是只读堆
        // buffer、array() 直接抛 ReadOnlyBufferException——
        // 此前内存加载兜底每次都抛、从没成功过，唱KTV 文件
        // 加载被系统拒开后兜底也死，报「dex 已损坏入口类
        // 找不到」（鸿蒙群 2026-12-24 13:08 MusicK 可以、
        // 唱KTV 不行）。direct buffer 走 GetDirectBufferAddress，
        // 不看文件权限/dex-opt，系统拒开文件时照样能加载。
        ByteBuffer buffer = ByteBuffer.allocateDirect(dexBytes.length);
        buffer.put(dexBytes);
        buffer.flip();
        // 带 librarySearchPath 的构造只有 ByteBuffer[] 版
        // （API 27+）：靠 loadLibrary 的模块内存兜底时也找
        // 得到自己 .so；API 26 回落双参构造。
        if (Build.VERSION.SDK_INT >= 27) {
            return new InMemoryDexClassLoader(
                    new ByteBuffer[]{buffer}, librarySearchPath, parent);
        }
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

    private static String argString(Map<String, Object> args, String key) {
        Object value = args.get(key);
        return value instanceof String ? (String) value : "";
    }

    /**
     * 引擎站源调用：entry.engine().supports/create 拿 Spider，
     * 反射调 catvod 标准方法回 TVBox JSON Map。Spider 类
     * 随 dex 打包原名，模块 create 回的实例同基类。
     */
    private static Map<String, Object> engineCall(
            Map<String, Object> args) throws Exception {
        String moduleId = argString(args, "moduleId");
        String dexPath = argString(args, "dexPath");
        String entry = argString(args, "entry");
        String dataDir = argString(args, "dataDir");
        String api = argString(args, "api");
        String extension = argString(args, "extension");
        String operation = argString(args, "operation");
        LoadedModule module = loadModule(moduleId, dexPath, entry,
                dataDir.isEmpty() ? null : new File(dataDir));
        if (module.engine == null) {
            throw new IllegalStateException(
                    "模块 " + moduleId + " 没有站源引擎");
        }
        String spiderKey = api + "\u0000" + extension;
        Spider spider = module.spiders.get(spiderKey);
        if (spider == null) {
            SourceRequest request = new SourceRequest(
                    moduleId, api, extension, "", "");
            NativeLibraries.bind(new File(dexPath).getParentFile());
            try {
                if (!module.engine.supports(request)) {
                    throw new IllegalStateException(
                            "引擎不支持此站源 api=" + api);
                }
                spider = module.engine.create(request);
            } finally {
                NativeLibraries.unbind();
            }
            if (spider == null) {
                throw new IllegalStateException("引擎 create 回空");
            }
            try {
                spider.init(liveContext(), extension);
            } catch (Throwable t) {
                Log.w(TAG, "Spider init 异常", t);
            }
            module.spiders.put(spiderKey, spider);
        }
        NativeLibraries.bind(new File(dexPath).getParentFile());
        try {
            String json;
            switch (operation) {
                case "home":
                    json = spider.homeContent(true);
                    break;
                case "category": {
                    int page = args.get("page") instanceof Number
                            ? ((Number) args.get("page")).intValue() : 1;
                    json = spider.categoryContent(
                            argString(args, "tid"), String.valueOf(page),
                            true, new HashMap<>());
                    break;
                }
                case "detail":
                    json = spider.detailContent(
                            Collections.singletonList(
                                    argString(args, "vodId")));
                    break;
                case "search": {
                    int page = args.get("page") instanceof Number
                            ? ((Number) args.get("page")).intValue() : 1;
                    json = spider.searchContent(
                            argString(args, "query"), false,
                            String.valueOf(page));
                    break;
                }
                case "player":
                    json = spider.playerContent(
                            argString(args, "flag"),
                            argString(args, "playId"),
                            Collections.emptyList());
                    break;
                case "proxy": {
                    Map<String, String> params = new HashMap<>();
                    Object raw = args.get("params");
                    if (raw instanceof Map) {
                        for (Map.Entry<?, ?> e : ((Map<?, ?>) raw)
                                .entrySet()) {
                            params.put(String.valueOf(e.getKey()),
                                    String.valueOf(e.getValue()));
                        }
                    }
                    Object[] proxy = spider.proxy(params);
                    return proxyResultToMap(proxy);
                }
                default:
                    throw new IllegalStateException(
                            "未知引擎操作 " + operation);
            }
            return jsonToMap(json);
        } finally {
            NativeLibraries.unbind();
        }
    }

    private static Map<String, Object> jsonToMap(String json)
            throws Exception {
        if (json == null || json.trim().isEmpty()) return new HashMap<>();
        Object parsed = new org.json.JSONTokener(json).nextValue();
        Object converted = jsonValue(parsed);
        if (converted instanceof Map) {
            @SuppressWarnings("unchecked")
            Map<String, Object> map = (Map<String, Object>) converted;
            return map;
        }
        Map<String, Object> out = new HashMap<>();
        out.put("list", converted);
        return out;
    }

    private static Object jsonValue(Object value) throws Exception {
        if (value instanceof JSONObject) {
            JSONObject object = (JSONObject) value;
            Map<String, Object> map = new HashMap<>();
            java.util.Iterator<String> keys = object.keys();
            while (keys.hasNext()) {
                String key = keys.next();
                map.put(key, jsonValue(object.opt(key)));
            }
            return map;
        }
        if (value instanceof JSONArray) {
            JSONArray array = (JSONArray) value;
            List<Object> list = new ArrayList<>();
            for (int i = 0; i < array.length(); i++) {
                list.add(jsonValue(array.opt(i)));
            }
            return list;
        }
        if (value == JSONObject.NULL) return null;
        return value;
    }

    /** Spider.proxy Object[] 元组转 Dart parseLocalProxyResponse 口径。 */
    private static Map<String, Object> proxyResultToMap(Object[] proxy) {
        Map<String, Object> out = new HashMap<>();
        if (proxy == null || proxy.length == 0) return out;
        if (proxy[0] instanceof Number) {
            out.put("status", ((Number) proxy[0]).intValue());
        }
        if (proxy.length > 1 && proxy[1] != null) {
            out.put("mime", String.valueOf(proxy[1]));
        }
        if (proxy.length > 2 && proxy[2] != null) {
            Object body = proxy[2];
            if (body instanceof byte[]) {
                out.put("bodyBase64", Base64.encodeToString(
                        (byte[]) body, Base64.NO_WRAP));
            } else if (body instanceof InputStream) {
                try {
                    ByteArrayOutputStream buffer =
                            new ByteArrayOutputStream();
                    byte[] chunk = new byte[8192];
                    int read;
                    InputStream in = (InputStream) body;
                    while ((read = in.read(chunk)) > 0) {
                        buffer.write(chunk, 0, read);
                    }
                    out.put("bodyBase64", Base64.encodeToString(
                            buffer.toByteArray(), Base64.NO_WRAP));
                } catch (Throwable t) {
                    Log.w(TAG, "proxy body 读取失败", t);
                }
            } else {
                out.put("body", String.valueOf(body));
            }
        }
        if (proxy.length > 3 && proxy[3] instanceof Map) {
            Map<String, Object> headers = new HashMap<>();
            for (Map.Entry<?, ?> e : ((Map<?, ?>) proxy[3]).entrySet()) {
                headers.put(String.valueOf(e.getKey()),
                        String.valueOf(e.getValue()));
            }
            out.put("headers", headers);
        }
        return out;
    }

    private static synchronized boolean closeModule(String moduleId) {
        return closeModuleLocked(moduleId, false);
    }

    private static synchronized boolean closeModule(String moduleId,
            boolean uninstall) {
        return closeModuleLocked(moduleId, uninstall);
    }

    private static boolean closeModuleLocked(String moduleId) {
        return closeModuleLocked(moduleId, false);
    }

    private static boolean closeModuleLocked(String moduleId,
            boolean uninstall) {
        LoadedModule module = MODULES.remove(moduleId);
        if (module == null) return false;
        // 还开着的视图先销毁其页面，避免调进已 close 的入口。
        for (VpmPlatformView view
                : new ArrayList<>(VIEWS.values())) {
            if (moduleId.equals(view.moduleId)) view.destroyAllPages();
        }
        if (module.lifecycle && module.entry != null) {
            try {
                module.entry.onDisable();
                if (uninstall) module.entry.onUninstall();
            } catch (Throwable t) {
                Log.w(TAG, "模块 " + moduleId + " onDisable 异常", t);
            }
        }
        if (module.tasks != null) {
            module.tasks.cancelAll();
            module.tasks = null;
        }
        module.ready = false;
        try {
            module.entry.close();
        } catch (Throwable t) {
            Log.w(TAG, "模块 " + moduleId + " close() 异常", t);
        }
        module.loader = null;
        module.entry = null;
        module.engine = null;
        module.spiders.clear();
        List<String> removedKeys = new ArrayList<>();
        for (Map.Entry<String, ModuleSource> e
                : REGISTERED_SOURCES.entrySet()) {
            if (moduleId.equals(e.getValue().moduleId)) {
                removedKeys.add(e.getKey());
                Map<String, Object> args = new HashMap<>();
                args.put("moduleId", moduleId);
                args.put("instanceId", e.getValue().instanceId);
                notifyDart("sourceRemoved", args);
            }
        }
        for (String key : removedKeys) REGISTERED_SOURCES.remove(key);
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
        FrameLayout toolbarActions;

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
        private final String dexPathParam;
        private final String entryParam;
        private final String routeParam;
        private final String dataDirParam;
        private final boolean lifecycleParam;
        private final int sdkParam;
        private final String moduleNameParam;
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
            dexPathParam = strParam(params, "dexPath");
            entryParam = strParam(params, "entry");
            routeParam = strParam(params, "route");
            dataDirParam = strParam(params, "dataDir");
            lifecycleParam = Boolean.TRUE.equals(params.get("lifecycle"));
            Object sdkObj = params.get("sdk");
            sdkParam = sdkObj instanceof Number
                    ? ((Number) sdkObj).intValue() : 0;
            String name = strParam(params, "moduleName");
            moduleNameParam = name != null ? name : moduleId;
            openModule(ctx);
            startSingleLoopGuard();
        }

        /** 打开模块（构造与错误页重试共用）：失败摆带重试
         * 钮的错误页——此前纯文本错误页在保活视图里永不
         * 重试，切走切回还是旧错误页，必须完全退出进程
         * 才恢复（2026-12-24 审计）。 */
        private void openModule(Context ctx) {
            String dexPath = dexPathParam;
            String entry = entryParam;
            String route = routeParam;
            String dataDirPath = dataDirParam;
            try {
                if (dexPath == null || entry == null) {
                    throw new IllegalStateException(
                            "creationParams 缺 dexPath/entry");
                }
                File dataDir = dataDirPath != null
                        ? new File(dataDirPath) : null;
                module = loadModule(moduleId, dexPath, entry, dataDir,
                        lifecycleParam, 0, null, 0);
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
            String detail = t.getMessage() != null
                    ? t.getMessage() : t.toString();
            int pad = (int) (24 * ctx.getResources()
                    .getDisplayMetrics().density);
            LinearLayout box = new LinearLayout(ctx);
            box.setOrientation(LinearLayout.VERTICAL);
            box.setPadding(pad, pad, pad, pad);
            TextView text = new TextView(ctx);
            text.setText("音乐模块打开失败\n" + detail);
            text.setTextSize(15);
            box.addView(text, new LinearLayout.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT,
                    ViewGroup.LayoutParams.WRAP_CONTENT));
            Button retry = new Button(ctx);
            retry.setText("重试");
            retry.setOnClickListener(v -> {
                // 重试前清缓存实例与页面栈，dex 已被 Dart
                // 自愈重装时拿新入口，不命中旧坏实例。
                closeModule(moduleId);
                destroyAllPages();
                Context live = liveContext() != null
                        ? liveContext() : ctx;
                openModule(live);
            });
            box.addView(retry, new LinearLayout.LayoutParams(
                    ViewGroup.LayoutParams.WRAP_CONTENT,
                    ViewGroup.LayoutParams.WRAP_CONTENT));
            container.removeAllViews();
            container.addView(box, new FrameLayout.LayoutParams(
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
            // sdk12 工具栏 opt-in：showHostToolbar 为真才摆
            // 返回+标题+操作区；缺省整条不摆，模块自绘。
            View root = view;
            FrameLayout actions = null;
            boolean showToolbar = false;
            try {
                showToolbar = page.showHostToolbar();
            } catch (Throwable ignored) {
            }
            if (showToolbar) {
                Context ctx = context();
                LinearLayout column = new LinearLayout(ctx);
                column.setOrientation(LinearLayout.VERTICAL);
                LinearLayout bar = new LinearLayout(ctx);
                bar.setOrientation(LinearLayout.HORIZONTAL);
                Button backButton = ModuleUi.textButton(ctx, "返回",
                        this::back);
                bar.addView(backButton);
                TextView titleView = new TextView(ctx);
                String title = null;
                try {
                    title = page.title();
                } catch (Throwable ignored) {
                }
                titleView.setText(title != null && !title.isEmpty()
                        ? title : moduleNameParam);
                titleView.setTextSize(16);
                titleView.setLayoutParams(new LinearLayout.LayoutParams(
                        0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));
                bar.addView(titleView);
                actions = new FrameLayout(ctx);
                bar.addView(actions);
                column.addView(bar);
                column.addView(view, new LinearLayout.LayoutParams(
                        ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f));
                root = column;
            }
            container.addView(root, new FrameLayout.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT,
                    ViewGroup.LayoutParams.MATCH_PARENT));
            PageRecord record =
                    new PageRecord(page, root, route, instanceId);
            record.toolbarActions = actions;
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
        public void play(org.json.JSONObject request) {
            // play 契约扩容（批1）：整份请求 JSON 透传 Dart
            // 解析多线路/headers/cover/bookId/起播位置。
            if (request == null) return;
            VpmModuleHost.playRequest(request.toString(), moduleId);
        }

        @Override
        public boolean isVodHome() {
            return false;
        }

        // Mihomo 契约口（2026-12-24 审计缺口）：真弹窗/
        // 真 View 工厂，VPN 明示不支持不黑屏。
        @Override
        public void actions(String title, String[] labels,
                Drawable[] icons, IntConsumer onSelect) {
            Context ctx = liveContext();
            if (ctx == null || labels == null) return;
            MAIN.post(() -> new AlertDialog.Builder(ctx)
                    .setTitle(title)
                    .setItems(labels, (dialog, which) -> {
                        if (onSelect != null) onSelect.accept(which);
                    })
                    .show());
        }

        @Override
        public void dialog(String title, View content,
                String confirmText, Runnable onConfirm) {
            Context ctx = liveContext();
            if (ctx == null) return;
            MAIN.post(() -> new AlertDialog.Builder(ctx)
                    .setTitle(title)
                    .setView(content)
                    .setPositiveButton(
                            confirmText != null ? confirmText : "确定",
                            (dialog, which) -> {
                                if (onConfirm != null) onConfirm.run();
                            })
                    .setNegativeButton("取消", null)
                    .show());
        }

        @Override
        public void openSheet(String route, String instanceId) {
            openPage(route, instanceId);
        }

        @Override
        public boolean setToolbarActions(View view) {
            if (view == null) return false;
            PageRecord top = stack.peekLast();
            if (top != null && top.toolbarActions != null) {
                FrameLayout slot = top.toolbarActions;
                MAIN.post(() -> {
                    if (view.getParent() instanceof ViewGroup) {
                        ((ViewGroup) view.getParent()).removeView(view);
                    }
                    slot.removeAllViews();
                    slot.addView(view);
                });
                return true;
            }
            // sdk12 未 opt-in 工具栏：回 false，模块自己摆。
            if (sdkParam >= 12) return false;
            MAIN.post(() -> {
                if (view.getParent() instanceof ViewGroup) {
                    ((ViewGroup) view.getParent()).removeView(view);
                }
                container.addView(view, 0);
            });
            return true;
        }

        @Override
        public void style(View view) {
            // 宿主无额外样式口径：原样保留模块自带样式。
        }

        @Override
        public VpnControl vpn() {
            return new VpnControl() {
                @Override
                public boolean isRunning() {
                    return false;
                }

                @Override
                public void start(Bundle options,
                        Consumer<Boolean> callback) {
                    message("设备 VPN 须整包声明 VpnService，"
                            + "本版不支持 VPN 模式（本地代理可用）");
                    if (callback != null) callback.accept(false);
                }

                @Override
                public void stop() {
                }
            };
        }

        @Override
        public PageWidgets widgets() {
            return new PageWidgets() {
                @Override
                public View categories(List<String> names, int selected,
                        IntConsumer onSelect) {
                    Context ctx = liveContext();
                    LinearLayout row = new LinearLayout(ctx);
                    row.setOrientation(LinearLayout.HORIZONTAL);
                    if (names != null) {
                        for (int i = 0; i < names.size(); i++) {
                            final int index = i;
                            Button button = ModuleUi.textButton(
                                    ctx, names.get(i), () -> {
                                        if (onSelect != null) {
                                            onSelect.accept(index);
                                        }
                                    });
                            button.setEnabled(i != selected);
                            row.addView(button);
                        }
                    }
                    HorizontalScrollView scroll =
                            new HorizontalScrollView(ctx);
                    scroll.addView(row);
                    return scroll;
                }

                @Override
                public void floatingAction(TextView view) {
                    if (view == null) return;
                    MAIN.post(() -> {
                        FrameLayout.LayoutParams params =
                                new FrameLayout.LayoutParams(
                                        ViewGroup.LayoutParams.WRAP_CONTENT,
                                        ViewGroup.LayoutParams.WRAP_CONTENT);
                        params.gravity = android.view.Gravity.BOTTOM
                                | android.view.Gravity.END;
                        int margin = ModuleUi.dp(liveContext(), 16);
                        params.setMargins(margin, margin, margin, margin);
                        container.addView(view, params);
                    });
                }

                @Override
                public ImageView icon(Icon icon, String description,
                        Runnable action) {
                    Context ctx = liveContext();
                    ImageView view = new ImageView(ctx);
                    view.setContentDescription(description);
                    int pad = ModuleUi.dp(ctx, 8);
                    view.setPadding(pad, pad, pad, pad);
                    if (action != null) {
                        view.setOnClickListener(v -> action.run());
                    }
                    return view;
                }

                @Override
                public void mediaSurface(View view) {
                    if (view == null) return;
                    MAIN.post(() -> container.addView(view, 0,
                            new FrameLayout.LayoutParams(
                                    ViewGroup.LayoutParams.MATCH_PARENT,
                                    ViewGroup.LayoutParams.WRAP_CONTENT)));
                }

                @Override
                public EditText search(String hint) {
                    EditText editor = new EditText(liveContext());
                    editor.setHint(hint);
                    editor.setSingleLine(true);
                    editor.setInputType(InputType.TYPE_CLASS_TEXT);
                    return editor;
                }

                @Override
                public TextView text(String content, Text style) {
                    TextView view = new TextView(liveContext());
                    view.setText(content);
                    float size = 14;
                    if (style == Text.TITLE) size = 20;
                    else if (style == Text.HEADING) size = 16;
                    else if (style == Text.CAPTION) size = 11;
                    view.setTextSize(size);
                    return view;
                }

                @Override
                public Drawable vector(String name, int color) {
                    // 无宿主矢量图库：回 null，模块按无图降级，
                    // 不假造图标。
                    return null;
                }
            };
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
                // 直链集走 play 扩容（批1）：全部线路/集直链
                // 成 lines（headers 取 episode.options），
                // cover/bookId/起播线一并交壳播放器换线。
                if (playEpisode.resource != null
                        && playEpisode.resource.startsWith("http")) {
                    try {
                        org.json.JSONObject request =
                                new org.json.JSONObject();
                        request.put("title", media.title != null
                                ? media.title : playEpisode.label);
                        request.put("cover",
                                media.poster != null ? media.poster : "");
                        request.put("bookId",
                                media.id != null ? media.id : "");
                        org.json.JSONArray lines =
                                new org.json.JSONArray();
                        int startIndex = 0;
                        for (ModuleLine candidateLine : media.lines) {
                            for (ModuleEpisode candidateEp
                                    : candidateLine.episodes) {
                                if (candidateEp.dynamic
                                        || candidateEp.resource == null
                                        || !candidateEp.resource
                                                .startsWith("http")) {
                                    continue;
                                }
                                if (candidateEp == playEpisode) {
                                    startIndex = lines.length();
                                }
                                org.json.JSONObject row =
                                        new org.json.JSONObject();
                                row.put("label", candidateLine.name
                                        + " · " + candidateEp.label);
                                row.put("url", candidateEp.resource);
                                if (candidateEp.options != null) {
                                    org.json.JSONObject headers =
                                            candidateEp.options
                                                    .optJSONObject(
                                                            "headers");
                                    if (headers != null) {
                                        row.put("headers", headers);
                                    }
                                    long positionMs = candidateEp.options
                                            .optLong("positionMs", 0);
                                    if (candidateEp == playEpisode
                                            && positionMs > 0) {
                                        request.put("startPositionMs",
                                                positionMs);
                                    }
                                }
                                lines.put(row);
                            }
                        }
                        request.put("lines", lines);
                        request.put("startIndex", startIndex);
                        play(request);
                    } catch (Throwable t) {
                        Log.w(TAG, "openMedia 扩容组装失败", t);
                        play(playEpisode.resource,
                                media.title != null ? media.title
                                        : playEpisode.label);
                    }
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
        public Rect safeInsets() {
            PageRecord top = stack.peekLast();
            boolean edge = false;
            try {
                edge = top != null && top.page.edgeToEdge();
            } catch (Throwable ignored) {
            }
            if (!edge) return new Rect();
            Activity a = activity;
            if (a == null) return new Rect();
            try {
                View decor = a.getWindow().getDecorView();
                android.view.WindowInsets insets =
                        decor.getRootWindowInsets();
                if (insets == null) return new Rect();
                int left = insets.getSystemWindowInsetLeft();
                int topInset = insets.getSystemWindowInsetTop();
                int right = insets.getSystemWindowInsetRight();
                int bottom = Math.max(
                        insets.getSystemWindowInsetBottom(),
                        Build.VERSION.SDK_INT >= 30
                                ? insets.getInsets(
                                        android.view.WindowInsets.Type.ime())
                                        .bottom
                                : 0);
                return new Rect(left, topInset, right, bottom);
            } catch (Throwable t) {
                return new Rect();
            }
        }

        @Override
        public AutoCloseable onSafeInsetsChanged(
                Consumer<Rect> listener) {
            MAIN.post(() -> {
                try {
                    listener.accept(safeInsets());
                } catch (Throwable ignored) {
                }
            });
            View.OnApplyWindowInsetsListener windowListener =
                    (view, insets) -> {
                        try {
                            listener.accept(safeInsets());
                        } catch (Throwable ignored) {
                        }
                        return insets;
                    };
            container.setOnApplyWindowInsetsListener(windowListener);
            return () -> MAIN.post(
                    () -> container.setOnApplyWindowInsetsListener(null));
        }

        @Override
        public SlotHost slots(JSONObject media) {
            // 本壳尚无跨模块插槽提供方：list 回空表，模块按
            // 规范折叠该区，不假报有内容。
            return new SlotHost() {
                @Override
                public java.util.List<SlotInfo> list(String position) {
                    return java.util.Collections.emptyList();
                }

                @Override
                public boolean open(SlotInfo info, String mode) {
                    return false;
                }

                @Override
                public Binding mount(SlotInfo info,
                        ViewGroup parent) {
                    return () -> {
                    };
                }

                @Override
                public Binding onChanged(Runnable listener) {
                    return () -> {
                    };
                }

                @Override
                public void close() {
                }
            };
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

    private static void playRequest(String requestJson,
            String moduleId) {
        if (requestJson == null || requestJson.isEmpty()) return;
        MAIN.post(() -> {
            MethodChannel ch = channel;
            if (ch == null) {
                Log.w(TAG, "playRequest 无通道（Dart 未就绪）");
                return;
            }
            Map<String, Object> args = new HashMap<>();
            args.put("requestJson", requestJson);
            args.put("moduleId", moduleId != null ? moduleId : "");
            try {
                ch.invokeMethod("play", args);
            } catch (Throwable t) {
                Log.w(TAG, "playRequest invoke 失败", t);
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
