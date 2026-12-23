package com.fongmi.vodplus.module;

/**
 * 宿主服务（sdk 11 起，MusicK v0.3.46 引用）：模块 attach 时
 * 经 ModuleEnvironment.host() 注册自己的站源。签名照模块 dex
 * 实际引用定版，改名模块即加载失败。
 */
public interface HostServices {

    /** 注册模块站源（同 moduleId+instanceId 重复注册覆盖）。 */
    void registerSource(ModuleSource source);
}
