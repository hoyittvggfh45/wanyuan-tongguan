package com.fongmi.vodplus.module;

import android.content.Context;
import android.content.Intent;
import android.graphics.drawable.Drawable;
import android.view.View;
import android.widget.ImageView;

import com.fongmi.vodplus.module.media.ModuleMedia;

import java.util.Map;
import java.util.concurrent.Callable;
import java.util.function.Consumer;
import java.util.function.IntConsumer;

/**
 * VPM 页面宿主服务：模块页经此拿 context、开新页、要权限、
 * 拉外部 Activity、加载图片、跑后台请求、弹提示、把视频
 * （MV）交壳播放器。回调一律主线程。
 */
public interface PageHost {

    /** Activity context（建 View 用）；无 Activity 时回 applicationContext。 */
    Context context();

    /** 模块环境（与 attach 注入的是同一个）。 */
    ModuleEnvironment environment();

    /** 本 PlatformView 的实例标识字符串，openPage 可透传回来。 */
    String instanceId();

    /** 短提示（Toast）。 */
    void message(String text);

    /**
     * 异步加载图片设进 ImageView：支持 http(s)/file/content/data:，
     * 防串图（同一 ImageView 后发的请求覆盖先发的回设）。
     */
    void image(String url, ImageView view);

    /** 线程池执行 callable，主线程回调 success / error。 */
    <T> void request(Callable<T> callable, Consumer<T> success,
            Consumer<Throwable> error);

    /** 在本容器页栈 push 新页（route 为模块内页面名）。 */
    void openPage(String route, String instanceId);

    /**
     * 模块主动返回（唱KTV 页内返回钮引用）：宿主有子页弹栈，
     * 根页通知 Dart 关模块页；旧实现缺省无操作。
     */
    default void back() {
    }

    /**
     * 申请运行时权限，结果 Map<权限,是否授予> 主线程回调。
     * 权限未在宿主 Manifest 声明时系统直接拒绝（热补丁带不了
     * Manifest，声明随整包生效），模块须处理拒绝态。
     */
    void permissions(String[] permissions,
            Consumer<Map<String, Boolean>> callback);

    /** startActivityForResult，结果主线程回调；失败回 RESULT_CANCELED。 */
    void launch(Intent intent, Consumer<ExternalResult> callback);

    /** 把视频交壳播放器播（如 MV 进壳详情播放器），不占模块页。 */
    void play(String url, String title);

    /**
     * play 契约扩容（批1）：多线路/headers/cover/bookId/
     * 起播位置。request 形状：
     * {title, cover, bookId, startIndex, startPositionMs,
     *  lines:[{label,url,headers:{...}}]}。
     * 壳播放器线路成集表可手动换线、其余线路作 variants
     * 起播失败自动换线，失败另回调
     * ModuleEntry.onPlayFailed。缺省降级单线 play，
     * 旧宿主不崩。
     */
    default void play(org.json.JSONObject request) {
        if (request == null) return;
        String url = request.optString("url", "");
        org.json.JSONArray lines = request.optJSONArray("lines");
        if (url.isEmpty() && lines != null && lines.length() > 0) {
            org.json.JSONObject first = lines.optJSONObject(0);
            if (first != null) url = first.optString("url", "");
        }
        play(url, request.optString("title", ""));
    }

    /** 本页是否嵌在点播首页（sdk 11）；独立模块页回 false。 */
    default boolean isVodHome() {
        return false;
    }

    /** 打开站源详情（sdk 11）：sourceKey/vodId/标题/封面。 */
    default void openDetail(String sourceKey, String vodId,
            String title, String poster) {
    }

    /** 把模块媒体交宿主播放（sdk 11）：宿主解析起播集后播。 */
    default void openMedia(ModuleMedia media) {
    }

    /** 工具栏动作钮（Mihomo 引用）：宿主真弹窗选择。 */
    default void actions(String title, String[] labels,
            Drawable[] icons, IntConsumer onSelect) {
    }

    /** 对话框（Mihomo 引用）：宿主真弹窗，确认回调。 */
    default void dialog(String title, View content,
            String confirmText, Runnable onConfirm) {
    }

    /** 打开子页（Mihomo 引用）：同 openPage 口径。 */
    default void openSheet(String route, String instanceId) {
        openPage(route, instanceId);
    }

    /** 挂工具栏 View（Mihomo 引用）：成功回 true。 */
    default boolean setToolbarActions(View view) {
        return false;
    }

    /** 给 View 套宿主样式（Mihomo 引用）。 */
    default void style(View view) {
    }

    /**
     * VPN 控制（Mihomo 引用）：设备 VPN 须整包声明
     * VpnService，缺省回不支持桩（start 回调 false）。
     */
    default VpnControl vpn() {
        return new VpnControl() {
            @Override
            public boolean isRunning() {
                return false;
            }

            @Override
            public void start(android.os.Bundle options,
                    Consumer<Boolean> callback) {
                if (callback != null) callback.accept(false);
            }

            @Override
            public void stop() {
            }
        };
    }

    /** 页面小件工厂（Mihomo 引用）：宿主实现真建 View。 */
    default PageWidgets widgets() {
        return null;
    }

    /**
     * 系统栏配色（sdk 11）：statusBarColor/navigationBarColor
     * 为 ARGB，lightBars=true 用深色图标；成功回 true。
     */
    default boolean systemBars(int statusBarColor,
            int navigationBarColor, boolean lightBars) {
        return false;
    }

    // ---- sdk11/12 新增面（缺省降级，宿主实现真接线） ----

    default Context moduleViewContext() {
        return context();
    }

    default java.util.Map<String, Integer> themeColors() {
        return java.util.Collections.emptyMap();
    }

    /** sdk12 安全区像素（状态栏/导航栏/挖孔/键盘取大）。 */
    default android.graphics.Rect safeInsets() {
        return new android.graphics.Rect();
    }

    /** sdk12 安全区监听：主线程立即回当前值，变化再通知。 */
    default AutoCloseable onSafeInsetsChanged(
            Consumer<android.graphics.Rect> listener) {
        listener.accept(safeInsets());
        return () -> {
        };
    }

    default boolean isInlineSlot() {
        return false;
    }

    /** sdk12 跨模块插槽会话，无提供方时 list 回空表。 */
    default com.fongmi.vodplus.module.slot.SlotHost slots(
            org.json.JSONObject media) {
        throw new UnsupportedOperationException("宿主未提供插槽会话");
    }

    default com.fongmi.vodplus.module.content.ContentHost content() {
        return null;
    }

    default void openContent(org.json.JSONObject item) {
        openDetail(item.optString("site"), item.optString("id"),
                item.optString("title"), item.optString("poster"));
    }

    default boolean playTrailer(String url, String title) {
        return false;
    }

    default org.json.JSONObject selection() {
        return new org.json.JSONObject();
    }

    default com.fongmi.vodplus.module.navigation.NavigationHost navigation() {
        throw new UnsupportedOperationException("当前宿主不支持导航服务");
    }

    default boolean isCatalogLoading() {
        return false;
    }

    default AutoCloseable listen(String event, Runnable callback) {
        throw new UnsupportedOperationException("当前宿主不支持事件订阅");
    }

    default com.fongmi.vodplus.module.player.PlayerSurface musicPlayer() {
        return com.fongmi.vodplus.module.player.PlayerSurface.NONE;
    }

    default void artwork(String url, ImageView target) {
        image(url, target);
    }

    default boolean showDialog(String name) {
        return false;
    }

    default boolean showCategories(org.json.JSONArray types, int current,
            IntConsumer selected) {
        return false;
    }

    default boolean showFilters(org.json.JSONArray filters,
            java.util.Map<String, String> active,
            java.util.function.BiConsumer<String, String> selected) {
        return false;
    }

    default void choose(String title, String[] items,
            IntConsumer selected) {
        actions(title, items, null, selected);
    }

    default void requestDesktopShortcut() {
        throw new UnsupportedOperationException("宿主不支持模块桌面入口");
    }
}
