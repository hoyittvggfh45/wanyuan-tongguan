package com.fongmi.vodplus.module;

import android.os.Bundle;

import java.util.function.Consumer;

/**
 * VPN 控制（Mihomo PageHost.vpn() 引用）：设备 VPN 须
 * 整包在 Manifest 声明 VpnService，热补丁带不了；
 * start 回调 false 明示不支持，不装完黑屏。
 */
public interface VpnControl {

    boolean isRunning();

    void start(Bundle options, Consumer<Boolean> callback);

    void stop();

    /** sdk12 允许/禁止自动恢复，须整包 VpnService 才真生效。 */
    default boolean allowRestore(boolean allow) {
        return false;
    }
}
