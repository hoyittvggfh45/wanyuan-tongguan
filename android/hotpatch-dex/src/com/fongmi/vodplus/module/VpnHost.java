package com.fongmi.vodplus.module;

import android.net.VpnService;
import android.os.ParcelFileDescriptor;

/**
 * VPN 宿主（Mihomo 引用）：无整包 VpnService 时
 * builder/establish 回 null 明示不支持。
 */
public interface VpnHost {

    VpnService.Builder builder();

    ParcelFileDescriptor establish(VpnService.Builder builder);

    void status(String text);

    void stop();
}
