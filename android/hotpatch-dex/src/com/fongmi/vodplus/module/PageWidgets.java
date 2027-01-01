package com.fongmi.vodplus.module;

import android.graphics.drawable.Drawable;
import android.view.View;
import android.widget.EditText;
import android.widget.ImageView;
import android.widget.TextView;

import java.util.List;
import java.util.function.IntConsumer;

/**
 * 页面小件工厂（Mihomo 引用）：宿主实现真建 View，
 * 签名照模块 dex 引用定版。
 */
public interface PageWidgets {

    enum Icon {
        FORWARD, SETTINGS, BACK, SEARCH, ADD, DELETE, EDIT,
        REFRESH, PLAY, PAUSE, STOP, INFO, WARNING, CHECK, CLOSE
    }

    enum Text {
        TITLE, HEADING, BODY, SECONDARY, CAPTION
    }

    View categories(List<String> names, int selected,
            IntConsumer onSelect);

    void floatingAction(TextView view);

    ImageView icon(Icon icon, String description, Runnable action);

    void mediaSurface(View view);

    EditText search(String hint);

    TextView text(String content, Text style);

    Drawable vector(String name, int color);

    default TextView chip(String value, Runnable click) {
        return text(value, Text.BODY);
    }

    default void surface(View view) {
        mediaSurface(view);
    }

    // vector(String,int) 已有抽象签名（name/color），与
    // sdk12 vector(path,sizeDp) 同签名共用，不重复声明。

    default View recommendations(org.json.JSONArray cards) {
        return null;
    }

    default MediaCard mediaCard(int widthDp, int imageHeightDp) {
        return null;
    }
}
