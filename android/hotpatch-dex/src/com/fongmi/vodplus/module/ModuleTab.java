package com.fongmi.vodplus.module;

/**
 * VPM 模块页签声明。iconPathData 为 SVG path data（24x24 视口），
 * 宿主/Dart 侧按需渲染，不认的宿主可忽略图标只用 title+route。
 */
public final class ModuleTab {

    public final String id;
    public final String title;
    public final String route;
    public final String iconPathData;
    /** sdk12 字段名 iconPath，与 iconPathData 同值。 */
    public final String iconPath;

    public ModuleTab(String id, String title, String route,
            String iconPathData) {
        this.id = id;
        this.title = title;
        this.route = route;
        this.iconPathData = iconPathData;
        this.iconPath = iconPathData;
    }

    public String id() {
        return id;
    }

    public String title() {
        return title;
    }

    public String route() {
        return route;
    }

    public String iconPathData() {
        return iconPathData;
    }
}
