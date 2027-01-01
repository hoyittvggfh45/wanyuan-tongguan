package com.fongmi.vodplus.module;

import com.fongmi.vodplus.module.media.MediaResolver;

import java.util.Collections;
import java.util.List;

/**
 * VPM UI 模块入口（2026-12-23 用户令适配 MusicBox 这类音乐模块）：
 * 模块 dex 里 manifest.entry 指向的类实现本接口，宿主
 * （com.hongmeng.hotpatch.VpmModuleHost）DexClassLoader 加载后
 * attach 一次、按 moduleId 缓存复用，页面离开不 close（音乐后台
 * 续播），Dart 显式 close 才调 close 并卸 loader。
 *
 * 本包七类是模块与宿主之间的全部契约，类名/签名照模块 dex 实际
 * 引用的符号定版（dexdump 核对），改名或改签名模块即加载失败。
 * 纯 Java 8、只依赖 framework，热补丁 dex 与整包同源编译。
 */
public interface ModuleEntry {

    /** sdk12 接口等级（2026-12-30 学 vodplus-module-dev 补齐）。 */
    int API_VERSION = 12;
    int MIN_SUPPORTED_VERSION = 3;

    /** 宿主注入环境（context / 数据目录）；只调一次。 */
    default void attach(ModuleEnvironment environment) {
    }

    /** 模块声明的页签（id/title/route/iconPathData），可空。 */
    default List<ModuleTab> tabs() {
        return Collections.emptyList();
    }

    /** 页面工厂：按 route 建 ModulePage。 */
    PageProvider pages();

    /** 设置页 route，无设置页回 null。 */
    default String settingsRoute() {
        return null;
    }

    /** 站源引擎（sdk 11，MusicK 实现）；无引擎回 null。 */
    default CrawlerEngine engine() {
        return null;
    }

    /** 媒体解析（sdk 11）；无解析回 null。 */
    default MediaResolver media() {
        return null;
    }

    /** 首页 route（sdk 11，按实例）；缺省 home。 */
    default String homeRoute(String instanceId) {
        return "home";
    }

    /** 是否支持站源详情（sdk 11）。 */
    default boolean supportsSourceDetail() {
        return false;
    }

    /** 是否支持点播区摆放（sdk 11）。 */
    default boolean supportsVodPlacement() {
        return false;
    }

    /** 宿主卸载模块时调：停播放、放资源。此后实例不再复用。 */
    default void close() {
    }

    // ---- sdk11/12 生命周期（清单 lifecycle=true 才派发，
    // 工作线程串行；旧模块不实现走缺省空实现） ----
    default void onInstall() throws Exception {
    }

    default void onUpdate(int previousVersionCode) throws Exception {
    }

    default void onEnable() throws Exception {
    }

    /** 主功能就绪后调：后台业务在此调度，不等网络完成。 */
    default void onHostReady() throws Exception {
    }

    /** sdk12 前后台与内存事件，只派已就绪模块。 */
    default void onHostForeground() {
    }

    default void onHostBackground() {
    }

    default void onTrimMemory(int level) {
    }

    default void onDisable() throws Exception {
    }

    default void onUninstall() throws Exception {
    }

    /** sdk11 内容处理打开：缺省按 route 建页。 */
    default ModulePage onContentOpen(
            com.fongmi.vodplus.module.content.ContentHost content) {
        PageProvider provider = pages();
        return provider == null ? null
                : provider.create(content.route(), content.id());
    }

    default void onContentClose(
            com.fongmi.vodplus.module.content.ContentHost content) {
    }

    /** 浏览器能力（sdk6+），无回 null。 */
    default BrowserProvider browser() {
        return null;
    }

    /**
     * 播失败回调（批1 play 契约扩容）：壳播放器某条线路
     * 起播失败时调，插件可据此换线重播（再调
     * PageHost.play）或记死链。壳同时把其余线路作
     * variants 自动换线，本回调是通知不是唯一换线路。
     * 主线程调用，缺省空实现旧模块不回归。
     */
    default void onPlayFailed(String bookId, int lineIndex,
            String url) {
    }

    /** 详情扩展（sdk10+），无回 null。 */
    default com.fongmi.vodplus.module.detail.DetailProvider detail() {
        return null;
    }
}
