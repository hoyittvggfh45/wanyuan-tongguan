package com.fongmi.vodplus.module;

import java.io.File;

/**
 * 模块原生库装载（dr引擎/猫源引擎引用，2026-12-24 审计
 * 缺类装完打开黑屏）：宿主 loadModule 前后 bind 当前模块
 * 目录，loadLibrary 按模块 lib/arm64-v8a 绝对路径载，
 * asset 回模块 assets 目录下文件。签名照模块 dex 引用。
 */
public final class NativeLibraries {

    private static final ThreadLocal<File> BOUND_DIR = new ThreadLocal<>();
    private static volatile File lastBoundDir;

    private NativeLibraries() {
    }

    /** 宿主绑定当前模块目录（模块根，含 lib/ 与 assets/）。 */
    public static void bind(File moduleDir) {
        BOUND_DIR.set(moduleDir);
        if (moduleDir != null) lastBoundDir = moduleDir;
    }

    public static void unbind() {
        BOUND_DIR.remove();
    }

    private static File moduleDir() {
        File dir = BOUND_DIR.get();
        return dir != null ? dir : lastBoundDir;
    }

    /** 载模块自己的 .so（name 可带可不带 lib 前缀/.so 后缀）。 */
    public static void loadLibrary(String name) {
        if (name == null || name.isEmpty()) return;
        String fileName = name;
        if (!fileName.startsWith("lib")) fileName = "lib" + fileName;
        if (!fileName.endsWith(".so")) fileName = fileName + ".so";
        File dir = moduleDir();
        if (dir != null) {
            File so = new File(dir, "lib/arm64-v8a/" + fileName);
            if (so.isFile()) {
                System.load(so.getAbsolutePath());
                return;
            }
        }
        // 模块目录里没有：回落系统库查找，找不到如实抛
        // UnsatisfiedLinkError，不假报已载。
        System.loadLibrary(name);
    }

    /** 模块 assets 文件（不存在回该路径 File，调用方自查）。 */
    public static File asset(String name) {
        File dir = moduleDir();
        if (dir == null) return new File(name);
        return new File(dir, "assets/" + name);
    }
}
