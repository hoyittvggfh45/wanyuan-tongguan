package com.fongmi.vodplus.module.font;

import android.graphics.Typeface;
import android.net.Uri;

import java.util.List;

/** 宿主字体服务。 */
public interface FontHost {
    List<FontInfo> list();

    String current();

    FontInfo importFont(Uri uri, String name) throws Exception;

    Typeface preview(String id) throws Exception;

    void apply(String id);

    void reset();

    void remove(String id);
}
