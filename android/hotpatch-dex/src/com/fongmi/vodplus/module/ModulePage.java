package com.fongmi.vodplus.module;

import android.os.Bundle;
import android.view.View;

/**
 * VPM 模块一页。宿主在 PlatformView 容器内维护页栈：
 * openPage push（旧页 onHidden、新页 createView+onVisible），
 * back 先问当前页 onBack、未消费再弹栈（destroy 弹掉页、
 * onVisible 新顶），PlatformView dispose 时 destroy 全部页
 * 但不 close 模块入口。
 *
 * 部分页只实现子集（如 MusicBox 的 OnlinePage 只有
 * createView），故除 createView 外全是 default 方法。
 */
public interface ModulePage {

    /**
     * 建本页 View。host.context() 为 Activity context，可直接
     * new View；bundle 带 route/instanceId/moduleId。
     */
    View createView(PageHost host, Bundle bundle);

    /** 本页成为栈顶可见时调（含首次 push）。 */
    default void onVisible() {
    }

    /** 本页被新页盖住时调。 */
    default void onHidden() {
    }

    /** 本页被弹栈或容器销毁时调，放监听/资源；只调一次。 */
    default void destroy() {
    }

    /** 返回键先问本页：true 已消费（关弹层等），false 交宿主弹栈/关页。 */
    default boolean onBack() {
        return false;
    }
}
