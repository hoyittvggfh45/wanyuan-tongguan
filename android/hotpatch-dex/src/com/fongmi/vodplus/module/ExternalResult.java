package com.fongmi.vodplus.module;

import android.content.Intent;

/** PageHost.launch 的结果（照模块 dex 字段引用定版：resultCode + data）。 */
public final class ExternalResult {

    public final int resultCode;
    public final Intent data;

    public ExternalResult(int resultCode, Intent data) {
        this.resultCode = resultCode;
        this.data = data;
    }
}
