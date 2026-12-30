package com.fongmi.vodplus.module;

import android.app.Service;
import android.content.Context;

/** 私有进程槽模块实现基类（须整包声明 Service 才真拉起）。 */
public abstract class ModuleProcessService extends Service {
    private Service owner;

    public final void attachModule(Context context, Service owner) {
        this.owner = owner;
        attachBaseContext(context);
    }

    protected final void stopModuleSelf() {
        if (owner != null) owner.stopSelf();
    }
}
