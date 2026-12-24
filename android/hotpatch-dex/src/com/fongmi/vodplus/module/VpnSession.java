package com.fongmi.vodplus.module;

import android.os.ParcelFileDescriptor;

/** VPN 会话（Mihomo 引用）：无整包 VpnService 时不产生实例。 */
public interface VpnSession {

    ParcelFileDescriptor descriptor();

    void close();
}
