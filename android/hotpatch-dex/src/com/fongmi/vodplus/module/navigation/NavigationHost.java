package com.fongmi.vodplus.module.navigation;

import java.util.List;

/** 宿主导航操作。 */
public interface NavigationHost {
    List<NavigationEntry> entries();

    void open(String id);

    void openLive(String group, String channel);

    void showAll();

    boolean isDefaultHome();

    void setDefaultHome(boolean enabled);
}
