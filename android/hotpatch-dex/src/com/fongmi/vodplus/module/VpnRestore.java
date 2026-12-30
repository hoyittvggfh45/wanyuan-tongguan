package com.fongmi.vodplus.module;

import android.os.Bundle;

/** sdk12 VPN 恢复：只恢复已有授权，首次授权仍走页面。 */
public interface VpnRestore {
    enum Result {
        ACCEPTED, DISABLED, NOT_AUTHORIZED, NOT_FOREGROUND, BUSY, UNAVAILABLE
    }

    boolean isAuthorized();

    boolean isRunning();

    boolean isAllowed();

    Result restore(Bundle options);

    void stop();
}
