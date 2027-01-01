package com.fongmi.vodplus.module;

/** VPM 模块页面工厂：route 为模块内页面名（如 home/player/lyrics）。 */
public interface PageProvider {

    /**
     * 按 route 建一页。instanceId 为宿主给的实例标识（同一
     * PlatformView 内 openPage 透传），模块可忽略；未知 route
     * 应回默认页而不是抛异常，宿主对抛异常的页面只显示错误页。
     */
    ModulePage create(String route, String instanceId);

    default String settingsRoute() {
        return "settings";
    }

    default String homeRoute(String instanceId) {
        return "";
    }

    default boolean supportsVodPlacement() {
        return false;
    }

    default boolean settingsAsSheet() {
        return false;
    }

    default boolean opensAsSheet(String route) {
        return false;
    }

    default boolean supportsSourceDetail() {
        return false;
    }
}
