package com.fongmi.vodplus.module;

import android.view.View;

/** 宿主影视卡片契约。 */
public interface MediaCard {
    View view();

    void bind(String title, String imageUrl, String badge,
            int progressPercent, Runnable click);

    void recycle();
}
