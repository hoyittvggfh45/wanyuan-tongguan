package com.fongmi.vodplus.module.slot;

import android.view.ViewGroup;

import java.util.List;

/** sdk12 跨模块插槽会话，主线程使用。 */
public interface SlotHost extends AutoCloseable {
    interface Binding extends AutoCloseable {
        @Override
        void close();
    }

    List<SlotInfo> list(String position);

    boolean open(SlotInfo item, String presentation);

    default boolean open(SlotInfo item) {
        return open(item, item.supports(SlotInfo.SHEET)
                ? SlotInfo.SHEET : SlotInfo.PAGE);
    }

    Binding mount(SlotInfo item, ViewGroup container);

    default Binding mount(String position, ViewGroup container) {
        return () -> {
        };
    }

    Binding onChanged(Runnable listener);

    @Override
    void close();
}
