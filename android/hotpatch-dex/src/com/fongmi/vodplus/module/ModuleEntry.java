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
}
