package com.fongmi.vodplus.module;

import android.os.ParcelFileDescriptor;

/** VPN 会话（Mihomo 引用）：无整包 VpnService 时不产生实例。 */
public interface VpnSession extends AutoCloseable {

    default ParcelFileDescriptor descriptor() {
        return null;
    }

    default void start(VpnHost host, android.os.Bundle options)
            throws Exception {
    }

    /** sdk12 系统撤销/通知栏断开时先于 close 调。 */
    default void onDisconnected() {
    }

    @Override
    void close();
}
