package com.hongmeng.hotpatch;

import android.app.Activity;
import android.app.AlarmManager;
import android.app.PendingIntent;
import android.content.ClipData;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageInfo;
import android.content.pm.PackageManager;
import android.database.Cursor;
import android.hardware.display.DisplayManager;
import android.net.Uri;
import android.os.Build;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.provider.DocumentsContract;
import android.provider.OpenableColumns;
import android.view.Display;
import android.view.View;
import android.view.WindowInsets;
import android.view.WindowManager;

import io.flutter.embedding.engine.plugins.FlutterPlugin;
import io.flutter.embedding.engine.plugins.activity.ActivityAware;
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding;
import io.flutter.plugin.common.MethodCall;
import io.flutter.plugin.common.MethodChannel;
import io.flutter.plugin.common.PluginRegistry;

import java.io.ByteArrayOutputStream;
import java.io.InputStream;
import java.nio.ByteBuffer;
import java.nio.charset.Charset;
import java.nio.charset.CodingErrorAction;
import java.nio.charset.StandardCharsets;
import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.Iterator;
import java.util.concurrent.TimeUnit;

import org.json.JSONObject;

import okhttp3.OkHttpClient;
import okhttp3.Request;
import okhttp3.Response;
import okhttp3.ResponseBody;

/**
 * 热补丁 dex 入口（2026-12-23 用户令「添加这样的热更新和原来的
 * 热更新合并」）：与原 bundle 热更新同一包下发（dex/classes.dex
 * 与 libapp.so/native/exec 并列），151 起基线 HotPatchStore 在
 * configureFlutterEngine 时 DexClassLoader 加载本类注册。
 *
 * 纯 Java、只依赖 Android framework + Flutter embedding，不依赖
 * Kotlin stdlib / AndroidX，旧基线类加载器直接能认。承载此前
 * 热补丁带不了、积压等整包的原生件中可抽成插件通道的部分：
 * 高刷请求与刷新率推送（sync30）、导航栏 inset（sync29）、
 * 书架多选/扫描文件夹导入（pickBookFiles/pickBookFolder，
 * 151 原生只有单选）。改不了 AndroidManifest 与已声明
 * Service 类本体，那些仍须整包。
 *
 * 通道与活树原生插件同名同口径：dex 加载在原生插件注册之后，
 * handler 后注册者生效，即 dex 版接管同名通道；基线已有新版
 * 原生时行为一致，不回退功能。
 *
 * DEX_VERSION 10（2027-01-01）：okhttpFetch——surrit 盾
 * CDN 取字节 OkHttp 通道（补丁120 dex 已带 okhttp 通用
 * 运行时，Entry 加方法即可热更带入不须整包），Dart 侧
 * CfFetchBridge 在 cloudscraper 前先试、失败回落原路。
 * DEX_VERSION 9（2026-12-25）：listeningGuard——听书会话
 * 在场取消原生后台补丁 15 分钟闹钟（唤醒+四路查信号，
 * Dart 防护认不到这条原生链），会话结束重排；bump 强制
 * 下一包带 dex。
 * DEX_VERSION 8（2026-12-24）：错误页重试走同步 close、
 * 内存加载带 librarySearchPath、dex 被删不驱逐活实例，
 * 强制下一包带 dex。
 * DEX_VERSION 7（2026-12-24）：VpmModuleHost 错误页加重试
 * （保活视图旧错误页永不重试）、DexClassLoader 构造进兜底、
 * 模块缓存认 dex 指纹不拿旧入口；bump 强制下一包带 dex。
 * DEX_VERSION 6（2026-12-24）：VpmModuleHost 内存加载改
 * direct buffer——wrap().asReadOnlyBuffer() 的 array() 抛
 * ReadOnlyBufferException，兜底从没成功过，唱KTV 文件加载
 * 被拒开后报 dex 损坏入口类找不到；bump 强制下一包带 dex。
 * DEX_VERSION 5（2026-12-24）：MuseTV 市场适配批——
 * apk 查包/拉起/卸载通道、vpm 契约补齐（NativeLibraries/
 * ModuleUi/PageWidgets/Proxy/Vpn 桩）、引擎 engineCall
 * 真进站源；bump 强制下一包带 dex。
 * DEX_VERSION 4（2026-12-24）：宿主缺失自愈配套 bump，
 * 强制下一包带 dex（Dart 装补丁清 dex-opt 旧 oat、宿主
 * ping 不通当场清缓存待重启），跳包用户也拿到新宿主。
 * DEX_VERSION 3（2026-12-24）：VpmModuleHost 入口类文件
 * 加载被系统拒开时改内存加载兜底（唱KTV DexPathList 为空
 * 两次截图）；版本号 bump 让瘦身组包判定 dex 已变、下一包
 * 必带 dex，不许跳过中间补丁的用户继承旧宿主。
 * DEX_VERSION 2（2026-12-23）：加 VPM UI 模块宿主
 * VpmModuleHost（fqapp/vpm_module 通道 + fqapp/vpm_module_page
 * PlatformView，适配 MusicBox 这类音乐模块），生命周期在此
 * 转发；整包侧同源编译进 APK 后本类被包内版遮蔽（parent-first），
 * MainActivity 另注册一份 VpmModuleHost，两份靠静态状态互通。
 */
public class Entry implements FlutterPlugin, ActivityAware,
        MethodChannel.MethodCallHandler,
        PluginRegistry.ActivityResultListener {

    public static final int DEX_VERSION = 10;
    private static final int PICKER_REQUEST = 0x4844; // "HD"
    private static final int MAX_FILE_BYTES = 32 * 1024 * 1024;
    private static final int MAX_BATCH_FILES = 200;
    private static final int MAX_SCAN_DEPTH = 8;

    private Context appContext;
    private Activity activity;
    private ActivityPluginBinding activityBinding;
    private MethodChannel dexChannel;
    private MethodChannel refreshChannel;
    private MethodChannel insetsChannel;
    private MethodChannel pickerChannel;
    private DisplayManager.DisplayListener displayListener;
    private View observedDecor;
    private Integer navBarBottomPx;
    private MethodChannel.Result pendingResult;
    private String pendingMode = "pickBookFile";
    private final VpmModuleHost vpmHost = new VpmModuleHost();
    private final Handler mainHandler = new Handler(Looper.getMainLooper());
    private final ExecutorService ioExecutor = Executors.newSingleThreadExecutor();

    @Override
    public void onAttachedToEngine(FlutterPluginBinding binding) {
        appContext = binding.getApplicationContext();
        dexChannel = new MethodChannel(binding.getBinaryMessenger(),
                "fqapp/hotpatch_dex");
        dexChannel.setMethodCallHandler(this);
        refreshChannel = new MethodChannel(binding.getBinaryMessenger(),
                "fqapp/display_refresh_rate");
        refreshChannel.setMethodCallHandler(this);
        insetsChannel = new MethodChannel(binding.getBinaryMessenger(),
                "fqapp/system_insets");
        insetsChannel.setMethodCallHandler(this);
        pickerChannel = new MethodChannel(binding.getBinaryMessenger(),
                "fqapp/local_books");
        pickerChannel.setMethodCallHandler(this);
        vpmHost.onAttachedToEngine(binding);
    }

    @Override
    public void onDetachedFromEngine(FlutterPluginBinding binding) {
        cancelPending("应用已关闭");
        if (dexChannel != null) dexChannel.setMethodCallHandler(null);
        if (refreshChannel != null) refreshChannel.setMethodCallHandler(null);
        if (insetsChannel != null) insetsChannel.setMethodCallHandler(null);
        if (pickerChannel != null) pickerChannel.setMethodCallHandler(null);
        vpmHost.onDetachedFromEngine(binding);
        ioExecutor.shutdownNow();
    }

    @Override
    public void onAttachedToActivity(ActivityPluginBinding binding) {
        activityBinding = binding;
        activity = binding.getActivity();
        binding.addActivityResultListener(this);
        vpmHost.onAttachedToActivity(binding);
        requestHighRefreshRate();
        registerDisplayListener();
        attachInsetsListener();
        notifyRefreshRateChanged();
    }

    @Override
    public void onReattachedToActivityForConfigChanges(
            ActivityPluginBinding binding) {
        onAttachedToActivity(binding);
    }

    @Override
    public void onDetachedFromActivityForConfigChanges() {
        vpmHost.onDetachedFromActivityForConfigChanges();
        detachActivity(false);
    }

    @Override
    public void onDetachedFromActivity() {
        cancelPending("应用窗口已关闭");
        vpmHost.onDetachedFromActivity();
        detachActivity(true);
    }

    private void detachActivity(boolean resetInsets) {
        if (activityBinding != null) {
            activityBinding.removeActivityResultListener(this);
        }
        activityBinding = null;
        unregisterDisplayListener();
        if (observedDecor != null) {
            observedDecor.setOnApplyWindowInsetsListener(null);
            observedDecor = null;
        }
        activity = null;
        if (resetInsets) navBarBottomPx = null;
    }

    @Override
    public void onMethodCall(MethodCall call, MethodChannel.Result result) {
        switch (call.method) {
            case "ping": {
                Map<String, Object> info = new HashMap<>();
                info.put("version", DEX_VERSION);
                info.put("features", Arrays.asList(
                        "display_refresh_rate", "system_insets",
                        "pickBookFiles", "pickBookFolder", "vpm_module",
                        "vpm_inmemory_fallback", "host_dexopt_self_heal",
                        "apk_package", "vpm_engine_call",
                        "listening_guard", "okhttp_fetch"));
                result.success(info);
                break;
            }
            case "okhttpFetch": {
                String url = call.argument("url");
                String headers = call.argument("headers");
                okhttpFetch(url, headers, result);
                break;
            }
            case "listeningGuard": {
                Boolean active = call.argument("active");
                result.success(listeningGuard(active != null && active));
                break;
            }
            case "getRefreshRate":
                requestHighRefreshRate();
                result.success(currentRefreshRate());
                break;
            case "getNavigationBarBottomPx":
                if (navBarBottomPx == null && observedDecor != null) {
                    WindowInsets insets = observedDecor.getRootWindowInsets();
                    if (insets != null) handleInsets(insets);
                }
                result.success(navBarBottomPx);
                break;
            case "packageInstalled": {
                // apk 真装才记账：查系统包版本号，没装回 null。
                String pkg = call.argument("pkg");
                result.success(packageInstalledVersion(pkg));
                break;
            }
            case "launchPackage": {
                String pkg = call.argument("pkg");
                result.success(launchPackage(pkg));
                break;
            }
            case "uninstallPackage": {
                String pkg = call.argument("pkg");
                result.success(uninstallPackage(pkg));
                break;
            }
            case "pickBookFile":
            case "pickBookFiles":
            case "pickBookFolder":
                launchPicker(call.method, result);
                break;
            default:
                result.notImplemented();
                break;
        }
    }

    // ---------- surrit 盾 CDN：OkHttp 取字节 ----------

    /**
     * MissAV 线修复（2027-01-01）：surrit 按客户端指纹挡
     * 非浏览器客户端，树内实证 OkHttp 能过 missav 系盾
     * （5d97d498）。只放 surrit.com 及子域（专用通道，
     * 不作通用代理）；回 JSON 串 {ok,status,ct,b64,url}
     * 与 Python cf_fetch_bytes 同形，Dart 侧解析共用。
     * 失败回 null，Dart 落 cloudscraper 原路。
     */
    private void okhttpFetch(String url, String headersJson,
            MethodChannel.Result result) {
        ioExecutor.execute(() -> {
            String payload = null;
            try {
                Uri uri = Uri.parse(url == null ? "" : url);
                String host = uri.getHost() == null ? ""
                        : uri.getHost().toLowerCase(java.util.Locale.ROOT);
                if (!host.equals("surrit.com")
                        && !host.endsWith(".surrit.com")) {
                    throw new IllegalArgumentException("host not allowed");
                }
                Request.Builder builder = new Request.Builder().url(url);
                if (headersJson != null && !headersJson.isEmpty()) {
                    JSONObject headers = new JSONObject(headersJson);
                    Iterator<String> keys = headers.keys();
                    while (keys.hasNext()) {
                        String key = keys.next();
                        // Range 由中继层处理，整包取回不带。
                        if (key.equalsIgnoreCase("Range")
                                || key.equalsIgnoreCase("Host")) continue;
                        builder.header(key, headers.optString(key, ""));
                    }
                }
                OkHttpClient client = new OkHttpClient.Builder()
                        .connectTimeout(15, TimeUnit.SECONDS)
                        .readTimeout(30, TimeUnit.SECONDS)
                        .build();
                try (Response response =
                        client.newCall(builder.build()).execute()) {
                    ResponseBody body = response.body();
                    byte[] bytes = body == null ? new byte[0] : body.bytes();
                    if (bytes.length > MAX_FILE_BYTES) {
                        throw new IllegalStateException("body too large");
                    }
                    JSONObject out = new JSONObject();
                    out.put("ok", response.isSuccessful());
                    out.put("status", response.code());
                    String ct = response.header("Content-Type", "");
                    out.put("ct", ct == null ? "" : ct);
                    out.put("b64", android.util.Base64.encodeToString(
                            bytes, android.util.Base64.NO_WRAP));
                    out.put("url", response.request().url().toString());
                    payload = out.toString();
                }
            } catch (Throwable t) {
                payload = null;
            }
            String finalPayload = payload;
            mainHandler.post(() -> result.success(finalPayload));
        });
    }

    // ---------- 听书守护：原生补丁闹钟让路 ----------

    /**
     * 听书会话在场取消 HotPatchBackground 的 15 分钟闹钟
     * （请求码 148001 与整包侧 schedule 同口径），结束按
     * 原周期重排。闹钟每轮唤醒进程+持唤醒锁四路查信号，
     * 听一段时间正好撞一轮，是 Dart 侧防护覆盖不到的
     * 定时触发（三报听一段时间就重启）。
     */
    private boolean listeningGuard(boolean active) {
        if (appContext == null) return false;
        try {
            AlarmManager alarm = (AlarmManager) appContext
                    .getSystemService(Context.ALARM_SERVICE);
            if (alarm == null) return false;
            Intent intent = new Intent();
            intent.setClassName(appContext.getPackageName(),
                    "com.hongmeng.fanqie.HotPatchAlarmReceiver");
            PendingIntent pending = PendingIntent.getBroadcast(
                    appContext, 148001, intent,
                    PendingIntent.FLAG_UPDATE_CURRENT
                            | PendingIntent.FLAG_IMMUTABLE);
            if (active) {
                alarm.cancel(pending);
            } else {
                alarm.setAndAllowWhileIdle(
                        AlarmManager.ELAPSED_REALTIME_WAKEUP,
                        SystemClock.elapsedRealtime() + 15L * 60L * 1000L,
                        pending);
            }
            return true;
        } catch (Throwable t) {
            return false;
        }
    }

    // ---------- apk 应用查包/拉起/卸载（MuseTV 市场） ----------

    private String packageInstalledVersion(String pkg) {
        if (pkg == null || pkg.isEmpty() || appContext == null) {
            return null;
        }
        try {
            PackageInfo info = appContext.getPackageManager()
                    .getPackageInfo(pkg, 0);
            return info.versionName != null
                    ? info.versionName : String.valueOf(info.versionCode);
        } catch (PackageManager.NameNotFoundException e) {
            return null;
        } catch (Throwable t) {
            return null;
        }
    }

    private boolean launchPackage(String pkg) {
        if (pkg == null || pkg.isEmpty() || appContext == null) {
            return false;
        }
        try {
            Intent intent = appContext.getPackageManager()
                    .getLaunchIntentForPackage(pkg);
            if (intent == null) return false;
            intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
            Context ctx = activity != null ? activity : appContext;
            ctx.startActivity(intent);
            return true;
        } catch (Throwable t) {
            return false;
        }
    }

    private boolean uninstallPackage(String pkg) {
        if (pkg == null || pkg.isEmpty() || appContext == null) {
            return false;
        }
        try {
            Intent intent = new Intent(Intent.ACTION_DELETE,
                    Uri.parse("package:" + pkg));
            intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
            Context ctx = activity != null ? activity : appContext;
            ctx.startActivity(intent);
            return true;
        } catch (Throwable t) {
            return false;
        }
    }

    // ---------- 高刷（sync30 DisplayRefreshRate 的 dex 版） ----------

    @SuppressWarnings("deprecation")
    private Display currentDisplay() {
        Activity a = activity;
        if (a == null) return null;
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                return a.getDisplay();
            }
            WindowManager wm = (WindowManager) a.getSystemService(
                    Context.WINDOW_SERVICE);
            return wm == null ? null : wm.getDefaultDisplay();
        } catch (Throwable t) {
            return null;
        }
    }

    private Double currentRefreshRate() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return null;
        try {
            Display display = currentDisplay();
            if (display == null) return null;
            double rate = display.getRefreshRate();
            return Double.isFinite(rate) && rate > 0 ? rate : null;
        } catch (Throwable t) {
            return null;
        }
    }

    /** 同分辨率下请求最高刷新率模式，只设本窗口偏好不改系统设置。 */
    private void requestHighRefreshRate() {
        Activity a = activity;
        if (a == null || Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return;
        try {
            Display display = currentDisplay();
            if (display == null) return;
            Display.Mode current = display.getMode();
            if (current == null) return;
            Display.Mode best = null;
            for (Display.Mode mode : display.getSupportedModes()) {
                if (mode.getPhysicalWidth() != current.getPhysicalWidth()
                        || mode.getPhysicalHeight()
                                != current.getPhysicalHeight()) {
                    continue;
                }
                float rate = mode.getRefreshRate();
                if (!Float.isFinite(rate) || rate <= current.getRefreshRate()) {
                    continue;
                }
                if (best == null || rate > best.getRefreshRate()
                        || (rate == best.getRefreshRate()
                                && mode.getModeId() > best.getModeId())) {
                    best = mode;
                }
            }
            if (best == null) return;
            WindowManager.LayoutParams attrs = a.getWindow().getAttributes();
            if (attrs.preferredDisplayModeId == best.getModeId()) return;
            attrs.preferredDisplayModeId = best.getModeId();
            a.getWindow().setAttributes(attrs);
        } catch (Throwable t) {
            // 个别 ROM 的 Display/Mode 接口会抛异常；失败保持系统默认。
        }
    }

    private void notifyRefreshRateChanged() {
        Double rate = currentRefreshRate();
        if (rate == null || refreshChannel == null) return;
        try {
            refreshChannel.invokeMethod("refreshRateChanged", rate);
        } catch (Throwable t) {
            // 通道未就绪：Dart 下次 getRefreshRate 会再取。
        }
    }

    private void registerDisplayListener() {
        if (activity == null
                || Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return;
        unregisterDisplayListener();
        try {
            DisplayManager manager = (DisplayManager) activity
                    .getSystemService(Context.DISPLAY_SERVICE);
            if (manager == null) return;
            displayListener = new DisplayManager.DisplayListener() {
                @Override public void onDisplayAdded(int displayId) {}
                @Override public void onDisplayRemoved(int displayId) {}
                @Override public void onDisplayChanged(int displayId) {
                    if (displayId == Display.DEFAULT_DISPLAY) {
                        notifyRefreshRateChanged();
                    }
                }
            };
            manager.registerDisplayListener(displayListener, mainHandler);
        } catch (Throwable t) {
            displayListener = null;
        }
    }

    private void unregisterDisplayListener() {
        if (displayListener == null || activity == null) {
            displayListener = null;
            return;
        }
        try {
            DisplayManager manager = (DisplayManager) activity
                    .getSystemService(Context.DISPLAY_SERVICE);
            if (manager != null) {
                manager.unregisterDisplayListener(displayListener);
            }
        } catch (Throwable t) {
            // 忽略反注册失败。
        }
        displayListener = null;
    }

    // ---------- 导航栏 inset（sync29 SystemInsetsPlugin 的 dex 版） ----------

    private void attachInsetsListener() {
        Activity a = activity;
        if (a == null || a.getWindow() == null) return;
        View decor = a.getWindow().getDecorView();
        if (decor == null) return;
        if (observedDecor != null && observedDecor != decor) {
            observedDecor.setOnApplyWindowInsetsListener(null);
        }
        observedDecor = decor;
        decor.setOnApplyWindowInsetsListener((view, insets) -> {
            handleInsets(insets);
            // 原样转发，FlutterView 与系统栏行为不变。
            return view.onApplyWindowInsets(insets);
        });
        WindowInsets initial = decor.getRootWindowInsets();
        if (initial != null) {
            handleInsets(initial);
        } else {
            decor.requestApplyInsets();
        }
    }

    private void handleInsets(WindowInsets insets) {
        Integer bottom = navBarBottomOf(insets);
        if (bottom == null) return;
        if (!bottom.equals(navBarBottomPx)) {
            navBarBottomPx = bottom;
            if (insetsChannel != null) {
                try {
                    insetsChannel.invokeMethod(
                            "navigationBarBottomPxChanged", bottom);
                } catch (Throwable t) {
                    // 通道未就绪：Dart 下次 get 会再取。
                }
            }
        }
    }

    @SuppressWarnings("deprecation")
    private Integer navBarBottomOf(WindowInsets insets) {
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                // 含隐藏态的导航栏高度：沉浸隐藏时底栏地板不塌。
                // 不带 Type.ime()（API30+ 会抛）。
                return insets.getInsetsIgnoringVisibility(
                        WindowInsets.Type.navigationBars()).bottom;
            }
            return insets.getSystemWindowInsetBottom();
        } catch (Throwable t) {
            return null;
        }
    }

    // ---------- 书架导入选择器（多选/扫描文件夹的 dex 版） ----------

    private void launchPicker(String mode, MethodChannel.Result result) {
        if (pendingResult != null) {
            result.error("PICKER_BUSY", "文件选择器正在使用", null);
            return;
        }
        Activity a = activity;
        if (a == null) {
            result.error("NO_ACTIVITY", "文件选择器尚未就绪", null);
            return;
        }
        Intent intent;
        if ("pickBookFolder".equals(mode)) {
            intent = new Intent(Intent.ACTION_OPEN_DOCUMENT_TREE);
            intent.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION
                    | Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION
                    | Intent.FLAG_GRANT_PREFIX_URI_PERMISSION);
        } else {
            intent = new Intent(Intent.ACTION_OPEN_DOCUMENT);
            intent.addCategory(Intent.CATEGORY_OPENABLE);
            intent.setType("*/*");
            intent.putExtra(Intent.EXTRA_MIME_TYPES, new String[]{
                    "text/plain", "application/epub+zip", "application/pdf",
                    "application/x-mobipocket-ebook",
                    "application/vnd.amazon.ebook", "application/zip",
                    "application/octet-stream"});
            if ("pickBookFiles".equals(mode)) {
                intent.putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true);
            }
            intent.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION
                    | Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION);
        }
        pendingResult = result;
        pendingMode = mode;
        try {
            a.startActivityForResult(intent, PICKER_REQUEST);
        } catch (Exception e) {
            pendingResult = null;
            result.error("PICKER_UNAVAILABLE", e.getMessage(),
                    null);
        }
    }

    @Override
    public boolean onActivityResult(int requestCode, int resultCode,
            Intent data) {
        if (requestCode != PICKER_REQUEST) return false;
        MethodChannel.Result result = pendingResult;
        pendingResult = null;
        if (result == null) return true;
        if (resultCode != Activity.RESULT_OK || data == null) {
            result.success(null);
            return true;
        }
        String mode = pendingMode;
        takePersistable(data);
        ioExecutor.execute(() -> {
            Object value;
            String errorCode = null;
            String errorMessage = null;
            try {
                if ("pickBookFolder".equals(mode)) {
                    Uri tree = data.getData();
                    if (tree == null) throw new Exception("无法读取所选文件夹");
                    value = readDocuments(scanTree(tree));
                } else if ("pickBookFiles".equals(mode)) {
                    List<Uri> uris = new ArrayList<>();
                    ClipData clip = data.getClipData();
                    if (clip != null) {
                        for (int i = 0; i < clip.getItemCount(); i++) {
                            Uri uri = clip.getItemAt(i).getUri();
                            if (uri != null) uris.add(uri);
                        }
                    }
                    if (uris.isEmpty() && data.getData() != null) {
                        uris.add(data.getData());
                    }
                    value = readDocuments(uris);
                } else {
                    Uri uri = data.getData();
                    if (uri == null && data.getClipData() != null
                            && data.getClipData().getItemCount() > 0) {
                        uri = data.getClipData().getItemAt(0).getUri();
                    }
                    if (uri == null) throw new Exception("无法读取所选文件");
                    value = readDocument(uri);
                }
            } catch (Exception e) {
                value = null;
                errorCode = "BOOK_IMPORT_READ_FAILED";
                errorMessage = e.getMessage() != null
                        ? e.getMessage() : "读取书籍文件失败";
            }
            Object finalValue = value;
            String finalCode = errorCode;
            String finalMessage = errorMessage;
            mainHandler.post(() -> {
                if (finalCode != null) {
                    result.error(finalCode, finalMessage, null);
                } else {
                    result.success(finalValue);
                }
            });
        });
        return true;
    }

    private void takePersistable(Intent data) {
        int flags = data.getFlags() & Intent.FLAG_GRANT_READ_URI_PERMISSION;
        if (flags == 0) return;
        List<Uri> uris = new ArrayList<>();
        if (data.getData() != null) uris.add(data.getData());
        ClipData clip = data.getClipData();
        if (clip != null) {
            for (int i = 0; i < clip.getItemCount(); i++) {
                Uri uri = clip.getItemAt(i).getUri();
                if (uri != null) uris.add(uri);
            }
        }
        for (Uri uri : uris) {
            try {
                appContext.getContentResolver()
                        .takePersistableUriPermission(uri, flags);
            } catch (Throwable t) {
                // 非 persistable 授权（GET_CONTENT 等）忽略，读完即弃。
            }
        }
    }

    private void cancelPending(String message) {
        MethodChannel.Result pending = pendingResult;
        pendingResult = null;
        if (pending != null) {
            pending.error("PICKER_CANCELED", message, null);
        }
    }

    /** 批量读取：单本超限/读失败记 error 条目，不整批失败。 */
    private List<Map<String, Object>> readDocuments(List<Uri> uris) {
        List<Map<String, Object>> out = new ArrayList<>();
        for (Uri uri : uris) {
            if (out.size() >= MAX_BATCH_FILES) break;
            try {
                out.add(readDocument(uri));
            } catch (Exception e) {
                Map<String, Object> item = new HashMap<>();
                item.put("name", displayName(uri));
                item.put("error", e.getMessage() != null
                        ? e.getMessage() : "无法读取所选文件");
                out.add(item);
            }
        }
        return out;
    }

    private String displayName(Uri uri) {
        try (Cursor cursor = appContext.getContentResolver().query(
                uri, new String[]{OpenableColumns.DISPLAY_NAME},
                null, null, null)) {
            if (cursor != null && cursor.moveToFirst()) {
                String name = cursor.getString(0);
                if (name != null) {
                    return name.length() > 240
                            ? name.substring(0, 240) : name;
                }
            }
        } catch (Throwable t) {
            // 落到默认名。
        }
        return "book";
    }

    /** 扫描所选文件夹（递归、限深限量），只收 TXT/EPUB。 */
    private List<Uri> scanTree(Uri treeUri) {
        List<Uri> found = new ArrayList<>();
        ArrayDeque<Object[]> stack = new ArrayDeque<>();
        stack.addLast(new Object[]{
                DocumentsContract.getTreeDocumentId(treeUri), 0});
        while (!stack.isEmpty() && found.size() < MAX_BATCH_FILES) {
            Object[] top = stack.removeLast();
            String documentId = (String) top[0];
            int depth = (Integer) top[1];
            Uri childrenUri = DocumentsContract
                    .buildChildDocumentsUriUsingTree(treeUri, documentId);
            try (Cursor cursor = appContext.getContentResolver().query(
                    childrenUri,
                    new String[]{
                            DocumentsContract.Document.COLUMN_DOCUMENT_ID,
                            DocumentsContract.Document.COLUMN_DISPLAY_NAME,
                            DocumentsContract.Document.COLUMN_MIME_TYPE},
                    null, null, null)) {
                if (cursor == null) continue;
                while (cursor.moveToNext()
                        && found.size() < MAX_BATCH_FILES) {
                    String childId = cursor.getString(0);
                    String name = cursor.getString(1);
                    String mime = cursor.getString(2);
                    if (childId == null) continue;
                    if (DocumentsContract.Document.MIME_TYPE_DIR
                            .equals(mime)) {
                        if (depth < MAX_SCAN_DEPTH) {
                            stack.addLast(new Object[]{childId, depth + 1});
                        }
                    } else {
                        String lower = name == null
                                ? "" : name.toLowerCase();
                        if (lower.endsWith(".txt")
                                || lower.endsWith(".epub")) {
                            found.add(DocumentsContract
                                    .buildDocumentUriUsingTree(
                                            treeUri, childId));
                        }
                    }
                }
            } catch (Throwable t) {
                // 单目录读失败跳过，不整批失败。
            }
        }
        return found;
    }

    private Map<String, Object> readDocument(Uri uri) throws Exception {
        String name = displayName(uri);
        byte[] bytes;
        try (InputStream input = appContext.getContentResolver()
                .openInputStream(uri)) {
            if (input == null) throw new Exception("无法读取所选文件");
            ByteArrayOutputStream output = new ByteArrayOutputStream();
            byte[] buffer = new byte[16 * 1024];
            int total = 0;
            int count;
            while ((count = input.read(buffer)) >= 0) {
                total += count;
                if (total > MAX_FILE_BYTES) {
                    throw new Exception("请选择小于 32 MB 的 TXT 或 EPUB 文件");
                }
                output.write(buffer, 0, count);
            }
            bytes = output.toByteArray();
        }
        Map<String, Object> item = new HashMap<>();
        item.put("name", name);
        item.put("byteLength", bytes.length);
        if (name.toLowerCase().endsWith(".txt")) {
            item.put("text", decodeText(bytes));
        } else {
            item.put("bytes", bytes);
        }
        return item;
    }

    /** TXT 常见 GB18030/GBK；先严格 UTF-8，失败回 GB18030。 */
    private String decodeText(byte[] bytes) {
        if (bytes.length >= 3
                && bytes[0] == (byte) 0xef && bytes[1] == (byte) 0xbb
                && bytes[2] == (byte) 0xbf) {
            return new String(bytes, 3, bytes.length - 3,
                    StandardCharsets.UTF_8);
        }
        if (bytes.length >= 2
                && bytes[0] == (byte) 0xff && bytes[1] == (byte) 0xfe) {
            return new String(bytes, 2, bytes.length - 2,
                    Charset.forName("UTF-16LE"));
        }
        if (bytes.length >= 2
                && bytes[0] == (byte) 0xfe && bytes[1] == (byte) 0xff) {
            return new String(bytes, 2, bytes.length - 2,
                    Charset.forName("UTF-16BE"));
        }
        try {
            return StandardCharsets.UTF_8.newDecoder()
                    .onMalformedInput(CodingErrorAction.REPORT)
                    .onUnmappableCharacter(CodingErrorAction.REPORT)
                    .decode(ByteBuffer.wrap(bytes)).toString();
        } catch (Exception e) {
            try {
                return Charset.forName("GB18030").newDecoder()
                        .onMalformedInput(CodingErrorAction.REPLACE)
                        .onUnmappableCharacter(CodingErrorAction.REPLACE)
                        .decode(ByteBuffer.wrap(bytes)).toString();
            } catch (Exception ignored) {
                return new String(bytes, StandardCharsets.UTF_8);
            }
        }
    }
}
